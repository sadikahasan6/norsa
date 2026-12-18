//! Conservative minifiers for the production build.
//!
//! `ns build` runs every exported page through `html()`, the stylesheet
//! through `css()` and each inline script through `js()`, so a deployed site
//! ships the smallest payload that still renders exactly what `ns dev`
//! renders. The development server never minifies: a page is read, rendered
//! and served as written, which keeps the source map and the error overlay
//! honest.
//!
//! The rules are deliberately conservative. Nothing is ever rewritten:
//!
//!   * strings, template literals and regular expressions are copied verbatim;
//!   * comments are dropped, but a comment that spanned a line leaves a
//!     newline behind, so two tokens can never fuse;
//!   * whitespace collapses to a single space only where joining the
//!     neighbours cannot change the token stream (`a - -b` keeps its space);
//!   * a newline is kept whenever an automatic semicolon insertion could
//!     hinge on it — after `return`, `throw`, `break`, `continue`, `yield`,
//!     `await`, after a postfix `++`/`--`, and between two values.
//!
//! `zig build test` pins those rules down, and `bench/verify_build.sh` runs
//! the minified output through `node --check` and compares the DOM.

const std = @import("std");

/// Whitespace and comments removed; every other byte preserved.
pub fn js(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    // Last significant byte written, the one before it (for `++`/`--`), and
    // whether it was the `)` of an `if`/`for`/`while` header.
    var last: ?u8 = null;
    var last_two: [2]u8 = .{ 0, 0 };
    var last_paren_iflike = false;
    // The identifier that ended most recently, for the keyword rules.
    var word_buf: [32]u8 = undefined;
    var word_len: usize = 0;

    while (i < src.len) {
        const c = src[i];

        // --- whitespace -------------------------------------------------
        if (isSpace(c)) {
            var newline = false;
            while (i < src.len and isSpace(src[i])) : (i += 1) {
                if (src[i] == '\n') newline = true;
            }
            const next = if (i < src.len) src[i] else 0;
            const next2 = if (i + 1 < src.len) src[i + 1] else 0;
            try emitGap(&out, allocator, newline, last, word_buf[0..word_len], last_two, last_paren_iflike, next, next2, &last, &last_two);
            continue;
        }

        // --- comments ---------------------------------------------------
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const closed = std.mem.indexOfPos(u8, src, i + 2, "*/");
            const end = if (closed) |at| at + 2 else src.len;
            const had_newline = std.mem.indexOfScalar(u8, src[i..end], '\n') != null;
            i = end;
            const next = if (i < src.len) src[i] else 0;
            const next2 = if (i + 1 < src.len) src[i + 1] else 0;
            try emitGap(&out, allocator, had_newline, last, word_buf[0..word_len], last_two, last_paren_iflike, next, next2, &last, &last_two);
            continue;
        }

        // --- strings and template literals ------------------------------
        if (c == '\'' or c == '"') {
            const end = stringEnd(src, i);
            try out.appendSlice(allocator, src[i..end]);
            last = c;
            last_two = .{ 0, c };
            word_len = 0;
            i = end;
            continue;
        }
        if (c == '`') {
            const end = templateEnd(src, i);
            try out.appendSlice(allocator, src[i..end]);
            last = '`';
            last_two = .{ 0, '`' };
            word_len = 0;
            i = end;
            continue;
        }

        // --- regular expressions ----------------------------------------
        if (c == '/' and regexAllowed(last, word_buf[0..word_len], last_two, last_paren_iflike)) {
            const end = regexEnd(src, i);
            try out.appendSlice(allocator, src[i..end]);
            last = '/';
            last_two = .{ 0, '/' };
            word_len = 0;
            i = end;
            continue;
        }

        // --- identifiers and keywords ------------------------------------
        if (isIdStart(c)) {
            const start = i;
            while (i < src.len and isIdChar(src[i])) i += 1;
            const text = src[start..i];
            try out.appendSlice(allocator, text);
            const previous = if (last) |p| p else 0;
            last = text[text.len - 1];
            last_two = .{ previous, text[text.len - 1] };
            word_len = @min(text.len, word_buf.len);
            @memcpy(word_buf[0..word_len], text[0..word_len]);
            continue;
        }

        // --- everything else --------------------------------------------
        if (c == '(') {
            last_paren_iflike = word_len > 0 and isBlockKeyword(word_buf[0..word_len]);
        } else if (c == ')') {
            // Remembered until the next token: `if (x)` ends at a statement
            // boundary, `f(x)` ends at a value.
            const opened_iflike = last_paren_iflike;
            try pushByte(&out, allocator, c, &last, &last_two);
            last_paren_iflike = opened_iflike;
            word_len = 0;
            i += 1;
            continue;
        }

        try pushByte(&out, allocator, c, &last, &last_two);
        if (!isIdChar(c)) word_len = 0;
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

fn pushByte(out: *std.ArrayList(u8), allocator: std.mem.Allocator, b: u8, last: *?u8, two: *[2]u8) !void {
    try out.append(allocator, b);
    two.* = .{ if (last.*) |p| p else 0, b };
    last.* = b;
}

/// Writes the whitespace (or removed comment) that sat between two tokens:
/// a newline survives whenever dropping it could change the parse, a space
/// survives whenever the tokens would otherwise fuse.
fn emitGap(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    had_newline: bool,
    last: ?u8,
    word: []const u8,
    two: [2]u8,
    paren_iflike: bool,
    next: u8,
    next2: u8,
    last_out: *?u8,
    two_out: *[2]u8,
) !void {
    if (had_newline) {
        if (keepNewline(last, word, two, paren_iflike, next, next2)) {
            try pushByte(out, allocator, '\n', last_out, two_out);
            return;
        }
    }
    if (spaceNeeded(last, next)) try pushByte(out, allocator, ' ', last_out, two_out);
}

// --- whitespace decisions -------------------------------------------------

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0c' or c == '\x0b';
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isIdStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$';
}

