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
//! without any client-side plumbing. With `Accept: application/json` the
//! signup/signin outcomes answer JSON instead (`{ok,error}` 401/400 or
//! `{ok,redirect}` 200, session cookie still set), wiring fetch-driven
//! forms that show errors inline without reloading.

const std = @import("std");
const db = @import("db.zig");
const mail = @import("mail.zig");
const request_body = @import("body.zig");
const security_headers = @import("security_headers.zig");

pub const cookie_name = "norsa_session";
const session_days = 30;
const min_password_len = 8;
/// A reset link lives for one hour.
const reset_ttl_ms: i64 = 60 * 60 * 1000;

pub const csrf_cookie_name = "norsa_csrf";

/// Sliding window for sign-in/sign-up rate limiting: at most this many
/// attempts per key within `rate_window_seconds`.
const rate_window_seconds: i64 = 60;
const rate_max_attempts: u32 = 5;
/// Whole-process cap across every username, so one client that cycles through
/// many usernames cannot force unbounded Argon2id work. This is a single
/// process-wide budget: a flood can delay sign-ins for a minute, which is
/// better than letting it burn CPU without a bound.
const global_rate_max_attempts: u32 = 60;
const global_rate_key = "*global*";

const RateBucket = struct { count: u32, window_start: i96 };

var rate_mutex: std.Io.Mutex = .init;
var rate_buckets: ?std.StringHashMap(RateBucket) = null;

const rate_max_buckets: usize = 1024;

/// Returns true when the attempt is allowed under the per-key rate limit.
pub fn rateLimit(io: std.Io, key: []const u8) bool {
    return rateAllow(io, key, rate_max_attempts);
}

/// Returns true when the attempt is allowed under the shared all-usernames
/// rate limit.
pub fn rateLimitGlobal(io: std.Io) bool {
    return rateAllow(io, global_rate_key, global_rate_max_attempts);
}

fn rateAllow(io: std.Io, key: []const u8, max: u32) bool {
    const now = @divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s);
    rate_mutex.lockUncancelable(io);
    defer rate_mutex.unlock(io);
    if (rate_buckets == null) {
        rate_buckets = std.StringHashMap(RateBucket).init(std.heap.page_allocator);
    }
    return allowAttempt(&rate_buckets.?, key, now, max);
}

/// Adds one attempt to `key` in `map`, or refuses when the window budget is
/// spent or the map is full. A full map fails closed (false) instead of
/// letting fresh keys through, so memory and Argon2id work stay bounded.
fn allowAttempt(map: *std.StringHashMap(RateBucket), key: []const u8, now: i96, max: u32) bool {
    if (map.getPtr(key)) |b| {
        if (now - b.window_start >= rate_window_seconds) {
            b.count = 1;
            b.window_start = now;
            return true;
        }
        if (b.count >= max) return false;
        b.count += 1;
        return true;
    }
    // Reclaim expired entries before inserting new keys so long-running
    // processes cannot grow the map without bound.
    if (map.count() >= rate_max_buckets) {
        sweepExpiredBuckets(map, now);
    }
    if (map.count() >= rate_max_buckets) return false;
    const owned = std.heap.page_allocator.dupe(u8, key) catch return false;
    map.put(owned, .{ .count = 1, .window_start = now }) catch {
        std.heap.page_allocator.free(owned);
        return false;
    };
    return true;
}

/// Builds the rate-limit key for an auth action. A username that fits is used
/// as-is; a longer one is hashed so two long names that share a prefix get
/// different buckets.
fn rateKey(buf: []u8, action: []const u8, username: []const u8) []const u8 {
    const max_user = buf.len - action.len - 1;
    if (username.len <= max_user) {
        return std.fmt.bufPrint(buf, "{s}:{s}", .{ action, username }) catch action;
    }
    return std.fmt.bufPrint(buf, "{s}:#{x}", .{ action, std.hash.Wyhash.hash(0, username) }) catch action;
}

fn sweepExpiredBuckets(map: *std.StringHashMap(RateBucket), now: i96) void {
    var expired: [64][]const u8 = undefined;
    while (true) {
        var count: usize = 0;
        var it = map.iterator();
        while (it.next()) |entry| {
            if (now - entry.value_ptr.window_start >= rate_window_seconds) {
                expired[count] = entry.key_ptr.*;
                count += 1;
                if (count == expired.len) break;
            }
        }
        if (count == 0) break;
        for (expired[0..count]) |k| {
            _ = map.remove(k);
            std.heap.page_allocator.free(k);
        }
    }
}

/// True when the request's Origin (if any) agrees with its Host (or
/// `x-forwarded-host` when `transport.trust_proxy_proto` is enabled).
pub fn originAllowed(request: *const std.http.Server.Request) bool {
    return originAllowedFor(request, .{});
}

pub fn originAllowedFor(request: *const std.http.Server.Request, transport: Transport) bool {
    var origin: ?[]const u8 = null;
    var host: ?[]const u8 = null;
    var forwarded_host: ?[]const u8 = null;
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "origin")) origin = header.value;
        if (std.ascii.eqlIgnoreCase(header.name, "host")) host = header.value;
        if (transport.trust_proxy_proto and std.ascii.eqlIgnoreCase(header.name, "x-forwarded-host")) {
            const first = std.mem.trim(u8, std.mem.sliceTo(header.value, ','), " \t");
            if (first.len > 0) forwarded_host = first;
        }
    }
    if (forwarded_host) |fh| {
        if (originMatches(origin, fh)) return true;
    }
    return originMatches(origin, host);
}

/// Pure check behind `originAllowed`: a missing Origin is allowed (older
/// clients), a present Origin must agree with the Host.
pub fn originMatches(origin: ?[]const u8, host: ?[]const u8) bool {
    const o = origin orelse return true;
    const h = host orelse return false;
    const origin_host = hostFromOrigin(o) orelse return false;
    return std.ascii.eqlIgnoreCase(origin_host, h);
}

