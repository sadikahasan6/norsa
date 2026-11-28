//! `ns db:studio` — a local browser for the project's database: Postgres, or a
//! SQLite file when the project configures one.
//!
//! It serves a single page on its own port (4983 by default) with a schema
//! tree, a row browser with paging, sorting, filtering, inline editing and
//! deletion, a structure view (columns, indexes, foreign keys) and a SQL
//! console that runs anything the configured role can run.
//!
//! The page and its API are served from this file only: no build step, no
//! node_modules, no second toolchain. All queries go through `db.zig`, the
//! same client `query(sql, params)` uses, so the studio sees exactly the
//! database the app does.
//!
//! It binds `127.0.0.1` and nothing else. It is a development tool with write
//! access: anyone who can reach the port can change rows, so it must stay on
//! the machine the developer is sitting at.

const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const db = @import("db.zig");
const request_body = @import("body.zig");

/// Drizzle Studio's port, so the muscle memory carries over. `--port` changes
/// it when something else already owns it.
pub const default_port: u16 = 4983;

/// A SQL console request may be larger than a page query.
const max_body: usize = 1024 * 1024;

/// One row-browser page. Deep enough to be useful, small enough that a wide
/// table still renders quickly.
const max_page_rows: usize = 500;

const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json; charset=utf-8" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
};

const page_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/html; charset=utf-8" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
    .{ .name = "referrer-policy", .value = "no-referrer" },
};

/// Whether the project configured a database. The studio shows a setup guide
/// instead of trying to connect when this is false.
var db_configured: bool = true;

pub fn serve(io: Io, port: u16, configured: bool) !void {
    db_configured = configured;
    const address = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch |err| {
        std.debug.print("\x1b[31mInvalid studio port {d}: {}\x1b[0m\n", .{ port, err });
        return err;
    };

    var server = address.listen(io, .{ .reuse_address = true }) catch |err| {
        if (err == error.AddressInUse) {
            std.debug.print("\x1b[31mPort {d} is already in use. Start the studio with another port:\x1b[0m\n  ns db:studio --port 4984\n", .{port});
        }
        return err;
    };
    defer server.deinit(io);

    std.debug.print("\x1b[32mNorsa DB Studio\x1b[0m 🌿️\nOpen http://127.0.0.1:{d}/ (Ctrl+C to stop)\n", .{port});

    while (true) {
        const stream = server.accept(io) catch |err| {
            std.debug.print("\x1b[31mstudio connection error: {}\x1b[0m\n", .{err});
            continue;
        };
        const thread = std.Thread.spawn(.{}, serveConnection, .{ io, stream }) catch |err| {
            std.debug.print("\x1b[31mstudio connection error: {}\x1b[0m\n", .{err});
            serveConnection(io, stream);
            continue;
        };
        thread.detach();
    }
}

fn serveConnection(io: Io, stream: Io.net.Stream) void {
    handleConnection(io, stream) catch |err| {
        std.debug.print("\x1b[31mstudio request error: {}\x1b[0m\n", .{err});
    };
}

fn handleConnection(io: Io, stream: Io.net.Stream) !void {
    defer stream.close(io);

    var reader_buf: [8192]u8 = undefined;
    var writer_buf: [8192]u8 = undefined;
    var reader_impl = stream.reader(io, &reader_buf);
    var writer_impl = stream.writer(io, &writer_buf);

    var http_server = std.http.Server.init(&reader_impl.interface, &writer_impl.interface);
    while (true) {
        var request = http_server.receiveHead() catch |err| {
            if (err == error.HttpConnectionClosing) return;
            return err;
        };
        const persistent = request.head.keep_alive;
        route(io, &request) catch |err| {
            const message = std.fmt.allocPrint(std.heap.page_allocator, "{{\"error\":\"{s}\"}}", .{@errorName(err)}) catch return;
            defer std.heap.page_allocator.free(message);
            request.respond(message, .{ .status = .internal_server_error, .extra_headers = &json_headers }) catch return;
        };
        if (!persistent) return;
    }
}

fn route(io: Io, request: *std.http.Server.Request) !void {
    const allocator = std.heap.page_allocator;
    const target = request.head.target;
    const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    const path = target[0..path_end];

    if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html")) {
        if (!db_configured) {
            return request.respond(welcome_html, .{ .extra_headers = &page_headers });
        }
        return request.respond(page_html, .{ .extra_headers = &page_headers });
    }
    if (std.mem.eql(u8, path, "/logo.png")) {
        return request.respond(studio_logo, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "image/png" },
                .{ .name = "cache-control", .value = "public, max-age=86400" },
            },
        });
    }
    if (std.mem.eql(u8, path, "/favicon.svg")) {
        return request.respond(favicon_svg, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "image/svg+xml" },
                .{ .name = "cache-control", .value = "public, max-age=86400" },
            },
        });
    }

    if (std.mem.eql(u8, path, "/api/info")) {
        return respondJsonResult(request, apiInfo(io, allocator));
    }
    if (std.mem.eql(u8, path, "/api/schema")) {
        return respondJsonResult(request, apiSchema(io, allocator));
    }
    if (std.mem.eql(u8, path, "/api/rows")) {
        return respondJsonResult(request, apiRows(io, allocator, target));
    }
    if (std.mem.eql(u8, path, "/api/query")) {
        const body = try readBody(allocator, request);
        defer allocator.free(body);
        return respondJsonResult(request, apiQuery(io, allocator, body));
    }
    if (std.mem.eql(u8, path, "/api/rows/update") or
        std.mem.eql(u8, path, "/api/rows/delete") or
        std.mem.eql(u8, path, "/api/rows/insert"))
    {
        if (request.head.method != .POST) return request.respond("method not allowed\n", .{ .status = .method_not_allowed });
        const body = try readBody(allocator, request);
        defer allocator.free(body);
        return respondJsonResult(request, apiMutate(io, allocator, path, body));
    }

    try request.respond("Not found\n", .{ .status = .not_found });
}

fn respondJsonResult(request: *std.http.Server.Request, result: anyerror![]u8) !void {
    const allocator = std.heap.page_allocator;
    const body = result catch |err| {
        const message = try errorJsonAlloc(allocator, err);
        defer allocator.free(message);
        return request.respond(message, .{ .status = .bad_gateway, .extra_headers = &json_headers });
    };
    defer allocator.free(body);
    try request.respond(body, .{ .extra_headers = &json_headers });
}

fn errorJsonAlloc(allocator: std.mem.Allocator, err: anyerror) ![]u8 {
    const detail = if (db.last_error.len > 0) db.last_error else @errorName(err);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"error\":");
    try db.appendJsonString(allocator, &out, detail);
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

fn readBody(allocator: std.mem.Allocator, request: *std.http.Server.Request) ![]u8 {
    return request_body.readAlloc(allocator, request, max_body);
}

// ───────────────────────────── API ─────────────────────────────

fn run(io: Io, allocator: std.mem.Allocator, sql: []const u8) !db.PgResult {
    var read_buf: [16384]u8 = undefined;
    db.last_error = "";
    return db.pgQuery(io, allocator, sql, &.{}, &read_buf);
}

fn apiInfo(io: Io, allocator: std.mem.Allocator) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    if (db.engine == .sqlite) return sqliteInfoJson(io, allocator);

    const result = try run(io, a, "SELECT version() AS version, current_database() AS database, " ++
        "current_user AS username, coalesce(inet_server_addr()::text, 'local') AS host, " ++
        "coalesce(inet_server_port()::text, '') AS port, " ++
        "pg_size_pretty(pg_database_size(current_database())) AS size");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{");
    if (result.rows.len > 0) {
        const row = result.rows[0];
        for (row, 0..) |cell, index| {
            if (index > 0) try out.append(allocator, ',');
            try db.appendJsonString(allocator, &out, result.cols[index].name);
            try out.append(allocator, ':');
            try appendCell(allocator, &out, cell);
        }
    }
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

/// `/api/info` for SQLite: the file is the database, so there is no server
/// address to report.
fn sqliteInfoJson(io: Io, allocator: std.mem.Allocator) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var version: []const u8 = "SQLite";
    if (run(io, a, "SELECT sqlite_version() AS version")) |result| {
        if (result.rows.len > 0 and result.rows[0].len > 0) version = plainText(result.rows[0][0]);
    } else |_| {}

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"version\":");
    try db.appendJsonString(allocator, &out, version);
    try out.appendSlice(allocator, ",\"database\":");
    try db.appendJsonString(allocator, &out, db.sqlitePath());
    try out.appendSlice(allocator, ",\"username\":\"sqlite\",\"host\":\"file\",\"port\":\"\",\"size\":\"\"}");
    return out.toOwnedSlice(allocator);
}