fn isIdChar(c: u8) bool {
    return isIdStart(c) or isDigit(c);
}

/// Keywords after which a `/` starts a regular expression rather than a
/// division: they end in a value position without producing one.
fn expectsValue(word: []const u8) bool {
    const list = [_][]const u8{
        "return", "typeof", "instanceof", "in",   "of",   "new",
        "delete", "void",   "do",         "else", "case", "throw",
        "yield",  "await",
    };
    for (list) |keyword| {
        if (std.mem.eql(u8, word, keyword)) return true;
    }
    return false;
}

/// Keywords a newline may never follow without changing the parse: the spec
/// makes them restricted productions.
fn isRestricted(word: []const u8) bool {
    const list = [_][]const u8{ "return", "throw", "break", "continue", "yield", "await" };
    for (list) |keyword| {
        if (std.mem.eql(u8, word, keyword)) return true;
    }
    return false;
}

/// Keywords whose closing `)` sits at a statement boundary, so a `/` after it
/// opens a regular expression and a newline after it can be dropped.
fn isBlockKeyword(word: []const u8) bool {
    const list = [_][]const u8{ "if", "for", "while", "switch", "catch", "with" };
    for (list) |keyword| {
        if (std.mem.eql(u8, word, keyword)) return true;
    }
    return false;
}

fn valueEnd(last: ?u8, paren_iflike: bool) bool {
    const c = last orelse return false;
    if (c == ')') return !paren_iflike;
    return isIdChar(c) or c == ']' or c == '}' or c == '\'' or c == '"' or c == '`';
}

/// True when a newline between the previous token and `next` must survive.
fn keepNewline(last: ?u8, word: []const u8, two: [2]u8, paren_iflike: bool, next: u8, next2: u8) bool {
    if (word.len > 0 and isRestricted(word)) return true;
    if ((two[0] == '+' and two[1] == '+') or (two[0] == '-' and two[1] == '-')) return true;
    if (next == 0) return false;
    if (!valueEnd(last, paren_iflike)) return false;

    // After a value only a legal continuation may follow, and where the
    // continuation is legal the parse is unchanged — except for these, where
    // dropping the newline would fuse two statements or two values.
    if (next == '{') return true;
    if ((next == '+' or next == '-') and next2 == next) return true;
    if (isIdStart(next) or isDigit(next)) return true;
    if (next == '"' or next == '\'') return true;
    if (next == '`' and !(last != null and isIdChar(last.?))) return true;
    return false;
}