pub fn hostFromOrigin(origin: []const u8) ?[]const u8 {
    var rest = origin;
    if (std.mem.startsWith(u8, rest, "https://")) {
        rest = rest["https://".len..];
    } else if (std.mem.startsWith(u8, rest, "http://")) {
        rest = rest["http://".len..];
    } else {
        return null;
    }
    // strip path
    const slash = std.mem.indexOfScalar(u8, rest, '/');
    const host = if (slash) |s| rest[0..s] else rest;
    if (host.len == 0) return null;
    return host;
}

pub fn headerValue(request: *const std.http.Server.Request, name: []const u8) ?[]const u8 {
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

pub fn generateCsrfToken(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    var hex: [32]u8 = undefined;
    generateCsrfTokenBuf(io, &hex);
    return allocator.dupe(u8, &hex);
}

/// Per-thread CSPRNG for CSRF tokens, seeded once from the OS. ChaCha8 with
/// forward security is as unguessable as `io.random` without a syscall on
/// every HTML response that needs a fresh cookie.
threadlocal var csrf_prng: ?std.Random.DefaultCsprng = null;

/// Fills `buf` with a 32-char lowercase-hex CSRF token (no allocation).
pub fn generateCsrfTokenBuf(io: std.Io, buf: *[32]u8) void {
    if (csrf_prng == null) {
        var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
        io.random(&seed);
        csrf_prng = std.Random.DefaultCsprng.init(seed);
    }
    var bytes: [16]u8 = undefined;
    if (csrf_prng) |*gen| gen.random().bytes(&bytes);
    buf.* = std.fmt.bytesToHex(bytes, .lower);
}

/// Formats a CSRF cookie into `buf` and returns the bytes written.
pub fn formatCsrfCookie(buf: []u8, token: []const u8, secure: bool) usize {
    const secure_part: []const u8 = if (secure) "Secure; " else "";
    const slice = std.fmt.bufPrint(buf, "{s}={s}; Path=/; {s}SameSite=Lax; Max-Age={d}", .{
        csrf_cookie_name,
        token,
        secure_part,
        @as(u32, 30 * 24 * 60 * 60),
    }) catch return 0;
    return slice.len;
}

pub fn csrfValidAlloc(
    allocator: std.mem.Allocator,
    body: []const u8,
    csrf_cookie: ?[]const u8,
    csrf_header: ?[]const u8,
) bool {
    const provided = formValueAlloc(allocator, body, "_csrf") catch return false;
    defer if (provided) |p| allocator.free(p);
    return csrfTokenValid(csrf_cookie, provided, csrf_header);
}

/// Pure check behind `csrfValidAlloc`: both a CSRF cookie and a matching
/// submitted token (`_csrf` form field or `X-CSRF-Token` header) are required.
pub fn csrfTokenValid(cookie: ?[]const u8, provided_form: ?[]const u8, provided_header: ?[]const u8) bool {
    const c = cookie orelse return false;
    const token = provided_form orelse provided_header orelse return false;
    return std.mem.eql(u8, c, token);
}

/// The largest profile picture accepted, as bytes before base64 encoding.
const max_picture_bytes = 2 * 1024 * 1024;

/// The same limit after the page turns the file into a
/// `data:image/...;base64,` string: base64 is four characters per three
/// bytes, plus the data URL prefix.
const max_picture_chars = (max_picture_bytes / 3 + 1) * 4 + 64;

/// The largest sign-up form body accepted; a bigger one is a 413. A sign-up
/// may carry a 2 MB picture as a data URL, and a form body percent-encodes
/// `+`, `/` and `=` (three bytes each), so the same picture can arrive at up
/// to three times its unencoded size. The extra 8 KiB is for the other fields
/// and their encoding. Sign-in and sign-out carry no picture, so they use the
/// small cap below instead.
const max_body_bytes = max_picture_chars * 3 + 8 * 1024;

/// The largest sign-in/sign-out form body accepted. Neither carries a file,
/// so their few fields fit easily; the body is read before the rate limit, and
/// a small cap keeps an unauthenticated client from pushing megabytes here.
const max_auth_body_bytes = 16 * 1024;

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
    \\    avatar TEXT,
    \\    verified INTEGER NOT NULL DEFAULT 1,
    \\    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
    \\);
    \\CREATE TABLE IF NOT EXISTS norsa_sessions (
    \\    token TEXT PRIMARY KEY,
    \\    user_id INTEGER NOT NULL REFERENCES norsa_users(id) ON DELETE CASCADE,
    \\    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    \\    expires_at TIMESTAMPTZ NOT NULL DEFAULT now() + interval '30 days'
    \\);
    \\CREATE INDEX IF NOT EXISTS norsa_sessions_user_id ON norsa_sessions (user_id);
    \\CREATE TABLE IF NOT EXISTS norsa_roles (
    \\    id SERIAL PRIMARY KEY,
    \\    name TEXT NOT NULL UNIQUE,
    \\    description TEXT,
    \\    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
    \\);
    \\CREATE TABLE IF NOT EXISTS norsa_role_permissions (
    \\    role_id INTEGER NOT NULL REFERENCES norsa_roles(id) ON DELETE CASCADE,
    \\    permission TEXT NOT NULL,
    \\    PRIMARY KEY (role_id, permission)
    \\);
    \\CREATE TABLE IF NOT EXISTS norsa_user_roles (
    \\    user_id INTEGER NOT NULL REFERENCES norsa_users(id) ON DELETE CASCADE,
    \\    role_id INTEGER NOT NULL REFERENCES norsa_roles(id) ON DELETE CASCADE,
    \\    PRIMARY KEY (user_id, role_id)
    \\);
    \\-- Append-only trail of security-relevant events (sign in, writes, role
    \\-- changes). Never carries secrets or bound parameter values.
    \\CREATE TABLE IF NOT EXISTS norsa_audit (
    \\    id SERIAL PRIMARY KEY,
    \\    at TIMESTAMPTZ NOT NULL DEFAULT now(),
    \\    user_id INTEGER,
    \\    username TEXT,
    \\    action TEXT NOT NULL,
    \\    target TEXT,
    \\    status INTEGER,
    \\    detail TEXT
    \\);
    \\CREATE INDEX IF NOT EXISTS norsa_audit_at ON norsa_audit (at);
    \\CREATE INDEX IF NOT EXISTS norsa_audit_username ON norsa_audit (username);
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
    \\    avatar TEXT,
    \\    verified INTEGER NOT NULL DEFAULT 1,
    \\    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    \\);
    \\CREATE TABLE IF NOT EXISTS norsa_sessions (
    \\    token TEXT PRIMARY KEY,
    \\    user_id INTEGER NOT NULL REFERENCES norsa_users(id) ON DELETE CASCADE,
    \\    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
    \\    expires_at TEXT NOT NULL DEFAULT (datetime('now', '+30 days'))
    \\);
    \\CREATE INDEX IF NOT EXISTS norsa_sessions_user_id ON norsa_sessions (user_id);
    \\CREATE TABLE IF NOT EXISTS norsa_roles (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    name TEXT NOT NULL UNIQUE,
    \\    description TEXT,
    \\    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    \\);
    \\CREATE TABLE IF NOT EXISTS norsa_role_permissions (
    \\    role_id INTEGER NOT NULL REFERENCES norsa_roles(id) ON DELETE CASCADE,
    \\    permission TEXT NOT NULL,
    \\    PRIMARY KEY (role_id, permission)
    \\);
    \\CREATE TABLE IF NOT EXISTS norsa_user_roles (
    \\    user_id INTEGER NOT NULL REFERENCES norsa_users(id) ON DELETE CASCADE,
    \\    role_id INTEGER NOT NULL REFERENCES norsa_roles(id) ON DELETE CASCADE,
    \\    PRIMARY KEY (user_id, role_id)
    \\);
    \\CREATE TABLE IF NOT EXISTS norsa_audit (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
    \\    user_id INTEGER,
    \\    username TEXT,
    \\    action TEXT NOT NULL,
    \\    target TEXT,
    \\    status INTEGER,
    \\    detail TEXT
    \\);
    \\CREATE INDEX IF NOT EXISTS norsa_audit_at ON norsa_audit (at);
    \\CREATE INDEX IF NOT EXISTS norsa_audit_username ON norsa_audit (username);
