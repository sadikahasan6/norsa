//! `<norsa:script>` extraction and transpilation to JavaScript.
//!
//! A Norsa script is plain JavaScript plus two declarations:
//!   * `fn name(args) { ... }` → `function name(args) { ... }`
//!   * `const name = ...`      → `let name = ...`
//!
//! `const` is relaxed to `let` because Norsa script variables are reactive
//! state: event handlers such as `onclick={increment}` must be able to
//! reassign them so the bound markup can update.
//!
//! Everything else is plain JavaScript: string, template and regex literals
//! are copied verbatim, so quotes inside `/"/g` cannot be mistaken for the
//! start of a string.

const std = @import("std");

const opening_tag = "<norsa:script>";
const closing_tag = "</norsa:script>";

/// The server-data block tags. Their declarations are executed by the router
/// (see data.zig) and seeded into the document, so extraction removes them
/// from the markup exactly like script blocks.
pub const data_opening_tag = "<norsa:data>";
pub const data_closing_tag = "</norsa:data>";
pub const api_opening_tag = "<norsa:api>";
pub const api_closing_tag = "</norsa:api>";

pub const Extracted = struct {
    /// Template with every `<norsa:script>` block removed.
    source: []u8,
    /// Concatenated, transpiled JavaScript (empty when there is no script).
    script: []u8,
    /// Where each block came from, in source order: enough to point a browser
    /// error back at the file, the line and the original text. The array is
    /// owned by the caller; the `content` slices alias the source passed in.
    blocks: []Block,
};

/// One `<norsa:script>` block's origin.
pub const Block = struct {
    /// 1-based line in the original source that holds the opening tag. The
    /// content starts on that same line, so content line `n` is source line
    /// `line + n - 1`.
    line: usize,
    /// Offset of this block's transpiled chunk inside `Extracted.script`.
    offset: usize,
    /// Length of that transpiled chunk. Transpilation never changes the line
    /// count, so this matches `content`'s line count.
    len: usize,
    /// The block's original, untranspiled content (between the tags): a slice
    /// of the source `extractAlloc` received, not owned by the block.
    content: []const u8,
};

/// Removes every `<norsa:script>` block from `source` and returns the
/// transpiled JavaScript they contained.
pub fn extractAlloc(allocator: std.mem.Allocator, source: []const u8) !Extracted {
    var body = try allocator.dupe(u8, source);
    errdefer allocator.free(body);

    var script: std.ArrayList(u8) = .empty;
    errdefer script.deinit(allocator);

    var blocks: std.ArrayList(Block) = .empty;
    errdefer blocks.deinit(allocator);

    // Bytes dropped from `body` so far: they translate an index in the
    // shrinking copy back to the same position in the untouched `source`.
    var removed: usize = 0;

    while (std.mem.indexOf(u8, body, opening_tag)) |start| {
        const content_start = start + opening_tag.len;
        const close_relative = std.mem.indexOf(u8, body[content_start..], closing_tag) orelse return error.UnclosedNorsaScript;
        const content_end = content_start + close_relative;
        const close_end = content_end + closing_tag.len;

        const chunk = try transpileAlloc(allocator, body[content_start..content_end]);
        defer allocator.free(chunk);

        try blocks.append(allocator, .{
            .line = std.mem.count(u8, source[0 .. start + removed], "\n") + 1,
            .offset = script.items.len,
            .len = chunk.len,
            .content = source[content_start + removed .. content_end + removed],
        });
        try script.appendSlice(allocator, chunk);
        try script.append(allocator, '\n');

        const next = try std.fmt.allocPrint(allocator, "{s}{s}", .{ body[0..start], body[close_end..] });
        removed += close_end - start;
        allocator.free(body);
        body = next;
    }

    // Data blocks are neither markup nor script: stripped after the scripts
    // so a `<norsa:data>` written inside a script string is already gone with
    // its block, and block origins above keep their real source lines.
    const stripped = try stripDataBlocksAlloc(allocator, body);
    allocator.free(body);
    body = stripped;

    // API blocks are endpoint declarations for `src/api/**` files (see
    // api.zig), never page content: inert in markup, stripped like data.
    const stripped_api = try stripApiBlocksAlloc(allocator, body);
    allocator.free(body);
    body = stripped_api;

    return .{
        .source = body,
        .script = try script.toOwnedSlice(allocator),
        .blocks = try blocks.toOwnedSlice(allocator),
    };
}

