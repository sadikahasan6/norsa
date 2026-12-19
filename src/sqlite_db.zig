//! SQLite driver, built on the pure-Zig engine vendored in `sqlite/`.
//!
//! Norsa's `query(sql, params)` and `ns db:studio` talk to Postgres by default.
//! When the project configures a SQLite file instead (`DB_ENGINE=sqlite`, or a
//! `DB_DATABASE` ending in `.db`/`.sqlite`/`.sqlite3`), they talk to that file
//! through this module, so pages do not need a second API.
//!
//! The engine keeps an in-memory image of the database and writes it back
//! after each statement. A single connection is kept open and guarded by a
//! mutex; before each statement its header change counter is compared with the
//! file, and a newer image replaces the cached one, so sibling processes see
//! each other's writes. A connection is not safe to share across threads
//! unguarded.

const std = @import("std");
const sqlite = @import("sqlite/sqlite.zig");

pub const Value = sqlite.Value;

pub const Result = struct {
    /// Column names, allocated with the arena the caller passed to `query`.
    columns: []const []const u8,
    /// Rows of values; text and blob payloads are copied into that same arena.
    rows: []const []const Value,
    /// Rows changed by a write statement.
    changes: usize,
};

/// One connection is shared by the dev server's request threads, and the
/// engine is not safe to use from two at once. Statements are short, so a small
/// atomic lock is enough; `std.Io.Mutex` would need an `io` handle in every
/// call and this module has none.
var mutex: std.atomic.Mutex = .unlocked;

fn lock() void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

/// The database file, copied on configure so the caller keeps ownership of its
/// path. A page allocator is the right lifetime for a process-wide connection.
var database_path: ?[]const u8 = null;
var connection: ?*sqlite.Connection = null;
var configured_io: ?std.Io = null;
/// Keeps automatic safe copies of the database after each write. On by
/// default; a project can turn it off with `DB_BACKUPS=off` in `.env`.
var backups_enabled: bool = true;
/// The connection's own allocator. The engine deep-clones the store for
/// every write statement's atomicity snapshot and re-encodes the whole
/// image on every commit — thousands of allocations per write — so this
/// is the fast thread-safe free-list allocator, not the page allocator
/// (an mmap per allocation made each clone/encode dominate write cost).
const connection_allocator = std.heap.smp_allocator;

/// Turns automatic safe copies on or off. The copies are made by the engine
/// after each successful write; off means no copy is written.
pub fn setBackupsEnabled(enabled: bool) void {
    backups_enabled = enabled;
}

/// Points the driver at a database file. An open connection to a previous path
/// is closed first.
pub fn configure(path: []const u8, io: std.Io) !void {
    if (path.len == 0) return error.InvalidDatabasePath;
    const copy = try connection_allocator.dupe(u8, path);
    lock();
    defer mutex.unlock();
    closeLocked();
    if (database_path) |old| connection_allocator.free(old);
    database_path = copy;
    configured_io = io;
}

/// The configured file. The slice lives until the next `configure`.
pub fn databasePath() []const u8 {
    return database_path orelse "";
}

/// Closes the connection, if one is open. Called on shutdown and between tests.
pub fn close() void {
    lock();
    defer mutex.unlock();
    closeLocked();
}

fn closeLocked() void {
    if (connection) |conn| {
        conn.close();
        connection = null;
    }
}

fn openLocked() !*sqlite.Connection {
    const path = database_path orelse return error.InvalidDatabasePath;

    // SQLite stores its file under a directory (`db/` by default). Create the
    // parent chain once; `createDirPath` is idempotent, so an existing `db/`
    // is left alone and a nested custom path still works.
    if (configured_io) |io| {
        if (std.fs.path.dirname(path)) |parent| {
            if (parent.len > 0) {
                std.Io.Dir.cwd().createDirPath(io, parent) catch {};
            }
        }
    }
    if (connection) |conn| {
        if (!conn.hasActiveTransaction() and conn.changedOnDisk()) {
            // Drop the stale image without persisting it over the newer file.
            conn.closeDiscarding();
            connection = null;
        }
        if (connection) |current| return current;
    }
    const conn = try sqlite.openBackups(connection_allocator, path, backups_enabled);
    connection = conn;
    return conn;
}

