//! Rollback-journal header codec plus page-record framing.
//!
//! `encode` fills a caller buffer; `decode` borrows its input.
//! Bad magic or geometry fails with `InvalidJournal`.

const std = @import("std");
const limits = @import("../sql/limits.zig");

/// Journal header length in bytes.
pub const headerSize = 28;

/// Magic prefix identifying a SQLite rollback journal.
pub const magic = [_]u8{ 0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7 };

/// Per-page record header: big-endian page number.
pub const pageRecordHeaderSize = 4;

/// Maximum journal payload we will allocate during recovery.
pub const maxJournalBytes: usize = 256 * 1024 * 1024;

/// In-memory view of the journal header, laid out exactly as SQLite's
/// `readJournalHdr` in `pager.c` expects: magic, record count, checksum
/// nonce, database size at transaction start, sector size, page size.
/// `nonce`/`dbSize`/`pageCount` are informational (any u32 survives the
/// round trip); geometry is validated on decode. Zero `sectorSize` means
/// no alignment.
pub const JournalHeader = struct {
    /// Number of page records following this header (informational).
    pageCount: u32 = 0,
    /// Checksum randomizer for the following records (informational).
    nonce: u32 = 0,
    /// Database size in pages when the transaction started (informational).
    dbSize: u32 = 0,
    /// Device sector size, or 0 for "no constraint".
    sectorSize: u32 = 512,
    /// Database page size (must match the main file).
    pageSize: u32 = 4096,

    /// Serializes into `out` (no failure modes; all 28 bytes assigned).
    pub fn encode(self: JournalHeader, out: *[headerSize]u8) void {
        @memcpy(out[0..8], &magic);
        std.mem.writeInt(u32, out[8..12], self.pageCount, .big);
        std.mem.writeInt(u32, out[12..16], self.nonce, .big);
        std.mem.writeInt(u32, out[16..20], self.dbSize, .big);
        std.mem.writeInt(u32, out[20..24], self.sectorSize, .big);
        std.mem.writeInt(u32, out[24..28], self.pageSize, .big);
    }

    /// Parses and validates a journal header.
    /// Bad magic, truncation, or geometry fails here because it would
    /// corrupt recovery.
    pub fn decode(bytes: []const u8) error{InvalidJournal}!JournalHeader {
        if (bytes.len < headerSize) return error.InvalidJournal;
        if (!std.mem.eql(u8, bytes[0..8], &magic)) return error.InvalidJournal;
        const pageCount = std.mem.readInt(u32, bytes[8..12], .big);
        const nonce = std.mem.readInt(u32, bytes[12..16], .big);
        const dbSize = std.mem.readInt(u32, bytes[16..20], .big);
        const sectorSize = std.mem.readInt(u32, bytes[20..24], .big);
        const pageSize = std.mem.readInt(u32, bytes[24..28], .big);
        if (pageSize < 512 or pageSize > limits.max_page_size or (pageSize & (pageSize - 1)) != 0) return error.InvalidJournal;
        // Sector sizes follow the reference (`readJournalHdr` in `pager.c`):
        // powers of two in 32..65536. Zero stays accepted as this engine's
        // "no constraint" marker (the reference writer never emits it).
        if (sectorSize != 0 and (sectorSize < 32 or sectorSize > 65536 or (sectorSize & (sectorSize - 1)) != 0)) return error.InvalidJournal;
        return .{ .pageCount = pageCount, .nonce = nonce, .dbSize = dbSize, .sectorSize = sectorSize, .pageSize = pageSize };
    }
};

/// Builds a rollback journal image: header plus one record per journaled page.
/// Every record stores the full page image (including page 1's 100-byte
/// database header), matching `pager.c`.
pub fn encodeJournal(
    allocator: std.mem.Allocator,
    oldImage: []const u8,
    pageSize: u32,
    nonce: u32,
) ![]u8 {
    if (pageSize < 512 or pageSize > limits.max_page_size or (pageSize & (pageSize - 1)) != 0) return error.InvalidJournal;
    if (oldImage.len < pageSize) return error.InvalidJournal;
    const pageCount: u32 = @intCast(@divFloor(oldImage.len, pageSize));
    if (pageCount == 0) return error.InvalidJournal;
    var pages: std.ArrayList(u32) = .empty;
    defer pages.deinit(allocator);
    var pageNo: u32 = 1;
    while (pageNo <= pageCount) : (pageNo += 1) try pages.append(allocator, pageNo);
    return encodeJournalPages(allocator, oldImage, pageSize, nonce, pageCount, pages.items);
}

