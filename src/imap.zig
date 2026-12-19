//! IMAP client: reads mail from a mailbox (the receive half beside `mail.zig`).
//!
//! `ns mail:read` uses it to list folders, list the newest messages of a
//! folder, and print one message. Settings are the `MAIL_*` ones: `MAIL_HOST`,
//! `MAIL_PORT` (default 143 none/starttls, 993 tls), `MAIL_ENCRYPTION`
//! (`none`, `starttls`, `tls`), `MAIL_USERNAME`, `MAIL_PASSWORD`, and
//! `MAIL_INSECURE=1` for self-signed local servers.
//!
//! The client speaks the minimum a project needs: LOGIN, LIST, SELECT,
//! SEARCH, FETCH (headers or the whole message) and LOGOUT, with literals
//! ({n} byte blocks) read exactly.

const std = @import("std");

pub const Encryption = enum { none, starttls, tls };

/// Port used when `MAIL_PORT` is not set: 993 for implicit TLS, else 143.
pub fn defaultPort(encryption: Encryption) u16 {
    return switch (encryption) {
        .none, .starttls => 143,
        .tls => 993,
    };
}

pub const Settings = struct {
    host: []const u8 = "127.0.0.1",
    /// Zero selects `defaultPort(encryption)`.
    port: u16 = 0,
    encryption: Encryption = .none,
    username: []const u8,
    password: []const u8,
    insecure: bool = false,
};

pub const Folder = struct {
    name: []u8,
};

pub const Message = struct {
    sequence: []u8,
    from: []u8,
    subject: []u8,
    date: []u8,
};

pub fn freeMessages(allocator: std.mem.Allocator, messages: []Message) void {
    for (messages) |message| {
        allocator.free(message.sequence);
        allocator.free(message.from);
        allocator.free(message.subject);
        allocator.free(message.date);
    }
    allocator.free(messages);
}

pub fn freeFolders(allocator: std.mem.Allocator, folders: [][]u8) void {
    for (folders) |folder| allocator.free(folder);
    allocator.free(folders);
}

