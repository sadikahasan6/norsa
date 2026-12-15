//! `<norsa:data>` — read queries the server runs at render time.
//!
//! A data block declares named, read-only queries:
//!
//!     <norsa:data>
//!       posts: SELECT id, title FROM posts WHERE active = 1
//!       post: SELECT id, title FROM posts WHERE slug = $slug
//!     </norsa:data>
//!
//! One declaration per line, `name: SQL`. The router executes each SELECT
//! with the server's own database connection (`db.pgQuery`) and seeds the
//! rows into the document as `window.__norsaData`, in the same `{ rows }`
//! shape `query()` returns, so a page can use them like any other state:
//!
//!     <norsa:script>
//!       const posts = __norsaData.posts.rows;
//!     </norsa:script>
//!
//! The seed rides with the document — per request from `ns serve` and the
//! standalone server, baked in at build time by `ns build` — so the browser
//! needs no `/_norsa/query` round trip for these reads and a static host
//! serves them too. Layout scripts run before page scripts but after the
//! seed script, and bindings always run after it, so both can read it.
//!
//! Rules: `SELECT` only, one statement per declaration, and parameters are
//! named tokens bound by the server — `$slug` (the dynamic route segment,
//! empty on static routes) and `$user.username` (the signed-in user, empty
//! when signed out). Values travel as protocol parameters, never as pasted
//! SQL text. A project with no `DB_*` settings seeds empty rows, matching
//! what `query()` returns on a static host. Declarations merge layout-first
//! with the page last, so a page re-declaring a layout's name wins. Writes
//! stay with form actions and `query()`.

const std = @import("std");
const db = @import("db.zig");
const diagnostic = @import("diagnostic.zig");
const script = @import("script.zig");

/// One `name: SQL` declaration. Both slices are owned by the caller.
pub const Decl = struct {
    name: []u8,
    sql: []u8,
};

/// One source to collect declarations from, in merge order.
pub const Source = struct {
    path: []const u8,
    contents: []const u8,
};

/// Parses every declaration in `source`'s data blocks. The returned slice
/// and its strings are owned by the caller.
pub fn parseAlloc(allocator: std.mem.Allocator, source: []const u8) ![]Decl {
    var decls: std.ArrayList(Decl) = .empty;
    errdefer {
        for (decls.items) |decl| {
            allocator.free(decl.name);
            allocator.free(decl.sql);
        }
        decls.deinit(allocator);
    }

    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, script.data_opening_tag)) |start| {
        const content_start = start + script.data_opening_tag.len;
        const close_at = std.mem.indexOfPos(u8, source, content_start, script.data_closing_tag) orelse return error.UnclosedNorsaData;
        const content = source[content_start..close_at];
        cursor = close_at + script.data_closing_tag.len;

        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidDataBlock;
            const name = std.mem.trim(u8, line[0..colon], " \t\r");
            const sql = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
            if (!validName(name) or sql.len == 0 or !db.isRunnableStatement(sql) or !isSelectStatement(sql)) {
                return error.InvalidDataBlock;
            }
            try decls.append(allocator, .{
                .name = try allocator.dupe(u8, name),
                .sql = try allocator.dupe(u8, sql),
            });
        }
    }
    return decls.toOwnedSlice(allocator);
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

pub fn isSelectStatement(sql: []const u8) bool {
    const text = std.mem.trimStart(u8, sql, " \t\r\n");
    var end: usize = 0;
    while (end < text.len and std.ascii.isAlphabetic(text[end])) end += 1;
    return std.ascii.eqlIgnoreCase(text[0..end], "select");
}

pub const Bound = struct {
    sql: []u8,
    params: []std.json.Value,
};

/// `bindAlloc` for data blocks: the two render-time sources.
fn bindAlloc(allocator: std.mem.Allocator, sql: []const u8, slug: []const u8, username: []const u8) !Bound {
    var values: std.StringHashMapUnmanaged(std.json.Value) = .empty;
    defer values.deinit(allocator);
    try values.put(allocator, "slug", .{ .string = slug });
    try values.put(allocator, "user.username", .{ .string = username });
    return bindWithValues(allocator, sql, &values);
}

