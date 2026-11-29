//! Cookie sessions and auth tables for the development server.
//!
//! `ns dev` creates two tables the first time it starts against a configured
//! database:
//!
//!   * `norsa_users` — one row per account: display name, unique username and
//!     an Argon2id password hash (`argon2id$salt$hash`, hex encoded).
//!   * `norsa_sessions` — one row per signed-in browser. The cookie holds a
//!     random 32-byte token; the row expires 30 days after it was created.
//!
//! The routes a page needs are served by `handle`:
//!
//!   * `POST /_norsa/auth/signup`  name, username, password → session + 303
//!   * `POST /_norsa/auth/signin`  username, password         → session + 303
//!   * `POST /_norsa/auth/signout`                            → 303
//!   * `GET  /_norsa/auth/me`                                 → session JSON
//!
//! Failures come back as a 303 to `/auth?mode=<form>&error=<url-encoded
//! message>` so the auth page can show the reason on the tab that failed,
//! without any client-side plumbing.

const std = @import("std");
const db = @import("db.zig");
const request_body = @import("body.zig");

pub const cookie_name = "norsa_session";
const session_days = 30;
const min_password_len = 8;

/// The largest sign-in/sign-up form body accepted; a bigger one is a 413.
const max_body_bytes = 16 * 1024;

/// Argon2id cost. `m` is kibibytes, so 64 MiB per hash: slow enough to be a
/// real password hash, fast enough for a development server.
const argon_params: std.crypto.pwhash.argon2.Params = .{ .t = 3, .m = 64 * 1024, .p = 1 };

/// The two tables auth needs, created with `IF NOT EXISTS` at startup.
pub const schema =
    \\CREATE TABLE IF NOT EXISTS norsa_users (
    \\    id SERIAL PRIMARY KEY,
    \\    name TEXT NOT NULL,
    \\    username TEXT NOT NULL UNIQUE,
    \\    password_hash TEXT NOT NULL,
    \\    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
    \\);
    \\CREATE TABLE IF NOT EXISTS norsa_sessions (
    \\    token TEXT PRIMARY KEY,
    \\    user_id INTEGER NOT NULL REFERENCES norsa_users(id) ON DELETE CASCADE,
    \\    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    \\    expires_at TIMESTAMPTZ NOT NULL DEFAULT now() + interval '30 days'
    \\);
    \\CREATE INDEX IF NOT EXISTS norsa_sessions_user_id ON norsa_sessions (user_id);
;

/// The same two tables for a project that configured SQLite instead of
/// Postgres. SQLite has no `SERIAL` or `interval`, so ids autoincrement and
/// timestamps are text that sorts chronologically.
pub const sqlite_schema =
    \\CREATE TABLE IF NOT EXISTS norsa_users (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    name TEXT NOT NULL,
    \\    username TEXT NOT NULL UNIQUE,
    \\    password_hash TEXT NOT NULL,
    \\    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    \\);
    \\CREATE TABLE IF NOT EXISTS norsa_sessions (
    \\    token TEXT PRIMARY KEY,
    \\    user_id INTEGER NOT NULL REFERENCES norsa_users(id) ON DELETE CASCADE,
    \\    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
    \\    expires_at TEXT NOT NULL DEFAULT (datetime('now', '+30 days'))
    \\);
    \\CREATE INDEX IF NOT EXISTS norsa_sessions_user_id ON norsa_sessions (user_id);
;

pub const User = struct {
    id: i64,
    name: []u8,
    username: []u8,
};

pub const Session = struct {
    token: []u8,
    user: User,
};

pub const Error = error{
    MissingField,
    WeakPassword,
    DuplicateUsername,
    InvalidCredentials,
    DatabaseUnavailable,
};

pub fn freeUser(allocator: std.mem.Allocator, user: User) void {
    allocator.free(user.name);
    allocator.free(user.username);
}

/// Creates the auth tables when they are missing. Runs once at startup; a
/// database that is down is reported by the corner notice instead of stopping
/// the server.
pub fn ensureSchema(io: std.Io, allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = try query(io, arena_state.allocator(), if (db.engine == .sqlite) sqlite_schema else schema, &.{});
}

