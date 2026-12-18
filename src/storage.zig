//! File uploads: multipart parsing, a local storage backend, and the
//! `POST /_norsa/upload` endpoint behind the browser's `upload(file)`.
//!
//! Files land under `STORAGE_PATH` (default `storage/uploads`) with a random
//! name and an extension picked from the sniffed content, never from the
//! client's filename or content type. Only raster images and PDF are
//! accepted: SVG can carry script, so it is refused rather than served
//! inline. `STORAGE_MAX_BYTES` caps one file (default 8 MiB).
//!
//! Uploaded files are served from `GET /uploads/<name>` straight from the
//! storage directory, in development and production alike, independent of
//! any `dist/` build.

const std = @import("std");
const body = @import("body.zig");
const security_headers = @import("security_headers.zig");

pub const default_path = "storage/uploads";
pub const default_max_bytes: usize = 8 * 1024 * 1024;
/// Multipart framing overhead allowed on top of the file limit.
pub const overhead_bytes: usize = 64 * 1024;

pub const Driver = enum { local, s3 };

pub const Settings = struct {
    driver: Driver = .local,
    /// Local disk directory, or unused for S3.
    path: []const u8 = default_path,
    max_bytes: usize = default_max_bytes,
    /// Largest accepted image edge in pixels.
    max_dimension: u32 = 8000,
    /// S3-compatible endpoint, e.g. `http://127.0.0.1:9000` (MinIO).
    s3_endpoint: []const u8 = "",
    s3_bucket: []const u8 = "",
    s3_region: []const u8 = "us-east-1",
    s3_access_key: []const u8 = "",
    s3_secret_key: []const u8 = "",
};

var current: Settings = .{};
var configured: bool = false;

pub fn configure(settings_value: Settings) void {
    current = settings_value;
    configured = true;
}

pub fn active() Settings {
    return current;
}

fn storage_path() []const u8 {
    return current.path;
}

fn max_bytes() usize {
    return current.max_bytes;
}

fn max_dimension() u32 {
    return current.max_dimension;
}

pub const Stored = struct {
    key: []u8,
    url: []u8,
    size: usize,
    content_type: []const u8,
    width: u32 = 0,
    height: u32 = 0,
};

pub fn freeStored(allocator: std.mem.Allocator, stored: Stored) void {
    allocator.free(stored.key);
    allocator.free(stored.url);
}

pub const SaveError = error{
    UnsupportedType,
    EmptyFile,
    FileTooLarge,
    ImageTooLarge,
};

/// One multipart part. Slices point into the request body (which outlives
/// the parts) except `filename`/`name`, which also point into it.
pub const Part = struct {
    name: []const u8,
    filename: ?[]const u8,
    content_type: ?[]const u8,
    data: []const u8,
};

/// The `boundary=` parameter of a `multipart/form-data` content type.
pub fn boundaryFrom(content_type: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(content_type, "multipart/form-data")) return null;
    var rest = content_type;
    while (std.mem.indexOf(u8, rest, "boundary=")) |at| {
        var value = rest[at + "boundary=".len ..];
        if (value.len >= 2 and value[0] == '"') {
            const end = std.mem.indexOfScalarPos(u8, value, 1, '"') orelse return null;
            return value[1..end];
        }
        if (std.mem.indexOfScalar(u8, value, ';')) |end| value = value[0..end];
        return std.mem.trim(u8, value, " \t");
    }
    return null;
}