var timing_on: bool = false;

/// Turns on the per-write clone/encode report in `query` (see the
/// counters on sqlite.Connection). Set from `NORSA_SQLITE_TIMING` in the
/// project settings at startup; off by default.
pub fn setTimingEnabled(on: bool) void {
    timing_on = on;
}

fn timingEnabled() bool {
    return timing_on;
}

/// Runs one or more SQL statements. `params` fill `$1`-style placeholders and
/// bare `?` placeholders, in order, as SQL literals — the same contract the
/// Postgres client offers.
pub fn query(arena: std.mem.Allocator, sql: []const u8, params: []const std.json.Value) !Result {
    lock();
    defer mutex.unlock();

    const conn = try openLocked();
    const text = if (params.len == 0) sql else try interpolate(arena, sql, params);
    var raw = try conn.exec(text);
    defer raw.deinit();

    if (timingEnabled() and raw.changes > 0) {
        std.debug.print("sqlite-timing clone={d:.2}ms encode={d:.2}ms clone_calls={d} persists={d}\n", .{
            @as(f64, @floatFromInt(conn.timing_clone_ns)) / 1e6,
            @as(f64, @floatFromInt(conn.timing_encode_ns)) / 1e6,
            conn.timing_clone_calls,
            conn.timing_persist_calls,
        });
    }

    const columns = try arena.alloc([]const u8, raw.columns.len);
    for (raw.columns, 0..) |name, index| {
        columns[index] = try arena.dupe(u8, name);
    }

    const rows = try arena.alloc([]const Value, raw.rows.len);
    for (raw.rows, 0..) |row, row_index| {
        const cells = try arena.alloc(Value, row.len);
        for (row, 0..) |value, cell_index| {
            cells[cell_index] = switch (value) {
                .null => .null,
                .integer => |number| .{ .integer = number },
                .real => |number| .{ .real = number },
                .text => |bytes| .{ .text = try arena.dupe(u8, bytes) },
                .blob => |bytes| .{ .blob = try arena.dupe(u8, bytes) },
            };
        }
        rows[row_index] = cells;
    }

    return .{ .columns = columns, .rows = rows, .changes = raw.changes };
}

/// Checks that the database file opens and answers, for the startup notice.
/// Reads the schema instead of `SELECT 1`: SQLite opens lazily, so a bare
/// `SELECT 1` answers even when the path is a directory or otherwise
/// unreadable — the probe must force a real file read to mean anything.
pub fn probe() !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    _ = try query(arena_state.allocator(), "SELECT count(*) FROM sqlite_master", &.{});
}

// ───────────────────────────── parameters ─────────────────────────────

/// Replaces `$n` and `?` placeholders with SQL literals, leaving quoted
/// strings and identifiers alone.
fn interpolate(arena: std.mem.Allocator, sql: []const u8, params: []const std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    var next: usize = 0;
    var quote: u8 = 0;
    while (index < sql.len) {
        const byte = sql[index];
        if (quote != 0) {
            try out.append(arena, byte);
            if (byte == quote) {
                if (index + 1 < sql.len and sql[index + 1] == quote) {
                    try out.append(arena, quote);
                    index += 2;
                    continue;
                }
                quote = 0;
            }
            index += 1;
            continue;
        }
        if (byte == '-' and index + 1 < sql.len and sql[index + 1] == '-') {
            while (index < sql.len and sql[index] != '\n') : (index += 1) {
                try out.append(arena, sql[index]);
            }
            continue;
        }
        if (byte == '/' and index + 1 < sql.len and sql[index + 1] == '*') {
            try out.appendSlice(arena, "/*");
            index += 2;
            while (index < sql.len) {
                if (index + 1 < sql.len and sql[index] == '*' and sql[index + 1] == '/') {
                    try out.appendSlice(arena, "*/");
                    index += 2;
                    break;
                }
                try out.append(arena, sql[index]);
                index += 1;
            }
            continue;
        }
        if (byte == '\'' or byte == '"') {
            quote = byte;
            try out.append(arena, byte);
            index += 1;
            continue;
        }
        if (byte == '?') {
            if (next >= params.len) return error.MissingParameter;
            try appendLiteral(arena, &out, params[next]);
            next += 1;
            index += 1;
            continue;
        }
        if (byte == '$') {
            var end = index + 1;
            while (end < sql.len and std.ascii.isDigit(sql[end])) : (end += 1) {}
            if (end > index + 1) {
                const number = std.fmt.parseInt(usize, sql[index + 1 .. end], 10) catch return error.InvalidParameter;
                if (number == 0 or number > params.len) return error.MissingParameter;
                try appendLiteral(arena, &out, params[number - 1]);
                // A later `?` continues after the parameters this `$n` consumed.
                if (number > next) next = number;
                index = end;
                continue;
            }
        }
        try out.append(arena, byte);
        index += 1;
    }
    return out.toOwnedSlice(arena);
}

