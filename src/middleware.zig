//! Small native middleware chain.
//!
//! Middleware runs around every request on the server, so it stays native
//! Zig (no embedded JS engine, no interpreter on the hot path): the chain is
//! a handful of branches and costs no measurable throughput.
//!
//! Configured from the environment (or `.env`) at startup:
//!   MIDDLEWARE_MAINTENANCE=1        answer 503 everywhere except the allowlist
//!   MIDDLEWARE_MAINTENANCE_ALLOW=/docs,/health
//!   MIDDLEWARE_REDIRECT_HOST=example.com  308 to https://example.com when the
//!                                  request's Host differs (www -> apex, etc.)
//!
//! Each check gets the request line and returns either null (keep going) or a
//! response to send instead.

const std = @import("std");

pub const Response = struct {
    status: std.http.Status,
    body: []const u8,
    /// `Location` header; allocated with the caller's allocator when set.
    location: ?[]u8 = null,
};

pub const Options = struct {
    maintenance: bool = false,
    maintenance_allow: []const []const u8 = &.{},
    redirect_host: ?[]const u8 = null,
};

var options: Options = .{};

pub fn configure(value: Options) void {
    options = value;
}

pub fn active() Options {
    return options;
}

fn pathOf(target: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    return target[0..end];
}

fn hostWithoutPort(host: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| {
        // Keep IPv6 literals intact: only strip a numeric trailing port.
        if (std.fmt.parseInt(u16, host[colon + 1 ..], 10)) |_| return host[0..colon] else |_| {}
    }
    return host;
}

/// Runs the chain for one request. Returns a response to send instead of the
/// normal handling, or null to keep going. `location` in the result is owned
/// by the caller.
pub fn check(allocator: std.mem.Allocator, target: []const u8, host: []const u8) std.mem.Allocator.Error!?Response {
    const path = pathOf(target);

    if (options.maintenance) {
        var allowed = false;
        for (options.maintenance_allow) |prefix| {
            if (std.mem.startsWith(u8, path, prefix)) {
                allowed = true;
                break;
            }
        }
        if (!allowed) return .{ .status = .service_unavailable, .body = "Service Unavailable\n" };
    }

    if (options.redirect_host) |wanted| {
        if (!std.ascii.eqlIgnoreCase(hostWithoutPort(host), wanted)) {
            return .{
                .status = .permanent_redirect,
                .body = "",
                .location = try std.fmt.allocPrint(allocator, "https://{s}{s}", .{ wanted, target }),
            };
        }
    }

    return null;
}

test "maintenance answers 503 except on the allowlist" {
    configure(.{ .maintenance = true, .maintenance_allow = &.{"/health"} });
    defer configure(.{});
    try std.testing.expect((try check(std.testing.allocator, "/products", "localhost")) != null);
    try std.testing.expect((try check(std.testing.allocator, "/healthz", "localhost")) == null);
}

test "host redirect keeps the target" {
    configure(.{ .redirect_host = "example.com" });
    defer configure(.{});
    const response = (try check(std.testing.allocator, "/a/b?c=1", "www.example.com:8080")).?;
    defer std.testing.allocator.free(response.location.?);
    try std.testing.expectEqual(std.http.Status.permanent_redirect, response.status);
    try std.testing.expectEqualStrings("https://example.com/a/b?c=1", response.location.?);
    try std.testing.expect((try check(std.testing.allocator, "/x", "example.com")) == null);
}