/// Splits a multipart body into its parts. The caller owns the returned slice
/// (the part data itself points into `payload`).
pub fn parseMultipart(allocator: std.mem.Allocator, boundary: []const u8, payload: []const u8) ![]Part {
    var parts: std.ArrayListUnmanaged(Part) = .empty;
    errdefer parts.deinit(allocator);

    var delimiter_buf: [128]u8 = undefined;
    const delimiter = std.fmt.bufPrint(&delimiter_buf, "--{s}", .{boundary}) catch return error.InvalidBoundary;

    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, payload, cursor, delimiter)) |start| {
        var index = start + delimiter.len;
        // Closing delimiter: --boundary--
        if (index + 1 < payload.len and payload[index] == '-' and payload[index + 1] == '-') break;
        // Skip the CRLF that follows the boundary.
        if (index + 1 < payload.len and payload[index] == '\r' and payload[index + 1] == '\n') index += 2;
        const next = std.mem.indexOfPos(u8, payload, index, delimiter) orelse break;

        var section = payload[index..next];
        // The CRLF before the next boundary belongs to the framing.
        if (std.mem.endsWith(u8, section, "\r\n")) section = section[0 .. section.len - 2];

        const header_end = std.mem.indexOf(u8, section, "\r\n\r\n") orelse {
            cursor = next;
            continue;
        };
        const headers = section[0..header_end];
        const data = section[header_end + 4 ..];

        var part = Part{ .name = "", .filename = null, .content_type = null, .data = data };
        var lines = std.mem.splitSequence(u8, headers, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const header_name = std.mem.trim(u8, line[0..colon], " \t");
            const header_value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(header_name, "content-disposition")) {
                if (param(header_value, "name")) |value| part.name = value;
                if (param(header_value, "filename")) |value| part.filename = value;
            } else if (std.ascii.eqlIgnoreCase(header_name, "content-type")) {
                part.content_type = header_value;
            }
        }
        if (part.name.len > 0) try parts.append(allocator, part);
        cursor = next;
    }
    return parts.toOwnedSlice(allocator);
}

fn param(value: []const u8, key: []const u8) ?[]const u8 {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, value, cursor, key)) |at| {
        cursor = at + key.len;
        if (at > 0 and value[at - 1] != ';' and value[at - 1] != ' ') continue;
        var rest = value[cursor..];
        rest = std.mem.trimStart(u8, rest, " ");
        if (rest.len == 0 or rest[0] != '=') continue;
        rest = rest[1..];
        if (rest.len >= 2 and rest[0] == '"') {
            const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
            return rest[1..end];
        }
        if (std.mem.indexOfScalar(u8, rest, ';')) |end| return std.mem.trim(u8, rest[0..end], " \t");
        return std.mem.trim(u8, rest, " \t");
    }
    return null;
}

pub const ImageSize = struct {
    width: u32 = 0,
    height: u32 = 0,
};

fn readU32BE(data: []const u8, at: usize) ?u32 {
    if (at + 4 > data.len) return null;
    return (@as(u32, data[at]) << 24) | (@as(u32, data[at + 1]) << 16) | (@as(u32, data[at + 2]) << 8) | data[at + 3];
}

fn readU16BE(data: []const u8, at: usize) ?u16 {
    if (at + 2 > data.len) return null;
    return (@as(u16, data[at]) << 8) | data[at + 1];
}

fn readU16LE(data: []const u8, at: usize) ?u16 {
    if (at + 2 > data.len) return null;
    return @as(u16, data[at]) | (@as(u16, data[at + 1]) << 8);
}

fn readU24LE(data: []const u8, at: usize) ?u32 {
    if (at + 3 > data.len) return null;
    return @as(u32, data[at]) | (@as(u32, data[at + 1]) << 8) | (@as(u32, data[at + 2]) << 16);
}

