//! A minimal Postgres (frontend v3) client for `query(sql, params)`.
//!
//! Both `ns dev` and `ns serve` answer `POST /_norsa/query` through this
//! module, so the database configured in `.env` is the one dynamic routes
//! query in production too.
//!
//! It speaks the simple query protocol over plain TCP to `127.0.0.1:5432`
//! (trust authentication, which is what `pg_hba.conf` uses for local TCP on
//! this machine), interpolates `$1`-style parameters as Postgres literals, and
//! returns typed rows: booleans and integers become JSON-native values,
//! everything else a string. One connection per query — fine for a dev server.

const std = @import("std");
const request_body = @import("body.zig");
const sqlite_db = @import("sqlite_db.zig");

/// One column of a result set.
pub const PgCol = struct {
    name: []u8,
    /// Postgres type OID, used to decide how to represent the value.
    typ: u32,
};

/// One cell of a result row.
pub const PgCell = union(enum) {
    null,
    text: []u8,
    integer: i64,
    boolean: bool,
    real: f64,
};

pub const PgRow = []const PgCell;

pub const PgResult = struct {
    cols: []const PgCol,
    rows: []const PgRow,
    /// Rows a write statement changed. Postgres reports this in the statement
    /// tag this client does not parse, so only SQLite fills it in.
    changes: usize = 0,
};

/// Which engine `query(sql, params)` and the studio talk to. Postgres is the
/// default; a project points `DB_ENGINE=sqlite` (or a `DB_DATABASE` file name)
/// at a SQLite file and everything above this line stays the same.
pub const Engine = enum { postgres, sqlite };
pub var engine: Engine = .postgres;

/// The SQLite file in use, for the studio's info panel.
pub fn sqlitePath() []const u8 {
    return sqlite_db.databasePath();
}

/// Switches the process to a SQLite database file.
pub fn initSqlite(io: std.Io, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    try sqlite_db.configure(path, io);
    engine = .sqlite;
}

/// Address of the local Postgres the dev server talks to.
var pg_address: std.Io.net.IpAddress = undefined;
var pg_database: []const u8 = undefined;
var pg_user: []const u8 = undefined;
var pg_password: []const u8 = undefined;

/// The last error the server itself reported (unknown database, bad
/// credentials, syntax error), copied out of the protocol message so it
/// outlives the connection buffer. Empty when the failure was local.
var last_error_buf: [400]u8 = undefined;
pub var last_error: []const u8 = "";

fn rememberError(text: []const u8) void {
    const n = @min(text.len, last_error_buf.len);
    @memcpy(last_error_buf[0..n], text[0..n]);
    last_error = last_error_buf[0..n];
}

/// Checks that the configured database answers, for the dev server's startup
/// notice. `last_error` carries the server's own reason when there is one.
pub fn probe(io: std.Io) !void {
    last_error = "";
    if (engine == .sqlite) {
        sqlite_db.probe() catch |err| {
            rememberError(@errorName(err));
            return err;
        };
        return;
    }
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    var rd_buf: [16384]u8 = undefined;
    _ = try pgQuery(io, arena_state.allocator(), "SELECT 1", &.{}, &rd_buf);
}

pub fn initAddress(host: []const u8, port: u16, database: []const u8, user: []const u8, password: []const u8) !void {
    pg_address = try std.Io.net.IpAddress.parse(host, port);
    pg_database = database;
    pg_user = user;
    pg_password = password;
}