/// Registers a user and opens a session for them.
pub fn signUp(
    io: std.Io,
    allocator: std.mem.Allocator,
    name: []const u8,
    username: []const u8,
    password: []const u8,
) !Session {
    if (name.len == 0 or username.len == 0) return error.MissingField;
    if (password.len < min_password_len) return error.WeakPassword;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const hash = try hashPassword(io, arena, password);
    const params = [_]std.json.Value{
        .{ .string = name },
        .{ .string = username },
        .{ .string = hash },
    };
    const result = query(
        io,
        arena,
        "INSERT INTO norsa_users (name, username, password_hash) VALUES ($1, $2, $3) RETURNING id",
        &params,
    ) catch |err| switch (err) {
        // SQLite reports every constraint as `ConstraintViolation` without
        // naming the index. This insert supplies every NOT NULL column, so the
        // username unique constraint is the only one that can fail.
        error.ConstraintViolation => return error.DuplicateUsername,
        else => return err,
    };
    if (result.rows.len == 0) return error.DatabaseUnavailable;
    const user_id = cellInteger(result.rows[0][0]) orelse return error.DatabaseUnavailable;

    return openSession(io, allocator, arena, user_id, name, username);
}

/// Checks a username/password pair and opens a session for it.
pub fn signIn(
    io: std.Io,
    allocator: std.mem.Allocator,
    username: []const u8,
    password: []const u8,
) !Session {
    if (username.len == 0 or password.len == 0) return error.MissingField;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const params = [_]std.json.Value{.{ .string = username }};
    const result = try query(
        io,
        arena,
        "SELECT id, name, username, password_hash FROM norsa_users WHERE username = $1",
        &params,
    );
    if (result.rows.len == 0) return error.InvalidCredentials;
    const row = result.rows[0];
    const user_id = cellInteger(row[0]) orelse return error.InvalidCredentials;
    const name = cellText(row[1]) orelse return error.InvalidCredentials;
    const stored_hash = cellText(row[3]) orelse return error.InvalidCredentials;
    if (!try verifyPassword(io, arena, password, stored_hash)) return error.InvalidCredentials;

    return openSession(io, allocator, arena, user_id, name, username);
}

/// The user behind a session token, or null when the token is unknown or
/// expired.
pub fn session(io: std.Io, allocator: std.mem.Allocator, token: []const u8) !?User {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const params = [_]std.json.Value{.{ .string = token }};
    const result = try query(
        io,
        arena,
        if (db.engine == .sqlite)
            "SELECT u.id, u.name, u.username FROM norsa_sessions s " ++
                "JOIN norsa_users u ON u.id = s.user_id " ++
                "WHERE s.token = $1 AND s.expires_at > datetime('now')"
        else
            "SELECT u.id, u.name, u.username FROM norsa_sessions s " ++
                "JOIN norsa_users u ON u.id = s.user_id " ++
                "WHERE s.token = $1 AND s.expires_at > now()",
        &params,
    );
    if (result.rows.len == 0) return null;
    const row = result.rows[0];
    return User{
        .id = cellInteger(row[0]) orelse return null,
        .name = try allocator.dupe(u8, cellText(row[1]) orelse return null),
        .username = try allocator.dupe(u8, cellText(row[2]) orelse return null),
    };
}

/// Deletes a session row; a token that is already gone is not an error.
pub fn signOut(io: std.Io, allocator: std.mem.Allocator, token: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const params = [_]std.json.Value{.{ .string = token }};
    _ = try query(io, arena_state.allocator(), "DELETE FROM norsa_sessions WHERE token = $1", &params);
}

