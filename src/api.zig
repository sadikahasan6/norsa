//! `<norsa:api>` — declarative JSON endpoints under `src/api/**`.
//!
//!     <norsa:api>
//!       GET list: SELECT id, number, total FROM invoices ORDER BY id DESC
//!       POST create: INSERT INTO invoices (number, total)
//!                    VALUES ($body.number, $body.total) RETURNING id
//!       DELETE remove: DELETE FROM invoices WHERE id = $slug
//!     </norsa:api>
//!
//! The file at `src/api/v1/invoices/page.nsn` serves `/api/v1/invoices`;
//! a `[segment]` folder captures `$slug`. There is no page, layout, or
//! HTML anywhere in an API response: the matching declaration executes
//! server-side (same binder/engine as `<norsa:data>`, extended with
//! `$body.*` JSON fields, `$query.*`, and `$header.*` parameters — header
//! names use underscores, `$header.x_api_key` for `X-Api-Key` — plus
//! `$verify.hmac` (1 when the `x-signature`/`x-hub-signature-256` header
//! is the hex HMAC-SHA256 of the raw body under `NORSA_SIGNING_SECRET`,
//! for webhook receivers) and the rows
//! come back as `{"rows":[...]}` — 200 for reads/updates, 201 for POST,
//! 204 for a DELETE that matched nothing. A `+` folder segment
//! (`src/api/+v1/…`) requires a session and answers 401 JSON instead.
//! API routes need a running server (`ns dev`, `ns serve`, standalone or
//! Vercel); static builds skip them like other dynamic routes.
//!
//! One statement per declaration (the `<norsa:data>` rule), bound as
//! protocol parameters, never pasted SQL. GET declarations must be
//! SELECTs. Multi-step logic stays in page actions for now; signature
//! verification and other compute need server helpers that do not exist
//! yet — planned for 0.2.0 alongside this surface.

const std = @import("std");
const auth = @import("auth.zig");
const body_reader = @import("body.zig");
const data = @import("data.zig");
const db = @import("db.zig");
const script = @import("script.zig");
const security_headers = @import("security_headers.zig");

pub const Method = enum { get, post, put, patch, delete };

/// One `METHOD name: SQL` declaration. Strings are owned by the caller.
pub const Decl = struct {
    method: Method,
    name: []u8,
    sql: []u8,
    /// Raw text inside `name(...)`, empty when the endpoint declares none.
    rules: []u8,
};

pub fn isApiPath(pathname: []const u8) bool {
    return std.mem.eql(u8, pathname, "/api") or std.mem.startsWith(u8, pathname, "/api/");
}

fn methodOf(text: []const u8) ?Method {
    if (std.ascii.eqlIgnoreCase(text, "GET")) return .get;
    if (std.ascii.eqlIgnoreCase(text, "POST")) return .post;
    if (std.ascii.eqlIgnoreCase(text, "PUT")) return .put;
    if (std.ascii.eqlIgnoreCase(text, "PATCH")) return .patch;
    if (std.ascii.eqlIgnoreCase(text, "DELETE")) return .delete;
    return null;
}

fn methodName(m: Method) []const u8 {
    return switch (m) {
        .get => "GET",
        .post => "POST",
        .put => "PUT",
        .patch => "PATCH",
        .delete => "DELETE",
    };
}

fn methodOfHttp(m: std.http.Method) ?Method {
    return switch (m) {
        .GET, .HEAD => .get,
        .POST => .post,
        .PUT => .put,
        .PATCH => .patch,
        .DELETE => .delete,
        else => null,
    };
}

/// Parses every declaration in `source`'s api blocks. The returned slice
/// and its strings are owned by the caller.
pub fn parseAlloc(allocator: std.mem.Allocator, source: []const u8) ![]Decl {
    var decls: std.ArrayList(Decl) = .empty;
    errdefer {
        for (decls.items) |decl| {
            allocator.free(decl.name);
            allocator.free(decl.sql);
        }
        decls.deinit(allocator);
    }

    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, script.api_opening_tag)) |start| {
        const content_start = start + script.api_opening_tag.len;
        const close_at = std.mem.indexOfPos(u8, source, content_start, script.api_closing_tag) orelse return error.UnclosedNorsaApi;
        const content = source[content_start..close_at];
        cursor = close_at + script.api_closing_tag.len;

        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const sp = std.mem.indexOfAny(u8, line, " \t") orelse return error.InvalidApiBlock;
            const method = methodOf(line[0..sp]) orelse return error.InvalidApiBlock;
            const rest = std.mem.trim(u8, line[sp..], " \t\r");
            const colon = topLevelColon(rest) orelse return error.InvalidApiBlock;
            var name = std.mem.trim(u8, rest[0..colon], " \t\r");
            var rules: []const u8 = "";
            if (std.mem.indexOfScalar(u8, name, '(')) |open| {
                const close = std.mem.lastIndexOfScalar(u8, name, ')') orelse return error.InvalidApiBlock;
                if (close < open) return error.InvalidApiBlock;
                rules = std.mem.trim(u8, name[open + 1 .. close], " \t\r");
                name = std.mem.trim(u8, name[0..open], " \t\r");
            }
            const sql = std.mem.trim(u8, rest[colon + 1 ..], " \t\r");
            if (!data.validName(name) or sql.len == 0 or !db.isRunnableStatement(sql)) {
                return error.InvalidApiBlock;
            }
            if (method == .get and !data.isSelectStatement(sql)) return error.InvalidApiBlock;
            try decls.append(allocator, .{
                .method = method,
                .name = try allocator.dupe(u8, name),
                .sql = try allocator.dupe(u8, sql),
                .rules = try allocator.dupe(u8, rules),
            });
        }
    }
    return decls.toOwnedSlice(allocator);
}