/// Run one SQL query and return its rows.
///
/// `$n` placeholders in `sql` are interpolated as Postgres literals against
/// `params` (JSON values as parsed from the browser's request body).
pub fn pgQuery(
    io: std.Io,
    gpa: std.mem.Allocator,
    sql: []const u8,
    params: []const std.json.Value,
    rd_buf: *[16384]u8,
) !PgResult {
    if (engine == .sqlite) return sqliteQuery(gpa, sql, params);

    var stream = try pg_address.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var reader = PgReader{ .buf = rd_buf };
    try pgStartup(io, gpa, stream, &reader);

    // The simple-query message carries the SQL as a null-terminated string,
    // so the terminator is part of the payload, not of the framing.
    const qs = try interpolateSql(gpa, sql, params);
    defer gpa.free(qs);
    const query_payload = try gpa.alloc(u8, qs.len + 1);
    defer gpa.free(query_payload);
    @memcpy(query_payload[0..qs.len], qs);
    query_payload[qs.len] = 0;
    try pgWrite(io, stream, 'Q', query_payload);

    var cols: []const PgCol = &[_]PgCol{};
    var rows: std.ArrayList([]const PgCell) = .empty;
    errdefer rows.deinit(gpa);

    while (true) {
        const msg = try reader.message(io, stream);
        switch (msg[0]) {
            'T' => cols = try parseRowDescription(gpa, msg[5..]),
            'D' => {
                const row = try parseDataRow(gpa, cols, msg[5..]);
                try rows.append(gpa, row);
            },
            'C' => {}, // CommandComplete
            'I' => {}, // EmptyQueryResponse
            'N' => {}, // NoticeResponse
            'S' => {}, // ParameterStatus
            'Z' => break, // ReadyForQuery
            'E' => {
                const detail = pgErrorText(msg[5..]);
                rememberError(detail);
                std.debug.print("pg: server error {s}\n", .{detail});
                return error.ServerError;
            },
            else => return error.Protocol,
        }
    }

    return .{
        .cols = cols,
        .rows = try rows.toOwnedSlice(gpa),
    };
}

/// Perform the Postgres startup handshake until ReadyForQuery.
fn pgStartup(io: std.Io, gpa: std.mem.Allocator, stream: std.Io.net.Stream, reader: *PgReader) !void {
    // Startup packet: int32 length (including itself), int32 protocol version
    // (3.0), then null-terminated parameters. No message type byte.
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    try body.appendSlice(gpa, "user\x00");
    try body.appendSlice(gpa, pg_user);
    try body.appendSlice(gpa, "\x00database\x00");
    try body.appendSlice(gpa, pg_database);
    try body.appendSlice(gpa, "\x00\x00");

    var pkt: [100]u8 = undefined;
    var pkt_len: usize = 0;
    std.mem.writeInt(u32, pkt[0..4], @intCast(8 + body.items.len), .big);
    std.mem.writeInt(u32, pkt[4..8], 196608, .big); // protocol 3.0
    @memcpy(pkt[8..][0..body.items.len], body.items);
    pkt_len = 8 + body.items.len;
    try pgWriteRaw(io, stream, pkt[0..pkt_len]);

    while (true) {
        const msg = try reader.message(io, stream);
        switch (msg[0]) {
            'R' => {
                // The payload starts after the type byte and the length field.
                if (msg.len < 9) return error.Protocol;
                const code = std.mem.readInt(u32, msg[5..9], .big);
                switch (code) {
                    0 => {}, // AuthenticationOk
                    3 => { // CleartextPassword: send the configured password.
                        var pw: std.ArrayList(u8) = .empty;
                        errdefer pw.deinit(gpa);
                        try pw.appendSlice(gpa, pg_password);
                        try pw.appendSlice(gpa, "\x00");
                        try pgWrite(io, stream, 'p', pw.items);
                    },
                    5 => return error.AuthRequired, // MD5: not configured here.
                    else => return error.AuthRequired,
                }
            },
            'S' => {}, // ParameterStatus: ignore.
            'K' => {}, // BackendKeyData: ignore.
            'Z' => return, // ReadyForQuery.
            'E' => {
                // A failed startup (unknown database, bad credentials) is the
                // most common way `query()` breaks, so name the reason.
                const detail = pgErrorText(msg[5..]);
                rememberError(detail);
                std.debug.print("pg: server error {s}\n", .{detail});
                return error.ServerError;
            },
            else => return error.Protocol,
        }
    }
}

/// Write one framed message: one type byte, a big-endian int32 length
/// (including itself), then the payload.
fn pgWrite(io: std.Io, stream: std.Io.net.Stream, kind: u8, payload: []const u8) !void {
    var pkt: [16384 + 5]u8 = undefined;
    pkt[0] = kind;
    std.mem.writeInt(u32, pkt[1..5], @intCast(4 + payload.len), .big);
    @memcpy(pkt[5..][0..payload.len], payload);
    try pgWriteRaw(io, stream, pkt[0..][0 .. 5 + payload.len]);
}