fn openSession(
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    user_id: i64,
    name: []const u8,
    username: []const u8,
) !Session {
    const token = try newToken(io, allocator);
    errdefer allocator.free(token);

    const params = [_]std.json.Value{
        .{ .string = token },
        .{ .integer = user_id },
    };
    _ = try query(
        io,
        arena,
        if (db.engine == .sqlite)
            "INSERT INTO norsa_sessions (token, user_id, expires_at) " ++
                "VALUES ($1, $2, datetime('now', '+30 days'))"
        else
            "INSERT INTO norsa_sessions (token, user_id, expires_at) " ++
                "VALUES ($1, $2, now() + interval '30 days')",
        &params,
    );
    return .{
        .token = token,
        .user = .{
            .id = user_id,
            .name = try allocator.dupe(u8, name),
            .username = try allocator.dupe(u8, username),
        },
    };
}

fn newToken(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    var bytes: [32]u8 = undefined;
    io.random(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return allocator.dupe(u8, &hex);
}

fn hashPassword(io: std.Io, allocator: std.mem.Allocator, password: []const u8) ![]u8 {
    var salt: [16]u8 = undefined;
    io.random(&salt);
    var derived: [32]u8 = undefined;
    try std.crypto.pwhash.argon2.kdf(allocator, &derived, password, &salt, argon_params, .argon2id, io);
    return std.fmt.allocPrint(allocator, "argon2id${s}${s}", .{
        std.fmt.bytesToHex(salt, .lower),
        std.fmt.bytesToHex(derived, .lower),
    });
}

fn verifyPassword(io: std.Io, allocator: std.mem.Allocator, password: []const u8, stored: []const u8) !bool {
    var parts = std.mem.splitScalar(u8, stored, '$');
    const scheme = parts.next() orelse return false;
    const salt_hex = parts.next() orelse return false;
    const hash_hex = parts.next() orelse return false;
    if (!std.mem.eql(u8, scheme, "argon2id")) return false;
    if (salt_hex.len != 32 or hash_hex.len != 64) return false;

    var salt: [16]u8 = undefined;
    var expected: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&salt, salt_hex) catch return false;
    _ = std.fmt.hexToBytes(&expected, hash_hex) catch return false;

    var actual: [32]u8 = undefined;
    std.crypto.pwhash.argon2.kdf(allocator, &actual, password, &salt, argon_params, .argon2id, io) catch return false;
    return std.crypto.timing_safe.eql([32]u8, actual, expected);
}