/// True when the two tokens can be written with no space between them.
fn spaceNeeded(prev: ?u8, next: u8) bool {
    const p = prev orelse return false;
    if (next == 0) return false;
    if (isIdChar(p) and isIdChar(next)) return true;
    if ((p == '+' and next == '+') or (p == '-' and next == '-')) return true;
    if (isDigit(p) and next == '.') return true;
    if (p == '.' and isDigit(next)) return true;
    // Never let a removed space invent a comment or an HTML-like comment.
    if (p == '/' and (next == '/' or next == '*')) return true;
    if (p == '<' and (next == '!' or next == '/')) return true;
    if (p == '*' and next == '/') return true;
    return false;
}

fn regexAllowed(last: ?u8, word: []const u8, two: [2]u8, paren_iflike: bool) bool {
    const c = last orelse return true;
    if (two[0] == '+' and two[1] == '+') return false;
    if (two[0] == '-' and two[1] == '-') return false;
    if (isIdChar(c)) return expectsValue(word);
    if (isDigit(c)) return false;
    if (c == '\'' or c == '"' or c == '`') return false;
    if (c == ')') return paren_iflike;
    if (c == ']' or c == '}') return false;
    return true;
}

// --- literal scanners -----------------------------------------------------

/// Index just past the string literal starting at `start` (the closing quote
/// included). An unterminated literal stops at the line break.
fn stringEnd(src: []const u8, start: usize) usize {
    const quote = src[start];
    var i = start + 1;
    while (i < src.len) {
        if (src[i] == '\\') {
            i += 2;
            continue;
        }
        if (src[i] == quote) return i + 1;
        if (src[i] == '\n') return i;
        i += 1;
    }
    return src.len;
}

/// Index just past a regular expression literal starting at `start`.
fn regexEnd(src: []const u8, start: usize) usize {
    var i = start + 1;
    var in_class = false;
    while (i < src.len) {
        const c = src[i];
        if (c == '\\') {
            i += 2;
            continue;
        }
        if (c == '[') {
            in_class = true;
        } else if (c == ']') {
            in_class = false;
        } else if (c == '/' and !in_class) {
            i += 1;
            while (i < src.len and isIdChar(src[i])) i += 1;
            return i;
        } else if (c == '\n') {
            return i;
        }
        i += 1;
    }
    return src.len;
}

/// Index just past the template literal starting at `start`, including any
/// `${ … }` it embeds (which may nest templates of their own).
fn templateEnd(src: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < src.len) {
        const c = src[i];
        if (c == '\\') {
            i += 2;
            continue;
        }
        if (c == '`') return i + 1;
        if (c == '$' and i + 1 < src.len and src[i + 1] == '{') {
            i = templateExprEnd(src, i + 1);
            continue;
        }
        i += 1;
    }
    return src.len;
}

/// Index just past the `}` closing the expression whose `{` is at `start`.
fn templateExprEnd(src: []const u8, start: usize) usize {
    var i = start + 1;
    var depth: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const closed = std.mem.indexOfPos(u8, src, i + 2, "*/");
            i = if (closed) |at| at + 2 else src.len;
            continue;
        }
        if (c == '/' and regexStartsInTemplate(src, i)) {
            i = regexEnd(src, i);
            continue;
        }
        if (c == '\'' or c == '"') {
            i = stringEnd(src, i);
            continue;
        }
        if (c == '`') {
            i = templateEnd(src, i);
            continue;
        }
        if (c == '{') depth += 1;
        if (c == '}') {
            if (depth == 0) return i + 1;
            depth -= 1;
        }
        i += 1;
    }
    return src.len;
}