/// Write raw bytes to the socket.
fn pgWriteRaw(io: std.Io, stream: std.Io.net.Stream, data: []const u8) !void {
    const header: []const u8 = &.{};
    const result = try io.operate(.{
        .net_write = .{
            .socket_handle = stream.socket.handle,
            .header = header,
            .data = &[_][]const u8{data},
        },
    });
    _ = try result.net_write;
}

/// Buffered reader for protocol messages.
///
/// One socket read can carry the header and payload of a message, or several
/// messages at once (a small result set arrives as one packet), so bytes are
/// kept in `buf` until `message` consumes exactly one frame. Reading straight
/// into the destination would block on bytes that had already arrived.
const PgReader = struct {
    buf: []u8,
    start: usize = 0,
    end: usize = 0,

    /// Makes sure `n` bytes are buffered and returns them without consuming.
    fn peek(self: *PgReader, io: std.Io, stream: std.Io.net.Stream, n: usize) ![]u8 {
        while (self.end - self.start < n) {
            if (self.end == self.buf.len) {
                // Full buffer: shift the unread bytes to the front once.
                if (self.start == 0) return error.Protocol;
                const remaining = self.end - self.start;
                std.mem.copyForwards(u8, self.buf[0..remaining], self.buf[self.start..self.end]);
                self.start = 0;
                self.end = remaining;
            }
            var bufs = [_][]u8{self.buf[self.end..]};
            const n_read = try std.Io.net.Stream.read(&stream, io, bufs[0..]);
            if (n_read == 0) return error.EndOfStream;
            self.end += n_read;
        }
        return self.buf[self.start..][0..n];
    }

    /// Reads one framed message from the socket. Returns the message type byte
    /// followed by the payload. The slice aliases `buf` and stays valid until
    /// the next call.
    fn message(self: *PgReader, io: std.Io, stream: std.Io.net.Stream) ![]u8 {
        const header = try self.peek(io, stream, 5);
        const len = std.mem.readInt(u32, header[1..5], .big);
        if (len < 4) return error.Protocol;
        // The length field counts itself (4 bytes), and the type byte comes
        // before it: the whole frame is 1 + len bytes.
        const msg_len = 1 + @as(usize, len);
        if (msg_len > self.buf.len) return error.Protocol;
        const msg = try self.peek(io, stream, msg_len);
        self.start += msg_len;
        return msg;
    }
};

/// The `M` (message) field of an ErrorResponse payload, for diagnostics.
fn pgErrorText(payload: []const u8) []const u8 {
    var i: usize = 0;
    while (i < payload.len) {
        const kind = payload[i];
        if (kind == 0) break;
        const start = i + 1;
        const end = std.mem.indexOfScalarPos(u8, payload, start, 0) orelse break;
        if (kind == 'M') return payload[start..end];
        i = end + 1;
    }
    return "unknown server error";
}

fn readCstring(cursor: *usize, payload: []const u8) ![]const u8 {
    const start = cursor.*;
    var i = start;
    while (i < payload.len) : (i += 1) {
        if (payload[i] == '\x00') {
            cursor.* = i + 1;
            return payload[start..i];
        }
    }
    return error.Protocol;
}

/// Parse `RowDescription` ('T'): column names and type OIDs.
fn parseRowDescription(gpa: std.mem.Allocator, payload: []const u8) ![]const PgCol {
    var cursor: usize = 0;
    const count: usize = @intCast(try readI16(&cursor, payload));
    var cols: std.ArrayList(PgCol) = .empty;
    errdefer cols.deinit(gpa);
    var i: usize = 0;
    while (i < count) {
        const name = try readCstring(&cursor, payload);
        cursor += 6; // skip tableOID(4) tableAttr(2)
        const typ = std.mem.readInt(u32, @as(*const [4]u8, @ptrCast(payload[cursor..].ptr)), .big);
        cursor += 4;
        cursor += 8; // skip typLen(2) typModifier(4) format(2)
        try cols.append(gpa, .{ .name = try allocCopy(gpa, name), .typ = typ });
        i += 1;
    }
    return try cols.toOwnedSlice(gpa);
}