/// Replaces `$token` placeholders (dotted names: `$slug`, `$body.title`,
/// `$query.status`, …) with numbered protocol placeholders (`$1`, …) and
/// collects their values in placeholder order from `values`. Tokens inside
/// quoted literals are left alone, as are numeric `$1`-style placeholders
/// the author wrote directly. An unknown token is an error, never a pass.
pub fn bindWithValues(allocator: std.mem.Allocator, sql: []const u8, values: *const std.StringHashMapUnmanaged(std.json.Value)) !Bound {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var params: std.ArrayList(std.json.Value) = .empty;
    errdefer params.deinit(allocator);
    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(allocator);

    var quote: ?u8 = null;
    var i: usize = 0;
    while (i < sql.len) {
        const c = sql[i];
        if (quote) |open| {
            try out.append(allocator, c);
            i += 1;
            if (c == open) {
                if (i < sql.len and sql[i] == open) {
                    try out.append(allocator, sql[i]);
                    i += 1;
                } else {
                    quote = null;
                }
            }
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            try out.append(allocator, c);
            i += 1;
            continue;
        }
        if (c == '$' and i + 1 < sql.len and (std.ascii.isAlphabetic(sql[i + 1]) or sql[i + 1] == '_')) {
            var end = i + 1;
            while (end < sql.len and (std.ascii.isAlphanumeric(sql[end]) or sql[end] == '_' or sql[end] == '.')) end += 1;
            // A trailing dot is punctuation after the token, not part of it.
            while (end > i + 1 and sql[end - 1] == '.') end -= 1;
            const token = sql[i + 1 .. end];
            const value = values.get(token) orelse return error.InvalidDataParam;

            var index: usize = 0;
            var found = false;
            for (tokens.items, 0..) |known, known_index| {
                if (std.mem.eql(u8, known, token)) {
                    index = known_index;
                    found = true;
                    break;
                }
            }
            if (!found) {
                index = tokens.items.len;
                try tokens.append(allocator, token);
                try params.append(allocator, value);
            }
            var number_buf: [16]u8 = undefined;
            const number = try std.fmt.bufPrint(&number_buf, "${d}", .{index + 1});
            try out.appendSlice(allocator, number);
            i = end;
            continue;
        }
        try out.append(allocator, c);
        i += 1;
    }
    return .{ .sql = try out.toOwnedSlice(allocator), .params = try params.toOwnedSlice(allocator) };
}

/// Runs one declaration and returns its `{"rows":[...]}` JSON. With no
/// database configured the rows are empty, matching `query()` on a static
/// host; a configured database that errors fails the render, so a broken
/// declaration stays visible instead of seeding silently wrong data.
fn executeDecl(io: std.Io, allocator: std.mem.Allocator, decl: Decl, slug: []const u8, username: []const u8) ![]u8 {
    if (!db.configured) return try allocator.dupe(u8, "{\"rows\":[]}");
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bound = try bindAlloc(arena, decl.sql, slug, username);
    const result = try db.pgQuery(io, arena, bound.sql, bound.params);
    return db.resultJsonAlloc(allocator, result);
}

/// Executes the declarations of `sources` in order (later sources win on a
/// repeated name) and returns the seed object `{"name":{"rows":[...]},…}`,
/// or null when no source declares anything.
pub fn seedAlloc(
    io: std.Io,
    allocator: std.mem.Allocator,
    sources: []const Source,
    slug: []const u8,
    username: []const u8,
) !?[]u8 {
    const Entry = struct { name: []u8, json: []u8 };
    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |entry| {
            allocator.free(entry.name);
            allocator.free(entry.json);
        }
        entries.deinit(allocator);
    }

    var any = false;
    for (sources) |source| {
        if (source.path.len > 0) diagnostic.setFile(source.path);
        const decls = try parseAlloc(allocator, source.contents);
        // Scoped so the declarations are freed at the end of this source,
        // not at the end of the function.
        {
            defer {
                for (decls) |decl| {
                    allocator.free(decl.name);
                    allocator.free(decl.sql);
                }
                allocator.free(decls);
            }
            for (decls) |decl| {
                any = true;
                const json = try executeDecl(io, allocator, decl, slug, username);
                var replaced = false;
                for (entries.items) |*entry| {
                    if (std.mem.eql(u8, entry.name, decl.name)) {
                        allocator.free(entry.json);
                        entry.json = json;
                        replaced = true;
                        break;
                    }
                }
                if (!replaced) {
                    errdefer allocator.free(json);
                    try entries.append(allocator, .{
                        .name = try allocator.dupe(u8, decl.name),
                        .json = json,
                    });
                }
            }
        }
    }
    if (!any) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '{');
    for (entries.items, 0..) |entry, index| {
        if (index > 0) try out.append(allocator, ',');
        try db.appendJsonString(allocator, &out, entry.name);
        try out.append(allocator, ':');
        try out.appendSlice(allocator, entry.json);
    }
    try out.append(allocator, '}');

    for (entries.items) |entry| {
        allocator.free(entry.name);
        allocator.free(entry.json);
    }
    entries.deinit(allocator);
    const owned: ?[]u8 = try out.toOwnedSlice(allocator);
    return owned;
}

