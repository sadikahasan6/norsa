//! Request routing for Norsa pages and static assets.
//!
//! The router translates incoming URLs into source files under `src/pages` and
//! `public/`, then composes the final HTML document by combining the page,
//! layout, and generated stylesheet output before responding to the client.

const std = @import("std");
const template = @import("template.zig");
const styles = @import("styles.zig");

pub fn pagePathAlloc(allocator: std.mem.Allocator, request_target: []const u8) !?[]u8 {
    const path_end = std.mem.indexOfScalar(u8, request_target, '?') orelse request_target.len;
    var route = request_target[0..path_end];
    if (route.len == 0 or route[0] != '/') return null;

    route = route[1..];
    while (route.len > 0 and route[route.len - 1] == '/') {
        route = route[0 .. route.len - 1];
    }

    if (route.len == 0) return try allocator.dupe(u8, "src/pages/page.nsn");

    var segments = std.mem.splitScalar(u8, route, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0) return null;
        for (segment) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return null;
        }
    }

    return try std.fmt.allocPrint(allocator, "src/pages/{s}/page.nsn", .{route});
}

const DynamicRoute = struct {
    page_path: []u8,
    slug: []const u8,
};

fn dynamicRouteAlloc(allocator: std.mem.Allocator, request_target: []const u8) !?DynamicRoute {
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
    try path.appendSlice(allocator, "src/pages/");
    for (segments.items, 0..) |segment, index| {
        if (index > 0) try path.append(allocator, '/');
        if (index == slug_index) {
            try path.appendSlice(allocator, "[slug]");
        } else {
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
    body: []u8,
    status: std.http.Status,
};

/// Reads `src/pages/error.nsn`, or returns null when the project has none.
fn readErrorPage(io: std.Io, allocator: std.mem.Allocator) !?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, "src/pages/error.nsn", allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

pub fn resolve(io: std.Io, allocator: std.mem.Allocator, request_target: []const u8) !?Resolved {
    const page_path = try pagePathAlloc(allocator, request_target);
    defer if (page_path) |path| allocator.free(path);

    var page: ?[]u8 = null;
    if (page_path) |path| {
        page = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (page == null) {
            if (try dynamicRouteAlloc(allocator, request_target)) |dynamic_route| {
                defer allocator.free(dynamic_route.page_path);
                const dynamic_page = std.Io.Dir.cwd().readFileAlloc(io, dynamic_route.page_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
                    error.FileNotFound => null,
                    else => return err,
                };
                if (dynamic_page) |source| {
                    defer allocator.free(source);
                    const page_with_outlet = try replaceSlugOutletAlloc(allocator, source, dynamic_route.slug);
                    defer allocator.free(page_with_outlet);
                    page = try std.fmt.allocPrint(
                        allocator,
                        "<norsa:script>const slug = \"{s}\";</norsa:script>\n{s}",
                        .{ dynamic_route.slug, page_with_outlet },
                    );
                }
            }
        }
    }

    // No page matched: fall back to the custom error page (src/pages/error.nsn)
    // so the project can render {page.status} and {page.error.message} itself.
    var status: std.http.Status = .ok;
    if (page == null) {
        page = try readErrorPage(io, allocator);
        status = .not_found;
    }
    defer if (page) |contents| allocator.free(contents);
    const page_source = page orelse return null;

    // Every document gets a `page` object so bindings never hit an undefined
    // identifier: status mirrors the HTTP status, error is null outside failures.
    const error_value: []const u8 = switch (status) {
        .ok => "null",
        else => "{ message: \"Not Found\" }",
    };
    const with_page_state = try std.fmt.allocPrint(
        allocator,
        "<norsa:script>const page = {{ status: {d}, error: {s} }};</norsa:script>\n{s}",
        .{ @intFromEnum(status), error_value, page_source },
    );
    defer allocator.free(with_page_state);

    const layout = std.Io.Dir.cwd().readFileAlloc(io, "src/pages/layout.nsn", allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (layout) |contents| allocator.free(contents);

    const index = std.Io.Dir.cwd().readFileAlloc(io, "src/index.html", allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    } orelse return null;
    defer allocator.free(index);

    const body = try template.composeDocumentAlloc(io, allocator, index, layout, with_page_state);
    return .{ .body = body, .status = status };
}

pub fn isReloadRequest(request_target: []const u8) bool {
    const query_start = (std.mem.indexOfScalar(u8, request_target, '?') orelse return false) + 1;
    var query = std.mem.splitScalar(u8, request_target[query_start..], '&');
    while (query.next()) |parameter| {
        if (std.mem.eql(u8, parameter, "__norsa_reload=1")) return true;
    }
    return false;
}

pub fn fingerprint(io: std.Io, allocator: std.mem.Allocator, request_target: []const u8) !?u64 {
    const resolved = (try resolve(io, allocator, request_target)) orelse return null;
    defer allocator.free(resolved.body);
    const stylesheet = try styles.generate(io, allocator);
    defer allocator.free(stylesheet);
    return pageAndStylesheetFingerprint(resolved.body, stylesheet);
}

fn pageAndStylesheetFingerprint(page: []const u8, stylesheet: []const u8) u64 {
    const page_hash = std.hash.Wyhash.hash(0, page);
    return std.hash.Wyhash.hash(page_hash, stylesheet);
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
    const dynamic = (try dynamicRouteAlloc(allocator, "/products/pen?from=home")) orelse return error.TestUnexpectedResult;
    defer allocator.free(dynamic.page_path);
    try std.testing.expectEqualStrings("src/pages/products/[slug]/page.nsn", dynamic.page_path);
    try std.testing.expectEqualStrings("pen", dynamic.slug);
    try std.testing.expect((try dynamicRouteAlloc(allocator, "/")) == null);
    try std.testing.expect((try dynamicRouteAlloc(allocator, "/%2f")) == null);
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

test "reload fingerprint changes when stylesheet changes" {
    const initial = pageAndStylesheetFingerprint("<main>Page</main>", "h1 { color: red; }");
    const updated = pageAndStylesheetFingerprint("<main>Page</main>", "h1 { color: blue; }");
    try std.testing.expect(initial != updated);
}