/// Parse `DataRow` ('D') against the column descriptors.
fn parseDataRow(gpa: std.mem.Allocator, cols: []const PgCol, payload: []const u8) ![]const PgCell {
    var cursor: usize = 0;
    const count: usize = @intCast(try readI16(&cursor, payload));
    var cells: std.ArrayList(PgCell) = .empty;
    errdefer cells.deinit(gpa);
    var i: usize = 0;
    while (i < count) {
        const len = try readI32(&cursor, payload);
        var cell: PgCell = .null;
        if (len >= 0) {
            const len_u: usize = @intCast(len);
            const bytes = payload[cursor .. cursor + len_u];
            cursor += len_u;
            cell = switch (cols[i].typ) {
                16 => .{ .boolean = bytesEqualBool(bytes) }, // bool
                20, 21, 23 => .{ .integer = try parseIntText(bytes) }, // int8/int2/int4
                else => .{ .text = try allocCopy(gpa, bytes) }, // float4/float8/text/…: keep text
            };
        }
        try cells.append(gpa, cell);
        i += 1;
    }
    return try cells.toOwnedSlice(gpa);
}

fn bytesEqualBool(bytes: []const u8) bool {
    return bytes.len == 1 and bytes[0] == 't';
}

fn parseIntText(bytes: []const u8) !i64 {
    return std.fmt.parseInt(i64, bytes, 10) catch return error.Protocol;
}

fn allocCopy(gpa: std.mem.Allocator, src: []const u8) ![]u8 {
    return try gpa.dupe(u8, src);
}

/// Interpolate `$n` placeholders as Postgres text-format literals.
fn interpolateSql(gpa: std.mem.Allocator, sql: []const u8, params: []const std.json.Value) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < sql.len) {
        if (sql[i] == '$' and i + 1 < sql.len and sql[i + 1] >= '0' and sql[i + 1] <= '9') {
            var j = i + 1;
            while (j < sql.len and sql[j] >= '0' and sql[j] <= '9') j += 1;
            const n = std.fmt.parseInt(usize, sql[i + 1 .. j], 10) catch return error.Protocol;
            if (n == 0 or n > params.len) return error.Protocol;
            try writeValue(gpa, &out, params[n - 1]);
            i = j;
        } else {
            try out.append(gpa, sql[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Write one parameter value as a Postgres literal.
fn writeValue(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: std.json.Value) !void {
    switch (v) {
        .string => {
            // A NUL cannot be represented in a text literal and is never a
            // legitimate value here, so it is refused rather than truncated.
            if (std.mem.indexOfScalar(u8, v.string, 0) != null) return error.InvalidParameter;
            // `E'…'` keeps backslashes literal whatever `standard_conforming_
            // strings` the server was started with; a plain literal needs no
            // prefix when there is nothing to escape.
            const escape_syntax = std.mem.indexOfScalar(u8, v.string, '\\') != null;
            if (escape_syntax) try out.appendSlice(gpa, "E'") else try out.append(gpa, '\'');
            for (v.string) |c| {
                if (c == '\'') {
                    try out.appendSlice(gpa, "''");
                } else if (escape_syntax and c == '\\') {
                    try out.appendSlice(gpa, "\\\\");
                } else {
                    try out.append(gpa, c);
                }
            }
            try out.append(gpa, '\'');
        },
        .number_string => {
            // The JSON parser normally hands back a validated number, but the
            // value is only pasted into the SQL as text, so it is checked here
            // instead of trusted.
            if (!isNumberLiteral(v.number_string)) return error.InvalidParameter;
            try out.appendSlice(gpa, v.number_string);
        },
        .integer => {
            var nb: [24]u8 = undefined;
            const text = intToBuf(v.integer, nb[0..]);
            try out.appendSlice(gpa, text);
        },
        .float => {
            var nb: [64]u8 = undefined;
            const text = try std.fmt.bufPrint(nb[0..], "{}", .{v.float});
            try out.appendSlice(gpa, text);
        },
        .bool => try out.appendSlice(gpa, if (v.bool) "true" else "false"),
        .null => try out.appendSlice(gpa, "NULL"),
        .array, .object => return error.Protocol,
    }
}

/// True when `text` is a plain JSON number: an optional minus sign, digits, an
/// optional fraction and an optional exponent. Nothing else reaches the SQL.
fn isNumberLiteral(text: []const u8) bool {
    if (text.len == 0) return false;
    var i: usize = 0;
    if (text[i] == '-') i += 1;
    const integer_start = i;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    if (i == integer_start) return false;
    if (i < text.len and text[i] == '.') {
        i += 1;
        const fraction_start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i == fraction_start) return false;
    }
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        i += 1;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
        const exponent_start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i == exponent_start) return false;
    }
    return i == text.len;
}

/// Write a signed 64-bit integer as decimal text into `buf` (from the end).
fn intToBuf(v: i64, buf: []u8) []u8 {
    var i = buf.len;
    var n: u64 = if (v < 0) @abs(@as(u64, @intCast(v))) else @as(u64, @intCast(v));
    if (n == 0) {
        i -= 1;
        buf[i] = '0';
    }
    while (n > 0) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(@mod(n, 10)));
        n = n / 10;
    }
    if (v < 0) {
        i -= 1;
        buf[i] = '-';
    }
    return buf[i..];
}

