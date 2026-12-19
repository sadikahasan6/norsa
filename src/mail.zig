//! Outgoing email over SMTP.
//!
//! `ns mail:test` sends through this module, and the production server uses
//! it for project code that asks to mail. Settings come from `MAIL_*`
//! variables (exported or in `.env`), the same way `DB_*` configures the
//! database: `MAIL_HOST`, `MAIL_PORT`, `MAIL_USERNAME`, `MAIL_PASSWORD`,
//! `MAIL_ENCRYPTION` (`none`, `starttls`, `tls`), `MAIL_FROM`, and
//! `MAIL_INSECURE=1` for self-signed local servers.
//!
//! The dialogue is plain SMTP: greet, `EHLO`, optionally `STARTTLS`, `AUTH
//! PLAIN`, `MAIL FROM`, `RCPT TO`, `DATA`, `QUIT`. Messages are MIME,
//! `text/plain` or `multipart/alternative` with an HTML part.

const std = @import("std");

pub const Encryption = enum { none, starttls, tls };

pub const Settings = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 25,
    encryption: Encryption = .none,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    from: []const u8 = "Norsa <norsa@localhost>",
    insecure: bool = false,
};

pub const Attachment = struct {
    filename: []const u8,
    content_type: []const u8 = "application/octet-stream",
    data: []const u8,
};

pub const Message = struct {
    to: []const []const u8,
    subject: []const u8,
    text: []const u8,
    html: ?[]const u8 = null,
    from: ?[]const u8 = null,
    cc: []const []const u8 = &.{},
    reply_to: ?[]const u8 = null,
    attachments: []const Attachment = &.{},
};

/// `MAIL_ENCRYPTION` as typed in `.env`.
pub fn parseEncryption(value: []const u8) Encryption {
    if (std.ascii.eqlIgnoreCase(value, "tls") or std.ascii.eqlIgnoreCase(value, "ssl")) return .tls;
    if (std.ascii.eqlIgnoreCase(value, "starttls")) return .starttls;
    return .none;
}

/// Port used when `MAIL_PORT` is not set: the usual port of the chosen
/// encryption (25 plain, 587 submission, 465 implicit TLS).
pub fn defaultPort(encryption: Encryption) u16 {
    return switch (encryption) {
        .none => 25,
        .starttls => 587,
        .tls => 465,
    };
}

pub const SendError = error{
    ConnectionRefused,
    GreetingFailed,
    EhloFailed,
    StartTlsFailed,
    AuthFailed,
    SenderRejected,
    RecipientRejected,
    DataRejected,
    MessageRejected,
    UnexpectedReply,
    TooManyRecipients,
    NoRecipients,
};