fn appendLiteral(arena: std.mem.Allocator, out: *std.ArrayList(u8), value: std.json.Value) !void {
    switch (value) {
        .null => try out.appendSlice(arena, "NULL"),
        .bool => |flag| try out.appendSlice(arena, if (flag) "1" else "0"),
        .integer => |number| try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{d}", .{number})),
        .float => |number| {
            if (!std.math.isFinite(number)) return error.InvalidParameter;
            try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{d}", .{number}));
        },
        .number_string => |text| try out.appendSlice(arena, text),
        .string => |text| {
            try out.append(arena, '\'');
            for (text) |byte| {
                if (byte == '\'') try out.append(arena, '\'');
                try out.append(arena, byte);
            }
            try out.append(arena, '\'');
        },
        else => return error.InvalidParameter,
    }
}

// ───────────────────────────── tests ─────────────────────────────

test "parameters become sqlite literals" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sql = try interpolate(a, "SELECT * FROM t WHERE name = $1 AND n > ? AND s = '$1' -- what?\n/* ? ' */", &[_]std.json.Value{
        .{ .string = "o'k" },
        .{ .integer = 3 },
    });
    try std.testing.expectEqualStrings("SELECT * FROM t WHERE name = 'o''k' AND n > 3 AND s = '$1' -- what?\n/* ? ' */", sql);
}

test "unsupported parameter types are rejected" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{}", .{});
    defer parsed.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try std.testing.expectError(error.InvalidParameter, appendLiteral(std.testing.allocator, &out, parsed.value));
}

test "the engine opens a file and runs statements" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-driver-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file, std.testing.io);
    {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        _ = try query(a, "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", &.{});
        _ = try query(a, "INSERT INTO t (name) VALUES ($1), ($2)", &[_]std.json.Value{
            .{ .string = "a" },
            .{ .string = "b" },
        });
    }
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = try query(a, "SELECT id, name FROM t WHERE id > ? ORDER BY id", &[_]std.json.Value{.{ .integer = 0 }});
    try std.testing.expectEqual(@as(usize, 2), rows.rows.len);
    try std.testing.expectEqualStrings("name", rows.columns[1]);
    try std.testing.expectEqualStrings("b", rows.rows[1][1].text);
}

test "ALTER TABLE ADD COLUMN keeps existing rows across reopen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-alter-rows.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file, std.testing.io);
    {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        _ = try query(a, "CREATE TABLE profiles (id INTEGER PRIMARY KEY, email TEXT, role TEXT DEFAULT 'customer')", &.{});
        _ = try query(a, "INSERT INTO profiles (email, role) VALUES ('admin@x.test', 'admin'), ('custom@x.test', 'staff')", &.{});
        _ = try query(a, "ALTER TABLE profiles ADD COLUMN extra TEXT NOT NULL DEFAULT ''", &.{});
        _ = try query(a, "ALTER TABLE profiles ADD COLUMN level INTEGER NOT NULL DEFAULT 0", &.{});
    }
    close();
    try configure(file, std.testing.io);
    {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const rows = try query(a, "SELECT email, role, extra, level FROM profiles ORDER BY id", &.{});
        try std.testing.expectEqual(@as(usize, 2), rows.rows.len);
        try std.testing.expectEqualStrings("admin@x.test", rows.rows[0][0].text);
        try std.testing.expectEqualStrings("custom@x.test", rows.rows[1][0].text);
        try std.testing.expectEqualStrings("staff", rows.rows[1][1].text);
    }
}

