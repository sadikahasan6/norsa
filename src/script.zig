//! `<norsa:script>` extraction and transpilation to JavaScript.
//!
//! A Norsa script is plain JavaScript plus two declarations:
//!   * `fn name(args) { ... }` → `function name(args) { ... }`
//!   * `const name = ...`      → `let name = ...`
//!
//! `const` is relaxed to `let` because Norsa script variables are reactive
//! state: event handlers such as `onclick={increment}` must be able to
//! reassign them so the bound markup can update.

const std = @import("std");

const opening_tag = "<norsa:script>";
const closing_tag = "</norsa:script>";

pub const Extracted = struct {
    /// Template with every `<norsa:script>` block removed.
    source: []u8,
    /// Concatenated, transpiled JavaScript (empty when there is no script).
    script: []u8,
};

/// Removes every `<norsa:script>` block from `source` and returns the
/// transpiled JavaScript they contained.
pub fn extractAlloc(allocator: std.mem.Allocator, source: []const u8) !Extracted {
    var body = try allocator.dupe(u8, source);
    errdefer allocator.free(body);

    var script: std.ArrayList(u8) = .empty;
    errdefer script.deinit(allocator);

    while (std.mem.indexOf(u8, body, opening_tag)) |start| {
        const content_start = start + opening_tag.len;
        const close_relative = std.mem.indexOf(u8, body[content_start..], closing_tag) orelse return error.UnclosedNorsaScript;
        const content_end = content_start + close_relative;
        const close_end = content_end + closing_tag.len;

        const chunk = try transpileAlloc(allocator, body[content_start..content_end]);
        defer allocator.free(chunk);
        try script.appendSlice(allocator, chunk);
        try script.append(allocator, '\n');

        const next = try std.fmt.allocPrint(allocator, "{s}{s}", .{ body[0..start], body[close_end..] });
        allocator.free(body);
        body = next;
    }

    return .{ .source = body, .script = try script.toOwnedSlice(allocator) };
}

/// Rewrites Norsa declarations into their JavaScript form.
pub fn transpileAlloc(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);
    var current = Frame{};

    var i: usize = 0;
    while (i < source.len) {
        const c = source[i];
        switch (current.mode) {
            .line_comment => {
                if (c == '\n') current.mode = .code;
                try out.append(allocator, c);
                i += 1;
            },
            .block_comment => {
                if (c == '*' and i + 1 < source.len and source[i + 1] == '/') {
                    try out.appendSlice(allocator, "*/");
                    i += 2;
                    current.mode = .code;
                } else {
                    try out.append(allocator, c);
                    i += 1;
                }
            },
            .single, .double, .backtick => {
                if (c == '\\' and i + 1 < source.len) {
                    try out.appendSlice(allocator, source[i .. i + 2]);
                    i += 2;
                    continue;
                }
                if (closesString(current.mode, c)) {
                    try out.append(allocator, c);
                    i += 1;
                    current = stack.pop() orelse Frame{};
                    continue;
                }
                if (current.mode == .backtick and c == '$' and i + 1 < source.len and source[i + 1] == '{') {
                    try out.appendSlice(allocator, "${");
                    i += 2;
                    try stack.append(allocator, current);
                    current = .{ .mode = .code, .interp = true };
                    continue;
                }
                try out.append(allocator, c);
                i += 1;
            },
            .code => {
                if (current.interp) {
                    if (c == '{') {
                        current.depth += 1;
                        try out.append(allocator, c);
                        i += 1;
                        continue;
                    }
                    if (c == '}') {
                        try out.append(allocator, c);
                        i += 1;
                        if (current.depth == 0) {
                            current = stack.pop() orelse Frame{};
                        } else {
                            current.depth -= 1;
                        }
                        continue;
                    }
                }
                if (c == '/' and i + 1 < source.len and source[i + 1] == '/') {
                    try out.appendSlice(allocator, "//");
                    i += 2;
                    current.mode = .line_comment;
                    continue;
                }
                if (c == '/' and i + 1 < source.len and source[i + 1] == '*') {
                    try out.appendSlice(allocator, "/*");
                    i += 2;
                    current.mode = .block_comment;
                    continue;
                }
                if (c == '\'' or c == '"' or c == '`') {
                    try out.append(allocator, c);
                    i += 1;
                    try stack.append(allocator, current);
                    current = .{ .mode = if (c == '\'') .single else if (c == '"') .double else .backtick };
                    continue;
                }
                if (isIdentStart(c)) {
                    const ident_start = i;
                    while (i < source.len and isIdentChar(source[i])) i += 1;
                    const ident = source[ident_start..i];
                    const previous = if (ident_start == 0) 0 else source[ident_start - 1];
                    const property_access = previous == '.';
                    if (!property_access and std.mem.eql(u8, ident, "fn") and isFunctionDeclaration(source, i)) {
                        try out.appendSlice(allocator, "function");
                        continue;
                    }
                    if (!property_access and std.mem.eql(u8, ident, "const") and isDeclarationAhead(source, i)) {
                        try out.appendSlice(allocator, "let");
                        continue;
                    }
                    try out.appendSlice(allocator, ident);
                    continue;
                }
                try out.append(allocator, c);
                i += 1;
            },
        }
    }

    return try out.toOwnedSlice(allocator);
}

const Mode = enum { code, single, double, backtick, line_comment, block_comment };

const Frame = struct {
    mode: Mode = .code,
    /// True while scanning the code of a `${ ... }` template interpolation.
    interp: bool = false,
    depth: u32 = 0,
};

fn closesString(mode: Mode, c: u8) bool {
    return switch (mode) {
        .single => c == '\'',
        .double => c == '"',
        .backtick => c == '`',
        else => false,
    };
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

/// True when `source[from..]` continues as `identifier (` so a preceding `fn`
/// is a function declaration rather than an ordinary identifier.
fn isFunctionDeclaration(source: []const u8, from: usize) bool {
    var i = from;
    while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
    if (i >= source.len or !isIdentStart(source[i])) return false;
    while (i < source.len and isIdentChar(source[i])) i += 1;
    while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
    return i < source.len and source[i] == '(';
}

/// True when `source[from..]` continues as a binding target (`x`, `{`, `[`)
/// so a preceding `const` starts a declaration.
fn isDeclarationAhead(source: []const u8, from: usize) bool {
    var i = from;
    while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
    if (i >= source.len) return false;
    return isIdentStart(source[i]) or source[i] == '{' or source[i] == '[';
}

test "onMount registrations and inline arrows pass through transpilation" {
    const source =
        \\fn redirect1() {
        \\    redirect ('/about/home');
        \\}
        \\
        \\onMount({redirect1});
        \\
        \\onclick={()=> redirect ('/about/home')}
    ;
    const out = try transpileAlloc(std.testing.allocator, source);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(
        \\function redirect1() {
        \\    redirect ('/about/home');
        \\}
        \\
        \\onMount({redirect1});
        \\
        \\onclick={()=> redirect ('/about/home')}
    ,
        out,
    );
}

test "fn declarations transpile while redirect and goto calls pass through" {
    const source =
        \\fn redirect2home() {
        \\    redirect ('/about/home');
        \\    // Or, goto ('/about/home'); would work the same way ;
        \\}
        \\
        \\const target = '/about/home';
    ;
    const out = try transpileAlloc(std.testing.allocator, source);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(
        \\function redirect2home() {
        \\    redirect ('/about/home');
        \\    // Or, goto ('/about/home'); would work the same way ;
        \\}
        \\
        \\let target = '/about/home';
    ,
        out,
    );
}
