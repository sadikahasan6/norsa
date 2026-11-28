//! Fails when `asset/lib.tar.gz` no longer matches `example/src/lib`.
//!
//! `ns init` unpacks the embedded archive into new projects, so a stale
//! snapshot would silently ship outdated components. The build runs this
//! before compiling `ns`, and reports the first file that differs.
//!
//! Usage: check_lib_archive <lib directory> <archive>

const std = @import("std");
const Io = std.Io;

/// A fast non-cryptographic hash is enough: this detects accidental drift, not
/// a malicious archive, and a 64-bit collision is far less likely than a
/// developer noticing an unexpected file change.
const ContentHash = std.hash.Wyhash;

const Entry = struct {
    path: []const u8,
    digest: u64,
};

/// Compares the archive at `archive_path` with the tree at `lib_path`, both
/// relative to `root`. Exits the process with a diagnostic when they differ.
pub fn verify(io: Io, allocator: std.mem.Allocator, root: Io.Dir, lib_path: []const u8, archive_path: []const u8) !void {
    const tree = try readTree(io, allocator, root, lib_path);
    const archive = try readArchive(io, allocator, root, archive_path);
    try compare(tree, archive);
}

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    defer args.deinit();
    _ = args.next();
    const lib_path = args.next() orelse return usage();
    const archive_path = args.next() orelse return usage();
    try verify(init.io, init.arena.allocator(), Io.Dir.cwd(), lib_path, archive_path);
}

fn usage() error{InvalidArguments} {
    std.debug.print("Usage: check_lib_archive <lib directory> <archive>\n", .{});
    return error.InvalidArguments;
}

/// Hashes every regular file below `root/lib_path`, keyed by its path relative
/// to that directory. Directory entries are ignored: extraction recreates them
/// from the file paths, and empty directories are not unpacked by `ns init`.
fn readTree(io: Io, allocator: std.mem.Allocator, root: Io.Dir, lib_path: []const u8) ![]Entry {
    var dir = root.openDir(io, lib_path, .{ .iterate = true }) catch |err| {
        fail("cannot read {s}: {}", .{ lib_path, err });
    };
    defer dir.close(io);

    var files: std.ArrayList(Entry) = .empty;
    var walker = try dir.walk(allocator);
    defer walker.deinit();

    while (try walker.next(io)) |file| {
        switch (file.kind) {
            .directory => {},
            .file => {
                const contents = dir.readFileAlloc(io, file.path, allocator, .limited(max_file_bytes)) catch |err| {
                    fail("cannot read {s}/{s}: {}", .{ lib_path, file.path, err });
                };
                defer allocator.free(contents);
                try files.append(allocator, .{
                    .path = try normalize(allocator, file.path),
                    .digest = ContentHash.hash(0, contents),
                });
            },
            else => fail("{s}/{s} is not a regular file or directory", .{ lib_path, file.path }),
        }
    }

    const entries = try files.toOwnedSlice(allocator);
    std.mem.sort(Entry, entries, {}, lessThan);
    try rejectDuplicates(entries, lib_path);
    return entries;
}

