//! Minimal production-only server written by `ns build --binary`.
//!
//! This root has no CLI, no dev server, and no template toolchain: it loads the
//! already-built `dist/` bundle and answers it from memory. It is compiled by
//! the framework itself, embedded in `ns`, and copied out by `ns build
//! --binary`, so a project never needs the Zig toolchain to produce or run its
//! standalone server.
//!
//! It reads the project's `.env` the same way `ns serve` does (an exported
//! variable wins), so a copied binary reuses the database and query settings
//! instead of starting with the framework defaults.

const std = @import("std");
const db = @import("db.zig");
const port_owner = @import("port.zig");
const production = @import("production.zig");
const production_httpz = @import("production_httpz.zig");
const api = @import("api.zig");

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

/// `true` for the usual ways of writing "on" (`1`, `true`, `yes`, `on`).
fn truthy(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n\"'");
    const on = [_][]const u8{ "1", "true", "yes", "on" };
    for (on) |spelling| {
        if (std.ascii.eqlIgnoreCase(trimmed, spelling)) return true;
    }
    return false;
}

fn parsePort(value: []const u8) ?u16 {
    const parsed = std.fmt.parseInt(u16, std.mem.trim(u8, value, " \t\r"), 10) catch return null;
    if (parsed == 0) return null;
    return parsed;
}

fn parseSslMode(value: []const u8) db.SslMode {
    if (std.ascii.eqlIgnoreCase(value, "disable")) return .disable;
    if (std.ascii.eqlIgnoreCase(value, "verify-full")) return .verify_full;
    return .require;
}

fn looksLikeSqliteFile(value: []const u8) bool {
    const suffixes = [_][]const u8{ ".db", ".sqlite", ".sqlite3" };
    for (suffixes) |suffix| {
        if (std.ascii.endsWithIgnoreCase(value, suffix)) return true;
    }
    return false;
}

/// The project's value for `key`: an exported variable first, then `.env` in
/// the working directory. The returned slice lives for the whole process.
fn projectValue(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator, key: []const u8) !?[]const u8 {
    if (init.environ_map.get(key)) |raw| {
        const value = std.mem.trim(u8, raw, " \t");
        if (value.len > 0) return value;
    }
    const cwd = std.Io.Dir.cwd();
    const contents = cwd.readFileAlloc(io, ".env", allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(contents);

    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        const equals = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const name = std.mem.trim(u8, trimmed[0..equals], " \t");
        if (!std.mem.eql(u8, name, key)) continue;
        const value = std.mem.trim(u8, trimmed[equals + 1 ..], " \t\r\"'");
        if (value.len == 0) return null;
        return try allocator.dupe(u8, value);
    }
    return null;
}

/// Points the process at the project's database, the same way `ns serve` does.
/// With no `DB_*` setting at all the server keeps the framework defaults.
fn applyDatabase(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) !void {
    const engine_value = (try projectValue(init, io, allocator, "DB_ENGINE")) orelse
        try projectValue(init, io, allocator, "DB_CONNECTION");
    const host = try projectValue(init, io, allocator, "DB_HOST");
    const port_value = try projectValue(init, io, allocator, "DB_PORT");
    const database = try projectValue(init, io, allocator, "DB_DATABASE");
    const user = try projectValue(init, io, allocator, "DB_USERNAME");
    const password = try projectValue(init, io, allocator, "DB_PASSWORD");
    if (engine_value == null and host == null and port_value == null and database == null and user == null and password == null) return;
    api.setSigningSecret(try projectValue(init, io, allocator, "NORSA_SIGNING_SECRET"));

    const sqlite = if (engine_value) |value|
        std.ascii.eqlIgnoreCase(value, "sqlite") or std.ascii.eqlIgnoreCase(value, "sqlite3")
    else if (database) |value|
        looksLikeSqliteFile(value)
    else
        false;

    if (sqlite) {
        if (try projectValue(init, io, allocator, "NORSA_SQLITE_TIMING")) |timing| {
            db.setSqliteTimingEnabled(!(timing.len == 1 and timing[0] == '0'));
        }
        try db.initSqlite(io, database orelse "db/app.db", true);
        return;
    }

    const port = if (port_value) |value| (parsePort(value) orelse 5432) else 5432;
    if (try projectValue(init, io, allocator, "DB_POOL")) |pool_value| {
        db.setPoolMax(io, std.math.clamp(std.fmt.parseInt(usize, pool_value, 10) catch 8, 1, 64));
    }
    try db.initAddress(
        host orelse "127.0.0.1",
        port,
        database orelse "myapp",
        user orelse "postgres",
        password orelse "",
        if (try projectValue(init, io, allocator, "DB_SSLMODE")) |value| parseSslMode(value) else .require,
        try projectValue(init, io, allocator, "DB_SSLROOTCERT"),
    );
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
    if (try projectValue(init, io, allocator, "HOST")) |value| host = value;

    var port: u16 = 8080;
    if (try projectValue(init, io, allocator, "PORT")) |value| {
        if (parsePort(value)) |parsed| port = parsed;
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

    try applyDatabase(init, io, allocator);

    const allow_anonymous = if (try projectValue(init, io, allocator, "QUERY_ALLOW_ANONYMOUS")) |value| truthy(value) else false;
    const trust_proxy = if (try projectValue(init, io, allocator, "TRUST_PROXY_PROTO")) |value| truthy(value) else false;

    std.debug.print("Norsa production server — http://{s}:{d}\n", .{ host, port });
    production_httpz.serve(io, allocator, host, port, .{
        .dynamic = true,
        .allow_anonymous_queries = allow_anonymous,
        .trust_proxy_proto = trust_proxy,
    }) catch |err| switch (err) {
        error.AddressInUse => {
            if (port_owner.find(io, allocator, port) catch null) |conflict| {
                std.debug.print(
                    "\x1b[33mPort {d} is already in use by {s}.\x1b[0m\nStop that process, or run with --port <another-port> to continue.\n",
                    .{ port, conflict.owner },
                );
                conflict.deinit();
            } else {
                std.debug.print("\x1b[33mPort {d} is already in use. Run with --port <another-port> to continue.\x1b[0m\n", .{port});
            }
            std.process.exit(1);
        },
        else => return err,
    };
}