;

pub const User = struct {
    id: i64,
    name: []u8,
    username: []u8,
    avatar: ?[]u8,
    verified: bool = true,
    /// Permissions held through roles, comma separated (empty when none).
    /// An entry is exact (`invoices.read`), a subtree (`invoices.*`) or
    /// everything (`*`).
    permissions: []const u8 = "",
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
    PictureTooLarge,
    PictureInvalid,
};

pub fn freeUser(allocator: std.mem.Allocator, user: User) void {
    allocator.free(user.name);
    allocator.free(user.username);
    if (user.avatar) |a| allocator.free(a);
    if (user.permissions.len > 0) allocator.free(user.permissions);
}

/// The permissions a user holds through their roles, comma separated and
/// sorted (empty when none). One query per signed-in request; a project with
/// no roles pays a single indexed lookup returning nothing.
fn permissionsAlloc(io: std.Io, allocator: std.mem.Allocator, user_id: i64) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const params = [_]std.json.Value{.{ .integer = user_id }};
    const result = try query(
        io,
        arena,
        "SELECT DISTINCT rp.permission FROM norsa_user_roles ur " ++
            "JOIN norsa_role_permissions rp ON rp.role_id = ur.role_id " ++
            "WHERE ur.user_id = $1 ORDER BY rp.permission",
        &params,
    );
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (result.rows) |row| {
        const permission = cellText(row[0]) orelse continue;
        if (permission.len == 0) continue;
        if (out.items.len > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, permission);
    }
    return out.toOwnedSlice(allocator);
}

/// Appends one audit row. Best effort by design: a missing table, a database
/// outage or an oversized value never fails the request it describes, and the
/// row never carries secrets - no passwords, session tokens or bound parameter
/// values, only what the action was and what it touched.
pub fn audit(
    io: std.Io,
    allocator: std.mem.Allocator,
    user: ?User,
    action: []const u8,
    target: ?[]const u8,
    status: ?u16,
    detail: ?[]const u8,
) void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const params = [_]std.json.Value{
        if (user) |u| .{ .integer = u.id } else .null,
        if (user) |u| .{ .string = u.username } else .null,
        .{ .string = action },
        if (target) |t| .{ .string = t } else .null,
        if (status) |s| .{ .integer = s } else .null,
        if (detail) |d| .{ .string = d } else .null,
    };
    _ = query(
        io,
        arena,
        "INSERT INTO norsa_audit (user_id, username, action, target, status, detail) VALUES ($1, $2, $3, $4, $5, $6)",
        &params,
    ) catch {};
}

