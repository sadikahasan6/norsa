//! Finds the process that already holds a TCP port, so `ns dev` can refuse to
//! start twice on the same port and say *who* is in the way instead of only
//! that the port is taken.
//!
//! Linux publishes the answer in `/proc/net/tcp{,6}` (which socket listens on
//! a port) and `/proc/<pid>/fd` (which process owns that socket). Any other
//! platform simply reports "no listener found", which keeps the caller working
//! with the generic "port is already in use" message.

const std = @import("std");
const builtin = @import("builtin");

/// A listening socket taken from `/proc/net/tcp` or `/proc/net/tcp6`.
const Row = struct {
    /// Local IPv4 address when the row came from `/proc/net/tcp`.
    address4: ?[4]u8,
    /// Local IPv6 address when the row came from `/proc/net/tcp6`.
    address6: ?[16]u8,
    port: u16,
    inode: u64,
    listening: bool,

    /// True when binding `127.0.0.1:port` would fail because of this row.
    /// Rows that merely sit in TIME_WAIT are not listening and never clash,
    /// which is what makes an immediate restart after Ctrl+C possible.
    fn clashesWith(self: Row, port: u16) bool {
        if (!self.listening or self.port != port) return false;

        if (self.address4) |address| {
            // Only the wildcard and our own loopback address overlap with a
            // bind to 127.0.0.1; a listener on some other local IP does not.
            return std.mem.eql(u8, &address, &@as([4]u8, .{ 0, 0, 0, 0 })) or
                std.mem.eql(u8, &address, &@as([4]u8, .{ 127, 0, 0, 1 }));
        }

        const address = self.address6 orelse return false;
        if (std.mem.allEqual(u8, &address, 0)) return true; // '::' dual-stack wildcard
        // '::ffff:0.0.0.0' and '::ffff:127.0.0.1' cover IPv4 as well.
        if (std.mem.allEqual(u8, address[0..10], 0) and std.mem.allEqual(u8, address[10..12], 0xff)) {
            const mapped = address[12..16];
            return std.mem.allEqual(u8, mapped, 0) or std.mem.eql(u8, mapped, &@as([4]u8, .{ 127, 0, 0, 1 }));
        }
        return false;
    }
};