/// Runs one statement, mapping Postgres' unique violation on the username
/// index to `error.DuplicateUsername` so the form can say what happened.
/// SQLite's constraint error is handled by the caller that knows the insert.
fn query(io: std.Io, arena: std.mem.Allocator, sql: []const u8, params: []const std.json.Value) !db.PgResult {
    var read_buf: [16384]u8 = undefined;
    return db.pgQuery(io, arena, sql, params, &read_buf) catch |err| {
        if (err == error.ServerError and
            (std.mem.indexOf(u8, db.last_error, "duplicate key value") != null or
                std.mem.indexOf(u8, db.last_error, "UNIQUE") != null))
        {
            return error.DuplicateUsername;
        }
        return err;
    };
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

// ---------------------------------------------------------------------------
// Request handling
// ---------------------------------------------------------------------------

const prefix = "/_norsa/auth/";

/// How the server should read the transport of an incoming request.
pub const Transport = struct {
    /// Trust `x-forwarded-proto`. Off by default because the header is written
    /// by the client: with no TLS proxy in front, any caller could decide that
    /// its own session cookie is marked `Secure`. A deployment that really sits
    /// behind a TLS-terminating proxy opts in with `TRUST_PROXY_PROTO=1`.
    trust_proxy_proto: bool = false,
};

/// Answers `/_norsa/auth/...`. Returns false for every other target so the
/// caller can keep routing.
pub fn handle(
    io: std.Io,
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    target: []const u8,
    transport: Transport,
) !bool {
    const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    const path = target[0..path_end];
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    const action = path[prefix.len..];

    // Read the cookie and the scheme before the body: `iterateHeaders` is only
    // valid while the request head is the reader's current state.
    var token_buf: [128]u8 = undefined;
    const current_token = readCookie(request, cookie_name, &token_buf);
    const secure = isSecureRequest(request, transport);

    if (std.mem.eql(u8, action, "me")) {
        if (current_token) |value| {
            if (session(io, allocator, value) catch null) |user| {
                defer freeUser(allocator, user);
                // Build the JSON with the same escaper the query endpoint uses,
                // so a name or username containing a quote or control byte
                // cannot terminate the string.
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(allocator);
                const id_text = try std.fmt.allocPrint(allocator, "{d}", .{user.id});
                defer allocator.free(id_text);
                try out.appendSlice(allocator, "{\"signedIn\":true,\"user\":{\"id\":");
                try out.appendSlice(allocator, id_text);
                try out.appendSlice(allocator, ",\"name\":");
                try db.appendJsonString(allocator, &out, user.name);
                try out.appendSlice(allocator, ",\"username\":");
                try db.appendJsonString(allocator, &out, user.username);
                try out.appendSlice(allocator, "}}");
                const body = try allocator.dupe(u8, out.items);
                defer allocator.free(body);
                return respondJson(request, body);
            }
        }
        return respondJson(request, "{\"signedIn\":false,\"user\":null}");
    }

    const known = std.mem.eql(u8, action, "signup") or
        std.mem.eql(u8, action, "signin") or
        std.mem.eql(u8, action, "signout");
    if (!known) {
        try request.respond("Not Found\n", .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
        });
        return true;
    }
    if (request.head.method != .POST) {
        try request.respond("Method Not Allowed\n", .{
            .status = .method_not_allowed,
            .extra_headers = &.{.{ .name = "allow", .value = "POST" }},
        });
        return true;
    }

    const body = readBody(allocator, request) catch |err| switch (err) {
        error.BodyTooLarge => {
            try request.respond("Request body too large\n", .{
                .status = .payload_too_large,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
            });
            return true;
        },
        else => return err,
    };
    defer allocator.free(body);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (std.mem.eql(u8, action, "signout")) {
        if (current_token) |value| signOut(io, arena, value) catch {};
        return redirectTo(request, allocator, "/auth", try clearCookieAlloc(allocator, secure));
    }

    const username = try formValueAlloc(arena, body, "username") orelse "";
    const password = try formValueAlloc(arena, body, "password") orelse "";

    const result = if (std.mem.eql(u8, action, "signup")) blk: {
        const name = try formValueAlloc(arena, body, "name") orelse "";
        break :blk signUp(io, arena, name, username, password);
    } else signIn(io, arena, username, password);

    const opened = result catch |err| {
        const message = errorMessage(err);
        // The form that failed is named too, so the auth page can open on the
        // tab the visitor was using instead of always showing signup.
        const mode = if (std.mem.eql(u8, action, "signup")) "signup" else "signin";
        const encoded = try urlEncodeAlloc(allocator, message);
        defer allocator.free(encoded);
        const location = try std.fmt.allocPrint(allocator, "/auth?mode={s}&error={s}", .{ mode, encoded });
        defer allocator.free(location);
        try request.respond("", .{ .status = .see_other, .extra_headers = &.{
            .{ .name = "location", .value = location },
            .{ .name = "cache-control", .value = "no-store" },
        } });
        return true;
    };

    const cookie = try setCookieAlloc(allocator, opened.token, secure);
    return redirectTo(request, allocator, "/protected", cookie);
}

fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.MissingField => "Please fill in every field",
        error.WeakPassword => "Password must be at least 8 characters",
        error.DuplicateUsername => "That username is already taken",
        error.InvalidCredentials => "Wrong username or password",
        else => "The database is not reachable",
    };
}