/// The schema tree for SQLite, in the same four tables the Postgres queries
/// produce. SQLite keeps its catalogue in `sqlite_master` and describes a table
/// through `PRAGMA`, so this walks each table instead of querying a catalogue.
fn sqliteSchemaJson(io: Io, allocator: std.mem.Allocator) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const objects = try run(io, a, "SELECT 'main' AS schema, name AS name, CASE type WHEN 'view' THEN 'v' ELSE 'r' END AS kind, " ++
        "0 AS est_rows, 0 AS bytes, '' AS comment FROM sqlite_master " ++
        "WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY name");

    var column_rows: std.ArrayList([]db.PgCell) = .empty;
    var fk_rows: std.ArrayList([]db.PgCell) = .empty;
    for (objects.rows) |object| {
        if (object.len < 2) continue;
        const table_name = plainText(object[1]);
        var ident: std.ArrayList(u8) = .empty;
        try appendIdent(a, &ident, table_name);

        const info = run(io, a, try std.fmt.allocPrint(a, "PRAGMA table_info({s})", .{ident.items})) catch continue;
        for (info.rows) |row| {
            if (row.len < 6) continue;
            const cells = try a.alloc(db.PgCell, 7);
            cells[0] = .{ .text = try a.dupe(u8, "main") };
            cells[1] = .{ .text = try a.dupe(u8, table_name) };
            cells[2] = .{ .text = try a.dupe(u8, plainText(row[1])) };
            cells[3] = .{ .text = try a.dupe(u8, plainText(row[2])) };
            const not_null = switch (row[3]) {
                .integer => |value| value != 0,
                else => false,
            };
            const primary_key = switch (row[5]) {
                .integer => |value| value > 0,
                else => false,
            };
            // `INTEGER PRIMARY KEY` is implicitly NOT NULL even though SQLite
            // reports `notnull = 0` for the column.
            cells[4] = .{ .boolean = !not_null and !primary_key };
            cells[5] = .{ .text = try a.dupe(u8, plainText(row[4])) };
            cells[6] = .{ .boolean = primary_key };
            try column_rows.append(a, cells);
        }

        const fks = run(io, a, try std.fmt.allocPrint(a, "PRAGMA foreign_key_list({s})", .{ident.items})) catch continue;
        for (fks.rows) |row| {
            if (row.len < 5) continue;
            const from_column = plainText(row[3]);
            const to_table = plainText(row[2]);
            const to_column = plainText(row[4]);
            const definition = if (to_column.len > 0)
                try std.fmt.allocPrint(a, "FOREIGN KEY ({s}) REFERENCES {s}({s})", .{ from_column, to_table, to_column })
            else
                try std.fmt.allocPrint(a, "FOREIGN KEY ({s}) REFERENCES {s}", .{ from_column, to_table });
            const cells = try a.alloc(db.PgCell, 4);
            cells[0] = .{ .text = try a.dupe(u8, "main") };
            cells[1] = .{ .text = try a.dupe(u8, table_name) };
            cells[2] = .{ .text = try std.fmt.allocPrint(a, "fk_{s}_{s}", .{ table_name, plainText(row[0]) }) };
            cells[3] = .{ .text = try a.dupe(u8, definition) };
            try fk_rows.append(a, cells);
        }
    }

    const indexes = try run(io, a, "SELECT 'main' AS schema, tbl_name AS table_name, name AS name, sql AS definition " ++
        "FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL ORDER BY tbl_name, name");

    const columns = try resultOf(a, &.{ "schema", "table_name", "name", "type", "nullable", "default_value", "primary_key" }, column_rows.items);
    const foreign_keys = try resultOf(a, &.{ "schema", "table_name", "name", "definition" }, fk_rows.items);
    return schemaJson(allocator, objects, columns, indexes, foreign_keys);
}

/// Builds a result whose column names and cell types are known up front, so
/// rows assembled in Zig can use the same JSON writer as query results.
fn resultOf(a: std.mem.Allocator, names: []const []const u8, rows: []const []db.PgCell) !db.PgResult {
    const cols = try a.alloc(db.PgCol, names.len);
    for (names, 0..) |name, index| {
        const typ: u32 = if (rows.len > 0 and index < rows[0].len) switch (rows[0][index]) {
            .boolean => 16,
            .integer => 20,
            .real => 701,
            else => 25,
        } else 25;
        cols[index] = .{ .name = try a.dupe(u8, name), .typ = typ };
    }
    return .{ .cols = cols, .rows = try a.dupe([]db.PgCell, rows) };
}

fn plainText(cell: db.PgCell) []const u8 {
    return switch (cell) {
        .text => |value| value,
        else => "",
    };
}

fn apiSchema(io: Io, allocator: std.mem.Allocator) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    if (db.engine == .sqlite) return sqliteSchemaJson(io, allocator);

    const objects = try run(io, a, "SELECT n.nspname AS schema, c.relname AS name, c.relkind::text AS kind, " ++
        "GREATEST(c.reltuples, 0)::bigint AS est_rows, " ++
        "pg_total_relation_size(c.oid) AS bytes, " ++
        "coalesce(obj_description(c.oid, 'pg_class'), '') AS comment " ++
        "FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace " ++
        "WHERE c.relkind IN ('r','p','v','m','f') " ++
        "AND n.nspname NOT IN ('pg_catalog','information_schema') " ++
        "ORDER BY n.nspname, c.relname");

    const columns = try run(io, a, "SELECT n.nspname AS schema, c.relname AS table_name, a.attname AS name, " ++
        "format_type(a.atttypid, a.atttypmod) AS type, NOT a.attnotnull AS nullable, " ++
        "coalesce(pg_get_expr(d.adbin, d.adrelid), '') AS default_value, " ++
        "EXISTS (SELECT 1 FROM pg_constraint p WHERE p.conrelid = c.oid AND p.contype = 'p' " ++
        "AND a.attnum = ANY(p.conkey)) AS primary_key " ++
        "FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid " ++
        "JOIN pg_namespace n ON n.oid = c.relnamespace " ++
        "LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum " ++
        "WHERE a.attnum > 0 AND NOT a.attisdropped AND c.relkind IN ('r','p','v','m','f') " ++
        "AND n.nspname NOT IN ('pg_catalog','information_schema') " ++
        "ORDER BY n.nspname, c.relname, a.attnum");

    const indexes = try run(io, a, "SELECT schemaname AS schema, tablename AS table_name, indexname AS name, indexdef AS definition " ++
        "FROM pg_indexes WHERE schemaname NOT IN ('pg_catalog','information_schema') " ++
        "ORDER BY schemaname, tablename, indexname");

    const foreign_keys = try run(io, a, "SELECT n.nspname AS schema, c.relname AS table_name, con.conname AS name, " ++
        "pg_get_constraintdef(con.oid) AS definition " ++
        "FROM pg_constraint con JOIN pg_class c ON c.oid = con.conrelid " ++
        "JOIN pg_namespace n ON n.oid = c.relnamespace " ++
        "WHERE con.contype = 'f' AND n.nspname NOT IN ('pg_catalog','information_schema') " ++
        "ORDER BY n.nspname, c.relname, con.conname");

    return schemaJson(allocator, objects, columns, indexes, foreign_keys);
}

/// The four-part schema payload the page expects, shared by both engines.
fn schemaJson(
    allocator: std.mem.Allocator,
    objects: db.PgResult,
    columns: db.PgResult,
    indexes: db.PgResult,
    foreign_keys: db.PgResult,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"objects\":");
    try appendRowsJson(allocator, &out, objects);
    try out.appendSlice(allocator, ",\"columns\":");
    try appendRowsJson(allocator, &out, columns);
    try out.appendSlice(allocator, ",\"indexes\":");
    try appendRowsJson(allocator, &out, indexes);
    try out.appendSlice(allocator, ",\"foreign_keys\":");
    try appendRowsJson(allocator, &out, foreign_keys);
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

/// A SQLite row has no `ctid`, so the browser panel carries the primary key
/// values it loaded as a JSON object and this turns that back into a WHERE
/// clause.
fn appendIdentityWhere(a: std.mem.Allocator, out: *std.ArrayList(u8), identity: []const u8, sqlite: bool) !void {
    if (!sqlite) {
        try out.appendSlice(a, " WHERE ctid = ");
        try appendStringLiteral(a, out, identity);
        try out.appendSlice(a, "::tid");
        return;
    }
    const parsed = std.json.parseFromSlice(std.json.Value, a, identity, .{}) catch return error.MissingRow;
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return error.MissingRow,
    };
    if (object.count() == 0) return error.MissingRow;
    try out.appendSlice(a, " WHERE ");
    var iterator = object.iterator();
    var first = true;
    while (iterator.next()) |entry| {
        if (!first) try out.appendSlice(a, " AND ");
        first = false;
        try appendIdent(a, out, entry.key_ptr.*);
        try out.appendSlice(a, " = ");
        try appendJsonLiteral(a, out, entry.value_ptr.*);
    }
}

