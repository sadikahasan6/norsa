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
};

pub const PgRow = []const PgCell;

pub const PgResult = struct {
    cols: []const PgCol,
    rows: []const PgRow,
};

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
pub fn pgProbe(io: std.Io) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    var rd_buf: [16384]u8 = undefined;
    last_error = "";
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
    try pgWriteRaw(io, stream, pkt[0..][0..5 + payload.len]);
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
            const bytes = payload[cursor..cursor + len_u];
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
            const n = std.fmt.parseInt(usize, sql[i + 1..j], 10) catch return error.Protocol;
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
            try out.appendSlice(gpa, "'");
            for (v.string) |c| {
                if (c == '\'') {
                    try out.appendSlice(gpa, "''");
                } else {
                    try out.append(gpa, c);
                }
            }
            try out.appendSlice(gpa, "'");
        },
        .number_string => try out.appendSlice(gpa, v.number_string),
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

/// Write a signed 64-bit integer as decimal text into `buf` (from the end).
fn intToBuf(v: i64, buf: []u8) []u8 {
    var i = buf.len;
    var n: u64 = if (v < 0) @abs(@as(u64, @intCast(v))) else @as(u64, @intCast(v));
    if (n == 0) { i -= 1; buf[i] = '0'; }
    while (n > 0) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(@mod(n, 10)));
        n = n / 10;
    }
    if (v < 0) { i -= 1; buf[i] = '-'; }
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

/// The body of one `query(sql, params)` call from the browser.
pub const QueryRequest = struct {
    sql: []const u8,
    params: ?[]const std.json.Value,
};

/// Answers `POST /_norsa/query`: one round trip to Postgres, typed rows back as
/// `{"rows":[...]}`. Shared by the development and production servers so both
/// use the same database settings and the same JSON shape.
pub fn respondQueryRequest(io: std.Io, allocator: std.mem.Allocator, request: *std.http.Server.Request) !void {
    const declared = request.head.content_length orelse 0;
    var body_buf: [16384]u8 = undefined;
    const body_reader = request.readerExpectNone(&body_buf);
    const body = try allocator.alloc(u8, @min(@as(usize, @intCast(declared)), body_buf.len));
    defer allocator.free(body);
    try body_reader.readSliceAll(body);

    const parsed = std.json.parseFromSlice(QueryRequest, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        try request.respond("invalid query body\n", .{
            .status = .bad_request,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
        });
        return;
    };
    defer parsed.deinit();

    const params = if (parsed.value.params) |values| values else &[_]std.json.Value{};
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    var read_buf: [16384]u8 = undefined;
    const result = pgQuery(io, arena_state.allocator(), parsed.value.sql, params, &read_buf) catch |err| {
        const message = try std.fmt.allocPrint(allocator, "database error: {s}\n", .{@errorName(err)});
        defer allocator.free(message);
        try request.respond(message, .{
            .status = .internal_server_error,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
        });
        return;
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
            }
        }
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]}");

    try request.respond(out.items, .{
        .extra_headers = &.{.{ .name = "content-type", .value = "application/json; charset=utf-8" }},
    });
}

/// Appends `text` as a JSON string literal. Markup characters are escaped as
/// `\uXXXX`, so a value can never terminate a surrounding script tag.
fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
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

test "query response strings are escaped as JSON" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try appendJsonString(std.testing.allocator, &out, "a\"b\\c\n</script><b>");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\u003c/script\\u003e\\u003cb\\u003e\"", out.items);
}
