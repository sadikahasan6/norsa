//! WASI entry point for the Norsa renderer.
//!
//! The native `ns` binary owns the sockets and threads; neither exists in
//! WASI. What does fit in a WASM module is the part that turns a request path
//! into HTML, so this module is exactly that: it renders one page and writes
//! it, unchanged, to stdout.
//!
//! Protocol (`ns serve --wasm` is the caller):
//!
//!     <status code>\n
//!     <html body, may be empty>
//!
//! The status line is what lets a 401 or 404 travel with the page the project
//! renders for it. The working directory is the preopened project directory,
//! so `src/index.html`, `src/pages` and `src/layout.css` are read exactly as
//! the native server reads them — one renderer, two runtimes.

const std = @import("std");
const router = @import("router.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;

    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);
    // args[0] is the module name; the target is everything after it.
    const target = if (args.len > 1) args[1] else "/";

    const stdout = std.Io.File.stdout();

    const resolved = router.resolve(io, allocator, target, null) catch |err| {
        var message_buf: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&message_buf, "norsa-render: {s}: {}\n", .{ target, err }) catch "norsa-render: render failed\n";
        try std.Io.File.stderr().writeStreamingAll(io, message);
        std.process.exit(1);
    };

    if (resolved) |page| {
        defer allocator.free(page.body);
        var status_buf: [8]u8 = undefined;
        const status_line = try std.fmt.bufPrint(&status_buf, "{d}\n", .{@intFromEnum(page.status)});
        try stdout.writeStreamingAll(io, status_line);
        try stdout.writeStreamingAll(io, page.body);
        return;
    }

    // No src/index.html to compose the document with: still answer with a
    // status so the caller does not have to guess.
    try stdout.writeStreamingAll(io, "500\n");
    try std.Io.File.stderr().writeStreamingAll(io, "norsa-render: no document (missing src/index.html)\n");
}