/// True when a `/` inside a template expression starts a regex literal.
fn regexStartsInTemplate(src: []const u8, at: usize) bool {
    var i = at;
    while (i > 0 and isSpace(src[i - 1])) i -= 1;
    const last: ?u8 = if (i > 0) src[i - 1] else null;
    var start = i;
    while (start > 0 and isIdChar(src[start - 1])) start -= 1;
    const two: [2]u8 = .{
        if (i >= 2) src[i - 2] else 0,
        if (i >= 1) src[i - 1] else 0,
    };
    return regexAllowed(last, src[start..i], two, false);
}

// --- HTML -----------------------------------------------------------------

const ParsedTag = struct {
    /// Byte length of the whole tag, `<` through `>`.
    len: usize,
    /// Tag name as written, borrowed from the document; compare it with
    /// `eqlCi`, because HTML tag names are case-insensitive.
    name: []const u8,
    open: bool,
    close: bool,
    self_closing: bool,
};

fn eqlCi(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        var lx = x;
        var ly = y;
        if (lx >= 'A' and lx <= 'Z') lx += 32;
        if (ly >= 'A' and ly <= 'Z') ly += 32;
        if (lx != ly) return false;
    }
    return true;
}

/// Parses the tag whose `<` sits at `src[at]`: length, name and whether it
/// opens or closes. A quoted attribute value may hold `>`.
fn parseTag(src: []const u8, at: usize) ?ParsedTag {
    if (at + 1 >= src.len or src[at] != '<') return null;
    var i = at + 1;
    const close = src[i] == '/';
    if (close) i += 1;
    const name_start = i;
    while (i < src.len and isIdChar(src[i])) i += 1;
    if (i == name_start) return null;
    const raw = src[name_start..i];
    var quote: ?u8 = null;
    while (i < src.len) {
        const c = src[i];
        if (quote) |q| {
            if (c == q) quote = null;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') {
            var k = i;
            while (k > name_start and isSpace(src[k - 1])) k -= 1;
            const self_closing = !close and k > name_start and src[k - 1] == '/';
            return .{ .len = i + 1 - at, .name = raw, .open = !close, .close = close, .self_closing = self_closing };
        }
        i += 1;
    }
    return null;
}

/// HTML with its comments and the whitespace between tags gone. `<pre>` and
/// `<textarea>` bodies are copied verbatim; `<script>` and `<style>` bodies
/// go through `js()` and `css()`.
pub fn html(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    // Lower-cased name of the tag the next text node will follow.
    var prev_tag: [32]u8 = undefined;
    var prev_len: usize = 0;
    // Inside <pre>/<textarea> nothing may be touched.
    var raw_until: ?[]const u8 = null;

    while (i < src.len) {
        if (raw_until) |close| {
            const at = indexOfTagCi(src, i, close) orelse {
                try out.appendSlice(allocator, src[i..]);
                return out.toOwnedSlice(allocator);
            };
            try out.appendSlice(allocator, src[i .. at + close.len]);
            i = at + close.len;
            raw_until = null;
            prev_len = 0;
            continue;
        }

        const lt = std.mem.indexOfScalarPos(u8, src, i, '<') orelse {
            try appendText(allocator, &out, src[i..], prev_tag[0..prev_len], "");
            break;
        };
        if (lt > i) {
            const next_name = tagName(src, lt);
            try appendText(allocator, &out, src[i..lt], prev_tag[0..prev_len], next_name);
            i = lt;
        }

        // Comments are dropped, except the conditional ones browsers read.
        if (std.mem.startsWith(u8, src[i..], "<!--")) {
            const end = std.mem.indexOfPos(u8, src, i + 4, "-->") orelse src.len;
            const keep = std.mem.startsWith(u8, src[i..], "<!--[if") or std.mem.startsWith(u8, src[i..], "<!--!");
            const stop = if (end + 3 <= src.len) end + 3 else src.len;
            if (keep) try out.appendSlice(allocator, src[i..stop]);
            i = stop;
            continue;
        }

        const tag = parseTag(src, i) orelse {
            // A `<` that opens nothing is text.
            try out.append(allocator, '<');
            prev_len = 0;
            i += 1;
            continue;
        };
        try out.appendSlice(allocator, src[i .. i + tag.len]);
        prev_len = @min(tag.name.len, prev_tag.len);
        @memcpy(prev_tag[0..prev_len], tag.name[0..prev_len]);

        if (tag.open and !tag.self_closing and (eqlCi(tag.name, "pre") or eqlCi(tag.name, "textarea"))) {
            raw_until = closeTagOf(tag.name);
            i += tag.len;
            continue;
        }
        if (tag.open and !tag.self_closing and (eqlCi(tag.name, "script") or eqlCi(tag.name, "style"))) {
            const close = closeTagOf(tag.name);
            const at = indexOfTagCi(src, i + tag.len, close) orelse src.len;
            const body = src[i + tag.len .. at];
            const minified = try if (eqlCi(tag.name, "script")) js(allocator, body) else css(allocator, body);
            defer allocator.free(minified);
            try out.appendSlice(allocator, minified);
            try out.appendSlice(allocator, src[at..@min(at + close.len, src.len)]);
            i = @min(at + close.len, src.len);
            continue;
        }

        i += tag.len;
    }

    return out.toOwnedSlice(allocator);
}