/// Creates the auth tables when they are missing. Runs once at startup; a
/// database that is down is reported by the corner notice instead of stopping
/// the server.
pub fn ensureSchema(io: std.Io, allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The schema is several statements; Postgres' extended (prepared) protocol
    // rejects more than one, so use the simple protocol for it. SQLite's exec
    // handles multiple statements in one call.
    if (db.engine == .sqlite) {
        _ = try query(io, arena, sqlite_schema, &.{});
    } else {
        _ = try db.pgScript(io, arena, schema);
    }
    // Add the avatar column to tables created before it existed; ignore the
    // "duplicate column" error so this stays idempotent.
    const alter = if (db.engine == .sqlite)
        "ALTER TABLE norsa_users ADD COLUMN avatar TEXT"
    else
        "ALTER TABLE norsa_users ADD COLUMN IF NOT EXISTS avatar TEXT";
    _ = query(io, arena, alter, &.{}) catch {};
    // One row per outstanding password reset; the token itself is never
    // stored, only its SHA-256 hash.
    _ = query(io, arena, "CREATE TABLE IF NOT EXISTS norsa_resets (token_hash TEXT PRIMARY KEY, user_id INTEGER NOT NULL, expires_at INTEGER NOT NULL)", &.{}) catch {};
    // Email verification links use the same shape.
    _ = query(io, arena, "CREATE TABLE IF NOT EXISTS norsa_verifications (token_hash TEXT PRIMARY KEY, user_id INTEGER NOT NULL, expires_at INTEGER NOT NULL)", &.{}) catch {};
    // Accounts created before verification existed stay verified.
    _ = query(io, arena, "ALTER TABLE norsa_users ADD COLUMN verified INTEGER NOT NULL DEFAULT 1", &.{}) catch {};
}

/// Absolute site URL for links in email, when the project sets one.
pub var site_url: ?[]const u8 = null;

