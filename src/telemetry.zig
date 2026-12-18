//! Request metrics and the `/metrics` endpoint.
//!
//! Off by default and zero-cost when off (a few atomics). `METRICS=1` turns
//! the endpoint on; `METRICS_TOKEN` requires `Authorization: Bearer <token>`;
//! `LOG_FORMAT=json` prints one JSON line per request. The payload is
//! aggregate only: counts, latency buckets and process numbers - never
//! bodies, SQL, addresses or user data.

const std = @import("std");

const bucket_bounds_ns = [_]u64{
    1_000_000,  2_500_000,   5_000_000,   10_000_000,    25_000_000,
    50_000_000, 100_000_000, 250_000_000, 1_000_000_000,
};
const bucket_labels = [_][]const u8{
    "0.001", "0.0025", "0.005", "0.01", "0.025", "0.05", "0.1", "0.25", "1.0",
};

var enabled: bool = false;
var token: ?[]const u8 = null;
var json_logs: bool = false;
var started_ms: i64 = 0;

var requests_total = std.atomic.Value(u64).init(0);
var errors_total = std.atomic.Value(u64).init(0);
var latency_sum_ns = std.atomic.Value(u64).init(0);
var buckets: [bucket_bounds_ns.len]std.atomic.Value(u64) = blk: {
    var list: [bucket_bounds_ns.len]std.atomic.Value(u64) = undefined;
    for (&list) |*bucket| bucket.* = std.atomic.Value(u64).init(0);
    break :blk list;
};

pub const Options = struct {
    enabled: bool = false,
    token: ?[]const u8 = null,
    json_logs: bool = false,
};

pub fn configure(options: Options, io: std.Io) void {
    enabled = options.enabled;
    token = options.token;
    json_logs = options.json_logs;
    started_ms = nowMs(io);
}

fn nowMs(io: std.Io) i64 {
    const now = std.Io.Clock.real.now(io);
    return @intCast(@divFloor(now.toNanoseconds(), std.time.ns_per_ms));
}

pub fn isEnabled() bool {
    return enabled;
}

pub fn logsJson() bool {
    return json_logs;
}

/// Counts one handled request and its latency.
pub fn recordRequest(duration_ns: u64, failed: bool) void {
    if (!enabled and !json_logs) return;
    _ = requests_total.fetchAdd(1, .monotonic);
    if (failed) _ = errors_total.fetchAdd(1, .monotonic);
    _ = latency_sum_ns.fetchAdd(duration_ns, .monotonic);
    for (bucket_bounds_ns, 0..) |bound, index| {
        if (duration_ns <= bound) {
            _ = buckets[index].fetchAdd(1, .monotonic);
            return;
        }
    }
}

/// One JSON access-log line, when `LOG_FORMAT=json`.
pub fn logRequest(method: []const u8, target: []const u8, duration_ns: u64, failed: bool) void {
    if (!json_logs) return;
    std.debug.print("{{\"level\":\"{s}\",\"method\":\"{s}\",\"path\":\"{s}\",\"duration_ms\":{d:.1}}}\n", .{
        if (failed) "error" else "info",
        method,
        target,
        @as(f64, @floatFromInt(duration_ns)) / 1_000_000.0,
    });
}

fn bearer(header: []const u8) ?[]const u8 {
    const prefix = "Bearer ";
    if (header.len < prefix.len) return null;
    if (!std.ascii.eqlIgnoreCase(header[0..prefix.len], prefix)) return null;
    return std.mem.trim(u8, header[prefix.len..], " \t");
}