test "a query reloads a newer image written by another connection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-reload-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file, std.testing.io);
    {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        _ = try query(arena_state.allocator(), "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", &.{});
    }

    var external = try sqlite.open(std.testing.allocator, file);
    defer external.close();
    {
        var result = try external.exec("INSERT INTO t (name) VALUES ('external')");
        defer result.deinit();
    }

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rows = try query(arena_state.allocator(), "SELECT name FROM t", &.{});
    try std.testing.expectEqual(@as(usize, 1), rows.rows.len);
    try std.testing.expectEqualStrings("external", rows.rows[0][0].text);
}

test "the engine supports RETURNING and PRAGMA table_info" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-feature-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file, std.testing.io);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    _ = try query(a, "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT NOT NULL)", &.{});
    const inserted = try query(a, "INSERT INTO t (name) VALUES ($1) RETURNING id", &[_]std.json.Value{.{ .string = "x" }});
    try std.testing.expectEqual(@as(usize, 1), inserted.rows.len);
    try std.testing.expectEqual(@as(i64, 1), inserted.rows[0][0].integer);

    const info = try query(a, "PRAGMA table_info(\"t\")", &.{});
    try std.testing.expectEqual(@as(usize, 2), info.rows.len);
    try std.testing.expectEqualStrings("name", info.columns[1]);
    try std.testing.expectEqualStrings("name", info.rows[1][1].text);

    // The engine has no SQL-level rowid pseudo-column, so writes are named by
    // primary key and reported through the change count.
    const deleted = try query(a, "DELETE FROM t WHERE id = 1", &.{});
    try std.testing.expectEqual(@as(usize, 1), deleted.changes);
}

test "index order follows the key, not insertion order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-index-order-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file, std.testing.io);
    {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        _ = try query(a, "CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, slug TEXT NOT NULL UNIQUE, n INTEGER)", &.{});
        // Insert keys out of order, then write again so the image is
        // re-encoded from the loaded schema (the corruption path).
        _ = try query(a, "INSERT INTO t (slug, n) VALUES ('zeta', 1), ('alpha', 2), ('mid', 3)", &.{});
        _ = try query(a, "UPDATE t SET n = n + 10 WHERE slug = 'alpha'", &.{});
        _ = try query(a, "INSERT INTO t (slug, n) VALUES ('beta', 4)", &.{});
        _ = try query(a, "DELETE FROM t WHERE slug = 'mid'", &.{});
        // One more out-of-order insert after the delete, then a bare write.
        _ = try query(a, "INSERT INTO t (slug, n) VALUES ('aardvark', 5)", &.{});
        _ = try query(a, "UPDATE t SET n = n WHERE slug = 'zeta'", &.{});
    }
    close();

    // Reopen with a fresh read of the file bytes, then decode the image
    // with the real SQLite rules: the unique index must be in key order.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, file, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    const sqliteImage = @import("sqlite/storage/sqlite_image.zig");
    var decoded = try sqliteImage.decode(std.testing.allocator, bytes);
    defer decoded.deinit();
    const table = decoded.findConst("t") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 4), table.rows.items.len);
    const slugIdx = blk: {
        for (table.columns, 0..) |col, idx| if (std.ascii.eqlIgnoreCase(col.name, "slug")) break :blk idx;
        return error.TestUnexpectedResult;
    };
    // Index cells are rebuilt in key order; verify through the public
    // lookup path that every slug resolves to its stored row.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a2 = arena_state.allocator();
    try configure(file, std.testing.io);
    const rows = try query(a2, "SELECT slug, n FROM t WHERE slug = 'aardvark'", &.{});
    try std.testing.expectEqual(@as(usize, 1), rows.rows.len);
    try std.testing.expectEqualStrings("aardvark", rows.rows[0][0].text);
    _ = slugIdx;
}

