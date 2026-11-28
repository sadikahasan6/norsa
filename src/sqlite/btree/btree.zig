//! Page framing plus a sorted in-memory key to payload map.
//!
//! `BTree` owns its payload copies; `get` borrows until the next mutation.
//! Bad headers fail `InvalidHeader`, unfittable pages `PageOverflow`.

const std = @import("std");
const varint = @import("../format/varint.zig");

/// One sorted map entry: key plus an owned payload copy.
pub const Entry = struct {
    /// Sort key (table rowid or index key prefix).
    key: u64,
    /// Owned payload bytes (freed on replace/remove/deinit).
    payload: []u8,
};

/// On-disk b-tree page kinds (SQLite flag values).
pub const PageType = enum(u8) {
    /// Interior index page (flag 0x02): child pointers + separator payloads.
    interiorIndex = 0x02,
    /// Interior table page (flag 0x05): child pointers + separator rowids.
    interiorTable = 0x05,
    /// Leaf index page (flag 0x0a): payload cells only.
    leafIndex = 0x0a,
    /// Leaf table page (flag 0x0d): payload + rowid cells only.
    leafTable = 0x0d,
};

/// Decoded 8- or 12-byte b-tree page header. Interior pages carry `rightChild`.
pub const PageHeader = struct {
    /// Page kind (drives the 8 vs 12 byte header size).
    pageType: PageType,
    /// First freeblock offset (0 = none; preserved verbatim).
    firstFreeblock: u16 = 0,
    /// Number of cell pointers in the pointer array.
    cellCount: u16 = 0,
    /// Start of the cell-content area (0 when the page holds no cells).
    cellContentStart: u16 = 0,
    /// Fragmented free bytes count (preserved verbatim).
    fragmentedFreeBytes: u8 = 0,
    /// Rightmost child (interior pages only).
    rightChild: ?u32 = null,

    /// Byte offset of the b-tree header (100 on page 1 for the db header).
    pub fn headerOffset(pageNumber: u32) usize {
        return if (pageNumber == 1) 100 else 0;
    }

    /// Header length for a kind: 12 for interior, 8 for leaf pages.
    pub fn headerSize(pageType: PageType) usize {
        return switch (pageType) {
            .interiorTable, .interiorIndex => 12,
            .leafTable, .leafIndex => 8,
        };
    }

    /// Parses and validates a page header. Short buffers fail `InvalidHeader`.
    pub fn decode(page: []const u8, pageNumber: u32) !PageHeader {
        const offset = headerOffset(pageNumber);
        if (page.len < offset + 8) return error.InvalidHeader;
        const typeByte = page[offset];
        const pageType: PageType = switch (typeByte) {
            0x02 => .interiorIndex,
            0x05 => .interiorTable,
            0x0a => .leafIndex,
            0x0d => .leafTable,
            else => return error.InvalidHeader,
        };
        const hSize = headerSize(pageType);
        if (page.len < offset + hSize) return error.InvalidHeader;
        const firstFreeblock = (@as(u16, page[offset + 1]) << 8) | page[offset + 2];
        const cellCount = (@as(u16, page[offset + 3]) << 8) | page[offset + 4];
        const cellContentStart = (@as(u16, page[offset + 5]) << 8) | page[offset + 6];
        const fragmentedFreeBytes = page[offset + 7];
        var rightChild: ?u32 = null;
        if (hSize == 12) {
            rightChild = std.mem.readInt(u32, page[offset + 8 .. offset + 12][0..4], .big);
        }
        return .{
            .pageType = pageType,
            .firstFreeblock = firstFreeblock,
            .cellCount = cellCount,
            .cellContentStart = cellContentStart,
            .fragmentedFreeBytes = fragmentedFreeBytes,
            .rightChild = rightChild,
        };
    }

    /// Serializes the header at the page's header offset.
    pub fn encode(self: PageHeader, page: []u8, pageNumber: u32) void {
        const offset = headerOffset(pageNumber);
        std.debug.assert(offset + headerSize(self.pageType) <= page.len);
        std.debug.assert(self.pageType == .interiorTable or self.pageType == .interiorIndex or self.rightChild == null);
        page[offset] = @intFromEnum(self.pageType);
        page[offset + 1] = @truncate(self.firstFreeblock >> 8);
        page[offset + 2] = @truncate(self.firstFreeblock);
        page[offset + 3] = @truncate(self.cellCount >> 8);
        page[offset + 4] = @truncate(self.cellCount);
        page[offset + 5] = @truncate(self.cellContentStart >> 8);
        page[offset + 6] = @truncate(self.cellContentStart);
        page[offset + 7] = self.fragmentedFreeBytes;
        if (self.rightChild) |rc| {
            std.mem.writeInt(u32, page[offset + 8 .. offset + 12][0..4], rc, .big);
        }
    }
};

