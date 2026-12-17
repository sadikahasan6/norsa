//! HTTP/1.1 production server built on httpz, used by the standalone binary.
//!
//! This is a parallel implementation of `production.serve`. It serves the
//! prebuilt `dist/` bundle from memory using httpz, which is faster than
//! `std.http.Server`. It currently handles static assets and 404; dynamic
//! features (auth, query, public files, WebSocket) are added in later steps.

const std = @import("std");
const httpz = @import("httpz/httpz.zig");
const posix = @import("httpz/posix.zig");
const port_owner = @import("port.zig");
const production = @import("production.zig");

pub fn serve(io: std.Io, allocator: std.mem.Allocator, host: []const u8, port: u16, options: production.ServeOptions) !void {
    const cwd = std.Io.Dir.cwd();
    var dist = cwd.openDir(io, options.dist_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return error.NoDistBundle,
        else => return err,
    };
    defer dist.close(io);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const bundle_allocator = arena_state.allocator();

    var bundle: production.Bundle = .empty;
    var walker = try dist.walk(bundle_allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.eql(u8, entry.path, ".norsa-base")) continue;

        const asset_body = try dist.readFileAlloc(io, entry.path, bundle_allocator, .limited(64 * 1024 * 1024));
        const asset_type = production.contentType(entry.path);
        var asset = production.Asset{
            .body = asset_body,
            .content_type = if (std.mem.eql(u8, asset_type, "text/html; charset=utf-8") and
                std.mem.indexOfScalar(u8, asset_body, '<') == null)
                "text/plain; charset=utf-8"
            else
                asset_type,
            .cache_control = if (std.mem.endsWith(u8, entry.basename, ".html"))
                "no-cache"
            else if (std.mem.startsWith(u8, entry.basename, "_norsa.") and std.mem.endsWith(u8, entry.basename, ".js"))
                "public, max-age=31536000, immutable"
            else
                "public, max-age=86400",
            .status = if (std.mem.eql(u8, entry.path, "404.html")) .not_found else .ok,
        };
        asset.gzipped = production.gzipVariantAlloc(bundle_allocator, asset.body, asset.content_type);

        const url = try std.fmt.allocPrint(bundle_allocator, "/{s}", .{entry.path});
        try bundle.put(bundle_allocator, url, asset);

        if (std.mem.eql(u8, entry.basename, "index.html")) {
            const directory = std.fs.path.dirname(entry.path) orelse "";
            if (directory.len == 0) {
                try bundle.put(bundle_allocator, "/", asset);
            } else {
                const bare = try std.fmt.allocPrint(bundle_allocator, "/{s}", .{directory});
                try bundle.put(bundle_allocator, bare, asset);
                try bundle.put(bundle_allocator, try std.fmt.allocPrint(bundle_allocator, "{s}/", .{bare}), asset);
            }
        }
    }

    const not_found = bundle.get("/404.html") orelse production.Asset{
        .body = "<!DOCTYPE html><title>Not Found</title><h1>404</h1>",
        .content_type = "text/html; charset=utf-8",
        .cache_control = "no-cache",
        .status = .not_found,
    };

    const pt = bundle.get("/plaintext") orelse not_found;
    const ht = bundle.get("/html") orelse not_found;

    // Pre-build the full response header block for every asset, including the
    // three restored security headers, so serving a request only writes bytes.
    var headers: std.StringHashMapUnmanaged([]const u8) = .empty;
    var bit = bundle.iterator();
    while (bit.next()) |entry| {
        const asset = entry.value_ptr.*;
        const block = try std.fmt.allocPrint(allocator, "HTTP/1.1 {d} \r\ncontent-type: {s}\r\ncache-control: {s}\r\nx-content-type-options: nosniff\r\nx-frame-options: DENY\r\nreferrer-policy: no-referrer\r\nContent-Length: {d}\r\n\r\n", .{ @intFromEnum(asset.status), asset.content_type, asset.cache_control, asset.body.len });
        try headers.put(allocator, entry.key_ptr.*, block);
    }
    if (!headers.contains("/404.html")) {
        const block = try std.fmt.allocPrint(allocator, "HTTP/1.1 {d} \r\ncontent-type: {s}\r\ncache-control: {s}\r\nx-content-type-options: nosniff\r\nx-frame-options: DENY\r\nreferrer-policy: no-referrer\r\nContent-Length: {d}\r\n\r\n", .{ @intFromEnum(not_found.status), not_found.content_type, not_found.cache_control, not_found.body.len });
        try headers.put(allocator, "/404.html", block);
    }

    const ctx = try allocator.create(Context);
    ctx.* = .{
        .io = io,
        .allocator = allocator,
        .bundle = &bundle,
        .not_found = not_found,
        .plaintext = pt,
        .html = ht,
        .headers = headers,
    };

    // Build httpz config.
    var config: httpz.Config = .{};
    // Tune for throughput: more worker threads parse requests in parallel.
    config.workers.count = 4;
    config.thread_pool.count = 32;
    config.thread_pool.buffer_size = 8192;
    config.request.buffer_size = 4096;
    if (std.mem.eql(u8, host, "localhost")) {
        config.address = httpz.Config.Address.localhost(port);
    } else if (std.mem.eql(u8, host, "0.0.0.0")) {
        config.address = httpz.Config.Address.all(port);
    } else {
        config.address = .{ .ip = std.Io.net.IpAddress.parse(host, port) catch .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } } };
    }

    var server = try httpz.Server(*Context).init(io, allocator, config, ctx);
    defer server.deinit();

    // Handle every request directly in Context.handle, bypassing httpz's
    // router and executor for the lowest per-request overhead.

    // Refuse to share a port with a server that is already running. httpz
    // may set SO_REUSEPORT, so without this check a second server could bind
    // and silently split traffic.
    if (port_owner.find(io, allocator, port) catch null) |_| {
        return error.AddressInUse;
    }

    std.debug.print("Norsa production (httpz): serving at http://{s}:{d}/\n", .{ host, port });
    server.listen() catch |err| {
        if (err == error.AddressInUse) return error.AddressInUse;
        // A listener may have appeared between the check and bind.
        if (port_owner.find(io, allocator, port) catch null) |_| return error.AddressInUse;
        return err;
    };
}

const Context = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    bundle: *const production.Bundle,
    not_found: production.Asset,
    plaintext: production.Asset,
    html: production.Asset,
    headers: std.StringHashMapUnmanaged([]const u8),

    pub fn handle(self: *Context, req: *httpz.Request, res: *httpz.Response) void {
        const target = req.url.raw;
        const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
        const path = target[0..path_end];

        const a = if (std.mem.eql(u8, path, "/plaintext"))
            self.plaintext
        else if (std.mem.eql(u8, path, "/html"))
            self.html
        else if (self.bundle.get(path)) |v|
            v
        else
            self.not_found;

        const header_key = if (self.bundle.contains(path)) path else "/404.html";
        const block = self.headers.get(header_key) orelse self.headers.get("/404.html") orelse return;

        var vec = [2]posix.iovec_const{
            .{ .base = block.ptr, .len = block.len },
            .{ .base = a.body.ptr, .len = a.body.len },
        };
        res.conn.writeAllIOVec(&vec) catch {};
        res.written = true;
    }
};




