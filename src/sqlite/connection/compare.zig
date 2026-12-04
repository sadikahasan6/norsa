//! Pure value comparison and ordering helpers for SQL predicates.
//!
//! Thin `CompareOp` adapter over `Value.order`: ordering operators compare
//! (NOCASE folds ASCII text), every other operator returns false (LIKE,
//! IN, BETWEEN, and friends evaluate elsewhere). Pure and infallible;
//! NULL on either side yields false, payloads borrow.

const std = @import("std");
const Value = @import("../vm/value.zig").Value;
const Collation = @import("../vm/value.zig").Collation;
const ast = @import("../sql/ast.zig");

/// Reports whether a `COLLATE` name selects case-insensitive comparison.
///
/// Only `NOCASE` (any ASCII case) returns `true`; `null` and every other name
/// (including `BINARY` and `RTRIM`) return `false` on this legacy path.
pub fn isNocase(collate: ?[]const u8) bool {
    if (collate) |name| return std.ascii.eqlIgnoreCase(name, "nocase");
    return false;
}

/// Ordering-only comparison with binary collation.
///
/// Returns `false` when either operand is `NULL` and for every non-ordering
/// `CompareOp` (`LIKE`/`GLOB`/`REGEXP`/`MATCH`/`IS`/`IN`/`BETWEEN`/quantified
/// predicates); those operators are not comparison operators here.
pub fn compare(left: Value, op: ast.CompareOp, right: Value) bool {
    return compareCollated(left, op, right, null);
}

/// Ordering-only comparison with an optional `COLLATE` name.
///
/// `NOCASE` folds ASCII text-vs-text ordering; all other type pairs use the
/// engine's cross-type rank (numeric < text < blob, numerics compared across
/// `integer`/`real`). `NULL` on either side yields `false`. Non-ordering
/// `CompareOp` variants yield `false`.
pub fn compareCollated(left: Value, op: ast.CompareOp, right: Value, collate: ?[]const u8) bool {
    if (left == .null or right == .null) return false;
    if (isNocase(collate)) {
        if (left == .text and right == .text) {
            var li: usize = 0;
            var ri: usize = 0;
            const l = left.text;
            const r = right.text;
            while (li < l.len and ri < r.len) : ({
                li += 1;
                ri += 1;
            }) {
                const a = std.ascii.toLower(l[li]);
                const b = std.ascii.toLower(r[ri]);
                if (a != b) {
                    const less = a < b;
                    return switch (op) {
                        .equal => false,
                        .notEqual => true,
                        .less => less,
                        .lessEqual => less,
                        .greater => !less,
                        .greaterEqual => !less,
                        else => false,
                    };
                }
            }
            const result: i8 = if (l.len < r.len) -1 else if (l.len > r.len) 1 else 0;
            return switch (op) {
                .equal => result == 0,
                .notEqual => result != 0,
                .less => result < 0,
                .lessEqual => result <= 0,
                .greater => result > 0,
                .greaterEqual => result >= 0,
                else => false,
            };
        }
    }
    // Named collations other than NOCASE (RTRIM today) route text-vs-text
    // through `Value.order`, which honors every `Collation` variant; other
    // type pairs are collation-independent and use the generic path below.
    if (left == .text and right == .text) {
        const textOrd = left.order(right, Collation.fromName(collate));
        const textResult: i8 = switch (textOrd) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        };
        return switch (op) {
            .equal => textResult == 0,
            .notEqual => textResult != 0,
            .less => textResult < 0,
            .lessEqual => textResult <= 0,
            .greater => textResult > 0,
            .greaterEqual => textResult >= 0,
            else => false,
        };
    }
    if (left == .null or right == .null) return false;
    const result: i8 = switch (left) {
        .integer => |l| switch (right) {
            .integer => |r| if (l < r) -1 else if (l > r) 1 else 0,
            .real => |r| if (@as(f64, @floatFromInt(l)) < r) -1 else if (@as(f64, @floatFromInt(l)) > r) 1 else 0,
            else => -1,
        },
        .real => |l| switch (right) {
            .integer => |r| if (l < @as(f64, @floatFromInt(r))) -1 else if (l > @as(f64, @floatFromInt(r))) 1 else 0,
            .real => |r| if (l < r) -1 else if (l > r) 1 else 0,
            else => -1,
        },
        .text => |l| switch (right) {
            .text => |r| if (std.mem.order(u8, l, r) == .lt) -1 else if (std.mem.order(u8, l, r) == .gt) 1 else 0,
            else => -1,
        },
        .blob => |l| switch (right) {
            .blob => |r| if (std.mem.order(u8, l, r) == .lt) -1 else if (std.mem.order(u8, l, r) == .gt) 1 else 0,
            else => -1,
        },
        .null => 0,
    };
    return switch (op) {
        .equal => result == 0,
        .notEqual => result != 0,
        .less => result < 0,
        .lessEqual => result <= 0,
        .greater => result > 0,
        .greaterEqual => result >= 0,
        .like, .notLike, .glob, .notGlob, .regexp, .notRegexp, .match, .notMatch, .isNull, .isNotNull, .isValue, .isNotValue, .isDistinct, .isNotDistinct, .between, .notBetween, .in, .notIn, .exists, .notExists, .isTrue, .isNotTrue, .isFalse, .isNotFalse => false,
    };
}