fn hexDigit(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

fn parseHex(comptime T: type, text: []const u8) ?T {
    if (text.len == 0) return null;
    var value: T = 0;
    for (text) |byte| {
        const digit = hexDigit(byte) orelse return null;
        value = std.math.mul(T, value, 16) catch return null;
        value = std.math.add(T, value, digit) catch return null;
    }
    return value;
}

/// `/proc/net/tcp*` prints the address as 32-bit words in host order, so
/// decoding one word as a u32 and reinterpreting its bytes gives the address
/// bytes as they appear on the wire (0100007F -> 127.0.0.1).
fn parseAddressWord(text: []const u8) ?[4]u8 {
    const word = parseHex(u32, text) orelse return null;
    return @bitCast(word);
}

/// Parses one line of `/proc/net/tcp` or `/proc/net/tcp6`, header included
/// (`sl local_address rem_address st ... inode`).
fn parseRow(line: []const u8) ?Row {
    var fields = std.mem.tokenizeScalar(u8, line, ' ');
    _ = fields.next() orelse return null; // "4:"
    const local = fields.next() orelse return null; // "0100007F:1F90"
    _ = fields.next() orelse return null; // remote address
    const state = fields.next() orelse return null; // "0A"
    _ = fields.next() orelse return null; // tx:rx queues
    _ = fields.next() orelse return null; // tr:tm
    _ = fields.next() orelse return null; // retrnsmt
    _ = fields.next() orelse return null; // uid
    _ = fields.next() orelse return null; // timeout
    const inode = fields.next() orelse return null;

    const colon = std.mem.indexOfScalar(u8, local, ':') orelse return null;
    const address_hex = local[0..colon];
    const port_hex = local[colon + 1 ..];
    if (port_hex.len != 4) return null;

    const port = parseHex(u16, port_hex) orelse return null;
    // The inode column is decimal, unlike the address and port columns.
    const socket_inode = std.fmt.parseInt(u64, inode, 10) catch return null;
    const listening = std.ascii.eqlIgnoreCase(state, "0A");

    switch (address_hex.len) {
        8 => {
            const address = parseAddressWord(address_hex) orelse return null;
            return .{ .address4 = address, .address6 = null, .port = port, .inode = socket_inode, .listening = listening };
        },
        32 => {
            var address: [16]u8 = undefined;
            var word_index: usize = 0;
            while (word_index < 4) : (word_index += 1) {
                const bytes = parseAddressWord(address_hex[word_index * 8 .. word_index * 8 + 8]) orelse return null;
                @memcpy(address[word_index * 4 ..][0..4], &bytes);
            }
            return .{ .address4 = null, .address6 = address, .port = port, .inode = socket_inode, .listening = listening };
        },
        else => return null,
    }
}

fn isPid(name: []const u8) bool {
    if (name.len == 0 or name.len > 10) return false;
    for (name) |byte| {
        if (byte < '0' or byte > '9') return false;
    }
    return true;
}

/// Description of the process already bound to `port`, e.g.
/// `PID 311807 — ns dev — /home/me/project`. Every part after the PID is
/// best effort: `/proc` is only readable for our own processes and only
/// exists on Linux.
pub const Conflict = struct {
    allocator: std.mem.Allocator,
    owner: []const u8,

    pub fn deinit(self: Conflict) void {
        self.allocator.free(self.owner);
    }
};

/// Looks for a socket listening on `127.0.0.1:port`.
///
/// Returns null when the port is free (or when this platform has no `/proc`,
/// in which case the caller falls back to the generic "in use" message).
pub fn find(io: std.Io, allocator: std.mem.Allocator, port: u16) !?Conflict {
    if (builtin.os.tag != .linux) return null;

    var proc = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return null;
    defer proc.close(io);

    const inode = (try listeningInode(&proc, io, allocator, port)) orelse return null;
    const owner = try describeOwner(&proc, io, allocator, socketPid(&proc, io, inode));
    return .{ .allocator = allocator, .owner = owner };
}

fn readProcFile(proc: *const std.Io.Dir, io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var file = try proc.openFile(io, path, .{});
    defer file.close(io);

    // /proc files report a size of 0, and the default positional reader trusts
    // that size, so it would return nothing. Read sequentially instead.
    var buffer: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(allocator, .limited(4 << 20));
}

fn listeningInode(proc: *const std.Io.Dir, io: std.Io, allocator: std.mem.Allocator, port: u16) !?u64 {
    const tables = [_][]const u8{ "net/tcp", "net/tcp6" };
    for (tables) |path| {
        const contents = readProcFile(proc, io, allocator, path) catch continue;
        defer allocator.free(contents);

        var lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |line| {
            const row = parseRow(line) orelse continue;
            if (row.clashesWith(port)) return row.inode;
        }
    }
    return null;
}

/// Pid of the process holding `inode`, found by matching `socket:[inode]`
/// against the fds of every process visible in `/proc`.
fn socketPid(proc: *const std.Io.Dir, io: std.Io, inode: u64) ?u32 {
    var target_buf: [40]u8 = undefined;
    const target = std.fmt.bufPrint(&target_buf, "socket:[{d}]", .{inode}) catch return null;

    var processes = proc.iterate();
    while (processes.next(io) catch return null) |entry| {
        if (!isPid(entry.name)) continue;

        var fd_path_buf: [32]u8 = undefined;
        const fd_path = std.fmt.bufPrint(&fd_path_buf, "{s}/fd", .{entry.name}) catch continue;
        var fds = proc.openDir(io, fd_path, .{ .iterate = true }) catch continue;
        defer fds.close(io);

        var entries = fds.iterate();
        while (entries.next(io) catch break) |fd| {
            var link_buf: [96]u8 = undefined;
            const link = fds.readLink(io, fd.name, &link_buf) catch continue;
            if (std.mem.eql(u8, link_buf[0..link], target)) {
                return std.fmt.parseInt(u32, entry.name, 10) catch null;
            }
        }
    }
    return null;
}

fn describeOwner(proc: *const std.Io.Dir, io: std.Io, allocator: std.mem.Allocator, pid: ?u32) ![]u8 {
    const id = pid orelse return allocator.dupe(u8, "another process (its PID could not be read)");
    var pid_buf: [10]u8 = undefined;
    const pid_text = std.fmt.bufPrint(&pid_buf, "{d}", .{id}) catch return allocator.dupe(u8, "another process");

    const command = readCommand(proc, io, allocator, pid_text);
    defer if (command) |text| allocator.free(text);
    const cwd = readCwd(proc, io, allocator, pid_text);
    defer if (cwd) |text| allocator.free(text);

    var owner: std.ArrayList(u8) = .empty;
    defer owner.deinit(allocator);
    try owner.appendSlice(allocator, "PID ");
    try owner.appendSlice(allocator, pid_text);
    if (command) |text| {
        try owner.appendSlice(allocator, " — ");
        try owner.appendSlice(allocator, text);
    }
    if (cwd) |text| {
        try owner.appendSlice(allocator, " — ");
        try owner.appendSlice(allocator, text);
    }
    return owner.toOwnedSlice(allocator);
}

fn readCommand(proc: *const std.Io.Dir, io: std.Io, allocator: std.mem.Allocator, pid_text: []const u8) ?[]u8 {
    var path_buf: [32]u8 = undefined;
    const cmdline_path = std.fmt.bufPrint(&path_buf, "{s}/cmdline", .{pid_text}) catch return null;

    const raw = readProcFile(proc, io, allocator, cmdline_path) catch return null;
    defer allocator.free(raw);

    if (raw.len > 0) {
        // argv is NUL-separated; show it the way a shell would.
        for (raw) |*byte| {
            if (byte.* == 0) byte.* = ' ';
        }
        const trimmed = std.mem.trim(u8, raw, " ");
        if (trimmed.len == 0) return null;
        return allocator.dupe(u8, trimmed) catch null;
    }

    // Kernel threads have an empty cmdline; their name is in `comm`.
    const comm_path = std.fmt.bufPrint(&path_buf, "{s}/comm", .{pid_text}) catch return null;
    const comm = readProcFile(proc, io, allocator, comm_path) catch return null;
    defer allocator.free(comm);
    const text = std.mem.trim(u8, comm, " \n");
    if (text.len == 0) return null;
    return allocator.dupe(u8, text) catch null;
}

fn readCwd(proc: *const std.Io.Dir, io: std.Io, allocator: std.mem.Allocator, pid_text: []const u8) ?[]u8 {
    var path_buf: [32]u8 = undefined;
    const cwd_path = std.fmt.bufPrint(&path_buf, "{s}/cwd", .{pid_text}) catch return null;
    var link_buf: [4096]u8 = undefined;
    const link = proc.readLink(io, cwd_path, &link_buf) catch return null;
    return allocator.dupe(u8, link_buf[0..link]) catch null;
}

test "listening row clashes with a bind to 127.0.0.1" {
    const row = parseRow(
        \\   4: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 2062868 1 0000000000000000 100 0 0 10 0
    );
    try std.testing.expect(row != null);
    try std.testing.expect(row.?.listening);
    try std.testing.expectEqual(@as(u16, 8080), row.?.port);
    try std.testing.expectEqual(@as(u64, 2062868), row.?.inode);
    try std.testing.expectEqual(@as([4]u8, .{ 127, 0, 0, 1 }), row.?.address4.?);
    try std.testing.expect(row.?.clashesWith(8080));
    try std.testing.expect(!row.?.clashesWith(8081));
}

test "connection rows never clash because they are not listeners" {
    // TIME_WAIT entry left behind by a server that was stopped with Ctrl+C.
    const row = parseRow(
        \\   6: 0100007F:1F90 0100007F:A0B4 06 00000000:00000000 03:000001D1 00000000     0        0 0 3 0000000000000000
    );
    try std.testing.expect(row != null);
    try std.testing.expect(!row.?.listening);
    try std.testing.expect(!row.?.clashesWith(8080));
}

test "a listener on an unrelated local address does not clash" {
    // 192.168.1.5:8080, written the way /proc prints it (host-order words).
    const row = parseRow(
        \\   7: 0501A8C0:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 4242 1 0000000000000000 100 0 0 10 0
    );
    try std.testing.expect(row != null);
    try std.testing.expectEqual(@as([4]u8, .{ 192, 168, 1, 5 }), row.?.address4.?);
    try std.testing.expect(!row.?.clashesWith(8080));
}

test "wildcard and ipv6 wildcard rows clash" {
    const v4 = parseRow(
        \\   8: 00000000:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 7 1 0000000000000000 100 0 0 10 0
    );
    try std.testing.expect(v4 != null and v4.?.clashesWith(8080));

    const v6 = parseRow(
        \\   9: 00000000000000000000000000000000:1F90 00000000000000000000000000000000:0000 0A 00000000000000000000000000000000:00000000 00:00000000 00000000  1000        0 8 1 0000000000000000 100 0 0 10 0
    );
    try std.testing.expect(v6 != null and v6.?.clashesWith(8080));

    const v6_loopback = parseRow(
        \\  10: 00000000000000000000000001000000:1F90 00000000000000000000000000000000:0000 0A 00000000000000000000000000000000:00000000 00:00000000 00000000  1000        0 9 1 0000000000000000 100 0 0 10 0
    );
    try std.testing.expect(v6_loopback != null and v6_loopback.?.clashesWith(8080) == false);

    // '::ffff:127.0.0.1' covers IPv4 too.
    const v6_mapped = parseRow(
        \\  11: 0000000000000000FFFF00000100007F:1F90 00000000000000000000000000000000:0000 0A 00000000000000000000000000000000:00000000 00:00000000 00000000  1000        0 11 1 0000000000000000 100 0 0 10 0
    );
    try std.testing.expect(v6_mapped != null and v6_mapped.?.clashesWith(8080));
}

test "find identifies a live listener in this process" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const wanted: u16 = 45731;

    const address = std.Io.net.IpAddress.parseIp4("127.0.0.1", wanted) catch unreachable;
    var server = address.listen(io, .{}) catch |err| {
        if (err == error.AddressInUse) return error.SkipZigTest;
        return err;
    };
    defer server.deinit(io);

    const conflict = (try find(io, allocator, wanted)) orelse {
        std.debug.print("\nfind() returned null despite a live listener\n", .{});
        return error.TestUnexpectedResult;
    };
    defer conflict.deinit();
    std.debug.print("\nfind() says: {s}\n", .{conflict.owner});
    try std.testing.expect(std.mem.indexOf(u8, conflict.owner, "PID") != null);
}

test "malformed rows are ignored" {
    try std.testing.expect(parseRow("") == null);
    try std.testing.expect(parseRow("sl local rem st") == null);
    try std.testing.expect(parseRow("header") == null);
}