fn freeDecls(allocator: std.mem.Allocator, decls: []Decl) void {
    for (decls) |decl| {
        allocator.free(decl.name);
        allocator.free(decl.sql);
        allocator.free(decl.rules);
    }
    allocator.free(decls);
}

/// A resolved API file: owned `src/…` path, the captured dynamic segment
/// (owned, empty on static routes), and whether a `+` folder guards it.
pub const Resolved = struct {
    path: []u8,
    slug: []u8,
    protected: bool,
};

fn isDir(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

fn isFile(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

/// Maps `/api/v1/invoices/42` to the file that serves it: exact folders
/// win, then `+`-prefixed folders (protected), then a `[dynamic]` child
/// for the final segment. `root` is `src/api` in production.
pub fn resolveAlloc(io: std.Io, allocator: std.mem.Allocator, root: []const u8, pathname: []const u8) !?Resolved {
    if (!isApiPath(pathname)) return null;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var segments: std.ArrayList([]const u8) = .empty;
    var seg_iter = std.mem.splitScalar(u8, pathname, '/');
    while (seg_iter.next()) |seg| {
        if (seg.len > 0) try segments.append(a, seg);
    }
    if (segments.items.len < 2) return null;

    var cur = try a.dupe(u8, root);
    var slug: []const u8 = "";
    var protected = false;
    for (segments.items[1..], 0..) |seg, idx| {
        const exact = try std.fmt.allocPrint(a, "{s}/{s}", .{ cur, seg });
        if (isDir(io, exact)) {
            cur = exact;
            continue;
        }
        const plus = try std.fmt.allocPrint(a, "{s}/+{s}", .{ cur, seg });
        if (isDir(io, plus)) {
            cur = plus;
            protected = true;
            continue;
        }
        if (idx == segments.items.len - 2) {
            if (try dynamicChild(io, a, cur)) |child| {
                slug = seg;
                cur = try std.fmt.allocPrint(a, "{s}/{s}", .{ cur, child });
                continue;
            }
        }
        return null;
    }

    const file = try std.fmt.allocPrint(a, "{s}/page.nsn", .{cur});
    if (!isFile(io, file)) return null;
    return .{
        .path = try allocator.dupe(u8, file),
        .slug = try allocator.dupe(u8, slug),
        .protected = protected,
    };
}

fn dynamicChild(io: std.Io, allocator: std.mem.Allocator, dir: []const u8) !?[]const u8 {
    var dir_handle = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return null;
    defer dir_handle.close(io);
    var walker = dir_handle.walk(allocator) catch return null;
    defer walker.deinit();
    while (walker.next(io) catch return null) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.indexOfScalar(u8, entry.path, '/') != null) continue;
        if (entry.basename.len > 2 and entry.basename[0] == '[' and entry.basename[entry.basename.len - 1] == ']') {
            return allocator.dupe(u8, entry.basename) catch null;
        }
    }
    return null;
}

fn respondJson(allocator: std.mem.Allocator, request: *std.http.Server.Request, secure: bool, status: std.http.Status, text: []const u8, allow: ?[]const u8) !void {
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(allocator);
    try headers.append(allocator, .{ .name = "content-type", .value = "application/json; charset=utf-8" });
    try headers.append(allocator, .{ .name = "cache-control", .value = "no-store" });
    if (allow) |methods| try headers.append(allocator, .{ .name = "allow", .value = methods });
    try security_headers.append(allocator, &headers, secure);
    try request.respond(text, .{ .status = status, .extra_headers = headers.items });
}

