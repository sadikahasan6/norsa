//! Production class and id mangling.
//!
//! `ns build` renames every CSS class and id used by the site to a short
//! `n<number>` code (n for Norsa) and rewrites the same names in HTML, CSS
//! and JavaScript. The mapping is built from the rendered documents and the
//! generated stylesheet, so the output stays consistent across pages and assets.
//!
//! The rewriters are deliberately conservative: they only touch names that are
//! present in the mapping, and JavaScript is rewritten by context (classList,
//! className, id, selectors, setAttribute, innerHTML, ...) instead of replacing
//! every string literal.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Mapping = struct {
    allocator: Allocator,
    map: std.StringHashMapUnmanaged([]u8) = .empty,
    used: std.StringHashMapUnmanaged(void) = .empty,
    // Names that appear in the rendered HTML or CSS (definitions and
    // references) and must never become a generated code.
    reserved: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(allocator: Allocator) Mapping {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Mapping) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.map.deinit(self.allocator);
        self.used.deinit(self.allocator);
        // Free owned reserved keys.
        var rit = self.reserved.keyIterator();
        while (rit.next()) |key| self.allocator.free(key.*);
        self.reserved.deinit(self.allocator);
    }

    pub fn addName(self: *Mapping, name: []const u8) !void {
        if (name.len == 0) return;
        // Reserve first so a failed reservation cannot leave a half-added
        // mapping entry behind.
        try self.reserveName(name);
        if (self.map.contains(name)) return;
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        const empty = try self.allocator.alloc(u8, 0);
        errdefer self.allocator.free(empty);
        try self.map.put(self.allocator, key, empty);
    }

    // Reserve a name so no generated code collides with it, without making
    // it a mangled mapping entry.
    pub fn reserveName(self: *Mapping, name: []const u8) !void {
        if (name.len == 0) return;
        if (self.reserved.contains(name)) return;
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        try self.reserved.put(self.allocator, key, {});
    }

    pub fn get(self: *const Mapping, name: []const u8) ?[]const u8 {
        const value = self.map.get(name) orelse return null;
        if (value.len == 0) return null;
        return value;
    }

    pub fn contains(self: *const Mapping, name: []const u8) bool {
        return self.get(name) != null;
    }

    pub fn isEmpty(self: *const Mapping) bool {
        var it = self.map.keyIterator();
        return it.next() == null;
    }

    pub fn setCode(self: *Mapping, name: []const u8, code: []const u8) !void {
        if (self.map.getPtr(name)) |ptr| {
            if (ptr.*.len > 0) self.allocator.free(ptr.*);
            ptr.* = try self.allocator.dupe(u8, code);
            return;
        }
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        const value = try self.allocator.dupe(u8, code);
        errdefer self.allocator.free(value);
        try self.map.put(self.allocator, key, value);
    }

    pub fn writeJson(self: *const Mapping, allocator: Allocator) ![]u8 {
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(allocator);
        var it = self.map.keyIterator();
        while (it.next()) |key| try names.append(allocator, key.*);
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.append(allocator, '{');
        for (names.items, 0..) |name, idx| {
            if (idx > 0) try out.append(allocator, ',');
            try appendJsonString(allocator, &out, name);
            try out.append(allocator, ':');
            try appendJsonString(allocator, &out, self.map.get(name) orelse "");
        }
        try out.append(allocator, '}');
        return out.toOwnedSlice(allocator);
    }

    pub fn loadJson(allocator: Allocator, json: []const u8) !Mapping {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidClassMap;
        var out = Mapping.init(allocator);
        errdefer out.deinit();
        var it = parsed.value.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .string) return error.InvalidClassMap;
            try out.setCode(entry.key_ptr.*, entry.value_ptr.*.string);
        }
        return out;
    }

    pub fn assignCodes(self: *Mapping) !void {
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(self.allocator);
        var it = self.map.keyIterator();
        while (it.next()) |key| try names.append(self.allocator, key.*);
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        // Codes are short, ordered and easy to read: n0, n1, n2, ...
        // (n for Norsa). A leading letter keeps them valid CSS identifiers.
        var counter: usize = 0;
        for (names.items) |name| {
            while (true) {
                const code = try std.fmt.allocPrint(self.allocator, "n{d}", .{counter});
                counter += 1;
                // Avoid colliding with an already used code, a collected
                // name, or any name that appears in the rendered HTML or
                // CSS (so unmangled and mangled names never share the
                // same output).
                if (self.used.contains(code) or self.map.contains(code) or self.reserved.contains(code)) {
                    self.allocator.free(code);
                    continue;
                }
                const ptr = self.map.getPtr(name).?;
                if (ptr.*.len > 0) self.allocator.free(ptr.*);
                ptr.* = code;
                try self.used.put(self.allocator, code, {});
                break;
            }
        }
    }
};

fn appendJsonString(allocator: Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try out.append(allocator, '"');
    for (value) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            '<' => try out.appendSlice(allocator, "\\u003c"),
            '>' => try out.appendSlice(allocator, "\\u003e"),
            '&' => try out.appendSlice(allocator, "\\u0026"),
            else => {
                if (c < 0x20) {
                    var buf: [6]u8 = undefined;
                    const text = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch unreachable;
                    try out.appendSlice(allocator, text);
                } else {
                    try out.append(allocator, c);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

// --- CSS helpers ----------------------------------------------------------

fn isCssSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0c' or c == '\x0b';
}

fn isHexDigit(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn hexValue(c: u8) u32 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    return c - 'A' + 10;
}

fn isCssIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80;
}

fn cssIdentEnd(src: []const u8, start: usize) usize {
    var i = start;
    while (i < src.len) {
        const c = src[i];
        if (c == '\\') {
            i += 1;
            if (i >= src.len) break;
            if (isHexDigit(src[i])) {
                var n: usize = 0;
                while (i < src.len and n < 6 and isHexDigit(src[i])) : (n += 1) i += 1;
                if (i < src.len and isCssSpace(src[i])) {
                    if (src[i] == '\r' and i + 1 < src.len and src[i + 1] == '\n') i += 2 else i += 1;
                }
            } else {
                i += 1;
            }
        } else if (isCssIdentChar(c)) {
            i += 1;
        } else break;
    }
    return i;
}

fn unescapeCssIdent(allocator: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\') {
            i += 1;
            if (i >= raw.len) break;
            if (isHexDigit(raw[i])) {
                var cp: u32 = 0;
                var n: usize = 0;
                while (i < raw.len and n < 6 and isHexDigit(raw[i])) : (n += 1) {
                    cp = cp * 16 + hexValue(raw[i]);
                    i += 1;
                }
                if (i < raw.len and isCssSpace(raw[i])) {
                    if (raw[i] == '\r' and i + 1 < raw.len and raw[i + 1] == '\n') i += 2 else i += 1;
                }
                const safe: u21 = @intCast(if (cp == 0 or cp > 0x10ffff) 0xfffd else cp);
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(safe, &buf) catch 0;
                try out.appendSlice(allocator, buf[0..len]);
            } else {
                try out.append(allocator, raw[i]);
                i += 1;
            }
        } else {
            try out.append(allocator, raw[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn cssEscapeLen(src: []const u8, at: usize) usize {
    // `at` points at the backslash. A hex escape consumes up to six hex
    // digits and one optional whitespace terminator.
    var i = at + 1;
    if (i >= src.len) return 1;
    if (isHexDigit(src[i])) {
        var n: usize = 0;
        while (i < src.len and n < 6 and isHexDigit(src[i])) : (n += 1) i += 1;
        if (i < src.len and isCssSpace(src[i])) {
            if (src[i] == '\r' and i + 1 < src.len and src[i + 1] == '\n') i += 2 else i += 1;
        }
    } else {
        i += 1;
    }
    return i - at;
}

fn cssStringEnd(src: []const u8, start: usize) usize {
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

fn reserveCssUrlFragments(mapping: *Mapping, src: []const u8) !void {
    var i: usize = 0;
    while (i + 4 <= src.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(src[i .. i + 4], "url(")) continue;
        var j = i + 4;
        while (j < src.len and isCssSpace(src[j])) j += 1;
        var quote: ?u8 = null;
        if (j < src.len and (src[j] == '\'' or src[j] == '"')) {
            quote = src[j];
            j += 1;
        }
        if (j < src.len and src[j] == '#') {
            const start = j + 1;
            var end = start;
            while (end < src.len) : (end += 1) {
                const ch = src[end];
                if (quote) |q| {
                    if (ch == q) break;
                } else if (isCssSpace(ch) or ch == ')') break;
                if (!isCssIdentChar(ch) and ch != '-') break;
            }
            if (end > start) try mapping.reserveName(src[start..end]);
        }
    }
}

pub fn reserveJsStrings(mapping: *Mapping, src: []const u8) !void {
    var i: usize = 0;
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
        if (c == '\'' or c == '"' or c == '`') {
            const quote = c;
            i += 1;
            const start = i;
            var has_interp = false;
            while (i < src.len) {
                if (src[i] == '\\') {
                    i += 2;
                    continue;
                }
                if (quote == '`' and src[i] == '$' and i + 1 < src.len and src[i + 1] == '{') {
                    has_interp = true;
                    // skip to matching brace
                    var depth: usize = 0;
                    i += 2;
                    while (i < src.len) {
                        if (src[i] == '{') depth += 1;
                        if (src[i] == '}') {
                            if (depth == 0) {
                                i += 1;
                                break;
                            }
                            depth -= 1;
                        }
                        i += 1;
                    }
                    continue;
                }
                if (src[i] == quote) break;
                if (src[i] == '\n' and quote != '`') break;
                i += 1;
            }
            if (!has_interp) {
                const content = src[start..@min(i, src.len)];
                var it = std.mem.tokenizeAny(u8, content, " \t\r\n\x0c\x0b");
                while (it.next()) |token| try mapping.reserveName(token);
            }
            if (i < src.len) i += 1;
            continue;
        }
        i += 1;
    }
}

pub fn collectCss(mapping: *Mapping, src: []const u8) !void {
    // Reserve any id referenced through url(#...) so generated codes cannot
    // clash with it.
    try reserveCssUrlFragments(mapping, src);
    var i: usize = 0;
    var segment_start: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const closed = std.mem.indexOfPos(u8, src, i + 2, "*/");
            i = if (closed) |at| at + 2 else src.len;
            continue;
        }
        if (c == '\\') {
            i += cssEscapeLen(src, i);
            continue;
        }
        if (c == '\'' or c == '"') {
            i = cssStringEnd(src, i);
            continue;
        }
        if (c == '{' or c == '}' or c == ';') {
            const seg = src[segment_start..i];
            const trimmed = std.mem.trim(u8, seg, " \t\r\n\x0c\x0b");
            if (c == '{' and (trimmed.len == 0 or trimmed[0] != '@')) {
                try collectSelectorNames(mapping, seg);
            }
            segment_start = i + 1;
        }
        i += 1;
    }
}

fn collectSelectorNames(mapping: *Mapping, seg: []const u8) !void {
    var i: usize = 0;
    while (i < seg.len) {
        const c = seg[i];
        if (c == '/' and i + 1 < seg.len and seg[i + 1] == '*') {
            const closed = std.mem.indexOfPos(u8, seg, i + 2, "*/");
            i = if (closed) |at| at + 2 else seg.len;
            continue;
        }
        if (c == '\\') {
            i += cssEscapeLen(seg, i);
            continue;
        }
        if (c == '\'' or c == '"') {
            i = cssStringEnd(seg, i);
            continue;
        }
        if (c == '[') {
            const end = attrSelectorEnd(seg, i);
            try collectAttrSelectorNames(mapping, seg[i..end]);
            i = end;
            continue;
        }
        if (c == '.' or c == '#') {
            const ident_start = i + 1;
            const ident_end = cssIdentEnd(seg, ident_start);
            if (ident_end > ident_start) {
                const name = try unescapeCssIdent(mapping.allocator, seg[ident_start..ident_end]);
                defer mapping.allocator.free(name);
                try mapping.addName(name);
                i = ident_end;
                continue;
            }
        }
        i += 1;
    }
}

fn attrSelectorEnd(seg: []const u8, start: usize) usize {
    var i = start + 1;
    var quote: ?u8 = null;
    while (i < seg.len) : (i += 1) {
        const c = seg[i];
        if (quote) |q| {
            if (c == '\\') {
                i += 1;
            } else if (c == q) {
                quote = null;
            }
        } else if (c == '\\') {
            i += cssEscapeLen(seg, i) - 1;
        } else if (c == '\'' or c == '"') {
            quote = c;
        } else if (c == ']') {
            return i + 1;
        }
    }
    return seg.len;
}

const AttrSelector = struct {
    name: []const u8,
    op: []const u8,
    value: []const u8,
    value_start: usize,
    value_end: usize,
    quote: ?u8,
};

fn parseAttrSelector(raw: []const u8) ?AttrSelector {
    if (raw.len < 2 or raw[0] != '[') return null;
    const inner = raw[1 .. raw.len - 1];
    var i: usize = 0;
    while (i < inner.len and isCssSpace(inner[i])) i += 1;
    const name_start = i;
    while (i < inner.len and (isCssIdentChar(inner[i]) or inner[i] == ':')) i += 1;
    if (i == name_start) return null;
    const name = inner[name_start..i];
    while (i < inner.len and isCssSpace(inner[i])) i += 1;
    if (i >= inner.len or inner[i] == ']') return .{ .name = name, .op = "", .value = "", .value_start = 0, .value_end = 0, .quote = null };
    const op_start = i;
    while (i < inner.len and (inner[i] == '~' or inner[i] == '|' or inner[i] == '^' or inner[i] == '$' or inner[i] == '*' or inner[i] == '=')) i += 1;
    const op = inner[op_start..i];
    while (i < inner.len and isCssSpace(inner[i])) i += 1;
    if (i >= inner.len) return null;
    var quote: ?u8 = null;
    var value_start = i;
    var value_end = i;
    if (inner[i] == '\'' or inner[i] == '"') {
        quote = inner[i];
        value_start = i + 1;
        i += 1;
        while (i < inner.len) : (i += 1) {
            if (inner[i] == '\\') {
                i += 1;
                continue;
            }
            if (inner[i] == quote.?) break;
        }
        value_end = i;
    } else {
        while (i < inner.len and !isCssSpace(inner[i]) and inner[i] != ']') i += 1;
        value_end = i;
    }
    return .{
        .name = name,
        .op = op,
        .value = inner[value_start..value_end],
        .value_start = value_start + 1, // +1 for the opening `[`
        .value_end = value_end + 1,
        .quote = quote,
    };
}

fn collectAttrSelectorNames(mapping: *Mapping, raw: []const u8) !void {
    const parsed = parseAttrSelector(raw) orelse return;
    if (!std.ascii.eqlIgnoreCase(parsed.name, "class") and !std.ascii.eqlIgnoreCase(parsed.name, "id")) return;
    if (!std.mem.eql(u8, parsed.op, "=") and !std.mem.eql(u8, parsed.op, "~=")) return;
    const value = try unescapeCssIdent(mapping.allocator, parsed.value);
    defer mapping.allocator.free(value);
    var it = std.mem.tokenizeAny(u8, value, " \t\r\n");
    while (it.next()) |token| try mapping.addName(token);
}

pub fn rewriteCss(allocator: Allocator, src: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    var segment_start: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const closed = std.mem.indexOfPos(u8, src, i + 2, "*/");
            i = if (closed) |at| at + 2 else src.len;
            continue;
        }
        if (c == '\\') {
            i += cssEscapeLen(src, i);
            continue;
        }
        if (c == '\'' or c == '"') {
            i = cssStringEnd(src, i);
            continue;
        }
        if (c == '{' or c == '}' or c == ';') {
            const seg = src[segment_start..i];
            const trimmed = std.mem.trim(u8, seg, " \t\r\n\x0c\x0b");
            if (c == '{' and (trimmed.len == 0 or trimmed[0] != '@')) {
                try appendSelectorRewritten(allocator, &out, seg, mapping);
            } else {
                try appendCssValueRewritten(allocator, &out, seg, mapping);
            }
            try out.append(allocator, c);
            segment_start = i + 1;
        }
        i += 1;
    }
    if (segment_start < src.len) {
        try appendCssValueRewritten(allocator, &out, src[segment_start..], mapping);
    }
    return out.toOwnedSlice(allocator);
}