/// Sends one message. `Message` text is sent as-is (CRLF is normalized) and
/// an HTML part turns the body into `multipart/alternative`.
pub fn send(io: std.Io, allocator: std.mem.Allocator, settings: Settings, message: Message) !void {
    if (message.to.len == 0) return SendError.NoRecipients;

    const address = std.Io.net.IpAddress.parse(settings.host, settings.port) catch
        std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = settings.port } };
    const stream = try address.connect(io, .{ .mode = .stream });
    // The stream is owned by the connection; close it when done.

    var conn = Conn{ .io = io, .allocator = allocator, .stream = stream };
    defer conn.deinit();

    // STARTTLS layers TLS over these, so they must hold a full TLS record.
    var rbuf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
    var wbuf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
    conn.reader_impl = stream.reader(io, &rbuf);
    conn.writer_impl = stream.writer(io, &wbuf);
    conn.reader = &conn.reader_impl.interface;
    conn.writer = &conn.writer_impl.interface;

    try conn.expect(220, SendError.GreetingFailed);

    // Servers validate the EHLO domain, so use the sender's domain and
    // give it a dot when the project uses a bare name like `localhost`.
    const from = message.from orelse settings.from;
    const envelope_from = addressOf(from);
    const from_domain = if (std.mem.lastIndexOfScalar(u8, envelope_from, '@')) |at| envelope_from[at + 1 ..] else "localhost";
    const ehlo_alloc: ?[]u8 = if (std.mem.indexOfScalar(u8, from_domain, '.') != null)
        null
    else
        try std.fmt.allocPrint(allocator, "mail.{s}", .{from_domain});
    defer if (ehlo_alloc) |text| allocator.free(text);
    const ehlo_domain = ehlo_alloc orelse from_domain;

    // EHLO first; servers that do not know it still answer HELO.
    const ehlo_line = try std.fmt.allocPrint(allocator, "EHLO {s}", .{ehlo_domain});
    defer allocator.free(ehlo_line);
    conn.command(ehlo_line, 250) catch {
        const helo = try std.fmt.allocPrint(allocator, "HELO {s}", .{ehlo_domain});
        defer allocator.free(helo);
        try conn.command(helo, 250);
    };

    if (settings.encryption == .starttls) {
        try conn.command("STARTTLS", 220);
        try conn.startTls(settings);
        // RFC 3207: the capabilities are re-discovered after STARTTLS.
        try conn.command(ehlo_line, 250);
    }

    const advertises_auth = std.mem.indexOf(u8, conn.last_reply[0..conn.last_reply_len], "AUTH") != null;
    if (settings.username) |username| {
        if (!advertises_auth) {
            // Port 25 usually takes local mail without AUTH; offering
            // credentials anyway would be answered with a rejection.
        } else {
            const password = settings.password orelse "";
            const raw = try std.fmt.allocPrint(allocator, "\x00{s}\x00{s}", .{ username, password });
            defer allocator.free(raw);
            const encoded = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
            defer allocator.free(encoded);
            _ = std.base64.standard.Encoder.encode(encoded, raw);
            const line = try std.fmt.allocPrint(allocator, "AUTH PLAIN {s}", .{encoded});
            defer allocator.free(line);
            try conn.command(line, 235);
        }
    }

    {
        const line = try std.fmt.allocPrint(allocator, "MAIL FROM:<{s}>", .{envelope_from});
        defer allocator.free(line);
        try conn.command(line, 250);
    }
    var recipients: usize = 0;
    for ([_][]const []const u8{ message.to, message.cc }) |list| {
        for (list) |rcpt| {
            if (recipients == 100) return SendError.TooManyRecipients;
            const line = try std.fmt.allocPrint(allocator, "RCPT TO:<{s}>", .{addressOf(rcpt)});
            defer allocator.free(line);
            try conn.command(line, 250);
            recipients += 1;
        }
    }

    const body = try buildMessage(allocator, settings, message, conn.io);
    defer allocator.free(body);

    try conn.command("DATA", 354);
    try conn.writeData(body);
    try conn.expect(250, SendError.MessageRejected);

    conn.command("QUIT", 221) catch {};
}

/// The bare address inside `Name <a@b>` (or the whole string).
pub fn addressOf(value: []const u8) []const u8 {
    const open = std.mem.lastIndexOfScalar(u8, value, '<');
    if (open) |start| {
        if (std.mem.indexOfScalarPos(u8, value, start, '>')) |end| return value[start + 1 .. end];
    }
    return std.mem.trim(u8, value, " \t");
}

