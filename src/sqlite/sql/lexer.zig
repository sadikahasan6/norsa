//! SQL lexer: bytes -> tokens.
//!
//! Single-pass scanner for the parser: strings, quoted identifiers, numbers,
//! bind parameters, operators, comments. Token texts borrow the input; the
//! caller frees the token slice. Fails closed (bad bytes, unterminated
//! strings/comments); overlong input fails `SqlTooBig` before allocating.

const std = @import("std");
const Token = @import("token.zig").Token;
const Tag = @import("token.zig").Tag;
const limits = @import("limits.zig");

/// Lexer failure modes; all fail closed with no partial output.
pub const Error = error{ InvalidCharacter, UnterminatedString, UnterminatedComment, SqlTooBig };

fn isWordStart(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_' or byte >= 0x80;
}
fn isWordPart(byte: u8) bool {
    return isWordStart(byte) or std.ascii.isDigit(byte) or byte == '$';
}

/// Scan `sql` into a heap-owned token slice ending in `.eof`.
/// Caller owns the returned slice (`allocator.free`) while token texts borrow `sql`.
/// Fails closed with `Error` on bad bytes, unterminated strings, or comments.
/// Inputs longer than `limits.max_sql_length` fail fast with `SqlTooBig`
/// before any token is allocated.
pub fn tokenize(allocator: std.mem.Allocator, sql: []const u8) ![]Token {
    return tokenizeLimited(allocator, sql, limits.max_sql_length);
}