fn appendSelectorRewritten(allocator: Allocator, out: *std.ArrayList(u8), seg: []const u8, mapping: *const Mapping) !void {
    var i: usize = 0;
    while (i < seg.len) {
        const c = seg[i];
        if (c == '/' and i + 1 < seg.len and seg[i + 1] == '*') {
            const closed = std.mem.indexOfPos(u8, seg, i + 2, "*/");
            const end = if (closed) |at| at + 2 else seg.len;
            try out.appendSlice(allocator, seg[i..end]);
            i = end;
            continue;
        }
        if (c == '\\') {
            const len = cssEscapeLen(seg, i);
            try out.appendSlice(allocator, seg[i .. i + len]);
            i += len;
            continue;
        }
        if (c == '\'' or c == '"') {
            const end = cssStringEnd(seg, i);
            try out.appendSlice(allocator, seg[i..end]);
            i = end;
            continue;
        }
        if (c == '[') {
            const end = attrSelectorEnd(seg, i);
            try appendAttrSelectorRewritten(allocator, out, seg[i..end], mapping);
            i = end;
            continue;
        }
        if (c == '.' or c == '#') {
            const ident_start = i + 1;
            const ident_end = cssIdentEnd(seg, ident_start);
            if (ident_end > ident_start) {
                const name = try unescapeCssIdent(allocator, seg[ident_start..ident_end]);
                defer allocator.free(name);
                if (mapping.get(name)) |code| {
                    try out.append(allocator, c);
                    try out.appendSlice(allocator, code);
                } else {
                    try out.appendSlice(allocator, seg[i..ident_end]);
                }
                i = ident_end;
                continue;
            }
        }
        try out.append(allocator, c);
        i += 1;
    }
}

fn appendAttrSelectorRewritten(allocator: Allocator, out: *std.ArrayList(u8), raw: []const u8, mapping: *const Mapping) !void {
    const parsed = parseAttrSelector(raw) orelse {
        try out.appendSlice(allocator, raw);
        return;
    };
    const is_class = std.ascii.eqlIgnoreCase(parsed.name, "class");
    const is_id = std.ascii.eqlIgnoreCase(parsed.name, "id");
    const is_href = std.ascii.eqlIgnoreCase(parsed.name, "href");
    if ((!is_class and !is_id and !is_href) or (!std.mem.eql(u8, parsed.op, "=") and !std.mem.eql(u8, parsed.op, "~="))) {
        try out.appendSlice(allocator, raw);
        return;
    }
    const value = try unescapeCssIdent(allocator, parsed.value);
    defer allocator.free(value);
    const rewritten = if (is_class or is_id)
        try rewriteClassList(allocator, value, mapping)
    else
        try rewriteFragment(allocator, value, mapping);
    defer allocator.free(rewritten);
    if (std.mem.eql(u8, rewritten, value)) {
        try out.appendSlice(allocator, raw);
        return;
    }
    // Replace only the value bytes, keeping the attribute name, operator and
    // quote style intact.
    try out.appendSlice(allocator, raw[0..parsed.value_start]);
    try out.appendSlice(allocator, rewritten);
    try out.appendSlice(allocator, raw[parsed.value_end..]);
}

fn appendCssValueRewritten(allocator: Allocator, out: *std.ArrayList(u8), seg: []const u8, mapping: *const Mapping) !void {
    var i: usize = 0;
    while (i < seg.len) {
        const c = seg[i];
        if (c == '/' and i + 1 < seg.len and seg[i + 1] == '*') {
            const closed = std.mem.indexOfPos(u8, seg, i + 2, "*/");
            const end = if (closed) |at| at + 2 else seg.len;
            try out.appendSlice(allocator, seg[i..end]);
            i = end;
            continue;
        }
        if (c == '\\') {
            const len = cssEscapeLen(seg, i);
            try out.appendSlice(allocator, seg[i .. i + len]);
            i += len;
            continue;
        }
        if (c == '\'' or c == '"') {
            const end = cssStringEnd(seg, i);
            try out.appendSlice(allocator, seg[i..end]);
            i = end;
            continue;
        }
        if (i + 4 <= seg.len and std.ascii.eqlIgnoreCase(seg[i .. i + 4], "url(")) {
            const end = urlEnd(seg, i + 4);
            try appendUrlRewritten(allocator, out, seg[i..end], mapping);
            i = end;
            continue;
        }
        try out.append(allocator, c);
        i += 1;
    }
}

fn urlEnd(seg: []const u8, start: usize) usize {
    var i = start;
    var quote: ?u8 = null;
    while (i < seg.len) : (i += 1) {
        const c = seg[i];
        if (quote) |q| {
            if (c == '\\') {
                i += 1;
            } else if (c == q) {
                quote = null;
            }
        } else if (c == '\'' or c == '"') {
            quote = c;
        } else if (c == ')') {
            return i + 1;
        }
    }
    return seg.len;
}

fn appendUrlRewritten(allocator: Allocator, out: *std.ArrayList(u8), raw: []const u8, mapping: *const Mapping) !void {
    // raw starts with `url(` and ends with `)` (or end of input).
    const inner_start: usize = 4;
    const inner_end = if (raw.len > 0 and raw[raw.len - 1] == ')') raw.len - 1 else raw.len;
    const inner = raw[inner_start..inner_end];
    var i: usize = 0;
    while (i < inner.len and isCssSpace(inner[i])) i += 1;
    var quote: ?u8 = null;
    if (i < inner.len and (inner[i] == '\'' or inner[i] == '"')) {
        quote = inner[i];
        i += 1;
    }
    if (i < inner.len and inner[i] == '#') {
        const id_start = i + 1;
        var id_end = id_start;
        while (id_end < inner.len) : (id_end += 1) {
            const ch = inner[id_end];
            if (quote) |q| {
                if (ch == q) break;
            } else if (isCssSpace(ch) or ch == ')') break;
        }
        if (mapping.get(inner[id_start..id_end])) |code| {
            try out.appendSlice(allocator, raw[0..inner_start]);
            try out.appendSlice(allocator, inner[0..id_start]);
            try out.appendSlice(allocator, code);
            try out.appendSlice(allocator, inner[id_end..]);
            if (raw.len > inner_end) try out.append(allocator, ')');
            return;
        }
    }
    try out.appendSlice(allocator, raw);
}

fn rewriteCssValueString(allocator: Allocator, value: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendCssValueRewritten(allocator, &out, value, mapping);
    return out.toOwnedSlice(allocator);
}

fn rewriteSelectorString(allocator: Allocator, value: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendSelectorRewritten(allocator, &out, value, mapping);
    return out.toOwnedSlice(allocator);
}

// --- HTML helpers ---------------------------------------------------------

fn isHtmlSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0c' or c == '\x0b';
}

fn isTagNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == ':';
}

fn isTagNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == ':' or c == '.';
}

fn eqlCi(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

fn findTagEnd(src: []const u8, start: usize) ?usize {
    var i = start + 1;
    var quote: ?u8 = null;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (quote) |q| {
            if (c == q) quote = null;
        } else if (c == '\'' or c == '"') {
            quote = c;
        } else if (c == '>') {
            return i + 1;
        }
    }
    return null;
}

fn tagNameOf(tag: []const u8) []const u8 {
    if (tag.len < 2 or tag[0] != '<') return "";
    var i: usize = 1;
    if (i < tag.len and tag[i] == '/') i += 1;
    const start = i;
    while (i < tag.len and isTagNameChar(tag[i])) i += 1;
    return tag[start..i];
}

fn indexOfTagCi(src: []const u8, from: usize, tag: []const u8) ?usize {
    var i = from;
    while (i + tag.len <= src.len) : (i += 1) {
        var match = true;
        for (tag, 0..) |want, idx| {
            if (std.ascii.toLower(src[i + idx]) != std.ascii.toLower(want)) {
                match = false;
                break;
            }
        }
        if (match) return i;
    }
    return null;
}

pub fn collectHtml(mapping: *Mapping, src: []const u8) !void {
    var i: usize = 0;
    while (i < src.len) {
        const lt = std.mem.indexOfScalarPos(u8, src, i, '<') orelse break;
        if (std.mem.startsWith(u8, src[lt..], "<!--")) {
            const end = std.mem.indexOfPos(u8, src, lt + 4, "-->") orelse src.len;
            i = if (end + 3 <= src.len) end + 3 else src.len;
            continue;
        }
        if (std.mem.startsWith(u8, src[lt..], "<![CDATA[")) {
            const end = std.mem.indexOfPos(u8, src, lt + 9, "]]>") orelse src.len;
            i = if (end + 3 <= src.len) end + 3 else src.len;
            continue;
        }
        if (lt + 1 >= src.len or !isTagNameStart(src[lt + 1])) {
            i = lt + 1;
            continue;
        }
        const tag_end = findTagEnd(src, lt) orelse break;
        const tag = src[lt..tag_end];
        const name = tagNameOf(tag);
        try collectTagAttrs(mapping, tag);
        if (attrValueOf(tag, "srcdoc")) |srcdoc| {
            try collectHtml(mapping, srcdoc);
        }
        i = tag_end;
        if (eqlCi(name, "script")) {
            const close = indexOfTagCi(src, i, "</script>") orelse src.len;
            i = if (close + 9 <= src.len) close + 9 else src.len;
        } else if (eqlCi(name, "style")) {
            const close = indexOfTagCi(src, i, "</style>") orelse src.len;
            try collectCss(mapping, src[i..close]);
            i = if (close + 8 <= src.len) close + 8 else src.len;
        } else if (eqlCi(name, "textarea") or eqlCi(name, "title")) {
            const close_tag = if (eqlCi(name, "textarea")) "</textarea>" else "</title>";
            const close = indexOfTagCi(src, i, close_tag) orelse src.len;
            i = if (close + close_tag.len <= src.len) close + close_tag.len else src.len;
        }
    }
}