/// The primary key columns of a SQLite table, in table order.
fn sqlitePrimaryKeys(io: Io, a: std.mem.Allocator, table: []const u8) ![]const []const u8 {
    var ident: std.ArrayList(u8) = .empty;
    try appendIdent(a, &ident, table);
    const info = run(io, a, try std.fmt.allocPrint(a, "PRAGMA table_info({s})", .{ident.items})) catch return &[_][]const u8{};
    var names: std.ArrayList([]const u8) = .empty;
    for (info.rows) |row| {
        if (row.len < 6) continue;
        const position = switch (row[5]) {
            .integer => |value| value,
            else => 0,
        };
        if (position > 0) try names.append(a, try a.dupe(u8, plainText(row[1])));
    }
    return names.items;
}

/// Adds the `_ctid` column SQLite tables otherwise lack, holding the primary
/// key values as JSON so a later update or delete can name the same row.
fn withRowIdentity(a: std.mem.Allocator, source: db.PgResult, primary_keys: []const []const u8) !db.PgResult {
    if (primary_keys.len == 0) return source;
    const indices = try a.alloc(usize, primary_keys.len);
    for (primary_keys, 0..) |name, index| {
        indices[index] = for (source.cols, 0..) |col, column_index| {
            if (std.mem.eql(u8, col.name, name)) break column_index;
        } else return source;
    }

    const cols = try a.alloc(db.PgCol, source.cols.len + 1);
    cols[0] = .{ .name = try a.dupe(u8, "_ctid"), .typ = 25 };
    for (source.cols, 0..) |col, index| cols[index + 1] = col;

    const rows = try a.alloc(db.PgRow, source.rows.len);
    for (source.rows, 0..) |row, row_index| {
        var encoded: std.ArrayList(u8) = .empty;
        try encoded.append(a, '{');
        for (indices, 0..) |column, key_index| {
            if (key_index > 0) try encoded.append(a, ',');
            try db.appendJsonString(a, &encoded, primary_keys[key_index]);
            try encoded.append(a, ':');
            if (column < row.len) {
                try appendCell(a, &encoded, row[column]);
            } else {
                try encoded.appendSlice(a, "null");
            }
        }
        try encoded.append(a, '}');

        const cells = try a.alloc(db.PgCell, row.len + 1);
        cells[0] = .{ .text = try a.dupe(u8, encoded.items) };
        for (row, 0..) |cell, index| cells[index + 1] = cell;
        rows[row_index] = cells;
    }
    return .{ .cols = cols, .rows = rows, .changes = source.changes };
}

fn apiRows(io: Io, allocator: std.mem.Allocator, target: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const schema = (try queryParam(a, target, "schema")) orelse return error.MissingTable;
    const table = (try queryParam(a, target, "table")) orelse return error.MissingTable;
    const limit_text = (try queryParam(a, target, "limit")) orelse "50";
    const page_text = (try queryParam(a, target, "page")) orelse "0";
    const sort = try queryParam(a, target, "sort");
    const dir_text = (try queryParam(a, target, "dir")) orelse "asc";
    const where = try queryParam(a, target, "where");

    const limit = std.math.clamp(std.fmt.parseInt(usize, limit_text, 10) catch 50, 1, max_page_rows);
    const page = std.fmt.parseInt(usize, page_text, 10) catch 0;
    const offset = page * limit;
    const dir = if (std.ascii.eqlIgnoreCase(dir_text, "desc")) "DESC" else "ASC";

    var from: std.ArrayList(u8) = .empty;
    try appendIdent(a, &from, schema);
    try from.append(a, '.');
    try appendIdent(a, &from, table);
    if (where) |clause| {
        const trimmed = std.mem.trim(u8, clause, " \t\r\n");
        if (trimmed.len > 0) {
            try from.appendSlice(a, " WHERE (");
            try from.appendSlice(a, trimmed);
            try from.append(a, ')');
        }
    }

    // Postgres names a row with `ctid`. SQLite's rowid pseudo-column cannot be
    // selected or filtered by this engine, so a SQLite row is named by its
    // primary key instead and reported in the same `_ctid` column; the browser
    // panel needs no engine-specific branch.
    const sqlite = db.engine == .sqlite;
    const primary_keys = if (sqlite) try sqlitePrimaryKeys(io, a, table) else &[_][]const u8{};

    var data_sql: std.ArrayList(u8) = .empty;
    try data_sql.appendSlice(a, "SELECT ");
    try data_sql.appendSlice(a, if (sqlite) "* FROM " else "ctid::text AS _ctid, * FROM ");
    try data_sql.appendSlice(a, from.items);
    if (sort) |column| {
        if (column.len > 0) {
            try data_sql.appendSlice(a, " ORDER BY ");
            try appendIdent(a, &data_sql, column);
            try data_sql.append(a, ' ');
            try data_sql.appendSlice(a, dir);
        }
    } else if (sqlite) {
        if (primary_keys.len > 0) {
            try data_sql.appendSlice(a, " ORDER BY ");
            try appendIdent(a, &data_sql, primary_keys[0]);
        }
    } else {
        try data_sql.appendSlice(a, " ORDER BY ctid");
    }
    try data_sql.appendSlice(a, try std.fmt.allocPrint(a, " LIMIT {d} OFFSET {d}", .{ limit, offset }));

    var has_ctid = true;
    var data = run(io, a, data_sql.items) catch |err| blk: {
        // Postgres views and foreign tables have no `ctid`. SQLite never
        // selects one, so a failure there is a real error, not a retry.
        if (sqlite or err != error.ServerError) return err;
        has_ctid = false;
        var fallback: std.ArrayList(u8) = .empty;
        try fallback.appendSlice(a, "SELECT * FROM ");
        try fallback.appendSlice(a, from.items);
        if (sort) |column| {
            if (column.len > 0) {
                try fallback.appendSlice(a, " ORDER BY ");
                try appendIdent(a, &fallback, column);
                try fallback.append(a, ' ');
                try fallback.appendSlice(a, dir);
            }
        }
        try fallback.appendSlice(a, try std.fmt.allocPrint(a, " LIMIT {d} OFFSET {d}", .{ limit, offset }));
        break :blk try run(io, a, fallback.items);
    };
    if (sqlite) {
        data = try withRowIdentity(a, data, primary_keys);
        has_ctid = primary_keys.len > 0;
    }

    const count = try run(io, a, try std.fmt.allocPrint(a, "SELECT count(*) AS total FROM {s}", .{from.items}));
    const total: i64 = if (count.rows.len > 0 and count.rows[0].len > 0) switch (count.rows[0][0]) {
        .integer => |value| value,
        .text => |text| std.fmt.parseInt(i64, text, 10) catch 0,
        else => 0,
    } else 0;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"columns\":[");
    for (data.cols, 0..) |column, index| {
        if (index > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"name\":");
        try db.appendJsonString(allocator, &out, column.name);
        try out.appendSlice(allocator, ",\"type\":");
        try db.appendJsonString(allocator, &out, typeName(column.typ));
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "],\"rows\":");
    try appendRowsJson(allocator, &out, data);
    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, ",\"total\":{d},\"page\":{d},\"limit\":{d},\"ctid\":{s}}}", .{ total, page, limit, if (has_ctid) "true" else "false" }));
    return out.toOwnedSlice(allocator);
}

fn apiQuery(io: Io, allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch return error.InvalidJson;
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidJson,
    };
    const sql_value = object.get("sql") orelse return error.MissingSql;
    const sql = switch (sql_value) {
        .string => |text| text,
        else => return error.MissingSql,
    };
    const trimmed = std.mem.trim(u8, sql, " \t\r\n");
    if (trimmed.len == 0) return error.MissingSql;

    var read_buf: [16384]u8 = undefined;
    db.last_error = "";
    const started = std.Io.Timestamp.now(io, .awake);
    const result = db.pgQuery(io, a, trimmed, &.{}, &read_buf) catch |err| {
        return errorJsonAlloc(allocator, err);
    };
    const elapsed = std.Io.Timestamp.durationTo(started, std.Io.Timestamp.now(io, .awake));

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const milliseconds = @divTrunc(elapsed.nanoseconds, std.time.ns_per_ms);
    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{{\"elapsed_ms\":{d},\"columns\":[", .{milliseconds}));
    for (result.cols, 0..) |column, index| {
        if (index > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"name\":");
        try db.appendJsonString(allocator, &out, column.name);
        try out.appendSlice(allocator, ",\"type\":");
        try db.appendJsonString(allocator, &out, typeName(column.typ));
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "],\"rows\":");
    try appendRowsJson(allocator, &out, result);
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