/// Width and height read from the file header (PNG, JPEG, GIF, WebP). Pure
/// header math - nothing is decoded.
pub fn imageSize(data: []const u8) ?ImageSize {
    // PNG: IHDR carries width/height as big-endian u32 after the signature.
    if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) {
        const width = readU32BE(data, 16) orelse return null;
        const height = readU32BE(data, 20) orelse return null;
        return .{ .width = width, .height = height };
    }
    // GIF: logical screen descriptor, little-endian u16 pair.
    if (std.mem.startsWith(u8, data, "GIF87a") or std.mem.startsWith(u8, data, "GIF89a")) {
        const width = readU16LE(data, 6) orelse return null;
        const height = readU16LE(data, 8) orelse return null;
        return .{ .width = width, .height = height };
    }
    // JPEG: walk the segments to the first SOF marker.
    if (std.mem.startsWith(u8, data, "\xff\xd8")) {
        var at: usize = 2;
        while (at + 4 <= data.len) {
            if (data[at] != 0xFF) return null;
            const marker = data[at + 1];
            at += 2;
            if (marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) continue;
            const segment_len = readU16BE(data, at) orelse return null;
            if (marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC) {
                const height = readU16BE(data, at + 3) orelse return null;
                const width = readU16BE(data, at + 5) orelse return null;
                return .{ .width = width, .height = height };
            }
            at += segment_len;
        }
        return null;
    }
    // WebP: RIFF container; VP8X, VP8 (lossy) and VP8L carry the size differently.
    if (data.len >= 16 and std.mem.startsWith(u8, data, "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) {
        const chunk = data[12..16];
        if (std.mem.eql(u8, chunk, "VP8X")) {
            const width = (readU24LE(data, 24) orelse return null) + 1;
            const height = (readU24LE(data, 27) orelse return null) + 1;
            return .{ .width = width, .height = height };
        }
        if (std.mem.eql(u8, chunk, "VP8 ")) {
            const width = (readU16LE(data, 26) orelse return null) & 0x3FFF;
            const height = (readU16LE(data, 28) orelse return null) & 0x3FFF;
            return .{ .width = width, .height = height };
        }
        if (std.mem.eql(u8, chunk, "VP8L")) {
            if (data.len < 25) return null;
            const bits = @as(u32, data[21]) | (@as(u32, data[22]) << 8) | (@as(u32, data[23]) << 16) | (@as(u32, data[24]) << 24);
            const width = (bits & 0x3FFF) + 1;
            const height = ((bits >> 14) & 0x3FFF) + 1;
            return .{ .width = width, .height = height };
        }
        return null;
    }
    return null;
}

const Kind = struct {
    content_type: []const u8,
    ext: []const u8,
};

/// Sniffs the file type from its leading bytes. SVG (and anything else that
/// could carry markup or script) is deliberately absent.
fn sniff(data: []const u8) ?Kind {
    if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return .{ .content_type = "image/png", .ext = "png" };
    if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) return .{ .content_type = "image/jpeg", .ext = "jpg" };
    if (std.mem.startsWith(u8, data, "GIF87a") or std.mem.startsWith(u8, data, "GIF89a")) return .{ .content_type = "image/gif", .ext = "gif" };
    if (data.len >= 12 and std.mem.startsWith(u8, data, "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return .{ .content_type = "image/webp", .ext = "webp" };
    if (std.mem.startsWith(u8, data, "%PDF")) return .{ .content_type = "application/pdf", .ext = "pdf" };
    return null;
}

/// Writes one uploaded file under a generated name and returns its key/URL.
pub fn save(io: std.Io, allocator: std.mem.Allocator, filename: []const u8, claimed_type: ?[]const u8, data: []const u8) !Stored {
    _ = filename;
    _ = claimed_type;
    if (data.len == 0) return SaveError.EmptyFile;
    if (data.len > max_bytes()) return SaveError.FileTooLarge;
    const kind = sniff(data) orelse return SaveError.UnsupportedType;
    const dimensions = imageSize(data) orelse ImageSize{};
    if (dimensions.width > max_dimension() or dimensions.height > max_dimension()) return SaveError.ImageTooLarge;

    var random: [8]u8 = undefined;
    io.random(&random);
    const hex = "0123456789abcdef";
    var name_buf: [64]u8 = undefined;
    var name_len: usize = 0;
    for (random) |byte| {
        name_buf[name_len] = hex[byte >> 4];
        name_buf[name_len + 1] = hex[byte & 0xf];
        name_len += 2;
    }
    name_buf[name_len] = '.';
    name_len += 1;
    @memcpy(name_buf[name_len .. name_len + kind.ext.len], kind.ext);
    name_len += kind.ext.len;
    const name = name_buf[0..name_len];

    const cwd = std.Io.Dir.cwd();
    if (current.driver == .s3) {
        try s3Put(io, allocator, name, kind.content_type, data);
    } else {
        const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ storage_path(), name });
        defer allocator.free(full);
        cwd.createDirPath(io, storage_path()) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        try cwd.writeFile(io, .{ .sub_path = full, .data = data, .flags = .{ .exclusive = true } });
    }

    return .{
        .key = try allocator.dupe(u8, name),
        .url = try std.fmt.allocPrint(allocator, "/uploads/{s}", .{name}),
        .size = data.len,
        .content_type = kind.content_type,
        .width = dimensions.width,
        .height = dimensions.height,
    };
}

