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
const connection_allocator = std.heap.page_allocator;

/// Points the driver at a database file. An open connection to a previous path
/// is closed first.
pub fn configure(path: []const u8, _ : std.Io) !void {
    if (path.len == 0) return error.InvalidDatabasePath;
    const copy = try connection_allocator.dupe(u8, path);
    lock();
    defer mutex.unlock();
    closeLocked();
    if (database_path) |old| connection_allocator.free(old);
    database_path = copy;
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
    // Walk the path components manually so intermediate directories are
    // created in the same call the rest of the framework uses to open a
    // directory. Zig's `std.Io.Dir.makePath` does not exist on this target.
    var it = std.fs.path.pathIterator(path);
    _ = it.next();
    while (it.next()) |segment| {
        const name = segment orelse return error.InvalidDatabasePath;
        _ = std.Io.Dir.cwd().openDir(std.Io.Dir.cwd(), name, .{ .iterate = false }) catch {
            std.Io.Dir.cwd().makeDir(std.Io.Dir.cwd(), name) catch { _ = std.Io.Dir.cwd().openDir(std.Io.Dir.cwd(), name, .{ .iterate = false }) catch {} };
        };
    }

    if (database_path) |db_path| {
        const dirs = std.fs.path.dirname(db_path);
        if (dirs.len > 0) {
            var dir_it = std.fs.path.pathIterator(dirs);
            while (dir_it.next()) |component| {
                const dir_name = component orelse return error.InvalidDatabasePath;
                std.Io.Dir.cwd().openDir(std.Io.Dir.cwd(), dir_name, .{ .iterate = false }) catch {
                    std.Io.Dir.cwd().makeDir(std.Io.Dir.cwd(), dir_name) catch { _ = std.Io.Dir.cwd().openDir(std.Io.Dir.cwd(), dir_name, .{ .iterate = false }) catch {} };
                };
            }
        }
    }

    const path = database_path orelse return error.InvalidDatabasePath;
    if (connection) |conn| {
        if (!conn.hasActiveTransaction() and conn.changedOnDisk()) {
            // Drop the stale image without persisting it over the newer file.
            conn.closeDiscarding();
            connection = null;
        }
        if (connection) |current| return current;
    }
    const conn = try sqlite.open(connection_allocator, path);
    connection = conn;
    return conn;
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
pub fn probe() !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    _ = try query(arena_state.allocator(), "SELECT 1", &.{});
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
        .float => |number| try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{d}", .{number})),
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
    const sql = try interpolate(a, "SELECT * FROM t WHERE name = $1 AND n > ? AND s = '$1'", &[_]std.json.Value{
        .{ .string = "o'k" },
        .{ .integer = 3 },
    });
    try std.testing.expectEqualStrings("SELECT * FROM t WHERE name = 'o''k' AND n > 3 AND s = '$1'", sql);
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

    try configure(file);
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

test "a query reloads a newer image written by another connection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-reload-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file);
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

    try configure(file);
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



fn openLocked() !*sqlite.Connection {
    const path = database_path orelse return error.DatabaseNotConfigured;
    if (connection) |conn| {
        if (!conn.hasActiveTransaction() and conn.changedOnDisk()) {
            // Drop the stale image without persisting it over the newer file.
            conn.closeDiscarding();
            connection = null;
        }
        if (connection) |current| return current;
    }
    const conn = try sqlite.open(connection_allocator, path);
    connection = conn;
    return conn;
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
pub fn probe() !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    _ = try query(arena_state.allocator(), "SELECT 1", &.{});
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
        .float => |number| try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{d}", .{number})),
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
    const sql = try interpolate(a, "SELECT * FROM t WHERE name = $1 AND n > ? AND s = '$1'", &[_]std.json.Value{
        .{ .string = "o'k" },
        .{ .integer = 3 },
    });
    try std.testing.expectEqualStrings("SELECT * FROM t WHERE name = 'o''k' AND n > 3 AND s = '$1'", sql);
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

    try configure(file);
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

test "a query reloads a newer image written by another connection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/sqlite-reload-test.db", .{tmp.sub_path});
    defer std.testing.allocator.free(file);
    defer close();

    try configure(file);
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

    try configure(file);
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