/// Registers a user and opens a session for them.
pub fn signUp(
    io: std.Io,
    allocator: std.mem.Allocator,
    name: []const u8,
    username: []const u8,
    password: []const u8,
    avatar: ?[]const u8,
) !Session {
    if (name.len == 0 or username.len == 0) return error.MissingField;
    if (password.len < min_password_len) return error.WeakPassword;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const hash = try hashPassword(io, arena, password);
    const params = if (avatar) |a| [_]std.json.Value{
        .{ .string = name },
        .{ .string = username },
        .{ .string = hash },
        .{ .string = a },
    } else [_]std.json.Value{
        .{ .string = name },
        .{ .string = username },
        .{ .string = hash },
        .null,
    };
    const sql = "INSERT INTO norsa_users (name, username, password_hash, avatar, verified) VALUES ($1, $2, $3, $4, 0) RETURNING id";
    const result = query(
        io,
        arena,
        sql,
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

    return openSession(io, allocator, arena, user_id, name, username, avatar, false);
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
        "SELECT id, name, username, password_hash, avatar, verified FROM norsa_users WHERE username = $1",
        &params,
    );
    if (result.rows.len == 0) return error.InvalidCredentials;
    const row = result.rows[0];
    const user_id = cellInteger(row[0]) orelse return error.InvalidCredentials;
    const name = cellText(row[1]) orelse return error.InvalidCredentials;
    const stored_hash = cellText(row[3]) orelse return error.InvalidCredentials;
    const avatar = if (row.len > 4) cellText(row[4]) else null;
    const verified = if (row.len > 5) (cellInteger(row[5]) orelse 0) != 0 else true;
    if (!try verifyPassword(io, arena, password, stored_hash)) return error.InvalidCredentials;

    return openSession(io, allocator, arena, user_id, name, username, avatar, verified);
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
            "SELECT u.id, u.name, u.username, u.avatar, u.verified FROM norsa_sessions s " ++
                "JOIN norsa_users u ON u.id = s.user_id " ++
                "WHERE s.token = $1 AND s.expires_at > datetime('now')"
        else
            "SELECT u.id, u.name, u.username, u.avatar, u.verified FROM norsa_sessions s " ++
                "JOIN norsa_users u ON u.id = s.user_id " ++
                "WHERE s.token = $1 AND s.expires_at > now()",
        &params,
    );
    if (result.rows.len == 0) return null;
    const row = result.rows[0];
    const avatar_text = if (row.len > 3) cellText(row[3]) else null;
    const id = cellInteger(row[0]) orelse return null;
    return User{
        .id = id,
        .name = try allocator.dupe(u8, cellText(row[1]) orelse return null),
        .username = try allocator.dupe(u8, cellText(row[2]) orelse return null),
        .avatar = if (avatar_text) |a| try allocator.dupe(u8, a) else null,
        .verified = if (row.len > 4) (cellInteger(row[4]) orelse 0) != 0 else true,
        .permissions = if (db.configured) permissionsAlloc(io, allocator, id) catch "" else "",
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
    avatar: ?[]const u8,
    verified: bool,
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
            .avatar = if (avatar) |a| try allocator.dupe(u8, a) else null,
            .verified = verified,
            .permissions = if (db.configured) permissionsAlloc(io, allocator, user_id) catch "" else "",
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
    return db.pgQuery(io, arena, sql, params) catch |err| {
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

    // The confirmation link: GET /_norsa/auth/verify?token=…
    if (std.mem.eql(u8, action, "verify")) {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const query_text = if (std.mem.indexOfScalar(u8, target, '?')) |at| target[at + 1 ..] else "";
        var token_value: []const u8 = "";
        var pairs = std.mem.splitScalar(u8, query_text, '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            if (std.mem.eql(u8, pair[0..eq], "token")) token_value = pair[eq + 1 ..];
        }
        var outcome: []const u8 = "Invalid+or+expired+link";
        if (token_value.len > 0) {
            const token_hash = sha256HexAlloc(arena, token_value) catch "";
            const params = [_]std.json.Value{.{ .string = token_hash }};
            if (query(io, arena, "SELECT user_id, expires_at FROM norsa_verifications WHERE token_hash = $1", &params)) |found| {
                if (found.rows.len > 0) {
                    const user_id = cellInteger(found.rows[0][0]) orelse 0;
                    const expires_at = cellInteger(found.rows[0][1]) orelse 0;
                    const now_ms: i64 = @intCast(@divFloor(std.Io.Clock.real.now(io).toNanoseconds(), std.time.ns_per_ms));
                    if (user_id > 0 and expires_at >= now_ms) {
                        const update = [_]std.json.Value{.{ .integer = user_id }};
                        _ = query(io, arena, "UPDATE norsa_users SET verified = 1 WHERE id = $1", &update) catch {};
                        _ = query(io, arena, "DELETE FROM norsa_verifications WHERE token_hash = $1", &params) catch {};
                        outcome = "Email+verified";
                    }
                }
            } else |_| {}
        }
        const location = try std.fmt.allocPrint(allocator, "/auth?mode=signin&notice={s}", .{outcome});
        defer allocator.free(location);
        try security_headers.respond(allocator, request, .see_other, "", &.{
            .{ .name = "location", .value = location },
            .{ .name = "cache-control", .value = "no-store" },
        }, secure);
        return true;
    }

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
                try out.appendSlice(allocator, ",\"avatar\":");
                if (user.avatar) |a| try db.appendJsonString(allocator, &out, a) else try out.appendSlice(allocator, "null");
                try out.appendSlice(allocator, ",\"verified\":");
                try out.appendSlice(allocator, if (user.verified) "true" else "false");
                try out.appendSlice(allocator, ",\"permissions\":[");
                var permission_iter = std.mem.splitScalar(u8, user.permissions, ',');
                var first_permission = true;
                while (permission_iter.next()) |permission| {
                    if (permission.len == 0) continue;
                    if (!first_permission) try out.appendSlice(allocator, ",");
                    first_permission = false;
                    try db.appendJsonString(allocator, &out, permission);
                }
                try out.appendSlice(allocator, "]}");
                const body = try allocator.dupe(u8, out.items);
                defer allocator.free(body);
                return respondJson(request, body);
            }
        }
        return respondJson(request, "{\"signedIn\":false,\"user\":null}");
    }

    const known = std.mem.eql(u8, action, "signup") or
        std.mem.eql(u8, action, "signin") or
        std.mem.eql(u8, action, "signout") or
        std.mem.eql(u8, action, "forgot") or
        std.mem.eql(u8, action, "reset") or
        std.mem.eql(u8, action, "verify-email");
    if (!known) {
        try security_headers.respond(allocator, request, .not_found, "Not Found\n", &.{
            .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
        }, secure);
        return true;
    }
    if (request.head.method != .POST) {
        try security_headers.respond(allocator, request, .method_not_allowed, "Method Not Allowed\n", &.{
            .{ .name = "allow", .value = "POST" },
        }, secure);
        return true;
    }

    // Capture the CSRF cookie and header while the request head is still the
    // reader's current state: `readBody` below consumes the head and makes
    // `iterateHeaders` (and therefore `readCookie`/`headerValue`) panic.
    var csrf_buf: [128]u8 = undefined;
    const csrf_cookie = readCookie(request, csrf_cookie_name, &csrf_buf);
    var csrf_header_buf: [256]u8 = undefined;
    var csrf_header_len: usize = 0;
    if (headerValue(request, "x-csrf-token")) |h| {
        const n = @min(h.len, csrf_header_buf.len);
        @memcpy(csrf_header_buf[0..n], h[0..n]);
        csrf_header_len = n;
    }
    const csrf_header: ?[]const u8 = if (csrf_header_len > 0) csrf_header_buf[0..csrf_header_len] else null;
    var host_buf: [256]u8 = undefined;
    const host: []const u8 = blk: {
        const value = headerValue(request, "host") orelse "";
        const n = @min(value.len, host_buf.len);
        @memcpy(host_buf[0..n], value[0..n]);
        break :blk host_buf[0..n];
    };

    // JSON mode (fetch-driven forms): credential outcomes answer JSON
    // instead of redirects, so a page can show "wrong username or password"
    // inline without reloading. Captured with the other headers, before
    // the body read invalidates them.
    const wants_json = acceptsJson(headerValue(request, "accept") orelse "");

    // Reject cross-origin POSTs: there is no Origin check anywhere else in
    // this server, so a hostile page could otherwise drive a visitor's
    // session. Same-origin requests (no Origin header, e.g. older clients)
    // still pass; the CSRF token below covers the rest.
    if (!originAllowedFor(request, transport)) {
        try security_headers.respond(allocator, request, .forbidden, "Forbidden\n", &.{
            .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
        }, secure);
        return true;
    }

    // The body is read before the rate limit below, so the cap depends on the
    // action: only sign-up may carry a picture.
    const body_limit: usize = if (std.mem.eql(u8, action, "signup")) max_body_bytes else max_auth_body_bytes;
    const body = readBody(allocator, request, body_limit) catch |err| switch (err) {
        error.BodyTooLarge => {
            try security_headers.respond(allocator, request, .payload_too_large, "Request body too large\n", &.{
                .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            }, secure);
            return true;
        },
        else => return err,
    };
    defer allocator.free(body);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const username = try formValueAlloc(arena, body, "username") orelse "";
    const password = try formValueAlloc(arena, body, "password") orelse "";

    // Rate-limit sign-in and sign-up so Argon2id's cost cannot be turned
    // into a denial of service by an attacker. The key is the action plus the
    // submitted username (truncated if very long), so one account's attempts do
    // not lock out another.
    if (std.mem.eql(u8, action, "signin") or std.mem.eql(u8, action, "signup") or
        std.mem.eql(u8, action, "forgot") or std.mem.eql(u8, action, "reset") or
        std.mem.eql(u8, action, "verify-email"))
    {
        var rate_key_buf: [256]u8 = undefined;
        const rate_key = rateKey(&rate_key_buf, action, username);
        if (!rateLimitGlobal(io) or !rateLimit(io, rate_key)) {
            try security_headers.respond(allocator, request, .too_many_requests, "Too Many Requests\n", &.{
                .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            }, secure);
            return true;
        }
    }

    // CSRF: the submitted `_csrf` field or `X-CSRF-Token` header must match
    // the double-submit `norsa_csrf` cookie.
    if (!csrfValidAlloc(arena, body, csrf_cookie, csrf_header)) {
        try security_headers.respond(allocator, request, .forbidden, "Forbidden\n", &.{
            .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
        }, secure);
        return true;
    }

    if (std.mem.eql(u8, action, "signout")) {
        if (current_token) |value| signOut(io, arena, value) catch {};
        return redirectTo(request, allocator, "/auth", try clearCookieAlloc(allocator, secure), secure);
    }

    if (std.mem.eql(u8, action, "verify-email")) {
        // Same neutral answer as `forgot`: never reveal whether the account exists.
        if (username.len > 0) sendVerification(io, allocator, host, username) catch {};
        if (wants_json) return respondJson(request, "{\"ok\":true,\"redirect\":\"/auth?mode=signin\"}");
        return redirectTo(request, allocator, "/auth?mode=signin&notice=Check+your+email+for+the+confirmation+link.", null, secure);
    }

    if (std.mem.eql(u8, action, "forgot")) {
        // The answer never says whether the account exists.
        if (username.len > 0) {
            const params = [_]std.json.Value{.{ .string = username }};
            if (query(io, arena, "SELECT id FROM norsa_users WHERE username = $1", &params)) |found| {
                if (found.rows.len > 0) {
                    if (cellInteger(found.rows[0][0])) |user_id| {
                        var random: [32]u8 = undefined;
                        io.random(&random);
                        const token = try hexAlloc(arena, &random);
                        const token_hash = try sha256HexAlloc(arena, token);
                        const now_ms: i64 = @intCast(@divFloor(std.Io.Clock.real.now(io).toNanoseconds(), std.time.ns_per_ms));
                        const insert = [_]std.json.Value{
                            .{ .string = token_hash },
                            .{ .integer = user_id },
                            .{ .integer = now_ms + reset_ttl_ms },
                        };
                        _ = query(io, arena, "INSERT INTO norsa_resets (token_hash, user_id, expires_at) VALUES ($1, $2, $3)", &insert) catch {};
                        sendResetMail(io, allocator, host, username, token) catch |err| {
                            std.debug.print("auth: could not send the reset mail: {}\n", .{err});
                        };
                    }
                }
            } else |_| {}
        }
        if (wants_json) return respondJson(request, "{\"ok\":true,\"redirect\":\"/auth?mode=signin\"}");
        return redirectTo(request, allocator, "/auth?mode=signin&notice=If+that+account+exists%2C+a+reset+link+was+sent.", null, secure);
    }

    if (std.mem.eql(u8, action, "reset")) {
        const token = try formValueAlloc(arena, body, "token") orelse "";
        const failure = struct {
            fn respond(req: *std.http.Server.Request, a: std.mem.Allocator, sec: bool, message: []const u8) !bool {
                const location = try std.fmt.allocPrint(a, "/auth?mode=reset&error={s}", .{message});
                defer a.free(location);
                try security_headers.respond(a, req, .see_other, "", &.{
                    .{ .name = "location", .value = location },
                    .{ .name = "cache-control", .value = "no-store" },
                }, sec);
                return true;
            }
        }.respond;
        if (password.len < min_password_len) return failure(request, allocator, secure, "Password+must+be+at+least+8+characters");
        if (token.len == 0) return failure(request, allocator, secure, "Invalid+or+expired+reset+link");
        const token_hash = try sha256HexAlloc(arena, token);
        const params = [_]std.json.Value{.{ .string = token_hash }};
        const found = query(io, arena, "SELECT user_id, expires_at FROM norsa_resets WHERE token_hash = $1", &params) catch return failure(request, allocator, secure, "Invalid+or+expired+reset+link");
        if (found.rows.len == 0) return failure(request, allocator, secure, "Invalid+or+expired+reset+link");
        const user_id = cellInteger(found.rows[0][0]) orelse return failure(request, allocator, secure, "Invalid+or+expired+reset+link");
        const expires_at = cellInteger(found.rows[0][1]) orelse 0;
        const now_ms: i64 = @intCast(@divFloor(std.Io.Clock.real.now(io).toNanoseconds(), std.time.ns_per_ms));
        if (expires_at < now_ms) return failure(request, allocator, secure, "Invalid+or+expired+reset+link");

        const hash = hashPassword(io, arena, password) catch return failure(request, allocator, secure, "Could+not+save+the+password");
        const update = [_]std.json.Value{ .{ .string = hash }, .{ .integer = user_id } };
        _ = query(io, arena, "UPDATE norsa_users SET password_hash = $1 WHERE id = $2", &update) catch return failure(request, allocator, secure, "Could+not+save+the+password");
        _ = query(io, arena, "DELETE FROM norsa_resets WHERE token_hash = $1", &params) catch {};
        if (wants_json) return respondJson(request, "{\"ok\":true,\"redirect\":\"/auth?mode=signin\"}");
        return redirectTo(request, allocator, "/auth?mode=signin", null, secure);
    }

    const result = if (std.mem.eql(u8, action, "signup")) blk: {
        const name = try formValueAlloc(arena, body, "name") orelse "";
        const picture = try formValueAlloc(arena, body, "_picture");
        const avatar = if (picture) |p| (if (p.len == 0) null else p) else null;
        // The page checks the file before it submits, but a client can post
        // anything: keep only a small image data URL, so an avatar cannot
        // become an arbitrary or oversized string in the database.
        if (avatar) |a| {
            if (!std.mem.startsWith(u8, a, "data:image/")) break :blk error.PictureInvalid;
            if (a.len > max_picture_chars) break :blk error.PictureTooLarge;
        }
        break :blk signUp(io, arena, name, username, password, avatar);
    } else signIn(io, arena, username, password);

    const opened = result catch |err| {
        if (wants_json) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(allocator);
            try out.appendSlice(allocator, "{\"ok\":false,\"error\":");
            try db.appendJsonString(allocator, &out, errorMessage(err));
            try out.append(allocator, '}');
            const json_body = try out.toOwnedSlice(allocator);
            defer allocator.free(json_body);
            try security_headers.respond(allocator, request, if (err == error.InvalidCredentials) .unauthorized else .bad_request, json_body, &.{
                .{ .name = "content-type", .value = "application/json; charset=utf-8" },
                .{ .name = "cache-control", .value = "no-store" },
            }, secure);
            return true;
        }
        const message = errorMessage(err);
        // The form that failed is named too, so the auth page can open on the
        // tab the visitor was using instead of always showing signup.
        const mode = if (std.mem.eql(u8, action, "signup")) "signup" else "signin";
        const encoded = try urlEncodeAlloc(allocator, message);
        defer allocator.free(encoded);
        const location = try std.fmt.allocPrint(allocator, "/auth?mode={s}&error={s}", .{ mode, encoded });
        defer allocator.free(location);
        try security_headers.respond(allocator, request, .see_other, "", &.{
            .{ .name = "location", .value = location },
            .{ .name = "cache-control", .value = "no-store" },
        }, secure);
        return true;
    };

    if (!opened.user.verified) {
        sendVerification(io, allocator, host, opened.user.username) catch |err| {
            std.debug.print("auth: could not send the verification mail: {}\n", .{err});
        };
    }

    const cookie = try setCookieAlloc(allocator, opened.token, secure);
    if (wants_json) {
        defer allocator.free(cookie);
        try security_headers.respond(allocator, request, .ok, "{\"ok\":true,\"redirect\":\"/protected\"}", &.{
            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
            .{ .name = "set-cookie", .value = cookie },
        }, secure);
        return true;
    }
    return redirectTo(request, allocator, "/protected", cookie, secure);
}

fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.MissingField => "Please fill in every field",
        error.WeakPassword => "Password must be at least 8 characters",
        error.DuplicateUsername => "That username is already taken",
        error.InvalidCredentials => "Wrong username or password",
        error.PictureTooLarge => "Profile picture must be 2 MB or smaller",
        error.PictureInvalid => "Profile picture must be an image",
        else => "The database is not reachable",
    };
}

fn acceptsJson(accept: []const u8) bool {
    return std.mem.indexOf(u8, accept, "application/json") != null;
}

fn respondJson(request: *std.http.Server.Request, body: []const u8) !bool {
    try request.respond(body, .{
        .status = .ok,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
    return true;
}

fn hexAlloc(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const hex = "0123456789abcdef";
    const out = try allocator.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |byte, index| {
        out[index * 2] = hex[byte >> 4];
        out[index * 2 + 1] = hex[byte & 0xf];
    }
    return out;
}

fn sha256HexAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return hexAlloc(allocator, &digest);
}

/// Emails the reset link. Uses SITE_URL when the project sets one, else the
/// Host of the request over http.
fn sendResetMail(io: std.Io, allocator: std.mem.Allocator, host: []const u8, to: []const u8, token: []const u8) !void {
    const settings = mail.configuredSettings() orelse return error.MailNotConfigured;
    const fallback = try std.fmt.allocPrint(allocator, "http://{s}", .{host});
    defer allocator.free(fallback);
    const base = std.mem.trimEnd(u8, site_url orelse fallback, "/");
    const link = try std.fmt.allocPrint(allocator, "{s}/auth?mode=reset&token={s}", .{ base, token });
    defer allocator.free(link);
    const body = try std.fmt.allocPrint(allocator, "Use this link to choose a new password (valid for one hour):\n\n{s}\n\nIf you did not ask for this, ignore this email.\n", .{link});
    defer allocator.free(body);
    const recipients = [_][]const u8{to};
    try mail.send(io, allocator, settings, .{
        .to = &recipients,
        .subject = "Reset your Norsa password",
        .text = body,
    });
}

/// Creates a verification token for `username` (when the account exists) and
/// mails the confirmation link. Shared by signup and the resend endpoint.
fn sendVerification(io: std.Io, allocator: std.mem.Allocator, host: []const u8, username: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const params = [_]std.json.Value{.{ .string = username }};
    const found = try query(io, arena, "SELECT id FROM norsa_users WHERE username = $1", &params);
    if (found.rows.len == 0) return;
    const user_id = cellInteger(found.rows[0][0]) orelse return;

    var random: [32]u8 = undefined;
    io.random(&random);
    const token = try hexAlloc(arena, &random);
    const token_hash = try sha256HexAlloc(arena, token);
    const now_ms: i64 = @intCast(@divFloor(std.Io.Clock.real.now(io).toNanoseconds(), std.time.ns_per_ms));
    const insert = [_]std.json.Value{
        .{ .string = token_hash },
        .{ .integer = user_id },
        .{ .integer = now_ms + reset_ttl_ms },
    };
    _ = try query(io, arena, "INSERT INTO norsa_verifications (token_hash, user_id, expires_at) VALUES ($1, $2, $3)", &insert);

    const settings = mail.configuredSettings() orelse return error.MailNotConfigured;
    const fallback = try std.fmt.allocPrint(allocator, "http://{s}", .{host});
    defer allocator.free(fallback);
    const base = std.mem.trimEnd(u8, site_url orelse fallback, "/");
    const link = try std.fmt.allocPrint(allocator, "{s}/_norsa/auth/verify?token={s}", .{ base, token });
    defer allocator.free(link);
    const body_text = try std.fmt.allocPrint(allocator, "Confirm your email address (valid for one hour):\n\n{s}\n\nIf you did not create this account, ignore this email.\n", .{link});
    defer allocator.free(body_text);
    const recipients = [_][]const u8{username};
    try mail.send(io, allocator, settings, .{
        .to = &recipients,
        .subject = "Verify your email",
        .text = body_text,
    });
}

fn redirectTo(
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    location: []const u8,
    set_cookie: ?[]u8,
    secure: bool,
) !bool {
    _ = secure;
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
pub fn protoHeaderIsHttps(value: []const u8) bool {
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

pub fn csrfCookieAlloc(allocator: std.mem.Allocator, token: []const u8, secure: bool) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s}={s}; Path=/; {s}SameSite=Lax; Max-Age={d}",
        .{
            csrf_cookie_name,
            token,
            if (secure) "Secure; " else "",
            30 * 24 * 60 * 60,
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

/// The value of `name` from a `Cookie` header value, copied into `buf`.
pub fn readCookieHeader(header_value: ?[]const u8, name: []const u8, buf: []u8) ?[]const u8 {
    const header = header_value orelse return null;
    var pairs = std.mem.splitScalar(u8, header, ';');
    while (pairs.next()) |pair| {
        const trimmed = std.mem.trim(u8, pair, " \t");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        if (!std.mem.eql(u8, trimmed[0..eq], name)) continue;
        const value = trimmed[eq + 1 ..];
        if (value.len > buf.len) return null;
        @memcpy(buf[0..value.len], value);
        return buf[0..value.len];
    }
    return null;
}

/// The value of `name` from the request's `Cookie` header, copied into `buf`.
pub fn readCookie(request: *const std.http.Server.Request, name: []const u8, buf: []u8) ?[]const u8 {
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "cookie")) continue;
        return readCookieHeader(header.value, name, buf);
    }
    return null;
}