/// Serves `GET /uploads/<name>` from the storage directory, or null when the
/// path is not an upload or the file does not exist. Rejects `..` segments.
pub fn readPublic(io: std.Io, allocator: std.mem.Allocator, target: []const u8) !?[]u8 {
    const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    const path = target[0..path_end];
    const prefix = "/uploads/";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const name = path[prefix.len..];
    if (name.len == 0 or std.mem.indexOf(u8, name, "..") != null or std.mem.indexOfScalar(u8, name, '/') != null) return null;
    if (current.driver == .s3) return s3Get(io, allocator, name);
    const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ storage_path(), name });
    defer allocator.free(full);
    const file = std.Io.Dir.cwd().readFileAlloc(io, full, allocator, .limited(max_bytes())) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return file;
}

/// What `/uploads/<name>` answers with, for the content type header.
pub fn publicContentType(target: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    const name = target[0..end];
    if (std.mem.endsWith(u8, name, ".png")) return "image/png";
    if (std.mem.endsWith(u8, name, ".jpg")) return "image/jpeg";
    if (std.mem.endsWith(u8, name, ".gif")) return "image/gif";
    if (std.mem.endsWith(u8, name, ".webp")) return "image/webp";
    if (std.mem.endsWith(u8, name, ".pdf")) return "application/pdf";
    return "application/octet-stream";
}

/// Answers `POST /_norsa/upload`: parses the multipart body, stores the first
/// file part, and responds `{key, url, size, type}` as JSON.
pub fn respondUploadRequest(io: std.Io, allocator: std.mem.Allocator, request: *std.http.Server.Request, secure: bool) !void {
    const json_headers = [_]std.http.Header{.{ .name = "content-type", .value = "application/json; charset=utf-8" }};

    const content_type = request.head.content_type orelse "";
    const boundary = boundaryFrom(content_type) orelse {
        try security_headers.respond(allocator, request, .bad_request, "{\"ok\":false,\"error\":\"multipart/form-data expected\"}", &json_headers, secure);
        return;
    };

    // The file limit plus framing overhead bounds the whole request.
    const limit = max_bytes() + overhead_bytes;
    const payload = body.readAlloc(allocator, request, limit) catch |err| switch (err) {
        error.BodyTooLarge => {
            try security_headers.respond(allocator, request, .payload_too_large, "{\"ok\":false,\"error\":\"file too large\"}", &json_headers, secure);
            return;
        },
        else => return err,
    };
    defer allocator.free(payload);

    const parts = parseMultipart(allocator, boundary, payload) catch {
        try security_headers.respond(allocator, request, .bad_request, "{\"ok\":false,\"error\":\"invalid multipart body\"}", &json_headers, secure);
        return;
    };
    defer allocator.free(parts);

    var file_part: ?Part = null;
    for (parts) |part| {
        if (part.filename != null) {
            file_part = part;
            break;
        }
    }
    const file = file_part orelse {
        try security_headers.respond(allocator, request, .bad_request, "{\"ok\":false,\"error\":\"no file part\"}", &json_headers, secure);
        return;
    };

    const stored = save(io, allocator, file.filename orelse "file", file.content_type, file.data) catch |err| {
        const status: std.http.Status = switch (err) {
            SaveError.UnsupportedType => .unsupported_media_type,
            SaveError.FileTooLarge, SaveError.ImageTooLarge => .payload_too_large,
            SaveError.EmptyFile => .bad_request,
            else => .internal_server_error,
        };
        std.debug.print("upload: {}\n", .{err});
        try security_headers.respond(allocator, request, status, "{\"ok\":false,\"error\":\"upload refused\"}", &json_headers, secure);
        return;
    };
    defer freeStored(allocator, stored);

    const response = try std.fmt.allocPrint(allocator, "{{\"ok\":true,\"key\":\"{s}\",\"url\":\"{s}\",\"size\":{d},\"type\":\"{s}\",\"width\":{d},\"height\":{d}}}", .{
        stored.key, stored.url, stored.size, stored.content_type, stored.width, stored.height,
    });
    defer allocator.free(response);
    try security_headers.respond(allocator, request, .ok, response, &json_headers, secure);
}

