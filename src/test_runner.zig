//! `ns test`: runs a project's HTTP tests against its own server.
//!
//! Test files live under `test/` (or `tests/`) with the `.test` extension:
//!
//!     # comments start with #
//!     GET /products
//!       expect 200
//!       expect body contains "Checkout"
//!
//!     POST /auth?/signin
//!       body email=tester@localhost&password=secret
//!       expect 303
//!
//! `ns test` starts `ns serve` on a free port (the project must be built
//! first), waits for it, runs every request in file order, and stops the
//! server. Directives: `expect <status>`, `expect body contains <text>`,
//! `body <payload>`, `header <name>: <value>`.
//!
//! It uses the project's own database and settings, so tests see the same
//! data the app does. Point DB_DATABASE at a copy if a run must not touch it.

const std = @import("std");
const port_owner = @import("port.zig");

pub const Options = struct {
    /// The path this process was started as, used to spawn `ns serve`.
    argv0: []const u8,
    /// Explicit test files or directories; the default is `test` + `tests`.
    paths: []const []const u8 = &.{},
};

const Directive = union(enum) {
    expect_status: u16,
    expect_body_contains: []const u8,
    body: []const u8,
    header: struct { name: []const u8, value: []const u8 },
};

const Request = struct {
    method: std.http.Method,
    target: []const u8,
    directives: std.ArrayListUnmanaged(Directive) = .empty,
};

const TestFile = struct {
    requests: std.ArrayListUnmanaged(Request) = .empty,

    fn deinit(self: *TestFile, allocator: std.mem.Allocator) void {
        for (self.requests.items) |*request| request.directives.deinit(allocator);
        self.requests.deinit(allocator);
    }
};

fn methodFrom(text: []const u8) ?std.http.Method {
    if (std.mem.eql(u8, text, "GET")) return .GET;
    if (std.mem.eql(u8, text, "POST")) return .POST;
    if (std.mem.eql(u8, text, "PUT")) return .PUT;
    if (std.mem.eql(u8, text, "PATCH")) return .PATCH;
    if (std.mem.eql(u8, text, "DELETE")) return .DELETE;
    if (std.mem.eql(u8, text, "HEAD")) return .HEAD;
    return null;
}

fn unquote(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') return trimmed[1 .. trimmed.len - 1];
    return trimmed;
}

/// Parses one `.test` file. Slices point into `source`.
pub fn parse(allocator: std.mem.Allocator, source: []const u8) !TestFile {
    var file = TestFile{};
    errdefer file.deinit(allocator);
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        // A request line starts with an HTTP method at column 0.
        if (line.len > 0 and line[0] != ' ' and line[0] != '\t') {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            const method_text = words.next() orelse continue;
            const target = words.next() orelse continue;
            const method = methodFrom(method_text) orelse return error.UnknownMethod;
            try file.requests.append(allocator, .{ .method = method, .target = target });
            continue;
        }

        if (file.requests.items.len == 0) return error.DirectiveWithoutRequest;
        const request = &file.requests.items[file.requests.items.len - 1];
        if (std.mem.startsWith(u8, trimmed, "expect body contains")) {
            try request.directives.append(allocator, .{ .expect_body_contains = unquote(trimmed["expect body contains".len..]) });
        } else if (std.mem.startsWith(u8, trimmed, "expect ")) {
            const code = std.fmt.parseInt(u16, std.mem.trim(u8, trimmed["expect ".len..], " \t"), 10) catch return error.InvalidExpectation;
            try request.directives.append(allocator, .{ .expect_status = code });
        } else if (std.mem.startsWith(u8, trimmed, "body ")) {
            try request.directives.append(allocator, .{ .body = trimmed["body ".len..] });
        } else if (std.mem.startsWith(u8, trimmed, "header ")) {
            const value = trimmed["header ".len..];
            const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.InvalidHeader;
            try request.directives.append(allocator, .{ .header = .{
                .name = std.mem.trim(u8, value[0..colon], " \t"),
                .value = std.mem.trim(u8, value[colon + 1 ..], " \t"),
            } });
        } else {
            return error.UnknownDirective;
        }
    }
    return file;
}