fn apiMutate(io: Io, allocator: std.mem.Allocator, path: []const u8, body: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch return error.InvalidJson;
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidJson,
    };
    const schema = stringField(object, "schema") orelse return error.MissingTable;
    const table = stringField(object, "table") orelse return error.MissingTable;

    var from: std.ArrayList(u8) = .empty;
    try appendIdent(a, &from, schema);
    try from.append(a, '.');
    try appendIdent(a, &from, table);

    const sqlite = db.engine == .sqlite;
    var sql: std.ArrayList(u8) = .empty;
    if (std.mem.endsWith(u8, path, "/delete")) {
        const ctid = stringField(object, "ctid") orelse return error.MissingRow;
        try sql.appendSlice(a, "DELETE FROM ");
        try sql.appendSlice(a, from.items);
        try appendIdentityWhere(a, &sql, ctid, sqlite);
        if (!sqlite) try sql.appendSlice(a, " RETURNING ctid::text");
    } else if (std.mem.endsWith(u8, path, "/update")) {
        const ctid = stringField(object, "ctid") orelse return error.MissingRow;
        const values = object.get("values") orelse return error.MissingValues;
        const fields = switch (values) {
            .object => |fields| fields,
            else => return error.MissingValues,
        };
        if (fields.count() == 0) return error.MissingValues;
        try sql.appendSlice(a, "UPDATE ");
        try sql.appendSlice(a, from.items);
        try sql.appendSlice(a, " SET ");
        var iterator = fields.iterator();
        var first = true;
        while (iterator.next()) |entry| {
            if (!first) try sql.appendSlice(a, ", ");
            first = false;
            try appendIdent(a, &sql, entry.key_ptr.*);
            try sql.appendSlice(a, " = ");
            try appendJsonLiteral(a, &sql, entry.value_ptr.*);
        }
        try appendIdentityWhere(a, &sql, ctid, sqlite);
        if (!sqlite) try sql.appendSlice(a, " RETURNING ctid::text");
    } else {
        const values = object.get("values") orelse return error.MissingValues;
        const fields = switch (values) {
            .object => |fields| fields,
            else => return error.MissingValues,
        };
        try sql.appendSlice(a, "INSERT INTO ");
        try sql.appendSlice(a, from.items);
        if (fields.count() == 0) {
            try sql.appendSlice(a, " DEFAULT VALUES");
        } else {
            var names: std.ArrayList(u8) = .empty;
            var literals: std.ArrayList(u8) = .empty;
            var iterator = fields.iterator();
            var first = true;
            while (iterator.next()) |entry| {
                if (!first) {
                    try names.appendSlice(a, ", ");
                    try literals.appendSlice(a, ", ");
                }
                first = false;
                try appendIdent(a, &names, entry.key_ptr.*);
                try appendJsonLiteral(a, &literals, entry.value_ptr.*);
            }
            try sql.appendSlice(a, " (");
            try sql.appendSlice(a, names.items);
            try sql.appendSlice(a, ") VALUES (");
            try sql.appendSlice(a, literals.items);
            try sql.append(a, ')');
        }
    }

    // `RETURNING` turns a stale row identity into an answer instead of a
    // silent no-op: an UPDATE moves the row, so a ctid the page loaded earlier
    // can match nothing at all.
    const result = try run(io, a, sql.items);
    const matched = if (sqlite) result.changes > 0 else result.rows.len > 0;
    if (!matched) {
        return allocator.dupe(u8, "{\"error\":\"No row matched. It may have changed since the page loaded it; refresh and try again.\"}");
    }
    return allocator.dupe(u8, "{\"ok\":true}");
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

// ───────────────────────────── JSON helpers ─────────────────────────────

fn appendCell(allocator: std.mem.Allocator, out: *std.ArrayList(u8), cell: db.PgCell) !void {
    switch (cell) {
        .null => try out.appendSlice(allocator, "null"),
        .boolean => |value| try out.appendSlice(allocator, if (value) "true" else "false"),
        .real => |value| {
            var number_buf: [40]u8 = undefined;
            try out.appendSlice(allocator, try std.fmt.bufPrint(&number_buf, "{d}", .{value}));
        },
        .integer => |value| {
            var number_buf: [24]u8 = undefined;
            try out.appendSlice(allocator, try std.fmt.bufPrint(&number_buf, "{d}", .{value}));
        },
        .text => |text| try db.appendJsonString(allocator, out, text),
    }
}

fn appendRowsJson(allocator: std.mem.Allocator, out: *std.ArrayList(u8), result: db.PgResult) !void {
    try out.append(allocator, '[');
    for (result.rows, 0..) |row, row_index| {
        if (row_index > 0) try out.append(allocator, ',');
        try out.append(allocator, '[');
        for (row, 0..) |cell, cell_index| {
            if (cell_index > 0) try out.append(allocator, ',');
            try appendCell(allocator, out, cell);
        }
        try out.append(allocator, ']');
    }
    try out.append(allocator, ']');
}

/// The type shown next to a column header. Anything without a friendly name
/// keeps its OID, which is enough to recognise a repeating type.
fn typeName(oid: u32) []const u8 {
    return switch (oid) {
        16 => "bool",
        17 => "bytea",
        19 => "name",
        20 => "int8",
        21 => "int2",
        23 => "int4",
        25 => "text",
        26 => "oid",
        114 => "json",
        700 => "float4",
        701 => "float8",
        1042 => "char",
        1043 => "varchar",
        1082 => "date",
        1083 => "time",
        1114 => "timestamp",
        1184 => "timestamptz",
        1186 => "interval",
        1700 => "numeric",
        2950 => "uuid",
        3802 => "jsonb",
        else => "oid",
    };
}

// ───────────────────────────── SQL helpers ─────────────────────────────

/// Appends `name` as a quoted identifier, so a schema or column called `order`
/// or `weird "name"` still works and cannot escape the statement.
fn appendIdent(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8) !void {
    try out.append(allocator, '"');
    for (name) |byte| {
        if (byte == '"') try out.append(allocator, '"');
        try out.append(allocator, byte);
    }
    try out.append(allocator, '"');
}

fn appendStringLiteral(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try out.append(allocator, '\'');
    for (value) |byte| {
        if (byte == '\'') try out.append(allocator, '\'');
        try out.append(allocator, byte);
    }
    try out.append(allocator, '\'');
}

fn appendJsonLiteral(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: std.json.Value) !void {
    switch (value) {
        .null => try out.appendSlice(allocator, "NULL"),
        .bool => |flag| try out.appendSlice(allocator, if (flag) "TRUE" else "FALSE"),
        .integer => |number| {
            var number_buf: [32]u8 = undefined;
            try out.appendSlice(allocator, try std.fmt.bufPrint(&number_buf, "{d}", .{number}));
        },
        .float => |number| {
            var number_buf: [64]u8 = undefined;
            try out.appendSlice(allocator, try std.fmt.bufPrint(&number_buf, "{d}", .{number}));
        },
        .number_string => |text| try out.appendSlice(allocator, text),
        .string => |text| try appendStringLiteral(allocator, out, text),
        else => try out.appendSlice(allocator, "NULL"),
    }
}

// ───────────────────────────── query strings ─────────────────────────────

fn queryParam(allocator: std.mem.Allocator, target: []const u8, name: []const u8) !?[]u8 {
    const start = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var pairs = std.mem.splitScalar(u8, target[start + 1 ..], '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const key = try urlDecodeAlloc(allocator, pair[0..eq], false);
        defer allocator.free(key);
        if (!std.mem.eql(u8, key, name)) continue;
        return try urlDecodeAlloc(allocator, pair[eq + 1 ..], true);
    }
    return null;
}

fn urlDecodeAlloc(allocator: std.mem.Allocator, source: []const u8, plus_as_space: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < source.len) {
        const byte = source[index];
        if (byte == '%' and index + 2 < source.len) {
            const high = std.fmt.charToDigit(source[index + 1], 16) catch {
                try out.append(allocator, byte);
                index += 1;
                continue;
            };
            const low = std.fmt.charToDigit(source[index + 2], 16) catch {
                try out.append(allocator, byte);
                index += 1;
                continue;
            };
            try out.append(allocator, high * 16 + low);
            index += 3;
            continue;
        }
        try out.append(allocator, if (plus_as_space and byte == '+') ' ' else byte);
        index += 1;
    }
    return out.toOwnedSlice(allocator);
}

// ───────────────────────────── tests ─────────────────────────────

test "identifiers and string literals are quoted, not interpolated" {
    const allocator = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try appendIdent(allocator, &out, "weird \"name\"");
    try appendStringLiteral(allocator, &out, "it's");
    try std.testing.expectEqualStrings("\"weird \"\"name\"\"\"'it''s'", out.items);
}

test "json values become sql literals" {
    const allocator = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try appendJsonLiteral(allocator, &out, .null);
    try appendJsonLiteral(allocator, &out, .{ .bool = true });
    try appendJsonLiteral(allocator, &out, .{ .integer = 42 });
    try appendJsonLiteral(allocator, &out, .{ .string = "o'k" });
    try std.testing.expectEqualStrings("NULLTRUE42'o''k'", out.items);
}

test "query parameters are decoded" {
    const allocator = std.testing.allocator;
    const schema = try queryParam(allocator, "/api/rows?schema=public&table=user%20log&where=a%3D1", "table");
    defer allocator.free(schema.?);
    try std.testing.expectEqualStrings("user log", schema.?);

    const where = try queryParam(allocator, "/api/rows?schema=public&table=t&where=a%3D1+b", "where");
    defer allocator.free(where.?);
    try std.testing.expectEqualStrings("a=1 b", where.?);

    try std.testing.expect((try queryParam(allocator, "/api/rows?schema=public", "table")) == null);
}