/// Name of the tag whose `<` sits at `at` (as written, borrowed from the
/// source), or `""` when there is no tag there.
fn tagName(src: []const u8, at: usize) []const u8 {
    const tag = parseTag(src, at) orelse return "";
    return tag.name;
}

/// Index of `tag` in `src` starting at `from`, comparing case-insensitively
/// the way a browser matches an end tag.
fn indexOfTagCi(src: []const u8, from: usize, tag: []const u8) ?usize {
    var i = from;
    while (i + tag.len <= src.len) : (i += 1) {
        var match = true;
        for (tag, 0..) |want, idx| {
            var got = src[i + idx];
            if (got >= 'A' and got <= 'Z') got += 32;
            if (got != want) {
                match = false;
                break;
            }
        }
        if (match) return i;
    }
    return null;
}

fn closeTagOf(name: []const u8) []const u8 {
    if (eqlCi(name, "script")) return "</script>";
    if (eqlCi(name, "style")) return "</style>";
    if (eqlCi(name, "pre")) return "</pre>";
    if (eqlCi(name, "textarea")) return "</textarea>";
    return ">";
}

/// Appends a text node. Whitespace collapses to one space; whitespace that
/// only separates two tags disappears entirely when either neighbour is a
/// block-level element, because there it is invisible — inline siblings keep
/// the space between them, because there it is not.
fn appendText(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, prev_tag: []const u8, next_tag: []const u8) !void {
    if (text.len == 0) return;
    if (std.mem.indexOfNone(u8, text, " \t\r\n\x0c\x0b") == null) {
        if (prev_tag.len == 0 or next_tag.len == 0 or isBlock(prev_tag) or isBlock(next_tag)) return;
        if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(allocator, ' ');
        return;
    }

    var i: usize = 0;
    // Whether this text node has emitted a non-space character yet, so the run
    // that opens it can be told apart from the ones inside it.
    var wrote_text = false;
    while (i < text.len) {
        if (isSpace(text[i])) {
            while (i < text.len and isSpace(text[i])) i += 1;
            // A run that opens or closes the text node borders a tag: it is
            // visible only when that neighbour is inline. `Hello, {name}` keeps
            // its space; `<p> hi </p>` loses both, since neither shows.
            const visible = if (i >= text.len)
                next_tag.len > 0 and !isBlock(next_tag)
            else if (!wrote_text)
                prev_tag.len > 0 and !isBlock(prev_tag)
            else
                true;
            if (visible and out.items.len > 0 and out.items[out.items.len - 1] != ' ')
                try out.append(allocator, ' ');
            continue;
        }
        try out.append(allocator, text[i]);
        wrote_text = true;
        i += 1;
    }
}

fn isBlock(name: []const u8) bool {
    const list = [_][]const u8{
        "html",     "head",       "body",    "div",     "p",        "h1",
        "h2",       "h3",         "h4",      "h5",      "h6",       "ul",
        "ol",       "li",         "dl",      "dt",      "dd",       "section",
        "article",  "aside",      "header",  "footer",  "nav",      "main",
        "figure",   "figcaption", "table",   "thead",   "tbody",    "tfoot",
        "tr",       "th",         "td",      "form",    "fieldset", "blockquote",
        "pre",      "hr",         "address", "details", "summary",  "caption",
        "colgroup",
    };
    for (list) |block| {
        if (eqlCi(name, block)) return true;
    }
    return false;
}