fn collectTagAttrs(mapping: *Mapping, tag: []const u8) !void {
    var i: usize = 1;
    while (i < tag.len and isTagNameChar(tag[i])) i += 1;
    while (i < tag.len) {
        while (i < tag.len and isHtmlSpace(tag[i])) i += 1;
        if (i >= tag.len or tag[i] == '>' or tag[i] == '/') break;
        const name_start = i;
        while (i < tag.len and !isHtmlSpace(tag[i]) and tag[i] != '=' and tag[i] != '>' and tag[i] != '/') i += 1;
        const name = tag[name_start..i];
        while (i < tag.len and isHtmlSpace(tag[i])) i += 1;
        if (i >= tag.len or tag[i] != '=') continue;
        i += 1;
        while (i < tag.len and isHtmlSpace(tag[i])) i += 1;
        if (i >= tag.len) break;
        var value: []const u8 = "";
        if (tag[i] == '"' or tag[i] == '\'') {
            const quote = tag[i];
            i += 1;
            const start = i;
            while (i < tag.len and tag[i] != quote) i += 1;
            value = tag[start..i];
            if (i < tag.len) i += 1;
        } else {
            const start = i;
            while (i < tag.len and !isHtmlSpace(tag[i]) and tag[i] != '>') i += 1;
            value = tag[start..i];
        }
        if (std.ascii.eqlIgnoreCase(name, "class")) {
            var it = std.mem.tokenizeAny(u8, value, " \t\r\n\x0c\x0b");
            while (it.next()) |token| try mapping.addName(token);
        } else if (std.ascii.eqlIgnoreCase(name, "id")) {
            try mapping.addName(value);
        } else if (std.ascii.eqlIgnoreCase(name, "style")) {
            try reserveCssUrlFragments(mapping, value);
        } else if (isIdrefAttr(name)) {
            // Reserve referenced ids so generated codes cannot clash with
            // them, even when they are not defined on this page.
            var it = std.mem.tokenizeAny(u8, value, " \t\r\n\x0c\x0b");
            while (it.next()) |token| {
                if (token.len > 1 and token[0] == '#') {
                    try mapping.reserveName(token[1..]);
                } else {
                    try mapping.reserveName(token);
                }
            }
        } else if (std.ascii.eqlIgnoreCase(name, "href") or std.ascii.eqlIgnoreCase(name, "xlink:href") or std.ascii.eqlIgnoreCase(name, "usemap")) {
            // Reserve the fragment id referenced by href/usemap.
            const hash = std.mem.indexOfScalar(u8, value, '#');
            if (hash) |h| {
                if (h + 1 < value.len) try mapping.reserveName(value[h + 1 ..]);
            }
        }
    }
}

