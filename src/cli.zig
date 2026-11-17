//! Command-line entry point for Norsa.
//!
//! This module parses user commands, handles `ns dev`, `ns init`, and `ns
//! version`, resolves configuration such as `PORT`, and starts the local
//! development server used to serve `.nsn` pages and static assets.

const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const router = @import("router.zig");
const styles = @import("styles.zig");
const port_owner = @import("port.zig");

const default_port: u16 = 8080;

const CliMode = enum {
    welcome,
    help,
    version,
    dev_help,
    dev,
    init_help,
    init,
};

pub fn cliMode(args: []const []const u8) CliMode {
    if (args.len <= 1) return .welcome;
    if (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) return .help;
    if (std.mem.eql(u8, args[1], "version")) return .version;

    if (std.mem.eql(u8, args[1], "dev")) {
        if (args.len > 2 and (std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h"))) return .dev_help;
        return .dev;
    }
    if (std.mem.eql(u8, args[1], "init")) {
        if (args.len > 2 and (std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h"))) return .init_help;
        return .init;
    }
    return .help;
}

fn parsePort(value: []const u8) !u16 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n\"'");
    if (trimmed.len == 0 or trimmed.len > 5) return error.InvalidPort;

    var port: u16 = 0;
    for (trimmed) |byte| {
        if (byte < '0' or byte > '9') return error.InvalidPort;
        const digit: u16 = @as(u16, byte - '0');
        const next = port * 10 + digit;
        if (next > 65535) return error.InvalidPort;
        port = next;
    }

    if (port == 0) return error.InvalidPort;
    return port;
}

fn parseDevPortArgs(args: []const []const u8) !?u16 {
    var selected_port: ?u16 = null;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const argument = args[index];
        var value: []const u8 = undefined;
        if (std.mem.eql(u8, argument, "--port") or std.mem.eql(u8, argument, "-p")) {
            index += 1;
            if (index >= args.len) return error.MissingPort;
            value = args[index];
        } else if (std.mem.startsWith(u8, argument, "--port=")) {
            value = argument["--port=".len..];
        } else {
            return error.UnknownDevOption;
        }

        if (selected_port != null) return error.DuplicatePortOption;
        selected_port = try parsePort(value);
    }
    return selected_port;
}

fn readEnvFilePort(io: std.Io, allocator: std.mem.Allocator) !?u16 {
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    var directory: []const u8 = cwd;
    const env_paths = [_][]const u8{ "asset/.env", ".env" };
    while (true) {
        for (env_paths) |env_path| {
            if (try readEnvPathPort(io, allocator, directory, env_path)) |port| return port;
        }
        directory = std.fs.path.dirname(directory) orelse return null;
    }
}

fn readEnvPathPort(io: std.Io, allocator: std.mem.Allocator, directory: []const u8, path: []const u8) !?u16 {
    var dir = try std.Io.Dir.openDirAbsolute(io, directory, .{});
    defer dir.close(io);
    const contents = dir.readFileAlloc(io, path, allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(contents);

    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        var parts = std.mem.splitScalar(u8, trimmed, '=');
        const key = std.mem.trim(u8, parts.next() orelse continue, " \t");
        if (!std.mem.eql(u8, key, "PORT")) continue;
        const raw_value = parts.next() orelse return null;
        return @as(?u16, try parsePort(std.mem.trim(u8, raw_value, " \t\r\"'")));
    }
    return null;
}

fn resolvePort(init: std.process.Init, io: std.Io, cli_port: ?u16) !u16 {
    if (cli_port) |port| return port;

    if (init.minimal.environ.getPosix("PORT")) |raw| {
        return parsePort(raw);
    }

    if (try readEnvFilePort(io, std.heap.page_allocator)) |value| {
        return value;
    }

    return default_port;
}

fn printWelcome() !void {
    std.debug.print("Welcome to \x1b[32mNorsa CLI\x1b[0m v{s}\nRun ns --help for help\n", .{build_options.version});
}

fn printHelp() !void {
    std.debug.print(
        "\x1b[32mNorsa\x1b[0m v{s} is a framework for building web applications.\n" ++
            "Usage: ns <command> [flags]\n" ++
            "\x1b[34mCommands:\x1b[0m\n" ++
            "  dev           Start the development server\n" ++
            "  init          Create a project in the current directory\n" ++
            "  version       Show the Norsa version\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  --help, -h    Show help for ns or a command\n",
        .{build_options.version},
    );
}

fn printDevHelp() !void {
    std.debug.print(
        "\x1b[32mStart the Norsa development server.\x1b[0m\n" ++
            "Usage: ns dev [--port <port>]\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  -p, --port    Port to listen on (overrides PORT in .env or the environment)\n" ++
            "  --help, -h    Show help for the dev command\n",
        .{},
    );
}

fn printInitHelp() !void {
    std.debug.print(
        "\x1b[32mCreate a Norsa project in the current directory.\x1b[0m\n" ++
            "Usage: ns init [flags]\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  --help, -h    Show help for the init command\n",
        .{},
    );
}

pub fn run(init: std.process.Init) !void {
    var args_it = std.process.Args.Iterator.init(init.minimal.args);
    defer args_it.deinit();

    _ = args_it.next();
    const first_arg = args_it.next() orelse return printWelcome();

    if (std.mem.eql(u8, first_arg, "--help") or std.mem.eql(u8, first_arg, "-h")) return printHelp();
    if (std.mem.eql(u8, first_arg, "version")) {
        std.debug.print("Norsa v{s}\n", .{build_options.version});
        return;
    }
    if (std.mem.eql(u8, first_arg, "dev")) {
        var dev_args: std.ArrayList([]const u8) = .empty;
        defer dev_args.deinit(std.heap.page_allocator);
        while (args_it.next()) |argument| {
            try dev_args.append(std.heap.page_allocator, argument);
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printDevHelp();
        }
        const cli_port = parseDevPortArgs(dev_args.items) catch |err| {
            switch (err) {
                error.MissingPort => std.debug.print("Missing port value. Usage: ns dev [--port <port>]\n", .{}),
                error.InvalidPort => std.debug.print("Invalid port. Use a number from 1 to 65535.\n", .{}),
                error.DuplicatePortOption => std.debug.print("Specify the port only once.\n", .{}),
                else => std.debug.print("Unknown dev option. Usage: ns dev [--port <port>]\n", .{}),
            }
            std.process.exit(2);
        };
        return dev(init, cli_port);
    }
    if (std.mem.eql(u8, first_arg, "init")) {
        const next_arg = args_it.next();
        if (next_arg) |flag| {
            if (std.mem.eql(u8, flag, "--help") or std.mem.eql(u8, flag, "-h")) return printInitHelp();
        }
        return initializeProject(init);
    }
    return printHelp();
}

fn initializeProject(init: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(init.io, "src/pages");
    try cwd.createDirPath(init.io, "public");

    const env_created = createTemplateFile(init.io, ".env", "PORT=8080\n") catch |err| return err;
    const favicon_created = createTemplateFile(init.io, "public/favicon.svg", build_options.favicon) catch |err| return err;
    const index_created = createTemplateFile(init.io, "src/index.html", "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n    <meta charset=\"UTF-8\">\n    <meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\">\n</head>\n<body>\n    <Norsa />\n</body>\n</html>\n") catch |err| return err;
    const stylesheet_created = createTemplateFile(init.io, "src/layout.css", "@import \"norsa-tw\";\n") catch |err| return err;
    const tw_editor_created = createTemplateFile(init.io, "src/norsa-tw.css", "/* Editor-only helper: lets Tailwind CSS IntelliSense resolve the\n   `@import \"norsa-tw\";` directive in src/layout.css, so utility completions\n   and hovers work in .nsn files. Not built and not served: Norsa's build\n   reads src/layout.css alone, and the server serves public/ and /_norsa.css. */\n@import \"tailwindcss\";\n") catch |err| return err;
    const layout_created = createTemplateFile(init.io, "src/pages/layout.nsn", "<norsa:head>\n    <title>Norsa</title>\n    <link rel=\"icon\" type=\"image/svg+xml\" href=\"/favicon.svg\">\n</norsa:head>\n\n<main>\n    <slot />\n</main>\n") catch |err| return err;
    const page_created = createTemplateFile(init.io, "src/pages/page.nsn", "<h1>Welcome to Norsa</h1>\n") catch |err| return err;
    const error_created = createTemplateFile(init.io, "src/pages/error.nsn", "<norsa:head>\n    <title>Error {page.status}</title>\n</norsa:head>\n\n<h1>{page.status}</h1>\n<p>{page.error.message}</p>\n<a href=\"/\">Back to home</a>\n") catch |err| return err;

    std.debug.print("Norsa v{s} Project initialized: \n{s}.env\n{s}public/favicon.svg\n{s}src/index.html\n{s}src/layout.css\n{s}src/norsa-tw.css\n{s}src/pages/layout.nsn\n{s}src/pages/page.nsn\n{s}src/pages/error.nsn\n", .{
        build_options.version,
        if (env_created) "created " else "kept existing ",
        if (favicon_created) "created " else "kept existing ",
        if (index_created) "created " else "kept existing ",
        if (stylesheet_created) "created " else "kept existing ",
        if (tw_editor_created) "created " else "kept existing ",
        if (layout_created) "created " else "kept existing ",
        if (page_created) "created " else "kept existing ",
        if (error_created) "created " else "kept existing ",
    });
}

fn createTemplateFile(io: Io, path: []const u8, contents: []const u8) !bool {
    var file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |err| {
        if (err == error.PathAlreadyExists) return false;
        return err;
    };
    defer file.close(io);
    try file.writeStreamingAll(io, contents);
    return true;
}

/// Names the process holding `port` (when it can be read) and stops the CLI.
fn reportPortInUse(port: u16, conflict: ?port_owner.Conflict) noreturn {
    if (conflict) |found| {
        std.debug.print(
            "\x1b[33mPort {d} is already in use by {s}.\x1b[0m\n" ++
                "Stop that process, or change PORT in .env / export PORT=<another-port> to continue.\n",
            .{ port, found.owner },
        );
        found.deinit();
    } else {
        std.debug.print(
            "\x1b[33mPort {d} is already in use. Change PORT in .env or export PORT=<another-port> to continue.\x1b[0m\n",
            .{port},
        );
    }
    std.process.exit(1);
}

fn dev(init: std.process.Init, cli_port: ?u16) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    const port = try resolvePort(init, io, cli_port);

    const address = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch |err| {
        std.debug.print("\x1b[31mInvalid PORT value: {}. Set PORT in .env or export PORT=<port> to a valid port between 1 and 65535.\x1b[0m\n", .{err});
        return err;
    };

    // Refuse to share a port with a server that is already running. This check
    // is what identifies a duplicate: `reuse_address` also sets SO_REUSEPORT,
    // so without it a second `ns dev` would bind successfully and both servers
    // would silently split the traffic.
    if (try port_owner.find(io, allocator, port)) |conflict| {
        reportPortInUse(port, conflict);
    }

    // reuse_address lets the socket bind while the connections of a server that
    // was just stopped with Ctrl+C are still in TIME_WAIT, so restarting right
    // away works instead of failing for half a minute.
    var server = address.listen(io, .{ .reuse_address = true }) catch |err| {
        if (err == error.AddressInUse) {
            // A listener appeared between the check above and the bind (or /proc
            // could not be read): look once more to name the process.
            reportPortInUse(port, port_owner.find(io, allocator, port) catch null);
        }
        return err;
    };
    defer server.deinit(io);

    std.debug.print("Welcome to \x1b[32mNorsa CLI\x1b[0m 🌿️\n\x1b[33mVersion: {s}\x1b[0m\n\x1b[34mCLI Environment:\x1b[0m\x1b[35m Development \x1b[0m\n\nServer running at http://127.0.0.1:{d}/\n", .{ build_options.version, port });

    while (true) {
        const stream = try server.accept(io);
        handleConnection(io, stream) catch |err| {
            std.debug.print("\x1b[31mconnection error: {}\x1b[0m\n", .{err});
        };
    }
}

