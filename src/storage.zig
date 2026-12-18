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

var storage_path: []const u8 = default_path;
var max_bytes: usize = default_max_bytes;
var configured: bool = false;

pub fn configure(path: []const u8, limit: usize) void {
    storage_path = path;
    max_bytes = limit;
    configured = true;
}

pub fn settings() struct { path: []const u8, max_bytes: usize } {
    return .{ .path = storage_path, .max_bytes = max_bytes };
}

pub const Stored = struct {
    key: []u8,
    url: []u8,
    size: usize,
    content_type: []const u8,
};

pub fn freeStored(allocator: std.mem.Allocator, stored: Stored) void {
    allocator.free(stored.key);
    allocator.free(stored.url);
}

pub const SaveError = error{
    UnsupportedType,
    EmptyFile,
    FileTooLarge,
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
    if (data.len > max_bytes) return SaveError.FileTooLarge;
    const kind = sniff(data) orelse return SaveError.UnsupportedType;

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
    cwd.createDirPath(io, storage_path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ storage_path, name });
    defer allocator.free(full);
    try cwd.writeFile(io, .{ .sub_path = full, .data = data, .flags = .{ .exclusive = true } });

    return .{
        .key = try allocator.dupe(u8, name),
        .url = try std.fmt.allocPrint(allocator, "/uploads/{s}", .{name}),
        .size = data.len,
        .content_type = kind.content_type,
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
    const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ storage_path, name });
    defer allocator.free(full);
    const file = std.Io.Dir.cwd().readFileAlloc(io, full, allocator, .limited(max_bytes)) catch |err| switch (err) {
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
    const limit = max_bytes + overhead_bytes;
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
            SaveError.FileTooLarge => .payload_too_large,
            SaveError.EmptyFile => .bad_request,
            else => .internal_server_error,
        };
        std.debug.print("upload: {}\n", .{err});
        try security_headers.respond(allocator, request, status, "{\"ok\":false,\"error\":\"upload refused\"}", &json_headers, secure);
        return;
    };
    defer freeStored(allocator, stored);

    const response = try std.fmt.allocPrint(allocator, "{{\"ok\":true,\"key\":\"{s}\",\"url\":\"{s}\",\"size\":{d},\"type\":\"{s}\"}}", .{
        stored.key, stored.url, stored.size, stored.content_type,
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
