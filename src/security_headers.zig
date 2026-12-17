//! HTTP security headers added to every response served by `ns serve`.
//!
//! Pages carry inline script and style blocks, data-URL avatars and
//! WebSockets, so the policy stays practical: same-origin everything,
//! `unsafe-inline` for scripts and styles, and `data:` for images and fonts.
//! Production page scripts run through injected script elements, so no
//! `unsafe-eval` is needed.
//! HSTS is sent only on requests judged HTTPS (`auth.isSecureRequest`), which
//! means behind a TLS proxy with `TRUST_PROXY_PROTO=1`.

const std = @import("std");

pub const content_security_policy =
    "default-src 'self'; " ++
    "script-src 'self' 'unsafe-inline'; " ++
    "style-src 'self' 'unsafe-inline'; " ++
    "img-src 'self' data:; " ++
    "font-src 'self' data:; " ++
    "connect-src 'self' ws: wss:; " ++
    "object-src 'none'; " ++
    "base-uri 'self'; " ++
    "form-action 'self'; " ++
    "frame-ancestors 'none'";

pub const frame_options = "DENY";
pub const referrer_policy = "strict-origin-when-cross-origin";
pub const hsts = "max-age=31536000; includeSubDomains";

/// Appends the common security headers to `headers`.
pub fn append(allocator: std.mem.Allocator, headers: *std.ArrayList(std.http.Header), secure: bool) !void {
    try headers.append(allocator, .{ .name = "content-security-policy", .value = content_security_policy });
    try headers.append(allocator, .{ .name = "x-frame-options", .value = frame_options });
    try headers.append(allocator, .{ .name = "referrer-policy", .value = referrer_policy });
    if (secure) {
        try headers.append(allocator, .{ .name = "strict-transport-security", .value = hsts });
    }
}

/// Sends a response with `extra` headers plus the common security headers.
pub fn respond(
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    status: std.http.Status,
    body: []const u8,
    extra: []const std.http.Header,
    secure: bool,
) !void {
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(allocator);
    try headers.appendSlice(allocator, extra);
    try append(allocator, &headers, secure);
    try request.respond(body, .{ .status = status, .extra_headers = headers.items });
}

test "security headers are always sent and HSTS only over HTTPS" {
    const allocator = std.testing.allocator;

    var plain: std.ArrayList(std.http.Header) = .empty;
    defer plain.deinit(allocator);
    try append(allocator, &plain, false);

    var saw_csp = false;
    var saw_frame = false;
    var saw_referrer = false;
    for (plain.items) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "content-security-policy")) {
            saw_csp = true;
            try std.testing.expectEqualStrings(content_security_policy, header.value);
            try std.testing.expect(std.mem.indexOf(u8, header.value, "frame-ancestors 'none'") != null);
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-frame-options")) {
            saw_frame = true;
            try std.testing.expectEqualStrings("DENY", header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "referrer-policy")) {
            saw_referrer = true;
            try std.testing.expectEqualStrings(referrer_policy, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "strict-transport-security")) {
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(saw_csp and saw_frame and saw_referrer);

    var tls: std.ArrayList(std.http.Header) = .empty;
    defer tls.deinit(allocator);
    try append(allocator, &tls, true);
    var saw_hsts = false;
    for (tls.items) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "strict-transport-security")) {
            saw_hsts = true;
            try std.testing.expectEqualStrings(hsts, header.value);
        }
    }
    try std.testing.expect(saw_hsts);
}
