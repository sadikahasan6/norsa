//! Secondary index overlay mapping keys to rowids.
//!
//! Owns its `BTree` with 8-byte big-endian rowid payloads.
//! Misses and short payloads read as `null`.

const std = @import("std");
const BTree = @import("btree.zig").BTree;

/// Owned secondary-index map from index key to table rowid.
pub const Index = struct {
    /// Backing map (payloads are 8-byte big-endian rowids).
    tree: BTree,

    /// Creates an empty index (no allocation until the first `insert`).
    pub fn init(allocator: std.mem.Allocator) Index {
        return .{ .tree = BTree.init(allocator) };
    }

    /// Frees all stored rowid payloads.
    pub fn deinit(self: *Index) void {
        self.tree.deinit();
    }

    /// Maps `key` to `rid`, overwriting any previous rowid for the key.
    pub fn insert(self: *Index, key: u64, rid: u64) !void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, rid, .big);
        try self.tree.put(key, &bytes);
    }

    /// Looks up the rowid for `key`, or `null` when absent or corrupt.
    pub fn rowid(self: *const Index, key: u64) ?u64 {
        const value = self.tree.get(key) orelse return null;
        if (value.len < 8) return null;
        return std.mem.readInt(u64, value[0..8], .big);
    }

    /// Number of indexed keys.
    pub fn count(self: *const Index) usize {
        return self.tree.entries.items.len;
    }

    /// Deletes `key`. Returns false when the key was absent.
    pub fn remove(self: *Index, key: u64) bool {
        return self.tree.remove(key);
    }
};