/// Scan with an explicit byte budget (same semantics as `tokenize`).
/// Exposed so tests can prove the limit mechanism without allocating a
/// gigabyte; production callers use `tokenize`.
pub fn tokenizeLimited(allocator: std.mem.Allocator, sql: []const u8, max_bytes: usize) ![]Token {
    if (sql.len > max_bytes) return Error.SqlTooBig;
    var tokens = std.ArrayList(Token).empty;
    errdefer tokens.deinit(allocator);
    var i: usize = 0;
    // Skip a UTF-8 BOM so documents saved by Windows tools tokenize cleanly.
    if (sql.len >= 3 and sql[0] == 0xEF and sql[1] == 0xBB and sql[2] == 0xBF) i = 3;
    while (i < sql.len) {
        const start = i;
        switch (sql[i]) {
            ' ', '\t', '\r', '\n' => i += 1,
            '-' => if (i + 1 < sql.len and sql[i + 1] == '-') {
                i += 2;
                while (i < sql.len and sql[i] != '\n') i += 1;
            } else if (i + 1 < sql.len and sql[i + 1] == '>') {
                // JSON path arrow; `->>` is the unquoted form.
                if (i + 2 < sql.len and sql[i + 2] == '>') {
                    try tokens.append(allocator, .{ .tag = .jsonArrowText, .text = sql[i .. i + 3], .position = i });
                    i += 3;
                } else {
                    try tokens.append(allocator, .{ .tag = .jsonArrow, .text = sql[i .. i + 2], .position = i });
                    i += 2;
                }
            } else {
                try tokens.append(allocator, .{ .tag = .minus, .text = sql[i .. i + 1], .position = i });
                i += 1;
            },
            '/' => if (i + 1 < sql.len and sql[i + 1] == '*') {
                i += 2;
                while (i + 1 < sql.len and !(sql[i] == '*' and sql[i + 1] == '/')) i += 1;
                if (i + 1 >= sql.len) return Error.UnterminatedComment;
                i += 2;
            } else {
                try tokens.append(allocator, .{ .tag = .slash, .text = sql[i .. i + 1], .position = i });
                i += 1;
            },
            '\'', '"', '`' => {
                const quote = sql[i];
                i += 1;
                const content = i;
                while (i < sql.len) : (i += 1) {
                    if (sql[i] == quote) {
                        if (i + 1 < sql.len and sql[i + 1] == quote) {
                            i += 1;
                            continue;
                        }
                        try tokens.append(allocator, .{ .tag = if (quote == '\'') .string else .word, .text = sql[content..i], .position = start, .quoted = quote != '\'' });
                        i += 1;
                        break;
                    }
                } else return Error.UnterminatedString;
            },
            '[' => {
                // MSSQL-style bracket identifier: `[name]` (no escape for `]`).
                i += 1;
                const content = i;
                while (i < sql.len and sql[i] != ']') i += 1;
                if (i >= sql.len) return Error.UnterminatedString;
                try tokens.append(allocator, .{ .tag = .word, .text = sql[content..i], .position = start, .quoted = true });
                i += 1;
            },
            '0'...'9' => {
                if (sql[i] == '0' and i + 1 < sql.len and (sql[i + 1] == 'x' or sql[i + 1] == 'X')) {
                    i += 2;
                    const hexStart = i;
                    while (i < sql.len and std.ascii.isHex(sql[i])) i += 1;
                    if (i == hexStart) return Error.InvalidCharacter;
                    try tokens.append(allocator, .{ .tag = .number, .text = sql[start..i], .position = start });
                } else {
                    i += 1;
                    while (i < sql.len and std.ascii.isDigit(sql[i])) i += 1;
                    if (i < sql.len and sql[i] == '.') i += 1;
                    while (i < sql.len and std.ascii.isDigit(sql[i])) i += 1;
                    if (i < sql.len and (sql[i] == 'e' or sql[i] == 'E')) {
                        var cursor = i + 1;
                        if (cursor < sql.len and (sql[cursor] == '+' or sql[cursor] == '-')) cursor += 1;
                        var expDigits: usize = 0;
                        while (cursor < sql.len and std.ascii.isDigit(sql[cursor])) : (cursor += 1) expDigits += 1;
                        if (expDigits != 0) i = cursor;
                    }
                    try tokens.append(allocator, .{ .tag = .number, .text = sql[start..i], .position = start });
                }
            },
            '.' => {
                if (i + 1 < sql.len and std.ascii.isDigit(sql[i + 1])) {
                    i += 1;
                    while (i < sql.len and std.ascii.isDigit(sql[i])) i += 1;
                    if (i < sql.len and (sql[i] == 'e' or sql[i] == 'E')) {
                        var cursor = i + 1;
                        if (cursor < sql.len and (sql[cursor] == '+' or sql[cursor] == '-')) cursor += 1;
                        var expDigits: usize = 0;
                        while (cursor < sql.len and std.ascii.isDigit(sql[cursor])) : (cursor += 1) expDigits += 1;
                        if (expDigits != 0) i = cursor;
                    }
                    try tokens.append(allocator, .{ .tag = .number, .text = sql[start..i], .position = start });
                } else {
                    try tokens.append(allocator, .{ .tag = .dot, .text = sql[i .. i + 1], .position = i });
                    i += 1;
                }
            },
            '?' => {
                i += 1;
                while (i < sql.len and std.ascii.isDigit(sql[i])) i += 1;
                try tokens.append(allocator, .{ .tag = .parameter, .text = sql[start..i], .position = start });
            },
            ':', '@', '$' => {
                i += 1;
                while (i < sql.len and isWordPart(sql[i])) i += 1;
                try tokens.append(allocator, .{ .tag = .parameter, .text = sql[start..i], .position = start });
            },
            '(' => {
                try tokens.append(allocator, .{ .tag = .lparen, .text = sql[i .. i + 1], .position = i });
                i += 1;
            },
            ')' => {
                try tokens.append(allocator, .{ .tag = .rparen, .text = sql[i .. i + 1], .position = i });
                i += 1;
            },
            ',' => {
                try tokens.append(allocator, .{ .tag = .comma, .text = sql[i .. i + 1], .position = i });
                i += 1;
            },
            '*' => {
                try tokens.append(allocator, .{ .tag = .star, .text = sql[i .. i + 1], .position = i });
                i += 1;
            },
            '+' => {
                try tokens.append(allocator, .{ .tag = .plus, .text = sql[i .. i + 1], .position = i });
                i += 1;
            },
            '=' => {
                if (i + 1 < sql.len and sql[i + 1] == '=') {
                    try tokens.append(allocator, .{ .tag = .equal, .text = sql[i .. i + 2], .position = i });
                    i += 2;
                } else {
                    try tokens.append(allocator, .{ .tag = .equal, .text = sql[i .. i + 1], .position = i });
                    i += 1;
                }
            },
            '!' => {
                if (i + 1 < sql.len and sql[i + 1] == '=') {
                    try tokens.append(allocator, .{ .tag = .notEqual, .text = sql[i .. i + 2], .position = i });
                    i += 2;
                } else return Error.InvalidCharacter;
            },
            '%' => {
                try tokens.append(allocator, .{ .tag = .percent, .text = sql[i .. i + 1], .position = i });
                i += 1;
            },
            '&' => {
                try tokens.append(allocator, .{ .tag = .amp, .text = sql[i .. i + 1], .position = i });
                i += 1;
            },
            '|' => {
                if (i + 1 < sql.len and sql[i + 1] == '|') {
                    try tokens.append(allocator, .{ .tag = .concat, .text = sql[i .. i + 2], .position = i });
                    i += 2;
                } else {
                    try tokens.append(allocator, .{ .tag = .pipe, .text = sql[i .. i + 1], .position = i });
                    i += 1;
                }
            },
            '~' => {
                try tokens.append(allocator, .{ .tag = .tilde, .text = sql[i .. i + 1], .position = i });
                i += 1;
            },
            '<' => {
                i += 1;
                const tag: Tag = if (i < sql.len and sql[i] == '=') blk: {
                    i += 1;
                    break :blk .lessEqual;
                } else if (i < sql.len and sql[i] == '>') blk: {
                    i += 1;
                    break :blk .notEqual;
                } else if (i < sql.len and sql[i] == '<') blk: {
                    i += 1;
                    break :blk .lshift;
                } else .less;
                try tokens.append(allocator, .{ .tag = tag, .text = sql[start..i], .position = start });
            },
            '>' => {
                i += 1;
                const tag: Tag = if (i < sql.len and sql[i] == '=') blk: {
                    i += 1;
                    break :blk .greaterEqual;
                } else if (i < sql.len and sql[i] == '>') blk: {
                    i += 1;
                    break :blk .rshift;
                } else .greater;
                try tokens.append(allocator, .{ .tag = tag, .text = sql[start..i], .position = start });
            },
            ';' => {
                try tokens.append(allocator, .{ .tag = .semicolon, .text = sql[i .. i + 1], .position = i });
                i += 1;
            },
            else => if (isWordStart(sql[i])) {
                i += 1;
                while (i < sql.len and isWordPart(sql[i])) i += 1;
                try tokens.append(allocator, .{ .tag = .word, .text = sql[start..i], .position = start });
            } else return Error.InvalidCharacter,
        }
    }
    try tokens.append(allocator, .{ .tag = .eof, .text = sql[sql.len..], .position = sql.len });
    return tokens.toOwnedSlice(allocator);
}