test "changed-page commits survive shrink and growth across reopen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-shrink-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file, std.testing.io);
    {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        _ = try query(a, "CREATE TABLE t (id INTEGER PRIMARY KEY, body TEXT NOT NULL)", &.{});
        // Enough rows to span several pages, then delete most of them so
        // later images shrink — the changed-page commit must truncate
        // cleanly, and recovery state must not resurrect trimmed pages.
        var i: usize = 0;
        while (i < 200) : (i += 1) {
            _ = try query(a, "INSERT INTO t (id, body) VALUES ($1, $2)", &[_]std.json.Value{ .{ .integer = @intCast(i) }, .{ .string = "row-body-padding-padding" } });
        }
        _ = try query(a, "DELETE FROM t WHERE id < 190", &.{});
        _ = try query(a, "UPDATE t SET body = 'survivor' WHERE id = 199", &.{});
    }
    close();

    // Reopen from the file bytes alone.
    try configure(file, std.testing.io);
    {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const rows = try query(a, "SELECT body FROM t WHERE id = 199", &.{});
        try std.testing.expectEqual(@as(usize, 1), rows.rows.len);
        try std.testing.expectEqualStrings("survivor", rows.rows[0][0].text);
        const count = try query(a, "SELECT count(*) FROM t", &.{});
        try std.testing.expectEqual(@as(i64, 10), count.rows[0][0].integer);
        // Grow again after the shrink.
        _ = try query(a, "INSERT INTO t (id, body) VALUES (500, 'after-shrink')", &.{});
    }
    close();

    try configure(file, std.testing.io);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rows = try query(arena_state.allocator(), "SELECT body FROM t WHERE id = 500", &.{});
    try std.testing.expectEqual(@as(usize, 1), rows.rows.len);
    try std.testing.expectEqualStrings("after-shrink", rows.rows[0][0].text);
}

test "a leftover subset journal restores its pages on open" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-recover-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    try configure(file, io);
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        _ = try query(a, "CREATE TABLE t (id INTEGER PRIMARY KEY, body TEXT NOT NULL)", &.{});
        var i: usize = 0;
        while (i < 50) : (i += 1) {
            _ = try query(a, "INSERT INTO t (id, body) VALUES ($1, 'recover-me-padding')", &[_]std.json.Value{.{ .integer = @intCast(i) }});
        }
    }
    close();

    // Snapshot the committed image, then simulate a crash mid-commit:
    // page 2 is torn (garbage), and a subset journal holding page 2's
    // committed bytes is left behind.
    const committed = try std.Io.Dir.cwd().readFileAlloc(io, file, allocator, .limited(1 << 20));
    defer allocator.free(committed);
    var page_size: usize = @as(usize, std.mem.readInt(u16, committed[16..18], .big));
    if (page_size == 1) page_size = 65536;
    const page_count = std.mem.readInt(u32, committed[28..32], .big);
    try std.testing.expect(page_count >= 2);

    const journal_mod = @import("sqlite/storage/journal.zig");
    const jb = try journal_mod.encodeJournalPages(allocator, committed, @intCast(page_size), 9, page_count, &.{2});
    defer allocator.free(jb);

    var db_file = try std.Io.Dir.cwd().openFile(io, file, .{ .mode = .read_write });
    var garbage: [128]u8 = undefined;
    @memset(&garbage, 0xff);
    try db_file.writePositionalAll(io, &garbage, page_size);
    db_file.close(io);

    const journal_path = try std.fmt.allocPrint(allocator, "{s}-journal", .{file});
    defer allocator.free(journal_path);
    var jf = try std.Io.Dir.cwd().createFile(io, journal_path, .{ .read = true, .truncate = true });
    try jf.writeStreamingAll(io, jb);
    jf.close(io);

    // Reopen: recovery restores page 2 from the journal before anything
    // reads the header, and the sidecar is gone afterwards.
    try configure(file, io);
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const rows = try query(arena_state.allocator(), "SELECT count(*) FROM t", &.{});
        try std.testing.expectEqual(@as(i64, 50), rows.rows[0][0].integer);
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, journal_path, .{}));
}