test "type oids map to readable names" {
    try std.testing.expectEqualStrings("text", typeName(25));
    try std.testing.expectEqualStrings("timestamptz", typeName(1184));
    try std.testing.expectEqualStrings("oid", typeName(999999));
}

// ───────────────────────────── page ─────────────────────────────

/// The favicon `ns init` writes and the studio serves.
const favicon_svg = build_options.favicon;
/// The extension's logo, used beside the studio title. It is a PNG because the
/// transparent SVG's white leaf veins disappear on the dark header.
const studio_logo = build_options.studio_logo;

const welcome_html =
    \\<!DOCTYPE html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>Norsa DB Studio</title>
    \\<style>
    \\  body { font-family: system-ui, -apple-system, Segoe UI, Roboto, sans-serif; margin: 0; background: #0f172a; color: #e2e8f0; }
    \\  main { max-width: 720px; margin: 0 auto; padding: 4rem 1.5rem; }
    \\  h1 { font-size: 2rem; margin: 0 0 1rem; }
    \\  p { line-height: 1.6; color: #cbd5e1; }
    \\  code { background: #1e293b; padding: 0.15rem 0.4rem; border-radius: 0.375rem; font-size: 0.9em; }
    \\  pre { background: #1e293b; padding: 1rem; border-radius: 0.5rem; overflow-x: auto; }
    \\  a { color: #34d399; }
    \\</style>
    \\</head>
    \\<body>
    \\<main>
    \\  <h1>Norsa DB Studio</h1>
    \\  <p>No database is configured for this project, so the studio has nothing to connect to.</p>
    \\  <p>Uncomment and edit the database lines in <code>.env</code>, then run <code>ns db:studio</code> again:</p>
    \\  <pre>DB_ENGINE=sqlite
    \\DB_DATABASE=app.db</pre>
    \\  <p>or, for PostgreSQL:</p>
    \\  <pre>DB_ENGINE=postgres
    \\DB_HOST=127.0.0.1
    \\DB_PORT=5432
    \\DB_DATABASE=myapp
    \\DB_USERNAME=postgres
    \\DB_PASSWORD=</pre>
    \\  <p>SQLite creates the file on first use; PostgreSQL needs a running server. See the comments in <code>.env</code> for every database setting.</p>
    \\</main>
    \\</body>
    \\</html>
;

const page_html =
    \\<!DOCTYPE html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>Norsa DB Studio</title>
    \\<link rel="icon" href="/favicon.svg" type="image/svg+xml">
    \\<style>
    \\:root {
    \\  --bg: #0b1220; --panel: #111a2c; --panel-2: #16213a; --line: #22304d;
    \\  --text: #e2e8f0; --muted: #94a3b8; --accent: #22c55e; --accent-2: #38bdf8;
    \\  --danger: #ef4444; --warn: #f59e0b;
    \\}
    \\* { box-sizing: border-box; }
    \\html, body { height: 100%; margin: 0; }
    \\body {
    \\  background: var(--bg); color: var(--text); display: flex; flex-direction: column;
    \\  font: 13px/1.5 ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif;
    \\}
    \\button, input, select, textarea { font: inherit; color: inherit; }
    \\button {
    \\  background: var(--panel-2); border: 1px solid var(--line); border-radius: 6px;
    \\  padding: 5px 10px; cursor: pointer;
    \\}
    \\button:hover { border-color: var(--accent-2); }
    \\button.primary { background: #14532d; border-color: #166534; }
    \\button.danger { color: #fecaca; border-color: #7f1d1d; }
    \\button:disabled { opacity: .45; cursor: default; }
    \\input, select, textarea {
    \\  background: var(--bg); border: 1px solid var(--line); border-radius: 6px; padding: 5px 8px;
    \\  width: 100%;
    \\}
    \\input:focus, select:focus, textarea:focus { outline: 1px solid var(--accent-2); }
    \\header {
    \\  display: flex; align-items: center; gap: 14px; padding: 10px 16px;
    \\  border-bottom: 1px solid var(--line); background: var(--panel);
    \\}
    \\header h1 { font-size: 15px; margin: 0; font-weight: 600; letter-spacing: .2px; }
    \\header .dot { width: 9px; height: 9px; border-radius: 50%; background: var(--warn); }
    \\header .dot.ok { background: var(--accent); }
    \\header .dot.bad { background: var(--danger); }
    \\#conn { color: var(--muted); font: 12px ui-monospace, Menlo, monospace; }
    \\#conn b { color: var(--text); font-weight: 600; }
    \\#spacer { flex: 1; }
    \\main { flex: 1; display: grid; grid-template-columns: 264px 1fr; min-height: 0; }
    \\aside { border-right: 1px solid var(--line); background: var(--panel); display: flex; flex-direction: column; min-height: 0; }
    \\aside .tools { padding: 10px; border-bottom: 1px solid var(--line); }
    \\nav { overflow: auto; padding: 6px 0 18px; }
    \\nav .schema { padding: 10px 12px 4px; color: var(--muted); font-size: 11px; text-transform: uppercase; letter-spacing: .08em; }
    \\nav a {
    \\  display: flex; gap: 8px; align-items: center; padding: 4px 12px 4px 18px; cursor: pointer;
    \\  color: var(--text); text-decoration: none; border-left: 2px solid transparent;
    \\}
    \\nav a:hover { background: var(--panel-2); }
    \\nav a.active { border-left-color: var(--accent); background: var(--panel-2); }
    \\nav a .kind { color: var(--muted); font: 10px ui-monospace, monospace; width: 12px; }
    \\nav a .name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    \\section { display: flex; flex-direction: column; min-width: 0; min-height: 0; }
    \\.tabs { display: flex; gap: 2px; padding: 8px 12px 0; border-bottom: 1px solid var(--line); background: var(--panel); }
    \\.tabs button { border: 1px solid transparent; border-bottom: none; border-radius: 6px 6px 0 0; background: transparent; color: var(--muted); }
    \\.tabs button.active { background: var(--bg); border-color: var(--line); color: var(--text); }
    \\.tabs .title { margin-left: auto; align-self: center; color: var(--muted); font: 12px ui-monospace, monospace; padding-bottom: 8px; }
    \\.view { flex: 1; overflow: auto; padding: 12px; min-height: 0; }
    \\.toolbar { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; margin-bottom: 10px; }
    \\.toolbar .grow { flex: 1; min-width: 180px; }
    \\.toolbar input, .toolbar select { width: auto; }
    \\.toolbar .where { flex: 2; min-width: 240px; font-family: ui-monospace, Menlo, monospace; }
    \\table { border-collapse: collapse; width: 100%; font-size: 12.5px; }
    \\th, td { border-bottom: 1px solid var(--line); padding: 5px 8px; text-align: left; vertical-align: top; }
    \\th {
    \\  position: sticky; top: 0; background: var(--panel-2); z-index: 1; cursor: pointer;
    \\  white-space: nowrap; font-weight: 600;
    \\}
    \\th .type { color: var(--muted); font-weight: 400; font-family: ui-monospace, monospace; font-size: 10.5px; margin-left: 6px; }
    \\td { max-width: 420px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-family: ui-monospace, Menlo, monospace; }
    \\td.null { color: #64748b; font-style: italic; }
    \\td.num { color: #7dd3fc; }
    \\tr:hover td { background: #0f1a2e; }
    \\td.actions { white-space: nowrap; }
    \\td.actions button { padding: 2px 6px; font-size: 11px; }
    \\#pager { display: flex; gap: 8px; align-items: center; margin-top: 10px; color: var(--muted); }
    \\#pager b { color: var(--text); }
    \\.error { border: 1px solid #7f1d1d; background: #2a1113; color: #fecaca; padding: 10px 12px; border-radius: 8px; margin-bottom: 10px; white-space: pre-wrap; font: 12px/1.6 ui-monospace, monospace; }
    \\.muted { color: var(--muted); }
    \\.grid-2 { display: grid; grid-template-columns: 1fr 1fr; gap: 12px; }
    \\.card { border: 1px solid var(--line); border-radius: 8px; background: var(--panel); overflow: hidden; margin-bottom: 12px; }
    \\.card h2 { margin: 0; font-size: 12px; text-transform: uppercase; letter-spacing: .08em; color: var(--muted); padding: 8px 10px; border-bottom: 1px solid var(--line); }
    \\.card .body { padding: 8px 10px; overflow: auto; max-height: 320px; }
    \\.pill { display: inline-block; border: 1px solid var(--line); border-radius: 999px; padding: 0 6px; font-size: 10.5px; color: var(--muted); }
    \\.pill.pk { color: #bbf7d0; border-color: #166534; }
    \\#sql { min-height: 150px; resize: vertical; font: 12.5px/1.6 ui-monospace, Menlo, monospace; }
    \\#history { margin-top: 8px; }
    \\.code { margin: 0; padding: 12px; background: var(--bg); border: 1px solid var(--line); border-radius: 8px; overflow: auto; font: 12.5px/1.6 ui-monospace, Menlo, monospace; white-space: pre; max-height: 62vh; }
    \\.count { margin-left: auto; padding-left: 8px; color: var(--muted); font: 10.5px ui-monospace, Menlo, monospace; }
    \\#history button { font: 11.5px ui-monospace, Menlo, monospace; max-width: 100%; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; display: block; margin-bottom: 4px; text-align: left; }
    \\#toast {
    \\  position: fixed; right: 16px; bottom: 16px; padding: 8px 12px; border-radius: 8px;
    \\  background: #14532d; border: 1px solid #166534; opacity: 0; transition: opacity .18s;
    \\  pointer-events: none; max-width: 380px;
    \\}
    \\#toast.show { opacity: 1; }
    \\#toast.bad { background: #2a1113; border-color: #7f1d1d; }
    \\.brand-logo { display: block; height: 34px; width: 34px; flex: none; }
    \\.menu { display: none; padding: 4px 9px; font-size: 16px; line-height: 1.2; }
    \\#conn { min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    \\/* Tablet and phone: the table list becomes a drawer over the panel. */
    \\@media (max-width: 860px) {
    \\  header { flex-wrap: wrap; gap: 10px; padding: 10px 12px; }
    \\  header h1 { font-size: 14px; }
    \\  .menu { display: inline-block; }
    \\  #conn { order: 3; width: 100%; font-size: 11.5px; }
    \\  #refresh { margin-left: auto; }
    \\  main { grid-template-columns: 1fr; grid-template-rows: 1fr; }
    \\  aside {
    \\    position: fixed; left: 0; right: 0; top: 0; z-index: 30; max-height: 78vh;
    \\    border-right: none; border-bottom: 1px solid var(--line);
    \\    box-shadow: 0 18px 40px rgba(0, 0, 0, .55);
    \\    transform: translateY(-8px); opacity: 0; pointer-events: none;
    \\    transition: opacity .16s ease, transform .16s ease;
    \\  }
    \\  body.nav-open aside { transform: none; opacity: 1; pointer-events: auto; }
    \\  nav { padding-bottom: 24px; }
    \\  nav a { padding: 7px 14px 7px 18px; }
    \\  .tabs { overflow-x: auto; padding: 8px 8px 0; }
    \\  .tabs button { flex: none; }
    \\  .tabs .title { padding: 0 4px 8px; max-width: 45vw; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    \\  .view { padding: 10px 8px 24px; }
    \\  .tablewrap { overflow-x: auto; -webkit-overflow-scrolling: touch; }
    \\  .tablewrap table { min-width: 620px; }
    \\  td { max-width: 220px; }
    \\  #sql { min-height: 120px; }
    \\  #toast { left: 12px; right: 12px; bottom: 12px; max-width: none; }
    \\}
    \\@media (max-width: 560px) {
    \\  header h1 { display: none; }
    \\  .toolbar { flex-direction: column; align-items: stretch; }
    \\  .toolbar input, .toolbar select, .toolbar button { width: 100%; }
    \\  .toolbar .where { min-width: 0; }
    \\  #pager { flex-wrap: wrap; }
    \\  .card .body { max-height: 52vh; }
    \\}
    \\</style>
    \\</head>
    \\<body>
    \\<header>
    \\  <button id="menu" class="menu" aria-label="Toggle the table list" aria-expanded="false">☰</button>
    \\  <img class="brand-logo" src="/logo.png" alt="Norsa logo" width="34" height="34">
    \\  <h1>Norsa DB Studio</h1>
    \\  <span id="dot" class="dot"></span>
    \\  <span id="conn">connecting…</span>
    \\  <span id="spacer"></span>
    \\  <button id="refresh" title="Reload schema and the current table">↻ Refresh</button>
    \\</header>
    \\<main>
    \\  <aside>
    \\    <div class="tools"><input id="filter" placeholder="Filter tables…" autocomplete="off"></div>
    \\    <nav id="tree"><div class="schema">loading…</div></nav>
    \\  </aside>
    \\  <section>
    \\    <div class="tabs">
    \\      <button data-tab="data" class="active">Data</button>
    \\      <button data-tab="structure">Structure</button>
    \\      <button data-tab="ddl">DDL</button>
    \\      <button data-tab="sql">SQL</button>
    \\      <span class="title" id="title">no table selected</span>
    \\    </div>
    \\    <div class="view" id="view"></div>
    \\  </section>
    \\</main>
    \\<div id="toast"></div>
    \\<script>
    \\const state = { info: null, schema: null, schemaName: null, table: null, kind: null, tab: 'data', page: 0, limit: 50, sort: null, dir: 'asc', where: '' };
    \\const $ = (id) => document.getElementById(id);
    \\const esc = (s) => String(s);
    \\function el(tag, props, children) {
    \\  const node = document.createElement(tag);
    \\  if (props) for (const [key, value] of Object.entries(props)) {
    \\    if (key === 'class') node.className = value;
    \\    else if (key === 'text') node.textContent = value;
    \\    else if (key.startsWith('on')) node.addEventListener(key.slice(2), value);
    \\    else node.setAttribute(key, value);
    \\  }
    \\  if (children) for (const child of children) if (child != null) node.append(child);
    \\  return node;
    \\}
    \\function toast(message, bad) {
    \\  const box = $('toast');
    \\  box.textContent = message;
    \\  box.className = bad ? 'show bad' : 'show';
    \\  clearTimeout(box._timer);
    \\  box._timer = setTimeout(() => { box.className = ''; }, bad ? 6000 : 2500);
    \\}
    \\async function api(path, options) {
    \\  const response = await fetch(path, Object.assign({ headers: { 'content-type': 'application/json' } }, options || {}));
    \\  const text = await response.text();
    \\  try { return JSON.parse(text); } catch { return { error: text || response.statusText }; }
    \\}
    \\function errorBox(message) { return el('div', { class: 'error', text: message }); }
    \\async function boot() {
    \\  const info = await api('/api/info');
    \\  state.info = info;
    \\  if (info.error) {
    \\    $('dot').className = 'dot bad';
    \\    $('conn').textContent = info.error;
    \\    $('view').replaceChildren(errorBox('Database connection failed:\n\n' + info.error));
    \\    return;
    \\  }
    \\  $('dot').className = 'dot ok';
    \\  $('conn').innerHTML = '';
    \\  $('conn').append(el('b', { text: info.username }), ' @ ', el('b', { text: info.database }), ' · ' + info.host + (info.port ? ':' + info.port : '') + ' · ' + info.size);
    \\  $('conn').title = info.version;
    \\  await loadSchema();
    \\}
    \\async function loadSchema() {
    \\  const schema = await api('/api/schema');
    \\  if (schema.error) { $('view').replaceChildren(errorBox(schema.error)); return; }
    \\  state.schema = schema;
    \\  renderTree();
    \\  if (state.table) openTable(state.schemaName, state.table, true);
    \\}
    \\function renderTree() {
    \\  const filter = $('filter').value.trim().toLowerCase();
    \\  const tree = $('tree');
    \\  tree.replaceChildren();
    \\  const groups = new Map();
    \\  for (const object of state.schema.objects) {
    \\    if (filter && !object[1].toLowerCase().includes(filter)) continue;
    \\    if (!groups.has(object[0])) groups.set(object[0], []);
    \\    groups.get(object[0]).push(object);
    \\  }
    \\  if (!groups.size) { tree.append(el('div', { class: 'schema', text: filter ? 'no match' : 'no tables' })); return; }
    \\  for (const [schemaName, objects] of groups) {
    \\    tree.append(el('div', { class: 'schema', text: schemaName }));
    \\    for (const object of objects) {
    \\      const [schema, name, kind, estRows] = object;
    \\      const link = el('a', {
    \\        class: (state.table === name && state.schemaName === schema) ? 'active' : '',
    \\        title: schema + '.' + name + ' · ' + (kind === 'r' ? 'table' : kind === 'v' ? 'view' : kind === 'm' ? 'matview' : kind === 'f' ? 'foreign' : 'partitioned') + ' · ~' + estRows + ' rows',
    \\        onclick: (event) => { event.preventDefault(); openTable(schema, name); },
    \\      }, [
    \\        el('span', { class: 'kind', text: kind === 'r' || kind === 'p' ? '▦' : '◫' }),
    \\        el('span', { class: 'name', text: name }),
    \\        el('span', { class: 'count', text: estRows > 0 ? '~' + estRows : '' }),
    \\      ]);
    \\      tree.append(link);
    \\    }
    \\  }
    \\}
    \\function setTab(tab) {
    \\  state.tab = tab;
    \\  for (const button of document.querySelectorAll('.tabs button')) button.classList.toggle('active', button.dataset.tab === tab);
    \\  render();
    \\}
    \\function openTable(schemaName, table, keepTab) {
    \\  state.schemaName = schemaName;
    \\  state.table = table;
    \\  state.page = 0;
    \\  state.sort = null;
    \\  state.where = '';
    \\  const object = state.schema.objects.find((row) => row[0] === schemaName && row[1] === table);
    \\  state.kind = object ? object[2] : 'r';
    \\  $('title').textContent = schemaName + '.' + table;
    \\  document.body.classList.remove('nav-open');
    \\  $('menu').setAttribute('aria-expanded', 'false');
    \\  renderTree();
    \\  if (!keepTab && state.tab === 'sql') setTab('data'); else render();
    \\}
    \\function render() {
    \\  const view = $('view');
    \\  view.replaceChildren();
    \\  if (state.tab === 'sql') return renderSql(view);
    \\  if (!state.table) { view.append(el('p', { class: 'muted', text: 'Pick a table on the left, or open the SQL tab.' })); return; }
    \\  if (state.tab === 'structure') return renderStructure(view);
    \\  if (state.tab === 'ddl') return renderDdl(view);
    \\  renderData(view);
    \\}
    \\async function renderData(view) {
    \\  const toolbar = el('div', { class: 'toolbar' });
    \\  const where = el('input', { class: 'where', placeholder: 'WHERE clause, e.g. email ILIKE \'%a%\'', value: state.where });
    \\  where.addEventListener('keydown', (event) => { if (event.key === 'Enter') { state.where = where.value; state.page = 0; render(); } });
    \\  const limit = el('select', {}, [10, 25, 50, 100, 250].map((n) => el('option', { value: String(n), text: n + ' rows', selected: n === state.limit ? '' : null })));
    \\  limit.value = String(state.limit);
    \\  limit.addEventListener('change', () => { state.limit = Number(limit.value); state.page = 0; render(); });
    \\  toolbar.append(
    \\    el('button', { text: '⟲ Run', onclick: () => { state.where = where.value; state.page = 0; render(); } }),
    \\    where,
    \\    limit,
    \\    el('button', { text: '+ Row', onclick: () => insertRow() }),
    \\    el('button', { text: '⇩ CSV', onclick: () => exportCsv() }),
    \\  );
    \\  view.append(toolbar);
    \\  const query = new URLSearchParams({ schema: state.schemaName, table: state.table, page: String(state.page), limit: String(state.limit), where: state.where });
    \\  if (state.sort) { query.set('sort', state.sort); query.set('dir', state.dir); }
    \\  const data = await api('/api/rows?' + query.toString());
    \\  if (data.error) { view.append(errorBox(data.error)); return; }
    \\  state.lastData = data;
    \\  const ctidIndex = data.columns.findIndex((column) => column.name === '_ctid');
    \\  const table = el('table');
    \\  const head = el('tr');
    \\  data.columns.forEach((column, index) => {
    \\    if (column.name === '_ctid') return;
    \\    const arrow = state.sort === column.name ? (state.dir === 'asc' ? ' ▲' : ' ▼') : '';
    \\    head.append(el('th', {
    \\      title: 'Sort by ' + column.name,
    \\      onclick: () => { state.sort = column.name; state.dir = state.sort === column.name && state.dir === 'asc' ? 'desc' : 'asc'; if (state.sort === column.name && state.dir === 'desc' && !arrow) state.dir = 'desc'; render(); },
    \\    }, [el('span', { text: column.name + arrow }), el('span', { class: 'type', text: column.type })]));
    \\  });
    \\  if (ctidIndex >= 0) head.append(el('th', { text: '' }));
    \\  table.append(el('thead', {}, [head]));
    \\  const body = el('tbody');
    \\  if (!data.rows.length) body.append(el('tr', {}, [el('td', { colspan: String(data.columns.length + 1), class: 'muted', text: 'No rows.' })]));
    \\  for (const row of data.rows) {
    \\    const tr = el('tr');
    \\    data.columns.forEach((column, index) => {
    \\      if (column.name === '_ctid') return;
    \\      const value = row[index];
    \\      const cell = el('td', {
    \\        class: value === null ? 'null' : (typeof value === 'number' ? 'num' : ''),
    \\        title: value === null ? 'NULL' : String(value),
    \\        text: value === null ? 'NULL' : String(value),
    \\      });
    \\      cell.addEventListener('dblclick', () => editCell(row, column.name, value));
    \\      tr.append(cell);
    \\    });
    \\    if (ctidIndex >= 0) {
    \\      const ctid = row[ctidIndex];
    \\      tr.append(el('td', { class: 'actions' }, [
    \\        el('button', { text: '✎', title: 'Edit this row as JSON', onclick: () => editRow(row, data.columns, ctid) }),
    \\        el('button', { class: 'danger', text: '✕', title: 'Delete this row', onclick: () => deleteRow(ctid) }),
    \\      ]));
    \\    }
    \\    body.append(tr);
    \\  }
    \\  table.append(body);
    \\  view.append(el('div', { class: 'tablewrap' }, [table]));
    \\  const pages = Math.max(1, Math.ceil(data.total / data.limit));
    \\  view.append(el('div', { id: 'pager' }, [
    \\    el('button', { text: '‹ Prev', disabled: state.page === 0 ? '' : null, onclick: () => { if (state.page > 0) { state.page -= 1; render(); } } }),
    \\    el('span', {}, [el('b', { text: String(state.page + 1) }), ' / ' + pages]),
    \\    el('button', { text: 'Next ›', disabled: state.page + 1 >= pages ? '' : null, onclick: () => { if (state.page + 1 < pages) { state.page += 1; render(); } } }),
    \\    el('span', { text: ' ' + data.total + ' row' + (data.total === 1 ? '' : 's') }),
    \\    el('span', { class: 'muted', text: data.ctid ? '' : ' · read-only view' }),
    \\  ]));
    \\}
    \\async function editCell(row, column, value) {
    \\  const entered = prompt('New value for ' + column + ' (empty = NULL, JSON true/false/number allowed):', value === null ? '' : String(value));
    \\  if (entered === null) return;
    \\  let parsed = entered;
    \\  if (entered === '') parsed = null;
    \\  else if (entered === 'true') parsed = true;
    \\  else if (entered === 'false') parsed = false;
    \\  else if (entered !== '' && !Number.isNaN(Number(entered)) && /^-?\d+(\.\d+)?$/.test(entered)) parsed = Number(entered);
    \\  await mutate('/api/rows/update', { schema: state.schemaName, table: state.table, ctid: row[0], values: { [column]: parsed } }, 'Cell updated');
    \\}
    \\async function editRow(row, columns, ctid) {
    \\  const current = {};
    \\  columns.forEach((column, index) => { if (column.name !== '_ctid') current[column.name] = row[index]; });
    \\  const entered = prompt('Row values as JSON:', JSON.stringify(current, null, 2));
    \\  if (entered === null) return;
    \\  let values;
    \\  try { values = JSON.parse(entered); } catch (error) { toast('Invalid JSON: ' + error.message, true); return; }
    \\  await mutate('/api/rows/update', { schema: state.schemaName, table: state.table, ctid: ctid, values: values }, 'Row updated');
    \\}
    \\async function insertRow() {
    \\  const schema = state.schema.columns.filter((column) => column[0] === state.schemaName && column[1] === state.table);
    \\  const template = {};
    \\  for (const column of schema) template[column[2]] = null;
    \\  const entered = prompt('New row as JSON (omit generated columns, or leave null):', JSON.stringify(template, null, 2));
    \\  if (entered === null) return;
    \\  let values;
    \\  try { values = JSON.parse(entered); } catch (error) { toast('Invalid JSON: ' + error.message, true); return; }
    \\  await mutate('/api/rows/insert', { schema: state.schemaName, table: state.table, values: values }, 'Row inserted');
    \\}
    \\async function deleteRow(ctid) {
    \\  if (!confirm('Delete this row?')) return;
    \\  await mutate('/api/rows/delete', { schema: state.schemaName, table: state.table, ctid: ctid }, 'Row deleted');
    \\}
    \\async function mutate(path, payload, message) {
    \\  const result = await api(path, { method: 'POST', body: JSON.stringify(payload) });
    \\  if (result.error) { toast(result.error, true); return; }
    \\  toast(message);
    \\  render();
    \\}
    \\function exportCsv() {
    \\  const data = state.lastData;
    \\  if (!data || !data.rows) return;
    \\  const columns = data.columns.map((column) => column.name);
    \\  const lines = [columns.join(',')];
    \\  for (const row of data.rows) {
    \\    lines.push(row.map((value) => value === null ? '' : '"' + String(value).replace(/"/g, '""') + '"').join(','));
    \\  }
    \\  const blob = new Blob([lines.join('\n')], { type: 'text/csv' });
    \\  const link = el('a', { href: URL.createObjectURL(blob), download: state.table + '.csv' });
    \\  link.click();
    \\}
    \\function quoteIdent(name) {
    \\  return '"' + String(name).replace(/"/g, '""') + '"';
    \\}
    \\function tableDdl() {
    \\  const columns = state.schema.columns.filter((column) => column[0] === state.schemaName && column[1] === state.table);
    \\  const foreign = state.schema.foreign_keys.filter((row) => row[0] === state.schemaName && row[1] === state.table);
    \\  const indexes = state.schema.indexes.filter((row) => row[0] === state.schemaName && row[1] === state.table);
    \\  const primary = columns.filter((column) => column[6] === true || column[6] === 't').map((column) => quoteIdent(column[2]));
    \\  const parts = [];
    \\  for (const column of columns) {
    \\    let line = '  ' + quoteIdent(column[2]) + ' ' + column[3];
    \\    if (column[4] === false) line += ' NOT NULL';
    \\    if (column[5]) line += ' DEFAULT ' + column[5];
    \\    parts.push(line);
    \\  }
    \\  if (primary.length) parts.push('  PRIMARY KEY (' + primary.join(', ') + ')');
    \\  for (const row of foreign) parts.push('  CONSTRAINT ' + quoteIdent(row[2]) + ' ' + row[3]);
    \\  const head = 'CREATE TABLE ' + quoteIdent(state.schemaName) + '.' + quoteIdent(state.table) + ' (';
    \\  return head + '\n' + parts.join(',\n') + '\n);' + (indexes.length ? '\n\n' + indexes.map((row) => row[3] + ';').join('\n') : '');
    \\}
    \\function renderDdl(view) {
    \\  const ddl = tableDdl();
    \\  const toolbar = el('div', { class: 'toolbar' }, [
    \\    el('button', { text: '□ Copy DDL', onclick: () => { navigator.clipboard.writeText(ddl).then(() => toast('DDL copied')); } }),
    \\    el('span', { class: 'muted', text: 'Generated from the catalog; comments and triggers are not included.' }),
    \\  ]);
    \\  view.append(toolbar, el('pre', { class: 'code', text: ddl }));
    \\}
    \\function renderStructure(view) {
    \\  const columns = state.schema.columns.filter((column) => column[0] === state.schemaName && column[1] === state.table);
    \\  const indexes = state.schema.indexes.filter((row) => row[0] === state.schemaName && row[1] === state.table);
    \\  const foreign = state.schema.foreign_keys.filter((row) => row[0] === state.schemaName && row[1] === state.table);
    \\  const columnCard = el('div', { class: 'card' }, [el('h2', { text: 'Columns' })]);
    \\  const columnTable = el('table');
    \\  columnTable.append(el('thead', {}, [el('tr', {}, ['#', 'Name', 'Type', 'Nullable', 'Default', ''].map((label) => el('th', { text: label })))]));
    \\  const columnBody = el('tbody');
    \\  columns.forEach((column, index) => {
    \\    columnBody.append(el('tr', {}, [
    \\      el('td', { text: String(index + 1) }),
    \\      el('td', { text: column[2] }),
    \\      el('td', { text: column[3] }),
    \\      el('td', { text: column[4] ? 'yes' : 'no' }),
    \\      el('td', { title: column[5], text: column[5] || '' }),
    \\      el('td', {}, [column[6] === true || column[6] === 't' ? el('span', { class: 'pill pk', text: 'PK' }) : null]),
    \\    ]));
    \\  });
    \\  columnTable.append(columnBody);
    \\  columnCard.append(el('div', { class: 'body' }, [columnTable]));
    \\  view.append(columnCard);
    \\  const indexCard = el('div', { class: 'card' }, [el('h2', { text: 'Indexes' })]);
    \\  if (!indexes.length) indexCard.append(el('div', { class: 'body muted', text: 'No indexes.' }));
    \\  else {
    \\    const list = el('div', { class: 'body' });
    \\    for (const row of indexes) list.append(el('div', { text: row[2] }));
    \\    indexCard.append(list);
    \\  }
    \\  view.append(indexCard);
    \\  const fkCard = el('div', { class: 'card' }, [el('h2', { text: 'Foreign keys' })]);
    \\  if (!foreign.length) fkCard.append(el('div', { class: 'body muted', text: 'No foreign keys.' }));
    \\  else {
    \\    const list = el('div', { class: 'body' });
    \\    for (const row of foreign) list.append(el('div', { text: row[2] + ' → ' + row[3] }));
    \\    fkCard.append(list);
    \\  }
    \\  view.append(fkCard);
    \\}
    \\function renderSql(view) {
    \\  const editor = el('textarea', { id: 'sql', spellcheck: 'false', placeholder: 'SELECT * FROM "public"."users" LIMIT 50;' });
    \\  editor.value = localStorage.getItem('norsa-studio-sql') || '';
    \\  editor.addEventListener('keydown', (event) => {
    \\    if ((event.metaKey || event.ctrlKey) && event.key === 'Enter') { event.preventDefault(); runSql(); }
    \\  });
    \\  const toolbar = el('div', { class: 'toolbar' }, [
    \\    el('button', { class: 'primary', text: '▶ Run (Ctrl+Enter)', onclick: () => runSql() }),
    \\    el('button', { text: '⟲ History', onclick: () => renderHistory() }),
    \\    el('span', { class: 'muted', id: 'timing', text: '' }),
    \\  ]);
    \\  view.append(toolbar, editor);
    \\  view.append(el('div', { id: 'history' }));
    \\  const results = el('div', { id: 'results' });
    \\  view.append(results);
    \\  renderHistory();
    \\  if (state.lastQuery) results.replaceChildren(state.lastQuery);
    \\  editor.focus();
    \\}
    \\async function runSql() {
    \\  const editor = $('sql');
    \\  if (!editor) return;
    \\  const sql = editor.value.trim();
    \\  if (!sql) return;
    \\  localStorage.setItem('norsa-studio-sql', editor.value);
    \\  const started = performance.now();
    \\  const result = await api('/api/query', { method: 'POST', body: JSON.stringify({ sql: sql }) });
    \\  const target = $('results');
    \\  if (!target) return;
    \\  if (result.error) { target.replaceChildren(errorBox(result.error)); return; }
    \\  const out = [];
    \\  const timing = $('timing');
    \\  if (timing) timing.textContent = result.rows.length + ' rows · ' + (result.elapsed_ms ?? Math.round(performance.now() - started)) + ' ms';
    \\  if (!result.columns.length) out.push(el('p', { class: 'muted', text: 'Statement executed: ' + result.rows.length + ' rows.' }));
    \\  else {
    \\    const table = el('table');
    \\    table.append(el('thead', {}, [el('tr', {}, result.columns.map((column) => el('th', {}, [el('span', { text: column.name }), el('span', { class: 'type', text: column.type })])))]));
    \\    const body = el('tbody');
    \\    for (const row of result.rows) body.append(el('tr', {}, row.map((value) => el('td', { class: value === null ? 'null' : (typeof value === 'number' ? 'num' : ''), text: value === null ? 'NULL' : String(value) }))));
    \\    table.append(body);
    \\    out.push(el('div', { class: 'tablewrap' }, [table]));
    \\  }
    \\  target.replaceChildren(...out);
    \\  state.lastQuery = target.cloneNode(true);
    \\  rememberSql(sql);
    \\  renderHistory();
    \\}
    \\function sqlHistory() {
    \\  try {
    \\    const list = JSON.parse(localStorage.getItem('norsa-studio-history') || '[]');
    \\    return Array.isArray(list) ? list.filter((entry) => typeof entry === 'string') : [];
    \\  } catch (error) {
    \\    return [];
    \\  }
    \\}
    \\function rememberSql(sql) {
    \\  const list = sqlHistory().filter((entry) => entry !== sql);
    \\  list.unshift(sql);
    \\  localStorage.setItem('norsa-studio-history', JSON.stringify(list.slice(0, 25)));
    \\}
    \\function renderHistory() {
    \\  const box = $('history');
    \\  if (!box) return;
    \\  const list = sqlHistory();
    \\  box.replaceChildren();
    \\  if (!list.length) return;
    \\  box.append(el('div', { class: 'muted', text: 'Recent statements' }));
    \\  for (const statement of list) {
    \\    box.append(el('button', {
    \\      title: statement,
    \\      text: statement.replace(/\s+/g, ' ').slice(0, 110),
    \\      onclick: () => { const editor = $('sql'); if (editor) { editor.value = statement; editor.focus(); } },
    \\    }));
    \\  }
    \\}
    \\$('menu').addEventListener('click', () => {
    \\  const open = document.body.classList.toggle('nav-open');
    \\  $('menu').setAttribute('aria-expanded', open ? 'true' : 'false');
    \\});
    \\document.addEventListener('keydown', (event) => {
    \\  if (event.key === 'Escape') { document.body.classList.remove('nav-open'); $('menu').setAttribute('aria-expanded', 'false'); }
    \\});
    \\for (const button of document.querySelectorAll('.tabs button')) button.addEventListener('click', () => setTab(button.dataset.tab));
    \\$('filter').addEventListener('input', renderTree);
    \\$('refresh').addEventListener('click', () => { if (state.table) render(); boot(); });
    \\boot();
    \\</script>
    \\</body>
    \\</html>
;