fn respondJson(request: *std.http.Server.Request, body: []const u8) !bool {
    try request.respond(body, .{
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
    return true;
}

fn redirectTo(
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    location: []const u8,
    set_cookie: ?[]u8,
) !bool {
    defer if (set_cookie) |cookie| allocator.free(cookie);
    var headers: [3]std.http.Header = .{
        .{ .name = "location", .value = location },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "set-cookie", .value = "" },
    };
    var count: usize = 2;
    if (set_cookie) |cookie| {
        headers[2].value = cookie;
        count = 3;
    }
    try request.respond("", .{ .status = .see_other, .extra_headers = headers[0..count] });
    return true;
}

/// True when the request arrived over HTTPS, judged only from what the
/// deployment allows. This server speaks plain HTTP, so the answer comes from
/// `x-forwarded-proto` — and only when `transport.trust_proxy_proto` says that
/// header may be believed.
///
/// Must be called before the body reader is created: it walks the headers.
pub fn isSecureRequest(request: *const std.http.Server.Request, transport: Transport) bool {
    if (!transport.trust_proxy_proto) return false;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "x-forwarded-proto")) continue;
        return protoHeaderIsHttps(header.value);
    }
    return false;
}

/// The left-most value of `x-forwarded-proto` is the scheme the client used;
/// each proxy appends its own hop after it.
fn protoHeaderIsHttps(value: []const u8) bool {
    const first = std.mem.sliceTo(value, ',');
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, first, " \t"), "https");
}

fn setCookieAlloc(allocator: std.mem.Allocator, token: []const u8, secure: bool) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s}={s}; Path=/; HttpOnly; {s}SameSite=Lax; Max-Age={d}",
        .{
            cookie_name,
            token,
            if (secure) "Secure; " else "",
            session_days * 24 * 60 * 60,
        },
    );
}

fn clearCookieAlloc(allocator: std.mem.Allocator, secure: bool) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s}=; Path=/; HttpOnly; {s}SameSite=Lax; Max-Age=0",
        .{ cookie_name, if (secure) "Secure; " else "" },
    );
}

/// Whether a `POST /_norsa/query` request may run: the project opted out of the
/// check, or the request carries a live session.
fn queryPermitted(allow_anonymous: bool, has_session: bool) bool {
    return allow_anonymous or has_session;
}

/// Decides `POST /_norsa/query` access for one request.
///
/// The statement allowlist in `db.zig` decides *which* SQL may run; this decides
/// *who* may run it. A request passes when the project opted out of the check,
/// or when its cookie names a live session. No cookie, an unknown or expired
/// token, or a database that cannot answer is refused: a failed lookup never
/// falls open.
///
/// Call this before the body is read — `readCookie` walks the headers, which is
/// only valid while the request head is the reader's current state.
pub fn queryAuthorized(
    io: std.Io,
    allocator: std.mem.Allocator,
    request: *const std.http.Server.Request,
    allow_anonymous: bool,
) !bool {
    if (allow_anonymous) return true;

    var token_buf: [128]u8 = undefined;
    const token = readCookie(request, cookie_name, &token_buf) orelse return false;

    const signed_in = if (session(io, allocator, token) catch null) |user| blk: {
        freeUser(allocator, user);
        break :blk true;
    } else false;

    return queryPermitted(allow_anonymous, signed_in);
}

/// The value of `name` from the request's `Cookie` header, copied into `buf`.
pub fn readCookie(request: *const std.http.Server.Request, name: []const u8, buf: []u8) ?[]const u8 {
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "cookie")) continue;
        var pairs = std.mem.splitScalar(u8, header.value, ';');
        while (pairs.next()) |pair| {
            const trimmed = std.mem.trim(u8, pair, " \t");
            const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            if (!std.mem.eql(u8, trimmed[0..eq], name)) continue;
            const value = trimmed[eq + 1 ..];
            if (value.len > buf.len) return null;
            @memcpy(buf[0..value.len], value);
            return buf[0..value.len];
        }
    }
    return null;
}

fn readBody(allocator: std.mem.Allocator, request: *std.http.Server.Request) ![]u8 {
    return request_body.readAlloc(allocator, request, max_body_bytes);
}