pub fn rewriteHtml(allocator: Allocator, src: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < src.len) {
        const lt = std.mem.indexOfScalarPos(u8, src, i, '<') orelse {
            try out.appendSlice(allocator, src[i..]);
            break;
        };
        if (lt > i) {
            try out.appendSlice(allocator, src[i..lt]);
            i = lt;
        }
        if (std.mem.startsWith(u8, src[i..], "<!--")) {
            const end = std.mem.indexOfPos(u8, src, i + 4, "-->") orelse src.len;
            const stop = if (end + 3 <= src.len) end + 3 else src.len;
            try out.appendSlice(allocator, src[i..stop]);
            i = stop;
            continue;
        }
        if (std.mem.startsWith(u8, src[i..], "<![CDATA[")) {
            const end = std.mem.indexOfPos(u8, src, i + 9, "]]>") orelse src.len;
            const stop = if (end + 3 <= src.len) end + 3 else src.len;
            try out.appendSlice(allocator, src[i..stop]);
            i = stop;
            continue;
        }
        if (std.mem.startsWith(u8, src[i..], "<!") or std.mem.startsWith(u8, src[i..], "<?")) {
            const end = std.mem.indexOfScalarPos(u8, src, i, '>') orelse src.len;
            const stop = if (end < src.len) end + 1 else src.len;
            try out.appendSlice(allocator, src[i..stop]);
            i = stop;
            continue;
        }
        if (std.mem.startsWith(u8, src[i..], "</")) {
            const end = std.mem.indexOfScalarPos(u8, src, i, '>') orelse src.len;
            const stop = if (end < src.len) end + 1 else src.len;
            try out.appendSlice(allocator, src[i..stop]);
            i = stop;
            continue;
        }
        if (i + 1 >= src.len or !isTagNameStart(src[i + 1])) {
            try out.append(allocator, '<');
            i += 1;
            continue;
        }
        const tag_end = findTagEnd(src, i) orelse {
            try out.appendSlice(allocator, src[i..]);
            break;
        };
        const tag = src[i..tag_end];
        const rewritten_tag = try rewriteTag(allocator, tag, mapping);
        defer allocator.free(rewritten_tag);
        try out.appendSlice(allocator, rewritten_tag);
        i = tag_end;

        const name = tagNameOf(tag);
        const self_closing = tag.len >= 2 and tag[tag.len - 2] == '/';
        if (!self_closing and eqlCi(name, "script")) {
            const close = indexOfTagCi(src, i, "</script>") orelse src.len;
            const body = src[i..close];
            const rewritten_body = try rewriteScriptBody(allocator, tag, body, mapping);
            defer allocator.free(rewritten_body);
            try out.appendSlice(allocator, rewritten_body);
            if (close < src.len) {
                const stop = @min(close + 9, src.len);
                try out.appendSlice(allocator, src[close..stop]);
                i = stop;
            } else i = src.len;
            continue;
        }
        if (!self_closing and eqlCi(name, "style")) {
            const close = indexOfTagCi(src, i, "</style>") orelse src.len;
            const rewritten_body = try rewriteCss(allocator, src[i..close], mapping);
            defer allocator.free(rewritten_body);
            try out.appendSlice(allocator, rewritten_body);
            if (close < src.len) {
                const stop = @min(close + 8, src.len);
                try out.appendSlice(allocator, src[close..stop]);
                i = stop;
            } else i = src.len;
            continue;
        }
        if (!self_closing and (eqlCi(name, "textarea") or eqlCi(name, "title"))) {
            const close_tag = if (eqlCi(name, "textarea")) "</textarea>" else "</title>";
            const close = indexOfTagCi(src, i, close_tag) orelse src.len;
            try out.appendSlice(allocator, src[i..close]);
            if (close < src.len) {
                const stop = @min(close + close_tag.len, src.len);
                try out.appendSlice(allocator, src[close..stop]);
                i = stop;
            } else i = src.len;
            continue;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (eqlCi(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn rewriteScriptBody(allocator: Allocator, tag: []const u8, body: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    const script_type = attrValueOf(tag, "type") orelse "";
    if (script_type.len > 0) {
        const is_js = containsIgnoreCase(script_type, "javascript") or eqlCi(script_type, "module");
        if (!is_js) return allocator.dupe(u8, body);
    }
    return rewriteJs(allocator, body, mapping);
}

fn attrValueOf(tag: []const u8, wanted: []const u8) ?[]const u8 {
    var i: usize = 1;
    while (i < tag.len and isTagNameChar(tag[i])) i += 1;
    while (i < tag.len) {
        while (i < tag.len and isHtmlSpace(tag[i])) i += 1;
        if (i >= tag.len or tag[i] == '>' or tag[i] == '/') break;
        const name_start = i;
        while (i < tag.len and !isHtmlSpace(tag[i]) and tag[i] != '=' and tag[i] != '>' and tag[i] != '/') i += 1;
        const name = tag[name_start..i];
        while (i < tag.len and isHtmlSpace(tag[i])) i += 1;
        if (i >= tag.len or tag[i] != '=') continue;
        i += 1;
        while (i < tag.len and isHtmlSpace(tag[i])) i += 1;
        if (i >= tag.len) break;
        var value: []const u8 = "";
        if (tag[i] == '"' or tag[i] == '\'') {
            const quote = tag[i];
            i += 1;
            const start = i;
            while (i < tag.len and tag[i] != quote) i += 1;
            value = tag[start..i];
            if (i < tag.len) i += 1;
        } else {
            const start = i;
            while (i < tag.len and !isHtmlSpace(tag[i]) and tag[i] != '>') i += 1;
            value = tag[start..i];
        }
        if (std.ascii.eqlIgnoreCase(name, wanted)) return value;
    }
    return null;
}

fn rewriteTag(allocator: Allocator, tag: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (tag.len == 0 or tag[0] != '<') return allocator.dupe(u8, tag);
    try out.append(allocator, '<');
    var i: usize = 1;
    const name_start = i;
    while (i < tag.len and isTagNameChar(tag[i])) i += 1;
    try out.appendSlice(allocator, tag[name_start..i]);
    while (i < tag.len) {
        while (i < tag.len and isHtmlSpace(tag[i])) {
            try out.append(allocator, tag[i]);
            i += 1;
        }
        if (i >= tag.len) break;
        if (tag[i] == '>') {
            try out.append(allocator, '>');
            i += 1;
            break;
        }
        if (tag[i] == '/' and i + 1 < tag.len and tag[i + 1] == '>') {
            try out.appendSlice(allocator, "/>");
            i += 2;
            break;
        }
        const attr_start = i;
        while (i < tag.len and !isHtmlSpace(tag[i]) and tag[i] != '=' and tag[i] != '>' and tag[i] != '/') i += 1;
        if (i == attr_start) {
            try out.append(allocator, tag[i]);
            i += 1;
            continue;
        }
        const attr_name = tag[attr_start..i];
        try out.appendSlice(allocator, attr_name);
        const ws_start = i;
        while (i < tag.len and isHtmlSpace(tag[i])) i += 1;
        if (i < tag.len and tag[i] == '=') {
            try out.appendSlice(allocator, tag[ws_start..i]);
            try out.append(allocator, '=');
            i += 1;
            const ws2_start = i;
            while (i < tag.len and isHtmlSpace(tag[i])) i += 1;
            try out.appendSlice(allocator, tag[ws2_start..i]);
            if (i < tag.len and (tag[i] == '"' or tag[i] == '\'')) {
                const quote = tag[i];
                try out.append(allocator, quote);
                i += 1;
                const val_start = i;
                while (i < tag.len and tag[i] != quote) i += 1;
                const rewritten = try rewriteAttrValue(allocator, attr_name, tag[val_start..i], mapping);
                defer allocator.free(rewritten);
                try out.appendSlice(allocator, rewritten);
                if (i < tag.len) {
                    try out.append(allocator, quote);
                    i += 1;
                }
            } else {
                const val_start = i;
                while (i < tag.len and !isHtmlSpace(tag[i]) and tag[i] != '>') i += 1;
                const rewritten = try rewriteAttrValue(allocator, attr_name, tag[val_start..i], mapping);
                defer allocator.free(rewritten);
                try out.appendSlice(allocator, rewritten);
            }
        } else {
            try out.appendSlice(allocator, tag[ws_start..i]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn isIdrefAttr(name: []const u8) bool {
    const list = [_][]const u8{
        "for",             "form",             "list",              "headers",       "itemref",
        "aria-labelledby", "aria-describedby", "aria-controls",     "aria-owns",     "aria-activedescendant",
        "aria-flowto",     "aria-details",     "aria-errormessage", "popovertarget", "commandfor",
    };
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(name, item)) return true;
    }
    return false;
}

fn rewriteAttrValue(allocator: Allocator, name: []const u8, value: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    if (std.ascii.eqlIgnoreCase(name, "class")) return rewriteClassList(allocator, value, mapping);
    if (std.ascii.eqlIgnoreCase(name, "id")) return rewriteId(allocator, value, mapping);
    if (isIdrefAttr(name)) return rewriteIdref(allocator, value, mapping);
    if (std.ascii.eqlIgnoreCase(name, "href") or std.ascii.eqlIgnoreCase(name, "xlink:href") or std.ascii.eqlIgnoreCase(name, "usemap")) {
        return rewriteFragment(allocator, value, mapping);
    }
    if (std.ascii.eqlIgnoreCase(name, "style")) return rewriteCssValueString(allocator, value, mapping);
    if (std.ascii.eqlIgnoreCase(name, "srcdoc")) return rewriteHtml(allocator, value, mapping);
    if (name.len >= 2 and std.ascii.eqlIgnoreCase(name[0..2], "on")) return rewriteJsCore(allocator, value, mapping, false);
    return allocator.dupe(u8, value);
}

fn rewriteClassList(allocator: Allocator, value: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < value.len) {
        if (isHtmlSpace(value[i])) {
            try out.append(allocator, value[i]);
            i += 1;
            continue;
        }
        const start = i;
        while (i < value.len and !isHtmlSpace(value[i])) i += 1;
        const token = value[start..i];
        if (mapping.get(token)) |code| {
            try out.appendSlice(allocator, code);
        } else {
            try out.appendSlice(allocator, token);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn rewriteId(allocator: Allocator, value: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    if (mapping.get(value)) |code| return allocator.dupe(u8, code);
    return allocator.dupe(u8, value);
}

fn rewriteIdref(allocator: Allocator, value: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < value.len) {
        if (isHtmlSpace(value[i])) {
            try out.append(allocator, value[i]);
            i += 1;
            continue;
        }
        const start = i;
        while (i < value.len and !isHtmlSpace(value[i])) i += 1;
        const token = value[start..i];
        if (token.len > 1 and token[0] == '#') {
            if (mapping.get(token[1..])) |code| {
                try out.append(allocator, '#');
                try out.appendSlice(allocator, code);
                continue;
            }
        }
        if (mapping.get(token)) |code| {
            try out.appendSlice(allocator, code);
        } else {
            try out.appendSlice(allocator, token);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn rewriteFragment(allocator: Allocator, value: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    const hash = std.mem.indexOfScalar(u8, value, '#') orelse return allocator.dupe(u8, value);
    const fragment = value[hash + 1 ..];
    const code = mapping.get(fragment) orelse return allocator.dupe(u8, value);
    return std.fmt.allocPrint(allocator, "{s}#{s}", .{ value[0..hash], code });
}

pub fn rewriteAsset(allocator: Allocator, path: []const u8, contents: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm")) {
        return rewriteHtml(allocator, contents, mapping);
    }
    if (std.ascii.eqlIgnoreCase(ext, ".css")) return rewriteCss(allocator, contents, mapping);
    if (std.ascii.eqlIgnoreCase(ext, ".js")) return rewriteJs(allocator, contents, mapping);
    return allocator.dupe(u8, contents);
}

// --- JavaScript tokenizer and rewriter ------------------------------------

const TokKind = enum { ident, string, template, number, regex, punct };

const Token = struct {
    kind: TokKind,
    start: usize,
    end: usize,
    has_expr: bool = false,
};

const Mark = enum { none, skip, class_list, id, idref, fragment, selector, html, css_value, js };

fn isJsSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0c' or c == '\x0b';
}

fn isJsIdStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn isJsIdChar(c: u8) bool {
    return isJsIdStart(c) or std.ascii.isDigit(c);
}

fn jsStringEnd(src: []const u8, start: usize) usize {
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

fn jsRegexEnd(src: []const u8, start: usize) usize {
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
            while (i < src.len and isJsIdChar(src[i])) i += 1;
            return i;
        } else if (c == '\n') {
            return i;
        }
        i += 1;
    }
    return src.len;
}

fn jsTemplateEnd(src: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < src.len) {
        const c = src[i];
        if (c == '\\') {
            i += 2;
            continue;
        }
        if (c == '`') return i + 1;
        if (c == '$' and i + 1 < src.len and src[i + 1] == '{') {
            i = jsTemplateExprEnd(src, i + 1);
            continue;
        }
        i += 1;
    }
    return src.len;
}

fn jsTemplateExprEnd(src: []const u8, start: usize) usize {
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
        if (c == '\'' or c == '"') {
            i = jsStringEnd(src, i);
            continue;
        }
        if (c == '`') {
            i = jsTemplateEnd(src, i);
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

fn templateHasExpr(raw: []const u8) bool {
    var i: usize = 1;
    while (i + 1 < raw.len) : (i += 1) {
        if (raw[i] == '\\') {
            i += 1;
            continue;
        }
        if (raw[i] == '$' and raw[i + 1] == '{') return true;
    }
    return false;
}

fn jsOpLen(src: []const u8) usize {
    const ops = [_][]const u8{
        ">>>=", "===", "!==", "**=", "&&=", "||=", "??=", ">>>", "...",
        "=>",   "==",  "!=",  "<=",  ">=",  "+=",  "-=",  "*=",  "/=",
        "%=",   "&=",  "|=",  "^=",  "&&",  "||",  "??",  "?.",  "++",
        "--",   "**",  "<<",  ">>",
    };
    for (ops) |op| {
        if (std.mem.startsWith(u8, src, op)) return op.len;
    }
    return 1;
}

fn expectsValue(word: []const u8) bool {
    const list = [_][]const u8{
        "return", "typeof", "instanceof", "in",   "of",   "new",
        "delete", "void",   "do",         "else", "case", "throw",
        "yield",  "await",
    };
    for (list) |item| {
        if (std.mem.eql(u8, word, item)) return true;
    }
    return false;
}

fn isBlockKeyword(word: []const u8) bool {
    const list = [_][]const u8{ "if", "for", "while", "switch", "catch", "with" };
    for (list) |item| {
        if (std.mem.eql(u8, word, item)) return true;
    }
    return false;
}

fn jsRegexAllowed(src: []const u8, last: ?Token, close_paren_iflike: bool) bool {
    const tok = last orelse return true;
    switch (tok.kind) {
        .ident => return expectsValue(src[tok.start..tok.end]),
        .number, .string, .template, .regex => return false,
        .punct => {
            const text = src[tok.start..tok.end];
            if (std.mem.eql(u8, text, ")")) return close_paren_iflike;
            if (std.mem.eql(u8, text, "]") or std.mem.eql(u8, text, "}")) return false;
            if (std.mem.eql(u8, text, "++") or std.mem.eql(u8, text, "--")) return false;
            return true;
        },
    }
}

fn tokenizeJs(allocator: Allocator, src: []const u8) ![]Token {
    var toks: std.ArrayList(Token) = .empty;
    errdefer toks.deinit(allocator);
    var i: usize = 0;
    var last: ?Token = null;
    var close_paren_iflike = false;
    var paren_stack: [256]bool = undefined;
    var paren_len: usize = 0;

    while (i < src.len) {
        const c = src[i];
        if (isJsSpace(c)) {
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const closed = std.mem.indexOfPos(u8, src, i + 2, "*/");
            i = if (closed) |at| at + 2 else src.len;
            continue;
        }
        if (c == '\'' or c == '"') {
            const end = jsStringEnd(src, i);
            const tok = Token{ .kind = .string, .start = i, .end = end };
            try toks.append(allocator, tok);
            last = tok;
            close_paren_iflike = false;
            i = end;
            continue;
        }
        if (c == '`') {
            const end = jsTemplateEnd(src, i);
            const tok = Token{ .kind = .template, .start = i, .end = end, .has_expr = templateHasExpr(src[i..end]) };
            try toks.append(allocator, tok);
            last = tok;
            close_paren_iflike = false;
            i = end;
            continue;
        }
        if (c == '/' and jsRegexAllowed(src, last, close_paren_iflike)) {
            const end = jsRegexEnd(src, i);
            const tok = Token{ .kind = .regex, .start = i, .end = end };
            try toks.append(allocator, tok);
            last = tok;
            close_paren_iflike = false;
            i = end;
            continue;
        }
        if (isJsIdStart(c)) {
            const start = i;
            i += 1;
            while (i < src.len and isJsIdChar(src[i])) i += 1;
            const tok = Token{ .kind = .ident, .start = start, .end = i };
            try toks.append(allocator, tok);
            last = tok;
            close_paren_iflike = false;
            continue;
        }
        if (std.ascii.isDigit(c) or (c == '.' and i + 1 < src.len and std.ascii.isDigit(src[i + 1]))) {
            const start = i;
            i += 1;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '.' or src[i] == '_')) i += 1;
            const tok = Token{ .kind = .number, .start = start, .end = i };
            try toks.append(allocator, tok);
            last = tok;
            close_paren_iflike = false;
            continue;
        }
        const start = i;
        const op_len = jsOpLen(src[i..]);
        i += op_len;
        const text = src[start..i];
        if (std.mem.eql(u8, text, "(")) {
            const iflike = last != null and last.?.kind == .ident and isBlockKeyword(src[last.?.start..last.?.end]);
            if (paren_len < paren_stack.len) {
                paren_stack[paren_len] = iflike;
                paren_len += 1;
            }
        } else if (std.mem.eql(u8, text, ")")) {
            if (paren_len > 0) {
                paren_len -= 1;
                close_paren_iflike = paren_stack[paren_len];
            } else close_paren_iflike = false;
        }
        const tok = Token{ .kind = .punct, .start = start, .end = i };
        try toks.append(allocator, tok);
        last = tok;
        if (!std.mem.eql(u8, text, ")")) close_paren_iflike = false;
    }
    return toks.toOwnedSlice(allocator);
}

fn tokText(src: []const u8, tok: Token) []const u8 {
    return src[tok.start..tok.end];
}

fn isPunct(src: []const u8, tok: Token, text: []const u8) bool {
    return tok.kind == .punct and std.mem.eql(u8, tokText(src, tok), text);
}

fn isIdent(src: []const u8, tok: Token, text: []const u8) bool {
    return tok.kind == .ident and std.mem.eql(u8, tokText(src, tok), text);
}

fn isComparison(text: []const u8) bool {
    const list = [_][]const u8{ "===", "==", "!==", "!=", "<", ">", "<=", ">=" };
    for (list) |op| {
        if (std.mem.eql(u8, text, op)) return true;
    }
    return false;
}

fn markToken(toks: []const Token, marks: []Mark, idx: usize, mark: Mark) void {
    if (idx >= toks.len) return;
    const tok = toks[idx];
    if (tok.kind != .string and !(tok.kind == .template and !tok.has_expr)) return;
    if (marks[idx] == .none or (marks[idx] == .skip and mark != .skip)) marks[idx] = mark;
}

fn decodeJsString(allocator: Allocator, raw: []const u8, quote: u8) Allocator.Error![]u8 {
    _ = quote;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '\\') {
            try out.append(allocator, raw[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= raw.len) break;
        const c = raw[i];
        i += 1;
        switch (c) {
            'n' => try out.append(allocator, '\n'),
            'r' => try out.append(allocator, '\r'),
            't' => try out.append(allocator, '\t'),
            'b' => try out.append(allocator, '\x08'),
            'f' => try out.append(allocator, '\x0c'),
            'v' => try out.append(allocator, '\x0b'),
            '0' => try out.append(allocator, 0),
            '\\' => try out.append(allocator, '\\'),
            '\'' => try out.append(allocator, '\''),
            '"' => try out.append(allocator, '"'),
            '`' => try out.append(allocator, '`'),
            '\n' => {},
            '\r' => {
                if (i < raw.len and raw[i] == '\n') i += 1;
            },
            'x' => {
                if (i + 2 <= raw.len and isHexDigit(raw[i]) and isHexDigit(raw[i + 1])) {
                    const value: u8 = @intCast(hexValue(raw[i]) * 16 + hexValue(raw[i + 1]));
                    try out.append(allocator, value);
                    i += 2;
                } else try out.append(allocator, 'x');
            },
            'u' => {
                if (i < raw.len and raw[i] == '{') {
                    i += 1;
                    var cp: u32 = 0;
                    while (i < raw.len and raw[i] != '}') : (i += 1) {
                        if (!isHexDigit(raw[i])) break;
                        cp = cp * 16 + hexValue(raw[i]);
                    }
                    if (i < raw.len and raw[i] == '}') i += 1;
                    const safe: u21 = @intCast(if (cp > 0x10ffff) 0xfffd else cp);
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(safe, &buf) catch 0;
                    try out.appendSlice(allocator, buf[0..len]);
                } else if (i + 4 <= raw.len and isHexDigit(raw[i]) and isHexDigit(raw[i + 1]) and isHexDigit(raw[i + 2]) and isHexDigit(raw[i + 3])) {
                    const cp: u32 = hexValue(raw[i]) * 4096 + hexValue(raw[i + 1]) * 256 + hexValue(raw[i + 2]) * 16 + hexValue(raw[i + 3]);
                    i += 4;
                    const safe: u21 = @intCast(if (cp > 0x10ffff) 0xfffd else cp);
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(safe, &buf) catch 0;
                    try out.appendSlice(allocator, buf[0..len]);
                } else try out.append(allocator, 'u');
            },
            else => try out.append(allocator, c),
        }
    }
    return out.toOwnedSlice(allocator);
}

fn encodeJsString(allocator: Allocator, out: *std.ArrayList(u8), value: []const u8, quote: u8) !void {
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        const c = value[i];
        if (c == '\\') {
            try out.appendSlice(allocator, "\\\\");
        } else if (c == quote) {
            try out.append(allocator, '\\');
            try out.append(allocator, quote);
        } else if (c == '\n') {
            try out.appendSlice(allocator, "\\n");
        } else if (c == '\r') {
            try out.appendSlice(allocator, "\\r");
        } else if (c == '\t') {
            try out.appendSlice(allocator, "\\t");
        } else if (c == '\x08') {
            try out.appendSlice(allocator, "\\b");
        } else if (c == '\x0c') {
            try out.appendSlice(allocator, "\\f");
        } else if (c < 0x20) {
            var buf: [6]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "\\x{x:0>2}", .{c}) catch unreachable;
            try out.appendSlice(allocator, text);
        } else if (quote == '`' and c == '$' and i + 1 < value.len and value[i + 1] == '{') {
            try out.appendSlice(allocator, "\\$");
        } else {
            try out.append(allocator, c);
        }
    }
}

fn isIdrefProperty(name: []const u8) bool {
    const list = [_][]const u8{
        "htmlFor",        "form",             "list",             "headers",        "itemRef",
        "ariaLabelledby", "ariaDescribedby",  "ariaControls",     "ariaOwns",       "ariaActivedescendant",
        "ariaFlowto",     "ariaDetails",      "ariaErrormessage", "ariaLabelledBy", "ariaDescribedBy",
        "ariaFlowTo",     "ariaErrorMessage",
    };
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(name, item)) return true;
    }
    return false;
}

fn isFragmentProperty(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "href") or std.ascii.eqlIgnoreCase(name, "useMap") or std.ascii.eqlIgnoreCase(name, "xlinkHref");
}

fn isNonClassProperty(name: []const u8) bool {
    const list = [_][]const u8{
        "textContent",     "innerText",        "title",                "value",               "placeholder",         "alt",
        "ariaLabel",       "src",              "action",               "method",              "target",              "rel",
        "type",            "name",             "role",                 "tabIndex",            "download",            "accept",
        "autocomplete",    "content",          "lang",                 "dir",                 "draggable",           "spellcheck",
        "translate",       "contentEditable",  "inputMode",            "enterKeyHint",        "autofocus",           "disabled",
        "checked",         "selected",         "readOnly",             "required",            "multiple",            "min",
        "max",             "step",             "pattern",              "minLength",           "maxLength",           "rows",
        "cols",            "wrap",             "size",                 "srcset",              "sizes",               "loading",
        "decoding",        "referrerPolicy",   "crossOrigin",          "integrity",           "as",                  "media",
        "charset",         "coords",           "shape",                "isMap",               "width",               "height",
        "viewBox",         "fill",             "stroke",               "d",                   "cx",                  "cy",
        "r",               "x",                "y",                    "x1",                  "y1",                  "x2",
        "y2",              "points",           "transform",            "opacity",             "offset",              "stopColor",
        "strokeWidth",     "strokeLinecap",    "strokeLinejoin",       "ariaHidden",          "ariaExpanded",        "ariaPressed",
        "ariaSelected",    "ariaChecked",      "ariaDisabled",         "ariaBusy",            "ariaCurrent",         "ariaLive",
        "ariaAtomic",      "ariaRelevant",     "ariaModal",            "ariaMultiLine",       "ariaMultiSelectable", "ariaOrientation",
        "ariaPlaceholder", "ariaReadOnly",     "ariaRequired",         "ariaSort",            "ariaValueMax",        "ariaValueMin",
        "ariaValueNow",    "ariaValueText",    "ariaKeyShortcuts",     "ariaRoledescription", "ariaBraillelabel",    "ariaBrailleRoleDescription",
        "ariaColCount",    "ariaColIndex",     "ariaColSpan",          "ariaRowCount",        "ariaRowIndex",        "ariaRowSpan",
        "ariaPosInSet",    "ariaSetSize",      "ariaLevel",            "ariaDropEffect",      "ariaGrabbed",         "ariaInvalid",
        "ariaDescription", "ariaErrorMessage", "ariaDetails",          "ariaFlowTo",          "ariaLabelledBy",      "ariaDescribedBy",
        "ariaControls",    "ariaOwns",         "ariaActivedescendant", "ariaErrormessage",
    };
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(name, item)) return true;
    }
    return false;
}