/// Builds a rollback journal holding only `pages` (1-based numbers into
/// `oldImage`), for commits that rewrite just the changed pages.
/// `dbSizePages` is the database size in pages when the transaction
/// started — recovery truncates the restored image to it, so pages that
/// only exist in the new image need (and get) no record.
pub fn encodeJournalPages(
    allocator: std.mem.Allocator,
    oldImage: []const u8,
    pageSize: u32,
    nonce: u32,
    dbSizePages: u32,
    pages: []const u32,
) ![]u8 {
    if (pageSize < 512 or pageSize > limits.max_page_size or (pageSize & (pageSize - 1)) != 0) return error.InvalidJournal;
    if (oldImage.len < pageSize) return error.InvalidJournal;
    const recordSize = pageRecordHeaderSize + pageSize;
    const total = headerSize + pages.len * recordSize;
    if (total > maxJournalBytes) return error.InvalidJournal;
    for (pages) |pageNo| {
        if (pageNo == 0) return error.InvalidJournal;
        const pageStart = @as(usize, pageNo - 1) * pageSize;
        if (pageStart + pageSize > oldImage.len) return error.InvalidJournal;
    }
    var out = try allocator.alloc(u8, total);
    errdefer allocator.free(out);
    const hdr = JournalHeader{
        .pageCount = @intCast(pages.len),
        .nonce = nonce,
        .dbSize = dbSizePages,
        .sectorSize = 512,
        .pageSize = pageSize,
    };
    hdr.encode(out[0..headerSize]);
    var offset: usize = headerSize;
    for (pages) |pageNo| {
        std.mem.writeInt(u32, out[offset .. offset + 4][0..4], pageNo, .big);
        const pageStart = @as(usize, pageNo - 1) * pageSize;
        // Full page image including page 1's database header (pager.c
        // writes `pageSize` bytes per record for every page).
        @memcpy(out[offset + 4 .. offset + 4 + pageSize], oldImage[pageStart .. pageStart + pageSize]);
        offset += recordSize;
    }
    return out;
}

/// One decoded page record: 1-based page number plus the full journaled
/// page image (including page 1's database header).
pub const PageRecord = struct { pageNumber: u32, data: []const u8 };

/// Applies journal page records onto `image` (in place), restoring the
/// pre-transaction state. `image` must already be large enough for every
/// journaled page. The record count comes from the body length (as in
/// `pager.c`), so subset journals holding only the changed pages apply
/// the same way whole-image ones do.
pub fn applyJournal(image: []u8, bytes: []const u8) error{InvalidJournal}!void {
    const header = try JournalHeader.decode(bytes);
    const pageSize: usize = header.pageSize;
    const recordSize = pageRecordHeaderSize + pageSize;
    const body = bytes[headerSize..];
    if (body.len % recordSize != 0) return error.InvalidJournal;
    const recordCount = body.len / recordSize;
    var offset: usize = 0;
    var i: usize = 0;
    while (i < recordCount) : (i += 1) {
        const pageNo = std.mem.readInt(u32, body[offset .. offset + 4][0..4], .big);
        if (pageNo == 0) return error.InvalidJournal;
        const pageStart = @as(usize, pageNo - 1) * pageSize;
        if (pageStart + pageSize > image.len) return error.InvalidJournal;
        @memcpy(image[pageStart .. pageStart + pageSize], body[offset + 4 .. offset + 4 + pageSize]);
        offset += recordSize;
    }
}

test "a subset journal restores only its pages" {
    const allocator = std.testing.allocator;
    const pageSize = 512;
    var old: [pageSize * 3]u8 = undefined;
    @memset(old[0..pageSize], 1);
    @memset(old[pageSize..][0..pageSize], 2);
    @memset(old[pageSize * 2 ..], 3);

    const jb = try encodeJournalPages(allocator, &old, pageSize, 7, 3, &.{ 1, 3 });
    defer allocator.free(jb);
    const hdr = try JournalHeader.decode(jb);
    try std.testing.expectEqual(@as(u32, 2), hdr.pageCount);
    try std.testing.expectEqual(@as(u32, 3), hdr.dbSize);

    var image = old;
    @memset(image[0..pageSize], 9);
    @memset(image[pageSize * 2 ..], 9);
    try applyJournal(&image, jb);
    try std.testing.expectEqual(@as(u8, 1), image[0]);
    try std.testing.expectEqual(@as(u8, 2), image[pageSize]);
    try std.testing.expectEqual(@as(u8, 3), image[pageSize * 2]);
}

test "the whole-image journal still round-trips" {
    const allocator = std.testing.allocator;
    const pageSize = 512;
    var old: [pageSize * 2]u8 = undefined;
    @memset(old[0..pageSize], 4);
    @memset(old[pageSize..], 5);

    const jb = try encodeJournal(allocator, &old, pageSize, 1);
    defer allocator.free(jb);

    var image = old;
    @memset(&image, 0);
    try applyJournal(&image, jb);
    try std.testing.expectEqualSlices(u8, &old, &image);
}