/// Builds the MIME message: headers, a text part, and an HTML part when one
/// is given (`multipart/alternative`).
pub fn buildMessage(allocator: std.mem.Allocator, settings: Settings, message: Message, io: std.Io) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const from = message.from orelse settings.from;
    const domain = blk: {
        const addr = addressOf(from);
        if (std.mem.lastIndexOfScalar(u8, addr, '@')) |at| break :blk addr[at + 1 ..];
        break :blk "localhost";
    };

    try out.appendSlice(allocator, "From: ");
    try out.appendSlice(allocator, from);
    try out.appendSlice(allocator, "\r\nTo: ");
    for (message.to, 0..) |rcpt, i| {
        if (i > 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, rcpt);
    }
    if (message.cc.len > 0) {
        try out.appendSlice(allocator, "\r\nCc: ");
        for (message.cc, 0..) |rcpt, i| {
            if (i > 0) try out.appendSlice(allocator, ", ");
            try out.appendSlice(allocator, rcpt);
        }
    }
    if (message.reply_to) |reply| {
        try out.appendSlice(allocator, "\r\nReply-To: ");
        try out.appendSlice(allocator, reply);
    }
    try out.appendSlice(allocator, "\r\nSubject: ");
    try appendHeaderText(&out, allocator, message.subject);

    try out.appendSlice(allocator, "\r\nDate: ");
    try appendDate(&out, allocator, io);

    var id_bytes: [16]u8 = undefined;
    io.random(&id_bytes);
    try out.appendSlice(allocator, "\r\nMessage-ID: <");
    for (id_bytes) |byte| try out.print(allocator, "{x:0>2}", .{byte});
    try out.appendSlice(allocator, "@");
    try out.appendSlice(allocator, domain);
    try out.appendSlice(allocator, ">");

    try out.appendSlice(allocator, "\r\nMIME-Version: 1.0\r\n");

    if (message.attachments.len == 0) {
        try appendBodyPart(&out, allocator, message);
    } else {
        const mixed = "norsa-mixed-7d4a2b";
        try out.appendSlice(allocator, "Content-Type: multipart/mixed; boundary=\"");
        try out.appendSlice(allocator, mixed);
        try out.appendSlice(allocator, "\"\r\n\r\n--");
        try out.appendSlice(allocator, mixed);
        try out.appendSlice(allocator, "\r\n");
        try appendBodyPart(&out, allocator, message);
        for (message.attachments) |attachment| {
            try out.appendSlice(allocator, "\r\n--");
            try out.appendSlice(allocator, mixed);
            try out.appendSlice(allocator, "\r\nContent-Type: ");
            try out.appendSlice(allocator, attachment.content_type);
            try out.appendSlice(allocator, "\r\nContent-Disposition: attachment; filename=\"");
            for (attachment.filename) |c| {
                if (c == '"' or c == '\r' or c == '\n' or c < 0x20) continue;
                try out.append(allocator, c);
            }
            try out.appendSlice(allocator, "\"\r\nContent-Transfer-Encoding: base64\r\n\r\n");
            try appendBase64Wrapped(&out, allocator, attachment.data);
        }
        try out.appendSlice(allocator, "\r\n--");
        try out.appendSlice(allocator, mixed);
        try out.appendSlice(allocator, "--\r\n");
    }
    return out.toOwnedSlice(allocator);
}

/// The message body: plain text, or text + HTML as multipart/alternative.
fn appendBodyPart(out: *std.ArrayList(u8), allocator: std.mem.Allocator, message: Message) !void {
    if (message.html) |html| {
        const boundary = "norsa-boundary-2c1f9e";
        try out.appendSlice(allocator, "Content-Type: multipart/alternative; boundary=\"");
        try out.appendSlice(allocator, boundary);
        try out.appendSlice(allocator, "\"\r\n\r\n--");
        try out.appendSlice(allocator, boundary);
        try out.appendSlice(allocator, "\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n");
        try appendCrlfText(out, allocator, message.text);
        try out.appendSlice(allocator, "\r\n--");
        try out.appendSlice(allocator, boundary);
        try out.appendSlice(allocator, "\r\nContent-Type: text/html; charset=utf-8\r\n\r\n");
        try appendCrlfText(out, allocator, html);
        try out.appendSlice(allocator, "\r\n--");
        try out.appendSlice(allocator, boundary);
        try out.appendSlice(allocator, "--");
    } else {
        try out.appendSlice(allocator, "Content-Type: text/plain; charset=utf-8\r\n\r\n");
        try appendCrlfText(out, allocator, message.text);
    }
}

/// Base64 with CRLF every 76 characters, as MIME requires.
fn appendBase64Wrapped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, data: []const u8) !void {
    const encoder = std.base64.standard.Encoder;
    const encoded_len = encoder.calcSize(data.len);
    const encoded = try allocator.alloc(u8, encoded_len);
    defer allocator.free(encoded);
    _ = encoder.encode(encoded, data);
    var index: usize = 0;
    while (index < encoded.len) : (index += 76) {
        try out.appendSlice(allocator, encoded[index..@min(index + 76, encoded.len)]);
        try out.appendSlice(allocator, "\r\n");
    }
}