/// Removes every `<norsa:data>` block from `source`, returning the remainder
/// as an owned slice.
pub fn stripDataBlocksAlloc(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    var body = try allocator.dupe(u8, source);
    errdefer allocator.free(body);
    while (std.mem.indexOf(u8, body, data_opening_tag)) |start| {
        const content_start = start + data_opening_tag.len;
        const close_relative = std.mem.indexOf(u8, body[content_start..], data_closing_tag) orelse return error.UnclosedNorsaData;
        const close_end = content_start + close_relative + data_closing_tag.len;
        const next = try std.fmt.allocPrint(allocator, "{s}{s}", .{ body[0..start], body[close_end..] });
        allocator.free(body);
        body = next;
    }
    return body;
}

/// Removes every `<norsa:api>` block from `source`, returning the remainder
/// as an owned slice.
pub fn stripApiBlocksAlloc(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    var body = try allocator.dupe(u8, source);
    errdefer allocator.free(body);
    while (std.mem.indexOf(u8, body, api_opening_tag)) |start| {
        const content_start = start + api_opening_tag.len;
        const close_relative = std.mem.indexOf(u8, body[content_start..], api_closing_tag) orelse return error.UnclosedNorsaApi;
        const close_end = content_start + close_relative + api_closing_tag.len;
        const next = try std.fmt.allocPrint(allocator, "{s}{s}", .{ body[0..start], body[close_end..] });
        allocator.free(body);
        body = next;
    }
    return body;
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
                // A regex literal is copied verbatim. Without this, a quote
                // inside `/'/g` would open a string and swallow every `fn`
                // declaration after it.
                if (c == '/' and regexCanStart(source, i)) {
                    if (try copyRegexAlloc(&out, allocator, source, i)) |next| {
                        i = next;
                        continue;
                    }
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

/// A redirect the server can answer itself, before any markup is sent.
pub const Redirect = struct {
    /// Target exactly as written in the call.
    location: []u8,
};

/// Finds a `redirect("…")` or `goto("…")` the renderer can answer itself.
///
/// The call has to sit at the top level of a `<norsa:script>` block, outside
/// every function, block and object, and its target has to be one string
/// literal. Those are the calls that always run when the page loads, so the
/// server can answer a 302 instead of sending a document the browser is about
/// to leave — which is what a flash of the old page is.
///
/// The one guard the renderer can evaluate is the page's own status, because
/// it already resolved it: `if (page.status === 401) goto("/auth")` in an error
/// page is answered with a 302 when the status really is 401 and ignored
/// otherwise. `page_status` is that resolved status.
///
/// Every other guard, computed target and `onMount` call site is skipped on
/// purpose: only the browser can know whether it runs (and with which target),
/// so it keeps navigating from the client. A delay argument
/// (`goto("/done", 2000)` or `redirect("/done", { delay: 2000 })`) is skipped
/// the same way: waiting is what keeps the page on screen, so the server must
/// render it.
pub fn redirectAlloc(
    allocator: std.mem.Allocator,
    source: []const u8,
    page_status: ?std.http.Status,
) !?Redirect {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, opening_tag)) |start| {
        const content_start = start + opening_tag.len;
        const close = std.mem.indexOfPos(u8, source, content_start, closing_tag) orelse break;
        if (try blockRedirectAlloc(allocator, source[content_start..close], page_status)) |redirect| return redirect;
        cursor = close + closing_tag.len;
    }
    return null;
}

