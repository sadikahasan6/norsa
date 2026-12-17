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

