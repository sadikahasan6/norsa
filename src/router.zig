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

pub fn resolve(io: std.Io, allocator: std.mem.Allocator, request_target: []const u8) !?[]u8 {
    const page_path = (try pagePathAlloc(allocator, request_target)) orelse return null;
    defer allocator.free(page_path);

    const page = std.Io.Dir.cwd().readFileAlloc(io, page_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    } orelse return null;
    defer allocator.free(page);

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

    return try template.composeDocumentAlloc(io, allocator, index, layout, page);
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
    const page = (try resolve(io, allocator, request_target)) orelse return null;
    defer allocator.free(page);
    const stylesheet = try styles.generate(io, allocator);
    defer allocator.free(stylesheet);
    return pageAndStylesheetFingerprint(page, stylesheet);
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