/// The top-level redirect of one script block, or null.
fn blockRedirectAlloc(
    allocator: std.mem.Allocator,
    block: []const u8,
    page_status: ?std.http.Status,
) !?Redirect {
    // `statement_start` is true wherever a new statement may begin: at the top
    // of the block, after a `;` and after a `}` that closed a top-level block.
    var statement_start = true;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < block.len) {
        const c = block[i];
        switch (c) {
            ' ', '\t', '\r', '\n' => i += 1,
            '/' => {
                if (i + 1 < block.len and block[i + 1] == '/') {
                    while (i < block.len and block[i] != '\n') i += 1;
                    continue;
                }
                if (i + 1 < block.len and block[i + 1] == '*') {
                    i += 2;
                    while (i + 1 < block.len and !(block[i] == '*' and block[i + 1] == '/')) i += 1;
                    i = @min(i + 2, block.len);
                    continue;
                }
                statement_start = false;
                i += 1;
            },
            '\'', '"', '`' => {
                i = skipString(block, i) orelse return null;
                statement_start = false;
            },
            '(', '[' => {
                depth += 1;
                statement_start = false;
                i += 1;
            },
            '{' => {
                depth += 1;
                statement_start = false;
                i += 1;
            },
            ')', ']' => {
                if (depth > 0) depth -= 1;
                statement_start = false;
                i += 1;
            },
            '}' => {
                if (depth > 0) depth -= 1;
                statement_start = depth == 0;
                i += 1;
            },
            ';' => {
                if (depth == 0) statement_start = true;
                i += 1;
            },
            else => {
                if (depth == 0 and statement_start and isIdentStart(c)) {
                    var name_end = i + 1;
                    while (name_end < block.len and isIdentChar(block[name_end])) name_end += 1;
                    const name = block[i..name_end];
                    if (std.mem.eql(u8, name, "redirect") or std.mem.eql(u8, name, "goto")) {
                        if (try literalCallAlloc(allocator, block, name_end)) |redirect| return redirect;
                    } else if (std.mem.eql(u8, name, "if")) {
                        // `if (page.status === 401) goto("/auth")`: the status
                        // the renderer resolved is the one guard it can check.
                        if (try statusGuardRedirectAlloc(allocator, block, name_end, page_status)) |redirect| return redirect;
                    }
                    i = name_end;
                    statement_start = false;
                } else {
                    statement_start = false;
                    i += 1;
                }
            },
        }
    }
    return null;
}

/// The redirect inside a top-level `if` whose condition only reads
/// `page.status`, or null when that condition cannot be evaluated or is false.
///
/// A false branch returns null and is left to the normal scan, which never
/// treats a conditional body as top level; a true one is scanned as if its
/// statements stood on their own.
fn statusGuardRedirectAlloc(
    allocator: std.mem.Allocator,
    source: []const u8,
    from: usize,
    page_status: ?std.http.Status,
) anyerror!?Redirect {
    const status = page_status orelse return null;
    var i = from;
    while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
    if (i >= source.len or source[i] != '(') return null;
    const close = matchingDelimiter(source, i, '(', ')') orelse return null;
    const matches = statusCondition(source[i + 1 .. close], @backingInt(status)) orelse return null;
    if (!matches) return null;

    i = close + 1;
    while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
    if (i < source.len and source[i] == '{') {
        const body_end = matchingDelimiter(source, i, '{', '}') orelse return null;
        return blockRedirectAlloc(allocator, source[i + 1 .. body_end], page_status);
    }
    // A single statement body, followed by whatever comes after the `if`: those
    // statements run either way, so they belong to the same slice.
    return blockRedirectAlloc(allocator, source[i..], page_status);
}