fn handleConnection(io: std.Io, stream: std.Io.net.Stream) !void {
    defer stream.close(io);

    var reader_buf: [4096]u8 = undefined;
    var writer_buf: [4096]u8 = undefined;
    var reader_impl = stream.reader(io, &reader_buf);
    var writer_impl = stream.writer(io, &writer_buf);

    var http_server = std.http.Server.init(
        &reader_impl.interface,
        &writer_impl.interface,
    );

    var request = try http_server.receiveHead();
    std.debug.print("Received request: {s} {s}\n", .{ @tagName(request.head.method), request.head.target });

    const allocator = std.heap.page_allocator;
    if (router.isReloadRequest(request.head.target)) {
        if (try router.fingerprint(io, allocator, request.head.target)) |hash| {
            var hash_buf: [16]u8 = undefined;
            const hash_text = try std.fmt.bufPrint(&hash_buf, "{x}", .{hash});
            try request.respond(hash_text, .{
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
                    .{ .name = "cache-control", .value = "no-store" },
                },
            });
        } else {
            try request.respond("Not Found\n", .{ .status = .not_found });
        }
        return;
    }

    if (try router.readPublicAsset(io, allocator, request.head.target)) |asset| {
        defer allocator.free(asset);
        try request.respond(asset, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = router.publicAssetContentType(request.head.target) },
                .{ .name = "cache-control", .value = "no-cache" },
            },
        });
        return;
    }

    if (styles.isStylesheetRequest(request.head.target)) {
        const css = try styles.generate(io, allocator);
        defer allocator.free(css);
        try request.respond(css, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/css; charset=utf-8" },
                .{ .name = "cache-control", .value = "no-store" },
            },
        });
        return;
    }

    const page = try router.resolve(io, allocator, request.head.target);
    if (page) |resolved| {
        defer allocator.free(resolved.body);
        const reload_script = "<script>(()=>{let known;async function check(){try{const response=await fetch(location.pathname+'?__norsa_reload=1',{cache:'no-store'});if(response.ok){const next=await response.text();if(known!==undefined&&next!==known){location.reload();return}known=next}}catch{}setTimeout(check,700)}check()})();</script>";
        const response_body = try std.fmt.allocPrint(allocator, "{s}{s}", .{ resolved.body, reload_script });
        defer allocator.free(response_body);
        try request.respond(response_body, .{
            .status = resolved.status,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/html; charset=utf-8" },
                .{ .name = "cache-control", .value = "no-store" },
            },
        });
    } else {
        try request.respond("Not Found\n", .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
        });
    }
}