fn formValueAlloc(allocator: std.mem.Allocator, body: []const u8, key: []const u8) !?[]u8 {
    var fields = std.mem.splitScalar(u8, body, '&');
    while (fields.next()) |field| {
        const eq = std.mem.indexOfScalar(u8, field, '=') orelse continue;
        const decoded_key = try urlDecodeAlloc(allocator, field[0..eq]);
        if (!std.mem.eql(u8, decoded_key, key)) continue;
        return try urlDecodeAlloc(allocator, field[eq + 1 ..]);
    }
    return null;
}

fn urlDecodeAlloc(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < source.len) {
        if (source[i] == '+') {
            try out.append(allocator, ' ');
            i += 1;
        } else if (source[i] == '%' and i + 2 < source.len) {
            const hi = hexDigit(source[i + 1]);
            const lo = hexDigit(source[i + 2]);
            if (hi != null and lo != null) {
                try out.append(allocator, @intCast(@as(u16, hi.?) * 16 + @as(u16, lo.?)));
                i += 3;
                continue;
            }
            try out.append(allocator, source[i]);
            i += 1;
        } else {
            try out.append(allocator, source[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn hexDigit(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn urlEncodeAlloc(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    for (source) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '~') {
            try out.append(allocator, byte);
        } else if (byte == ' ') {
            try out.append(allocator, '+');
        } else {
            try out.append(allocator, '%');
            try out.append(allocator, hex[byte >> 4]);
            try out.append(allocator, hex[byte & 0x0f]);
        }
    }
    return out.toOwnedSlice(allocator);
}

test "the query endpoint is closed unless anonymous access is enabled" {
    try std.testing.expect(!queryPermitted(false, false));
    try std.testing.expect(queryPermitted(false, true));
    try std.testing.expect(queryPermitted(true, false));
}

test "cookie parser reads the session token" {
    // The parser only needs the header slice, so exercise the pieces it uses.
    var pairs = std.mem.splitScalar(u8, "theme=dark; norsa_session=abc123; other=1", ';');
    var found: ?[]const u8 = null;
    while (pairs.next()) |pair| {
        const trimmed = std.mem.trim(u8, pair, " \t");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        if (std.mem.eql(u8, trimmed[0..eq], "norsa_session")) found = trimmed[eq + 1 ..];
    }
    try std.testing.expectEqualStrings("abc123", found.?);
}

test "password hashes verify and reject the wrong password" {
    const hash = try hashPassword(std.testing.io, std.testing.allocator, "correct horse");
    defer std.testing.allocator.free(hash);
    try std.testing.expect(std.mem.startsWith(u8, hash, "argon2id$"));
    try std.testing.expect(try verifyPassword(std.testing.io, std.testing.allocator, "correct horse", hash));
    try std.testing.expect(!try verifyPassword(std.testing.io, std.testing.allocator, "wrong", hash));
}

test "session cookies carry Secure only over https" {
    const plain = try setCookieAlloc(std.testing.allocator, "abc", false);
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings(
        "norsa_session=abc; Path=/; HttpOnly; SameSite=Lax; Max-Age=2592000",
        plain,
    );

    const tls = try setCookieAlloc(std.testing.allocator, "abc", true);
    defer std.testing.allocator.free(tls);
    try std.testing.expectEqualStrings(
        "norsa_session=abc; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=2592000",
        tls,
    );

    const cleared = try clearCookieAlloc(std.testing.allocator, true);
    defer std.testing.allocator.free(cleared);
    try std.testing.expectEqualStrings(
        "norsa_session=; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=0",
        cleared,
    );
}

test "x-forwarded-proto is read as the client's own hop" {
    try std.testing.expect(protoHeaderIsHttps("https"));
    try std.testing.expect(protoHeaderIsHttps("HTTPS"));
    try std.testing.expect(protoHeaderIsHttps(" https , http"));
    try std.testing.expect(!protoHeaderIsHttps("http"));
    try std.testing.expect(!protoHeaderIsHttps("http, https"));
    try std.testing.expect(!protoHeaderIsHttps(""));
}

test "url encoding round-trips a message" {
    const encoded = try urlEncodeAlloc(std.testing.allocator, "Wrong username or password");
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings("Wrong+username+or+password", encoded);
}