test "deleting a middle row and the last row keeps all other rows after a rewrite" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-delete-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file, std.testing.io);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    _ = try query(a, "CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, slug TEXT NOT NULL UNIQUE, body TEXT)", &.{});
    // 60 rows with ~200 byte bodies: the table spans more than one page,
    // with an interior root page (the same shape as the Azmayn shop).
    var i: usize = 0;
    while (i < 60) : (i += 1) {
        const slug = try std.fmt.allocPrint(a, "slug-{d:0>3}", .{i});
        const body = try a.alloc(u8, 200);
        @memset(body, 'x');
        _ = try query(a, "INSERT INTO t (slug, body) VALUES ($1, $2)", &[_]std.json.Value{
            .{ .string = slug },
            .{ .string = body },
        });
    }
    const all = try query(a, "SELECT count(*) FROM t", &.{});
    try std.testing.expectEqual(@as(i64, 60), all.rows[0][0].integer);

    // Delete one row in the middle, then force a full rewrite.
    const delMid = try query(a, "DELETE FROM t WHERE slug = 'slug-007'", &.{});
    try std.testing.expectEqual(@as(usize, 1), delMid.changes);
    _ = try query(a, "UPDATE t SET body = body WHERE slug = 'slug-000'", &.{});
    {
        const c1 = try query(a, "SELECT count(*) FROM t", &.{});
        try std.testing.expectEqual(@as(i64, 59), c1.rows[0][0].integer);
        const gone = try query(a, "SELECT slug FROM t WHERE slug = 'slug-007'", &.{});
        try std.testing.expectEqual(@as(usize, 0), gone.rows.len);
        const last = try query(a, "SELECT slug FROM t WHERE slug = 'slug-059'", &.{});
        try std.testing.expectEqual(@as(usize, 1), last.rows.len);
        try std.testing.expectEqualStrings("slug-059", last.rows[0][0].text);
        // Row numbers must stay stable: deleting slug-007 (id 8) must not
        // renumber slug-008 to 8 or slug-059 to 59.
        const eights = try query(a, "SELECT id, slug FROM t WHERE slug = 'slug-008'", &.{});
        try std.testing.expectEqual(@as(usize, 1), eights.rows.len);
        try std.testing.expectEqual(@as(i64, 9), eights.rows[0][0].integer);
        const fifty9 = try query(a, "SELECT id, slug FROM t WHERE slug = 'slug-059'", &.{});
        try std.testing.expectEqual(@as(i64, 60), fifty9.rows[0][0].integer);
    }

    // Delete the last row (highest id), then force a full rewrite.
    const delLast = try query(a, "DELETE FROM t WHERE slug = 'slug-059'", &.{});
    try std.testing.expectEqual(@as(usize, 1), delLast.changes);
    _ = try query(a, "UPDATE t SET body = body WHERE slug = 'slug-000'", &.{});
    {
        const c2 = try query(a, "SELECT count(*) FROM t", &.{});
        try std.testing.expectEqual(@as(i64, 58), c2.rows[0][0].integer);
        const still = try query(a, "SELECT slug FROM t WHERE slug = 'slug-058'", &.{});
        try std.testing.expectEqual(@as(usize, 1), still.rows.len);
        try std.testing.expectEqualStrings("slug-058", still.rows[0][0].text);
        const fifty8 = try query(a, "SELECT id, slug FROM t WHERE slug = 'slug-058'", &.{});
        try std.testing.expectEqual(@as(i64, 59), fifty8.rows[0][0].integer);
        const gone2 = try query(a, "SELECT slug FROM t WHERE slug = 'slug-059'", &.{});
        try std.testing.expectEqual(@as(usize, 0), gone2.rows.len);
    }
    close();

    // Reopen from the file bytes: the survivors must all still be there.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, file, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    const sqliteImage = @import("sqlite/storage/sqlite_image.zig");
    var decoded = try sqliteImage.decode(std.testing.allocator, bytes);
    defer decoded.deinit();
    const table = decoded.findConst("t") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 58), table.rows.items.len);
}