test "multipart parsing finds named parts" {
    const payload = "--XyZ\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nhello\r\n--XyZ\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.png\"\r\nContent-Type: image/png\r\n\r\nPNGDATA\r\n--XyZ--\r\n";
    const parts = try parseMultipart(std.testing.allocator, "XyZ", payload);
    defer std.testing.allocator.free(parts);
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqualStrings("note", parts[0].name);
    try std.testing.expectEqualStrings("hello", parts[0].data);
    try std.testing.expectEqualStrings("a.png", parts[1].filename.?);
    try std.testing.expectEqualStrings("PNGDATA", parts[1].data);
}

test "sniffing accepts images and pdf, refuses markup" {
    try std.testing.expect(sniff("\x89PNG\r\n\x1a\nrest") != null);
    try std.testing.expect(sniff("%PDF-1.7") != null);
    try std.testing.expect(sniff("<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>") == null);
    try std.testing.expect(sniff("hello") == null);
}

// --- S3-compatible backend -------------------------------------------------
//
// Plain S3 REST calls signed with AWS Signature Version 4, so the same code
// works against AWS S3, MinIO, R2, B2 and Spaces. Only http(s) endpoints are
// used: PUT stores an object, GET reads it back for `/uploads/<name>`.

fn hexLower(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const hex = "0123456789abcdef";
    const out = try allocator.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |byte, i| {
        out[i * 2] = hex[byte >> 4];
        out[i * 2 + 1] = hex[byte & 0xf];
    }
    return out;
}

fn sha256Hex(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return hexLower(allocator, &digest);
}

fn hmac(key: []const u8, data: []const u8, out: *[32]u8) void {
    std.crypto.auth.hmac.sha2.HmacSha256.create(out, data, key);
}

/// `YYYYMMDDTHHMMSSZ` for the request timestamp.
fn amzDate(io: std.Io, buf: *[16]u8) []const u8 {
    const now = std.Io.Clock.real.now(io);
    const seconds: i128 = @intCast(@divFloor(now.toNanoseconds(), std.time.ns_per_s));
    const epoch = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(seconds, 0)) };
    const day_seconds = epoch.getDaySeconds();
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const text = std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u32, month_day.day_index) + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch unreachable;
    return text;
}

const S3Request = struct {
    method: []const u8,
    key: []const u8,
    content_type: ?[]const u8,
    payload: []const u8,
};