/// `page.status <op> <number>` evaluated against `code`; null for any other
/// expression, because nothing else is known before the page runs.
fn statusCondition(condition: []const u8, code: u16) ?bool {
    const text = std.mem.trim(u8, condition, " \t\r\n");
    const subject = "page.status";
    if (!std.mem.startsWith(u8, text, subject)) return null;
    var rest = std.mem.trim(u8, text[subject.len..], " \t\r\n");

    const operators = [_][]const u8{ "===", "!==", "==", "!=", ">=", "<=", ">", "<" };
    var operator: ?[]const u8 = null;
    for (operators) |candidate| {
        if (std.mem.startsWith(u8, rest, candidate)) {
            operator = candidate;
            break;
        }
    }
    const op = operator orelse return null;
    rest = std.mem.trim(u8, rest[op.len..], " \t\r\n");
    const expected = std.fmt.parseInt(u16, rest, 10) catch return null;

    if (std.mem.eql(u8, op, "===") or std.mem.eql(u8, op, "==")) return code == expected;
    if (std.mem.eql(u8, op, "!==") or std.mem.eql(u8, op, "!=")) return code != expected;
    if (std.mem.eql(u8, op, ">=")) return code >= expected;
    if (std.mem.eql(u8, op, "<=")) return code <= expected;
    if (std.mem.eql(u8, op, ">")) return code > expected;
    return code < expected;
}

