//! Background jobs stored in the project database.
//!
//! `norsa_jobs` is an ordinary table, so the queue rides on the database the
//! project already runs (SQLite or Postgres) and survives restarts. The
//! `ns jobs:work` command claims pending rows and runs their payload; a
//! crashed worker's job becomes claimable again once `locked_until` passes.
//!
//! Payloads are JSON objects with a `type` the server knows how to run:
//!   {"type": "mail", "to": "...", "subject": "...", "body": "...", "html": "..."}
//!   {"type": "sql", "statement": "...", "params": [...]}
//!
//! Jobs are enqueued from project SQL:
//!   INSERT INTO norsa_jobs (id, queue, payload, state, attempts, run_at, created_at)
//!   VALUES ($1, 'default', $2, 'pending', 0, $3, $3)
//! (or with `jobs.enqueue` from an `ns` command).

const std = @import("std");
const db = @import("db.zig");
const mail = @import("mail.zig");

pub const max_attempts: u32 = 5;
pub const default_queue: []const u8 = "default";
/// How long a claimed job stays invisible to other workers.
pub const lock_ms: i64 = 5 * 60 * 1000;

/// MAIL_* settings for `{"type":"mail"}` jobs, configured by the worker CLI.
pub var mail_settings: ?mail.Settings = null;

const schema =
    "CREATE TABLE IF NOT EXISTS norsa_jobs (" ++
    "id TEXT PRIMARY KEY, " ++
    "queue TEXT NOT NULL, " ++
    "payload TEXT NOT NULL, " ++
    "state TEXT NOT NULL, " ++
    "attempts INTEGER NOT NULL DEFAULT 0, " ++
    "run_at INTEGER NOT NULL, " ++
    "locked_until INTEGER, " ++
    "last_error TEXT, " ++
    "created_at INTEGER NOT NULL)";

pub fn ensureSchema(io: std.Io, allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = try db.pgQuery(io, arena_state.allocator(), schema, &.{});
}

fn nowMs(io: std.Io) i64 {
    const now = std.Io.Clock.real.now(io);
    return @intCast(@divFloor(now.toNanoseconds(), std.time.ns_per_ms));
}

fn randomId(io: std.Io, buf: *[32]u8) []const u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    const hex = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        buf[i * 2] = hex[byte >> 4];
        buf[i * 2 + 1] = hex[byte & 0xf];
    }
    return buf[0..32];
}

fn cellText(cell: db.PgCell) ?[]const u8 {
    return switch (cell) {
        .text => |value| value,
        else => null,
    };
}

fn cellInteger(cell: db.PgCell) ?i64 {
    return switch (cell) {
        .integer => |value| value,
        else => null,
    };
}

/// Adds one job to `queue`. The payload must be a JSON object with a `type`.
pub fn enqueue(io: std.Io, allocator: std.mem.Allocator, queue: []const u8, payload: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var id_buf: [32]u8 = undefined;
    const id = randomId(io, &id_buf);
    const now = nowMs(io);
    const params = [_]std.json.Value{
        .{ .string = id },
        .{ .string = queue },
        .{ .string = payload },
        .{ .integer = now },
    };
    _ = try db.pgQuery(
        io,
        arena,
        "INSERT INTO norsa_jobs (id, queue, payload, state, attempts, run_at, created_at) VALUES ($1, $2, $3, 'pending', 0, $4, $4)",
        &params,
    );
}