/// POST, PUT, PATCH and DELETE need a same-origin request plus a CSRF token in
/// the `X-CSRF-Token` header that matches the `norsa_csrf` cookie. Reads (GET,
/// HEAD) and unknown methods skip the check.
fn mutationAllowed(method: ?Method, origin_ok: bool, csrf_cookie: ?[]const u8, csrf_header: ?[]const u8) bool {
    const m = method orelse return true;
    return switch (m) {
        .get => true,
        else => origin_ok and auth.csrfTokenValid(csrf_cookie, null, csrf_header),
    };
}

fn flattenValue(a: std.mem.Allocator, values: *std.StringHashMapUnmanaged(std.json.Value), prefix: []const u8, value: std.json.Value) void {
    values.put(a, prefix, value) catch return;
    switch (value) {
        .object => {
            var it = value.object.iterator();
            while (it.next()) |entry| {
                const key = std.fmt.allocPrint(a, "{s}.{s}", .{ prefix, entry.key_ptr.* }) catch continue;
                flattenValue(a, values, key, entry.value_ptr.*);
            }
        },
        .array => {
            for (value.array.items, 0..) |item, idx| {
                const key = std.fmt.allocPrint(a, "{s}.{d}", .{ prefix, idx }) catch continue;
                flattenValue(a, values, key, item);
            }
        },
        else => {},
    }
}

fn urlDecode(a: std.mem.Allocator, text: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '+') {
            out.append(a, ' ') catch return text;
            i += 1;
        } else if (c == '%' and i + 2 < text.len) {
            const byte = std.fmt.parseInt(u8, text[i + 1 ..][0..2], 16) catch {
                out.append(a, c) catch return text;
                i += 1;
                continue;
            };
            out.append(a, byte) catch return text;
            i += 3;
        } else {
            out.append(a, c) catch return text;
            i += 1;
        }
    }
    return out.toOwnedSlice(a) catch text;
}

/// Builds the parameter sources for one request: `$slug`,
/// `$user.username`, flattened `$body.*` / `$query.*`, and `$header.*`
/// (header names lowercased with `-` folded to `_`, so `$header.x_api_key`
/// reads `X-Api-Key`). All strings are arena-owned for the call's span.
/// The webhook signing secret (`NORSA_SIGNING_SECRET`), set once at
/// startup by the CLI/standalone entry points. Null (unset) makes
/// `$verify.hmac` always 0 — fail closed.
pub var signing_secret: ?[]const u8 = null;

pub fn setSigningSecret(secret: ?[]const u8) void {
    signing_secret = secret;
}

/// True when the `x-signature` (or GitHub-style `x-hub-signature-256`)
/// header holds the hex HMAC-SHA256 of the raw body under the signing
/// secret. Timing-safe compare; missing pieces are false, never errors.
fn verifyWebhookHmac(raw_body: []const u8, headers: *const std.StringHashMapUnmanaged([]const u8)) bool {
    const secret = signing_secret orelse return false;
    if (secret.len == 0) return false;
    const provided_raw = headers.get("x_signature") orelse headers.get("x_hub_signature_256") orelse return false;
    var provided = std.mem.trim(u8, provided_raw, " \t");
    if (std.mem.startsWith(u8, provided, "sha256=")) provided = provided["sha256=".len..];
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, raw_body, secret);
    const expected = std.fmt.bytesToHex(&mac, .lower);
    if (provided.len != expected.len) return false;
    var lowered: [64]u8 = undefined;
    for (provided, 0..) |c, idx| lowered[idx] = std.ascii.toLower(c);
    return std.crypto.timing_safe.eql([64]u8, lowered, expected);
}

/// The first `:` outside parentheses and quotes: `name(rules): SQL`.
fn topLevelColon(text_value: []const u8) ?usize {
    var depth: usize = 0;
    var quote: ?u8 = null;
    for (text_value, 0..) |c, index| {
        if (quote) |open_quote| {
            if (c == open_quote) quote = null;
            continue;
        }
        switch (c) {
            '"', '\'', '`' => quote = c,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                if (depth > 0) depth -= 1;
            },
            ':' => if (depth == 0) return index,
            else => {},
        }
    }
    return null;
}

/// The parameter key for a rule field, in binding precedence: body, query,
/// then the bare names (slug, verify.hmac), user and header.
fn findParamKey(arena: std.mem.Allocator, values: *const std.StringHashMapUnmanaged(std.json.Value), field: []const u8) ?[]const u8 {
    const prefixed = [_][]const u8{ "body.", "query.", "user.", "header." };
    for (prefixed) |prefix| {
        const key = std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, field }) catch return null;
        if (values.contains(key)) return key;
    }
    if (values.contains(field)) return field;
    return null;
}

fn hasCheck(checks_text: []const u8, name: []const u8) bool {
    var checks = std.mem.tokenizeScalar(u8, checks_text, ' ');
    while (checks.next()) |check| {
        const rule_name = if (std.mem.indexOfScalar(u8, check, '=')) |eq| check[0..eq] else check;
        if (std.mem.eql(u8, rule_name, name)) return true;
    }
    return false;
}

