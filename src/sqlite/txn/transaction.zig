//! Transaction guard over a connection.
//!
//! Begins on construction, ends with exactly one of `commit`, `rollback`,
//! or `deinit` (which rolls back). Borrows the connection; double
//! completion fails `NotInTransaction`.

const std = @import("std");
const Connection = @import("../connection/connection.zig").Connection;

/// Borrowed guard for one connection transaction.
///
/// Why `active` is tracked here as well as in the connection: the guard can
/// cheaply reject double-commit/rollback locally instead of issuing a second
/// `persist()`/restore against the connection.
pub const Transaction = struct {
    /// Borrowed connection (must outlive the guard).
    connection: *Connection,
    /// True until the first successful `commit`/`rollback`.
    active: bool = true,

    /// Begins a connection transaction and wraps it (fails with
    /// `TransactionActive` when one is already open).
    pub fn begin(connection: *Connection) !Transaction {
        try connection.begin();
        return .{ .connection = connection };
    }
    /// Commits and disarms the guard. Fails with `NotInTransaction` when the
    /// guard already completed; a failed commit keeps `active` true so the
    /// caller can still roll back.
    pub fn commit(self: *Transaction) !void {
        if (!self.active) return error.NotInTransaction;
        try self.connection.commit();
        self.active = false;
    }
    /// Rolls back and disarms the guard. Same double-use rule as `commit`.
    pub fn rollback(self: *Transaction) !void {
        if (!self.active) return error.NotInTransaction;
        try self.connection.rollback();
        self.active = false;
    }

    /// Scope-exit safety: rolls back an still-active transaction and disarms
    /// the guard (rollback errors are swallowed — the connection stays
    /// consistent because rollback restores the pre-transaction snapshot).
    /// A committed/rolled-back guard is a no-op. Always pair `begin` with
    /// exactly one of `commit`, `rollback`, or `deinit`.
    pub fn deinit(self: *Transaction) void {
        if (!self.active) return;
        self.connection.rollback() catch {};
        self.active = false;
    }
};
