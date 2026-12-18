//! Norsa module root.
//!
//! This file is the root of the `ns` module. It re-exports nothing by default,
//! but it imports every implementation module so that tools and tests can
//! analyse the whole codebase from a single entry point.

const std = @import("std");
const builtin = @import("builtin");

/// A small helper kept for compatibility with existing tests.
pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

pub fn printAnotherMessage(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("Run `zig build test` to run the tests.\n", .{});
}

test "basic add functionality" {
    try std.testing.expect(add(3, 7) == 10);
}

// Pull in heavier modules for analysis in normal builds, but skip them in
// test builds so their network tests do not run.
comptime {
    if (!builtin.is_test) {
        _ = @import("httpz/httpz.zig");
        _ = @import("websocket/websocket.zig");
        _ = @import("production_httpz.zig");
    }
}

// Pull in every module so the whole source tree is compiled and analysed
// together. `main.zig` and `standalone.zig` are entry points and are left
// out here.
test {
    _ = @import("admin.zig");
    _ = @import("api.zig");
    _ = @import("auth.zig");
    _ = @import("bindings.zig");
    _ = @import("body.zig");
    _ = @import("cli.zig");
    _ = @import("data.zig");
    _ = @import("imap.zig");
    _ = @import("db.zig");
    _ = @import("diagnostic.zig");
    _ = @import("mangle.zig");
    _ = @import("middleware.zig");
    _ = @import("mail.zig");
    _ = @import("jobs.zig");
    _ = @import("migrate.zig");
    _ = @import("minify.zig");
    _ = @import("navigation.zig");
    _ = @import("port.zig");
    _ = @import("production.zig");

    _ = @import("prompt.zig");
    _ = @import("router.zig");
    _ = @import("script.zig");
    _ = @import("security_headers.zig");
    _ = @import("sqlite_db.zig");
    _ = @import("telemetry.zig");
    _ = @import("storage.zig");
    _ = @import("studio.zig");
    _ = @import("styles.zig");
    _ = @import("template.zig");
    _ = @import("test_runner.zig");
    _ = @import("worker_pool.zig");
    _ = @import("ws.zig");
    _ = @import("sqlite/sqlite.zig");
    _ = @import("metrics/metrics.zig");
}
