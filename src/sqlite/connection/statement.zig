//! Reusable statements with bound parameters.
//!
//! Owns SQL text and params; borrows the connection and payloads.
//! `query` returns an owned `Result`; `finalize` frees the statement.

const std = @import("std");
const Value = @import("../vm/value.zig").Value;
const Result = @import("result.zig").Result;

/// Owned prepared statement. See module docs: owns `sql` + `parameters`,
/// borrows `connection` + hooks, borrows bound text/blob payloads.
pub const Statement = struct {
    /// Borrowed live connection. Must outlive the statement.
    connection: *anyopaque,
    /// Owned SQL text. Freed by `finalize`; unusable afterwards.
    sql: []u8,
    /// Borrowed allocator that owns `sql`/`parameters`. Must outlive `finalize`.
    allocator: std.mem.Allocator,
    /// Owned bound parameters (1-based externally). Text/blob payloads inside
    /// are BORROWED from the `bind` caller — never freed here.
    parameters: std.ArrayList(Value),
    /// Borrowed write executor: runs `sql` with the current parameters.
    executeFn: *const fn (*anyopaque, []const u8, []const Value) anyerror!void,
    /// Borrowed read executor: returns an owned `Result` (caller deinits).
    queryFn: *const fn (*anyopaque, []const u8, []const Value) anyerror!Result,
    /// Finalize guard. Set by `finalize`; makes a second call a safe no-op.
    /// Defaults to false so existing struct literals keep compiling.
    finalized: bool = false,

    /// Bind `value` at 1-based `index`, growing with NULL fill as needed.
    /// Text/blob payloads stay caller-owned. Fails `InvalidParameter` on 0.
    pub fn bind(self: *Statement, index: usize, value: anytype) !void {
        if (index == 0) return error.InvalidParameter;
        if (self.finalized) return error.InvalidParameter;
        const converted: Value = bindValue(value);
        while (self.parameters.items.len < index) try self.parameters.append(self.allocator, .null);
        self.parameters.items[index - 1] = converted;
    }

    /// Execute as a write with the current bindings. Borrowed payloads must
    /// still be alive. Propagates engine errors.
    pub fn step(self: *Statement) !void {
        return self.executeFn(self.connection, self.sql, self.parameters.items);
    }

    /// Execute as a read with the current bindings. Returns an owned `Result`
    /// the caller must `deinit`. Borrowed payloads must still be alive.
    pub fn query(self: *Statement) !Result {
        return self.queryFn(self.connection, self.sql, self.parameters.items);
    }

    /// Clear all bindings for reuse, keeping capacity. `sql` is untouched.
    /// Safe to call on a fresh or already-reset statement.
    pub fn reset(self: *Statement) void {
        self.parameters.clearRetainingCapacity();
    }

    /// Free `sql` and the parameter list and reset both to empty, making a
    /// second `finalize` a safe no-op. After the first call the statement
    /// must not be used. Note: bound text/blob payloads are caller-owned and
    /// are NOT freed here.
    pub fn finalize(self: *Statement) void {
        if (self.finalized) return;
        self.finalized = true;
        self.parameters.deinit(self.allocator);
        self.parameters = .empty;
        self.allocator.free(self.sql);
        self.sql = &.{};
    }

    /// Convert a Zig scalar to a borrowed `Value` for binding. `Value`
    /// passes through; optionals/null map to NULL; bools to 0/1; ints/floats
    /// convert; pointers bind as TEXT (caller keeps the bytes alive).
    /// Anything else is a comptime error.
    fn bindValue(value: anytype) Value {
        const T = @TypeOf(value);
        if (T == Value) return value;
        if (@typeInfo(T) == .optional) {
            if (value) |present| return bindValue(present);
            return .null;
        }
        if (@typeInfo(T) == .null) return .null;
        return switch (@typeInfo(T)) {
            .bool => .{ .integer = if (value) 1 else 0 },
            .int, .comptime_int => .{ .integer = @intCast(value) },
            .float, .comptime_float => .{ .real = @floatCast(value) },
            .pointer => .{ .text = value },
            else => @compileError("unsupported SQL parameter type"),
        };
    }
};