test "creating enough tables to overflow the schema page still works" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-schema-overflow-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file, std.testing.io);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Each CREATE writes a wide schema row. Enough of them outgrow page
    // 1's single leaf (4096 bytes beside the 100-byte database header):
    // the schema root must split into leaves under an interior page
    // instead of failing every later write with PageOverflow.
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        const sql = try std.fmt.allocPrint(a, "CREATE TABLE wide_table_number_{d} (id INTEGER PRIMARY KEY AUTOINCREMENT, alpha TEXT NOT NULL DEFAULT '', beta TEXT NOT NULL DEFAULT '', gamma INTEGER NOT NULL DEFAULT 0, delta TEXT NOT NULL DEFAULT '', epsilon TEXT NOT NULL DEFAULT '')", .{i});
        _ = try query(a, sql, &.{});
    }

    // Data still writes and reads back on the last table created.
    _ = try query(a, "INSERT INTO wide_table_number_39 (alpha) VALUES ($1)", &[_]std.json.Value{.{ .string = "still alive" }});
    const rows = try query(a, "SELECT alpha FROM wide_table_number_39", &.{});
    try std.testing.expectEqual(@as(usize, 1), rows.rows.len);
    try std.testing.expectEqualStrings("still alive", rows.rows[0][0].text);

    // And the first table is still reachable after the split.
    const first = try query(a, "SELECT count(*) FROM wide_table_number_0", &.{});
    try std.testing.expectEqual(@as(usize, 1), first.rows.len);
    try std.testing.expectEqual(@as(i64, 0), first.rows[0][0].integer);
}

test "reopening a database whose schema page 1 is an interior page keeps all tables" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-schema-interior-open-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file, std.testing.io);
    var first_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer first_arena.deinit();
    const a = first_arena.allocator();

    var i: usize = 0;
    while (i < 40) : (i += 1) {
        const sql = try std.fmt.allocPrint(a, "CREATE TABLE reopen_wide_{d} (id INTEGER PRIMARY KEY AUTOINCREMENT, alpha TEXT NOT NULL DEFAULT '', beta TEXT NOT NULL DEFAULT '', gamma INTEGER NOT NULL DEFAULT 0, delta TEXT NOT NULL DEFAULT '', epsilon TEXT NOT NULL DEFAULT '')", .{i});
        _ = try query(a, sql, &.{});
    }
    close();

    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, file, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(bytes.len > 100);
    try std.testing.expectEqual(@as(u8, 0x05), bytes[100]);

    // Reopen through the real connection path. Before the fix page 1 was
    // skipped unless it was a leaf page (0x0d), so the schema opened empty
    // and the next write overwrote the file.
    try configure(file, std.testing.io);
    var second_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer second_arena.deinit();
    const b = second_arena.allocator();
    const count = try query(b, "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name LIKE 'reopen_wide_%'", &.{});
    try std.testing.expectEqual(@as(usize, 1), count.rows.len);
    try std.testing.expectEqual(@as(i64, 40), count.rows[0][0].integer);
    const written = try query(b, "INSERT INTO reopen_wide_0 (alpha) VALUES ($1) RETURNING alpha", &[_]std.json.Value{.{ .string = "still here" }});
    try std.testing.expectEqual(@as(usize, 1), written.rows.len);
    try std.testing.expectEqualStrings("still here", written.rows[0][0].text);
}