fn freeDecls(allocator: std.mem.Allocator, decls: []Decl) void {
    for (decls) |decl| {
        allocator.free(decl.name);
        allocator.free(decl.sql);
    }
    allocator.free(decls);
}

test "declarations parse per line and merges are validated" {
    const allocator = std.testing.allocator;
    const source =
        \\<norsa:data>
        \\posts: SELECT id, title FROM posts WHERE active = 1
        \\
        \\post: SELECT id FROM posts WHERE slug = $slug
        \\</norsa:data>
        \\<norsa:data>
        \\author: SELECT name FROM users
        \\</norsa:data>
    ;
    const decls = try parseAlloc(allocator, source);
    defer freeDecls(allocator, decls);
    try std.testing.expectEqual(@as(usize, 3), decls.len);
    try std.testing.expectEqualStrings("posts", decls[0].name);
    try std.testing.expectEqualStrings("SELECT id, title FROM posts WHERE active = 1", decls[0].sql);
    try std.testing.expectEqualStrings("post", decls[1].name);
    try std.testing.expectEqualStrings("author", decls[2].name);

    // Writes, multi-statements and malformed lines are not declarations.
    try std.testing.expectError(error.InvalidDataBlock, parseAlloc(allocator, "<norsa:data>\nx: DELETE FROM posts</norsa:data>"));
    try std.testing.expectError(error.InvalidDataBlock, parseAlloc(allocator, "<norsa:data>\nx: SELECT 1; SELECT 2</norsa:data>"));
    try std.testing.expectError(error.InvalidDataBlock, parseAlloc(allocator, "<norsa:data>\nSELECT 1</norsa:data>"));
    try std.testing.expectError(error.UnclosedNorsaData, parseAlloc(allocator, "<norsa:data>\nx: SELECT 1"));
}

test "named tokens bind once each and quoted literals stay untouched" {
    const allocator = std.testing.allocator;
    const bound = try bindAlloc(allocator, "SELECT * FROM t WHERE slug = $slug AND owner = $user.username AND again = $slug AND note = '$slug' AND n = $1", "pen", "ada");
    defer allocator.free(bound.sql);
    defer allocator.free(bound.params);
    try std.testing.expectEqualStrings("SELECT * FROM t WHERE slug = $1 AND owner = $2 AND again = $1 AND note = '$slug' AND n = $1", bound.sql);
    try std.testing.expectEqual(@as(usize, 2), bound.params.len);
    try std.testing.expectEqualStrings("pen", bound.params[0].string);
    try std.testing.expectEqualStrings("ada", bound.params[1].string);

    try std.testing.expectError(error.InvalidDataParam, bindAlloc(allocator, "SELECT $nope", "", ""));
}

test "no declarations seeds nothing; no database configured seeds empty rows" {
    const allocator = std.testing.allocator;
    const saved = db.configured;
    db.configured = false;
    defer db.configured = saved;

    const none = try seedAlloc(std.testing.io, allocator, &.{.{ .path = "", .contents = "<p>hi</p>" }}, "", "");
    try std.testing.expect(none == null);

    const seed = (try seedAlloc(std.testing.io, allocator, &.{.{ .path = "", .contents = "<norsa:data>\nposts: SELECT id FROM posts\n</norsa:data>" }}, "", "")) orelse return error.TestUnexpectedResult;
    defer allocator.free(seed);
    try std.testing.expectEqualStrings("{\"posts\":{\"rows\":[]}}", seed);
}

test "a declaration executes its SELECT with the slug bound" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const absolute = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/data-seed.db", .{&tmp.sub_path});
    defer allocator.free(absolute);

    const saved_engine = db.engine;
    const saved_configured = db.configured;
    defer {
        db.engine = saved_engine;
        db.configured = saved_configured;
    }
    try db.initSqlite(io, absolute, false);
    // The setup statements allocate their results; an arena owns them for
    // the span of the test instead of freeing result internals by hand.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try db.pgQuery(io, arena, "CREATE TABLE posts (slug TEXT, title TEXT)", &.{});
    _ = try db.pgQuery(io, arena, "INSERT INTO posts VALUES ($1, $2)", &.{ .{ .string = "hello" }, .{ .string = "Hello <World>" } });

    const source =
        \\<norsa:data>
        \\post: SELECT title FROM posts WHERE slug = $slug
        \\</norsa:data>
    ;
    const seed = (try seedAlloc(io, allocator, &.{.{ .path = "", .contents = source }}, "hello", "")) orelse return error.TestUnexpectedResult;
    defer allocator.free(seed);
    try std.testing.expect(std.mem.indexOf(u8, seed, "\"title\":\"Hello \\u003cWorld\\u003e\"") != null);
}