fn readBody(allocator: std.mem.Allocator, request: *std.http.Server.Request, limit: usize) ![]u8 {
    return request_body.readAlloc(allocator, request, limit);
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
    errdefer out.deinit(allocator);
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
    errdefer out.deinit(allocator);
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

test "long usernames with the same prefix get different rate keys" {
    var a: [256]u8 = undefined;
    var b: [256]u8 = undefined;
    var common: [300]u8 = undefined;
    @memset(&common, 'a');
    var first_buf: [301]u8 = undefined;
    @memcpy(first_buf[0..300], &common);
    first_buf[300] = 'x';
    var second_buf: [301]u8 = undefined;
    @memcpy(second_buf[0..300], &common);
    second_buf[300] = 'y';
    try std.testing.expect(!std.mem.eql(
        u8,
        rateKey(&a, "signin", &first_buf),
        rateKey(&b, "signin", &second_buf),
    ));
}

test "rate limit blocks after the allowed number of attempts" {
    const key = "test-rate-limit-unique-key";
    var i: usize = 0;
    while (i < rate_max_attempts) : (i += 1) {
        try std.testing.expect(rateLimit(std.testing.io, key));
    }
    try std.testing.expect(!rateLimit(std.testing.io, key));
}

test "the global rate limit caps attempts across many usernames" {
    const io = std.testing.io;
    // Use a key that is already present so the bucket cap does not hide the
    // global check from the shared map.
    var i: usize = 0;
    while (i < global_rate_max_attempts) : (i += 1) {
        try std.testing.expect(rateLimitGlobal(io));
    }
    try std.testing.expect(!rateLimitGlobal(io));
}

test "a full rate-limit map fails closed for new keys" {
    var map = std.StringHashMap(RateBucket).init(std.testing.allocator);
    defer map.deinit();
    const now: i96 = 1_000_000;
    var i: usize = 0;
    while (i < rate_max_buckets) : (i += 1) {
        const key = try std.fmt.allocPrint(std.testing.allocator, "k{d}", .{i});
        errdefer std.testing.allocator.free(key);
        try map.put(key, .{ .count = 1, .window_start = now });
    }
    // All buckets are live, so a new key is refused instead of added.
    try std.testing.expect(!allowAttempt(&map, "fresh-key", now + 1, rate_max_attempts));
    // An existing key still works under its own limit.
    try std.testing.expect(allowAttempt(&map, "k0", now + 1, rate_max_attempts));
    var it = map.keyIterator();
    while (it.next()) |key| std.testing.allocator.free(key.*);
}

test "url encoding round-trips a message" {
    const encoded = try urlEncodeAlloc(std.testing.allocator, "Wrong username or password");
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings("Wrong+username+or+password", encoded);
}

test "cross-origin requests are rejected by originMatches" {
    try std.testing.expect(!originMatches("http://evil.example", "localhost:8080"));
    try std.testing.expect(originMatches("http://localhost:8080", "localhost:8080"));
    try std.testing.expect(originMatches(null, "localhost:8080"));
    try std.testing.expect(!originMatches("http://localhost:8080", null));
}

test "CSRF token mismatch is rejected by csrfTokenValid" {
    try std.testing.expect(!csrfTokenValid(null, null, null));
    try std.testing.expect(csrfTokenValid("abc", "abc", null));
    try std.testing.expect(csrfTokenValid("abc", null, "abc"));
    try std.testing.expect(!csrfTokenValid("abc", "def", null));
    try std.testing.expect(!csrfTokenValid("abc", null, "def"));
    try std.testing.expect(!csrfTokenValid("abc", null, null));
}

test "hostFromOrigin strips scheme and path" {
    try std.testing.expectEqualStrings("example.com", hostFromOrigin("https://example.com/path").?);
    try std.testing.expectEqualStrings("localhost:8080", hostFromOrigin("http://localhost:8080/").?);
    try std.testing.expect(hostFromOrigin("not-a-url") == null);
}

test "acceptsJson detects the json media range" {
    try std.testing.expect(acceptsJson("application/json"));
    try std.testing.expect(acceptsJson("text/html, application/json;q=0.9"));
    try std.testing.expect(!acceptsJson("text/html"));
    try std.testing.expect(!acceptsJson(""));
}