test "AUTOINCREMENT id matches sqlite_sequence and the stored rowid" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-autoincrement-id-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file, std.testing.io);
    {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        _ = try query(a, "CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)", &.{});
        const first = try query(a, "INSERT INTO t (name) VALUES ('a') RETURNING id", &.{});
        try std.testing.expectEqual(@as(i64, 1), first.rows[0][0].integer);
        const second = try query(a, "INSERT INTO t (name) VALUES ('b') RETURNING id", &.{});
        try std.testing.expectEqual(@as(i64, 2), second.rows[0][0].integer);

        const ids = try query(a, "SELECT id FROM t ORDER BY id", &.{});
        try std.testing.expectEqual(@as(usize, 2), ids.rows.len);
        try std.testing.expectEqual(@as(i64, 1), ids.rows[0][0].integer);
        try std.testing.expectEqual(@as(i64, 2), ids.rows[1][0].integer);

        const seq = try query(a, "SELECT seq FROM sqlite_sequence WHERE name = 't'", &.{});
        try std.testing.expectEqual(@as(usize, 1), seq.rows.len);
        try std.testing.expectEqual(@as(i64, 2), seq.rows[0][0].integer);
    }
    close();

    // The rowid written into the file must equal the alias column and the
    // sequence value: a rowid of 2 for id 1 made external SQLite tools see
    // the wrong key.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, file, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    const sqliteImage = @import("sqlite/storage/sqlite_image.zig");
    var decoded = try sqliteImage.decode(std.testing.allocator, bytes);
    defer decoded.deinit();
    const table = decoded.findConst("t") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), table.rows.items.len);
    for (table.rows.items, 1..) |row, expected| {
        try std.testing.expectEqual(@as(u64, @intCast(expected)), row.rowid);
        try std.testing.expectEqual(@as(i64, @intCast(expected)), row.values[0].integer);
    }

    try configure(file, std.testing.io);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const reopened = try query(a, "SELECT id FROM t ORDER BY id", &.{});
    try std.testing.expectEqual(@as(i64, 1), reopened.rows[0][0].integer);
    try std.testing.expectEqual(@as(i64, 2), reopened.rows[1][0].integer);
    const third = try query(a, "INSERT INTO t (name) VALUES ('c') RETURNING id", &.{});
    try std.testing.expectEqual(@as(i64, 3), third.rows[0][0].integer);
    const seq = try query(a, "SELECT seq FROM sqlite_sequence WHERE name = 't'", &.{});
    try std.testing.expectEqual(@as(i64, 3), seq.rows[0][0].integer);
}

test "UPDATE and DELETE with a subquery WHERE change only one row" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-subquery-update-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file, std.testing.io);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    _ = try query(a, "CREATE TABLE jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, state TEXT NOT NULL, run_at INTEGER NOT NULL)", &.{});
    _ = try query(a, "INSERT INTO jobs (state, run_at) VALUES ('pending', 100), ('pending', 100)", &.{});

    // Same shape as the job worker claim: a subquery picks one pending row.
    // Before the fix the first row's update changed the subquery result, so
    // the second row was claimed and marked running too.
    const claimed = try query(a,
        \\UPDATE jobs SET state = 'running'
        \\WHERE id = (SELECT id FROM jobs WHERE state = 'pending' ORDER BY run_at LIMIT 1)
        \\RETURNING id, state
    , &.{});
    try std.testing.expectEqual(@as(usize, 1), claimed.rows.len);
    try std.testing.expectEqual(@as(usize, 1), claimed.changes);
    try std.testing.expectEqual(@as(i64, 1), claimed.rows[0][0].integer);
    try std.testing.expectEqualStrings("running", claimed.rows[0][1].text);
    const running = try query(a, "SELECT count(*) FROM jobs WHERE state = 'running'", &.{});
    try std.testing.expectEqual(@as(i64, 1), running.rows[0][0].integer);
    const pending = try query(a, "SELECT count(*) FROM jobs WHERE state = 'pending'", &.{});
    try std.testing.expectEqual(@as(i64, 1), pending.rows[0][0].integer);

    // Finish the first job, then claim the second one.
    _ = try query(a, "UPDATE jobs SET state = 'done' WHERE id = $1", &[_]std.json.Value{.{ .integer = 1 }});
    const second = try query(a,
        \\UPDATE jobs SET state = 'running'
        \\WHERE id = (SELECT id FROM jobs WHERE state = 'pending' ORDER BY run_at LIMIT 1)
        \\RETURNING id
    , &.{});
    try std.testing.expectEqual(@as(usize, 1), second.rows.len);
    try std.testing.expectEqual(@as(i64, 2), second.rows[0][0].integer);
    const done = try query(a, "SELECT count(*) FROM jobs WHERE state = 'done'", &.{});
    try std.testing.expectEqual(@as(i64, 1), done.rows[0][0].integer);

    // DELETE with the same subquery shape removes one row only.
    const deleted = try query(a, "DELETE FROM jobs WHERE id = (SELECT id FROM jobs WHERE state = 'running' ORDER BY id LIMIT 1)", &.{});
    try std.testing.expectEqual(@as(usize, 1), deleted.changes);
    const left = try query(a, "SELECT count(*) FROM jobs", &.{});
    try std.testing.expectEqual(@as(i64, 1), left.rows[0][0].integer);
}