fn appendFieldError(out: *std.ArrayList(u8), arena: std.mem.Allocator, field: []const u8, message: []const u8) !void {
    if (out.items.len > 0) try out.append(arena, ',');
    try out.append(arena, '"');
    try out.appendSlice(arena, field);
    try out.appendSlice(arena, "\":\"");
    try out.appendSlice(arena, message);
    try out.append(arena, '"');
}

fn looksLikeEmail(text_value: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, text_value, '@') orelse return false;
    if (at == 0 or at + 1 >= text_value.len) return false;
    if (std.mem.indexOfScalarPos(u8, text_value, at + 1, '@') != null) return false;
    return std.mem.indexOfScalarPos(u8, text_value, at + 1, '.') != null;
}

/// Checks and coerces the declared rules against the bound parameters. On a
/// failure returns the JSON error body (fields included); null means valid.
fn applyRules(arena: std.mem.Allocator, rules_text: []const u8, values: *std.StringHashMapUnmanaged(std.json.Value)) !?[]const u8 {
    var errors: std.ArrayList(u8) = .empty;
    errdefer errors.deinit(arena);

    var entries = std.mem.splitScalar(u8, rules_text, ',');
    while (entries.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " \t\r\n");
        if (entry.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, entry, ':') orelse return error.InvalidRules;
        const field = std.mem.trim(u8, entry[0..colon], " \t");
        const checks_text = std.mem.trim(u8, entry[colon + 1 ..], " \t");
        if (field.len == 0) return error.InvalidRules;

        const key = findParamKey(arena, values, field);
        if (key == null) {
            if (hasCheck(checks_text, "required")) try appendFieldError(&errors, arena, field, "This field is required");
            continue;
        }

        var current = values.get(key.?).?;
        var text_value: []const u8 = switch (current) {
            .string => |value| value,
            .integer => |value| try std.fmt.allocPrint(arena, "{d}", .{value}),
            .float => |value| try std.fmt.allocPrint(arena, "{d}", .{value}),
            .bool => |value| if (value) "true" else "false",
            else => "",
        };
        text_value = std.mem.trim(u8, text_value, " \t\r\n");

        var message: ?[]const u8 = null;
        var checks = std.mem.tokenizeScalar(u8, checks_text, ' ');
        while (checks.next()) |check| {
            if (message != null) break;
            const eq = std.mem.indexOfScalar(u8, check, '=');
            const rule_name = if (eq) |at| check[0..at] else check;
            const rule_value = if (eq) |at| check[at + 1 ..] else "";

            if (std.mem.eql(u8, rule_name, "required")) {
                if (text_value.len == 0) message = "This field is required";
            } else if (std.mem.eql(u8, rule_name, "string")) {
                // Every scalar already reads as a string.
            } else if (std.mem.eql(u8, rule_name, "int") or std.mem.eql(u8, rule_name, "integer")) {
                if (text_value.len > 0) {
                    const parsed = std.fmt.parseInt(i64, text_value, 10) catch {
                        message = "Enter a whole number";
                        continue;
                    };
                    current = .{ .integer = parsed };
                }
            } else if (std.mem.eql(u8, rule_name, "number")) {
                if (text_value.len > 0) {
                    const parsed = std.fmt.parseFloat(f64, text_value) catch {
                        message = "Enter a number";
                        continue;
                    };
                    current = .{ .float = parsed };
                }
            } else if (std.mem.eql(u8, rule_name, "bool") or std.mem.eql(u8, rule_name, "boolean")) {
                if (std.mem.eql(u8, text_value, "true") or std.mem.eql(u8, text_value, "1")) {
                    current = .{ .bool = true };
                } else if (std.mem.eql(u8, text_value, "false") or std.mem.eql(u8, text_value, "0")) {
                    current = .{ .bool = false };
                } else if (text_value.len > 0) {
                    message = "Enter true or false";
                }
            } else if (std.mem.eql(u8, rule_name, "email")) {
                if (text_value.len > 0 and !looksLikeEmail(text_value)) message = "Enter a valid email address";
            } else if (std.mem.eql(u8, rule_name, "min")) {
                const size = std.fmt.parseInt(usize, rule_value, 10) catch continue;
                if (text_value.len > 0 and text_value.len < size) message = try std.fmt.allocPrint(arena, "Use at least {d} characters", .{size});
            } else if (std.mem.eql(u8, rule_name, "max")) {
                const size = std.fmt.parseInt(usize, rule_value, 10) catch continue;
                if (text_value.len > size) message = try std.fmt.allocPrint(arena, "Use at most {d} characters", .{size});
            } else if (std.mem.eql(u8, rule_name, "minValue")) {
                const bound = std.fmt.parseFloat(f64, rule_value) catch continue;
                const number = std.fmt.parseFloat(f64, text_value) catch continue;
                if (number < bound) message = try std.fmt.allocPrint(arena, "Must be at least {s}", .{rule_value});
            } else if (std.mem.eql(u8, rule_name, "maxValue")) {
                const bound = std.fmt.parseFloat(f64, rule_value) catch continue;
                const number = std.fmt.parseFloat(f64, text_value) catch continue;
                if (number > bound) message = try std.fmt.allocPrint(arena, "Must be at most {s}", .{rule_value});
            } else if (std.mem.eql(u8, rule_name, "oneOf")) {
                var allowed = false;
                var choices = std.mem.splitScalar(u8, rule_value, '|');
                while (choices.next()) |choice| {
                    if (std.mem.eql(u8, choice, text_value)) allowed = true;
                }
                if (!allowed) message = try std.fmt.allocPrint(arena, "Choose one of: {s}", .{rule_value});
            } else {
                return error.InvalidRules;
            }
        }
        values.put(arena, key.?, current) catch return error.OutOfMemory;
        if (message) |field_message| try appendFieldError(&errors, arena, field, field_message);
    }

    if (errors.items.len == 0) return null;
    return try std.fmt.allocPrint(arena, "{{\"error\":\"invalid request\",\"fields\":{{{s}}}}}", .{errors.items});
}