fn isSkipCall(name: []const u8) bool {
    const list = [_][]const u8{
        "alert",                "confirm",               "prompt",                 "fetch",                  "setTimeout",           "setInterval",
        "clearTimeout",         "clearInterval",         "addEventListener",       "removeEventListener",    "dispatchEvent",        "matchMedia",
        "getComputedStyle",     "requestAnimationFrame", "cancelAnimationFrame",   "queueMicrotask",         "postMessage",          "open",
        "close",                "print",                 "focus",                  "blur",                   "scrollTo",             "scrollBy",
        "scroll",               "moveTo",                "moveBy",                 "resizeTo",               "resizeBy",             "getSelection",
        "createElement",        "createTextNode",        "createComment",          "createDocumentFragment", "createAttribute",      "createEvent",
        "getElementsByTagName", "getElementsByName",     "getElementsByTagNameNS", "removeAttribute",        "hasAttribute",         "toggleAttribute",
        "getAttributeNames",    "getAttributeNode",      "setAttributeNode",       "removeAttributeNode",    "log",                  "warn",
        "error",                "info",                  "debug",                  "trace",                  "table",                "dir",
        "assert",               "count",                 "time",                   "timeEnd",                "group",                "groupEnd",
        "clear",                "parse",                 "stringify",              "getItem",                "setItem",              "removeItem",
        "key",                  "pushState",             "replaceState",           "go",                     "back",                 "forward",
        "assign",               "replace",               "reload",                 "encodeURI",              "decodeURI",            "encodeURIComponent",
        "decodeURIComponent",   "parseInt",              "parseFloat",             "isNaN",                  "isFinite",             "atob",
        "btoa",                 "require",               "eval",                   "Function",               "URL",                  "URLSearchParams",
        "Event",                "CustomEvent",           "Error",                  "RegExp",                 "Date",                 "Map",
        "Set",                  "WeakMap",               "WeakSet",                "Promise",                "Array",                "Object",
        "String",               "Number",                "Boolean",                "Math",                   "JSON",                 "Intl",
        "Reflect",              "Proxy",                 "Symbol",                 "BigInt",                 "Blob",                 "File",
        "FileReader",           "FormData",              "Headers",                "Request",                "Response",             "Image",
        "Audio",                "Worker",                "WebSocket",              "MutationObserver",       "IntersectionObserver", "ResizeObserver",
        "PerformanceObserver",  "DOMParser",             "XMLSerializer",          "TextEncoder",            "TextDecoder",          "AbortController",
        "AbortSignal",          "CSS",
    };
    for (list) |item| {
        if (std.mem.eql(u8, name, item)) return true;
    }
    return false;
}

fn isIdrefAttrName(name: []const u8) bool {
    return isIdrefAttr(name);
}

fn markDirectCallArgs(src: []const u8, toks: []const Token, marks: []Mark, open: usize, close: usize, mark: Mark, max_args: usize) void {
    var depth: usize = 0;
    var arg_no: usize = 0;
    var j = open + 1;
    while (j < close) : (j += 1) {
        const tok = toks[j];
        if (tok.kind == .punct) {
            const text = tokText(src, tok);
            if (text.len == 1 and (text[0] == '(' or text[0] == '[' or text[0] == '{')) {
                depth += 1;
                continue;
            }
            if (text.len == 1 and (text[0] == ')' or text[0] == ']' or text[0] == '}')) {
                if (depth > 0) depth -= 1;
                continue;
            }
            if (depth == 0 and std.mem.eql(u8, text, ",")) {
                arg_no += 1;
                continue;
            }
        }
        if (depth == 0 and arg_no < max_args and (tok.kind == .string or (tok.kind == .template and !tok.has_expr))) {
            const prev_ok = j == open + 1 or isPunct(src, toks[j - 1], ",");
            const next_ok = j + 1 == close or isPunct(src, toks[j + 1], ",");
            if (prev_ok and next_ok) markToken(toks, marks, j, mark);
        }
    }
}

fn markSkipCallArgs(src: []const u8, toks: []const Token, marks: []Mark, open: usize, close: usize) void {
    var depth: usize = 0;
    var j = open + 1;
    while (j < close) : (j += 1) {
        const tok = toks[j];
        if (tok.kind == .punct) {
            const text = tokText(src, tok);
            if (text.len == 1 and (text[0] == '(' or text[0] == '[' or text[0] == '{')) {
                depth += 1;
                continue;
            }
            if (text.len == 1 and (text[0] == ')' or text[0] == ']' or text[0] == '}')) {
                if (depth > 0) depth -= 1;
                continue;
            }
        }
        if (depth == 0 and (tok.kind == .string or (tok.kind == .template and !tok.has_expr))) {
            const prev_ok = j == open + 1 or isPunct(src, toks[j - 1], ",");
            const next_ok = j + 1 == close or isPunct(src, toks[j + 1], ",");
            if (prev_ok and next_ok) markToken(toks, marks, j, .skip);
        }
    }
}

const Wrap = struct {
    start: usize,
    end: usize,
    mark: Mark,
    spread: bool = false,
};

fn isStaticStringTok(tok: Token) bool {
    return tok.kind == .string or (tok.kind == .template and !tok.has_expr);
}

fn wrapPrefix(mark: Mark) []const u8 {
    return switch (mark) {
        .class_list => "__norsaMangle.c(",
        .id => "__norsaMangle.i(",
        .selector => "__norsaMangle.q(",
        .html => "__norsaMangle.h(",
        else => "",
    };
}

fn gapHasNewline(src: []const u8, from: usize, to: usize) bool {
    if (from >= to or to > src.len) return false;
    return std.mem.indexOfAny(u8, src[from..to], "\r\n") != null;
}

fn canEndJsExpr(src: []const u8, tok: Token) bool {
    return switch (tok.kind) {
        .ident, .string, .template, .number, .regex => true,
        .punct => blk: {
            const text = tokText(src, tok);
            break :blk std.mem.eql(u8, text, ")") or std.mem.eql(u8, text, "]") or
                std.mem.eql(u8, text, "}") or std.mem.eql(u8, text, "++") or
                std.mem.eql(u8, text, "--");
        },
    };
}

fn continuesJsExpr(src: []const u8, tok: Token) bool {
    if (tok.kind != .punct) return false;
    const text = tokText(src, tok);
    const ops = [_][]const u8{
        ".",  "?.", "(",  "[",  "+",  "-",  "*",  "/",  "%",  "**",  "?",   ":",
        "&&", "||", "??", "=",  "+=", "-=", "*=", "/=", "%=", "===", "==",  "!==",
        "!=", "<",  ">",  "<=", ">=", "&",  "|",  "^",  "<<", ">>",  ">>>", "=>",
        ",",
    };
    for (ops) |op| {
        if (std.mem.eql(u8, text, op)) return true;
    }
    return false;
}

/// Last token index of a JavaScript expression that starts at `start`.
fn jsExprEnd(src: []const u8, toks: []const Token, start: usize) usize {
    if (start >= toks.len) return start;
    var depth: usize = 0;
    var i = start;
    while (i < toks.len) : (i += 1) {
        if (i > start and depth == 0 and gapHasNewline(src, toks[i - 1].end, toks[i].start)) {
            if (canEndJsExpr(src, toks[i - 1]) and !continuesJsExpr(src, toks[i])) break;
        }
        const tok = toks[i];
        if (tok.kind == .punct) {
            const text = tokText(src, tok);
            if (text.len == 1) {
                const c = text[0];
                if (c == '(' or c == '[' or c == '{') {
                    depth += 1;
                    continue;
                }
                if (c == ')' or c == ']' or c == '}') {
                    if (depth == 0) break;
                    depth -= 1;
                    continue;
                }
                if (depth == 0 and (c == ';' or c == ',')) break;
            }
        }
    }
    return if (i > start) i - 1 else start;
}

const TokRange = struct { start: usize, end: usize };

