//! Bounded request-body reading, shared by the development server, the
//! production server, the auth endpoints and the `query()` endpoint.
//!
//! Every caller passes its own limit; a declared `content-length` above it is
//! rejected before anything is read, and a chunked body is rejected as soon as
//! it crosses the limit instead of being buffered without bound.

const std = @import("std");

/// `error.BodyTooLarge` is the caller's cue to answer 413 and stop reading.
/// `error.ExpectationFailed` means the interim response could not be written.
pub const Error = error{ BodyTooLarge, ExpectationFailed };

/// Reads the whole request body into an allocation of at most `limit` bytes.
pub fn readAlloc(
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    limit: usize,
) ![]u8 {
    const declared = request.head.content_length orelse 0;
    if (declared > @as(u64, limit)) return error.BodyTooLarge;

    // No body to read (bodyless request, not chunked): return empty
    // without touching the request reader. `readerExpectNone` would hand
    // back std's shared `ending` reader for this case, and even a
    // zero-byte read from it writes its seek field — that global is
    // read-only in optimized builds, so the read segfaults (only visible
    // outside Debug). There is nothing to consume, so skipping is exact.
    if (declared == 0 and request.head.transfer_encoding != .chunked) {
        return allocator.alloc(u8, 0);
    }

    var buffer: [4096]u8 = undefined;
    // curl and browsers add `Expect: 100-continue` to a large POST and wait
    // for the interim response before they send the body. Answer it here;
    // `readerExpectNone` asserts that no expectation is pending. An
    // expectation this server does not know is answered by simply clearing
    // it: the client sends its body after its own timeout instead.
    const reader = if (request.head.expect) |expect_value| blk: {
        if (std.mem.eql(u8, expect_value, "100-continue")) {
            break :blk request.readerExpectContinue(&buffer) catch |err| switch (err) {
                // The value was just checked, so this cannot happen; report
                // it instead of panicking.
                error.HttpExpectationFailed => return error.ExpectationFailed,
                error.WriteFailed => return err,
            };
        }
        request.head.expect = null;
        break :blk request.readerExpectNone(&buffer);
    } else request.readerExpectNone(&buffer);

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
