//! Column type affinity and value coercion.
//!
//! Inputs borrowed; `applyAlloc` returns owned values.
//! Unconvertible values pass through unchanged.

const std = @import("std");
const Value = @import("../vm/value.zig").Value;

/// SQLite storage affinity for one column declaration.
pub const Affinity = enum {
    /// No conversion preference; values stored as-is.
    blob,
    /// Prefers text storage.
    text,
    /// Prefers numeric storage; losslessly convertible text becomes a number.
    numeric,
    /// Prefers integer storage; fractional reals pass through unchanged.
    integer,
    /// Prefers real storage; integers widen to floats.
    real,

    /// Human-readable SQLite affinity name (`"BLOB"`, `"TEXT"`, ...).
    /// Returned slice is a static literal; never free it.
    pub fn name(self: Affinity) []const u8 {
        return switch (self) {
            .blob => "BLOB",
            .text => "TEXT",
            .numeric => "NUMERIC",
            .integer => "INTEGER",
            .real => "REAL",
        };
    }
};

/// Map a raw column declaration (e.g. `"VARCHAR(80)"`) to an `Affinity`.
/// Follows SQLite's ordered substring rules; empty declaration yields `.blob`.
/// Input is borrowed; return value is by value with no allocation.
pub fn fromDeclaration(declaration: []const u8) Affinity {
    const trimmed = std.mem.trim(u8, declaration, " \t\r\n");
    if (trimmed.len == 0) return .blob;
    if (std.ascii.findIgnoreCase(trimmed, "INT")) |_| return .integer;
    if (std.ascii.findIgnoreCase(trimmed, "CHAR")) |_| return .text;
    if (std.ascii.findIgnoreCase(trimmed, "CLOB")) |_| return .text;
    if (std.ascii.findIgnoreCase(trimmed, "TEXT")) |_| return .text;
    if (std.ascii.findIgnoreCase(trimmed, "BLOB")) |_| return .blob;
    if (std.ascii.findIgnoreCase(trimmed, "REAL")) |_| return .real;
    if (std.ascii.findIgnoreCase(trimmed, "FLOA")) |_| return .real;
    if (std.ascii.findIgnoreCase(trimmed, "DOUB")) |_| return .real;
    return .numeric;
}

// Whole-string conversion only: hex, partial numbers, and empty text stay
// text under every affinity (decimal digits with optional sign, fraction,
// and exponent convert; embedded NULs have no defined meaning and stay).
/// Try to read borrowed text as a number: integer first, then finite float.
/// Returns `null` for empty/whitespace-only or non-numeric text. NaN/Inf are
/// rejected (SQLite stores them as NULL-ish reals; this engine keeps text).
/// No allocation; result is by value.
fn parseTextToNumeric(bytes: []const u8) ?Value {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return null;
    // Decimal only: the float parser below accepts hex (`0x2A`) and would
    // convert text that must stay text, so reject the prefix first.
    var digits = trimmed;
    if (digits[0] == '+' or digits[0] == '-') digits = digits[1..];
    if (digits.len >= 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) return null;
    if (std.fmt.parseInt(i64, trimmed, 10)) |intVal| {
        return .{ .integer = intVal };
    } else |_| {}
    if (std.fmt.parseFloat(f64, trimmed)) |floatVal| {
        if (!std.math.isNan(floatVal) and !std.math.isInf(floatVal)) {
            return .{ .real = floatVal };
        }
    } else |_| {}
    return null;
}

/// Non-allocating affinity coercion. Unconvertible values are returned
/// unchanged (borrowed payloads stay borrowed). Never fails.
pub fn apply(affinity: Affinity, value: Value) Value {
    return switch (affinity) {
        .integer => switch (value) {
            .real => |r| blk: {
                if (r >= -9223372036854775808.0 and r <= 9223372036854774784.0 and r == @floor(r)) {
                    break :blk .{ .integer = @intFromFloat(r) };
                }
                break :blk value;
            },
            .text => |bytes| blk: {
                if (parseTextToNumeric(bytes)) |num| {
                    if (num == .integer) break :blk num;
                    if (num == .real and num.real == @floor(num.real) and num.real >= -9223372036854775808.0 and num.real <= 9223372036854774784.0) {
                        break :blk .{ .integer = @intFromFloat(num.real) };
                    }
                    break :blk num;
                }
                break :blk value;
            },
            else => value,
        },
        .numeric => switch (value) {
            .text => |bytes| parseTextToNumeric(bytes) orelse value,
            else => value,
        },
        .real => switch (value) {
            .integer => |n| .{ .real = @floatFromInt(n) },
            .text => |bytes| blk: {
                if (parseTextToNumeric(bytes)) |num| {
                    if (num == .integer) break :blk .{ .real = @floatFromInt(num.integer) };
                    break :blk num;
                }
                break :blk value;
            },
            else => value,
        },
        .text, .blob => value,
    };
}

/// Owning variant of `apply`. TEXT affinity stringifies integers/reals and
/// duplicates text/blob payloads with `allocator`; other affinities duplicate
/// only when the converted value carries a text/blob payload. Caller owns the
/// result and must free text/blob payloads. Fails only on allocation failure.
pub fn applyAlloc(allocator: std.mem.Allocator, affinity: Affinity, value: Value) !Value {
    if (affinity == .text) {
        return switch (value) {
            .integer => |n| .{ .text = try std.fmt.allocPrint(allocator, "{d}", .{n}) },
            .real => |r| .{ .text = try std.fmt.allocPrint(allocator, "{d}", .{r}) },
            .text => |bytes| .{ .text = try allocator.dupe(u8, bytes) },
            .blob => |bytes| .{ .blob = try allocator.dupe(u8, bytes) },
            .null => .null,
        };
    }
    const applied = apply(affinity, value);
    return switch (applied) {
        .text => |bytes| .{ .text = try allocator.dupe(u8, bytes) },
        .blob => |bytes| .{ .blob = try allocator.dupe(u8, bytes) },
        else => applied,
    };
}
