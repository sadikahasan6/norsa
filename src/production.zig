//! Production rendering helpers for `ns build` and `ns serve`.
//!
//! This module is deliberately small and importable from the CLI: it can render
//! one Norsa route to HTML and generate the production stylesheet, without
//! depending on the dev-only hot reload client or fingerprinting polling.

const std = @import("std");
const router = @import("router.zig");
const styles = @import("styles.zig");
const diagnostic = @import("diagnostic.zig");
const navigation = @import("navigation.zig");
const template = @import("template.zig");

/// A route that `ns build` precompiled into `dist/`.
pub const Route = struct {
    path: []const u8,
    status: std.http.Status,
    body: []const u8,
};

/// Render one request target the way production would serve it, or null when no
/// page exists for it. The returned HTML already includes the stylesheet link
/// and navigation runtime, so `ns serve` can answer from disk without re-doing
/// the Norsa pipeline per request.
pub fn renderRoute(
    io: std.Io,
    allocator: std.mem.Allocator,
    target: []const u8,
) !?Route {
    diagnostic.reset();
    const resolved = try router.resolve(io, allocator, target, null, null);
    const page = resolved orelse return null;

    diagnostic.recovered();
    const body = try productionDocumentAlloc(allocator, page.body, page.status);
    allocator.free(page.body);
    return .{ .path = target, .status = page.status, .body = body };
}

/// Generate the production stylesheet from the current project sources.
pub fn stylesheet(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    return styles.generate(io, allocator);
}

/// Render the index page for `/` the way `ns serve` would during production.
pub fn renderIndex(
    io: std.Io,
    allocator: std.mem.Allocator,
) !?Route {
    const index = std.Io.Dir.cwd().readFileAlloc(io, "src/index.html", allocator, .limited(10 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(index);

    diagnostic.reset();
    const page_path = "src/pages/page.nsn";
    const page = std.Io.Dir.cwd().readFileAlloc(io, page_path, allocator, .limited(10 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(page);

    diagnostic.beginDocument(page_path);
    const resolved = try template.composeDocumentAlloc(io, allocator, index, null, page);
    defer allocator.free(resolved);

    diagnostic.recovered();
    const body = try productionDocumentAlloc(allocator, resolved, .ok);
    defer allocator.free(body);
    return .{ .path = "/", .status = .ok, .body = body };
}

/// Render the compiled error page Norsa would show for a missing route, so
/// `ns serve` can answer 404s from a real document.
pub fn renderErrorPage(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    const error_source = std.Io.Dir.cwd().readFileAlloc(io, "src/pages/error.nsn", allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return error.ErrorPageNotFound,
        else => return err,
    };
    defer allocator.free(error_source);

    diagnostic.reset();
    diagnostic.beginDocument("src/pages/error.nsn");
    const index = std.Io.Dir.cwd().readFileAlloc(io, "src/index.html", allocator, .limited(10 * 1024 * 1024)) catch return error.ErrorPageNotFound;
    defer allocator.free(index);

    const resolved = try template.composeDocumentAlloc(io, allocator, index, null, error_source);
    defer allocator.free(resolved);

    diagnostic.recovered();
    return try productionDocumentAlloc(allocator, resolved, .not_found);
}

/// Wrap a composed page body for production delivery: insert the stylesheet
/// link if it is missing and add the navigation runtime. Production responses
/// do not include the dev hot reload client or fingerprint meta.
fn productionDocumentAlloc(
    allocator: std.mem.Allocator,
    body: []const u8,
    status: std.http.Status,
) ![]u8 {
    _ = status;
    const doc = try navigation.injectIntoDocumentAlloc(allocator, body);
    return doc;
}