test "default command shows welcome" {
    try std.testing.expect(cliMode(&[_][]const u8{"ns"}) == .welcome);
}

test "dev command enables server" {
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "dev" }) == .dev);
}

test "dev help is scoped to the dev command" {
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "dev", "--help" }) == .dev_help);
}

test "init command and help are recognized" {
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "init" }) == .init);
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "init", "--help" }) == .init_help);
}

test "help command shows help" {
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "--help" }) == .help);
}

test "version command is recognized" {
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "version" }) == .version);
}

test "parse port accepts default values" {
    try std.testing.expect(try parsePort("8080") == 8080);
    try std.testing.expect(try parsePort("3000") == 3000);
}

test "parse port rejects invalid values" {
    try std.testing.expectError(error.InvalidPort, parsePort("0"));
    try std.testing.expectError(error.InvalidPort, parsePort("abc"));
}

test "dev port option accepts long, short and equals forms" {
    try std.testing.expectEqual(@as(?u16, 3000), try parseDevPortArgs(&.{ "--port", "3000" }));
    try std.testing.expectEqual(@as(?u16, 4000), try parseDevPortArgs(&.{ "-p", "4000" }));
    try std.testing.expectEqual(@as(?u16, 5000), try parseDevPortArgs(&.{"--port=5000"}));
    try std.testing.expectEqual(@as(?u16, null), try parseDevPortArgs(&.{}));
}

test "dev port option rejects missing, duplicate and unknown arguments" {
    try std.testing.expectError(error.MissingPort, parseDevPortArgs(&.{"--port"}));
    try std.testing.expectError(error.DuplicatePortOption, parseDevPortArgs(&.{ "--port", "3000", "-p", "4000" }));
    try std.testing.expectError(error.UnknownDevOption, parseDevPortArgs(&.{"--host"}));
    try std.testing.expectError(error.InvalidPort, parseDevPortArgs(&.{ "--port", "0" }));
}
