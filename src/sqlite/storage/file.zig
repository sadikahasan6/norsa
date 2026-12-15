//! Raw database file access: pages, header, payload and WAL sidecar.
//!
//! Owns the OS handle and page geometry; callers own returned buffers and
//! free them. Corrupt or short data fails closed; oversized reads are
//! rejected before allocating. Page size is a power of two in 512..32768.

const std = @import("std");
const Io = std.Io;
const Header = @import("../format/header.zig").Header;
const headerSize = @import("../format/header.zig").size;
const limits = @import("../sql/limits.zig");
const wal = @import("wal.zig");
const journal = @import("journal.zig");
const sqliteImage = @import("sqlite_image.zig");
/// Page size used when creating a brand-new database file.
const pageSizeDefault: usize = limits.default_page_size;
/// Upper bound for any single image/WAL/payload allocation.
///
/// Why capped: these buffers are sized from on-disk lengths, so an unchecked
/// `alloc(stat.size)` would let a corrupt length force a multi-GB allocation.
/// 256 MiB matches `wal.maxRecoveryBytes` and far exceeds test workloads.
pub const maxImageBytes: usize = 256 * 1024 * 1024;

/// Number of timestamped backup copies kept beside the database.
///
/// Why bounded: every successful write makes a fresh copy. Without a cap
/// the folder grows without limit. 10 keeps the last 10 good states, far
/// enough back to undo a bad save a few operations ago, without wasting
/// much disk space (10 x a small database file).
pub const maxBackups: usize = 10;
/// Prefix for every backup file name. Kept short because pruning matches it.