/// Hashes every regular file under the archive's `lib/` prefix.
fn readArchive(io: Io, allocator: std.mem.Allocator, root: Io.Dir, archive_path: []const u8) ![]Entry {
    const bytes = root.readFileAlloc(io, archive_path, allocator, .limited(max_archive_bytes)) catch |err| {
        fail("cannot read {s}: {}", .{ archive_path, err });
    };

    var source = Io.Reader.fixed(bytes);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress = std.compress.flate.Decompress.init(&source, .gzip, &window);

    var file_name_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var link_name_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var iterator = std.tar.Iterator.init(&decompress.reader, .{
        .file_name_buffer = &file_name_buffer,
        .link_name_buffer = &link_name_buffer,
    });

    var files: std.ArrayList(Entry) = .empty;
    while (try iterator.next()) |file| switch (file.kind) {
        .directory => {},
        .file => {
            // `file.name` points into the iterator's reusable buffer.
            const relative = try allocator.dupe(u8, try archiveRelativePath(file.name));
            var hasher = ContentHash.init(0);
            var remaining = file.size;
            var buffer: [8192]u8 = undefined;
            while (remaining > 0) {
                const want = @min(remaining, buffer.len);
                const read = try iterator.reader.readSliceShort(buffer[0..want]);
                if (read == 0) fail("{s} ends in the middle of {s}", .{ archive_path, relative });
                hasher.update(buffer[0..read]);
                remaining -= read;
            }
            // The iterator would otherwise discard this many bytes before the
            // next header, even though they have already been consumed here.
            iterator.unread_file_bytes = 0;

            try files.append(allocator, .{ .path = relative, .digest = hasher.final() });
        },
        .sym_link => fail("{s} contains a symlink ({s})", .{ archive_path, file.name }),
    };

    const entries = try files.toOwnedSlice(allocator);
    std.mem.sort(Entry, entries, {}, lessThan);
    try rejectDuplicates(entries, archive_path);
    return entries;
}

/// Tar entry names are `lib/<path>`; strip the prefix and reject anything that
/// could escape the project directory when `ns init` extracts it.
fn archiveRelativePath(name: []const u8) ![]const u8 {
    const prefix = "lib/";
    if (!std.mem.startsWith(u8, name, prefix)) {
        fail("archive entry {s} is outside lib/", .{name});
    }
    const relative = name[prefix.len..];
    if (relative.len == 0) fail("archive has an empty lib/ entry", .{});
    var components = std.mem.splitScalar(u8, relative, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) {
            fail("archive entry {s} has an unsafe path", .{name});
        }
    }
    return relative;
}

fn normalize(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const copy = try allocator.dupe(u8, path);
    if (std.fs.path.sep != '/') {
        for (copy) |*byte| {
            if (byte.* == std.fs.path.sep) byte.* = '/';
        }
    }
    return copy;
}

fn rejectDuplicates(entries: []const Entry, source: []const u8) !void {
    for (entries[1..], 1..) |entry, index| {
        if (std.mem.eql(u8, entries[index - 1].path, entry.path)) {
            fail("{s} lists {s} more than once", .{ source, entry.path });
        }
    }
}

fn compare(tree: []const Entry, archive: []const Entry) !void {
    var tree_index: usize = 0;
    var archive_index: usize = 0;
    while (tree_index < tree.len and archive_index < archive.len) {
        const expected = tree[tree_index];
        const actual = archive[archive_index];
        switch (std.mem.order(u8, expected.path, actual.path)) {
            .lt => fail("asset/lib.tar.gz is out of date: it is missing {s}", .{expected.path}),
            .gt => fail("asset/lib.tar.gz is out of date: it has extra file {s}", .{actual.path}),
            .eq => {
                if (expected.digest != actual.digest) {
                    fail(
                        "asset/lib.tar.gz is out of date: example/src/lib/{s} differs from the archived copy",
                        .{expected.path},
                    );
                }
                tree_index += 1;
                archive_index += 1;
            },
        }
    }
    if (tree_index < tree.len) {
        fail("asset/lib.tar.gz is out of date: it is missing {s}", .{tree[tree_index].path});
    }
    if (archive_index < archive.len) {
        fail("asset/lib.tar.gz is out of date: it has extra file {s}", .{archive[archive_index].path});
    }
}

fn lessThan(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

fn fail(comptime format: []const u8, values: anytype) noreturn {
    std.debug.print("\x1b[31merror: " ++ format ++ "\x1b[0m\n", values);
    std.debug.print("Regenerate it from the example:\n  tar -C example/src -czf asset/lib.tar.gz lib\n", .{});
    std.process.exit(1);
}

const max_file_bytes = 16 * 1024 * 1024;
const max_archive_bytes = 64 * 1024 * 1024;