// --- CSS ------------------------------------------------------------------

/// CSS with comments gone and the whitespace around its punctuation dropped.
/// Selector separators keep their spaces: only what follows `{`, `}`, `;`,
/// `,`, `:` and what precedes `}` and `;` disappears.
pub fn css(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    var last: ?u8 = null;
    var brace_depth: usize = 0;
    // True while the current segment is a selector (or an at-rule prelude),
    // false inside a declaration block. A space before `:` is the descendant
    // combinator in a selector, but only padding in a declaration.
    var in_selector = true;
    var context_stack: [64]bool = undefined;
    var context_len: usize = 0;
    var segment_start: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const closed = std.mem.indexOfPos(u8, src, i + 2, "*/");
            i = if (closed) |at| at + 2 else src.len;
            continue;
        }
        if (c == '\'' or c == '"') {
            const end = stringEnd(src, i);
            try out.appendSlice(allocator, src[i..end]);
            last = c;
            i = end;
            continue;
        }
        if (isSpace(c)) {
            while (i < src.len and isSpace(src[i])) i += 1;
            const next = if (i < src.len) src[i] else 0;
            if (cssSpaceNeeded(last, next, brace_depth, in_selector)) try out.append(allocator, ' ');
            continue;
        }
        // A `}` never needs the `;` that preceded it.
        if (c == '}' and out.items.len > 0 and out.items[out.items.len - 1] == ';') {
            _ = out.pop();
            last = null;
        }
        if (c == '{') {
            const prelude = std.mem.trim(u8, src[segment_start..i], " \t\r\n\x0c\x0b");
            if (context_len < context_stack.len) {
                context_stack[context_len] = in_selector;
                context_len += 1;
            }
            in_selector = atRuleOpensRuleList(prelude);
            brace_depth += 1;
            segment_start = i + 1;
        } else if (c == '}' and brace_depth > 0) {
            brace_depth -= 1;
            if (context_len > 0) {
                context_len -= 1;
                in_selector = context_stack[context_len];
            } else {
                in_selector = true;
            }
            segment_start = i + 1;
        } else if (c == ';') {
            segment_start = i + 1;
        }
        try out.append(allocator, c);
        last = c;
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

fn atRuleOpensRuleList(prelude: []const u8) bool {
    if (prelude.len == 0 or prelude[0] != '@') return false;
    var end: usize = 1;
    while (end < prelude.len and (std.ascii.isAlphabetic(prelude[end]) or prelude[end] == '-')) end += 1;
    const name = prelude[1..end];
    const list = [_][]const u8{
        "media", "supports",       "layer",    "container", "keyframes",
        "scope", "starting-style", "document",
    };
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(name, item)) return true;
    }
    return false;
}

fn cssSpaceNeeded(prev: ?u8, next: u8, brace_depth: usize, in_selector: bool) bool {
    const p = prev orelse return false;
    if (next == 0) return false;
    // A minus/plus in a value keeps its surrounding space (`6px -1px`,
    // `calc(100% - 10px)`, `calc(100% + 10px)`).
    if (next == '-' or next == '+') return true;
    if (p == '-' or p == '+') return true;
    if (p == '{' or p == '}' or p == ';' or p == ',' or p == ':') return false;
    if (next == '}' or next == ';' or next == ',') return false;
    if (next == ':') return in_selector;
    if (p == '>' or p == '~') return false;
    if (next == '>' or next == '~') return false;
    // Outside declaration blocks (`@media screen and (min-width: 640px)`),
    // keep the space between a keyword/closing-paren and `(`/identifier so
    // `and (` does not fuse into a function token.
    if (brace_depth == 0 and ((isIdChar(p) and next == '(') or (p == ')' and (isIdChar(next) or next == '(')))) return true;
    // A space before a type, class, id, attribute or universal selector is the
    // descendant combinator between two compound selectors (`.dark .x`,
    // `.group:hover .y`).
    if (next == '.' or next == '#' or next == '[' or next == '*') return true;
    // Keep value token separators (`50% 50%`, `var(--a) var(--b)`).
    if ((p == '%' or p == ')') and (isIdChar(next) or next == '.')) return true;
    if (isIdChar(p) and isIdChar(next)) return true;
    return false;
}

