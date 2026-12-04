//! Engine error set plus stable display strings.
//!
//! One vocabulary for every recoverable failure; `message` maps each to
//! text clients can snapshot. Never fails; messages are literals.

const std = @import("std");

/// Every recoverable engine failure.
///
/// Grouped by area: storage/format corruption (`InvalidHeader`,
/// `InvalidPageSize`, `InvalidRecord`), SQL authoring (`InvalidSql`,
/// `UnexpectedToken`, unknown/ambiguous names), DDL conflicts
/// (`TableExists` et al.), DML problems (`ColumnCountMismatch`,
/// `ConstraintViolation`, `SchemaMismatch`), transaction misuse
/// (`NotInTransaction`, `TransactionActive`), runtime limits (`SqlTooBig`
/// for any `sql/limits.zig` budget, `IntegerOverflow`, `Unsupported`,
/// `TriggerDepthExceeded`), pager misuse (`AlreadyFreed` on double free),
/// depth overuse (`TooDeep` on expressions or JSON past nesting budgets),
/// and result arity (`NoRows`, `TooManyRows` for single-row queries).
pub const Error = error{
    InvalidHeader,
    InvalidPageSize,
    InvalidRecord,
    InvalidSql,
    UnexpectedToken,
    UnknownTable,
    UnknownColumn,
    AmbiguousColumn,
    ColumnExists,
    TableExists,
    IndexExists,
    UnknownIndex,
    ViewExists,
    UnknownView,
    TriggerExists,
    UnknownTrigger,
    ColumnCountMismatch,
    ConstraintViolation,
    NotInTransaction,
    TransactionActive,
    UnknownDatabase,
    IntegerOverflow,
    Unsupported,
    SchemaMismatch,
    TriggerDepthExceeded,
    NoRows,
    TooManyRows,
    SqlTooBig,
    AlreadyFreed,
    TooDeep,
};

/// Maps an error to its stable display string (static literal, no lifetime).
///
/// Why stable matters: clients snapshot these strings in tests and user
/// output, so wording changes are breaking changes — extend, don't reword.
pub fn message(err: Error) []const u8 {
    return switch (err) {
        error.InvalidHeader => "invalid database header",
        error.InvalidPageSize => "invalid page size",
        error.InvalidRecord => "invalid record",
        error.InvalidSql => "invalid SQL",
        error.UnexpectedToken => "unexpected SQL token",
        error.UnknownTable => "unknown table",
        error.UnknownColumn => "unknown column",
        error.AmbiguousColumn => "ambiguous column name",
        error.ColumnExists => "column already exists",
        error.TableExists => "table already exists",
        error.IndexExists => "index already exists",
        error.UnknownIndex => "unknown index",
        error.ViewExists => "view already exists",
        error.UnknownView => "unknown view",
        error.TriggerExists => "trigger already exists",
        error.UnknownTrigger => "unknown trigger",
        error.ColumnCountMismatch => "column count mismatch",
        error.ConstraintViolation => "constraint violation",
        error.NotInTransaction => "not in transaction",
        error.TransactionActive => "transaction already active",
        error.UnknownDatabase => "no such database",
        error.IntegerOverflow => "integer overflow",
        error.Unsupported => "unsupported feature",
        error.SchemaMismatch => "database schema does not match the declared table",
        error.TriggerDepthExceeded => "triggers nested too deep",
        error.NoRows => "query returned no rows",
        error.TooManyRows => "query returned more than one row",
        error.SqlTooBig => "SQL statement exceeds resource limits",
        error.AlreadyFreed => "page already freed",
        error.TooDeep => "expression too deeply nested",
    };
}