fn jsArgRange(src: []const u8, toks: []const Token, open: usize, close: usize, wanted: usize) ?TokRange {
    if (open + 1 >= close) return null;
    var depth: usize = 0;
    var arg_no: usize = 0;
    var start = open + 1;
    var j = open + 1;
    while (j < close) : (j += 1) {
        const tok = toks[j];
        if (tok.kind == .punct) {
            const text = tokText(src, tok);
            if (text.len == 1) {
                const c = text[0];
                if (c == '(' or c == '[' or c == '{') {
                    depth += 1;
                    continue;
                }
                if (c == ')' or c == ']' or c == '}') {
                    if (depth > 0) depth -= 1;
                    continue;
                }
                if (depth == 0 and c == ',') {
                    if (arg_no == wanted) return .{ .start = start, .end = j - 1 };
                    arg_no += 1;
                    start = j + 1;
                }
            }
        }
    }
    if (arg_no == wanted) return .{ .start = start, .end = close - 1 };
    return null;
}

/// Mark a literal in an explicit class/id context. If the expression is
/// dynamic, wrap it with the small runtime mapper so variables, ternaries and
/// template strings are mapped at runtime instead of guessing their values.
fn markExprRange(allocator: Allocator, src: []const u8, toks: []const Token, marks: []Mark, wraps: *std.ArrayList(Wrap), start: usize, end: usize, mark: Mark, allow_runtime: bool) Allocator.Error!void {
    if (start >= toks.len or end >= toks.len or start > end) return;
    if (mark == .none or mark == .skip) return;
    if (start == end and isStaticStringTok(toks[start])) {
        markToken(toks, marks, start, mark);
        return;
    }
    const runtime = allow_runtime and (mark == .class_list or mark == .id or mark == .selector or mark == .html);
    if (runtime) {
        const spread = toks[start].kind == .punct and std.mem.eql(u8, tokText(src, toks[start]), "...");
        try wraps.append(allocator, .{ .start = start, .end = end, .mark = mark, .spread = spread and mark == .class_list });
        return;
    }
    // Non-runtime contexts (HTML, CSS values, JS strings): rewrite only the
    // string literals inside the expression. Text without matching names is
    // left alone.
    var j = start;
    while (j <= end) : (j += 1) {
        if (isStaticStringTok(toks[j])) markToken(toks, marks, j, mark);
    }
}

fn markArgExpr(allocator: Allocator, src: []const u8, toks: []const Token, marks: []Mark, wraps: *std.ArrayList(Wrap), open: usize, close: usize, arg_no: usize, mark: Mark, allow_runtime: bool) Allocator.Error!void {
    const range = jsArgRange(src, toks, open, close, arg_no) orelse return;
    try markExprRange(allocator, src, toks, marks, wraps, range.start, range.end, mark, allow_runtime);
}

fn markAllArgExprs(allocator: Allocator, src: []const u8, toks: []const Token, marks: []Mark, wraps: *std.ArrayList(Wrap), open: usize, close: usize, mark: Mark, allow_runtime: bool) Allocator.Error!void {
    if (open + 1 >= close) return;
    var depth: usize = 0;
    var start = open + 1;
    var j = open + 1;
    while (j < close) : (j += 1) {
        const tok = toks[j];
        if (tok.kind == .punct) {
            const text = tokText(src, tok);
            if (text.len == 1) {
                const c = text[0];
                if (c == '(' or c == '[' or c == '{') {
                    depth += 1;
                    continue;
                }
                if (c == ')' or c == ']' or c == '}') {
                    if (depth > 0) depth -= 1;
                    continue;
                }
                if (depth == 0 and c == ',') {
                    try markExprRange(allocator, src, toks, marks, wraps, start, j - 1, mark, allow_runtime);
                    start = j + 1;
                }
            }
        }
    }
    try markExprRange(allocator, src, toks, marks, wraps, start, close - 1, mark, allow_runtime);
}

fn markAttrParts(allocator: Allocator, src: []const u8, toks: []const Token, marks: []Mark, wraps: *std.ArrayList(Wrap), open: usize, close: usize, mark: Mark, allow_runtime: bool) Allocator.Error!void {
    if (open + 1 >= close) return;
    var depth: usize = 0;
    var start = open + 1;
    var j = open + 1;
    while (j < close) : (j += 1) {
        const tok = toks[j];
        if (tok.kind == .punct) {
            const text = tokText(src, tok);
            if (text.len == 1) {
                const c = text[0];
                if (c == '(' or c == '[' or c == '{') {
                    depth += 1;
                    continue;
                }
                if (c == ')' or c == ']' or c == '}') {
                    if (depth > 0) depth -= 1;
                    continue;
                }
                if (depth == 0 and c == ',') {
                    try markAttrPart(allocator, src, toks, marks, wraps, start, j - 1, mark, allow_runtime);
                    start = j + 1;
                }
            }
        }
    }
    try markAttrPart(allocator, src, toks, marks, wraps, start, close - 1, mark, allow_runtime);
}

fn markAttrPart(allocator: Allocator, src: []const u8, toks: []const Token, marks: []Mark, wraps: *std.ArrayList(Wrap), start: usize, end: usize, mark: Mark, allow_runtime: bool) Allocator.Error!void {
    if (start > end) return;
    if (start == end and isStaticStringTok(toks[start])) {
        markToken(toks, marks, start, mark);
        return;
    }
    // A template attribute part is usually an arrow thunk: `() => (expr)`.
    // Treat the expression it returns as a value in the attribute context.
    var depth: usize = 0;
    var arrow: ?usize = null;
    for (start..end + 1) |j| {
        const tok = toks[j];
        if (tok.kind == .punct) {
            const text = tokText(src, tok);
            if (text.len == 1 and (text[0] == '(' or text[0] == '[' or text[0] == '{')) {
                depth += 1;
            } else if (text.len == 1 and (text[0] == ')' or text[0] == ']' or text[0] == '}')) {
                if (depth > 0) depth -= 1;
            } else if (depth == 0 and std.mem.eql(u8, text, "=>")) {
                arrow = j;
                break;
            }
        }
    }
    if (arrow) |at| {
        var inner_start = at + 1;
        var inner_end = end;
        if (inner_start <= inner_end and isPunct(src, toks[inner_start], "(")) {
            const m = matchClose(toks, src, inner_start);
            if (m == inner_end) {
                inner_start += 1;
                if (inner_end > 0) inner_end -= 1;
            }
        }
        if (inner_start <= inner_end) {
            try markExprRange(allocator, src, toks, marks, wraps, inner_start, inner_end, mark, allow_runtime);
        }
        return;
    }
    try markExprRange(allocator, src, toks, marks, wraps, start, end, mark, allow_runtime);
}

fn matchClose(toks: []const Token, src: []const u8, open: usize) usize {
    var depth: usize = 0;
    var j = open;
    while (j < toks.len) : (j += 1) {
        const tok = toks[j];
        if (tok.kind != .punct) continue;
        const text = tokText(src, tok);
        if (text.len != 1) continue;
        if (text[0] == '(' or text[0] == '[' or text[0] == '{') {
            depth += 1;
        } else if (text[0] == ')' or text[0] == ']' or text[0] == '}') {
            if (depth == 0) return j;
            depth -= 1;
            if (depth == 0) return j;
        }
    }
    return open;
}

fn appendRuntimeHelper(allocator: Allocator, out: *std.ArrayList(u8), mapping: *const Mapping) !void {
    const map_json = try mapping.writeJson(allocator);
    defer allocator.free(map_json);
    try out.appendSlice(allocator, "(function(g){var m=");
    try out.appendSlice(allocator, map_json);
    try out.appendSlice(allocator, ";var o=Object.prototype.hasOwnProperty;");
    try out.appendSlice(allocator, "function c(v){return String(v==null?\"\":v).replace(/\\S+/g,function(t){return o.call(m,t)?m[t]:t})}");
    try out.appendSlice(allocator, "function a(v){return Array.from(v,function(x){return c(x)})}");
    try out.appendSlice(allocator, "function i(v){return o.call(m,v)?m[v]:v}");
    try out.appendSlice(allocator, "function h(v){var s=String(v);if(typeof document==='undefined'||!document.createElement)return s;var t=document.createElement('template');t.innerHTML=s;var es=t.content.querySelectorAll('[class],[id]');for(var j=0;j<es.length;j++){var e=es[j];if(e.hasAttribute('class'))e.setAttribute('class',c(e.getAttribute('class')));if(e.hasAttribute('id'))e.setAttribute('id',i(e.getAttribute('id')));}return t.innerHTML}");
    try out.appendSlice(allocator, "function q(v){return String(v).replace(/([.#])((?:\\\\.|[A-Za-z0-9_-])+)/g,function(a,p,t){var n=t.replace(/\\\\(.)/g,\"$1\");return p+(o.call(m,n)?m[n]:t)})}");
    try out.appendSlice(allocator, "g.__norsaMangle={c:c,a:a,h:h,i:i,q:q};})(typeof globalThis!==\"undefined\"?globalThis:this);");
}

pub fn rewriteJs(allocator: Allocator, src: []const u8, mapping: *const Mapping) Allocator.Error![]u8 {
    return rewriteJsCore(allocator, src, mapping, true);
}