/// RFC 2047 encoded words for headers that contain non-ASCII text.
fn appendHeaderText(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    const ascii = blk: {
        for (text) |c| if (c >= 0x80) break :blk false;
        break :blk true;
    };
    if (ascii) {
        try out.appendSlice(allocator, text);
        return;
    }
    try out.appendSlice(allocator, "=?UTF-8?B?");
    const encoded = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(text.len));
    defer allocator.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, text);
    try out.appendSlice(allocator, encoded);
    try out.appendSlice(allocator, "?=");
}

/// RFC 5322 date, like `Wed, 17 Dec 2026 12:30:05 +0000`.
fn appendDate(out: *std.ArrayList(u8), allocator: std.mem.Allocator, io: std.Io) !void {
    const now = std.Io.Clock.real.now(io);
    const seconds: i128 = @intCast(@divFloor(now.toNanoseconds(), std.time.ns_per_s));
    const epoch = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(seconds, 0)) };
    const day_seconds = epoch.getDaySeconds();
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const weekday = weekdays[(epoch.getEpochDay().day + 4) % 7];
    try out.print(allocator, "{s}, {d} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} +0000", .{
        weekday,
        month_day.day_index + 1,
        months[month_day.month.numeric() - 1],
        year_day.year,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    });
}

/// Appends `text` with CRLF line endings, normalizing bare LF.
fn appendCrlfText(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\r') {
            try out.appendSlice(allocator, "\r\n");
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
        } else if (c == '\n') {
            try out.appendSlice(allocator, "\r\n");
        } else {
            try out.append(allocator, c);
        }
    }
}

/// One SMTP connection: owns the stream, its buffered reader/writer, and the
/// optional TLS client layered over them.
const Conn = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    reader_impl: std.Io.net.Stream.Reader = undefined,
    writer_impl: std.Io.net.Stream.Writer = undefined,
    reader: *std.Io.Reader = undefined,
    writer: *std.Io.Writer = undefined,
    tls_client: ?std.crypto.tls.Client = null,
    /// The last complete reply, so EHLO's capabilities can be inspected.
    last_reply: [1024]u8 = undefined,
    last_reply_len: usize = 0,
    tls_read_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    tls_write_buf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    ca_bundle: std.crypto.Certificate.Bundle = .empty,
    ca_lock: std.Io.RwLock = .init,
    ca_loaded: bool = false,
    closed: bool = false,

    fn deinit(self: *Conn) void {
        if (self.ca_loaded) self.ca_bundle.deinit(self.allocator);
        if (self.tls_client) |*tls| tls.end() catch {};
        if (!self.closed) self.stream.close(self.io);
        self.closed = true;
    }

    /// Reads one reply (possibly multi-line) and checks its code.
    fn expect(self: *Conn, code: u16, failed: anyerror) !void {
        var last_line: []const u8 = "";
        var line_buf: [512]u8 = undefined;
        self.last_reply_len = 0;
        while (true) {
            // takeDelimiterExclusive does not consume a delimiter that sits
            // at the start of the buffer, so skip stray CR/LF bytes first.
            const buffered = self.reader.buffered();
            if (buffered.len > 0 and (buffered[0] == '\n' or buffered[0] == '\r')) {
                _ = self.reader.take(1) catch return SendError.UnexpectedReply;
                continue;
            }
            const raw = self.reader.takeDelimiterExclusive('\n') catch return SendError.UnexpectedReply;
            // Servers may pad with blank lines; ignore them.
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            if (line.len < 3) return SendError.UnexpectedReply;
            const line_code = std.fmt.parseInt(u16, line[0..3], 10) catch return SendError.UnexpectedReply;
            const more = line.len > 3 and line[3] == '-';
            const copy_len = @min(line.len, line_buf.len);
            @memcpy(line_buf[0..copy_len], line[0..copy_len]);
            last_line = line_buf[0..copy_len];
            const room = self.last_reply.len - self.last_reply_len;
            const added = @min(line.len, room);
            @memcpy(self.last_reply[self.last_reply_len..][0..added], line[0..added]);
            self.last_reply_len += added;
            if (self.last_reply_len < self.last_reply.len) {
                self.last_reply[self.last_reply_len] = ' ';
                self.last_reply_len += 1;
            }
            if (!more) {
                if (line_code != code) {
                    std.debug.print("mail: server answered {s}\n", .{last_line});
                    return failed;
                }
                return;
            }
        }
    }

    fn command(self: *Conn, line: []const u8, code: u16) !void {
        try self.writer.writeAll(line);
        try self.writer.writeAll("\r\n");
        try self.flushOut();
        try self.expect(code, SendError.UnexpectedReply);
    }

    /// The TLS writer fills the plain writer's buffer; that one must reach
    /// the socket too.
    fn flushOut(self: *Conn) !void {
        try self.writer.flush();
        if (self.tls_client != null) try self.writer_impl.interface.flush();
    }

    /// Sends the message body with dot-stuffing and the final `.` line.
    fn writeData(self: *Conn, body: []const u8) !void {
        var at_line_start = true;
        for (body) |c| {
            if (at_line_start and c == '.') try self.writer.writeAll(".");
            try self.writer.writeByte(c);
            at_line_start = c == '\n';
        }
        if (!at_line_start) try self.writer.writeAll("\r\n");
        try self.writer.writeAll(".\r\n");
        try self.flushOut();
    }

    /// STARTTLS: flushes the plain writer, then layers TLS over the same
    /// stream and switches the reader/writer to it.
    fn startTls(self: *Conn, settings: Settings) !void {
        try self.writer_impl.interface.flush();
        // The server waits for our handshake, so anything still buffered is
        // trailing junk from the last plain line and would corrupt TLS.
        const leftover = self.reader_impl.interface.buffered();
        if (leftover.len > 0) _ = self.reader_impl.interface.take(leftover.len) catch {};
        var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        self.io.random(&entropy);
        const now = std.Io.Clock.real.now(self.io);
        if (!settings.insecure) {
            self.ca_bundle.rescan(self.allocator, self.io, now) catch {};
            self.ca_loaded = true;
        }
        self.tls_client = try std.crypto.tls.Client.init(&self.reader_impl.interface, &self.writer_impl.interface, .{
            .host = if (settings.insecure) .no_verification else .{ .explicit = settings.host },
            .ca = if (settings.insecure)
                .no_verification
            else
                .{ .bundle = .{ .gpa = self.allocator, .io = self.io, .lock = &self.ca_lock, .bundle = &self.ca_bundle } },
            .read_buffer = &self.tls_read_buf,
            .write_buffer = &self.tls_write_buf,
            .entropy = &entropy,
            .realtime_now = now,
        });
        self.reader = &self.tls_client.?.reader;
        self.writer = &self.tls_client.?.writer;
    }
};