/// Index of the `close` matching the `open` at `at`, skipping strings.
fn matchingDelimiter(source: []const u8, at: usize, open: u8, close: u8) ?usize {
    var depth: usize = 0;
    var i = at;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        if (c == '\'' or c == '"' or c == '`') {
            i = (skipString(source, i) orelse return null) - 1;
            continue;
        }
        if (c == open) {
            depth += 1;
        } else if (c == close) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

/// Index just past the string literal starting at `start`, or null when it is
/// never closed. Template literals are skipped whole: `{` inside one is text,
/// not a block.
fn skipString(source: []const u8, start: usize) ?usize {
    const quote = source[start];
    var i = start + 1;
    while (i < source.len) : (i += 1) {
        if (source[i] == '\\' and i + 1 < source.len) {
            i += 1;
            continue;
        }
        if (source[i] == quote) return i + 1;
    }
    return null;
}

/// The target of `name("…")` / `name('…')` starting right after `name`, or
/// null when the call is missing or its argument is not one plain literal.
fn literalCallAlloc(allocator: std.mem.Allocator, source: []const u8, from: usize) !?Redirect {
    var i = from;
    while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
    if (i >= source.len or source[i] != '(') return null;
    i += 1;
    while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
    if (i >= source.len or (source[i] != '"' and source[i] != '\'')) return null;
    const quote = source[i];
    const value_start = i + 1;
    var end = value_start;
    while (end < source.len and source[end] != quote) {
        // An escape or a line break means a computed value in disguise: leave
        // it to the browser instead of guessing.
        if (source[end] == '\\' or source[end] == '\n' or source[end] == '\r') return null;
        end += 1;
    }
    if (end >= source.len or end == value_start) return null;
    i = end + 1;
    while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
    if (i >= source.len or source[i] != ')') return null;
    return .{ .location = try allocator.dupe(u8, source[value_start..end]) };
}

test "a top-level redirect or goto is found, a guarded or mounted one is not" {
    const allocator = std.testing.allocator;

    const direct = (try redirectAlloc(allocator, "<norsa:script>\n  goto('/a');\n</norsa:script>", .ok)).?;
    defer allocator.free(direct.location);
    try std.testing.expectEqualStrings("/a", direct.location);

    const redirect_call = (try redirectAlloc(allocator, "<norsa:script>redirect(\"/b\");</norsa:script>", .ok)).?;
    defer allocator.free(redirect_call.location);
    try std.testing.expectEqualStrings("/b", redirect_call.location);

    const skipped = [_][]const u8{
        // inside a function and inside onMount: browser only
        "<norsa:script>fn go() { goto('/x'); }</norsa:script>",
        "<norsa:script>onMount(() => { goto('/x'); });</norsa:script>",
        // nested in a conditional block: the server cannot know if it runs
        "<norsa:script>if (!norsa.signedIn) { goto('/x'); }</norsa:script>",
        // inside a string or a comment
        "<norsa:script>const text = \"goto('/x')\";</norsa:script>",
        "<norsa:script>// goto('/x');</norsa:script>",
        // a method call or an assignment, not a redirect statement
        "<norsa:script>router.goto('/x');</norsa:script>",
        "<norsa:script>const to = goto('/x');</norsa:script>",
        // a computed target is only known in the browser
        "<norsa:script>goto(target);</norsa:script>",
        "<norsa:script>goto('/a' + '/b');</norsa:script>",
        // a delay means the page has to stay on screen first
        "<norsa:script>goto('/x', 2000);</norsa:script>",
        "<norsa:script>redirect('/x', { delay: 2000 });</norsa:script>",
    };
    for (skipped) |source| {
        try std.testing.expect((try redirectAlloc(allocator, source, .ok)) == null);
    }
}

test "a page.status guard is answered only for the status the server resolved" {
    const allocator = std.testing.allocator;
    const unguarded =
        \\<norsa:script>
        \\    // 401: the server refused this page for the current session.
        \\    if (page.status === 401) goto("/auth");
        \\</norsa:script>
    ;

    const denied = (try redirectAlloc(allocator, unguarded, .unauthorized)).?;
    defer allocator.free(denied.location);
    try std.testing.expectEqualStrings("/auth", denied.location);

    // the same page answered 404 must stay a 404 page
    try std.testing.expect((try redirectAlloc(allocator, unguarded, .not_found)) == null);
    // no status resolved at all: nothing can be decided
    try std.testing.expect((try redirectAlloc(allocator, unguarded, null)) == null);

    const braced = (try redirectAlloc(allocator, "<norsa:script>\nif (page.status == 401) {\n  goto('/auth');\n}\n</norsa:script>", .unauthorized)).?;
    defer allocator.free(braced.location);
    try std.testing.expectEqualStrings("/auth", braced.location);

    const at_least = (try redirectAlloc(allocator, "<norsa:script>if (page.status >= 400) redirect('/help');</norsa:script>", .not_found)).?;
    defer allocator.free(at_least.location);
    try std.testing.expectEqualStrings("/help", at_least.location);

    // a guard the server cannot evaluate stays in the browser
    try std.testing.expect((try redirectAlloc(allocator, "<norsa:script>if (!norsa.signedIn) goto('/auth');</norsa:script>", .unauthorized)) == null);

    // the statements after a true branch's body still count
    const after = (try redirectAlloc(allocator, "<norsa:script>\nif (page.status === 401) showBanner();\ngoto('/home');\n</norsa:script>", .unauthorized)).?;
    defer allocator.free(after.location);
    try std.testing.expectEqualStrings("/home", after.location);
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

/// True when a `/` at `at` starts a regex literal rather than division.
fn regexCanStart(source: []const u8, at: usize) bool {
    if (at == 0) return true;
    var end = at;
    while (end > 0 and std.ascii.isWhitespace(source[end - 1])) end -= 1;
    if (end == 0) return true;

    const previous = source[end - 1];
    if ((previous == '+' or previous == '-') and end >= 2 and source[end - 2] == previous) return false;
    if (std.mem.indexOfScalar(u8, "=(,:!?;{[+-*%&|^~", previous) != null) return true;

    var start = end;
    while (start > 0 and isIdentChar(source[start - 1])) start -= 1;
    const word = source[start..end];
    const keywords = [_][]const u8{
        "return", "typeof", "case", "delete", "void",  "instanceof",
        "in",     "of",     "new",  "yield",  "await", "else",
        "do",
    };
    for (keywords) |keyword| if (std.mem.eql(u8, word, keyword)) return true;
    return false;
}

/// Copies a regex literal starting at `at` and returns the index after it.
/// Returns null when it is not a complete literal on this line, so the caller
/// can fall back to treating the slash as an operator.
fn copyRegexAlloc(out: *std.ArrayList(u8), allocator: std.mem.Allocator, source: []const u8, at: usize) !?usize {
    try out.append(allocator, '/');
    var i = at + 1;
    var in_class = false;
    while (i < source.len) {
        const c = source[i];
        if (c == '\n' or c == '\r') return null;
        if (c == '\\') {
            if (i + 1 >= source.len) return null;
            try out.appendSlice(allocator, source[i .. i + 2]);
            i += 2;
            continue;
        }
        if (c == '[' and !in_class) in_class = true;
        if (c == ']' and in_class) in_class = false;
        try out.append(allocator, c);
        i += 1;
        if (c == '/' and !in_class) {
            while (i < source.len and isIdentChar(source[i])) {
                try out.append(allocator, source[i]);
                i += 1;
            }
            return i;
        }
    }
    return null;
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

test "extraction records the origin of every script block" {
    const source =
        \\<norsa:script>
        \\fn one() {}
        \\</norsa:script>
        \\<p>hi</p>
        \\
        \\<norsa:script>
        \\const two = 1;
        \\</norsa:script>
    ;
    const extracted = try extractAlloc(std.testing.allocator, source);
    defer std.testing.allocator.free(extracted.source);
    defer std.testing.allocator.free(extracted.script);
    defer std.testing.allocator.free(extracted.blocks);

    try std.testing.expectEqual(@as(usize, 2), extracted.blocks.len);

    // The first block sits on line 1; its content starts right after the tag
    // and the alias points into the original source, not the shrinking copy.
    const first = extracted.blocks[0];
    try std.testing.expectEqual(@as(usize, 1), first.line);
    try std.testing.expectEqual(@as(usize, 0), first.offset);
    try std.testing.expectEqualStrings("\nfn one() {}\n", first.content);
    try std.testing.expect(@intFromPtr(first.content.ptr) >= @intFromPtr(source.ptr));
    try std.testing.expect(@intFromPtr(first.content.ptr) < @intFromPtr(source.ptr) + source.len);

    // The second block keeps its real line even though the first was removed
    // from the copy being scanned, and its offset lands on its own chunk.
    const second = extracted.blocks[1];
    try std.testing.expectEqual(@as(usize, 6), second.line);
    try std.testing.expectEqualStrings("\nconst two = 1;\n", second.content);
    try std.testing.expectEqualStrings(
        "\nlet two = 1;\n",
        extracted.script[second.offset .. second.offset + second.len],
    );
}

test "extraction removes data blocks without touching scripts" {
    const allocator = std.testing.allocator;
    const source =
        \\<norsa:data>
        \\posts: SELECT id, title FROM posts
        \\</norsa:data>
        \\<norsa:script>
        \\const x = "<norsa:data>not a block</norsa:data>";
        \\</norsa:script>
        \\<p>{x}</p>
    ;
    const extracted = try extractAlloc(allocator, source);
    defer allocator.free(extracted.source);
    defer allocator.free(extracted.script);
    defer allocator.free(extracted.blocks);

    try std.testing.expect(std.mem.indexOf(u8, extracted.source, "norsa:data") == null);
    try std.testing.expect(std.mem.indexOf(u8, extracted.source, "<p>{x}</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, extracted.script, "not a block") != null);

    try std.testing.expectError(error.UnclosedNorsaData, extractAlloc(allocator, "<norsa:data>\nposts: SELECT 1"));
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

test "regex literals with quotes do not swallow later declarations" {
    const source =
        \\fn escape(value) {
        \\  return value.replace(/"/g, "&quot;").replace(/'/g, "&#39;");
        \\}
        \\fn lookup() { return 1; }
    ;
    const out = try transpileAlloc(std.testing.allocator, source);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(
        \\function escape(value) {
        \\  return value.replace(/"/g, "&quot;").replace(/'/g, "&#39;");
        \\}
        \\function lookup() { return 1; }
    ,
        out,
    );
}