/// Claims and runs one pending job. Returns false when the queue is empty.
pub fn runOnce(io: std.Io, allocator: std.mem.Allocator, queue: []const u8) !bool {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now = nowMs(io);

    const claim_params = [_]std.json.Value{
        .{ .integer = now + lock_ms },
        .{ .string = queue },
        .{ .integer = now },
    };
    const claimed = try db.pgQuery(
        io,
        arena,
        "UPDATE norsa_jobs SET state = 'running', locked_until = $1, attempts = attempts + 1 " ++
            "WHERE id = (SELECT id FROM norsa_jobs WHERE state = 'pending' AND queue = $2 AND run_at <= $3 ORDER BY run_at LIMIT 1) " ++
            "RETURNING id, payload, attempts",
        &claim_params,
    );
    if (claimed.rows.len == 0) return false;

    const id = cellText(claimed.rows[0][0]) orelse return false;
    const payload = cellText(claimed.rows[0][1]) orelse "";
    const attempts: u32 = @intCast(cellInteger(claimed.rows[0][2]) orelse 1);

    runPayload(io, arena, payload) catch |err| {
        const message = try std.fmt.allocPrint(arena, "{}", .{err});
        const retry: bool = attempts < max_attempts;
        // Backoff doubles with the attempt count, capped at an hour.
        const shift: u6 = @intCast(@min(attempts, 10));
        const delay: i64 = @min(@as(i64, 1000) << shift, 60 * 60 * 1000);
        const fail_params = [_]std.json.Value{
            .{ .string = id },
            .{ .string = if (retry) "pending" else "failed" },
            .{ .integer = if (retry) now + delay else now },
            .{ .string = message },
        };
        _ = try db.pgQuery(
            io,
            arena,
            "UPDATE norsa_jobs SET state = $2, run_at = $3, locked_until = NULL, last_error = $4 WHERE id = $1",
            &fail_params,
        );
        std.debug.print("job {s} failed (attempt {d}): {s}\n", .{ id, attempts, message });
        return true;
    };

    const done_params = [_]std.json.Value{.{ .string = id }};
    _ = try db.pgQuery(io, arena, "UPDATE norsa_jobs SET state = 'done', locked_until = NULL, last_error = NULL WHERE id = $1", &done_params);
    return true;
}

fn jsonString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn runPayload(io: std.Io, arena: std.mem.Allocator, payload: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, payload, .{}) catch return error.InvalidPayload;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |map| map,
        else => return error.InvalidPayload,
    };
    const kind = jsonString(object, "type") orelse return error.InvalidPayload;

    if (std.mem.eql(u8, kind, "mail")) {
        const settings = mail_settings orelse return error.MailNotConfigured;
        const to = jsonString(object, "to") orelse return error.InvalidPayload;
        const subject = jsonString(object, "subject") orelse "";
        const body = jsonString(object, "body") orelse "";
        const html = jsonString(object, "html");
        const recipients = [_][]const u8{to};
        try mail.send(io, arena, settings, .{
            .to = &recipients,
            .subject = subject,
            .text = body,
            .html = if (html) |text| (if (text.len > 0) text else null) else null,
        });
        return;
    }

    if (std.mem.eql(u8, kind, "sql")) {
        const statement = jsonString(object, "statement") orelse return error.InvalidPayload;
        var params: std.ArrayListUnmanaged(std.json.Value) = .empty;
        if (object.get("params")) |value| switch (value) {
            .array => |items| for (items.items) |item| try params.append(arena, item),
            else => return error.InvalidPayload,
        };
        _ = try db.pgQuery(io, arena, statement, params.items);
        return;
    }

    return error.UnknownJobType;
}

/// One row for `ns jobs:list`.
pub const Entry = struct {
    id: []const u8,
    queue: []const u8,
    state: []const u8,
    attempts: i64,
    last_error: ?[]const u8,
};

/// Fills `out` with the newest jobs, up to `limit`.
pub fn list(io: std.Io, allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(Entry), limit: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const params = [_]std.json.Value{.{ .integer = @intCast(limit) }};
    const result = try db.pgQuery(
        io,
        arena,
        "SELECT id, queue, state, attempts, coalesce(last_error, '') FROM norsa_jobs ORDER BY created_at DESC LIMIT $1",
        &params,
    );
    for (result.rows) |row| {
        try out.append(allocator, .{
            .id = try allocator.dupe(u8, cellText(row[0]) orelse ""),
            .queue = try allocator.dupe(u8, cellText(row[1]) orelse ""),
            .state = try allocator.dupe(u8, cellText(row[2]) orelse ""),
            .attempts = cellInteger(row[3]) orelse 0,
            .last_error = try allocator.dupe(u8, cellText(row[4]) orelse ""),
        });
    }
}

pub fn freeList(allocator: std.mem.Allocator, entries: *std.ArrayListUnmanaged(Entry)) void {
    for (entries.items) |entry| {
        allocator.free(entry.id);
        allocator.free(entry.queue);
        allocator.free(entry.state);
        if (entry.last_error) |text| allocator.free(text);
    }
    entries.deinit(allocator);
}

test "job payload types are recognized" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Unknown types fail before touching the database.
    try std.testing.expectError(error.UnknownJobType, runPayload(std.testing.io, arena, "{\"type\":\"nope\"}"));
    try std.testing.expectError(error.InvalidPayload, runPayload(std.testing.io, arena, "not json"));
    // Mail without configured settings fails fast too.
    try std.testing.expectError(error.MailNotConfigured, runPayload(std.testing.io, arena, "{\"type\":\"mail\",\"to\":\"a@b\"}"));
}