fn rewriteJsCore(allocator: Allocator, src: []const u8, mapping: *const Mapping, allow_runtime: bool) Allocator.Error![]u8 {
    if (mapping.isEmpty()) return allocator.dupe(u8, src);
    const toks = try tokenizeJs(allocator, src);
    defer allocator.free(toks);
    const marks = try allocator.alloc(Mark, toks.len);
    defer allocator.free(marks);
    @memset(marks, .none);

    const match = try allocator.alloc(usize, toks.len);
    defer allocator.free(match);
    @memset(match, 0);
    {
        var stack: std.ArrayList(usize) = .empty;
        defer stack.deinit(allocator);
        for (toks, 0..) |tok, idx| {
            if (tok.kind != .punct) continue;
            const text = tokText(src, tok);
            if (text.len == 1 and (text[0] == '(' or text[0] == '[' or text[0] == '{')) {
                try stack.append(allocator, idx);
            } else if (text.len == 1 and (text[0] == ')' or text[0] == ']' or text[0] == '}')) {
                if (stack.items.len > 0) {
                    const open = stack.pop().?;
                    match[open] = idx;
                    match[idx] = open;
                }
            }
        }
    }

    var wraps: std.ArrayList(Wrap) = .empty;
    defer wraps.deinit(allocator);

    // Context pass: mark strings that are class/id values by the API they are
    // passed to. Normal text strings are never guessed as classes.
    for (toks, 0..) |tok, i| {
        if (tok.kind != .ident) continue;
        const name = tokText(src, tok);

        // Norsa's template runtime binds dynamic attributes through
        // `__n.attr(id, "class", ["static ", () => (expr)])`. Rewrite only
        // the values in that known attribute context.
        if (std.mem.eql(u8, name, "attr") and i >= 2 and isPunct(src, toks[i - 1], ".") and isIdent(src, toks[i - 2], "__n") and i + 3 < toks.len and isPunct(src, toks[i + 1], "(")) {
            const open = i + 1;
            const close = match[open];
            if (close != 0) {
                const name_range = jsArgRange(src, toks, open, close, 1);
                if (name_range) |nr| {
                    if (nr.start == nr.end and isStaticStringTok(toks[nr.start])) {
                        const first = toks[nr.start];
                        const quote = src[first.start];
                        const raw = src[first.start + 1 .. first.end - 1];
                        const attr = decodeJsString(allocator, raw, quote) catch null;
                        if (attr) |attr_name| {
                            defer allocator.free(attr_name);
                            const mark: Mark = if (std.ascii.eqlIgnoreCase(attr_name, "class"))
                                .class_list
                            else if (std.ascii.eqlIgnoreCase(attr_name, "id"))
                                .id
                            else if (isIdrefAttrName(attr_name))
                                .idref
                            else if (std.ascii.eqlIgnoreCase(attr_name, "style"))
                                .css_value
                            else if (std.ascii.eqlIgnoreCase(attr_name, "href") or std.ascii.eqlIgnoreCase(attr_name, "usemap") or std.ascii.eqlIgnoreCase(attr_name, "xlink:href"))
                                .fragment
                            else if (attr_name.len >= 2 and std.ascii.eqlIgnoreCase(attr_name[0..2], "on"))
                                .js
                            else
                                .skip;
                            if (mark != .skip) {
                                if (jsArgRange(src, toks, open, close, 2)) |vr| {
                                    if (isPunct(src, toks[vr.start], "[") and matchClose(toks, src, vr.start) == vr.end) {
                                        try markAttrParts(allocator, src, toks, marks, &wraps, vr.start, vr.end, mark, allow_runtime);
                                    } else {
                                        try markExprRange(allocator, src, toks, marks, &wraps, vr.start, vr.end, mark, allow_runtime);
                                    }
                                }
                            }
                        }
                    }
                }
            }
            continue;
        }

        if (std.mem.eql(u8, name, "classList") and i >= 1 and isPunct(src, toks[i - 1], ".") and i + 3 < toks.len and isPunct(src, toks[i + 1], ".") and toks[i + 2].kind == .ident and isPunct(src, toks[i + 3], "(")) {
            const method = tokText(src, toks[i + 2]);
            const open = i + 3;
            const close = match[open];
            if (close != 0) {
                if (std.mem.eql(u8, method, "toggle")) {
                    try markArgExpr(allocator, src, toks, marks, &wraps, open, close, 0, .class_list, allow_runtime);
                } else if (std.mem.eql(u8, method, "replace")) {
                    try markArgExpr(allocator, src, toks, marks, &wraps, open, close, 0, .class_list, allow_runtime);
                    try markArgExpr(allocator, src, toks, marks, &wraps, open, close, 1, .class_list, allow_runtime);
                } else if (std.mem.eql(u8, method, "add") or std.mem.eql(u8, method, "remove") or std.mem.eql(u8, method, "contains")) {
                    try markAllArgExprs(allocator, src, toks, marks, &wraps, open, close, .class_list, allow_runtime);
                }
            }
            continue;
        }

        if (std.mem.eql(u8, name, "className") and i >= 1 and isPunct(src, toks[i - 1], ".")) {
            if (i + 2 < toks.len and (isPunct(src, toks[i + 1], "=") or isPunct(src, toks[i + 1], "+=") or isComparison(tokText(src, toks[i + 1])))) {
                const end = jsExprEnd(src, toks, i + 2);
                try markExprRange(allocator, src, toks, marks, &wraps, i + 2, end, .class_list, allow_runtime);
            } else if (i + 4 < toks.len and isPunct(src, toks[i + 1], ".") and toks[i + 2].kind == .ident and (std.mem.eql(u8, tokText(src, toks[i + 2]), "includes") or std.mem.eql(u8, tokText(src, toks[i + 2]), "indexOf")) and isPunct(src, toks[i + 3], "(")) {
                const close = match[i + 3];
                if (close != 0) try markArgExpr(allocator, src, toks, marks, &wraps, i + 3, close, 0, .class_list, allow_runtime);
            }
            continue;
        }

        if (std.mem.eql(u8, name, "id") and i >= 1 and isPunct(src, toks[i - 1], ".")) {
            if (i + 2 < toks.len and (isPunct(src, toks[i + 1], "=") or isPunct(src, toks[i + 1], "+=") or isComparison(tokText(src, toks[i + 1])))) {
                const end = jsExprEnd(src, toks, i + 2);
                try markExprRange(allocator, src, toks, marks, &wraps, i + 2, end, .id, allow_runtime);
            } else if (i + 4 < toks.len and isPunct(src, toks[i + 1], ".") and toks[i + 2].kind == .ident and (std.mem.eql(u8, tokText(src, toks[i + 2]), "includes") or std.mem.eql(u8, tokText(src, toks[i + 2]), "indexOf")) and isPunct(src, toks[i + 3], "(")) {
                const close = match[i + 3];
                if (close != 0) try markArgExpr(allocator, src, toks, marks, &wraps, i + 3, close, 0, .id, allow_runtime);
            }
            continue;
        }

        if (std.mem.eql(u8, name, "getElementById") and i + 2 < toks.len and isPunct(src, toks[i + 1], "(")) {
            const close = match[i + 1];
            if (close != 0) try markArgExpr(allocator, src, toks, marks, &wraps, i + 1, close, 0, .id, allow_runtime);
            continue;
        }
        if (std.mem.eql(u8, name, "getElementsByClassName") and i + 2 < toks.len and isPunct(src, toks[i + 1], "(")) {
            const close = match[i + 1];
            if (close != 0) try markArgExpr(allocator, src, toks, marks, &wraps, i + 1, close, 0, .class_list, allow_runtime);
            continue;
        }
        if ((std.mem.eql(u8, name, "querySelector") or std.mem.eql(u8, name, "querySelectorAll") or std.mem.eql(u8, name, "closest") or std.mem.eql(u8, name, "matches")) and i + 2 < toks.len and isPunct(src, toks[i + 1], "(")) {
            const close = match[i + 1];
            if (close != 0) try markArgExpr(allocator, src, toks, marks, &wraps, i + 1, close, 0, .selector, allow_runtime);
            continue;
        }

        if (std.mem.eql(u8, name, "setAttribute") and i + 4 < toks.len and isPunct(src, toks[i + 1], "(") and isPunct(src, toks[i + 3], ",")) {
            const first = toks[i + 2];
            if (first.kind == .string or (first.kind == .template and !first.has_expr)) {
                const quote = src[first.start];
                const raw = src[first.start + 1 .. first.end - 1];
                const attr = decodeJsString(allocator, raw, quote) catch null;
                if (attr) |attr_name| {
                    defer allocator.free(attr_name);
                    const mark: Mark = if (std.ascii.eqlIgnoreCase(attr_name, "class"))
                        .class_list
                    else if (std.ascii.eqlIgnoreCase(attr_name, "id"))
                        .id
                    else if (isIdrefAttrName(attr_name))
                        .idref
                    else if (std.ascii.eqlIgnoreCase(attr_name, "style"))
                        .css_value
                    else if (std.ascii.eqlIgnoreCase(attr_name, "href") or std.ascii.eqlIgnoreCase(attr_name, "usemap") or std.ascii.eqlIgnoreCase(attr_name, "xlink:href"))
                        .fragment
                    else if (attr_name.len >= 2 and std.ascii.eqlIgnoreCase(attr_name[0..2], "on"))
                        .js
                    else
                        .skip;
                    const value_open = i + 1;
                    const value_close = match[value_open];
                    if (mark != .skip and value_close != 0) {
                        const range = jsArgRange(src, toks, value_open, value_close, 1);
                        if (range) |r| try markExprRange(allocator, src, toks, marks, &wraps, r.start, r.end, mark, allow_runtime);
                    }
                }
            }
            continue;
        }

        if (std.mem.eql(u8, name, "getAttribute") and i + 2 < toks.len and isPunct(src, toks[i + 1], "(")) {
            const open = i + 1;
            const close = match[open];
            if (close != 0 and close + 2 < toks.len and isComparison(tokText(src, toks[close + 1]))) {
                const first = toks[i + 2];
                if (first.kind == .string or (first.kind == .template and !first.has_expr)) {
                    const quote = src[first.start];
                    const raw = src[first.start + 1 .. first.end - 1];
                    const attr = decodeJsString(allocator, raw, quote) catch null;
                    if (attr) |attr_name| {
                        defer allocator.free(attr_name);
                        const mark: Mark = if (std.ascii.eqlIgnoreCase(attr_name, "class"))
                            .class_list
                        else if (std.ascii.eqlIgnoreCase(attr_name, "id"))
                            .id
                        else if (isIdrefAttrName(attr_name))
                            .idref
                        else
                            .skip;
                        if (mark != .skip) {
                            const end = jsExprEnd(src, toks, close + 2);
                            try markExprRange(allocator, src, toks, marks, &wraps, close + 2, end, mark, allow_runtime);
                        }
                    }
                }
            }
            continue;
        }

        if (std.mem.eql(u8, name, "insertAdjacentHTML") and i + 2 < toks.len and isPunct(src, toks[i + 1], "(")) {
            const close = match[i + 1];
            if (close != 0) try markArgExpr(allocator, src, toks, marks, &wraps, i + 1, close, 1, .html, allow_runtime);
            continue;
        }

        if ((std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "writeln")) and i >= 2 and isPunct(src, toks[i - 1], ".") and isIdent(src, toks[i - 2], "document") and i + 2 < toks.len and isPunct(src, toks[i + 1], "(")) {
            const close = match[i + 1];
            if (close != 0) try markAllArgExprs(allocator, src, toks, marks, &wraps, i + 1, close, .html, allow_runtime);
            continue;
        }

        if ((std.mem.eql(u8, name, "innerHTML") or std.mem.eql(u8, name, "outerHTML")) and i >= 1 and isPunct(src, toks[i - 1], ".")) {
            if (i + 2 < toks.len and (isPunct(src, toks[i + 1], "=") or isPunct(src, toks[i + 1], "+="))) {
                const end = jsExprEnd(src, toks, i + 2);
                try markExprRange(allocator, src, toks, marks, &wraps, i + 2, end, .html, allow_runtime);
            } else if (i + 2 < toks.len and isComparison(tokText(src, toks[i + 1]))) {
                const end = jsExprEnd(src, toks, i + 2);
                try markExprRange(allocator, src, toks, marks, &wraps, i + 2, end, .skip, allow_runtime);
            }
            continue;
        }

        if (std.mem.eql(u8, name, "style") and i >= 1 and isPunct(src, toks[i - 1], ".")) {
            if (i + 2 < toks.len and (isPunct(src, toks[i + 1], "=") or isPunct(src, toks[i + 1], "+="))) {
                const end = jsExprEnd(src, toks, i + 2);
                try markExprRange(allocator, src, toks, marks, &wraps, i + 2, end, .css_value, allow_runtime);
            } else if (i + 3 < toks.len and isPunct(src, toks[i + 1], ".") and toks[i + 2].kind == .ident and isPunct(src, toks[i + 3], "(")) {
                const method = tokText(src, toks[i + 2]);
                const close = match[i + 3];
                if (close != 0 and std.mem.eql(u8, method, "setProperty")) {
                    try markArgExpr(allocator, src, toks, marks, &wraps, i + 3, close, 0, .skip, allow_runtime);
                    try markArgExpr(allocator, src, toks, marks, &wraps, i + 3, close, 1, .css_value, allow_runtime);
                } else if (close != 0 and (std.mem.eql(u8, method, "getPropertyValue") or std.mem.eql(u8, method, "removeProperty"))) {
                    try markArgExpr(allocator, src, toks, marks, &wraps, i + 3, close, 0, .skip, allow_runtime);
                }
            }
            continue;
        }

        if (std.mem.eql(u8, name, "dataset") and i >= 1 and isPunct(src, toks[i - 1], ".")) {
            if (i + 4 < toks.len and isPunct(src, toks[i + 1], ".") and toks[i + 2].kind == .ident and (isPunct(src, toks[i + 3], "=") or isPunct(src, toks[i + 3], "+="))) {
                markToken(toks, marks, i + 4, .skip);
            }
            continue;
        }

        if (i >= 1 and isPunct(src, toks[i - 1], ".")) {
            // el.style.display = "..." is a CSS value, not a class list.
            if (i >= 3 and isPunct(src, toks[i - 1], ".") and isIdent(src, toks[i - 2], "style") and isPunct(src, toks[i - 3], ".")) {
                if (i + 2 < toks.len and (isPunct(src, toks[i + 1], "=") or isPunct(src, toks[i + 1], "+=") or isComparison(tokText(src, toks[i + 1])))) {
                    const end = jsExprEnd(src, toks, i + 2);
                    try markExprRange(allocator, src, toks, marks, &wraps, i + 2, end, .css_value, allow_runtime);
                    continue;
                }
            }
            if (i >= 3 and isPunct(src, toks[i - 1], ".") and isIdent(src, toks[i - 2], "dataset") and isPunct(src, toks[i - 3], ".")) {
                if (i + 2 < toks.len and (isPunct(src, toks[i + 1], "=") or isPunct(src, toks[i + 1], "+=") or isComparison(tokText(src, toks[i + 1])))) {
                    const end = jsExprEnd(src, toks, i + 2);
                    try markExprRange(allocator, src, toks, marks, &wraps, i + 2, end, .skip, allow_runtime);
                    continue;
                }
            }
            if (i + 2 < toks.len and (isPunct(src, toks[i + 1], "=") or isPunct(src, toks[i + 1], "+=") or isComparison(tokText(src, toks[i + 1])))) {
                if (isIdrefProperty(name)) {
                    const end = jsExprEnd(src, toks, i + 2);
                    try markExprRange(allocator, src, toks, marks, &wraps, i + 2, end, .idref, false);
                    continue;
                } else if (isFragmentProperty(name)) {
                    const end = jsExprEnd(src, toks, i + 2);
                    try markExprRange(allocator, src, toks, marks, &wraps, i + 2, end, .fragment, false);
                    continue;
                } else if (isNonClassProperty(name)) {
                    const end = jsExprEnd(src, toks, i + 2);
                    try markExprRange(allocator, src, toks, marks, &wraps, i + 2, end, .skip, allow_runtime);
                    continue;
                }
            }
        }

        if (i + 1 < toks.len and isPunct(src, toks[i + 1], "(")) {
            if (isSkipCall(name)) {
                const open = i + 1;
                const close = match[open];
                if (close != 0) markSkipCallArgs(src, toks, marks, open, close);
            }
        }
    }

    // Rewrite marked literals and wrap dynamic class/id/selector expressions
    // with the runtime mapper.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var cursor: usize = 0;
    for (toks, 0..) |tok, i| {
        if (tok.start > cursor) try out.appendSlice(allocator, src[cursor..tok.start]);
        for (wraps.items) |wrap| {
            if (wrap.start == i and !wrap.spread) try out.appendSlice(allocator, wrapPrefix(wrap.mark));
        }
        const mark = marks[i];
        if (mark != .none and mark != .skip and (tok.kind == .string or (tok.kind == .template and !tok.has_expr)) and tok.end > tok.start + 1) {
            const quote = src[tok.start];
            if (src[tok.end - 1] == quote) {
                const raw = src[tok.start + 1 .. tok.end - 1];
                const decoded = try decodeJsString(allocator, raw, quote);
                defer allocator.free(decoded);
                const rewritten = try rewriteMarkedString(allocator, decoded, mark, mapping);
                defer allocator.free(rewritten);
                if (std.mem.eql(u8, rewritten, decoded)) {
                    try out.appendSlice(allocator, src[tok.start..tok.end]);
                } else {
                    try out.append(allocator, quote);
                    try encodeJsString(allocator, &out, rewritten, quote);
                    try out.append(allocator, quote);
                }
            } else {
                try out.appendSlice(allocator, src[tok.start..tok.end]);
            }
        } else {
            try out.appendSlice(allocator, src[tok.start..tok.end]);
        }
        for (wraps.items) |wrap| {
            if (wrap.start == i and wrap.spread) try out.appendSlice(allocator, "__norsaMangle.a(");
        }
        var k = wraps.items.len;
        while (k > 0) {
            k -= 1;
            if (wraps.items[k].end == i) try out.append(allocator, ')');
        }
        cursor = tok.end;
    }
    if (cursor < src.len) try out.appendSlice(allocator, src[cursor..]);
    if (wraps.items.len == 0) return out.toOwnedSlice(allocator);

    const body = try out.toOwnedSlice(allocator);
    var full: std.ArrayList(u8) = .empty;
    errdefer full.deinit(allocator);
    errdefer allocator.free(body);
    try appendRuntimeHelper(allocator, &full, mapping);
    try full.appendSlice(allocator, body);
    const result = try full.toOwnedSlice(allocator);
    allocator.free(body);
    return result;
}