fn readI32(cursor: *usize, payload: []const u8) !i32 {
    if (cursor.* + 4 > payload.len) return error.Protocol;
    const v = std.mem.readInt(i32, @as(*const [4]u8, @ptrCast(payload[cursor.*..].ptr)), .big);
    cursor.* += 4;
    return v;
}

fn readI16(cursor: *usize, payload: []const u8) !i16 {
    if (cursor.* + 2 > payload.len) return error.Protocol;
    const v = std.mem.readInt(i16, @as(*const [2]u8, @ptrCast(payload[cursor.*..].ptr)), .big);
    cursor.* += 2;
    return v;
}

// ---------------------------------------------------------------------------
// `POST /_norsa/query`
// ---------------------------------------------------------------------------

/// The body of one `query(sql, params)` call from the browser. `params` is
/// optional in the protocol and defaults to none, so a caller may send just
/// `{"sql":"…"}`.
pub const QueryRequest = struct {
    sql: []const u8,
    params: ?[]const std.json.Value = null,
};

/// The largest `POST /_norsa/query` body accepted. Both servers refuse a
/// bigger one with a 413 before parsing it.
pub const default_max_request_bytes: usize = 64 * 1024;

// ---------------------------------------------------------------------------
// Statement allowlist
// ---------------------------------------------------------------------------

/// The statements a browser may run, keyed by their exact source text. Only the
/// `query("…")` literals written in the project's own `src/` files are added, so
/// the endpoint runs SQL the developer wrote and never SQL a client invents.
/// Connection threads read the map, so it is guarded by a mutex and replaced
/// whole by each reload.
var allowed: std.StringHashMapUnmanaged(void) = .empty;
var allowed_mutex: std.Io.Mutex = .init;

/// Rebuilds the allowlist from the project sources: every `.nsn` page and
/// `.html` document under `src/`, looking for the string literal first argument
/// of a `query(...)` call. A statement assembled by concatenation or
/// interpolation is not registered, so such a query has to become a plain
/// literal to be runnable from the browser.
pub fn loadProjectStatements(io: std.Io, allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var found: std.StringHashMapUnmanaged(void) = .empty;
    errdefer freeStatements(allocator, &found);

    var src = std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer src.close(io);

    var walker = try src.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".nsn") and
            !std.mem.endsWith(u8, entry.basename, ".html")) continue;
        const source = src.readFileAlloc(io, entry.path, arena, .limited(4 * 1024 * 1024)) catch continue;
        try collectStatements(allocator, &found, source);
    }

    allowed_mutex.lockUncancelable(io);
    defer allowed_mutex.unlock(io);
    freeStatements(allocator, &allowed);
    allowed = found;
}

fn freeStatements(allocator: std.mem.Allocator, map: *std.StringHashMapUnmanaged(void)) void {
    var keys = map.keyIterator();
    while (keys.next()) |key| allocator.free(key.*);
    map.deinit(allocator);
    map.* = .empty;
}

fn collectStatements(
    allocator: std.mem.Allocator,
    out: *std.StringHashMapUnmanaged(void),
    source: []const u8,
) !void {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, "query(")) |at| {
        cursor = at + "query(".len;
        var i = cursor;
        while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
        if (i >= source.len) return;
        const quote = source[i];
        if (quote != '"' and quote != '\'' and quote != '`') continue;
        const literal = statementLiteral(source, i + 1, quote) orelse continue;
        const sql = std.mem.trim(u8, literal, " \t\r\n");
        if (!isRunnableStatement(sql) or out.contains(sql)) continue;
        const copy = try allocator.dupe(u8, sql);
        errdefer allocator.free(copy);
        try out.put(allocator, copy, {});
    }
}