fn buildParamValues(
    a: std.mem.Allocator,
    values: *std.StringHashMapUnmanaged(std.json.Value),
    slug: []const u8,
    username: []const u8,
    body_json: ?std.json.Value,
    raw_body: []const u8,
    query_string: []const u8,
    headers: *const std.StringHashMapUnmanaged([]const u8),
) void {
    values.put(a, "slug", .{ .string = slug }) catch return;
    values.put(a, "user.username", .{ .string = username }) catch return;
    values.put(a, "verify.hmac", .{ .integer = if (verifyWebhookHmac(raw_body, headers)) 1 else 0 }) catch return;
    flattenValue(a, values, "body", body_json orelse .{ .object = .empty });
    var pairs = std.mem.splitScalar(u8, query_string, '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const raw_key = if (eq) |at| pair[0..at] else pair;
        const raw_value = if (eq) |at| pair[at + 1 ..] else "";
        const key = std.fmt.allocPrint(a, "query.{s}", .{urlDecode(a, raw_key)}) catch continue;
        values.put(a, key, .{ .string = urlDecode(a, raw_value) }) catch continue;
    }
    var hit = headers.iterator();
    while (hit.next()) |entry| {
        const key = std.fmt.allocPrint(a, "header.{s}", .{entry.key_ptr.*}) catch continue;
        values.put(a, key, .{ .string = entry.value_ptr.* }) catch continue;
    }
}

fn collectHeaders(io: std.Io, a: std.mem.Allocator, request: *std.http.Server.Request, into: *std.StringHashMapUnmanaged([]const u8)) void {
    _ = io;
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        const key = a.alloc(u8, header.name.len) catch continue;
        for (header.name, 0..) |c, idx| {
            key[idx] = if (c == '-') '_' else std.ascii.toLower(c);
        }
        const value = a.dupe(u8, header.value) catch continue;
        into.put(a, key, value) catch continue;
    }
}

