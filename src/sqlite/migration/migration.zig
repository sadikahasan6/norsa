//! Versioned SQL migrations.
//!
//! `Migration` and `Set` borrow their strings; `Set` owns only its list.
//! `add` fails only on out of memory.

const std = @import("std");

/// One versioned transition. `version` orders application; `name` is a human
/// label covered by the checksum; `upSql` applies, `downSql` rolls back (empty
/// means "no down migration"). All slices borrowed.
pub const Migration = struct {
    version: u32,
    name: []const u8 = "",
    upSql: []const u8,
    downSql: []const u8 = "",

    /// Wyhash fingerprint over `name`, `upSql`, `downSql` (NUL-separated).
    /// Used by `Runner` to detect post-apply edits. Deterministic, never fails.
    pub fn checksum(self: Migration) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(self.name);
        h.update(&.{0});
        h.update(self.upSql);
        h.update(&.{0});
        h.update(self.downSql);
        return h.final();
    }
};

/// Ordered collection of borrowed `Migration` values. Backed by an
/// `ArrayList`; `deinit` frees only the list, never the strings.
pub const Set = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Migration),

    /// Borrow the allocator for the list backing. Owns no migration bytes.
    pub fn init(allocator: std.mem.Allocator) Set {
        return .{ .allocator = allocator, .items = .empty };
    }
    /// Release the list backing only. Migration strings stay caller-owned.
    pub fn deinit(self: *Set) void {
        self.items.deinit(self.allocator);
    }
    /// Append a borrowed `Migration` (struct copy; bytes stay borrowed).
    /// Fails only on allocation failure. Order is caller-controlled; `Runner`
    /// sorts by version and rejects duplicates.
    pub fn add(self: *Set, migration: Migration) !void {
        try self.items.append(self.allocator, migration);
    }
};