/// Owned handle to one database file plus its cached geometry.
///
/// Lifetime: created by `open`, released by `close`. The `threaded` IO
/// context must outlive `file`; both are torn down in `close`, so no method
/// may be called after `close`.
pub const DatabaseFile = struct {
    /// Allocator for `path` and all caller-owned read buffers.
    allocator: std.mem.Allocator,
    /// Owned copy of the open path (also the base for the `-wal` path).
    path: []u8,
    /// IO context backing `file`; destroyed on `close`.
    threaded: Io.Threaded,
    /// Open OS file handle.
    file: Io.File,
    /// Validated page size (power of two, 512..32768).
    pageSize: usize,
    /// Cached PRAGMA user_version (flushed into images on write).
    userVersion: u32 = 0,
    /// Cached PRAGMA application_id (flushed into images on write).
    applicationId: u32 = 0,
    /// Cached schema cookie (flushed into images on write).
    schemaVersion: u32 = 1,
    /// When true, `writeImage` appends frames to `-wal` instead of the base.
    walEnabled: bool = false,
    /// Saves a safe copy of each committed image under `<db-dir>/backups/`.
    ///
    /// Why a flag on the file: `writeImage`/`syncImage` are the single write
    /// point for every path (exec, DSL, transactions), so one switch covers
    /// all writes. Off means the copy hook below does nothing.
    backupsEnabled: bool = true,
    /// Monotonic file change counter (header offset 24); incremented on
    /// every non-WAL `writeImage` and stamped into the outgoing image.
    changeCounter: u32 = 0,
    /// Unix seconds of the last backup copy. 0 means no copy yet.
    ///
    /// Why: only the latest state per second is kept. Two writes in the
    /// same second would make two identical-name copies; the second wins.
    backupSecond: i64 = 0,

    /// Opens (creating when missing) the database at `path`.
    ///
    /// A zero-length file is initialized with a fresh header + one empty
    /// table-leaf page. Otherwise the stored header is decoded and its page
    /// size validated (power of two, 512..`limits.max_page_size`); anything
    /// else returns `InvalidHeader`/`InvalidPageSize`. The returned struct
    /// owns its path copy and IO context — call `close` exactly once.
    pub fn open(allocator: std.mem.Allocator, path: []const u8) !DatabaseFile {
        var threaded: Io.Threaded = .init(allocator, .{});
        errdefer threaded.deinit();
        const io = threaded.io();
        const file = Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => try Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false }),
            else => return err,
        };
        const ownedPath = try allocator.dupe(u8, path);
        var result = DatabaseFile{ .allocator = allocator, .path = ownedPath, .threaded = threaded, .file = file, .pageSize = pageSizeDefault };
        errdefer result.close();
        // Crash recovery first so the header we read reflects restored pages.
        try result.recoverJournalIfNeeded();
        // Sticky WAL: a non-empty `-wal` sidecar means the last session left
        // the database in WAL mode; reopen continues in WAL until checkpoint
        // / journal_mode=DELETE removes the sidecar.
        if (try result.hasNonEmptyWal()) result.walEnabled = true;
        const stat = try file.stat(io);
        if (stat.size == 0) {
            var bytes: [headerSize]u8 = undefined;
            const header = Header{ .databaseSizePages = 1 };
            header.encode(&bytes);
            try file.writePositionalAll(io, &bytes, 0);
            var page: [pageSizeDefault - headerSize]u8 = std.mem.zeroes([pageSizeDefault - headerSize]u8);
            page[0] = 0x0d;
            page[5] = 0x10;
            page[6] = 0x00;
            try file.writePositionalAll(io, &page, headerSize);
        } else {
            var bytes: [headerSize]u8 = undefined;
            const n = try file.readPositional(io, &.{bytes[0..]}, 0);
            if (n != headerSize) return error.InvalidHeader;
            const header = try Header.decode(&bytes);
            if (header.pageSize < 512 or header.pageSize > limits.max_page_size or (header.pageSize & (header.pageSize - 1)) != 0) return error.InvalidPageSize;
            result.pageSize = header.pageSize;
            result.userVersion = header.userVersion;
            result.applicationId = header.applicationId;
            result.schemaVersion = header.schemaCookie;
            result.changeCounter = header.changeCounter;
        }
        return result;
    }

    /// Releases the file handle, IO context, and owned path. Idempotent only
    /// in the sense that it must be called exactly once per `open`.
    pub fn close(self: *DatabaseFile) void {
        self.file.close(self.threaded.io());
        self.threaded.deinit();
        self.allocator.free(self.path);
    }

    /// Builds the owned `-journal` sidecar path (`path ++ "-journal"`).
    fn journalPath(self: *DatabaseFile) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}-journal", .{self.path});
    }

    /// Reads the whole `-journal` sidecar, or `null` when missing/empty.
    fn readJournalSidecar(self: *DatabaseFile) !?[]u8 {
        const path = try self.journalPath();
        defer self.allocator.free(path);
        const io = self.threaded.io();
        var journalFile = Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer journalFile.close(io);
        const stat = try journalFile.stat(io);
        if (stat.size == 0) return null;
        const length: usize = std.math.cast(usize, stat.size) orelse return error.InvalidJournal;
        if (length > journal.maxJournalBytes) return error.InvalidJournal;
        const bytes = try self.allocator.alloc(u8, length);
        errdefer self.allocator.free(bytes);
        const n = try journalFile.readPositional(io, &.{bytes}, 0);
        if (n != bytes.len) return error.InvalidJournal;
        return bytes;
    }

    /// Restores pages from a leftover journal (if any) and deletes it.
    /// Called once from `open` before the header is read.
    fn recoverJournalIfNeeded(self: *DatabaseFile) !void {
        const journalBytes = try self.readJournalSidecar() orelse return;
        defer self.allocator.free(journalBytes);
        const hdr = try journal.JournalHeader.decode(journalBytes);
        // Prefer the journal's page size over the default we were opened with.
        self.pageSize = hdr.pageSize;
        // The restored length is the database size when the transaction
        // started (dbSize). Subset journals record fewer pages than that;
        // whole-image ones have dbSize == pageCount. Fall back to the
        // record count for any journal without a dbSize.
        const needPages: usize = if (hdr.dbSize > 0) hdr.dbSize else hdr.pageCount;
        const needBytes = needPages * self.pageSize;
        if (needBytes > maxImageBytes) return error.InvalidJournal;
        const stat = try self.file.stat(self.threaded.io());
        const fileLen: usize = if (stat.size == 0) 0 else std.math.cast(usize, stat.size) orelse return error.InvalidJournal;
        var image = try self.allocator.alloc(u8, @max(needBytes, fileLen));
        defer self.allocator.free(image);
        if (fileLen > 0) {
            _ = try self.file.readPositional(self.threaded.io(), &.{image[0..fileLen]}, 0);
        }
        if (image.len < needBytes) return error.InvalidJournal;
        try journal.applyJournal(image, journalBytes);
        const restoredLen = needBytes;
        try self.file.writePositionalAll(self.threaded.io(), image[0..restoredLen], 0);
        try self.file.setLength(self.threaded.io(), restoredLen);
        const path = try self.journalPath();
        defer self.allocator.free(path);
        Io.Dir.cwd().deleteFile(self.threaded.io(), path) catch {};
    }

    /// Writes `bytes` as a crash-safe whole-image commit:
    /// 1. journal the current on-disk pages (commit point is journal delete),
    /// 2. write the new image,
    /// 3. fsync when requested,
    /// 4. delete the journal.
    /// On any failure before step 4 the journal remains for `open` recovery.
    fn commitJournaledImage(self: *DatabaseFile, bytes: []u8, sync: bool) !void {
        // The common case — both images page-aligned and journalable —
        // rewrites only the pages that changed (see commitDiffPages);
        // anything else falls back to the whole-image path below.
        if (try self.commitDiffPages(bytes, sync)) return;

        const io = self.threaded.io();
        // Journal the old image only when there is something to protect.
        const stat = try self.file.stat(io);
        var journalBytes: ?[]u8 = null;
        defer if (journalBytes) |jb| self.allocator.free(jb);
        if (stat.size >= self.pageSize) {
            const oldLen: usize = @min(@as(usize, @intCast(stat.size)), journal.maxJournalBytes);
            const oldImage = try self.allocator.alloc(u8, oldLen);
            defer self.allocator.free(oldImage);
            const n = try self.file.readPositional(io, &.{oldImage}, 0);
            if (n == oldLen) {
                // Round down to whole pages for the journal encoder.
                const whole = (oldLen / self.pageSize) * self.pageSize;
                if (whole >= self.pageSize) {
                    journalBytes = try journal.encodeJournal(self.allocator, oldImage[0..whole], @intCast(self.pageSize), self.changeCounter +% 1);
                    const jpath = try self.journalPath();
                    defer self.allocator.free(jpath);
                    // Incomplete journal must not survive: recovery would
                    // fail closed on a truncated sidecar.
                    var jf = Io.Dir.cwd().openFile(io, jpath, .{ .mode = .read_write }) catch |err| switch (err) {
                        error.FileNotFound => try Io.Dir.cwd().createFile(io, jpath, .{ .read = true, .truncate = true }),
                        else => return err,
                    };
                    errdefer {
                        jf.close(io);
                        Io.Dir.cwd().deleteFile(io, jpath) catch {};
                    }
                    try jf.writePositionalAll(io, journalBytes.?, 0);
                    try jf.setLength(io, journalBytes.?.len);
                    if (sync) try jf.sync(io);
                    jf.close(io);
                }
            }
        }
        // Stamp change counter (offset 24) into the outgoing image.
        if (bytes.len >= 28) {
            self.changeCounter +%= 1;
            std.mem.writeInt(u32, bytes[24..28], self.changeCounter, .big);
        }
        try self.file.writePositionalAll(io, bytes, 0);
        try self.file.setLength(io, bytes.len);
        if (sync) try self.file.sync(io);
        // Commit point: journal gone means the new image is durable.
        if (journalBytes != null) {
            const jpath = try self.journalPath();
            defer self.allocator.free(jpath);
            Io.Dir.cwd().deleteFile(io, jpath) catch {};
        }
        // Delete-mode commits rewrite the base image; any leftover `-wal`
        // from a prior WAL session is now stale and must not overlay this
        // newer base on the next open.
        if (!self.walEnabled) self.deleteWal() catch {};
    }

    /// The changed-pages commit: journal the old contents of just the
    /// pages that differ (plus any page the new image truncates away),
    /// rewrite those pages in place, resize, and delete the journal —
    /// the same commit point as `commitJournaledImage`, with write volume
    /// proportional to the change instead of the database size. Returns
    /// false (writing nothing) when the images are not in the shape this
    /// path handles, so the caller falls back to the whole-image commit.
    fn commitDiffPages(self: *DatabaseFile, bytes: []u8, sync: bool) !bool {
        const io = self.threaded.io();
        const pageSize = self.pageSize;
        const stat = self.file.stat(io) catch return false;
        if (stat.size < @as(i64, @intCast(pageSize))) return false;
        const oldLen: usize = @intCast(stat.size);
        if (oldLen % pageSize != 0) return false;
        if (bytes.len % pageSize != 0 or bytes.len == 0) return false;
        if (oldLen > journal.maxJournalBytes) return false;

        const oldImage = self.allocator.alloc(u8, oldLen) catch return false;
        defer self.allocator.free(oldImage);
        const n = self.file.readPositional(io, &.{oldImage}, 0) catch return false;
        if (n != oldLen) return false;

        // Stamp the change counter first, so page 1's diff carries it.
        self.changeCounter +%= 1;
        if (bytes.len >= 28) std.mem.writeInt(u32, bytes[24..28], self.changeCounter, .big);

        const oldPages = oldLen / pageSize;
        const newPages = bytes.len / pageSize;
        var changed: std.ArrayList(u32) = .empty;
        defer changed.deinit(self.allocator);
        var journalPages: std.ArrayList(u32) = .empty;
        defer journalPages.deinit(self.allocator);
        const maxPages = @max(oldPages, newPages);
        var p: usize = 1;
        while (p <= maxPages) : (p += 1) {
            const inOld = p <= oldPages;
            const inNew = p <= newPages;
            var differs = inOld != inNew;
            if (inOld and inNew) {
                const off = (p - 1) * pageSize;
                differs = !std.mem.eql(u8, oldImage[off..][0..pageSize], bytes[off..][0..pageSize]);
            }
            if (differs and inNew) try changed.append(self.allocator, @intCast(p));
            if (differs and inOld) try journalPages.append(self.allocator, @intCast(p));
        }

        var journalWritten = false;
        if (journalPages.items.len > 0) {
            const jb = try journal.encodeJournalPages(
                self.allocator,
                oldImage,
                @intCast(pageSize),
                self.changeCounter,
                @intCast(oldPages),
                journalPages.items,
            );
            defer self.allocator.free(jb);
            const jpath = try self.journalPath();
            defer self.allocator.free(jpath);
            // Same discipline as the whole-image path: a journal that
            // fails partway must not survive for recovery to trip on.
            var jf = Io.Dir.cwd().openFile(io, jpath, .{ .mode = .read_write }) catch |err| switch (err) {
                error.FileNotFound => try Io.Dir.cwd().createFile(io, jpath, .{ .read = true, .truncate = true }),
                else => return err,
            };
            errdefer {
                jf.close(io);
                Io.Dir.cwd().deleteFile(io, jpath) catch {};
            }
            try jf.writePositionalAll(io, jb, 0);
            try jf.setLength(io, jb.len);
            if (sync) try jf.sync(io);
            jf.close(io);
            journalWritten = true;
        }

        // Coalesce contiguous changed pages into single writes.
        var i: usize = 0;
        while (i < changed.items.len) {
            const startPage = changed.items[i];
            var endPage = startPage;
            while (i + 1 < changed.items.len and changed.items[i + 1] == endPage + 1) {
                i += 1;
                endPage = changed.items[i];
            }
            const off = @as(u64, startPage - 1) * pageSize;
            const len = @as(usize, endPage - startPage + 1) * pageSize;
            try self.file.writePositionalAll(io, bytes[@intCast(off)..][0..len], off);
            i += 1;
        }
        try self.file.setLength(io, bytes.len);
        if (sync) try self.file.sync(io);
        // Commit point, as in the whole-image path.
        if (journalWritten) {
            const jpath = try self.journalPath();
            defer self.allocator.free(jpath);
            Io.Dir.cwd().deleteFile(io, jpath) catch {};
        }
        if (!self.walEnabled) self.deleteWal() catch {};
        return true;
    }

    /// Reads page `pageNumber` (1-based) into a fresh caller-owned buffer.
    ///
    /// Rejects page 0 (would underflow the offset) and short reads (a file
    /// truncated mid-page is corruption, not a short page). The buffer is
    /// exactly `pageSize` bytes; the caller must free it.
    pub fn readPage(self: *DatabaseFile, pageNumber: u32) ![]u8 {
        if (pageNumber == 0) return error.InvalidHeader;
        const bytes = try self.allocator.alloc(u8, self.pageSize);
        errdefer self.allocator.free(bytes);
        const n = try self.file.readPositional(self.threaded.io(), &.{bytes}, (@as(u64, pageNumber - 1) * self.pageSize));
        if (n != self.pageSize) return error.InvalidHeader;
        return bytes;
    }

    /// Writes exactly one page. Requires `bytes.len == pageSize` and a
    /// nonzero page number; anything else is a caller bug, failed closed.
    pub fn writePage(self: *DatabaseFile, pageNumber: u32, bytes: []const u8) !void {
        if (pageNumber == 0) return error.InvalidHeader;
        if (bytes.len != self.pageSize) return error.InvalidPageSize;
        try self.file.writePositionalAll(self.threaded.io(), bytes, (@as(u64, pageNumber - 1) * self.pageSize));
    }

    /// Reads `length` bytes at `offset` into a fresh caller-owned buffer.
    ///
    /// Safety: `length` is capped at `maxImageBytes` so corrupt callers or
    /// lengths cannot force an unbounded allocation; short reads fail with
    /// `InvalidHeader`.
    pub fn readBytes(self: *DatabaseFile, offset: u64, length: usize) ![]u8 {
        if (length > maxImageBytes) return error.InvalidHeader;
        const bytes = try self.allocator.alloc(u8, length);
        errdefer self.allocator.free(bytes);
        const n = try self.file.readPositional(self.threaded.io(), &.{bytes}, offset);
        if (n != length) return error.InvalidHeader;
        return bytes;
    }

    /// Writes the legacy `ZIGSQL1` length-prefixed payload region.
    ///
    /// Layout: 7-byte marker + u32 length at `headerSize`, then the payload.
    /// This is the pre-SQLite-image encoding kept for backward compatibility
    /// with existing `connection` payload paths; new data uses `writeImage`.
    pub fn writePayload(self: *DatabaseFile, payload: []const u8) !void {
        const marker = "ZIGSQL1";
        var prefix: [11]u8 = undefined;
        @memcpy(prefix[0..7], marker);
        std.mem.writeInt(u32, prefix[7..11], @intCast(payload.len), .big);
        try self.file.writePositionalAll(self.threaded.io(), &prefix, headerSize);
        try self.file.writePositionalAll(self.threaded.io(), payload, headerSize + prefix.len);
    }

    /// Reads the legacy payload region, or `null` when absent/unmarked.
    ///
    /// Returns `null` for files too small to hold the marker or whose marker
    /// mismatches (plain SQLite images take this path). A declared length
    /// that overruns the file is corruption (`InvalidHeader`), and lengths
    /// above `maxImageBytes` are rejected before allocating.
    pub fn readPayload(self: *DatabaseFile) !?[]u8 {
        const stat = try self.file.stat(self.threaded.io());
        if (stat.size < headerSize + 11) return null;
        var prefix: [11]u8 = undefined;
        const n = try self.file.readPositional(self.threaded.io(), &.{prefix[0..]}, headerSize);
        if (n != prefix.len or !std.mem.eql(u8, prefix[0..7], "ZIGSQL1")) return null;
        const length = std.mem.readInt(u32, prefix[7..11], .big);
        if (length > maxImageBytes) return error.InvalidHeader;
        if (headerSize + prefix.len + length > stat.size) return error.InvalidHeader;
        return try self.readBytes(headerSize + prefix.len, length);
    }

    /// Reads the full database image with the WAL overlay applied.
    ///
    /// Returns a fresh caller-owned buffer (base image, or base + WAL merge).
    /// WAL validation failures surface as `InvalidWal` from `wal.apply`.
    pub fn readImage(self: *DatabaseFile) ![]u8 {
        const base = try self.readBaseImage();
        errdefer self.allocator.free(base);
        if (try self.readWal()) |walBytes| {
            defer self.allocator.free(walBytes);
            const merged = try wal.apply(self.allocator, base, walBytes);
            self.allocator.free(base);
            return merged;
        }
        return base;
    }

    /// Reads the base file bytes without WAL overlay.
    ///
    /// Capped at `maxImageBytes`: a corrupt/huge file size fails closed
    /// instead of forcing an unbounded allocation.
    fn readBaseImage(self: *DatabaseFile) ![]u8 {
        const stat = try self.file.stat(self.threaded.io());
        if (stat.size == 0) return error.InvalidHeader;
        const length: usize = std.math.cast(usize, stat.size) orelse return error.InvalidHeader;
        if (length > maxImageBytes) return error.InvalidHeader;
        return self.readBytes(0, length);
    }

    /// Persists `bytes` as the new database image.
    ///
    /// Stamps the cached schema/user/application versions into the header
    /// region first. The slice is `[]u8` (not `[]const u8`) precisely so the
    /// stamp is type-checked: passing read-only memory fails to compile
    /// instead of faulting at runtime. Routes to the WAL sidecar when
    /// `walEnabled`, else rewrites and truncates the base file.
    pub fn writeImage(self: *DatabaseFile, bytes: []u8) !void {
        if (bytes.len >= 44) std.mem.writeInt(u32, bytes[40..44], self.schemaVersion, .big);
        if (bytes.len >= 64) std.mem.writeInt(u32, bytes[60..64], self.userVersion, .big);
        if (bytes.len >= 72) std.mem.writeInt(u32, bytes[68..72], self.applicationId, .big);
        if (self.walEnabled) {
            if (bytes.len >= 28) {
                self.changeCounter +%= 1;
                std.mem.writeInt(u32, bytes[24..28], self.changeCounter, .big);
            }
            try self.writeWal(bytes);
        } else {
            // Journal + commit-point delete for crash safety (no sync: the
            // connection's `synchronousLevel` drives `syncImage` when needed).
            try self.commitJournaledImage(bytes, false);
        }
        // The write is durable now, so its exact image bytes are a safe
        // copy. Failures here never fail the write (see `backupLatest`).
        if (self.backupsEnabled) self.backupLatest(bytes) catch {};
    }

    /// Re-writes `bytes` and forces an fsync (PRAGMA synchronous FULL).
    /// Same journal/commit protocol as `writeImage`, with a sync before the
    /// journal is removed so a power loss after return cannot lose the commit.
    pub fn syncImage(self: *DatabaseFile, bytes: []u8) !void {
        if (bytes.len >= 44) std.mem.writeInt(u32, bytes[40..44], self.schemaVersion, .big);
        if (bytes.len >= 64) std.mem.writeInt(u32, bytes[60..64], self.userVersion, .big);
        if (bytes.len >= 72) std.mem.writeInt(u32, bytes[68..72], self.applicationId, .big);
        if (self.walEnabled) {
            if (bytes.len >= 28) {
                self.changeCounter +%= 1;
                std.mem.writeInt(u32, bytes[24..28], self.changeCounter, .big);
            }
            try self.writeWal(bytes);
        } else {
            try self.commitJournaledImage(bytes, true);
        }
        // The write is durable now, so its exact image bytes are a safe
        // copy. Failures here never fail the write (see `backupLatest`).
        if (self.backupsEnabled) self.backupLatest(bytes) catch {};
    }

    /// Cached PRAGMA user_version accessor (staged until `writeImage`).
    pub fn getUserVersion(self: *const DatabaseFile) u32 {
        return self.userVersion;
    }

    /// Stages a user_version for the next `writeImage` header stamp.
    pub fn setUserVersion(self: *DatabaseFile, version: u32) void {
        self.userVersion = version;
    }

    /// Cached PRAGMA application_id accessor (staged until `writeImage`).
    pub fn getApplicationId(self: *const DatabaseFile) u32 {
        return self.applicationId;
    }

    /// Stages an application_id for the next `writeImage` header stamp.
    pub fn setApplicationId(self: *DatabaseFile, applicationId: u32) void {
        self.applicationId = applicationId;
    }

    /// Cached schema-cookie accessor (staged until `writeImage`).
    pub fn getSchemaVersion(self: *const DatabaseFile) u32 {
        return self.schemaVersion;
    }

    /// Stages a schema cookie for the next `writeImage` header stamp.
    pub fn setSchemaVersion(self: *DatabaseFile, version: u32) void {
        self.schemaVersion = version;
    }

    /// Merges WAL frames into the base file and truncates the sidecar.
    ///
    /// No-op counters when WAL is disabled or the sidecar is missing/empty.
    /// The frame page size is fully validated (range + power of two) and the
    /// frame count must divide the sidecar evenly; deeper checksum/salt
    /// validation happens inside `readImage`/`wal.apply`. Never partially
    /// applies: any validation error aborts before touching the base file.
    pub fn checkpointWal(self: *DatabaseFile) !struct { busy: u32, log: u32, checkpointed: u32 } {
        if (!self.walEnabled) return .{ .busy = 0, .log = 0, .checkpointed = 0 };
        const walBytes = try self.readWal() orelse return .{ .busy = 0, .log = 0, .checkpointed = 0 };
        defer self.allocator.free(walBytes);
        if (walBytes.len < wal.headerSize) return error.InvalidWal;
        const framePageSize = std.mem.readInt(u32, walBytes[8..12], .big);
        if (framePageSize < 512 or framePageSize > 32768 or (framePageSize & (framePageSize - 1)) != 0 or (walBytes.len - wal.headerSize) % (wal.frameHeaderSize + framePageSize) != 0) return error.InvalidWal;
        const frames: u32 = @intCast((walBytes.len - wal.headerSize) / (wal.frameHeaderSize + framePageSize));
        const merged = try self.readImage();
        defer self.allocator.free(merged);
        const io = self.threaded.io();
        try self.file.writePositionalAll(io, merged, 0);
        try self.file.setLength(io, merged.len);
        const path = try self.walPath();
        defer self.allocator.free(path);
        var walFile = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        defer walFile.close(io);
        try walFile.setLength(io, 0);
        return .{ .busy = 0, .log = frames, .checkpointed = frames };
    }

    /// Enables WAL mode: subsequent `writeImage` calls append to `-wal`.
    pub fn enableWal(self: *DatabaseFile) void {
        self.walEnabled = true;
    }

    /// Reports the current journal mode string (`"wal"` or `"delete"`).
    ///
    /// Why a string: mirrors the `PRAGMA journal_mode` vocabulary used by
    /// SQLite clients; the returned slice is a static literal (no lifetime).
    pub fn journalMode(self: *const DatabaseFile) []const u8 {
        return if (self.walEnabled) "wal" else "delete";
    }

    /// Merges any WAL content into the base file, disables WAL, and deletes
    /// the sidecar (missing sidecar is fine). Fails closed on corrupt WAL.
    pub fn disableWal(self: *DatabaseFile) !void {
        if (self.walEnabled) {
            const merged = try self.readImage();
            defer self.allocator.free(merged);
            self.walEnabled = false;
            try self.file.writePositionalAll(self.threaded.io(), merged, 0);
            try self.file.setLength(self.threaded.io(), merged.len);
        }
        self.deleteWal() catch {};
    }

    /// Builds the owned `-wal` sidecar path (`path ++ "-wal"`).
    ///
    /// Caller owns the result and must free it.
    fn walPath(self: *DatabaseFile) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}-wal", .{self.path});
    }

    /// Reads the whole `-wal` sidecar, or `null` when missing/empty.
    ///
    /// Capped at `maxImageBytes` before allocating so a huge sidecar fails
    /// closed; short reads are corruption (`InvalidWal`).
    fn readWal(self: *DatabaseFile) !?[]u8 {
        const path = try self.walPath();
        defer self.allocator.free(path);
        const io = self.threaded.io();
        var walFile = Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer walFile.close(io);
        const stat = try walFile.stat(io);
        if (stat.size == 0) return null;
        const length: usize = std.math.cast(usize, stat.size) orelse return error.InvalidWal;
        if (length > maxImageBytes) return error.InvalidWal;
        const bytes = try self.allocator.alloc(u8, length);
        errdefer self.allocator.free(bytes);
        const n = try walFile.readPositional(io, &.{bytes}, 0);
        if (n != bytes.len) return error.InvalidWal;
        return bytes;
    }

    /// True when a non-empty `-wal` sidecar exists (sticky WAL detection).
    fn hasNonEmptyWal(self: *DatabaseFile) !bool {
        const path = try self.walPath();
        defer self.allocator.free(path);
        const io = self.threaded.io();
        var walFile = Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer walFile.close(io);
        const stat = try walFile.stat(io);
        return stat.size > 0;
    }

    /// Encodes `image` as WAL frames and replaces the `-wal` sidecar.
    fn writeWal(self: *DatabaseFile, image: []const u8) !void {
        const encoded = try wal.encodeImage(self.allocator, image, self.pageSize);
        defer self.allocator.free(encoded);
        const path = try self.walPath();
        defer self.allocator.free(path);
        const io = self.threaded.io();
        var walFile = Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => try Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = true }),
            else => return err,
        };
        defer walFile.close(io);
        try walFile.writePositionalAll(io, encoded, 0);
        try walFile.setLength(io, encoded.len);
    }

    /// Deletes the `-wal` sidecar (used after checkpoint/disable).
    fn deleteWal(self: *DatabaseFile) !void {
        const path = try self.walPath();
        defer self.allocator.free(path);
        try Io.Dir.cwd().deleteFile(self.threaded.io(), path);
    }

    /// Saves a safe copy of the just-committed image under `<db-dir>/backups/`.
    ///
    /// Why copy the in-memory bytes, not the file: `bytes` is exactly what
    /// was committed (WAL or not), so the copy never misses a frame. Why
    /// decode first: a copy that does not decode can never be restored, so
    /// it is dropped and the previous good copy stays newest. Why swallow
    /// errors in the callers: a failed copy must never break a good write.
    /// One copy per second: stamps inside one second would collide.
    fn backupLatest(self: *DatabaseFile, bytes: []const u8) !void {
        if (bytes.len < headerSize) return;
        const io = self.threaded.io();
        const now: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
        // At most one copy per 30 seconds. This used to decode, copy, and
        // prune on every single write, which made each write pay several
        // whole-image passes on top of the commit itself; a safe copy up
        // to 30 seconds stale serves the restore path just as well.
        if (self.backupSecond != 0 and now - self.backupSecond < 30) return;
        // Skip the empty first-write state; there is nothing to restore to.
        if (std.mem.eql(u8, bytes[0..16], "SQLite format 3\x00")) {
            var decoded = sqliteImage.decode(self.allocator, bytes) catch return;
            defer decoded.deinit();
            if (decoded.tables.items.len == 0) return;
        } else return;
        self.backupSecond = now;
        const dir = try self.backupDirPath();
        defer self.allocator.free(dir);
        try Io.Dir.cwd().createDirPath(io, dir);
        const dest = try std.fmt.allocPrint(self.allocator, "{s}/azmayn-{d}.db", .{ dir, now });
        defer self.allocator.free(dest);
        var atomic = try Io.Dir.cwd().createFileAtomic(io, dest, .{ .replace = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, bytes);
        try atomic.replace(io);
        try self.pruneBackups(dir);
    }

    /// Builds the owned backup folder path: `<db-dir>/backups`.
    fn backupDirPath(self: *DatabaseFile) ![]u8 {
        const parent = std.fs.path.dirname(self.path) orelse return error.InvalidDatabasePath;
        if (parent.len == 0) return self.allocator.dupe(u8, "backups");
        return std.fmt.allocPrint(self.allocator, "{s}/backups", .{parent});
    }

    /// Deletes backup copies older than the newest `maxBackups`.
    ///
    /// Names sort by time because each ends in the Unix second. Best effort:
    /// a copy that cannot be read or deleted is left alone.
    fn pruneBackups(self: *DatabaseFile, dir: []const u8) !void {
        const io = self.threaded.io();
        var backup_dir = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
        defer backup_dir.close(io);
        var names = std.ArrayList([]const u8).empty;
        defer {
            for (names.items) |name| self.allocator.free(name);
            names.deinit(self.allocator);
        }
        var entries = backup_dir.iterate();
        while (entries.next(io) catch null) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "azmayn-") or !std.mem.endsWith(u8, entry.name, ".db")) continue;
            const stamp = entry.name[8 .. entry.name.len - 3];
            _ = std.fmt.parseInt(i64, stamp, 10) catch continue;
            try names.append(self.allocator, try self.allocator.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        while (names.items.len > maxBackups) {
            const victim = names.orderedRemove(0);
            defer self.allocator.free(victim);
            const victim_path = std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ dir, victim }) catch continue;
            defer self.allocator.free(victim_path);
            Io.Dir.cwd().deleteFile(io, victim_path) catch {};
        }
    }
};