/// Serves one API request. Returns true when the target is an API path
/// (answered here, whatever the outcome) and false to let the caller
/// continue with page routing. `io` is only threaded to the DB layer.
pub fn handle(io: std.Io, allocator: std.mem.Allocator, request: *std.http.Server.Request, max_body_bytes: usize, trust_proxy_proto: bool) !bool {
    const target = request.head.target;
    const pathname = std.mem.sliceTo(target, '?');
    if (!isApiPath(pathname)) return false;
    const secure = auth.isSecureRequest(request, .{ .trust_proxy_proto = trust_proxy_proto });

    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Session and headers must be read before the body: iterating headers
    // is only valid while the head is the reader's current state, and the
    // body reader invalidates head strings.
    var token_buf: [128]u8 = undefined;
    const token = auth.readCookie(request, auth.cookie_name, &token_buf);
    const user = if (token) |t| auth.session(io, allocator, t) catch null else null;
    defer if (user) |u| auth.freeUser(allocator, u);

    // Capture Origin and the CSRF double-submit pair before the body read:
    // iterating headers is only valid while the head is the current state.
    const origin_ok = auth.originAllowedFor(request, .{ .trust_proxy_proto = trust_proxy_proto });
    var csrf_buf: [128]u8 = undefined;
    const csrf_cookie = auth.readCookie(request, auth.csrf_cookie_name, &csrf_buf);
    var csrf_header_buf: [256]u8 = undefined;
    var csrf_header_len: usize = 0;
    if (auth.headerValue(request, "x-csrf-token")) |h| {
        const n = @min(h.len, csrf_header_buf.len);
        @memcpy(csrf_header_buf[0..n], h[0..n]);
        csrf_header_len = n;
    }
    const csrf_header: ?[]const u8 = if (csrf_header_len > 0) csrf_header_buf[0..csrf_header_len] else null;

    var headers: std.StringHashMapUnmanaged([]const u8) = .empty;
    collectHeaders(io, arena, request, &headers);

    const resolved = (resolveAlloc(io, allocator, "src/api", pathname) catch {
        try respondJson(allocator, request, secure, .internal_server_error, "{\"error\":\"database error\"}", null);
        return true;
    }) orelse {
        try respondJson(allocator, request, secure, .not_found, "{\"error\":\"not found\"}", null);
        return true;
    };
    defer allocator.free(resolved.path);
    defer allocator.free(resolved.slug);

    if (resolved.protected and user == null) {
        try respondJson(allocator, request, secure, .unauthorized, "{\"error\":\"sign in required\"}", null);
        return true;
    }

    const body = body_reader.readAlloc(allocator, request, max_body_bytes) catch |err| {
        if (err == error.BodyTooLarge) {
            try respondJson(allocator, request, secure, .payload_too_large, "{\"error\":\"request body too large\"}", null);
        } else {
            try respondJson(allocator, request, secure, .internal_server_error, "{\"error\":\"database error\"}", null);
        }
        return true;
    };
    defer allocator.free(body);

    const source = std.Io.Dir.cwd().readFileAlloc(io, resolved.path, allocator, .limited(1024 * 1024)) catch {
        try respondJson(allocator, request, secure, .not_found, "{\"error\":\"not found\"}", null);
        return true;
    };
    defer allocator.free(source);

    const decls = parseAlloc(allocator, source) catch {
        std.debug.print("\x1b[31mapi {s}: invalid api definition\x1b[0m\n", .{resolved.path});
        try respondJson(allocator, request, secure, .internal_server_error, "{\"error\":\"invalid api definition\"}", null);
        return true;
    };
    defer freeDecls(allocator, decls);

    const method = methodOfHttp(request.head.method);
    if (!mutationAllowed(method, origin_ok, csrf_cookie, csrf_header)) {
        try respondJson(allocator, request, secure, .forbidden, "{\"error\":\"forbidden\"}", null);
        return true;
    }
    var chosen: ?Decl = null;
    var allow_buf: std.ArrayList(u8) = .empty;
    defer allow_buf.deinit(allocator);
    for (decls) |decl| {
        if (allow_buf.items.len > 0) allow_buf.appendSlice(allocator, ", ") catch unreachable;
        allow_buf.appendSlice(allocator, methodName(decl.method)) catch unreachable;
        if (method != null and decl.method == method.?) chosen = decl;
    }
    const decl = chosen orelse {
        const allow = allow_buf.toOwnedSlice(allocator) catch "";
        defer if (allow.len > 0) allocator.free(allow);
        try respondJson(allocator, request, secure, .method_not_allowed, "{\"error\":\"method not allowed\"}", if (allow.len > 0) allow else null);
        return true;
    };

    if (!db.configured) {
        try respondJson(allocator, request, secure, .service_unavailable, "{\"error\":\"database not configured\"}", null);
        return true;
    }

    const query_string = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[q + 1 ..] else "";
    const body_json: ?std.json.Value = blk: {
        if (body.len == 0) break :blk null;
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        if (trimmed.len == 0) break :blk null;
        break :blk std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch {
            try respondJson(allocator, request, secure, .bad_request, "{\"error\":\"invalid JSON body\"}", null);
            return true;
        };
    };

    var values: std.StringHashMapUnmanaged(std.json.Value) = .empty;
    defer values.deinit(arena);
    buildParamValues(arena, &values, resolved.slug, if (user) |u| u.username else "", body_json, body, query_string, &headers);

    if (decl.rules.len > 0) {
        const rules_error = applyRules(arena, decl.rules, &values) catch |err| {
            std.debug.print("\x1b[31mapi {s}: invalid rules ({})\x1b[0m\n", .{ resolved.path, err });
            try respondJson(allocator, request, secure, .internal_server_error, "{\"error\":\"invalid endpoint rules\"}", null);
            return true;
        };
        if (rules_error) |error_json| {
            try respondJson(allocator, request, secure, .bad_request, error_json, null);
            return true;
        }
    }

    const bound = data.bindWithValues(arena, decl.sql, &values) catch {
        std.debug.print("\x1b[31mapi {s}: invalid parameter\x1b[0m\n", .{resolved.path});
        try respondJson(allocator, request, secure, .bad_request, "{\"error\":\"invalid parameter\"}", null);
        return true;
    };
    const result = db.pgQuery(io, arena, bound.sql, bound.params) catch {
        std.debug.print("\x1b[31mapi {s}: database error\x1b[0m\n", .{resolved.path});
        try respondJson(allocator, request, secure, .internal_server_error, "{\"error\":\"database error\"}", null);
        return true;
    };
    const json = db.resultJsonAlloc(allocator, result) catch {
        try respondJson(allocator, request, secure, .internal_server_error, "{\"error\":\"database error\"}", null);
        return true;
    };
    defer allocator.free(json);

    const status: std.http.Status = switch (decl.method) {
        .post => .created,
        .delete => if (result.rows.len == 0) .no_content else .ok,
        else => .ok,
    };
    if (status == .no_content) {
        try respondJson(allocator, request, secure, status, "", null);
    } else {
        try respondJson(allocator, request, secure, status, json, null);
    }
    return true;
}

