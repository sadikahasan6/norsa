//! Application entry point for the Norsa binary.
//!
//! This tiny root module simply forwards execution into the CLI logic, keeping
//! the actual command parsing and server lifecycle in the dedicated `cli.zig`
//! implementation.

const std = @import("std");
const cli = @import("cli.zig");

pub fn main(init: std.process.Init) !void {
    try cli.run(init);
}

// Zig collects tests from the root file of a test binary only, so this block
// pulls in the suites of every module in the executable.
test {
    _ = @import("root.zig");
    _ = @import("cli.zig");
    _ = @import("production.zig");
    _ = @import("db.zig");
    _ = @import("diagnostic.zig");
    _ = @import("router.zig");
    _ = @import("template.zig");
    _ = @import("bindings.zig");
    _ = @import("script.zig");
    _ = @import("styles.zig");
    _ = @import("minify.zig");
    _ = @import("auth.zig");
    _ = @import("navigation.zig");
    _ = @import("port.zig");
    _ = @import("studio.zig");
    _ = @import("sqlite_db.zig");
    _ = @import("prompt.zig");
    _ = @import("migrate.zig");
    _ = @import("worker_pool.zig");
    _ = @import("api.zig");
    _ = @import("data.zig");
    _ = @import("ws.zig");
    _ = @import("body.zig");
}