/// The text between `start` and its closing `quote`, or null when the literal
/// uses an escape sequence: the scan does not decode escapes, so registering
/// the mangled text would only ever produce a statement that never matches.
fn statementLiteral(source: []const u8, start: usize, quote: u8) ?[]const u8 {
    var i = start;
    while (i < source.len) : (i += 1) {
        if (source[i] == '\\') return null;
        if (source[i] == quote) return source[start..i];
    }
    return null;
}

/// True for SQL the query endpoint may run: one statement, no NUL bytes and not
/// blank. Semicolons inside string literals are fine; a second statement after
/// one is not, so a single request can never smuggle in a batch.
pub fn isRunnableStatement(sql: []const u8) bool {
    if (std.mem.trim(u8, sql, " \t\r\n").len == 0) return false;
    if (std.mem.indexOfScalar(u8, sql, 0) != null) return false;

    var quote: ?u8 = null;
    var i: usize = 0;
    while (i < sql.len) : (i += 1) {
        const c = sql[i];
        if (quote) |open| {
            if (c != open) continue;
            // A doubled quote is an escaped quote, not the end of the literal.
            if (i + 1 < sql.len and sql[i + 1] == open) {
                i += 1;
                continue;
            }
            quote = null;
        } else switch (c) {
            '\'', '"' => quote = c,
            ';' => if (std.mem.trim(u8, sql[i + 1 ..], " \t\r\n").len != 0) return false,
            else => {},
        }
    }
    return true;
}

fn statementAllowed(io: std.Io, allocator: std.mem.Allocator, sql: []const u8) bool {
    if (hasStatement(io, sql)) return true;
    // A statement added to a source file since the last scan (an edit in
    // `ns dev`) is picked up here instead of requiring a restart.
    loadProjectStatements(io, allocator) catch {};
    return hasStatement(io, sql);
}

fn hasStatement(io: std.Io, sql: []const u8) bool {
    allowed_mutex.lockUncancelable(io);
    defer allowed_mutex.unlock(io);
    return allowed.contains(sql);
}

/// True when the browser says it sent this request from another site. The
/// endpoint runs project SQL with the server's database identity, so a
/// cross-site POST is refused even though a JSON body would normally need a
/// CORS preflight first.
fn isCrossSite(request: *const std.http.Server.Request) bool {
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "sec-fetch-site")) continue;
        return std.ascii.eqlIgnoreCase(std.mem.trim(u8, header.value, " \t"), "cross-site");
    }
    return false;
}