test "api declarations parse with methods and reject mismatches" {
    const allocator = std.testing.allocator;
    const source =
        \\<norsa:api>
        \\GET list: SELECT id FROM invoices ORDER BY id DESC
        \\POST create: INSERT INTO invoices (number) VALUES ($body.number) RETURNING id
        \\DELETE remove: DELETE FROM invoices WHERE id = $slug
        \\</norsa:api>
    ;
    const decls = try parseAlloc(allocator, source);
    defer freeDecls(allocator, decls);
    try std.testing.expectEqual(@as(usize, 3), decls.len);
    try std.testing.expectEqual(Method.get, decls[0].method);
    try std.testing.expectEqual(Method.post, decls[1].method);
    try std.testing.expectEqual(Method.delete, decls[2].method);
    try std.testing.expectEqualStrings("create", decls[1].name);

    // GET must be a SELECT, unknown methods and malformed lines fail.
    try std.testing.expectError(error.InvalidApiBlock, parseAlloc(allocator, "<norsa:api>\nGET x: DELETE FROM t</norsa:api>"));
    try std.testing.expectError(error.InvalidApiBlock, parseAlloc(allocator, "<norsa:api>\nFETCH x: SELECT 1</norsa:api>"));
    try std.testing.expectError(error.InvalidApiBlock, parseAlloc(allocator, "<norsa:api>\nSELECT 1</norsa:api>"));
    try std.testing.expectError(error.UnclosedNorsaApi, parseAlloc(allocator, "<norsa:api>\nGET x: SELECT 1"));
}

test "api resolution walks exact, protected and dynamic folders" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/src/api", .{tmp.sub_path});
    defer allocator.free(root);
    const write = struct {
        fn w(dir: std.Io.Dir, io_: std.Io, path: []const u8) !void {
            if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io_, parent);
            try dir.writeFile(io_, .{ .sub_path = path, .data = "<norsa:api>\nGET x: SELECT 1\n</norsa:api>\n" });
        }
    }.w;
    try write(tmp.dir, io, "src/api/v1/invoices/page.nsn");
    try write(tmp.dir, io, "src/api/v1/invoices/[id]/page.nsn");
    try write(tmp.dir, io, "src/api/+admin/panel/page.nsn");

    const list = (try resolveAlloc(io, allocator, root, "/api/v1/invoices")) orelse return error.TestUnexpectedResult;
    defer allocator.free(list.path);
    defer allocator.free(list.slug);
    try std.testing.expect(!list.protected);
    try std.testing.expectEqualStrings("", list.slug);

    const one = (try resolveAlloc(io, allocator, root, "/api/v1/invoices/42")) orelse return error.TestUnexpectedResult;
    defer allocator.free(one.path);
    defer allocator.free(one.slug);
    try std.testing.expectEqualStrings("42", one.slug);
    try std.testing.expect(std.mem.endsWith(u8, one.path, "[id]/page.nsn"));

    const panel = (try resolveAlloc(io, allocator, root, "/api/admin/panel")) orelse return error.TestUnexpectedResult;
    defer allocator.free(panel.path);
    defer allocator.free(panel.slug);
    try std.testing.expect(panel.protected);

    try std.testing.expect((try resolveAlloc(io, allocator, root, "/api/nope")) == null);
    try std.testing.expect((try resolveAlloc(io, allocator, root, "/other")) == null);
}

