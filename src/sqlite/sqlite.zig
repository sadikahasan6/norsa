//! Public entry point; re-exports client types only.
//!
//! No logic here. Owners keep their own contracts.
//! Close the connection after its results and statements.

const std = @import("std");
const connection = @import("connection/connection.zig");

/// Open a database at `path` (borrowed). Returns an owned `Connection` that
/// must be `close`d; it must outlive every result/statement/handle from it.
pub const open = Connection.open;
/// Open a database at `path` with automatic safe copies on or off.
pub const openBackups = Connection.openBackups;
/// Owned live database connection; see `connection/connection.zig`.
pub const Connection = connection.Connection;
/// Owned eagerly materialized result; caller `deinit`s (idempotent).
pub const Result = @import("connection/result.zig").Result;
/// Owned prepared statement; caller `finalize`s (idempotent).
pub const Statement = @import("connection/statement.zig").Statement;
/// Runtime value; text/blob payloads follow the owner (Result borrows in).
pub const Value = @import("vm/value.zig").Value;
/// Engine error sets.
pub const errors = @import("errors/errors.zig");
/// Define a typed table value from a row struct or descriptor struct.
pub const table = @import("dsl/table.zig").table;
/// Define a typed table value with options (strict/without-rowid flags).
pub const tableWith = @import("dsl/table.zig").tableWith;
/// Rebind a table value's columns to an alias (for self-joins).
pub const aliased = @import("dsl/table.zig").aliased;
/// Borrowed runtime table handle; connection must outlive it.
pub const DynamicTable = @import("dsl/dynamic.zig").DynamicTable;
/// Runtime column descriptor; same predicate family as typed columns.
pub const DynamicColumn = @import("dsl/column.zig").DynamicColumn;
/// Borrowed handle to one attached schema; connection must outlive it.
pub const SchemaHandle = @import("dsl/dynamic.zig").SchemaHandle;
/// Build a typed column value for descriptor-form table specs.
pub const column = @import("dsl/column.zig").column;
/// Start a searched CASE builder (`caseWhen(cond, result)`).
pub const caseWhen = @import("dsl/column.zig").caseWhen;
/// Start a simple CASE builder dispatching on a column (`caseValue(col)`).
pub const caseValue = @import("dsl/column.zig").caseValue;
/// `row_number()` window handle.
pub const rowNumber = @import("dsl/column.zig").rowNumber;
/// `rank()` window handle.
pub const rank = @import("dsl/column.zig").rank;
/// `dense_rank()` window handle.
pub const denseRank = @import("dsl/column.zig").denseRank;
/// `percent_rank()` window handle.
pub const percentRank = @import("dsl/column.zig").percentRank;
/// `cume_dist()` window handle.
pub const cumeDist = @import("dsl/column.zig").cumeDist;
/// `ntile(n)` window handle.
pub const ntile = @import("dsl/column.zig").ntile;
/// `lag(col)` window handle.
pub const lag = @import("dsl/column.zig").lag;
/// `lead(col)` window handle.
pub const lead = @import("dsl/column.zig").lead;
/// `first_value(col)` window handle.
pub const firstValue = @import("dsl/column.zig").firstValue;
/// `last_value(col)` window handle.
pub const lastValue = @import("dsl/column.zig").lastValue;
/// `nth_value(col, n)` window handle.
pub const nthValue = @import("dsl/column.zig").nthValue;
/// `UNBOUNDED PRECEDING` frame bound.
pub const unboundedPreceding = @import("dsl/column.zig").unboundedPreceding;
/// `<offset> PRECEDING` frame bound.
pub const preceding = @import("dsl/column.zig").preceding;
/// `CURRENT ROW` frame bound.
pub const currentRow = @import("dsl/column.zig").currentRow;
/// `<offset> FOLLOWING` frame bound.
pub const following = @import("dsl/column.zig").following;
/// `UNBOUNDED FOLLOWING` frame bound.
pub const unboundedFollowing = @import("dsl/column.zig").unboundedFollowing;
/// Migration namespace: `Migration` (borrowed def), `Set` (borrowed list),
/// `Runner` (borrowed applier). Connection must outlive runner calls.
pub const migration = struct {
    pub const Migration = @import("migration/migration.zig").Migration;
    pub const Set = @import("migration/migration.zig").Set;
    pub const Runner = @import("migration/runner.zig").Runner;
};
/// Library version info.
pub const version = @import("version.zig");
