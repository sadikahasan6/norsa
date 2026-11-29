//! Native Zig baseline: std.http.Server, one detached thread per connection,
//! HTTP/1.1 keep-alive. No framework, no template engine, no runtime script
//! generation: the HTML fixtures are embedded in the binary at compile time.
const std = @import("std");

const index_html = @embedFile("fixtures/index.html");
const user_html = @embedFile("fixtures/user-123.html");

const Ctx = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
};

fn queryValue(target: []const u8, key: []const u8) ?[]const u8 {
    const question = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var parts = std.mem.splitScalar(u8, target[question + 1 ..], '&');
    while (parts.next()) |part| {
        const equals = std.mem.indexOfScalar(u8, part, '=') orelse continue;
        if (std.mem.eql(u8, part[0..equals], key)) return part[equals + 1 ..];
    }
    return null;
}

fn respond(ctx: *const Ctx, request: *std.http.Server.Request, body: []const u8,
           content_type: []const u8, cache_control: []const u8) !void {
    try request.respond(body, .{
        .extra_headers = &.{
            .{ .name = "content-type", .value = content_type },
            .{ .name = "cache-control", .value = cache_control },
            .{ .name = "x-content-type-options", .value = "nosniff" },
        },
    });
    _ = ctx;
}

fn handle(ctx: *const Ctx, request: *std.http.Server.Request) !void {
    const target = request.head.target;
    const end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    const path = target[0..end];

    if (std.mem.eql(u8, path, "/")) {
        return respond(ctx, request, index_html, "text/html; charset=utf-8", "no-cache");
    }
    if (std.mem.startsWith(u8, path, "/user/")) {
        const id = path["/user/".len..];
        if (id.len == 0 or std.mem.indexOfScalar(u8, id, '/') != null) {
            return respond(ctx, request, "Not Found\n", "text/plain; charset=utf-8", "no-store");
        }
        // The fixture was captured for user 123; substitute the path parameter
        // everywhere it appears so any id renders the equivalent document.
        const body = try std.mem.replaceOwned(u8, ctx.allocator, user_html, "123", id);
        defer ctx.allocator.free(body);
        return respond(ctx, request, body, "text/html; charset=utf-8", "no-store");
    }
    if (std.mem.eql(u8, path, "/query")) {
        const raw = queryValue(target, "n") orelse "0";
        const n = std.fmt.parseInt(i64, raw, 10) catch 0;
        const body = try std.fmt.allocPrint(ctx.allocator, "{{\"n\":{d},\"value\":{d}}}", .{ n, n * n });
        defer ctx.allocator.free(body);
        // Norsa serves extensionless public/ files as application/octet-stream;
        // keep this header identical across all five stacks.
        return respond(ctx, request, body, "application/octet-stream", "public, max-age=86400");
    }
    try request.respond("Not Found\n", .{
        .status = .not_found,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

fn serveConnection(ctx: *const Ctx, stream: std.Io.net.Stream) void {
    defer stream.close(ctx.io);
    var reader_buf: [8192]u8 = undefined;
    var writer_buf: [64 * 1024]u8 = undefined;
    var reader_impl = stream.reader(ctx.io, &reader_buf);
    var writer_impl = stream.writer(ctx.io, &writer_buf);
    var http_server = std.http.Server.init(&reader_impl.interface, &writer_impl.interface);
    while (true) {
        var request = http_server.receiveHead() catch |err| {
            if (err == error.HttpConnectionClosing) return;
            return;
        };
        const persistent = request.head.keep_alive;
        handle(ctx, &request) catch return;
        if (!persistent) return;
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;
    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args_it.deinit();
    _ = args_it.next();

    var port: u16 = 9104;
    while (args_it.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--port=")) {
            port = std.fmt.parseInt(u16, arg["--port=".len..], 10) catch return error.InvalidPort;
        } else if (std.mem.eql(u8, arg, "--port")) {
            const value = args_it.next() orelse return error.InvalidPort;
            port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidPort;
        }
    }

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    std.debug.print("native zig server — http://127.0.0.1:{d}\n", .{port});

    const ctx = Ctx{ .io = io, .allocator = allocator };
    while (true) {
        const stream = server.accept(io) catch continue;
        const thread = std.Thread.spawn(.{}, serveConnection, .{ &ctx, stream }) catch {
            serveConnection(&ctx, stream);
            continue;
        };
        thread.detach();
    }
}