/// Null-safe equality for `IS` / `IS NOT DISTINCT FROM`: two `NULL`s are
/// equal, a `NULL` against anything else is not, numerics compare across
/// `integer`/`real`, and text-vs-text honors `COLLATE` (`NOCASE` folds
/// ASCII). Matches the reference, unlike strict `sameValue` identity.
pub fn nullSafeEqual(left: Value, right: Value, collate: ?[]const u8) bool {
    if (left == .null or right == .null) return left == .null and right == .null;
    return compareCollated(left, .equal, right, collate);
}

/// Strict value identity: same storage type and equal payload.
///
/// Unlike `compare` (which folds numerics across `integer`/`real`),
/// `sameValue` returns `false` across types (`1` integer vs `1.0` real) and
/// for `NULL` vs non-`NULL`. Used for FK/UNIQUE identity and row dedup.
pub fn sameValue(left: Value, right: Value) bool {
    return switch (left) {
        .null => right == .null,
        .integer => |value| switch (right) {
            .integer => |other| value == other,
            else => false,
        },
        .real => |value| switch (right) {
            .real => |other| value == other,
            else => false,
        },
        .text => |value| switch (right) {
            .text => |other| std.mem.eql(u8, value, other),
            else => false,
        },
        .blob => |value| switch (right) {
            .blob => |other| std.mem.eql(u8, value, other),
            else => false,
        },
    };
}

/// Row identity: equal length and element-wise `sameValue`.
pub fn rowsEqual(left: []const Value, right: []const Value) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| switch (a) {
        .null => if (b != .null) return false,
        .integer => |value| if (b != .integer or b.integer != value) return false,
        .real => |value| if (b != .real or b.real != value) return false,
        .text => |value| if (b != .text or !std.mem.eql(u8, value, b.text)) return false,
        .blob => |value| if (b != .blob or !std.mem.eql(u8, value, b.blob)) return false,
    };
    return true;
}

/// One resolved sort key: which output column to compare, its direction,
/// its collation (null selects binary, like the reference default), and an
/// optional NULL-placement override (null selects SQLite's default: NULL
/// smallest, first on ASC and last on DESC).
pub const SortKey = struct {
    colIdx: usize,
    descending: bool = false,
    collate: ?[]const u8 = null,
    nullsFirst: ?bool = null,
};

/// Null-aware comparison of one sort key. An explicit `nullsFirst` places
/// NULLs absolutely (first or last regardless of direction); otherwise
/// SQLite's default applies (NULL smallest: first on ASC, last on DESC).
/// Non-null values compare under `collation`, inverted when `descending`.
pub fn compareKey(a: Value, b: Value, descending: bool, nullsFirst: ?bool, collation: Collation) std.math.Order {
    const aNull = a == .null;
    const bNull = b == .null;
    if (aNull or bNull) {
        if (aNull and bNull) return .eq;
        const first = nullsFirst orelse !descending;
        return if (aNull == first) .lt else .gt;
    }
    const ord = a.order(b, collation);
    return if (descending) ord.invert() else ord;
}

/// Multi-key row ordering over already-materialized rows.
///
/// Compares `a`/`b` key by key with `compareKey`; the first non-equal key
/// decides. Returns `.eq` when all keys tie. Callers must guarantee every
/// `colIdx` is in bounds.
pub fn compareRowsByKeys(a: []const Value, b: []const Value, sortKeys: []const SortKey) std.math.Order {
    for (sortKeys) |key| {
        const ord = compareKey(a[key.colIdx], b[key.colIdx], key.descending, key.nullsFirst, Collation.fromName(key.collate));
        if (ord == .eq) continue;
        return ord;
    }
    return .eq;
}