test "addressOf unwraps display names" {
    try std.testing.expectEqualStrings("a@b.com", addressOf("Name <a@b.com>"));
    try std.testing.expectEqualStrings("a@b.com", addressOf(" a@b.com "));
}

test "parseEncryption reads the .env spellings" {
    try std.testing.expectEqual(Encryption.tls, parseEncryption("TLS"));
    try std.testing.expectEqual(Encryption.starttls, parseEncryption("starttls"));
    try std.testing.expectEqual(Encryption.none, parseEncryption(""));
}

test "buildMessage writes headers, text, and an HTML alternative" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const settings = Settings{ .from = "Norsa <norsa@localhost>" };
    const plain = try buildMessage(allocator, settings, .{
        .to = &.{ "a@localhost", "b@localhost" },
        .subject = "Hello",
        .text = "first\nsecond",
    }, io);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "To: a@localhost, b@localhost") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Subject: Hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "first\r\nsecond") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Content-Type: text/plain") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "multipart/alternative") == null);

    const both = try buildMessage(allocator, settings, .{
        .to = &.{"a@localhost"},
        .subject = "Hello",
        .text = "plain",
        .html = "<b>rich</b>",
    }, io);
    defer allocator.free(both);
    try std.testing.expect(std.mem.indexOf(u8, both, "multipart/alternative") != null);
    try std.testing.expect(std.mem.indexOf(u8, both, "<b>rich</b>") != null);
}

// --- Project mail calls ----------------------------------------------------
//
// Page scripts run in the browser, so `mail(...)` there posts to
// `/_norsa/mail` and the server sends it. The server keeps an allowlist of
// the calls written in the project sources, like the SQL allowlist behind
// `query()`: literal arguments must match exactly and non-literals match
// anything. The recipient is required to be a literal, so the endpoint can
// never be turned into an open relay.

