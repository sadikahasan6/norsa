//! Minimal production-only server written by `ns build --binary`.
//!
//! This root has no CLI, no dev server, and no template toolchain: it loads the
//! already-built `dist/` bundle and answers it from memory. It is compiled by
//! the framework itself, embedded in `ns`, and copied out by `ns build
//! --binary`, so a project never needs the Zig toolchain to produce or run its
//! standalone server.

const std = @import("std");
const production = @import("production.zig");

fn valueAfter(args: []const []const u8, index: *usize, flag: []const u8) ?[]const u8 {
    const name = args[index.*];
    if (std.mem.eql(u8, name, flag)) {
        if (index.* + 1 >= args.len) return null;
        index.* += 1;
        return args[index.*];
    }
    if (std.mem.startsWith(u8, name, flag) and name.len > flag.len and name[flag.len] == '=') {
        return name[flag.len + 1 ..];
    }
    return null;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;

    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args_it.deinit();
    _ = args_it.next();

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    while (args_it.next()) |arg| try args.append(allocator, arg);

    var host: []const u8 = "127.0.0.1";
    var port: u16 = 8080;
    if (init.environ_map.get("HOST")) |value| {
        if (value.len > 0) host = value;
    }
    if (init.environ_map.get("PORT")) |value| {
        if (value.len > 0) port = std.fmt.parseInt(u16, value, 10) catch 8080;
    }

    var i: usize = 0;
    while (i < args.items.len) : (i += 1) {
        if (valueAfter(args.items, &i, "--host")) |value| {
            host = value;
            continue;
        }
        if (valueAfter(args.items, &i, "--port")) |value| {
            port = std.fmt.parseInt(u16, value, 10) catch {
                std.debug.print("Invalid port: {s}\n", .{value});
                std.process.exit(2);
            };
            continue;
        }
        std.debug.print("Unknown option: {s}\n", .{args.items[i]});
        std.process.exit(2);
    }

    std.debug.print("Norsa production server — http://{s}:{d}\n", .{ host, port });
    try production.serve(io, allocator, host, port, .{ .dynamic = true });
}