fn respondError(request: *std.http.Server.Request, status: std.http.Status, text: []const u8) !void {
    try request.respond(text, .{
        .status = status,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

/// The 401 for `POST /_norsa/query` when the request has no session and the
/// project has not opted into anonymous access. Both servers answer it here so
/// the response is identical.
pub fn respondSignInRequired(request: *std.http.Server.Request) !void {
    try request.respond("{\"error\":\"sign in required\"}\n", .{
        .status = .unauthorized,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
            .{ .name = "x-content-type-options", .value = "nosniff" },
        },
    });
}

/// Answers `POST /_norsa/query`: one round trip to Postgres, typed rows back as
/// `{"rows":[...]}`. Shared by the development and production servers so both
/// use the same database settings and the same JSON shape.
///
/// Access is decided by the caller (`auth.queryAuthorized`): a session is
/// required unless the project sets `QUERY_ALLOW_ANONYMOUS`. On top of that,
/// the browser does not get to choose the SQL freely: only statements present
/// in the project's own sources run (see `loadProjectStatements`), values can
/// only arrive as `$n` parameters, and only one statement per request is
/// accepted. A crafted request therefore cannot read the auth tables or write
/// rows no page asked for.
pub fn respondQueryRequest(
    io: std.Io,
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    max_body: usize,
) !void {
    if (isCrossSite(request)) return respondError(request, .forbidden, "cross-site query rejected\n");

    const body = request_body.readAlloc(allocator, request, max_body) catch |err| switch (err) {
        error.BodyTooLarge => return respondError(request, .payload_too_large, "query body too large\n"),
        else => return err,
    };
    defer allocator.free(body);

    const parsed = std.json.parseFromSlice(QueryRequest, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        return respondError(request, .bad_request, "invalid query body\n");
    };
    defer parsed.deinit();

    const sql = std.mem.trim(u8, parsed.value.sql, " \t\r\n");
    if (!isRunnableStatement(sql)) {
        return respondError(request, .bad_request, "query must be a single statement\n");
    }
    if (!statementAllowed(io, allocator, sql)) {
        return respondError(request, .forbidden, "query is not part of this project\n");
    }

    const params = if (parsed.value.params) |values| values else &[_]std.json.Value{};
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    var read_buf: [16384]u8 = undefined;
    const result = pgQuery(io, arena_state.allocator(), parsed.value.sql, params, &read_buf) catch |err| {
        const message = try std.fmt.allocPrint(allocator, "database error: {s}\n", .{@errorName(err)});
        defer allocator.free(message);
        return respondError(request, .internal_server_error, message);
    };

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"rows\":[");
    for (result.rows, 0..) |row, row_index| {
        if (row_index > 0) try out.append(allocator, ',');
        try out.append(allocator, '{');
        for (row, 0..) |cell, cell_index| {
            if (cell_index > 0) try out.append(allocator, ',');
            try appendJsonString(allocator, &out, result.cols[cell_index].name);
            try out.append(allocator, ':');
            switch (cell) {
                .null => try out.appendSlice(allocator, "null"),
                .boolean => try out.appendSlice(allocator, if (cell.boolean) "true" else "false"),
                .integer => {
                    var number_buf: [24]u8 = undefined;
                    try out.appendSlice(allocator, try std.fmt.bufPrint(&number_buf, "{}", .{cell.integer}));
                },
                .text => try appendJsonString(allocator, &out, cell.text),
                .real => {
                    var number_buf: [40]u8 = undefined;
                    try out.appendSlice(allocator, try std.fmt.bufPrint(&number_buf, "{d}", .{cell.real}));
                },
            }
        }
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]}");

    try request.respond(out.items, .{
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
            .{ .name = "x-content-type-options", .value = "nosniff" },
        },
    });
}

/// Runs one SQLite statement and reports it in the same shape the Postgres
/// client uses, so the query endpoint, the statement allowlist and the studio
/// do not need a second code path.
fn sqliteQuery(gpa: std.mem.Allocator, sql: []const u8, params: []const std.json.Value) !PgResult {
    const result = sqlite_db.query(gpa, sql, params) catch |err| {
        rememberError(@errorName(err));
        return err;
    };

    const cols = try gpa.alloc(PgCol, result.columns.len);
    for (result.columns, 0..) |name, index| {
        cols[index] = .{ .name = try gpa.dupe(u8, name), .typ = sqliteColumnOid(result, index) };
    }

    const rows = try gpa.alloc(PgRow, result.rows.len);
    for (result.rows, 0..) |row, row_index| {
        const cells = try gpa.alloc(PgCell, row.len);
        for (row, 0..) |value, cell_index| {
            cells[cell_index] = switch (value) {
                .null => .null,
                .integer => |number| .{ .integer = number },
                .real => |number| .{ .real = number },
                .text => |bytes| .{ .text = try gpa.dupe(u8, bytes) },
                .blob => |bytes| .{ .text = try hexAlloc(gpa, bytes) },
            };
        }
        rows[row_index] = cells;
    }
    return .{ .cols = cols, .rows = rows, .changes = result.changes };
}

/// A blob has no JSON representation; showing its bytes as `0x…` keeps the
/// value visible and copyable in the studio instead of dropping it.
fn hexAlloc(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const digits = "0123456789abcdef";
    const out = try gpa.alloc(u8, bytes.len * 2 + 2);
    out[0] = '0';
    out[1] = 'x';
    for (bytes, 0..) |byte, index| {
        out[2 + index * 2] = digits[byte >> 4];
        out[3 + index * 2] = digits[byte & 0x0f];
    }
    return out;
}