const Arg = union(enum) {
    literal: []u8,
    any: void,
};

const Template = struct {
    args: []Arg,
};

var allowed: std.ArrayListUnmanaged(Template) = .empty;
var allowed_mutex: std.Io.Mutex = .init;
var server_settings: Settings = .{};
var server_configured: bool = false;

/// The MAIL_* settings resolved at startup by `ns dev`, `ns serve`, or the
/// standalone server.
pub fn configure(settings: Settings) void {
    server_settings = settings;
    server_configured = true;
}

/// Restores the unconfigured startup state; used by tests.
pub fn resetConfiguration() void {
    server_settings = .{};
    server_configured = false;
}

pub fn isConfigured() bool {
    return server_configured;
}

pub fn configuredSettings() ?Settings {
    return if (server_configured) server_settings else null;
}

/// Registers every `mail(...)` call found in `src/` so the browser endpoint
/// may only send what the project itself wrote.
pub fn loadProjectStatements(io: std.Io, allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var found: std.ArrayListUnmanaged(Template) = .empty;
    errdefer freeTemplates(allocator, &found);

    var src = std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer src.close(io);

    var walker = try src.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".nsn") and
            !std.mem.endsWith(u8, entry.basename, ".html")) continue;
        const source = src.readFileAlloc(io, entry.path, arena, .limited(4 * 1024 * 1024)) catch continue;
        try collectMailCalls(allocator, &found, source);
    }

    allowed_mutex.lockUncancelable(io);
    defer allowed_mutex.unlock(io);
    freeTemplates(allocator, &allowed);
    allowed = found;
}

fn freeTemplates(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged(Template)) void {
    for (list.items) |template| {
        for (template.args) |arg| switch (arg) {
            .literal => |text| allocator.free(text),
            .any => {},
        };
        allocator.free(template.args);
    }
    list.deinit(allocator);
    list.* = .empty;
}

fn collectMailCalls(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(Template), source: []const u8) !void {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, "mail(")) |at| {
        cursor = at + "mail(".len;
        var parsed = (try parseCallArgs(allocator, source, cursor)) orelse continue;
        defer parsed.deinit(allocator);
        cursor = parsed.end;
        if (parsed.args.items.len == 0) continue;
        if (parsed.args.items[0] != .literal) {
            std.debug.print("mail: skipped a mail(...) call whose recipient is not a string literal\n", .{});
            continue;
        }
        var args = try allocator.alloc(Arg, parsed.args.items.len);
        errdefer allocator.free(args);
        for (parsed.args.items, 0..) |arg, index| {
            args[index] = switch (arg) {
                .literal => |text| .{ .literal = try allocator.dupe(u8, text) },
                .any => .any,
            };
        }
        try out.append(allocator, .{ .args = args });
    }
}

const ParsedCall = struct {
    args: std.ArrayListUnmanaged(Arg) = .empty,
    end: usize = 0,

    fn deinit(self: *ParsedCall, allocator: std.mem.Allocator) void {
        for (self.args.items) |arg| switch (arg) {
            .literal => |text| allocator.free(text),
            .any => {},
        };
        self.args.deinit(allocator);
    }
};

/// Splits the arguments of a call starting right after `(`.
fn parseCallArgs(allocator: std.mem.Allocator, source: []const u8, start: usize) !?ParsedCall {
    var parsed = ParsedCall{};
    errdefer parsed.deinit(allocator);
    var depth: usize = 0;
    var quote: ?u8 = null;
    var arg_start = start;
    var i = start;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        if (quote) |open| {
            if (c == '\\') {
                i += 1;
            } else if (c == open) {
                quote = null;
            }
            continue;
        }
        switch (c) {
            '"', '\'', '`' => quote = c,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                if (depth == 0) {
                    if (c == ')') {
                        try parsed.args.append(allocator, try classifyArg(allocator, source[arg_start..i]));
                        parsed.end = i + 1;
                        return parsed;
                    }
                } else {
                    depth -= 1;
                }
            },
            ',' => if (depth == 0 and quote == null) {
                try parsed.args.append(allocator, try classifyArg(allocator, source[arg_start..i]));
                arg_start = i + 1;
            },
            else => {},
        }
    }
    return null;
}

