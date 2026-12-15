//! Schema migrations from the project's `migrations/` folder.
//!
//! Every `*.sql` file there is a migration, applied in filename order
//! (`0001_create_invoices.sql`, `0002_add_totals.sql`, …). Applied names
//! and checksums are recorded in a `norsa_migrations` table; a file whose
//! contents changed after it was applied is a hard error instead of a
//! silent schema drift. Each file runs inside a transaction on a pinned
//! pooled session, so a half-applied migration never sticks.
//!
//! `applyAll` runs automatically when `ns dev` / `ns serve` start (a
//! missing folder is a no-op, so existing projects are unaffected) and on
//! demand with `ns db:migrate`. The auth tables stay framework-managed
//! (`auth.ensureSchema`); migrations are for the project's own schema.

const std = @import("std");
const db = @import("db.zig");

pub const Report = struct {
    /// Files applied by this run.
    applied: usize = 0,
    /// Files already applied in earlier runs.
    already: usize = 0,
};

fn fileLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn isMigrationFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".sql");
}

/// The SHA-256 of a migration file's bytes, lowercase hex. Changing a
/// file after applying it changes this, which is what the drift check
/// compares against.
pub fn checksumHex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(&digest, .lower);
}

fn cellText(cell: db.PgCell) []const u8 {
    return switch (cell) {
        .text => |text| text,
        else => "",
    };
}

const pendingSql = "SELECT name, checksum FROM norsa_migrations";
const createTablePostgres = "CREATE TABLE IF NOT EXISTS norsa_migrations (name text PRIMARY KEY, checksum text NOT NULL, applied_at timestamptz NOT NULL DEFAULT now())";
const createTableSqlite = "CREATE TABLE IF NOT EXISTS norsa_migrations (name text PRIMARY KEY, checksum text NOT NULL, applied_at text NOT NULL DEFAULT (datetime('now')))";

/// Applies every pending migration in `migrations/`, in filename order.
/// A missing or empty folder applies nothing.
pub fn applyAll(io: std.Io, allocator: std.mem.Allocator) !Report {
    var report = Report{};
    if (!db.configured) return report;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var dir = std.Io.Dir.cwd().openDir(io, "migrations", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return report,
        else => return err,
    };
    defer dir.close(io);

    var files: std.ArrayList([]const u8) = .empty;
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file or !isMigrationFile(entry.name)) continue;
        try files.append(arena, try arena.dupe(u8, entry.name));
    }
    if (files.items.len == 0) return report;
    std.mem.sort([]const u8, files.items, {}, fileLess);

    const contents = try arena.alloc([]const u8, files.items.len);
    const checksums = try arena.alloc([64]u8, files.items.len);
    for (files.items, 0..) |name, idx| {
        contents[idx] = try dir.readFileAlloc(io, name, arena, .limited(16 * 1024 * 1024));
        checksums[idx] = checksumHex(contents[idx]);
    }

    _ = try db.pgQuery(io, arena, if (db.engine == .sqlite) createTableSqlite else createTablePostgres, &.{});

    const session = try db.checkoutSession(io);
    defer {
        session.end();
        db.destroySession(session);
    }
    // One migrator at a time across processes (Postgres session lock;
    // SQLite's single shared connection already serializes in-process).
    if (db.engine != .sqlite) {
        _ = try session.query(arena, "SELECT pg_advisory_lock(727271)", &.{});
    }
    defer if (db.engine != .sqlite) {
        _ = session.query(arena, "SELECT pg_advisory_unlock(727271)", &.{}) catch {};
    };

    const applied_rows = try session.query(arena, pendingSql, &.{});
    var applied: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (applied_rows.rows) |row| {
        if (row.len < 2) continue;
        try applied.put(arena, cellText(row[0]), cellText(row[1]));
    }

    for (files.items, 0..) |name, idx| {
        if (applied.get(name)) |done| {
            if (!std.mem.eql(u8, done, &checksums[idx])) {
                std.debug.print("\x1b[31mmigration {s} changed after it was applied (checksum mismatch); never edit an applied migration — add a new one.\x1b[0m\n", .{name});
                return error.MigrationChecksumMismatch;
            }
            report.already += 1;
            continue;
        }

        try session.begin(arena);
        errdefer session.rollback(arena) catch {};
        _ = try session.script(arena, contents[idx]);
        const params = [_]std.json.Value{ .{ .string = name }, .{ .string = &checksums[idx] } };
        _ = try session.query(arena, "INSERT INTO norsa_migrations (name, checksum) VALUES ($1, $2)", &params);
        try session.commit(arena);
        report.applied += 1;
        std.debug.print("migration \x1b[32m{s}\x1b[0m applied\n", .{name});
    }
    std.debug.assert(report.applied + report.already == files.items.len);
    return report;
}

test "checksumHex is the sha256 of the file bytes" {
    // SHA-256("abc"), the FIPS 180 example vector.
    try std.testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        &checksumHex("abc"),
    );
    try std.testing.expect(!std.mem.eql(u8, &checksumHex("abc"), &checksumHex("abd")));
}

test "migration files sort by name and only .sql counts" {
    var kept = [_][]const u8{ "0010_later.sql", "0002_early.sql", "0001_first.sql" };
    for (kept) |name| try std.testing.expect(isMigrationFile(name));
    try std.testing.expect(!isMigrationFile("notes.md"));
    try std.testing.expect(!isMigrationFile("README.md"));
    std.mem.sort([]const u8, &kept, {}, fileLess);
    try std.testing.expectEqualStrings("0001_first.sql", kept[0]);
    try std.testing.expectEqualStrings("0002_early.sql", kept[1]);
    try std.testing.expectEqualStrings("0010_later.sql", kept[2]);
}
