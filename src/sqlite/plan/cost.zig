//! Heuristic costs for comparing query plans.
//!
//! Pure functions over row counts; no allocation.
//! Zero rows clamp to one; cheaper `total` wins.

const std = @import("std");

/// Estimated cost of one access path: startup + total + row estimate.
pub const Cost = struct {
    /// One-time setup cost (seek open, sort init).
    startup: f64,
    /// Total cost used for comparison (startup + per-row work).
    total: f64,
    /// Estimated output rows.
    rows: usize,
    /// True when output arrives in index order (can elide sorts).
    ordered: bool = false,

    /// Cheapest-first order: lower `total` wins, ties broken by `startup`.
    pub fn compare(self: Cost, other: Cost) std.math.Order {
        if (self.total < other.total) return .lt;
        if (self.total > other.total) return .gt;
        return std.math.order(self.startup, other.startup);
    }
};

/// Full table scan: O(N) with unit per-row cost; never ordered.
pub fn tableScan(rows: usize) Cost {
    const r: f64 = @floatFromInt(@max(rows, 1));
    return .{
        .startup = 1.0,
        .total = r * 1.0,
        .rows = rows,
        .ordered = false,
    };
}

/// Index seek: unique point lookup is ~constant; else rows shrink 10x per equality (2x for range).
pub fn indexSeek(rows: usize, eqCount: usize, hasRange: bool, isUnique: bool) Cost {
    const totalRows: f64 = @floatFromInt(@max(rows, 1));
    const seekStartup = 2.0;
    if (isUnique and eqCount > 0 and !hasRange) {
        return .{
            .startup = seekStartup,
            .total = seekStartup + 1.0,
            .rows = 1,
            .ordered = true,
        };
    }
    var reduction: f64 = 1.0;
    var i: usize = 0;
    while (i < eqCount) : (i += 1) {
        reduction *= 10.0;
    }
    if (hasRange) {
        reduction *= 2.0;
    }
    const estRows = @max(1, @as(usize, @intFromFloat(@ceil(totalRows / reduction))));
    const scanCost = @as(f64, @floatFromInt(estRows)) * 0.1;
    return .{
        .startup = seekStartup,
        .total = seekStartup + scanCost,
        .rows = estRows,
        .ordered = true,
    };
}

/// Rowid point lookup: ~constant cost, one row, ordered.
pub fn rowidLookup(rows: usize) Cost {
    _ = rows;
    return .{
        .startup = 1.5,
        .total = 2.5,
        .rows = 1,
        .ordered = true,
    };
}

/// Temp B-tree sort: N log N scaled by 0.05; output ordered.
pub fn sortCost(rows: usize) Cost {
    const r: f64 = @floatFromInt(@max(rows, 1));
    const logVal = if (r > 1.0) @log2(r) else 1.0;
    const cost = r * logVal * 0.05;
    return .{
        .startup = cost,
        .total = cost,
        .rows = rows,
        .ordered = true,
    };
}

/// Nested-loop join: outer + outer-rows * inner; inherits outer ordering.
pub fn joinCost(outerCost: Cost, innerCost: Cost) Cost {
    const outerRows: f64 = @floatFromInt(@max(outerCost.rows, 1));
    return .{
        .startup = outerCost.startup + innerCost.startup,
        .total = outerCost.total + (outerRows * innerCost.total),
        .rows = outerCost.rows * @max(1, innerCost.rows / 10),
        .ordered = outerCost.ordered,
    };
}
