//! Minimal view over one raw page image.
//!
//! `Page` borrows the caller's bytes and never allocates.
//! Unknown types read as `null`; short writes fail `InvalidPage`.

const std = @import("std");

/// On-disk b-tree page kinds (interior vs leaf, table vs index).
pub const PageType = enum(u8) { tableInterior = 0x05, tableLeaf = 0x0d, indexInterior = 0x02, indexLeaf = 0x0a };

/// Borrowed view over one raw page image.
pub const Page = struct {
    /// Raw page image (length should equal the database page size).
    bytes: []u8,
    /// 1-based page number (page 1 carries the database header).
    pageNumber: u32,

    /// Creates a view; no validation (use `pageType`/`setPageType` for that).
    pub fn init(bytes: []u8, pageNumber: u32) Page {
        return .{ .bytes = bytes, .pageNumber = pageNumber };
    }

    /// Byte offset where the b-tree header starts (100 on page 1).
    ///
    /// Why page 1 differs: the first 100 bytes hold the database header, so
    /// the b-tree cell-pointer array starts later there than on other pages.
    pub fn headerOffset(self: Page) usize {
        return if (self.pageNumber == 1) 100 else 0;
    }

    /// Reads the page-type flag, or `null` when the buffer is too short or
    /// the flag is not a known SQLite page kind (corrupt/foreign data stays
    /// safely unrecognized instead of misinterpreted).
    pub fn pageType(self: Page) ?PageType {
        const offset = self.headerOffset();
        if (offset >= self.bytes.len) return null;
        return std.enums.fromInt(PageType, self.bytes[offset]);
    }

    /// Writes the page-type flag. Short buffers fail `InvalidPage`.
    pub fn setPageType(self: Page, kind: PageType) error{InvalidPage}!void {
        if (self.pageNumber == 0) return error.InvalidPage;
        const offset = self.headerOffset();
        if (offset >= self.bytes.len) return error.InvalidPage;
        self.bytes[offset] = @intFromEnum(kind);
    }
};