const Failure = struct {
    method: std.http.Method,
    target: []const u8,
    message: []const u8,
    body: []const u8,
};

fn runRequest(
    client: *std.http.Client,
    allocator: std.mem.Allocator,
    base: []const u8,
    request: Request,
    failures: *std.ArrayListUnmanaged(Failure),
) !void {
    const url = try std.fmt.allocPrint(allocator, "{s}{s}", .{ base, request.target });
    defer allocator.free(url);

    var headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
    defer headers.deinit(allocator);
    var payload: []const u8 = "";
    var expected_status: ?u16 = null;
    var expected_body: ?[]const u8 = null;
    for (request.directives.items) |directive| switch (directive) {
        .expect_status => |code| expected_status = code,
        .expect_body_contains => |text| expected_body = text,
        .body => |text| payload = text,
        .header => |header| try headers.append(allocator, .{ .name = header.name, .value = header.value }),
    };

    var response: std.Io.Writer.Allocating = .init(allocator);
    defer response.deinit();
    const result = client.fetch(.{
        .location = .{ .url = url },
        .method = request.method,
        .payload = if (payload.len > 0) payload else null,
        .response_writer = &response.writer,
        .extra_headers = headers.items,
        .redirect_behavior = .not_allowed,
    }) catch |err| {
        try failures.append(allocator, .{ .method = request.method, .target = request.target, .message = @errorName(err), .body = "" });
        return;
    };
    const body = response.written();
    if (expected_status) |code| {
        if (@intFromEnum(result.status) != code) {
            const message = try std.fmt.allocPrint(allocator, "expected status {d}, got {d}", .{ code, @intFromEnum(result.status) });
            try failures.append(allocator, .{ .method = request.method, .target = request.target, .message = message, .body = try allocator.dupe(u8, body) });
            return;
        }
    }
    if (expected_body) |text| {
        if (std.mem.indexOf(u8, body, text) == null) {
            const message = try std.fmt.allocPrint(allocator, "body does not contain \"{s}\"", .{text});
            try failures.append(allocator, .{ .method = request.method, .target = request.target, .message = message, .body = try allocator.dupe(u8, body) });
        }
    }
}

fn exeExists(io: std.Io, path: []const u8) bool {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    file.close(io);
    return true;
}

fn resolveExe(init: std.process.Init, allocator: std.mem.Allocator, argv0: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, argv0, '/') != null) return allocator.dupe(u8, argv0);
    if (init.environ_map.get("PATH")) |path| {
        var dirs = std.mem.splitScalar(u8, path, ':');
        while (dirs.next()) |dir| {
            const candidate = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, argv0 });
            if (exeExists(init.io, candidate)) return candidate;
            allocator.free(candidate);
        }
    }
    return allocator.dupe(u8, argv0);
}

/// A port nothing is listening on right now (checked through /proc when
/// available).
fn freePort(io: std.Io, allocator: std.mem.Allocator) !u16 {
    var random: [2]u8 = undefined;
    io.random(&random);
    var candidate: u16 = 20000 + (@as(u16, random[0]) << 8 | random[1]) % 40000;
    var tries: usize = 0;
    while (tries < 64) : (tries += 1) {
        if (port_owner.find(io, allocator, candidate) catch null) |conflict| {
            conflict.deinit();
            candidate = if (candidate >= 59000) 20000 else candidate + 97;
            continue;
        }
        return candidate;
    }
    return candidate;
}

fn waitReady(io: std.Io, port: u16) bool {
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        const address = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch return false;
        const stream = address.connect(io, .{ .mode = .stream }) catch {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
            continue;
        };
        stream.close(io);
        return true;
    }
    return false;
}

fn collectTests(io: std.Io, allocator: std.mem.Allocator, root: []const u8, out: *std.ArrayListUnmanaged([]const u8)) !void {
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".test")) continue;
        try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, entry.path }));
    }
}

