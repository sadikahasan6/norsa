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
        const will_retry: bool = attempts < max_attempts;
        // Backoff doubles with the attempt count, capped at an hour.
        const shift: u6 = @intCast(@min(attempts, 10));
        const delay: i64 = @min(@as(i64, 1000) << shift, 60 * 60 * 1000);
        const fail_params = [_]std.json.Value{
            .{ .string = id },
            .{ .string = if (will_retry) "pending" else "failed" },
            .{ .integer = if (will_retry) now + delay else now },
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

/// Claims and runs every currently available pending job in `queue`.
/// Returns how many jobs ran. Used by `ns jobs:work --once`.
pub fn drain(io: std.Io, allocator: std.mem.Allocator, queue: []const u8) !usize {
    var ran: usize = 0;
    while (try runOnce(io, allocator, queue)) ran += 1;
    return ran;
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

    if (std.mem.eql(u8, kind, "http")) {
        const url = jsonString(object, "url") orelse return error.InvalidPayload;
        const method_text = jsonString(object, "method") orelse "GET";
        const request_body = jsonString(object, "body");
        var client: std.http.Client = .{ .allocator = arena, .io = io };
        defer client.deinit();
        var response: std.Io.Writer.Allocating = .init(arena);
        defer response.deinit();
        const result = try client.fetch(.{
            .location = .{ .url = url },
            .method = if (std.ascii.eqlIgnoreCase(method_text, "POST")) .POST else .GET,
            .payload = request_body,
            .response_writer = &response.writer,
            .redirect_behavior = .not_allowed,
        });
        if (@backingInt(result.status) >= 400) {
            std.debug.print("http job {s}: {d} {s}\n", .{ url, @backingInt(result.status), response.written() });
            return error.HttpStatusFailed;
        }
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

/// Puts a failed or finished job back in the queue. Returns false when no
/// job has that id.
pub fn retry(io: std.Io, allocator: std.mem.Allocator, id: []const u8) !bool {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now = nowMs(io);
    const params = [_]std.json.Value{ .{ .string = id }, .{ .integer = now } };
    const result = try db.pgQuery(
        io,
        arena,
        "UPDATE norsa_jobs SET state = 'pending', run_at = $2, locked_until = NULL, attempts = 0 WHERE id = $1 RETURNING id",
        &params,
    );
    return result.rows.len > 0;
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

// --- Scheduler -------------------------------------------------------------
//
// Recurring entries live beside the queue and are enqueued as ordinary jobs
// when their cron minute comes up, so retries, locking and `jobs:list` apply
// unchanged. Matching happens on the worker's tick: an entry runs once per
// matching minute, and a minute missed while no worker was running is skipped
// (classic cron behaviour) instead of piling up.

const schedule_schema =
    "CREATE TABLE IF NOT EXISTS norsa_jobs_schedule (" ++
    "name TEXT PRIMARY KEY, " ++
    "cron TEXT NOT NULL, " ++
    "queue TEXT NOT NULL, " ++
    "payload TEXT NOT NULL, " ++
    "enabled INTEGER NOT NULL DEFAULT 1, " ++
    "last_run INTEGER)";

pub const Schedule = struct {
    name: []const u8,
    cron: []const u8,
    queue: []const u8,
    payload: []const u8,
    enabled: bool,
    last_run: ?i64,
};

pub fn ensureScheduleSchema(io: std.Io, allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = try db.pgQuery(io, arena_state.allocator(), schedule_schema, &.{});
}

/// True when `cron` (five fields: minute hour day month weekday) matches the
/// minute containing `now_ms`.
pub fn cronMatches(cron: []const u8, now_ms: i64) bool {
    var fields: [5][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeScalar(u8, std.mem.trim(u8, cron, " \t"), ' ');
    while (it.next()) |field| {
        if (count == 5) return false;
        fields[count] = field;
        count += 1;
    }
    if (count != 5) return false;

    const seconds: i64 = @divFloor(now_ms, 1000);
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(seconds, 0)) };
    const day_seconds = epoch_seconds.getDaySeconds();
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const weekday: u32 = @intCast((epoch_seconds.getEpochDay().day + 4) % 7); // 0 = Sunday

    const minute: u32 = day_seconds.getMinutesIntoHour() % 60;
    const hour: u32 = day_seconds.getHoursIntoDay();
    const day: u32 = @as(u32, month_day.day_index) + 1;
    const month: u32 = month_day.month.numeric();
    // Cron accepts 7 for Sunday as well as 0.
    const dow_value: u32 = if (weekday == 0 and fieldAllows(fields[4], 7, 0, 7)) 7 else weekday;

    if (!fieldMatches(fields[0], minute, 0, 59)) return false;
    if (!fieldMatches(fields[1], hour, 0, 23)) return false;
    if (!fieldMatches(fields[3], month, 1, 12)) return false;

    const dom_star = fields[2].len > 0 and fields[2][0] == '*';
    const dow_star = fields[4].len > 0 and fields[4][0] == '*';
    const dom_match = fieldMatches(fields[2], day, 1, 31);
    const dow_match = fieldMatches(fields[4], dow_value, 0, 7);
    if (dom_star and dow_star) return true;
    if (dom_star) return dow_match;
    if (dow_star) return dom_match;
    return dom_match or dow_match;
}

fn fieldAllows(field: []const u8, value: u32, min: u32, max: u32) bool {
    return fieldMatches(field, value, min, max);
}

fn fieldMatches(field: []const u8, value: u32, min: u32, max: u32) bool {
    var terms = std.mem.splitScalar(u8, field, ',');
    while (terms.next()) |term| {
        if (termMatches(term, value, min, max)) return true;
    }
    return false;
}

fn termMatches(term_raw: []const u8, value: u32, min: u32, max: u32) bool {
    var term = term_raw;
    var step: u32 = 1;
    if (std.mem.indexOfScalar(u8, term, '/')) |slash| {
        step = std.fmt.parseInt(u32, term[slash + 1 ..], 10) catch return false;
        if (step == 0) return false;
        term = term[0..slash];
    }
    var lo: u32 = min;
    var hi: u32 = max;
    if (std.mem.eql(u8, term, "*")) {
        // keep the full range
    } else if (std.mem.indexOfScalar(u8, term, '-')) |dash| {
        lo = std.fmt.parseInt(u32, term[0..dash], 10) catch return false;
        hi = std.fmt.parseInt(u32, term[dash + 1 ..], 10) catch return false;
    } else {
        const single = std.fmt.parseInt(u32, term, 10) catch return false;
        lo = single;
        hi = if (step > 1) max else single;
    }
    if (lo < min or hi > max or lo > hi) return false;
    return value >= lo and value <= hi and (value - lo) % step == 0;
}

/// Adds or replaces one recurring entry.
pub fn scheduleAdd(io: std.Io, allocator: std.mem.Allocator, name: []const u8, cron: []const u8, queue: []const u8, payload: []const u8) !void {
    if (name.len == 0) return error.MissingName;
    if (payload.len == 0 or payload[0] != '{') return error.InvalidPayload;
    {
        // A cron expression has exactly five fields; malformed ranges are
        // simply never matched.
        var count: usize = 0;
        var it = std.mem.tokenizeScalar(u8, std.mem.trim(u8, cron, " \t"), ' ');
        while (it.next()) |_| count += 1;
        if (count != 5) return error.InvalidCron;
    }
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const params = [_]std.json.Value{
        .{ .string = name },
        .{ .string = cron },
        .{ .string = queue },
        .{ .string = payload },
    };
    _ = try db.pgQuery(
        io,
        arena,
        "INSERT INTO norsa_jobs_schedule (name, cron, queue, payload, enabled) VALUES ($1, $2, $3, $4, 1) " ++
            "ON CONFLICT (name) DO UPDATE SET cron = $2, queue = $3, payload = $4, enabled = 1",
        &params,
    );
}

pub fn scheduleRemove(io: std.Io, allocator: std.mem.Allocator, name: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const params = [_]std.json.Value{.{ .string = name }};
    _ = try db.pgQuery(io, arena_state.allocator(), "DELETE FROM norsa_jobs_schedule WHERE name = $1", &params);
}

pub fn scheduleList(io: std.Io, allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(Schedule)) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const result = try db.pgQuery(
        io,
        arena_state.allocator(),
        "SELECT name, cron, queue, payload, enabled, coalesce(last_run, 0) FROM norsa_jobs_schedule ORDER BY name",
        &.{},
    );
    for (result.rows) |row| {
        try out.append(allocator, .{
            .name = try allocator.dupe(u8, cellText(row[0]) orelse ""),
            .cron = try allocator.dupe(u8, cellText(row[1]) orelse ""),
            .queue = try allocator.dupe(u8, cellText(row[2]) orelse ""),
            .payload = try allocator.dupe(u8, cellText(row[3]) orelse ""),
            .enabled = (cellInteger(row[4]) orelse 0) != 0,
            .last_run = blk: {
                const value = cellInteger(row[5]) orelse 0;
                break :blk if (value == 0) null else value;
            },
        });
    }
}

pub fn freeSchedules(allocator: std.mem.Allocator, entries: *std.ArrayListUnmanaged(Schedule)) void {
    for (entries.items) |entry| {
        allocator.free(entry.name);
        allocator.free(entry.cron);
        allocator.free(entry.queue);
        allocator.free(entry.payload);
    }
    entries.deinit(allocator);
}

/// Enqueues every entry whose cron matches the current minute and that has
/// not run in it yet. Returns how many jobs were added.
pub fn runDueSchedules(io: std.Io, allocator: std.mem.Allocator) !usize {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now = nowMs(io);
    const minute = @divFloor(now, 60_000);

    const result = try db.pgQuery(
        io,
        arena,
        "SELECT name, cron, queue, payload, coalesce(last_run, 0) FROM norsa_jobs_schedule WHERE enabled = 1",
        &.{},
    );
    var added: usize = 0;
    for (result.rows) |row| {
        const name = cellText(row[0]) orelse continue;
        const cron = cellText(row[1]) orelse continue;
        const queue = cellText(row[2]) orelse default_queue;
        const payload = cellText(row[3]) orelse continue;
        const last_run = cellInteger(row[4]) orelse 0;
        if (last_run >= minute) continue;
        if (!cronMatches(cron, now)) continue;
        try enqueue(io, allocator, queue, payload);
        const params = [_]std.json.Value{ .{ .integer = minute }, .{ .string = name } };
        _ = try db.pgQuery(io, arena, "UPDATE norsa_jobs_schedule SET last_run = $1 WHERE name = $2", &params);
        added += 1;
    }
    return added;
}

test "cron expressions match whole minutes" {
    // 2025-12-20T02:36:00Z, a Saturday.
    const t: i64 = 1766198160000;
    try std.testing.expect(cronMatches("* * * * *", t));
    try std.testing.expect(cronMatches("36 2 * * *", t));
    try std.testing.expect(!cronMatches("35 2 * * *", t));
    try std.testing.expect(cronMatches("*/5 * * * *", t + 4 * 60000)); // minute 40
    try std.testing.expect(cronMatches("30-40 2 * * *", t));
    try std.testing.expect(cronMatches("0,18,36 2 20 12 *", t));
    try std.testing.expect(cronMatches("36 2 * * 6", t)); // Saturday
    try std.testing.expect(!cronMatches("36 2 * * 1", t)); // Monday
    try std.testing.expect(!cronMatches("0 0 1 1 *", t));
    try std.testing.expect(!cronMatches("bad", t));
}

test "drain runs every pending job and marks only one row per claim" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/jobs-claim-test.db", .{tmp.sub_path});
    defer allocator.free(path);

    const saved_engine = db.engine;
    const saved_configured = db.configured;
    defer {
        @import("sqlite_db.zig").close();
        db.engine = saved_engine;
        db.configured = saved_configured;
    }
    try db.initSqlite(io, path, false);
    try ensureSchema(io, allocator);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try db.pgQuery(io, arena, "CREATE TABLE notes (title TEXT NOT NULL)", &.{});

    // Two pending jobs in the same queue, with the same run_at.
    try enqueue(io, allocator, "batch", "{\"type\":\"sql\",\"statement\":\"INSERT INTO notes (title) VALUES ('first')\"}");
    try enqueue(io, allocator, "batch", "{\"type\":\"sql\",\"statement\":\"INSERT INTO notes (title) VALUES ('second')\"}");

    // `--once` drains the queue: both jobs run, both payloads ran, and no row
    // is left 'running' or 'pending'. Before the fix the claim UPDATE changed
    // both rows to 'running' (the WHERE subquery saw the first change), so the
    // second job sat stuck until its five-minute lock expired.
    try std.testing.expectEqual(@as(usize, 2), try drain(io, allocator, "batch"));
    try std.testing.expectEqual(@as(usize, 0), try drain(io, allocator, "batch"));
    const states = try db.pgQuery(io, arena, "SELECT state, count(*) FROM norsa_jobs WHERE queue = 'batch' GROUP BY state", &.{});
    try std.testing.expectEqual(@as(usize, 1), states.rows.len);
    try std.testing.expectEqualStrings("done", states.rows[0][0].text);
    try std.testing.expectEqual(@as(i64, 2), states.rows[0][1].integer);
    const notes = try db.pgQuery(io, arena, "SELECT count(*) FROM notes", &.{});
    try std.testing.expectEqual(@as(i64, 2), notes.rows[0][0].integer);
}