test "api parameters flatten body, query and headers" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var values: std.StringHashMapUnmanaged(std.json.Value) = .empty;
    var headers: std.StringHashMapUnmanaged([]const u8) = .empty;
    try headers.put(a, "x_api_key", "secret");
    buildParamValues(a, &values, "7", "ada", .{ .object = blk: {
        var map: std.json.ObjectMap = .empty;
        try map.put(a, "total", .{ .integer = 42 });
        var inner: std.json.ObjectMap = .empty;
        try inner.put(a, "b", .{ .integer = 2 });
        try map.put(a, "customer", .{ .object = inner });
        break :blk map;
    } }, "", "status=paid&note=a+b%20c", &headers);

    try std.testing.expectEqual(@as(i64, 42), values.get("body.total").?.integer);
    try std.testing.expectEqual(@as(i64, 2), values.get("body.customer.b").?.integer);
    try std.testing.expectEqualStrings("paid", values.get("query.status").?.string);
    try std.testing.expectEqualStrings("a b c", values.get("query.note").?.string);
    try std.testing.expectEqualStrings("secret", values.get("header.x_api_key").?.string);
    try std.testing.expectEqualStrings("7", values.get("slug").?.string);
    try std.testing.expectEqualStrings("ada", values.get("user.username").?.string);
    // No signing secret configured: the webhook check fails closed.
    try std.testing.expectEqual(@as(i64, 0), values.get("verify.hmac").?.integer);
}

test "api mutations need a same-origin request and a matching CSRF token" {
    // Reads always pass; mutations need both checks.
    try std.testing.expect(mutationAllowed(.get, false, null, null));
    try std.testing.expect(mutationAllowed(null, false, null, null));
    for ([_]Method{ .post, .put, .patch, .delete }) |method| {
        try std.testing.expect(mutationAllowed(method, true, "tok", "tok"));
        try std.testing.expect(!mutationAllowed(method, false, "tok", "tok"));
        try std.testing.expect(!mutationAllowed(method, true, null, "tok"));
        try std.testing.expect(!mutationAllowed(method, true, "tok", null));
        try std.testing.expect(!mutationAllowed(method, true, "tok", "other"));
    }
}

test "verify.hmac checks the signature header against the raw body" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // HMAC-SHA256(key="key", msg="The quick brown fox jumps over the lazy
    // dog") — the well-known published test vector.
    const body = "The quick brown fox jumps over the lazy dog";
    const good_hex = "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8";

    const saved = signing_secret;
    defer setSigningSecret(saved);
    setSigningSecret("key");

    var headers: std.StringHashMapUnmanaged([]const u8) = .empty;
    try headers.put(a, "x_signature", good_hex);
    try std.testing.expect(verifyWebhookHmac(body, &headers));

    // GitHub-style prefixed header, uppercase hex: same acceptance.
    var gh_headers: std.StringHashMapUnmanaged([]const u8) = .empty;
    try gh_headers.put(a, "x_hub_signature_256", "sha256=F7BC83F430538424B13298E6AA6FB143EF4D59A14946175997479DBC2D1A3CD8");
    try std.testing.expect(verifyWebhookHmac(body, &gh_headers));

    // Wrong body, wrong signature, and missing secret all fail closed.
    try std.testing.expect(!verifyWebhookHmac("tampered", &headers));
    var bad_headers: std.StringHashMapUnmanaged([]const u8) = .empty;
    try bad_headers.put(a, "x_signature", "0000000000000000000000000000000000000000000000000000000000000000");
    try std.testing.expect(!verifyWebhookHmac(body, &bad_headers));
    setSigningSecret(null);
    try std.testing.expect(!verifyWebhookHmac(body, &headers));
}

test "api declarations keep their rules clause" {
    const allocator = std.testing.allocator;
    const source =
        \\<norsa:api>
        \\POST create(number: required, total: int minValue=0): INSERT INTO invoices (number, total) VALUES ($body.number, $body.total)
        \\</norsa:api>
    ;
    const decls = try parseAlloc(allocator, source);
    defer freeDecls(allocator, decls);
    try std.testing.expectEqual(@as(usize, 1), decls.len);
    try std.testing.expectEqualStrings("create", decls[0].name);
    try std.testing.expectEqualStrings("number: required, total: int minValue=0", decls[0].rules);
}

test "rules validate and coerce parameters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var values: std.StringHashMapUnmanaged(std.json.Value) = .empty;
    try values.put(arena, "body.total", .{ .string = "12" });
    try values.put(arena, "body.email", .{ .string = "nope" });
    const failure = try applyRules(arena, "total: int minValue=0, email: required email, missing: required", &values);
    try std.testing.expect(failure != null);
    try std.testing.expectEqual(@as(i64, 12), values.get("body.total").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, failure.?, "invalid request") != null);
    try std.testing.expect(std.mem.indexOf(u8, failure.?, "email") != null);
    try std.testing.expect(std.mem.indexOf(u8, failure.?, "missing") != null);

    var second: std.StringHashMapUnmanaged(std.json.Value) = .empty;
    try second.put(arena, "body.total", .{ .string = "5" });
    try std.testing.expect(try applyRules(arena, "total: required int minValue=1 maxValue=10", &second) == null);
    try std.testing.expectEqual(@as(i64, 5), second.get("body.total").?.integer);
}