/// Answers `GET /metrics` when enabled. Returns false when the request is not
/// for the endpoint (or it is disabled), so the caller keeps routing.
/// `authorization` is the request header, empty when absent.
pub fn respondMetrics(
    io: std.Io,
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    target: []const u8,
    authorization: []const u8,
) !bool {
    const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    if (!std.mem.eql(u8, target[0..path_end], "/metrics")) return false;
    if (!enabled) return false;

    if (token) |expected| {
        const presented = bearer(authorization) orelse {
            try request.respond("Unauthorized\n", .{
                .status = .unauthorized,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
                    .{ .name = "www-authenticate", .value = "Bearer" },
                },
            });
            return true;
        };
        if (expected.len != presented.len or !std.mem.eql(u8, expected, presented)) {
            try request.respond("Forbidden\n", .{
                .status = .forbidden,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
            });
            return true;
        }
    }

    const payload = try render(io, allocator);
    defer allocator.free(payload);
    try request.respond(payload, .{
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/plain; version=0.0.4; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
    return true;
}

/// Prometheus text exposition of the collected numbers.
pub fn render(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const total = requests_total.load(.monotonic);
    try out.appendSlice(allocator,
        \\# HELP norsa_http_requests_total Total HTTP requests handled.
        \\# TYPE norsa_http_requests_total counter
        \\
    );
    try out.print(allocator, "norsa_http_requests_total {d}\n", .{total});
    try out.appendSlice(allocator,
        \\# HELP norsa_http_request_errors_total Requests that failed.
        \\# TYPE norsa_http_request_errors_total counter
        \\
    );
    try out.print(allocator, "norsa_http_request_errors_total {d}\n", .{errors_total.load(.monotonic)});

    try out.appendSlice(allocator,
        \\# HELP norsa_http_request_duration_seconds Request latency.
        \\# TYPE norsa_http_request_duration_seconds histogram
        \\
    );
    var cumulative: u64 = 0;
    for (buckets, 0..) |bucket, index| {
        cumulative += bucket.load(.monotonic);
        try out.print(allocator, "norsa_http_request_duration_seconds_bucket{{le=\"{s}\"}} {d}\n", .{ bucket_labels[index], @min(cumulative, total) });
    }
    try out.print(allocator, "norsa_http_request_duration_seconds_bucket{{le=\"+Inf\"}} {d}\n", .{total});
    const sum_ns = latency_sum_ns.load(.monotonic);
    try out.print(allocator, "norsa_http_request_duration_seconds_sum {d:.6}\n", .{@as(f64, @floatFromInt(sum_ns)) / 1_000_000_000.0});
    try out.print(allocator, "norsa_http_request_duration_seconds_count {d}\n", .{total});

    if (processMemoryBytes(io)) |rss| {
        try out.appendSlice(allocator,
            \\# HELP norsa_process_resident_memory_bytes Resident memory.
            \\# TYPE norsa_process_resident_memory_bytes gauge
            \\
        );
        try out.print(allocator, "norsa_process_resident_memory_bytes {d}\n", .{rss});
    }
    try out.appendSlice(allocator,
        \\# HELP norsa_process_uptime_seconds Seconds since the server started.
        \\# TYPE norsa_process_uptime_seconds gauge
        \\
    );
    const uptime_ms = @max(nowMs(io) - started_ms, 0);
    try out.print(allocator, "norsa_process_uptime_seconds {d:.1}\n", .{@as(f64, @floatFromInt(uptime_ms)) / 1000.0});

    try out.appendSlice(allocator,
        \\# HELP norsa_build_info Build metadata.
        \\# TYPE norsa_build_info gauge
        \\
    );
    try out.print(allocator, "norsa_build_info{{version=\"{s}\"}} 1\n", .{@import("build_options").version});
    return out.toOwnedSlice(allocator);
}

/// Resident set size from /proc on Linux; null elsewhere.
fn processMemoryBytes(io: std.Io) ?u64 {
    if (@import("builtin").os.tag != .linux) return null;
    var buffer: [128]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, "/proc/self/statm", &buffer) catch return null;
    var fields = std.mem.tokenizeScalar(u8, text, ' ');
    _ = fields.next() orelse return null;
    const resident_pages = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    return resident_pages * std.heap.pageSize();
}

test "metrics render Prometheus text" {
    configure(.{ .enabled = true }, std.testing.io);
    defer configure(.{}, std.testing.io);
    recordRequest(3_000_000, false);
    const payload = try render(std.testing.io, std.testing.allocator);
    defer std.testing.allocator.free(payload);
    try std.testing.expect(std.mem.indexOf(u8, payload, "# TYPE norsa_http_requests_total counter") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "norsa_http_request_duration_seconds_bucket{le=\"0.005\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "norsa_build_info{version=") != null);
}
