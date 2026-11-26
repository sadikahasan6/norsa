//! Bounded request-body reading, shared by the development server, the
//! production server, the auth endpoints and the `query()` endpoint.
//!
//! Every caller passes its own limit; a declared `content-length` above it is
//! rejected before anything is read, and a chunked body is rejected as soon as
//! it crosses the limit instead of being buffered without bound.

const std = @import("std");

/// `error.BodyTooLarge` is the caller's cue to answer 413 and stop reading.
pub const Error = error{BodyTooLarge};

/// Reads the whole request body into an allocation of at most `limit` bytes.
pub fn readAlloc(
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    limit: usize,
) ![]u8 {
    const declared = request.head.content_length orelse 0;
    if (declared > @as(u64, limit)) return error.BodyTooLarge;

    var buffer: [4096]u8 = undefined;
    const reader = request.readerExpectNone(&buffer);

    // A chunked body carries no length up front, so it is read through a limit
    // that fails as soon as the body grows past it.
    if (request.head.transfer_encoding == .chunked) {
        return reader.allocRemaining(allocator, .limited(limit)) catch |err| switch (err) {
            error.StreamTooLong => error.BodyTooLarge,
            else => err,
        };
    }

    const body = try allocator.alloc(u8, @intCast(declared));
    errdefer allocator.free(body);
    try reader.readSliceAll(body);
    return body;
}
