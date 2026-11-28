//! Ordered cursor over an in-memory `BTree`.
//!
//! The cursor borrows the tree and never allocates.
//! Out-of-range positions are invalid, never a panic.

const std = @import("std");
const BTree = @import("btree.zig").BTree;

/// Borrowed traversal position over a `BTree`.
pub const Cursor = struct {
    /// Borrowed map (must outlive the cursor).
    tree: *const BTree,
    /// Position; `entries.len` means invalid/past-the-end.
    index: usize = 0,

    /// Positions at the smallest key (invalid when the tree is empty).
    pub fn first(tree: *const BTree) Cursor {
        return .{ .tree = tree, .index = 0 };
    }

    /// Positions at the largest key (index 0, hence invalid, when empty).
    pub fn last(tree: *const BTree) Cursor {
        const len = tree.entries.items.len;
        return .{ .tree = tree, .index = if (len > 0) len - 1 else 0 };
    }

    /// Whether the cursor addresses a live entry.
    pub fn valid(self: Cursor) bool {
        return self.index < self.tree.entries.items.len;
    }

    /// Advances one entry; parks at `len` (invalid) past the last entry.
    pub fn next(self: *Cursor) void {
        if (self.valid()) self.index += 1;
    }

    /// Steps back one entry; stepping back from index 0 parks invalid.
    pub fn prev(self: *Cursor) void {
        if (self.index > 0) {
            self.index -= 1;
        } else {
            self.index = self.tree.entries.items.len;
        }
    }

    /// Seeks the first entry with key >= `targetKey` (may park invalid).
    pub fn seekGE(self: *Cursor, targetKey: u64) void {
        var low: usize = 0;
        var high = self.tree.entries.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.tree.entries.items[middle].key < targetKey) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        self.index = low;
    }

    /// Seeks the last entry with key <= `targetKey`.
    pub fn seekLE(self: *Cursor, targetKey: u64) void {
        self.seekGE(targetKey);
        if (self.valid()) {
            if (self.tree.entries.items[self.index].key > targetKey) {
                if (self.index > 0) {
                    self.index -= 1;
                } else {
                    self.index = self.tree.entries.items.len;
                }
            }
        } else {
            if (self.tree.entries.items.len > 0) {
                self.index = self.tree.entries.items.len - 1;
            }
        }
    }

    /// Seeks an exact key. Returns true and positions on it when present;
    /// otherwise parks invalid and returns false.
    pub fn seekEQ(self: *Cursor, targetKey: u64) bool {
        self.seekGE(targetKey);
        if (self.valid() and self.tree.entries.items[self.index].key == targetKey) {
            return true;
        }
        self.index = self.tree.entries.items.len;
        return false;
    }

    /// Current key, or `null` when invalid.
    pub fn key(self: Cursor) ?u64 {
        return if (self.valid()) self.tree.entries.items[self.index].key else null;
    }

    /// Current borrowed payload, or `null` when invalid.
    pub fn value(self: Cursor) ?[]const u8 {
        return if (self.valid()) self.tree.entries.items[self.index].payload else null;
    }

    /// Total entries in the tree (independent of position).
    pub fn count(self: Cursor) usize {
        return self.tree.entries.items.len;
    }
};
