//! Connection lock (SHARED/RESERVED/EXCLUSIVE state machine).
//!
//! Tracks lock state in-process and reports contention as `Busy`. Every
//! transition holds an internal mutex; share by pointer, never copy.

const std = @import("std");

/// SQLite-style lock levels in upgrade order.
pub const LockState = enum {
    /// No lock held; any acquisition may proceed.
    unlocked,
    /// Read lock; blocks `exclusive`, allows `shared`/`reserved`.
    shared,
    /// Write intent; one holder, still allows new `shared` readers.
    reserved,
    /// Write lock; blocks everything until released.
    exclusive,
};

/// Single-holder lock state machine.
///
/// Why `reserved` exists separately: SQLite lets one writer stage changes
/// (reserved) while readers finish, then upgrade to exclusive for commit —
/// collapsing the two would force writers to block readers earlier.
pub const Lock = struct {
    /// Current level (starts `unlocked`).
    state: LockState = .unlocked,
    /// Guards every transition below; share the `Lock` by pointer, never copy.
    mutex: std.atomic.Mutex = .unlocked,
    /// Acquires a read lock. Fails with `Busy` when `exclusive` is held;
    /// allowed from `unlocked`/`shared`/`reserved` (re-acquire is idempotent).
    pub fn acquireShared(self: *Lock) !void {
        self.spinLock();
        defer self.mutex.unlock();
        if (self.state == .exclusive) return error.Busy;
        self.state = .shared;
    }
    /// Declares write intent. Fails with `Busy` when `reserved`/`exclusive`
    /// is already held; upgrades from `unlocked`/`shared`.
    pub fn acquireReserved(self: *Lock) !void {
        self.spinLock();
        defer self.mutex.unlock();
        if (self.state == .reserved or self.state == .exclusive) return error.Busy;
        self.state = .reserved;
    }
    /// Acquires the write lock. Only valid from `unlocked` — upgrading from
    /// `shared`/`reserved` must release first (prevents silent lock upgrades
    /// that would deadlock against other readers); otherwise `Busy`.
    pub fn acquireExclusive(self: *Lock) !void {
        self.spinLock();
        defer self.mutex.unlock();
        if (self.state != .unlocked) return error.Busy;
        self.state = .exclusive;
    }
    /// Spins until the internal mutex is held (critical sections are a
    /// few instructions; no thread ever sleeps while holding it).
    fn spinLock(self: *Lock) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }
    /// Drops any held level back to `unlocked` (never fails).
    pub fn release(self: *Lock) void {
        self.spinLock();
        defer self.mutex.unlock();
        self.state = .unlocked;
    }
};