pub fn run(init: std.process.Init, options: Options) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;

    if (!exeExists(io, "dist")) {
        // A directory, not a file: check it another way.
    }
    {
        var dist = std.Io.Dir.cwd().openDir(io, "dist", .{}) catch {
            std.debug.print("No dist/ bundle found. Run \x1b[36mns build\x1b[0m first.\n", .{});
            std.process.exit(2);
        };
        dist.close(io);
    }

    var files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (files.items) |path| allocator.free(path);
        files.deinit(allocator);
    }
    if (options.paths.len > 0) {
        for (options.paths) |path| {
            if (std.mem.endsWith(u8, path, ".test")) {
                try files.append(allocator, try allocator.dupe(u8, path));
            } else {
                try collectTests(io, allocator, path, &files);
            }
        }
    } else {
        try collectTests(io, allocator, "test", &files);
        try collectTests(io, allocator, "tests", &files);
    }
    if (files.items.len == 0) {
        std.debug.print("No .test files found in test/ or tests/.\n", .{});
        std.process.exit(2);
    }

    const exe = try resolveExe(init, allocator, options.argv0);
    defer allocator.free(exe);
    const port = try freePort(io, allocator);
    const port_text = try std.fmt.allocPrint(allocator, "{d}", .{port});
    defer allocator.free(port_text);

    std.debug.print("Starting ns serve on port {d}…\n", .{port});
    var child = std.process.spawn(io, .{
        .argv = &.{ exe, "serve", "--port", port_text },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| {
        std.debug.print("Could not start ns serve: {}\n", .{err});
        std.process.exit(2);
    };
    defer child.kill(io);

    if (!waitReady(io, port)) {
        std.debug.print("ns serve did not answer on port {d}.\n", .{port});
        std.process.exit(2);
    }

    const base = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{port});
    defer allocator.free(base);

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var failed_files: usize = 0;
    for (files.items) |path| {
        const source = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch |err| {
            std.debug.print("\x1b[31m✗\x1b[0m {s}: {}\n", .{ path, err });
            failed_files += 1;
            continue;
        };
        defer allocator.free(source);
        var file = parse(allocator, source) catch |err| {
            std.debug.print("\x1b[31m✗\x1b[0m {s}: {}\n", .{ path, err });
            failed_files += 1;
            continue;
        };
        defer file.deinit(allocator);

        var failures: std.ArrayListUnmanaged(Failure) = .empty;
        defer {
            for (failures.items) |failure| {
                allocator.free(failure.message);
                allocator.free(failure.body);
            }
            failures.deinit(allocator);
        }
        for (file.requests.items) |request| {
            try runRequest(&client, allocator, base, request, &failures);
        }
        if (failures.items.len == 0) {
            std.debug.print("\x1b[32m✓\x1b[0m {s}\n", .{path});
        } else {
            failed_files += 1;
            std.debug.print("\x1b[31m✗\x1b[0m {s}\n", .{path});
            for (failures.items) |failure| {
                std.debug.print("    {s} {s}: {s}\n", .{ @tagName(failure.method), failure.target, failure.message });
                if (failure.body.len > 0) {
                    const preview = failure.body[0..@min(failure.body.len, 300)];
                    std.debug.print("      {s}\n", .{preview});
                }
            }
        }
    }

    if (failed_files > 0) {
        std.debug.print("\n\x1b[31m{d} test file(s) failed.\x1b[0m\n", .{failed_files});
        std.process.exit(1);
    }
    std.debug.print("\n\x1b[32mAll {d} test file(s) passed.\x1b[0m\n", .{files.items.len});
}

test "test files parse requests and directives" {
    const source =
        \\# a comment
        \\GET /products
        \\  expect 200
        \\  expect body contains "Checkout"
        \\
        \\POST /auth?/signin
        \\  body email=a@b&password=x
        \\  header accept: application/json
        \\  expect 303
    ;
    var file = try parse(std.testing.allocator, source);
    defer file.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), file.requests.items.len);
    try std.testing.expectEqual(std.http.Method.GET, file.requests.items[0].method);
    try std.testing.expectEqualStrings("/products", file.requests.items[0].target);
    try std.testing.expectEqual(@as(usize, 2), file.requests.items[0].directives.items.len);
    try std.testing.expectEqual(std.http.Method.POST, file.requests.items[1].method);
    try std.testing.expectEqual(@as(usize, 3), file.requests.items[1].directives.items.len);
}