/// Writes a big-endian u16 cell-pointer slot (encode path only).
///
/// Safety: bounds-checked like `sqlite_image.putU16` — short pages return
/// `PageOverflow` instead of writing out of bounds.
fn putU16(bytes: []u8, offset: usize, value: u16) !void {
    if (offset + 2 > bytes.len) return error.PageOverflow;
    bytes[offset] = @truncate(value >> 8);
    bytes[offset + 1] = @truncate(value);
}

/// Builds a table-leaf page from pre-framed cells. Unfittable cells fail `PageOverflow`.
pub fn formatLeafTablePage(page: []u8, pageNumber: u32, cells: []const []const u8, pageSize: usize) !void {
    if (page.len < pageSize) return error.PageOverflow;
    const hOffset = PageHeader.headerOffset(pageNumber);
    const hSize = PageHeader.headerSize(.leafTable);
    const header = hOffset;
    if (cells.len > 0xffff) return error.PageOverflow;
    if (header + hSize > pageSize) return error.PageOverflow;
    const arrayBytes = cells.len * 2;
    if (header + hSize + arrayBytes > pageSize) return error.PageOverflow;
    const reservedEnd = header + hSize + arrayBytes;
    var content = pageSize;
    for (cells) |item| {
        if (item.len > content - reservedEnd) return error.PageOverflow;
        content -= item.len;
        @memcpy(page[content .. content + item.len], item);
    }
    const cellContentStart: u16 = if (cells.len == 0) 0 else @intCast(content);
    const ph = PageHeader{
        .pageType = .leafTable,
        .firstFreeblock = 0,
        .cellCount = @intCast(cells.len),
        .cellContentStart = cellContentStart,
        .fragmentedFreeBytes = 0,
    };
    ph.encode(page, pageNumber);
    content = pageSize;
    for (cells, 0..) |item, index| {
        content -= item.len;
        try putU16(page, header + hSize + index * 2, @intCast(content));
    }
}

/// Builds a table-interior page from child pointers and separator rowids.
/// Mismatched lengths fail `InvalidParam`; unfittable cells fail `PageOverflow`.
pub fn formatInteriorTablePage(page: []u8, pageNumber: u32, leftChildren: []const u32, keys: []const u64, rightChild: u32, pageSize: usize) !void {
    if (page.len < pageSize) return error.PageOverflow;
    if (leftChildren.len != keys.len) return error.InvalidParam;
    const hOffset = PageHeader.headerOffset(pageNumber);
    const hSize = PageHeader.headerSize(.interiorTable);
    const header = hOffset;
    if (header + hSize > pageSize) return error.PageOverflow;
    if (leftChildren.len > 0xffff) return error.PageOverflow;
    const arrayBytes = leftChildren.len * 2;
    if (header + hSize + arrayBytes > pageSize) return error.PageOverflow;
    const reservedEnd = header + hSize + arrayBytes;
    var content = pageSize;

    for (leftChildren, 0..) |leftChild, index| {
        var keyBuf: [9]u8 = undefined;
        const keyLen = try varint.encode(keys[index], &keyBuf);
        const cellSize = 4 + keyLen;
        if (cellSize > content - reservedEnd) return error.PageOverflow;
        content -= cellSize;
        std.mem.writeInt(u32, page[content .. content + 4][0..4], leftChild, .big);
        @memcpy(page[content + 4 .. content + 4 + keyLen], keyBuf[0..keyLen]);
    }

    const ph = PageHeader{
        .pageType = .interiorTable,
        .firstFreeblock = 0,
        .cellCount = @intCast(leftChildren.len),
        .cellContentStart = if (leftChildren.len == 0) 0 else @intCast(content),
        .fragmentedFreeBytes = 0,
        .rightChild = rightChild,
    };
    ph.encode(page, pageNumber);

    // Second pass regenerates the same offsets (validated to fit above, so
    // the subtractions cannot underflow here).
    content = pageSize;
    for (0..leftChildren.len) |index| {
        var keyBuf: [9]u8 = undefined;
        const keyLen = try varint.encode(keys[index], &keyBuf);
        content -= 4 + keyLen;
        try putU16(page, header + hSize + index * 2, @intCast(content));
    }
}

/// Builds an index-leaf page from pre-framed cells (checked like the
/// table-leaf variant).
pub fn formatLeafIndexPage(page: []u8, pageNumber: u32, cells: []const []const u8, pageSize: usize) !void {
    if (page.len < pageSize) return error.PageOverflow;
    const hOffset = PageHeader.headerOffset(pageNumber);
    const hSize = PageHeader.headerSize(.leafIndex);
    const header = hOffset;
    if (cells.len > 0xffff) return error.PageOverflow;
    if (header + hSize > pageSize) return error.PageOverflow;
    const arrayBytes = cells.len * 2;
    if (header + hSize + arrayBytes > pageSize) return error.PageOverflow;
    const reservedEnd = header + hSize + arrayBytes;
    var content = pageSize;
    for (cells) |item| {
        if (item.len > content - reservedEnd) return error.PageOverflow;
        content -= item.len;
        @memcpy(page[content .. content + item.len], item);
    }
    const cellContentStart: u16 = if (cells.len == 0) 0 else @intCast(content);
    const ph = PageHeader{
        .pageType = .leafIndex,
        .firstFreeblock = 0,
        .cellCount = @intCast(cells.len),
        .cellContentStart = cellContentStart,
        .fragmentedFreeBytes = 0,
    };
    ph.encode(page, pageNumber);
    content = pageSize;
    for (cells, 0..) |item, index| {
        content -= item.len;
        try putU16(page, header + hSize + index * 2, @intCast(content));
    }
}