fn classifyArg(allocator: std.mem.Allocator, raw: []const u8) !Arg {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len >= 2) {
        const quote = text[0];
        if ((quote == '"' or quote == '\'' or quote == '`') and text[text.len - 1] == quote) {
            const inner = text[1 .. text.len - 1];
            if (std.mem.indexOfScalar(u8, inner, quote) == null and std.mem.indexOfScalar(u8, inner, '\\') == null) {
                return .{ .literal = try allocator.dupe(u8, inner) };
            }
        }
    }
    return .any;
}

fn templateAllowed(io: std.Io, args: []const []const u8) bool {
    allowed_mutex.lockUncancelable(io);
    defer allowed_mutex.unlock(io);
    outer: for (allowed.items) |template| {
        if (template.args.len != args.len) continue;
        for (template.args, 0..) |arg, index| switch (arg) {
            .literal => |text| if (!std.mem.eql(u8, text, args[index])) continue :outer,
            .any => {},
        };
        return true;
    }
    return false;
}

pub const DispatchError = error{
    MailNotConfigured,
    MailNotAllowed,
    NoRecipients,
};

/// Sends one `mail(to, subject, body, html?)` call from a page script.
pub fn dispatch(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len == 0) return DispatchError.NoRecipients;
    if (!server_configured) return DispatchError.MailNotConfigured;
    if (!templateAllowed(io, args)) {
        // A call added since the last scan (an edit under `ns dev`).
        loadProjectStatements(io, allocator) catch {};
        if (!templateAllowed(io, args)) return DispatchError.MailNotAllowed;
    }
    const to = [_][]const u8{args[0]};
    try send(io, allocator, server_settings, .{
        .to = &to,
        .subject = if (args.len > 1) args[1] else "",
        .text = if (args.len > 2) args[2] else "",
        .html = if (args.len > 3 and args[3].len > 0) args[3] else null,
    });
}

test "mail call scanning pins literals and requires a literal recipient" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();
    var out: std.ArrayListUnmanaged(Template) = .empty;
    defer freeTemplates(allocator, &out);
    try collectMailCalls(allocator, &out, "mail(\"a@b.c\", subject, \"Hi\", opts);");
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqual(@as(usize, 4), out.items[0].args.len);
    try std.testing.expectEqualStrings("a@b.c", out.items[0].args[0].literal);
    try std.testing.expect(out.items[0].args[1] == .any);
    try std.testing.expectEqualStrings("Hi", out.items[0].args[2].literal);

    try collectMailCalls(allocator, &out, "mail(to, \"s\", \"b\");");
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
}

pub const PayloadError = error{InvalidMailPayload} || std.json.ParseError(std.json.Scanner) || std.mem.Allocator.Error;

/// Parses the browser payload `{"args": [strings]}` and dispatches it.
pub fn dispatchJson(io: std.Io, allocator: std.mem.Allocator, body: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return PayloadError.InvalidMailPayload;
    defer parsed.deinit();
    const args_value = switch (parsed.value) {
        .object => |object| object.get("args") orelse return PayloadError.InvalidMailPayload,
        else => return PayloadError.InvalidMailPayload,
    };
    var args: std.ArrayListUnmanaged([]const u8) = .empty;
    defer args.deinit(allocator);
    switch (args_value) {
        .array => |items| for (items.items) |item| switch (item) {
            .string => |text| try args.append(allocator, text),
            else => return PayloadError.InvalidMailPayload,
        },
        else => return PayloadError.InvalidMailPayload,
    }
    try dispatch(io, allocator, args.items);
}

test "attachments turn the message into multipart/mixed" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const raw = try buildMessage(allocator, Settings{}, .{
        .to = &.{"a@localhost"},
        .subject = "With file",
        .text = "see attached",
        .attachments = &.{.{ .filename = "note.txt", .content_type = "text/plain", .data = "hello" }},
    }, io);
    defer allocator.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "multipart/mixed") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "Content-Disposition: attachment; filename=\"note.txt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "aGVsbG8=") != null);
}