/// SQLite columns carry no declared type in a result set, so the first
/// non-NULL value decides which Postgres OID the shared JSON writer reports.
fn sqliteColumnOid(result: sqlite_db.Result, index: usize) u32 {
    for (result.rows) |row| {
        if (index >= row.len) continue;
        return switch (row[index]) {
            .null => continue,
            .integer => 20,
            .real => 701,
            .blob => 17,
            .text => 25,
        };
    }
    return 25;
}

/// Appends `text` as a JSON string literal. Markup characters are escaped as
/// `\uXXXX`, so a value can never terminate a surrounding script tag.
pub fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    try out.append(allocator, '"');
    for (text) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            '<', '>', '&' => {
                var escaped: [6]u8 = undefined;
                try out.appendSlice(allocator, try std.fmt.bufPrint(&escaped, "\\u{x:0>4}", .{c}));
            },
            else => if (c < 0x20) {
                var escaped: [6]u8 = undefined;
                try out.appendSlice(allocator, try std.fmt.bufPrint(&escaped, "\\u{x:0>4}", .{c}));
            } else try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

test "a query request without params is valid" {
    const parsed = try std.json.parseFromSlice(
        QueryRequest,
        std.testing.allocator,
        "{\"sql\":\"SELECT 1\"}",
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("SELECT 1", parsed.value.sql);
    try std.testing.expect(parsed.value.params == null);
}

test "only a single statement is runnable" {
    try std.testing.expect(isRunnableStatement("SELECT 1"));
    try std.testing.expect(isRunnableStatement("SELECT ';' AS semicolon"));
    try std.testing.expect(isRunnableStatement("SELECT 1;   "));
    try std.testing.expect(!isRunnableStatement("SELECT 1; DROP TABLE todos"));
    try std.testing.expect(!isRunnableStatement("SELECT 1\x00"));
    try std.testing.expect(!isRunnableStatement("  \n\t "));
}

test "parameters are interpolated as escaped literals" {
    const params = [_]std.json.Value{
        .{ .string = "it's" },
        .{ .string = "back\\slash" },
        .{ .number_string = "12" },
    };
    const sql = try interpolateSql(std.testing.allocator, "SELECT $1, $2, $3", &params);
    defer std.testing.allocator.free(sql);
    try std.testing.expectEqualStrings("SELECT 'it''s', E'back\\\\slash', 12", sql);
}

test "a parameter cannot break out of its literal or smuggle SQL" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    try writeValue(std.testing.allocator, &out, .{ .string = "'; DROP TABLE todos; --" });
    try std.testing.expectEqualStrings("'''; DROP TABLE todos; --'", out.items);

    try std.testing.expectError(error.InvalidParameter, writeValue(std.testing.allocator, &out, .{ .string = "a\x00b" }));
    try std.testing.expectError(error.InvalidParameter, writeValue(std.testing.allocator, &out, .{ .number_string = "1; DROP TABLE todos" }));
    try std.testing.expectError(error.InvalidParameter, writeValue(std.testing.allocator, &out, .{ .number_string = "--" }));
}

test "project sources register the statements the browser may run" {
    var map: std.StringHashMapUnmanaged(void) = .empty;
    defer freeStatements(std.testing.allocator, &map);

    try collectStatements(
        std.testing.allocator,
        &map,
        "const rows = query(\n  \"SELECT id FROM todos WHERE id = $1\", [1]).rows;\n" ++
            "query(\"SELECT * FROM norsa_users\");\n" ++
            "query('DELETE FROM todos WHERE id = $1', [id]);\n",
    );

    try std.testing.expect(map.contains("SELECT id FROM todos WHERE id = $1"));
    try std.testing.expect(map.contains("DELETE FROM todos WHERE id = $1"));
    // A statement nobody wrote in the sources is absent, so it is refused.
    try std.testing.expect(!map.contains("SELECT password_hash FROM norsa_users"));
    // ... but the literal that *was* written is registered, which is the point:
    // the allowlist is what stops a crafted request from inventing SQL.
    try std.testing.expect(map.contains("SELECT * FROM norsa_users"));
}

test "query response strings are escaped as JSON" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try appendJsonString(std.testing.allocator, &out, "a\"b\\c\n</script><b>");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\u003c/script\\u003e\\u003cb\\u003e\"", out.items);
}