// --- tests ----------------------------------------------------------------

test "js strips comments but never the ones inside a string" {
    const allocator = std.testing.allocator;
    const src = "const url = 'http://x'; // gone\nconst re = /a\\/\\/b/; /* also gone */ 42";
    const out = try js(allocator, src);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("const url='http://x';const re=/a\\/\\/b/;42", out);
}

test "js keeps the newline an ASI would need" {
    const allocator = std.testing.allocator;
    const pairs = [_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "return\nfoo()", .to = "return\nfoo()" },
        .{ .from = "a\nb", .to = "a\nb" },
        .{ .from = "x = y\n++z", .to = "x=y\n++z" },
        .{ .from = "throw\nerr", .to = "throw\nerr" },
        .{ .from = "x++\ny()", .to = "x++\ny()" },
        .{ .from = "continue", .to = "continue" },
    };
    for (pairs) |pair| {
        const out = try js(allocator, pair.from);
        defer allocator.free(out);
        try std.testing.expectEqualStrings(pair.to, out);
    }
}

test "js drops newlines that cannot change the parse" {
    const allocator = std.testing.allocator;
    const pairs = [_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "a;\nb;", .to = "a;b;" },
        .{ .from = "f(\n  a\n)", .to = "f(a)" },
        .{ .from = "const a = 1\nconst b = 2", .to = "const a=1\nconst b=2" },
        .{ .from = "x\n= 5", .to = "x=5" },
        .{ .from = "if (x)\n{\n}", .to = "if(x){}" },
        .{ .from = "return\n(x)", .to = "return\n(x)" },
    };
    for (pairs) |pair| {
        const out = try js(allocator, pair.from);
        defer allocator.free(out);
        try std.testing.expectEqualStrings(pair.to, out);
    }
}

test "js keeps the spaces that separate tokens" {
    const allocator = std.testing.allocator;
    const pairs = [_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "a - -b", .to = "a- -b" },
        .{ .from = "a + +b", .to = "a+ +b" },
        .{ .from = "x = 1 . toString()", .to = "x=1 .toString()" },
        .{ .from = "a <!-- b", .to = "a<!--b" },
        .{ .from = "a < !--b", .to = "a< !--b" },
        .{ .from = "typeof x", .to = "typeof x" },
        .{ .from = "return 5", .to = "return 5" },
    };
    for (pairs) |pair| {
        const out = try js(allocator, pair.from);
        defer allocator.free(out);
        try std.testing.expectEqualStrings(pair.to, out);
    }
}

test "js skips a regex with a brace and a backtick inside a template expression" {
    const allocator = std.testing.allocator;
    const src = "const t = `a ${ /}`/.test(x) } b`;";
    const out = try js(allocator, src);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("const t=`a ${ /}`/.test(x) } b`;", out);
}

test "js copies templates and regexes verbatim" {
    const allocator = std.testing.allocator;
    const src = "const t = `a ${ `${b}` } // not a comment`;\nconst r = /['\"]\\/\\//g;";
    const out = try js(allocator, src);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("const t=`a ${ `${b}` } // not a comment`;const r=/['\"]\\/\\//g;", out);
}

test "js minifies a realistic runtime" {
    const allocator = std.testing.allocator;
    const src =
        \\// header comment
        \\(() => {
        \\  if (window.__norsaNav) return;
        \\  const url = 'http://example.com'; // trailing
        \\  window.Norsa = { nav: (t) => urlOf(t) };
        \\})();
    ;
    const out = try js(allocator, src);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(
        \\(()=>{if(window.__norsaNav)return;const url='http://example.com';window.Norsa={nav:(t)=>urlOf(t)};})();
    , out);
}