pub const Client = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    // The plain reader must hold a full TLS record before the handshake
    // layers TLS on top of it.
    read_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    write_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    reader_impl: std.Io.net.Stream.Reader = undefined,
    writer_impl: std.Io.net.Stream.Writer = undefined,
    reader: *std.Io.Reader = undefined,
    writer: *std.Io.Writer = undefined,
    tls_client: ?std.crypto.tls.Client = null,
    tls_read_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    tls_write_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    tag: u32 = 0,

    /// Connects (and logs in). The result is heap-held so the reader/writer
    /// pointers into it stay valid; release it with `close`.
    pub fn open(io: std.Io, allocator: std.mem.Allocator, settings: Settings) !*Client {
        const port = if (settings.port == 0) defaultPort(settings.encryption) else settings.port;
        const address = std.Io.net.IpAddress.parse(settings.host, port) catch
            std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
        const stream = try address.connect(io, .{ .mode = .stream });
        errdefer stream.close(io);
        const self = try allocator.create(Client);
        errdefer allocator.destroy(self);
        self.* = .{ .io = io, .allocator = allocator, .stream = stream };
        self.reader_impl = stream.reader(io, &self.read_buf);
        self.writer_impl = stream.writer(io, &self.write_buf);
        self.reader = &self.reader_impl.interface;
        self.writer = &self.writer_impl.interface;

        // Implicit TLS (port 993) starts the handshake before the server
        // sends its greeting; STARTTLS keeps the plain greeting first.
        if (settings.encryption == .tls) try self.startTls(settings);

        const greeting = try self.readLine();
        if (!std.mem.startsWith(u8, greeting, "* OK") and !std.mem.startsWith(u8, greeting, "* PREAUTH")) return error.ImapGreetingFailed;

        if (settings.encryption == .starttls) {
            const result = try self.tagged(allocator, "STARTTLS");
            defer allocator.free(result.untagged);
            allocator.free(result.tag);
            if (!result.success) return error.ImapCommandFailed;
            try self.startTls(settings);
        }
        const login = try std.fmt.allocPrint(allocator, "LOGIN \"{s}\" \"{s}\"", .{ settings.username, settings.password });
        defer allocator.free(login);
        const result = try self.tagged(allocator, login);
        defer allocator.free(result.untagged);
        allocator.free(result.tag);
        if (!result.success) return error.ImapLoginFailed;
        return self;
    }

    fn startTls(self: *Client, settings: Settings) !void {
        try self.writer_impl.interface.flush();
        // The server waits for our handshake, so anything still buffered is
        // trailing junk from the last plain line and would corrupt TLS.
        const leftover = self.reader.buffered();
        if (leftover.len > 0) _ = self.reader.take(leftover.len) catch {};
        var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        self.io.random(&entropy);
        const now = std.Io.Clock.real.now(self.io);
        var ca_bundle: std.crypto.Certificate.Bundle = .empty;
        defer ca_bundle.deinit(self.allocator);
        var ca_lock: std.Io.RwLock = .init;
        if (!settings.insecure) ca_bundle.rescan(self.allocator, self.io, now) catch {};
        self.tls_client = try std.crypto.tls.Client.init(&self.reader_impl.interface, &self.writer_impl.interface, .{
            .host = if (settings.insecure) .no_verification else .{ .explicit = settings.host },
            .ca = if (settings.insecure)
                .no_verification
            else
                .{ .bundle = .{ .gpa = self.allocator, .io = self.io, .lock = &ca_lock, .bundle = &ca_bundle } },
            .read_buffer = &self.tls_read_buf,
            .write_buffer = &self.tls_write_buf,
            .entropy = &entropy,
            .realtime_now = now,
        });
        self.reader = &self.tls_client.?.reader;
        self.writer = &self.tls_client.?.writer;
    }

    /// Logs out and releases the connection.
    pub fn close(self: *Client) void {
        const result = self.tagged(self.allocator, "LOGOUT") catch null;
        if (result) |value| {
            self.allocator.free(value.tag);
            self.allocator.free(value.untagged);
        }
        if (self.tls_client) |*tls| tls.end() catch {};
        self.stream.close(self.io);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    fn readLine(self: *Client) ![]const u8 {
        while (true) {
            // takeDelimiterExclusive does not consume a delimiter that sits
            // at the start of the buffer, so skip stray CR/LF bytes first.
            const buffered = self.reader.buffered();
            if (buffered.len > 0 and (buffered[0] == '\n' or buffered[0] == '\r')) {
                _ = self.reader.take(1) catch return error.ImapReadFailed;
                continue;
            }
            const raw = self.reader.takeDelimiterExclusive('\n') catch return error.ImapReadFailed;
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            return line;
        }
    }

    const Tagged = struct { tag: []u8, success: bool, untagged: []u8 };

    /// Sends a tagged command and collects every untagged line (literals
    /// included) until its completion.
    fn tagged(self: *Client, allocator: std.mem.Allocator, command: []const u8) !Tagged {
        self.tag += 1;
        var tag_buf: [16]u8 = undefined;
        const tag = try std.fmt.bufPrint(&tag_buf, "a{d}", .{self.tag});
        try self.writer.print("{s} {s}\r\n", .{ tag, command });
        // The TLS writer fills the plain writer's buffer; that one must reach
        // the socket too.
        try self.writer.flush();
        if (self.tls_client != null) try self.writer_impl.interface.flush();

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var success = false;
        while (true) {
            var line = try self.readLine();
            if (std.mem.startsWith(u8, line, tag) and line.len > tag.len and line[tag.len] == ' ') {
                success = std.mem.startsWith(u8, line[tag.len + 1 ..], "OK");
                break;
            }
            // A literal: the line ends with {n}; read exactly n bytes next.
            if (line.len > 2 and line[line.len - 1] == '}') {
                if (std.mem.lastIndexOfScalar(u8, line, '{')) |brace| {
                    const count = std.fmt.parseInt(usize, line[brace + 1 .. line.len - 1], 10) catch 0;
                    try out.appendSlice(allocator, line);
                    try out.append(allocator, '\n');
                    if (count > 0) {
                        const literal = self.reader.take(count) catch return error.ImapReadFailed;
                        try out.appendSlice(allocator, literal);
                        try out.append(allocator, '\n');
                    }
                    continue;
                }
            }
            try out.appendSlice(allocator, line);
            try out.append(allocator, '\n');
        }
        return .{ .tag = try allocator.dupe(u8, tag), .success = success, .untagged = try out.toOwnedSlice(allocator) };
    }

    pub fn listFolders(self: *Client, allocator: std.mem.Allocator) ![][]u8 {
        const result = try self.tagged(allocator, "LIST \"\" \"*\"");
        defer allocator.free(result.tag);
        defer allocator.free(result.untagged);
        if (!result.success) return error.ImapCommandFailed;
        var folders: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (folders.items) |item| allocator.free(item);
            folders.deinit(allocator);
        }
        var lines = std.mem.splitScalar(u8, result.untagged, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "* LIST")) continue;
            // * LIST (\Flags) "/" "Name": the last quoted string is the name.
            var name: ?[]const u8 = null;
            var index: usize = 0;
            while (index < line.len) : (index += 1) {
                if (line[index] != '"') continue;
                const closing_quote = std.mem.indexOfScalarPos(u8, line, index + 1, '"') orelse break;
                name = line[index + 1 .. closing_quote];
                index = closing_quote;
            }
            const folder_name = name orelse continue;
            try folders.append(allocator, try allocator.dupe(u8, folder_name));
        }
        return folders.toOwnedSlice(allocator);
    }

    pub fn select(self: *Client, folder: []const u8) !usize {
        const command = try std.fmt.allocPrint(self.allocator, "SELECT \"{s}\"", .{folder});
        defer self.allocator.free(command);
        const result = try self.tagged(self.allocator, command);
        defer self.allocator.free(result.tag);
        defer self.allocator.free(result.untagged);
        if (!result.success) return error.ImapCommandFailed;
        var lines = std.mem.splitScalar(u8, result.untagged, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "* ")) continue;
            var words = std.mem.tokenizeScalar(u8, line[2..], ' ');
            const count = words.next() orelse continue;
            return std.fmt.parseInt(usize, count, 10) catch continue;
        }
        return 0;
    }

    pub fn searchAll(self: *Client, allocator: std.mem.Allocator) ![]u32 {
        const result = try self.tagged(allocator, "SEARCH ALL");
        defer allocator.free(result.tag);
        defer allocator.free(result.untagged);
        if (!result.success) return error.ImapCommandFailed;
        var numbers: std.ArrayListUnmanaged(u32) = .empty;
        errdefer numbers.deinit(allocator);
        var lines = std.mem.splitScalar(u8, result.untagged, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "* SEARCH")) continue;
            var words = std.mem.tokenizeScalar(u8, line["* SEARCH".len..], ' ');
            while (words.next()) |word| {
                const value = std.fmt.parseInt(u32, word, 10) catch continue;
                try numbers.append(allocator, value);
            }
        }
        return numbers.toOwnedSlice(allocator);
    }

    /// Fetches one item ("RFC822.HEADER" or "RFC822") for a sequence number.
    pub fn fetch(self: *Client, allocator: std.mem.Allocator, sequence: u32, item: []const u8) ![]u8 {
        const command = try std.fmt.allocPrint(allocator, "FETCH {d} {s}", .{ sequence, item });
        defer allocator.free(command);
        const result = try self.tagged(allocator, command);
        defer allocator.free(result.tag);
        defer allocator.free(result.untagged);
        if (!result.success) return error.ImapCommandFailed;
        const literal_start = std.mem.indexOfScalar(u8, result.untagged, '{') orelse return error.ImapNoLiteral;
        const literal_end = std.mem.indexOfScalarPos(u8, result.untagged, literal_start, '}') orelse return error.ImapNoLiteral;
        const count = std.fmt.parseInt(usize, result.untagged[literal_start + 1 .. literal_end], 10) catch return error.ImapNoLiteral;
        var start = literal_end + 1;
        if (start < result.untagged.len and result.untagged[start] == '\r') start += 1;
        if (start < result.untagged.len and result.untagged[start] == '\n') start += 1;
        if (start + count > result.untagged.len) return error.ImapNoLiteral;
        return allocator.dupe(u8, result.untagged[start .. start + count]);
    }
};

/// One header field from raw header text (empty when absent).
pub fn headerField(raw: []const u8, name: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var seen = false;
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len == 0) {
            // The literal may open with a blank line; only the blank line
            // after the headers ends the block.
            if (seen) break;
            continue;
        }
        seen = true;
        if (std.ascii.startsWithIgnoreCase(trimmed, name) and trimmed.len > name.len and trimmed[name.len] == ':') {
            return std.mem.trim(u8, trimmed[name.len + 1 ..], " \t");
        }
    }
    return "";
}

test "IMAP default ports follow MAIL_ENCRYPTION" {
    try std.testing.expectEqual(@as(u16, 143), defaultPort(.none));
    try std.testing.expectEqual(@as(u16, 143), defaultPort(.starttls));
    try std.testing.expectEqual(@as(u16, 993), defaultPort(.tls));
}

test "header fields are read from raw headers" {
    const raw = "From: Shop <a@b.c>\r\nSubject: Hi there\r\nDate: now\r\n\r\nbody";
    try std.testing.expectEqualStrings("Shop <a@b.c>", headerField(raw, "From"));
    try std.testing.expectEqualStrings("Hi there", headerField(raw, "Subject"));
    try std.testing.expectEqualStrings("", headerField(raw, "Cc"));
}
