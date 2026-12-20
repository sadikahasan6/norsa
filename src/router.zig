//! Request routing for Norsa pages and static assets.
//! The router translates incoming URLs into source files under `src/pages` and
//! `public/`, then composes the final HTML document by combining the page,
//! layout, and generated stylesheet output before responding to the client.

const std = @import("std");
const build_options = @import("build_options");
const bindings = @import("bindings.zig");
const diagnostic = @import("diagnostic.zig");
const script = @import("script.zig");
const template = @import("template.zig");
const styles = @import("styles.zig");
const auth = @import("auth.zig");
const server_data = @import("data.zig");

/// Root directory holding project sources. Defaults to `src`; `ns serve` /
/// `ns dev` switch it to `dist/_src` when a self-contained bundle is present,
/// so a copied `dist/` runs without the original project.
pub var source_root: []const u8 = "src";

pub fn pagePathAlloc(allocator: std.mem.Allocator, request_target: []const u8) !?[]u8 {
    const path_end = std.mem.indexOfScalar(u8, request_target, '?') orelse request_target.len;
    var route = request_target[0..path_end];
    if (route.len == 0 or route[0] != '/') return null;

    route = route[1..];
    while (route.len > 0 and route[route.len - 1] == '/') {
        route = route[0 .. route.len - 1];
    }

    if (route.len == 0) return try std.fmt.allocPrint(allocator, "{s}/pages/page.nsn", .{source_root});

    var segments = std.mem.splitScalar(u8, route, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0) return null;
        for (segment) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return null;
        }
    }

    return try std.fmt.allocPrint(allocator, "{s}/pages/{s}/page.nsn", .{ source_root, route });
}

/// Like `pagePathAlloc`, but honours `+`-prefixed (protected) folders: a URL
/// segment is mapped to `+segment` when that directory exists, so `/protected`
/// resolves to `src/pages/+protected/page.nsn`.
fn pagePathWithProtectedAlloc(io: std.Io, allocator: std.mem.Allocator, request_target: []const u8) !?[]u8 {
    const path_end = std.mem.indexOfScalar(u8, request_target, '?') orelse request_target.len;
    var route = request_target[0..path_end];
    if (route.len == 0 or route[0] != '/') return null;

    route = route[1..];
    while (route.len > 0 and route[route.len - 1] == '/') {
        route = route[0 .. route.len - 1];
    }

    if (route.len == 0) return try std.fmt.allocPrint(allocator, "{s}/pages/page.nsn", .{source_root});

    var segments = std.mem.splitScalar(u8, route, '/');
    var collected: std.ArrayList([]const u8) = .empty;
    defer collected.deinit(allocator);
    while (segments.next()) |segment| {
        if (segment.len == 0) return null;
        for (segment) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return null;
        }
        try collected.append(allocator, segment);
    }
    if (collected.items.len == 0) return null;

    var path: std.ArrayList(u8) = .empty;
    errdefer path.deinit(allocator);
    try path.appendSlice(allocator, source_root);
    try path.appendSlice(allocator, "/pages");
    for (collected.items) |segment| {
        const candidate = try std.fmt.allocPrint(allocator, "{s}/+{s}", .{ path.items, segment });
        defer allocator.free(candidate);
        const exists = blk: {
            std.Io.Dir.cwd().access(io, candidate, .{}) catch break :blk false;
            break :blk true;
        };
        try path.append(allocator, '/');
        if (exists) try path.append(allocator, '+');
        try path.appendSlice(allocator, segment);
    }
    try path.appendSlice(allocator, "/page.nsn");
    return try path.toOwnedSlice(allocator);
}

const DynamicRoute = struct {
    page_path: []u8,
    slug: []const u8,
};

fn dynamicRouteAlloc(io: std.Io, allocator: std.mem.Allocator, request_target: []const u8) !?DynamicRoute {
    const path_end = std.mem.indexOfScalar(u8, request_target, '?') orelse request_target.len;
    var route = request_target[0..path_end];
    if (route.len == 0 or route[0] != '/') return null;
    route = route[1..];
    while (route.len > 0 and route[route.len - 1] == '/') {
        route = route[0 .. route.len - 1];
    }

    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);
    var split = std.mem.splitScalar(u8, route, '/');
    while (split.next()) |segment| {
        if (segment.len == 0) return null;
        for (segment) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return null;
        }
        try segments.append(allocator, segment);
    }
    if (segments.items.len == 0) return null;

    const slug_index = segments.items.len - 1;
    var path: std.ArrayList(u8) = .empty;
    errdefer path.deinit(allocator);
    try path.appendSlice(allocator, source_root);
    try path.appendSlice(allocator, "/pages");
    for (segments.items, 0..) |segment, index| {
        if (index == slug_index) {
            try path.appendSlice(allocator, "/[slug]");
        } else {
            const candidate = try std.fmt.allocPrint(allocator, "{s}/+{s}", .{ path.items, segment });
            defer allocator.free(candidate);
            const exists = blk: {
                std.Io.Dir.cwd().access(io, candidate, .{}) catch break :blk false;
                break :blk true;
            };
            try path.append(allocator, '/');
            if (exists) try path.append(allocator, '+');
            try path.appendSlice(allocator, segment);
        }
    }
    try path.appendSlice(allocator, "/page.nsn");
    return .{ .page_path = try path.toOwnedSlice(allocator), .slug = segments.items[slug_index] };
}

fn replaceSlugOutletAlloc(allocator: std.mem.Allocator, source: []const u8, slug: []const u8) ![]u8 {
    const marker = "<slug />";
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, marker)) |index| {
        try output.appendSlice(allocator, source[cursor..index]);
        try output.appendSlice(allocator, slug);
        cursor = index + marker.len;
    }
    try output.appendSlice(allocator, source[cursor..]);
    return try output.toOwnedSlice(allocator);
}