test "html drops the whitespace between block tags and keeps it between inline ones" {
    const allocator = std.testing.allocator;
    const src = "<div>\n  <p>a</p>\n</div>\n<strong>x</strong> <span>y</span>";
    const out = try html(allocator, src);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("<div><p>a</p></div><strong>x</strong> <span>y</span>", out);
}

test "html keeps the space between a word and the inline tag that follows" {
    const allocator = std.testing.allocator;
    // A text node ends where the next tag begins, so the run it closes borders
    // that tag: before an inline element the space is part of the sentence.
    const binding = try html(allocator, "<h1>Hello, <span data-n-t=\"t1\">Name</span></h1>");
    defer allocator.free(binding);
    try std.testing.expectEqualStrings("<h1>Hello, <span data-n-t=\"t1\">Name</span></h1>", binding);

    const code = try html(allocator, "<p>Run <code>ns dev</code> and open</p>");
    defer allocator.free(code);
    try std.testing.expectEqualStrings("<p>Run <code>ns dev</code> and open</p>", code);

    // A block neighbour still loses it, and so does the edge of a block.
    const block = try html(allocator, "<p>Hi </p><div>x</div><p> a </p>");
    defer allocator.free(block);
    try std.testing.expectEqualStrings("<p>Hi</p><div>x</div><p>a</p>", block);
}

test "html keeps preformatted text and drops comments" {
    const allocator = std.testing.allocator;
    const src = "<!-- gone --><pre>  keep\n  me  </pre><p>hi</p>";
    const out = try html(allocator, src);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("<pre>  keep\n  me  </pre><p>hi</p>", out);
}

test "html minifies inline script and style bodies" {
    const allocator = std.testing.allocator;
    const src = "<style>/* c */\na { color: red; }</style><script>// c\nconst a = 1;</script>";
    const out = try html(allocator, src);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("<style>a{color:red}</style><script>const a=1;</script>", out);
}

test "css drops comments, spaces and the last semicolon" {
    const allocator = std.testing.allocator;
    const src = "/* header */\ndiv , p > span { color : red ; }\n";
    const out = try css(allocator, src);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("div,p>span{color:red}", out);
}

test "css keeps the space before a negative value" {
    const allocator = std.testing.allocator;
    const out = try css(allocator, "a{box-shadow:0 4px 6px -1px rgb(0 0 0/0.1);margin:0 -1px}");
    defer allocator.free(out);
    try std.testing.expectEqualStrings("a{box-shadow:0 4px 6px -1px rgb(0 0 0/0.1);margin:0 -1px}", out);
}

test "css keeps the descendant combinator space" {
    const allocator = std.testing.allocator;
    const out = try css(allocator, ".dark .dark\\:bg-slate-950{background-color:#020617} .group:hover .group-hover\\:flex{display:flex}");
    defer allocator.free(out);
    try std.testing.expectEqualStrings(
        ".dark .dark\\:bg-slate-950{background-color:#020617}.group:hover .group-hover\\:flex{display:flex}",
        out,
    );
}

test "css keeps spaces in calc, multi-value percentages, media queries, and descendant pseudo-classes" {
    const allocator = std.testing.allocator;
    const calc = try css(allocator, "a { width: calc(100% - 10px); height: calc(50% + 2rem); background-position: 50% 50%; }");
    defer allocator.free(calc);
    try std.testing.expectEqualStrings("a{width:calc(100% - 10px);height:calc(50% + 2rem);background-position:50% 50%}", calc);

    const media = try css(allocator, "@media screen and (min-width: 640px) { div :hover { color : red ; } }");
    defer allocator.free(media);
    try std.testing.expectEqualStrings("@media screen and (min-width:640px){div :hover{color:red}}", media);
}

test "html self-closing script tag does not consume following markup" {
    const allocator = std.testing.allocator;
    const out = try html(allocator, "<script src=\"/app.js\" /><p>Hello</p>");
    defer allocator.free(out);
    try std.testing.expectEqualStrings("<script src=\"/app.js\" /><p>Hello</p>", out);
}