/// Performs one signed request and returns the response body (caller frees).
fn s3Request(io: std.Io, allocator: std.mem.Allocator, spec: S3Request) !struct { status: std.http.Status, body: []u8 } {
    const settings_value = current;
    if (settings_value.s3_endpoint.len == 0 or settings_value.s3_bucket.len == 0) return error.StorageNotConfigured;

    // endpoint -> scheme://authority (host[:port])
    const scheme_end = std.mem.indexOf(u8, settings_value.s3_endpoint, "://") orelse return error.InvalidEndpoint;
    const authority = std.mem.trimEnd(u8, settings_value.s3_endpoint[scheme_end + 3 ..], "/");
    const url = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{ std.mem.trimEnd(u8, settings_value.s3_endpoint, "/"), settings_value.s3_bucket, spec.key });
    defer allocator.free(url);
    const canonical_uri = try std.fmt.allocPrint(allocator, "/{s}/{s}", .{ settings_value.s3_bucket, spec.key });
    defer allocator.free(canonical_uri);

    var date_buf: [16]u8 = undefined;
    const stamp = amzDate(io, &date_buf); // YYYYMMDDTHHMMSSZ
    const date = stamp[0..8];

    const payload_hash = try sha256Hex(allocator, spec.payload);
    defer allocator.free(payload_hash);

    // Canonical headers, sorted by name.
    const content_type = spec.content_type orelse "application/octet-stream";
    const canonical_headers = try std.fmt.allocPrint(allocator,
        "content-type:{s}\nhost:{s}\nx-amz-content-sha256:{s}\nx-amz-date:{s}\n",
        .{ content_type, authority, payload_hash, stamp });
    defer allocator.free(canonical_headers);
    const signed_headers = "content-type;host;x-amz-content-sha256;x-amz-date";

    const canonical_request = try std.fmt.allocPrint(allocator, "{s}\n{s}\n\n{s}\n{s}\n{s}", .{
        spec.method, canonical_uri, canonical_headers, signed_headers, payload_hash,
    });
    defer allocator.free(canonical_request);
    const request_hash = try sha256Hex(allocator, canonical_request);
    defer allocator.free(request_hash);

    const scope = try std.fmt.allocPrint(allocator, "{s}/{s}/s3/aws4_request", .{ date, settings_value.s3_region });
    defer allocator.free(scope);
    const string_to_sign = try std.fmt.allocPrint(allocator, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{ stamp, scope, request_hash });
    defer allocator.free(string_to_sign);

    var secret_buf: [256]u8 = undefined;
    const prefixed = std.fmt.bufPrint(&secret_buf, "AWS4{s}", .{settings_value.s3_secret_key}) catch return error.SecretTooLong;
    var k_date: [32]u8 = undefined; hmac(prefixed, date, &k_date);
    var k_region: [32]u8 = undefined; hmac(&k_date, settings_value.s3_region, &k_region);
    var k_service: [32]u8 = undefined; hmac(&k_region, "s3", &k_service);
    var k_signing: [32]u8 = undefined; hmac(&k_service, "aws4_request", &k_signing);
    var signature: [32]u8 = undefined; hmac(&k_signing, string_to_sign, &signature);
    const signature_hex = try hexLower(allocator, &signature);
    defer allocator.free(signature_hex);

    const authorization = try std.fmt.allocPrint(allocator,
        "AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders={s}, Signature={s}",
        .{ settings_value.s3_access_key, scope, signed_headers, signature_hex });
    defer allocator.free(authorization);

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var response_body: std.Io.Writer.Allocating = .init(allocator);
    defer response_body.deinit();
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = if (std.mem.eql(u8, spec.method, "PUT")) .PUT else .GET,
        .payload = spec.payload,
        .response_writer = &response_body.writer,
        .extra_headers = &.{
            .{ .name = "x-amz-content-sha256", .value = payload_hash },
            .{ .name = "x-amz-date", .value = stamp },
            .{ .name = "authorization", .value = authorization },
            .{ .name = "content-type", .value = content_type },
        },
    });
    const body_out = try response_body.toOwnedSlice();
    return .{ .status = result.status, .body = body_out };
}

fn s3Put(io: std.Io, allocator: std.mem.Allocator, key: []const u8, content_type: []const u8, data: []const u8) !void {
    const result = try s3Request(io, allocator, .{ .method = "PUT", .key = key, .content_type = content_type, .payload = data });
    defer allocator.free(result.body);
    if (@intFromEnum(result.status) < 200 or @intFromEnum(result.status) >= 300) {
        std.debug.print("s3 put {s}: {d} {s}\\n", .{ key, @intFromEnum(result.status), result.body });
        return error.StorageWriteFailed;
    }
}

fn s3Get(io: std.Io, allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
    const result = try s3Request(io, allocator, .{ .method = "GET", .key = key, .content_type = null, .payload = "" });
    if (@intFromEnum(result.status) == 404) {
        allocator.free(result.body);
        return null;
    }
    if (@intFromEnum(result.status) < 200 or @intFromEnum(result.status) >= 300) {
        std.debug.print("s3 get {s}: {d} {s}\\n", .{ key, @intFromEnum(result.status), result.body });
        allocator.free(result.body);
        return error.StorageReadFailed;
    }
    return result.body;
}

test "image sizes are read from headers" {
    var png: [24]u8 = @splat(0);
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    png[18] = 0;
    png[19] = 2;
    png[22] = 0;
    png[23] = 3;
    const png_size = imageSize(&png).?;
    try std.testing.expectEqual(@as(u32, 2), png_size.width);
    try std.testing.expectEqual(@as(u32, 3), png_size.height);

    const gif = "GIF89a" ++ [_]u8{ 7, 0, 9, 0 };
    try std.testing.expectEqual(@as(u32, 7), imageSize(gif).?.width);
    try std.testing.expectEqual(@as(u32, 9), imageSize(gif).?.height);

    try std.testing.expect(imageSize("plain text") == null);
}

test "sigv4 date formatting" {
    var buf: [16]u8 = undefined;
    const stamp = amzDate(std.testing.io, &buf);
    try std.testing.expectEqual(@as(usize, 16), stamp.len);
    try std.testing.expect(stamp[8] == 'T' and stamp[15] == 'Z');
}