pub fn publicAssetPathAlloc(allocator: std.mem.Allocator, request_target: []const u8) !?[]u8 {
    const path_end = std.mem.indexOfScalar(u8, request_target, '?') orelse request_target.len;
    const request_path = request_target[0..path_end];
    if (request_path.len < 2 or request_path[0] != '/') return null;

    const relative_path = request_path[1..];
    var segments = std.mem.splitScalar(u8, relative_path, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return null;
        for (segment) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return null;
        }
    }

    return try std.fmt.allocPrint(allocator, "public/{s}", .{relative_path});
}

pub fn readPublicAsset(io: std.Io, allocator: std.mem.Allocator, request_target: []const u8) !?[]u8 {
    const asset_path = (try publicAssetPathAlloc(allocator, request_target)) orelse return null;
    defer allocator.free(asset_path);

    return std.Io.Dir.cwd().readFileAlloc(io, asset_path, allocator, .limited(10 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

pub fn publicAssetContentType(request_target: []const u8) []const u8 {
    const path_end = std.mem.indexOfScalar(u8, request_target, '?') orelse request_target.len;
    const extension = std.fs.path.extension(request_target[0..path_end]);
    if (std.mem.eql(u8, extension, ".svg")) return "image/svg+xml";
    if (std.mem.eql(u8, extension, ".png")) return "image/png";
    if (std.mem.eql(u8, extension, ".jpg") or std.mem.eql(u8, extension, ".jpeg")) return "image/jpeg";
    if (std.mem.eql(u8, extension, ".ico")) return "image/x-icon";
    if (std.mem.eql(u8, extension, ".css")) return "text/css; charset=utf-8";
    if (std.mem.eql(u8, extension, ".js")) return "text/javascript; charset=utf-8";
    return "application/octet-stream";
}

pub const Resolved = struct {
    /// The composed document, or null when `redirect` decided the response
    /// before anything was rendered.
    body: ?[]u8,
    status: std.http.Status,
    /// Target of a top-level `redirect(…)`/`goto(…)` in the page or a layout:
    /// the caller answers this `Location` instead of sending a document.
    redirect: ?[]u8 = null,
    /// The file the document was rendered from (`src/pages/...`), owned by the
    /// caller, or null when no page was read. The development toolbar names it
    /// beside the request; production frees it and ignores it.
    page_path: ?[]u8 = null,
    /// The layout chain the render used, outermost first. Filled only for the
    /// development toolbar (`resolveDebug`); empty otherwise. Owned by the
    /// caller, which frees each path and then the slice.
    layouts: [][]u8 = &.{},
    /// Components expanded by the composer, each path with its use count.
    /// Filled only for the development toolbar; owned by the caller.
    components: []template.ComponentUse = &.{},
    /// Render phases for the toolbar's timeline waterfall, in run order.
    /// Filled only for the development toolbar; owned by the caller.
    segments: []template.Segment = &.{},
};

/// Frees the debugging side of a resolution: the page file, layout chain and
/// component list. Callers that resolved without `resolveDebug` have empty
/// lists here, so this is safe to call for every response.
pub fn freeDebugAlloc(allocator: std.mem.Allocator, resolved: Resolved) void {
    if (resolved.page_path) |path| allocator.free(path);
    for (resolved.layouts) |path| allocator.free(path);
    if (resolved.layouts.len > 0) allocator.free(resolved.layouts);
    for (resolved.components) |component| allocator.free(component.path);
    if (resolved.components.len > 0) allocator.free(resolved.components);
    for (resolved.segments) |segment| {
        allocator.free(segment.name);
        allocator.free(segment.component);
    }
    if (resolved.segments.len > 0) allocator.free(resolved.segments);
}

/// Reads `src/pages/error.nsn`, or returns null when the project has none.
fn readErrorPage(io: std.Io, allocator: std.mem.Allocator) !?[]u8 {
    const error_path = try std.fmt.allocPrint(allocator, "{s}/pages/error.nsn", .{source_root});
    defer allocator.free(error_path);
    return std.Io.Dir.cwd().readFileAlloc(io, error_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

/// Render the project's error page for `status`, with the page state and the
/// layout chain a request would see, or null when the project has no
/// `src/pages/error.nsn`. `ns build` writes this document to `dist/404.html`,
/// so a host serving `dist/` without the Norsa server still shows a filled
/// page instead of bindings that no script will ever evaluate.
pub fn errorDocumentAlloc(
    io: std.Io,
    allocator: std.mem.Allocator,
    status: std.http.Status,
    request_target: []const u8,
) !?[]u8 {
    const page = (try readErrorPage(io, allocator)) orelse return null;
    defer allocator.free(page);
    const page_path = try std.fmt.allocPrint(allocator, "{s}/pages/error.nsn", .{source_root});
    defer allocator.free(page_path);

    diagnostic.beginDocument(page_path);

    const error_value: []const u8 = switch (status) {
        .unauthorized => "{ message: \"Unauthorized\" }",
        else => "{ message: \"Not Found\" }",
    };
    const with_page_state = try withPageStateAlloc(allocator, status, error_value, request_target, page);
    defer allocator.free(with_page_state);
    const with_norsa_state = try std.fmt.allocPrint(
        allocator,
        "<norsa:script>const norsa = {{ signedIn: false, user: null, version: \"{s}\" }};</norsa:script>\n{s}",
        .{ build_options.version, with_page_state },
    );
    defer allocator.free(with_norsa_state);

    const layouts = try layoutChainAlloc(io, allocator, page_path);
    defer {
        for (layouts) |source| {
            allocator.free(source.path);
            allocator.free(source.contents);
        }
        allocator.free(layouts);
    }

    diagnostic.setFile("src/index.html");
    const index = std.Io.Dir.cwd().readFileAlloc(io, "src/index.html", allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(index);

    return try template.composeDocumentWithLayoutsAlloc(io, allocator, index, layouts, with_norsa_state);
}

/// Loads every `layout.nsn` that wraps `page_path`, ordered outermost first.
/// The walk starts at the directory holding the page and climbs to
/// `src/pages`, so `src/pages/about/page.nsn` yields the root layout first and
/// `src/pages/about/layout.nsn` last. Directories without a layout are simply
/// skipped, which is what makes a single root layout the common case. Each
/// entry keeps its path, so a failure inside a layout can name the file.
fn layoutChainAlloc(io: std.Io, allocator: std.mem.Allocator, page_path: []const u8) ![]template.Source {
    var chain: std.ArrayList(template.Source) = .empty;
    errdefer {
        for (chain.items) |source| {
            allocator.free(source.path);
            allocator.free(source.contents);
        }
        chain.deinit(allocator);
    }

    var current = std.fs.path.dirname(page_path) orelse return try chain.toOwnedSlice(allocator);
    const prefix_buf = try std.fmt.allocPrint(allocator, "{s}/pages", .{source_root});
    defer allocator.free(prefix_buf);
    while (std.mem.startsWith(u8, current, prefix_buf)) {
        const layout_path = try std.fmt.allocPrint(allocator, "{s}/layout.nsn", .{current});

        const contents: ?[]u8 = std.Io.Dir.cwd().readFileAlloc(io, layout_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => blk: {
                allocator.free(layout_path);
                break :blk null;
            },
            else => {
                allocator.free(layout_path);
                return err;
            },
        };
        // Collected innermost-first, then reversed below so the root layout
        // ends up at index 0. A missing layout was already released by the
        // FileNotFound branch above, so there is nothing to free here.
        if (contents) |source| {
            try chain.append(allocator, .{ .path = layout_path, .contents = source });
        }

        if (std.mem.eql(u8, current, prefix_buf)) break;
        current = std.fs.path.dirname(current) orelse break;
    }

    var left: usize = 0;
    var right: usize = chain.items.len;
    while (left + 1 < right) {
        right -= 1;
        const swap = chain.items[left];
        chain.items[left] = chain.items[right];
        chain.items[right] = swap;
        left += 1;
    }
    return try chain.toOwnedSlice(allocator);
}

/// Prepends the `page` state script to `source` so bindings always have a
/// `page` object: status mirrors the HTTP status, error is null outside
/// failures, url is the request target the page was rendered for, and query
/// is the parsed query string as an object.
fn withPageStateAlloc(allocator: std.mem.Allocator, status: std.http.Status, error_value: []const u8, url: []const u8, source: []const u8) ![]u8 {
    var url_literal: std.ArrayList(u8) = .empty;
    defer url_literal.deinit(allocator);
    try bindings.appendJsonString(allocator, &url_literal, url);

    // Build a JSON object from the URL's query string so pages can read
    // `page.query.error` etc. Keys and values are percent-decoded.
    var query_literal: std.ArrayList(u8) = .empty;
    defer query_literal.deinit(allocator);
    try query_literal.append(allocator, '{');

    const query_start = std.mem.indexOfScalar(u8, url, '?');
    const query_string = if (query_start) |qi| blk: {
        if (qi + 1 >= url.len) break :blk "";
        // Drop a possible fragment.
        const rest = url[qi + 1 ..];
        const hash = std.mem.indexOfScalar(u8, rest, '#');
        break :blk if (hash) |h| rest[0..h] else rest;
    } else "";

    var parts = std.mem.splitScalar(u8, query_string, '&');
    var first = true;
    while (parts.next()) |param| {
        if (param.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, param, '=') orelse continue;
        const raw_key = param[0..eq];
        const raw_value = param[eq + 1 ..];
        if (raw_key.len == 0) continue;
        if (raw_key[0] == '/') continue;

        const key = try urlDecodeAlloc(allocator, raw_key);
        defer allocator.free(key);
        const value = try urlDecodeAlloc(allocator, raw_value);
        defer allocator.free(value);

        if (!first) try query_literal.appendSlice(allocator, ", ");
        first = false;
        try bindings.appendJsonString(allocator, &query_literal, key);
        try query_literal.appendSlice(allocator, ": ");
        try bindings.appendJsonString(allocator, &query_literal, value);
    }
    try query_literal.append(allocator, '}');

    return std.fmt.allocPrint(
        allocator,
        "<norsa:script>const page = {{ status: {d}, error: {s}, url: {s}, query: {s} }};</norsa:script>\n{s}",
        .{ @backingInt(status), error_value, url_literal.items, query_literal.items, source },
    );
}

/// Parses query parameters (key=value pairs) from the request URL.
fn parseQueryParams(request_target: []const u8) []const u8 {
    const qi = std.mem.indexOfScalar(u8, request_target, '?') orelse return "";
    if (qi + 1 >= request_target.len) return "";
    const rest = request_target[qi + 1 ..];
    const hash = std.mem.indexOfScalar(u8, rest, '#');
    return if (hash) |h| rest[0..h] else rest;
}

/// Embeds query parameters into the page state as `page.query` so auth pages
/// can access `page.query.error` etc.
fn embedQueryState(allocator: std.mem.Allocator, query_params: []const u8, source: []const u8) ![]u8 {
    _ = query_params;
    return try allocator.dupe(u8, source);
}

/// One submitted form field: key and value, both percent-decoded.
const FormField = struct {
    key: []u8,
    value: []u8,
};

/// Percent-decodes `source` (`+` → space, `%HH` → byte), allocating the result.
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

/// Parses `key=value` segments (percent-decoded) into `fields`.
fn parseFormFields(allocator: std.mem.Allocator, segments: std.mem.SplitIterator(u8, .scalar), fields: *std.ArrayList(FormField)) !void {
    var it = segments;
    while (it.next()) |segment| {
        const eq = std.mem.indexOfScalar(u8, segment, '=');
        const key = if (eq) |e| segment[0..e] else segment;
        const value = if (eq) |e| segment[e + 1 ..] else "";
        const decoded_key = try urlDecodeAlloc(allocator, key);
        errdefer allocator.free(decoded_key);
        const decoded_value = try urlDecodeAlloc(allocator, value);
        errdefer allocator.free(decoded_value);
        try fields.append(allocator, .{
            .key = decoded_key,
            .value = decoded_value,
        });
    }
}

/// `GET`/`POST /path?/action` names the action: the first query segment that
/// starts with `/`, everything after it are submitted fields.
pub fn parseFormAction(request_target: []const u8) ?[]const u8 {
    const qi = std.mem.indexOfScalar(u8, request_target, '?') orelse return null;
    var parts = std.mem.splitScalar(u8, request_target[qi + 1 ..], '&');
    const first = parts.next() orelse return null;
    if (first.len == 0 or first[0] != '/') return null;
    return first[1..];
}

/// Prepends `__n_formAction` and `__n_formData` state blocks to `source` so the
/// page's script can read the submitted form (`formData()`) and dispatch
/// `Actions[__n_formAction]()` before rendering.
fn injectFormStateAlloc(
    allocator: std.mem.Allocator,
    action: []const u8,
    fields: std.ArrayList(FormField),
    source: []const u8,
) ![]u8 {
    var action_lit: std.ArrayList(u8) = .empty;
    defer action_lit.deinit(allocator);
    try bindings.appendJsonString(allocator, &action_lit, action);

    var fields_lit: std.ArrayList(u8) = .empty;
    defer fields_lit.deinit(allocator);
    try fields_lit.appendSlice(allocator, "{ ");
    var first = true;
    for (fields.items) |f| {
        if (!first) try fields_lit.appendSlice(allocator, ", ");
        first = false;
        try bindings.appendJsonString(allocator, &fields_lit, f.key);
        try fields_lit.appendSlice(allocator, ": ");
        try bindings.appendJsonString(allocator, &fields_lit, f.value);
    }
    try fields_lit.appendSlice(allocator, " }");

    return std.fmt.allocPrint(
        allocator,
        // Only the fields are also published on `globalThis`: the page script
        // runs inside the compiled script's `try` block, while `formData()` is
        // defined outside it, so a plain `const` is not visible there. The
        // blocks still open with `const ` so `pageStatePrefix` keeps skipping
        // these generated lines in the source map.
        "<norsa:script>const __n_formAction = {s};</norsa:script>\n<norsa:script>const __n_formData = globalThis.__n_formData = {s};</norsa:script>\n{s}",
        .{ action_lit.items, fields_lit.items, source },
    );
}

pub fn resolve(io: std.Io, allocator: std.mem.Allocator, request_target: []const u8, post_body: ?[]const u8, auth_token: ?[]const u8) !?Resolved {
    return resolveInner(io, allocator, request_target, post_body, auth_token, null);
}

/// `resolve` plus the files the render touched: the layout chain and every
/// component the composer expanded. Used by `ns dev`, which shows them in the
/// development toolbar; the plain `resolve` keeps responses from paying for
/// bookkeeping nobody reads.
pub fn resolveDebug(io: std.Io, allocator: std.mem.Allocator, request_target: []const u8, post_body: ?[]const u8, auth_token: ?[]const u8, usage: *template.Usage) !?Resolved {
    return resolveInner(io, allocator, request_target, post_body, auth_token, usage);
}

fn resolveInner(io: std.Io, allocator: std.mem.Allocator, request_target: []const u8, post_body: ?[]const u8, auth_token: ?[]const u8, usage: ?*template.Usage) !?Resolved {
    // Every request starts with a clean slate: a failure in this one must not
    // inherit the file or position recorded by the previous one on this thread.
    diagnostic.reset();
    if (usage) |u| try u.mark(io, allocator, "Routing", "Timer");
    const page_path = try pagePathWithProtectedAlloc(io, allocator, request_target);
    defer if (page_path) |path| allocator.free(path);

    var current_user: ?auth.User = null;
    if (auth_token != null) {
        if (usage) |u| try u.mark(io, allocator, "Auth session", "Timer");
    }
    if (auth_token) |token| current_user = auth.session(io, allocator, token) catch null;
    defer if (current_user) |u| auth.freeUser(allocator, u);

    const is_protected = if (page_path) |p| std.mem.indexOf(u8, p, "/+") != null else false;

    var page: ?[]u8 = null;
    // The file the page actually came from: the layout chain is derived from
    // it, so a 404 rendered from `error.nsn` only picks up the root layout.
    var page_source_path: ?[]u8 = null;
    defer if (page_source_path) |path| allocator.free(path);
    // True only when the page was really read from `src/pages` (including
    // dynamic routes): form-action state is embedded only for those.
    var real_page = false;
    // The dynamic segment, kept for server-data `$slug` binding below; it
    // slices the request target, which outlives this call.
    var route_slug: []const u8 = "";
    if (usage) |u| try u.mark(io, allocator, "Read page", "Timer");
    if (page_path) |path| {
        if (!(is_protected and current_user == null)) {
            page = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (page != null) {
                page_source_path = try allocator.dupe(u8, path);
                real_page = true;
            }
            if (page == null) {
                if (try dynamicRouteAlloc(io, allocator, request_target)) |dynamic_route| {
                    defer allocator.free(dynamic_route.page_path);
                    const dynamic_page = std.Io.Dir.cwd().readFileAlloc(io, dynamic_route.page_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
                        error.FileNotFound => null,
                        else => return err,
                    };
                    if (dynamic_page) |source| {
                        defer allocator.free(source);
                        route_slug = dynamic_route.slug;
                        const page_with_outlet = try replaceSlugOutletAlloc(allocator, source, dynamic_route.slug);
                        defer allocator.free(page_with_outlet);
                        page = try std.fmt.allocPrint(
                            allocator,
                            "<norsa:script>const slug = \"{s}\";</norsa:script>\n{s}",
                            .{ dynamic_route.slug, page_with_outlet },
                        );
                        page_source_path = try allocator.dupe(u8, dynamic_route.page_path);
                        real_page = true;
                    }
                }
            }
        }
    }

    // No page matched: fall back to the custom error page (src/pages/error.nsn)
    // so the project can render {page.status} and {page.error.message} itself.
    var status: std.http.Status = .ok;
    if (page == null) {
        page = try readErrorPage(io, allocator);
        if (page != null) page_source_path = try allocator.dupe(u8, "src/pages/error.nsn");
        status = if (is_protected and current_user == null) .unauthorized else .not_found;
    }
    defer if (page) |contents| allocator.free(contents);

    // GET/POST /path?/action: embed the submitted form fields as page state so
    // the page script can read them as `__n_formData` and dispatch
    // `Actions[__n_formAction]()` — a form post that renders its own result.
    // The state is always injected, even for a plain page with no action: a
    // script's documented `__n_formData || {}` would otherwise throw on its
    // first load, which stopped the rest of the page script — including the
    // bindings — from ever running.
    if (usage) |u| try u.mark(io, allocator, "Form state", "Timer");
    if (real_page) {
        var fields: std.ArrayList(FormField) = .empty;
        defer {
            for (fields.items) |f| {
                allocator.free(f.key);
                allocator.free(f.value);
            }
            fields.deinit(allocator);
        }
        const action = parseFormAction(request_target) orelse "";
        if (action.len > 0) {
            // GET: fields ride in the query string after the action marker.
            const qi = std.mem.indexOfScalar(u8, request_target, '?');
            if (qi) |q| {
                var parts = std.mem.splitScalar(u8, request_target[q + 1 ..], '&');
                _ = parts.next(); // skip the action marker itself
                try parseFormFields(allocator, parts, &fields);
            }
            // POST: fields ride in the body and override same-named GET fields
            // by being emitted later (last wins in the object literal).
            if (post_body) |body| {
                const parts = std.mem.splitScalar(u8, body, '&');
                try parseFormFields(allocator, parts, &fields);
            }
        }
        const injected = try injectFormStateAlloc(allocator, action, fields, page orelse "");
        if (page) |old| allocator.free(old);
        page = injected;
    }

    const page_source = page orelse return null;
    // The document the report names when nothing more specific is known by the
    // time an error surfaces.
    diagnostic.beginDocument(page_source_path orelse "src/pages/error.nsn");

    // Every document gets a `page` object so bindings never hit an undefined
    // identifier: status mirrors the HTTP status, error is null outside failures
    // and url is the request target the page was rendered for.
    const error_value: []const u8 = switch (status) {
        .ok => "null",
        .unauthorized => "{ message: \"Unauthorized\" }",
        else => "{ message: \"Not Found\" }",
    };
    if (usage) |u| try u.mark(io, allocator, "Page state", "Timer");
    const with_page_state = try withPageStateAlloc(allocator, status, error_value, request_target, page_source);
    defer allocator.free(with_page_state);

    // Expose the signed-in state to the page as `norsa`, resolved from the
    // session cookie on every request.
    var norsa_literal: std.ArrayList(u8) = .empty;
    defer norsa_literal.deinit(allocator);
    if (current_user) |u| {
        try norsa_literal.appendSlice(allocator, "{ signedIn: true, user: { id: ");
        var id_buf: [32]u8 = undefined;
        const id_text = try std.fmt.bufPrint(&id_buf, "{d}", .{u.id});
        try norsa_literal.appendSlice(allocator, id_text);
        try norsa_literal.appendSlice(allocator, ", name: ");
        try bindings.appendJsonString(allocator, &norsa_literal, u.name);
        try norsa_literal.appendSlice(allocator, ", username: ");
        try bindings.appendJsonString(allocator, &norsa_literal, u.username);
        try norsa_literal.appendSlice(allocator, ", avatar: ");
        if (u.avatar) |a| try bindings.appendJsonString(allocator, &norsa_literal, a) else try norsa_literal.appendSlice(allocator, "null");
        try norsa_literal.appendSlice(allocator, ", verified: ");
        try norsa_literal.appendSlice(allocator, if (u.verified) "true" else "false");
        try norsa_literal.appendSlice(allocator, ", permissions: [");
        var permission_iter = std.mem.splitScalar(u8, u.permissions, ',');
        var first_permission = true;
        while (permission_iter.next()) |permission| {
            if (permission.len == 0) continue;
            if (!first_permission) try norsa_literal.appendSlice(allocator, ", ");
            first_permission = false;
            try bindings.appendJsonString(allocator, &norsa_literal, permission);
        }
        try norsa_literal.appendSlice(allocator, "] }, version: ");
        try bindings.appendJsonString(allocator, &norsa_literal, build_options.version);
        try norsa_literal.appendSlice(allocator, " }");
    } else {
        try norsa_literal.appendSlice(allocator, "{ signedIn: false, user: null, version: ");
        try bindings.appendJsonString(allocator, &norsa_literal, build_options.version);
        try norsa_literal.appendSlice(allocator, " }");
    }
    const with_norsa_state = try std.fmt.allocPrint(
        allocator,
        "<norsa:script>const norsa = {s};\n" ++
            // Permission check for scripts and templates: exact match, a
            // subtree (`invoices.*`) or everything (`*`).
            "const can = (permission) => {{ const list = norsa.user && Array.isArray(norsa.user.permissions) ? norsa.user.permissions : []; const wanted = String(permission || \"\"); for (const granted of list) {{ if (granted === \"*\" || granted === wanted) return true; if (granted.endsWith(\".*\") && wanted.startsWith(granted.slice(0, -1))) return true; }} return false; }};\n" ++
            "</norsa:script>\n{s}",
        .{ norsa_literal.items, with_page_state },
    );
    defer allocator.free(with_norsa_state);

    if (usage) |u| try u.mark(io, allocator, "Load layouts", "Timer");
    const layouts = try layoutChainAlloc(io, allocator, page_source_path orelse "src/pages/error.nsn");
    defer {
        for (layouts) |source| {
            allocator.free(source.path);
            allocator.free(source.contents);
        }
        allocator.free(layouts);
    }

    // A top-level `redirect(…)`/`goto(…)` in the page or a layout is answered
    // here, before the document is built: the browser gets a 302 and never
    // paints a page it is leaving. Redirects inside `onMount` stay in the
    // browser, where the callback can see the mounted markup.
    if (usage) |u| try u.mark(io, allocator, "Redirect check", "Timer");
    if (try renderTimeRedirectAlloc(allocator, page_source, layouts, request_target, status)) |location| {
        // The matched page still names the route a redirect came from, so the
        // development toolbar can show it; ownership moves to the caller.
        const route = page_source_path;
        page_source_path = null;
        var resolved = Resolved{ .body = null, .status = .found, .redirect = location, .page_path = route };
        if (usage) |collector| {
            try collector.finish(io, allocator);
            resolved.layouts = try layoutPathsAlloc(allocator, layouts);
            resolved.components = try collector.components.toOwnedSlice(allocator);
            resolved.segments = try collector.segments.toOwnedSlice(allocator);
        }
        return resolved;
    }

    diagnostic.setFile("src/index.html");
    if (usage) |u| try u.mark(io, allocator, "Read index", "Timer");
    const index = std.Io.Dir.cwd().readFileAlloc(io, "src/index.html", allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    } orelse return null;
    defer allocator.free(index);

    // Server data: declarations from the layouts (outermost first) and the
    // page execute here, where the route slug and the signed-in user are
    // known, and ride into the document as `__norsaData` (see data.zig).
    // The blocks themselves were stripped during extraction, so they never
    // reach the markup.
    const data_refs = try allocator.alloc(server_data.Source, layouts.len + 1);
    defer allocator.free(data_refs);
    for (layouts, 0..) |layout, layout_index| {
        data_refs[layout_index] = .{ .path = layout.path, .contents = layout.contents };
    }
    data_refs[layouts.len] = .{ .path = page_source_path orelse "", .contents = with_norsa_state };
    if (usage) |u| {
        for (data_refs) |reference| {
            if (std.mem.indexOf(u8, reference.contents, script.data_opening_tag) != null) {
                try u.mark(io, allocator, "Server data", "Router");
                break;
            }
        }
    }
    const data_seed = try server_data.seedAlloc(io, allocator, data_refs, route_slug, if (current_user) |u| u.username else "");
    defer if (data_seed) |seed| allocator.free(seed);
    template.data_seed_json = data_seed;
    defer template.data_seed_json = null;

    const body = try template.composeDocumentWithLayoutsUsageAlloc(io, allocator, index, layouts, with_norsa_state, usage);
    // Ownership of the source path moves to the caller, which frees it after
    // the response is written.
    const route = page_source_path;
    page_source_path = null;
    var resolved = Resolved{ .body = body, .status = status, .page_path = route };
    if (usage) |collector| {
        try collector.finish(io, allocator);
        resolved.layouts = try layoutPathsAlloc(allocator, layouts);
        resolved.components = try collector.components.toOwnedSlice(allocator);
        resolved.segments = try collector.segments.toOwnedSlice(allocator);
    }
    return resolved;
}

/// Copies the layout chain into caller-owned paths for the development
/// toolbar. Empty when the project has no layout, so no allocation is made.
fn layoutPathsAlloc(allocator: std.mem.Allocator, layouts: []const template.Source) ![][]u8 {
    if (layouts.len == 0) return &.{};
    const paths = try allocator.alloc([]u8, layouts.len);
    var filled: usize = 0;
    errdefer {
        for (paths[0..filled]) |path| allocator.free(path);
        allocator.free(paths);
    }
    for (layouts, 0..) |layout, index| {
        paths[index] = try allocator.dupe(u8, layout.path);
        filled = index + 1;
    }
    return paths;
}

/// The target a page or layout redirects to at render time, or null.
///
/// Layouts are scanned first because their scripts run first in the composed
/// document. Only a top-level unconditional `redirect("…")`/`goto("…")` with a
/// literal target counts; anything guarded, mounted or computed can only be
/// decided by the browser.
fn renderTimeRedirectAlloc(
    allocator: std.mem.Allocator,
    page_source: []const u8,
    layouts: []const template.Source,
    request_target: []const u8,
    status: std.http.Status,
) !?[]u8 {
    for (layouts) |layout| {
        if (try script.redirectAlloc(allocator, layout.contents, status)) |redirect| {
            defer allocator.free(redirect.location);
            return try redirectLocationAlloc(allocator, request_target, redirect.location);
        }
    }
    if (try script.redirectAlloc(allocator, page_source, status)) |redirect| {
        defer allocator.free(redirect.location);
        return try redirectLocationAlloc(allocator, request_target, redirect.location);
    }
    return null;
}

/// The `Location` a render-time redirect answers with: an absolute path or a
/// full url is used as written, anything else is resolved against the
/// directory of the requested path, the way `goto` resolves it in the browser.
pub fn redirectLocationAlloc(
    allocator: std.mem.Allocator,
    request_target: []const u8,
    target: []const u8,
) ![]u8 {
    if (target.len == 0) return allocator.dupe(u8, "/");
    if (target[0] == '/' or std.mem.indexOf(u8, target, "://") != null)
        return allocator.dupe(u8, target);

    const path_end = std.mem.indexOfScalar(u8, request_target, '?') orelse request_target.len;
    const path = request_target[0..path_end];
    const directory = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[0 .. slash + 1] else "/";
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ directory, target });
}

pub fn isReloadRequest(request_target: []const u8) bool {
    const query_start = (std.mem.indexOfScalar(u8, request_target, '?') orelse return false) + 1;
    var query = std.mem.splitScalar(u8, request_target[query_start..], '&');
    while (query.next()) |parameter| {
        if (std.mem.eql(u8, parameter, "__norsa_reload=1")) return true;
    }
    return false;
}

/// Content hashes of one rendered document and of the generated stylesheet,
/// kept apart so the development server can tell a markup or script edit
/// (re-render the page) from a css-only edit (refresh the stylesheet alone).
pub const Fingerprint = struct {
    page: u64,
    stylesheet: u64,
};

/// Renders `request_target` the way a page response would and hashes the
/// result, or returns null when the target resolves to no document.
/// A failed render does not fail the poll: the hash of the error page the
/// browser would show is reported instead. That is what keeps an open tab in
/// step with the server — the hash flips when a file breaks (the tab swaps to
/// the error view) and flips back the moment it is fixed, with no restart.
/// `auth_token` is the session cookie of the request that polls: a `+folder`
/// page only renders for its session, so the poll has to render it exactly as
/// the tab did. Without it every protected page fingerprints as its 401 view
/// and the open tab never sees a change.
pub fn fingerprint(
    io: std.Io,
    allocator: std.mem.Allocator,
    request_target: []const u8,
    auth_token: ?[]const u8,
) !?Fingerprint {
    const watched = try withoutReloadMarker(allocator, request_target);
    defer allocator.free(watched);
    const resolved = resolve(io, allocator, watched, null, auth_token) catch |err| {
        const report = diagnostic.capture(io, err, watched);
        diagnostic.reportOnce(report);
        const body = try diagnostic.errorPageAlloc(io, allocator, report);
        defer allocator.free(body);
        const stylesheet = styles.generate(io, allocator) catch "";
        defer allocator.free(stylesheet);
        return Fingerprint{
            .page = pageHash(body),
            .stylesheet = std.hash.Wyhash.hash(0, stylesheet),
        };
    };
    const resolved_page = resolved orelse return null;
    defer if (resolved_page.body) |body| allocator.free(body);
    defer if (resolved_page.redirect) |location| allocator.free(location);
    defer if (resolved_page.page_path) |path| allocator.free(path);
    // A redirect has no document of its own: hashing the target keeps the poll
    // stable while the page redirects and flips once the target changes.
    const body = resolved_page.body orelse resolved_page.redirect.?;
    // The document rendered: anything broken about this path is fixed.
    diagnostic.recovered();
    // A stylesheet that cannot be generated hashes as empty: the client then
    // refreshes the link once and settles, while the css request itself
    // reports the failure to the terminal.
    const stylesheet = styles.generate(io, allocator) catch "";
    defer allocator.free(stylesheet);
    return pageAndStylesheetFingerprint(body, stylesheet);
}

/// The request target with the development poll's `__norsa_reload=1` marker
/// taken out.
/// The marker rides along on the URL being watched, but it is not part of the
/// page on screen: leaving it in would change `page.url` and therefore the
/// rendered document, and the fingerprint could never match the one carried
/// in that page's own head.
fn withoutReloadMarker(allocator: std.mem.Allocator, request_target: []const u8) ![]u8 {
    const len = copyWithoutReloadMarker(request_target, null);
    const out = try allocator.alloc(u8, len);
    _ = copyWithoutReloadMarker(request_target, out);
    return out;
}

/// Copies `request_target` minus the marker into `out`, or measures it when
/// `out` is null, and returns how many bytes that is.
fn copyWithoutReloadMarker(request_target: []const u8, out: ?[]u8) usize {
    const marker = "__norsa_reload=1";
    const query = std.mem.indexOfScalar(u8, request_target, '?') orelse {
        if (out) |dst| @memcpy(dst[0..request_target.len], request_target);
        return request_target.len;
    };

    var written: usize = 0;
    const put = struct {
        fn bytes(dst: ?[]u8, at: *usize, src: []const u8) void {
            if (dst) |d| @memcpy(d[at.*..][0..src.len], src);
            at.* += src.len;
        }
    }.bytes;

    // The path goes in without its '?': that separator is only worth writing
    // once a surviving parameter needs it, which keeps the writing pass
    // exactly as long as the measuring pass.
    put(out, &written, request_target[0..query]);
    var first = true;
    var parameters = std.mem.splitScalar(u8, request_target[query + 1 ..], '&');
    while (parameters.next()) |parameter| {
        if (std.mem.eql(u8, parameter, marker)) continue;
        put(out, &written, if (first) "?" else "&");
        put(out, &written, parameter);
        first = false;
    }
    return written;
}

/// Content hash of one rendered document.
/// A page response carries this next to the markup it was computed from, so
/// the development client knows what it is displaying without having to
/// remember a hash from before the last navigation.
pub fn pageHash(page: []const u8) u64 {
    return std.hash.Wyhash.hash(0, page);
}

fn pageAndStylesheetFingerprint(page: []const u8, stylesheet: []const u8) Fingerprint {
    return .{
        .page = pageHash(page),
        .stylesheet = std.hash.Wyhash.hash(0, stylesheet),
    };
}

test "a render-time redirect is found before the document is built" {
    const allocator = std.testing.allocator;
    const page =
        \\<norsa:script>
        \\    if (!norsa.signedIn) { goto("/auth"); }
        \\    fn leave() { redirect("/away"); }
        \\    onMount(() => { goto("/later"); });
        \\    goto("/about/home");
        \\</norsa:script>
        \\<p>Hi</p>
    ;
    const layouts = [_]template.Source{.{ .path = "src/pages/layout.nsn", .contents = "<slot />" }};
    const target = (try renderTimeRedirectAlloc(allocator, page, &layouts, "/about?x=1", .ok)) orelse
        return error.TestUnexpectedResult;
    defer allocator.free(target);
    try std.testing.expectEqualStrings("/about/home", target);
}

test "a 401 error page is answered with a redirect, a 404 page is not" {
    const allocator = std.testing.allocator;
    const page =
        \\<norsa:script>
        \\    // 401 means the server refused this page for the current session.
        \\    if (page.status === 401) goto("/auth");
        \\</norsa:script>
        \\<h1>{page.status}</h1>
    ;
    const layouts = [_]template.Source{};

    const target = (try renderTimeRedirectAlloc(allocator, page, &layouts, "/protected", .unauthorized)) orelse
        return error.TestUnexpectedResult;
    defer allocator.free(target);
    try std.testing.expectEqualStrings("/auth", target);

    try std.testing.expect((try renderTimeRedirectAlloc(allocator, page, &layouts, "/missing", .not_found)) == null);
}

test "a render-time redirect resolves a relative target against the page" {
    const allocator = std.testing.allocator;
    const relative = try redirectLocationAlloc(allocator, "/about/page?x=1", "home");
    defer allocator.free(relative);
    try std.testing.expectEqualStrings("/about/home", relative);

    const absolute = try redirectLocationAlloc(allocator, "/about", "/top");
    defer allocator.free(absolute);
    try std.testing.expectEqualStrings("/top", absolute);

    const external = try redirectLocationAlloc(allocator, "/about", "https://example.com/x");
    defer allocator.free(external);
    try std.testing.expectEqualStrings("https://example.com/x", external);
}

test "page state carries status, error and the request url" {
    const allocator = std.testing.allocator;
    const ok = try withPageStateAlloc(allocator, .ok, "null", "/about/test1?x=1", "<h1>Hi</h1>");
    defer allocator.free(ok);
    try std.testing.expectEqualStrings(
        "<norsa:script>const page = { status: 200, error: null, url: \"/about/test1?x=1\", query: {\"x\": \"1\"} };</norsa:script>\n<h1>Hi</h1>",
        ok,
    );

    const missing = try withPageStateAlloc(allocator, .not_found, "{ message: \"Not Found\" }", "/no\"quote", "<p>404</p>");
    defer allocator.free(missing);
    try std.testing.expect(std.mem.indexOf(u8, missing, "url: \"/no\\\"quote\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, missing, "status: 404") != null);
}

test "page paths map root and nested routes" {
    const allocator = std.testing.allocator;
    const root_path = (try pagePathAlloc(allocator, "/")) orelse return error.TestUnexpectedResult;
    defer allocator.free(root_path);
    try std.testing.expectEqualStrings("src/pages/page.nsn", root_path);

    const nested_path = (try pagePathAlloc(allocator, "/blog/post/?draft=1")) orelse return error.TestUnexpectedResult;
    defer allocator.free(nested_path);
    try std.testing.expectEqualStrings("src/pages/blog/post/page.nsn", nested_path);
}

test "dynamic slug routes retain nested path and parameter" {
    const allocator = std.testing.allocator;
    const dynamic = (try dynamicRouteAlloc(std.testing.io, allocator, "/products/pen?from=home")) orelse return error.TestUnexpectedResult;
    defer allocator.free(dynamic.page_path);
    try std.testing.expectEqualStrings("src/pages/products/[slug]/page.nsn", dynamic.page_path);
    try std.testing.expectEqualStrings("pen", dynamic.slug);
    try std.testing.expect((try dynamicRouteAlloc(std.testing.io, allocator, "/")) == null);
    try std.testing.expect((try dynamicRouteAlloc(std.testing.io, allocator, "/%2f")) == null);
}

test "slug outlet is replaced with the route parameter" {
    const replaced = try replaceSlugOutletAlloc(std.testing.allocator, "<p><slug /> item</p>", "pen");
    defer std.testing.allocator.free(replaced);
    try std.testing.expectEqualStrings("<p>pen item</p>", replaced);
}

test "page paths reject traversal and invalid segments" {
    const allocator = std.testing.allocator;
    try std.testing.expect((try pagePathAlloc(allocator, "/../secret")) == null);
    try std.testing.expect((try pagePathAlloc(allocator, "/blog//post")) == null);
    try std.testing.expect((try pagePathAlloc(allocator, "/blog%2fpost")) == null);
}

test "public asset paths stay under public and infer SVG content type" {
    const allocator = std.testing.allocator;
    const icon_path = (try publicAssetPathAlloc(allocator, "/favicon.svg?v=1")) orelse return error.TestUnexpectedResult;
    defer allocator.free(icon_path);
    try std.testing.expectEqualStrings("public/favicon.svg", icon_path);
    try std.testing.expectEqualStrings("image/svg+xml", publicAssetContentType("/favicon.svg"));
    try std.testing.expect((try publicAssetPathAlloc(allocator, "/../secret.svg")) == null);
    try std.testing.expect((try publicAssetPathAlloc(allocator, "/nested//icon.svg")) == null);
}

test "reload requests are identified from query parameters" {
    try std.testing.expect(isReloadRequest("/about?__norsa_reload=1"));
    try std.testing.expect(isReloadRequest("/about?x=1&__norsa_reload=1"));
    try std.testing.expect(!isReloadRequest("/about?__norsa_reload=0"));
    try std.testing.expect(!isReloadRequest("/about"));
}

test "the reload marker is taken out of the watched target" {
    const allocator = std.testing.allocator;

    const only = try withoutReloadMarker(allocator, "/about?__norsa_reload=1");
    defer allocator.free(only);
    try std.testing.expectEqualStrings("/about", only);

    const trailing = try withoutReloadMarker(allocator, "/about?x=1&__norsa_reload=1");
    defer allocator.free(trailing);
    try std.testing.expectEqualStrings("/about?x=1", trailing);

    const leading = try withoutReloadMarker(allocator, "/about?__norsa_reload=1&x=1");
    defer allocator.free(leading);
    try std.testing.expectEqualStrings("/about?x=1", leading);

    const untouched = try withoutReloadMarker(allocator, "/about?x=1");
    defer allocator.free(untouched);
    try std.testing.expectEqualStrings("/about?x=1", untouched);

    const bare = try withoutReloadMarker(allocator, "/about");
    defer allocator.free(bare);
    try std.testing.expectEqualStrings("/about", bare);
}

test "reload fingerprint separates stylesheet changes from page changes" {
    const initial = pageAndStylesheetFingerprint("<main>Page</main>", "h1 { color: red; }");
    const stylesheet_updated = pageAndStylesheetFingerprint("<main>Page</main>", "h1 { color: blue; }");
    const page_updated = pageAndStylesheetFingerprint("<main>Other</main>", "h1 { color: red; }");
    try std.testing.expectEqual(initial.page, stylesheet_updated.page);
    try std.testing.expect(initial.stylesheet != stylesheet_updated.stylesheet);
    try std.testing.expect(initial.page != page_updated.page);
    try std.testing.expectEqual(initial.stylesheet, page_updated.stylesheet);
}