/// Builds an index-interior page from child pointers + separator payloads.
///
/// Same contract as the table-interior variant (allocation-free two-pass
/// offsets, `InvalidParam` on length mismatch, `PageOverflow` when unfitted).
pub fn formatInteriorIndexPage(page: []u8, pageNumber: u32, leftChildren: []const u32, payloads: []const []const u8, rightChild: u32, pageSize: usize) !void {
    if (page.len < pageSize) return error.PageOverflow;
    if (leftChildren.len != payloads.len) return error.InvalidParam;
    const hOffset = PageHeader.headerOffset(pageNumber);
    const hSize = PageHeader.headerSize(.interiorIndex);
    const header = hOffset;
    if (header + hSize > pageSize) return error.PageOverflow;
    if (leftChildren.len > 0xffff) return error.PageOverflow;
    const arrayBytes = leftChildren.len * 2;
    if (header + hSize + arrayBytes > pageSize) return error.PageOverflow;
    const reservedEnd = header + hSize + arrayBytes;
    var content = pageSize;

    for (leftChildren, 0..) |leftChild, index| {
        var lenBuf: [9]u8 = undefined;
        const lenBytes = try varint.encode(payloads[index].len, &lenBuf);
        const cellSize = 4 + lenBytes + payloads[index].len;
        if (cellSize > content - reservedEnd) return error.PageOverflow;
        content -= cellSize;
        std.mem.writeInt(u32, page[content .. content + 4][0..4], leftChild, .big);
        @memcpy(page[content + 4 .. content + 4 + lenBytes], lenBuf[0..lenBytes]);
        @memcpy(page[content + 4 + lenBytes .. content + 4 + lenBytes + payloads[index].len], payloads[index]);
    }

    const ph = PageHeader{
        .pageType = .interiorIndex,
        .firstFreeblock = 0,
        .cellCount = @intCast(leftChildren.len),
        .cellContentStart = if (leftChildren.len == 0) 0 else @intCast(content),
        .fragmentedFreeBytes = 0,
        .rightChild = rightChild,
    };
    ph.encode(page, pageNumber);

    content = pageSize;
    for (0..leftChildren.len) |index| {
        var lenBuf: [9]u8 = undefined;
        const lenBytes = try varint.encode(payloads[index].len, &lenBuf);
        content -= 4 + lenBytes + payloads[index].len;
        try putU16(page, header + hSize + index * 2, @intCast(content));
    }
}

/// Sorted in-memory key to payload map. `get` borrows; `deinit` frees payloads.
pub const BTree = struct {
    /// Allocator for payload copies and the entry list.
    allocator: std.mem.Allocator,
    /// Entries in ascending key order.
    entries: std.ArrayList(Entry),

    /// Creates an empty map (no allocation until the first `put`).
    pub fn init(allocator: std.mem.Allocator) BTree {
        return .{ .allocator = allocator, .entries = .empty };
    }
    /// Frees every payload copy and the entry list.
    pub fn deinit(self: *BTree) void {
        for (self.entries.items) |entry| self.allocator.free(entry.payload);
        self.entries.deinit(self.allocator);
    }

    /// Lower-bound index of `key` (first entry with key >= target).
    fn position(self: *const BTree, key: u64) usize {
        var low: usize = 0;
        var high = self.entries.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.entries.items[middle].key < key) low = middle + 1 else high = middle;
        }
        return low;
    }

    /// Inserts or replaces `key`, duping `payload` first so the caller's
    /// slice needs no lifetime beyond the call.
    pub fn put(self: *BTree, key: u64, payload: []const u8) !void {
        const owned = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(owned);
        const index = self.position(key);
        if (index < self.entries.items.len and self.entries.items[index].key == key) {
            self.allocator.free(self.entries.items[index].payload);
            self.entries.items[index].payload = owned;
            return;
        }
        try self.entries.insert(self.allocator, index, .{ .key = key, .payload = owned });
    }

    /// Returns the borrowed payload for `key`, or `null` when absent.
    pub fn get(self: *const BTree, key: u64) ?[]const u8 {
        const index = self.position(key);
        if (index < self.entries.items.len and self.entries.items[index].key == key) return self.entries.items[index].payload;
        return null;
    }

    /// Deletes `key`, freeing its payload. Returns false when absent.
    pub fn remove(self: *BTree, key: u64) bool {
        const index = self.position(key);
        if (index >= self.entries.items.len or self.entries.items[index].key != key) return false;
        const entry = self.entries.orderedRemove(index);
        self.allocator.free(entry.payload);
        return true;
    }
};