fn rewriteMarkedString(allocator: Allocator, value: []const u8, mark: Mark, mapping: *const Mapping) Allocator.Error![]u8 {
    return switch (mark) {
        .class_list => rewriteClassList(allocator, value, mapping),
        .id => rewriteId(allocator, value, mapping),
        .idref => rewriteIdref(allocator, value, mapping),
        .fragment => rewriteFragment(allocator, value, mapping),
        .selector => rewriteSelectorString(allocator, value, mapping),
        .html => rewriteHtml(allocator, value, mapping),
        .css_value => rewriteCssValueString(allocator, value, mapping),
        .js => rewriteJsCore(allocator, value, mapping, false),
        .none, .skip => allocator.dupe(u8, value),
    };
}

// --- tests ----------------------------------------------------------------

test "mapping assigns stable norsa codes that are valid CSS identifiers" {
    const allocator = std.testing.allocator;
    var mapping = Mapping.init(allocator);
    defer mapping.deinit();
    try mapping.addName("flex");
    try mapping.addName("bg-slate-900");
    try mapping.addName("dark");
    try mapping.assignCodes();

    for ([_][]const u8{ "flex", "bg-slate-900", "dark" }) |name| {
        const code = mapping.get(name) orelse return error.TestUnexpectedResult;
        try std.testing.expect(code.len >= 2);
        try std.testing.expectEqual(@as(u8, 'n'), code[0]);
        for (code[1..]) |c| try std.testing.expect(std.ascii.isDigit(c));
    }
    try std.testing.expect(!std.mem.eql(u8, mapping.get("flex").?, mapping.get("dark").?));
    // codes are assigned in sorted name order, starting at n0
    try std.testing.expectEqualStrings("n0", mapping.get("bg-slate-900").?);
    try std.testing.expectEqualStrings("n1", mapping.get("dark").?);
    try std.testing.expectEqualStrings("n2", mapping.get("flex").?);
}

test "css selectors with escaped tailwind names are renamed" {
    const allocator = std.testing.allocator;
    var mapping = Mapping.init(allocator);
    defer mapping.deinit();
    try mapping.addName("md:flex");
    try mapping.addName("bg-white/80");
    try mapping.addName("py-3.5");
    try mapping.addName("hero");
    try mapping.assignCodes();

    const css = ".md\\:flex{display:flex}.bg-white\\/80{background:#fff}.py-3\\.5{padding:1rem}.hero{color:red}#hero{color:blue}";
    try collectCss(&mapping, css);
    const out = try rewriteCss(allocator, css, &mapping);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, ".md\\:flex") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, ".bg-white\\/80") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, ".py-3\\.5") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, ".hero") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "#hero") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, mapping.get("hero").?) != null);
}

test "mapping json round-trips" {
    const allocator = std.testing.allocator;
    var mapping = Mapping.init(allocator);
    defer mapping.deinit();
    try mapping.addName("hero");
    try mapping.addName("bg-slate-900");
    try mapping.assignCodes();
    const json = try mapping.writeJson(allocator);
    defer allocator.free(json);

    var loaded = try Mapping.loadJson(allocator, json);
    defer loaded.deinit();
    try std.testing.expectEqualStrings(mapping.get("hero").?, loaded.get("hero").?);
    try std.testing.expectEqualStrings(mapping.get("bg-slate-900").?, loaded.get("bg-slate-900").?);
}

test "css escaped quotes in selectors do not hide later rules" {
    const allocator = std.testing.allocator;
    var mapping = Mapping.init(allocator);
    defer mapping.deinit();
    try mapping.addName("after:content-['']");
    try mapping.addName("hover:opacity-100");
    try mapping.addName("dark");
    try mapping.addName("dark:bg-slate-700");
    try mapping.assignCodes();

    const css = ".after\\:content-\\[\\'\\'\\]::after{content:''}.hover\\:opacity-100:hover{opacity:1}.dark .dark\\:bg-slate-700{background:#334155}";
    try collectCss(&mapping, css);
    const out = try rewriteCss(allocator, css, &mapping);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "after\\:content") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "hover\\:opacity-100") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "dark\\:bg-slate-700") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, mapping.get("hover:opacity-100").?) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, mapping.get("dark:bg-slate-700").?) != null);
}

test "html class and id attributes are renamed with references" {
    const allocator = std.testing.allocator;
    var mapping = Mapping.init(allocator);
    defer mapping.deinit();
    try mapping.addName("card");
    try mapping.addName("hero");
    try mapping.addName("title");
    try mapping.assignCodes();

    const html = "<section id=\"hero\" class=\"card hero\"><h1 id=\"title\">Hi</h1><a href=\"#title\" aria-labelledby=\"title\">x</a></section>";
    const out = try rewriteHtml(allocator, html, &mapping);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "class=\"card") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "id=\"hero\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "href=\"#title\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "aria-labelledby=\"title\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, mapping.get("hero").?) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, mapping.get("title").?) != null);
}

test "javascript class and id contexts are renamed without touching text" {
    const allocator = std.testing.allocator;
    var mapping = Mapping.init(allocator);
    defer mapping.deinit();
    try mapping.addName("hidden");
    try mapping.addName("flex");
    try mapping.addName("dark");
    try mapping.addName("hero");
    try mapping.addName("bg-slate-900");
    try mapping.assignCodes();

    const js =
        "const label = 'Hello world';" ++
        "el.classList.add('flex', 'dark');" ++
        "el.className = 'flex hidden';" ++
        "el.id = 'hero';" ++
        "document.getElementById('hero');" ++
        "document.querySelector('.flex #hero');" ++
        "el.style.display = 'block';" ++
        "el.textContent = 'hidden';" ++
        "const variants = { default: 'bg-slate-900' };";
    const out = try rewriteJs(allocator, js, &mapping);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "const label = 'Hello world'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "el.textContent = 'hidden'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "classList.add('flex'") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "el.id = 'hero'") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "getElementById('hero')") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "querySelector('.flex #hero')") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, mapping.get("hidden").?) != null);
    // Object values are not guessed as class names; dynamic use maps at runtime.
    try std.testing.expect(std.mem.indexOf(u8, out, "const variants = { default: 'bg-slate-900' }") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "__norsaMangle") == null);
}

test "javascript dynamic html uses the runtime mapper" {
    const allocator = std.testing.allocator;
    var mapping = Mapping.init(allocator);
    defer mapping.deinit();
    try mapping.addName("flex");
    try mapping.addName("hero");
    try mapping.assignCodes();

    const js =
        "const label = 'flex';" ++
        "el.innerHTML = '<div class=\"flex\" id=\"hero\">' + label + '</div>';";
    const out = try rewriteJs(allocator, js, &mapping);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "const label = 'flex'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "el.innerHTML = __norsaMangle.h('<div class=\"flex\" id=\"hero\">' + label + '</div>')") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "function h(v)") != null);
}

test "javascript norsa template class bindings use the runtime mapper" {
    const allocator = std.testing.allocator;
    var mapping = Mapping.init(allocator);
    defer mapping.deinit();
    try mapping.addName("flex");
    try mapping.addName("hidden");
    try mapping.assignCodes();

    const js =
        "__n.attr('a1', \"class\", [\"flex \", () => (open ? 'hidden' : 'flex'), () => (__n_component_1.className)]);" ++
        "__n.text('t1', () => ('flex'));" ++
        "const variants = { default: 'hidden' };";
    const out = try rewriteJs(allocator, js, &mapping);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"flex \"") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, mapping.get("flex").?) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "__norsaMangle.c(open ? 'hidden' : 'flex')") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "__norsaMangle.c(__n_component_1.className)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "__n.text('t1', () => ('flex'))") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "const variants = { default: 'hidden' }") != null);
}

test "javascript spread class lists are mapped as arrays" {
    const allocator = std.testing.allocator;
    var mapping = Mapping.init(allocator);
    defer mapping.deinit();
    try mapping.addName("hidden");
    try mapping.addName("flex");
    try mapping.assignCodes();

    const js =
        "const allHidden = () => ['hidden', 'flex'];" ++
        "content.classList.remove(...allHidden());" ++
        "content.classList.add(hidden());";
    const out = try rewriteJs(allocator, js, &mapping);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "const allHidden = () => ['hidden', 'flex']") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "classList.remove(...__norsaMangle.a(allHidden()))") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "classList.add(__norsaMangle.c(hidden()))") != null);
}

test "javascript labels and messages are not rewritten" {
    const allocator = std.testing.allocator;
    var mapping = Mapping.init(allocator);
    defer mapping.deinit();
    try mapping.addName("flex");
    try mapping.addName("hidden");
    try mapping.addName("hero");
    try mapping.addName("dark");
    try mapping.assignCodes();

    const js =
        "const label = 'flex';" ++
        "const message = 'flex hidden';" ++
        "const title = 'hero';" ++
        "const variants = { default: 'dark', title: 'hero' };" ++
        "console.log('flex hidden');" ++
        "el.textContent = 'hero';" ++
        "throw new Error('flex');";
    const out = try rewriteJs(allocator, js, &mapping);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(js, out);
}

test "javascript dynamic class and id assignments use the runtime mapper" {
    const allocator = std.testing.allocator;
    var mapping = Mapping.init(allocator);
    defer mapping.deinit();
    try mapping.addName("flex");
    try mapping.addName("hidden");
    try mapping.addName("hero");
    try mapping.assignCodes();

    const js =
        "const label = 'flex';" ++
        "function setState(el, cls, on) {" ++
        "  el.className = on ? 'flex' : 'hidden';" ++
        "  el.className += ' ' + cls;" ++
        "  el.className = `flex ${cls}`;" ++
        "  el.classList.add(cls);" ++
        "  el.classList.toggle('hidden', on);" ++
        "  el.id = cls;" ++
        "  document.getElementById(cls);" ++
        "  document.querySelector('.flex ' + cls);" ++
        "}";
    const out = try rewriteJs(allocator, js, &mapping);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "const label = 'flex'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "__norsaMangle") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "function a(v)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "on ? 'flex' : 'hidden'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "__norsaMangle.c(on ? 'flex' : 'hidden')") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "__norsaMangle.c(' ' + cls)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "__norsaMangle.c(`flex ${cls}`)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "classList.add(__norsaMangle.c(cls))") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "classList.toggle('hidden', on)") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "classList.toggle('") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "el.id = __norsaMangle.i(cls)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "getElementById(__norsaMangle.i(cls))") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "querySelector(__norsaMangle.q('.flex ' + cls))") != null);
}
