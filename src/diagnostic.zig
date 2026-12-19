//! Error reporting for the development server.
//!
//! A failed render used to reach the browser as a dropped connection and the
//! terminal as a bare `connection error: error.UnclosedBinding`. This module
//! turns that into something you can act on, the way Laravel or Vite do:
//!
//!   * a styled error page in the browser naming the problem, the file and
//!     the source around it,
//!   * the same block in the terminal, printed once instead of on every
//!     hot-reload poll, with a green "fixed" line once it renders again,
//!   * enough context to build the page, even though a render is spread over
//!     several modules that cannot thread an extra parameter through each.
//!
//! Context therefore travels in thread local storage: whoever is about to
//! fail calls `setFile`/`at`/`setHint`, and the server reads it back with
//! `capture` on the same thread once the error surfaces. Every slot owns its
//! bytes, so the source it described is free to go.

const std = @import("std");
const navigation = @import("navigation.zig");

/// A fixed size text slot. Diagnostics outlive the memory they describe, so
/// they copy their bytes instead of pointing into a buffer being freed.
const Text = struct {
    bytes: [400]u8 = @splat(0),
    len: usize = 0,

    fn set(self: *Text, value: []const u8) void {
        const copied = @min(value.len, self.bytes.len);
        @memcpy(self.bytes[0..copied], value[0..copied]);
        self.len = copied;
    }

    fn slice(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// What the render pipeline knows about where it currently is.
pub const Where = struct {
    /// The file being rendered right now.
    file: Text = .{},
    /// The document the request asked for: the anchor a failure falls back to
    /// when no more specific file could be blamed.
    root: Text = .{},
    /// Extra detail about the failure, such as the component that was missed.
    hint: Text = .{},
    /// The text of the line the failure was found on.
    ///
    /// The pipeline scans script-stripped copies of a file (and slices of
    /// them for component children), so line numbers from the scan do not
    /// match the file on disk — a failure on line 57 reads as line 5 once a
    /// 52-line script block is removed. The line's own text is what later
    /// locates it in the real file; see `resolvePosition`.
    line_text: Text = .{},
    /// 1-based position inside `file`, or 0/0 when unknown.
    line: usize = 0,
    col: usize = 0,
};

pub threadlocal var where: Where = .{};

/// Clears the context left behind by the previous request on this thread.
pub fn reset() void {
    where = .{};
}

/// Starts the render of `path`: it becomes both the current file and the
/// root every unattributed failure falls back to.
pub fn beginDocument(path: []const u8) void {
    where = .{};
    where.file.set(path);
    where.root.set(path);
}

/// Names the file the pipeline is inside. Empty names are ignored so callers
/// that do not know a path can pass one through without clearing a better
/// answer. Switching files invalidates the position recorded so far.
pub fn setFile(path: []const u8) void {
    if (path.len == 0) return;
    where.file.set(path);
    clearPosition();
    where.hint = .{};
}

/// Names a file without touching the position: used while attributing a
/// failure, where the position was recorded against that very file.
pub fn nameFile(path: []const u8) void {
    if (path.len == 0) return;
    where.file.set(path);
}

/// Points the report back at the document the request asked for.
pub fn restoreRoot() void {
    where.file = where.root;
    clearPosition();
    where.hint = .{};
}

pub fn clearPosition() void {
    where.line = 0;
    where.col = 0;
    where.line_text = .{};
}

/// The document the request asked for, which unattributed failures fall back
/// to naming.
pub fn rootFile() []const u8 {
    return where.root.slice();
}

pub fn setHint(text: []const u8) void {
    where.hint.set(text);
}

/// Records that the failure belongs at `index` inside the current file's
/// `source`, as a 1-based line and column, together with the text of that
/// line so the report can find it again in the file on disk.
pub fn at(source: []const u8, index: usize) void {
    const upto = source[0..@min(index, source.len)];
    var line: usize = 1;
    var after_last_newline: usize = 0;
    for (upto, 0..) |byte, position| {
        if (byte == '\n') {
            line += 1;
            after_last_newline = position + 1;
        }
    }
    where.line = line;
    where.col = index + 1 - after_last_newline;

    // The full line the index sits on. Scanned copies differ from the file
    // (removed script blocks, component slices), but this text does not.
    var end = @min(index, source.len);
    while (end < source.len and source[end] != '\n') : (end += 1) {}
    where.line_text.set(source[after_last_newline..end]);
}

/// `<Name> is opened but never closed`.
pub fn hintUnclosedComponent(name: []const u8) void {
    var buffer: [400]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "<{s}> is opened but never closed", .{name}) catch {
        where.hint.set("a component tag has no closing tag");
        return;
    };
    where.hint.set(text);
}

/// `no file matching "Name.nsn" anywhere under src/`.
pub fn hintMissingComponent(name: []const u8) void {
    var buffer: [400]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "no file matching \"{s}.nsn\" anywhere under src/", .{name}) catch {
        where.hint.set("no matching component file under src/");
        return;
    };
    where.hint.set(text);
}

/// `no file matching "Name.nsn" under the folder nsnsrc names`.
pub fn hintMissingComponentAt(name: []const u8, location: []const u8) void {
    var buffer: [400]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "no file matching \"{s}.nsn\" under nsnsrc=\"{s}\"", .{ name, location }) catch {
        where.hint.set("nsnsrc names no component file");
        return;
    };
    where.hint.set(text);
}

/// `Header.nsn is ambiguous: two files share the name; pick one with nsnsrc`.
/// The suggestion is the folder of the first candidate, written the way a tag
/// would take it (`/components/one`).
pub fn hintDuplicateComponent(name: []const u8, first: []const u8, second: []const u8, extra: usize) void {
    const directory = std.fs.path.dirname(first) orelse first;
    const suggestion = if (std.mem.startsWith(u8, directory, "src/")) directory["src/".len..] else directory;

    var buffer: [400]u8 = undefined;
    const text: ?[]u8 = blk: {
        if (extra > 0) {
            break :blk std.fmt.bufPrint(
                &buffer,
                "{s}.nsn is ambiguous: {s}, {s} and {d} more — add nsnsrc=\"/{s}\" to <{s} /> to choose one",
                .{ name, first, second, extra, suggestion, name },
            ) catch null;
        }
        break :blk std.fmt.bufPrint(
            &buffer,
            "{s}.nsn is ambiguous: {s} and {s} — add nsnsrc=\"/{s}\" to <{s} /> to choose one",
            .{ name, first, second, suggestion, name },
        ) catch null;
    };

    if (text) |hint| {
        where.hint.set(hint);
        return;
    }
    var fallback: [200]u8 = undefined;
    const short = std.fmt.bufPrint(
        &fallback,
        "{s}.nsn matches more than one file — add nsnsrc=\"/folder\" to <{s} /> to choose one",
        .{ name, name },
    ) catch {
        where.hint.set("this component name matches more than one file; add nsnsrc to the tag");
        return;
    };
    where.hint.set(short);
}

/// `<Name> inside {#each} cannot read loop variable '<var>' yet`.
pub fn hintComponentLoopVariable(name: []const u8, var_name: []const u8) void {
    var buffer: [400]u8 = undefined;
    const text = std.fmt.bufPrint(
        &buffer,
        "<{s}> inside {{#each}} cannot read loop variable '{s}' yet: use plain elements in the loop, or pass the value to a component outside it (loop-scoped props are on the roadmap)",
        .{ name, var_name },
    ) catch {
        where.hint.set("a component inside {#each} cannot read the loop variable yet");
        return;
    };
    where.hint.set(text);
}

/// `<div> is opened here and never closed`, or with a closer, the element the
/// closer interrupted.
pub fn hintUnclosedTag(name: []const u8, closer: []const u8) void {
    var buffer: [400]u8 = undefined;
    const text: ?[]u8 = if (closer.len > 0)
        std.fmt.bufPrint(&buffer, "<{s}> is still open when </{s}> closes", .{ name, closer }) catch null
    else
        std.fmt.bufPrint(&buffer, "<{s}> is opened here and never closed", .{name}) catch null;
    if (text) |hint| {
        where.hint.set(hint);
        return;
    }
    where.hint.set("an HTML element is opened and never closed");
}

/// `</div> has no matching <div>`.
pub fn hintUnmatchedClose(name: []const u8) void {
    var buffer: [400]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "</{s}> has no matching <{s}> above it", .{ name, name }) catch {
        where.hint.set("a closing tag has no opening tag above it");
        return;
    };
    where.hint.set(text);
}

/// One error, explained for a human.
pub const Message = struct {
    /// Short headline for the page.
    title: []const u8,
    /// What to do about it.
    guidance: []const u8,
};

/// Maps the errors the render pipeline can produce onto a title and a fix.
/// Unknown errors fall through to a generic pair rather than leaking a bare
/// Zig error name as the only explanation.
pub fn describe(err: anyerror) Message {
    return switch (err) {
        error.ComponentNotFound => .{
            .title = "Component not found",
            .guidance = "A component tag has no matching template. Component names are file names without the extension and match case-insensitively, so <SideBar /> needs Sidebar.nsn somewhere under src/ (but not under src/pages).",
        },
        error.DuplicateComponent => .{
            .title = "A component name matches more than one file",
            .guidance = "Two files under src/ share this component's name, so the tag is ambiguous. Add nsnsrc to the tag to pick one, for example <Header nsnsrc=\"/components/one\" />. The value is the folder holding the file (a leading /, ./ or src/ is optional) or the file itself.",
        },
        error.UnclosedComponent => .{
            .title = "A component tag is never closed",
            .guidance = "Give the component a matching </Name> closing tag, or write it self closing as <Name />.",
        },
        error.ComponentNestingTooDeep => .{
            .title = "Components are nested too deeply",
            .guidance = "More than 64 levels of nesting usually means a component includes itself. Check for that cycle.",
        },
        error.UnclosedHtmlTag => .{
            .title = "An HTML element is never closed",
            .guidance = "Close it with the matching end tag. Void elements such as <img>, <br>, <input>, <hr> and <meta> need none, and <p>, <li>, <td>, <tr> and <option> may omit theirs.",
        },
        error.UnmatchedHtmlClose => .{
            .title = "A closing tag has no opening tag",
            .guidance = "A </tag> appears without a matching <tag> before it. Remove it, or open the element first. A tag opened in one {#if} branch and closed in another is also caught here.",
        },
        error.UnclosedBinding => .{
            .title = "A binding is never closed",
            .guidance = "Find the { … } that has no closing }. An unbalanced quote inside the expression keeps the scanner inside the string, so check quotes first.",
        },
        error.MissingIfCondition => .{
            .title = "An {#if} has no condition",
            .guidance = "Write the condition between the braces: {#if visible} … {/if}.",
        },
        error.MissingEachBinding => .{
            .title = "An {#each} is missing its loop header",
            .guidance = "Name both the list and the item: {#each items as item} … {/each}.",
        },
        error.BadEachBinding => .{
            .title = "Invalid loop variable",
            .guidance = "The name after 'as' must be a plain identifier, for example {#each items as item}.",
        },
        error.BadBindTarget => .{
            .title = "Unsupported bind target",
            .guidance = "Bind a plain variable to a supported element property, for example <input bind:value={name} />. Supported: bind:value, bind:checked, bind:group, bind:files, bind:open, bind:this.",
        },
        error.UnclosedEach => .{
            .title = "An {#each} block is never closed",
            .guidance = "Close the loop with {/each}.",
        },
        error.NoOpenIf => .{
            .title = "A closing tag has nothing to close",
            .guidance = "A {:else} or {/if} appears without a matching {#if} above it. Check for a stray or duplicated closer.",
        },
        error.ElseAfterElse => .{
            .title = "Duplicate {:else}",
            .guidance = "An {#if} takes a single {:else}. Use {:else if condition} for further branches.",
        },
        error.UnsupportedBlock => .{
            .title = "Unknown block tag",
            .guidance = "Norsa understands {#if}, {#each}, {:else}, {:else if}, {/if} and {/each}. Check the spelling and the space after # or :.",
        },
        error.MissingAppPlaceholder => .{
            .title = "src/index.html has no <Norsa /> placeholder",
            .guidance = "The page body renders into <Norsa />. Add it to the body of src/index.html.",
        },
        error.MissingHtmlHead => .{
            .title = "src/index.html has no </head> tag",
            .guidance = "Norsa injects styles, the page title and scripts before </head>, so src/index.html needs a properly closed head element.",
        },
        error.UnclosedNorsaHead => .{
            .title = "A <norsa:head> block is never closed",
            .guidance = "Close it with </norsa:head> in the same page or layout.",
        },
        error.UnclosedNorsaScript => .{
            .title = "A <norsa:script> block is never closed",
            .guidance = "Close it with </norsa:script>.",
        },
        error.UnclosedTitle => .{
            .title = "A <title> element is never closed",
            .guidance = "Close it with </title> inside <norsa:head>.",
        },
        error.FileNotFound => .{
            .title = "A source file disappeared mid-render",
            .guidance = "The file was there when the request started and gone when it was read again. Check that the project directory is intact.",
        },
        error.OutOfMemory => .{
            .title = "Out of memory while rendering",
            .guidance = "The render ran out of memory. Restart the dev server if it keeps happening.",
        },
        else => .{
            .title = "Unexpected server error",
            .guidance = "The render failed in a way Norsa does not describe yet. The raw error is listed below and in the dev server terminal.",
        },
    };
}

/// True for the failures `bindings.zig` can produce: these are re-attributed
/// to the source file they actually came from, because by the time they fire
/// the page has already been merged with layouts and components.
pub fn isBindingError(err: anyerror) bool {
    return switch (err) {
        error.MissingIfCondition,
        error.MissingEachBinding,
        error.BadEachBinding,
        error.BadBindTarget,
        error.UnclosedEach,
        error.NoOpenIf,
        error.ElseAfterElse,
        error.UnsupportedBlock,
        error.NotABinding,
        error.UnclosedBinding,
        => true,
        else => false,
    };
}

/// One captured failure: the error plus the context recorded while it fired.
/// The context is copied, so a Report stays valid after the render unwinds.
///
/// The accessors take `*const Report` on purpose: they hand out slices that
/// point into this very struct, which would dangle if the receiver were a
/// copy passed by value.
pub const Report = struct {
    err: anyerror,
    url: []const u8,
    where: Where,

    pub fn file(self: *const Report) []const u8 {
        return self.where.file.slice();
    }

    pub fn hint(self: *const Report) []const u8 {
        return self.where.hint.slice();
    }

    /// `src/pages/about/page.nsn:7:3`, just the file, or null when unknown.
    pub fn locationAlloc(self: Report, allocator: std.mem.Allocator) !?[]u8 {
        const path = self.file();
        if (path.len == 0) return null;
        if (self.where.line == 0) {
            const copy = try allocator.dupe(u8, path);
            return copy;
        }
        const text = try std.fmt.allocPrint(allocator, "{s}:{d}:{d}", .{ path, self.where.line, self.where.col });
        return text;
    }
};

/// Snapshots the thread local context for `err` and the request `url`.
///
/// The recorded line is looked up in the file itself before it is kept: the
/// scan ran against a transformed copy of the source, so its line number is
/// only a hint. When the line's text cannot be found exactly once the
/// position is dropped rather than reported against the wrong line.
pub fn capture(io: std.Io, err: anyerror, url: []const u8) Report {
    var report = Report{ .err = err, .url = url, .where = where };
    resolvePosition(io, &report);
    return report;
}

/// Replaces the scanned line number with the line in `report`'s file whose
/// text matches `line_text`.
///
/// The pipeline never compiles the file as it sits on disk: scripts are
/// stripped first and component children are scanned as slices, so the scan's
/// line numbers describe a document no file holds. The line's text survives
/// every such transformation, which makes it a reliable way back — if it
/// appears exactly once in the file, that is the line; if it appears more
/// than once (or not at all) the position is cleared, because a wrong line
/// is worse than none.
fn resolvePosition(io: std.Io, report: *Report) void {
    if (report.where.line == 0) return;
    const text = report.where.line_text.slice();
    if (text.len == 0) return;
    const file = report.file();
    if (file.len == 0) return;

    const source = std.Io.Dir.cwd().readFileAlloc(io, file, std.heap.page_allocator, .limited(512 * 1024)) catch return;
    defer std.heap.page_allocator.free(source);

    var match_line: usize = 0;
    var matches: usize = 0;
    var line: usize = 1;
    var start: usize = 0;
    while (start <= source.len) : (line += 1) {
        const end = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
        if (std.mem.eql(u8, source[start..end], text)) {
            matches += 1;
            match_line = line;
        }
        if (end == source.len) break;
        start = end + 1;
    }
    if (matches == 1) {
        report.where.line = match_line;
    } else {
        report.where.line = 0;
        report.where.col = 0;
    }
}

/// The error page shown in the browser. Deterministic for a given report, so
/// the development fingerprint stays stable while an error persists and flips
/// the moment the source is fixed.
pub fn errorPageAlloc(io: std.Io, allocator: std.mem.Allocator, report: Report) ![]u8 {
    const message = describe(report.err);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, page_head);
    try out.appendSlice(allocator, "<h1>");
    try escapeInto(allocator, &out, message.title);
    try out.appendSlice(allocator, "</h1><p class=\"lede\">");
    try escapeInto(allocator, &out, message.guidance);
    try out.appendSlice(allocator, "</p><div class=\"meta\">");

    const error_name = try errorNameAlloc(allocator, report.err);
    defer allocator.free(error_name);
    try rowInto(allocator, &out, "Error", error_name);
    if (try report.locationAlloc(allocator)) |location| {
        defer allocator.free(location);
        try rowInto(allocator, &out, "Where", location);
    }
    try rowInto(allocator, &out, "Request", report.url);
    const hint = report.hint();
    if (hint.len > 0) try rowInto(allocator, &out, "Note", hint);

    try out.appendSlice(allocator, "</div>");
    try appendSnippet(allocator, &out, io, report);
    try out.appendSlice(allocator, "</div>");
    try out.appendSlice(allocator, page_foot);

    const page = try out.toOwnedSlice(allocator);
    defer allocator.free(page);
    return navigation.injectIntoDocumentAlloc(allocator, page);
}

/// Reads the reported file and shows the lines around the failure.
fn appendSnippet(allocator: std.mem.Allocator, out: *std.ArrayList(u8), io: std.Io, report: Report) !void {
    if (report.where.line == 0) return;
    const file = report.file();
    if (file.len == 0) return;
    const source = std.Io.Dir.cwd().readFileAlloc(io, file, allocator, .limited(512 * 1024)) catch return;
    defer allocator.free(source);
    const html = (try snippetAlloc(allocator, source, report.where.line)) orelse return;
    defer allocator.free(html);
    try out.appendSlice(allocator, "<pre class=\"snippet\">");
    try out.appendSlice(allocator, html);
    try out.appendSlice(allocator, "</pre>");
}

/// The lines around `line` as html, the failing one marked.
///
/// Returns null for a line the source does not have, so a stale position can
/// never invent a snippet.
pub fn snippetAlloc(allocator: std.mem.Allocator, source: []const u8, line: usize) !?[]u8 {
    if (line == 0) return null;
    if (source.len == 0) return null;
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var split = std.mem.splitScalar(u8, source, '\n');
    while (split.next()) |text| try lines.append(allocator, text);
    if (lines.items.len == 0) return null;
    if (line > lines.items.len) return null;

    const target = line - 1;
    const start = target -| 3;
    const end = @min(target + 2, lines.items.len - 1);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index = start;
    while (index <= end) : (index += 1) {
        const failing = index == target;
        try out.appendSlice(allocator, if (failing) "<span class=\"line hl\">" else "<span class=\"line\">");
        try out.appendSlice(allocator, "<span class=\"no\">");
        const number = try std.fmt.allocPrint(allocator, "{d}", .{index + 1});
        defer allocator.free(number);
        try out.appendSlice(allocator, number);
        try out.appendSlice(allocator, "</span>");
        try escapeInto(allocator, &out, lines.items[index]);
        try out.appendSlice(allocator, "</span>\n");
    }
    return try out.toOwnedSlice(allocator);
}

/// The terminal block for one report, without colour codes so it can be
/// tested and composed by the caller.
pub fn formatReportAlloc(allocator: std.mem.Allocator, report: Report) ![]u8 {
    const message = describe(report.err);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "✗ Norsa could not render this page\n");
    try appendField(allocator, &out, "request", report.url);
    const error_name = try errorNameAlloc(allocator, report.err);
    defer allocator.free(error_name);
    const title = try std.fmt.allocPrint(allocator, "{s} ({s})", .{ message.title, error_name });
    defer allocator.free(title);
    try appendField(allocator, &out, "problem", title);
    if (try report.locationAlloc(allocator)) |location| {
        defer allocator.free(location);
        try appendField(allocator, &out, "where", location);
    }
    const hint = report.hint();
    if (hint.len > 0) try appendField(allocator, &out, "note", hint);
    try appendField(allocator, &out, "fix", message.guidance);
    return try out.toOwnedSlice(allocator);
}

fn appendField(allocator: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, value: []const u8) !void {
    const padded = try paddedKeyAlloc(allocator, key);
    defer allocator.free(padded);
    const line = try std.fmt.allocPrint(allocator, "  {s} {s}\n", .{ padded, value });
    defer allocator.free(line);
    try out.appendSlice(allocator, line);
}

/// Keys line up in a terminal block without pulling in a table formatter.
fn paddedKeyAlloc(allocator: std.mem.Allocator, key: []const u8) ![]u8 {
    if (key.len >= 8) return allocator.dupe(u8, key);
    const padded = try allocator.alloc(u8, 8);
    @memcpy(padded[0..key.len], key);
    @memset(padded[key.len..], ' ');
    return padded;
}

/// Prints the report once per distinct failure.
///
/// The development client polls every 700ms, so without this the terminal
/// would repeat the same block for as long as the file stays broken.
pub fn reportOnce(report: Report) void {
    const fingerprint = reportFingerprint(report);
    lockReports();
    const is_new = last_fingerprint != fingerprint;
    if (is_new) last_fingerprint = fingerprint;
    unlockReports();
    if (!is_new) return;

    const text = formatReportAlloc(std.heap.page_allocator, report) catch return;
    defer std.heap.page_allocator.free(text);
    std.debug.print("\x1b[31m{s}\x1b[0m\n", .{text});
}

/// Announces that rendering works again, once.
pub fn recovered() void {
    lockReports();
    const was_broken = last_fingerprint != null;
    last_fingerprint = null;
    unlockReports();
    if (was_broken) std.debug.print("\x1b[32m✓ fixed — Norsa is rendering normally again\x1b[0m\n", .{});
}

// The dedupe state is shared by every connection thread. The critical
// sections only read and write one word, so a spin lock keeps it dependency
// free rather than pulling an Io into the reporter.
var report_mutex: std.atomic.Mutex = .unlocked;
var last_fingerprint: ?u64 = null;

fn lockReports() void {
    while (!report_mutex.tryLock()) std.atomic.spinLoopHint();
}

fn unlockReports() void {
    report_mutex.unlock();
}

fn reportFingerprint(report: Report) u64 {
    var hash = std.hash.Wyhash.init(0);
    hash.update(@errorName(report.err));
    hash.update(report.file());
    hash.update(report.hint());
    hash.update(report.url);
    var position = [2]usize{ report.where.line, report.where.col };
    hash.update(std.mem.asBytes(&position));
    return hash.final();
}

/// The error as it is written in reports: `error.ComponentNotFound`.
fn errorNameAlloc(allocator: std.mem.Allocator, err: anyerror) ![]u8 {
    const text = try std.fmt.allocPrint(allocator, "error.{s}", .{@errorName(err)});
    return text;
}

fn rowInto(allocator: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, value: []const u8) !void {
    try out.appendSlice(allocator, "<div class=\"row\"><span class=\"key\">");
    try escapeInto(allocator, out, key);
    try out.appendSlice(allocator, "</span><span class=\"val\">");
    try escapeInto(allocator, out, value);
    try out.appendSlice(allocator, "</span></div>");
}

fn escapeInto(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |byte| switch (byte) {
        '&' => try out.appendSlice(allocator, "&amp;"),
        '<' => try out.appendSlice(allocator, "&lt;"),
        '>' => try out.appendSlice(allocator, "&gt;"),
        '"' => try out.appendSlice(allocator, "&quot;"),
        else => try out.append(allocator, byte),
    };
}

/// Everything up to the dynamic part of the error page: the head, its inline
/// styles (the generated stylesheet cannot be trusted exactly when it might be
/// the thing that failed) and the card frame.
const page_head =
    \\<!DOCTYPE html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>Norsa — Server error</title>
    \\<style>
    \\:root { color-scheme: dark; }
    \\* { box-sizing: border-box; }
    \\body {
    \\margin: 0; min-height: 100vh; display: flex; align-items: center; justify-content: center;
    \\padding: 40px 20px; background: #0f1115; color: #e6e8ee;
    \\font: 16px/1.6 ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif;
    \\}
    \\.card {
    \\width: 100%; max-width: 840px; background: #161a21; border: 1px solid #262b34;
    \\border-radius: 14px; box-shadow: 0 24px 60px rgba(0, 0, 0, 0.45); overflow: hidden;
    \\}
    \\.top {
    \\display: flex; align-items: center; justify-content: space-between; gap: 12px;
    \\padding: 14px 20px; background: #12151b; border-bottom: 1px solid #232833;
    \\}
    \\.brand { font-weight: 600; letter-spacing: 0.2px; }
    \\.badge {
    \\font: 600 12px/1 ui-monospace, SFMono-Regular, Menlo, monospace; letter-spacing: 0.12em;
    \\color: #ff8b8b; background: rgba(239, 68, 68, 0.12); border: 1px solid rgba(239, 68, 68, 0.35);
    \\padding: 6px 10px; border-radius: 999px; white-space: nowrap;
    \\}
    \\.body { padding: 26px 26px 28px; }
    \\h1 { margin: 0 0 8px; font-size: 24px; line-height: 1.3; }
    \\.lede { margin: 0 0 22px; color: #a7adba; }
    \\.meta { display: grid; gap: 8px; margin: 0 0 20px; }
    \\.row { display: flex; gap: 10px; align-items: baseline; flex-wrap: wrap; }
    \\.key {
    \\min-width: 72px; color: #7d8494;
    \\font: 600 11px/1.4 ui-monospace, SFMono-Regular, Menlo, monospace;
    \\text-transform: uppercase; letter-spacing: 0.1em;
    \\}
    \\.val {
    \\font: 13.5px/1.5 ui-monospace, SFMono-Regular, Menlo, monospace; color: #dfe3ea;
    \\background: #10131a; border: 1px solid #232833; border-radius: 6px; padding: 3px 8px;
    \\word-break: break-word;
    \\}
    \\.snippet {
    \\margin: 0; background: #0d1016; border: 1px solid #232833; border-radius: 10px;
    \\padding: 12px 0; overflow-x: auto;
    \\}
    \\.snippet .line {
    \\display: block; white-space: pre; padding: 1px 16px;
    \\font: 13px/1.55 ui-monospace, SFMono-Regular, Menlo, monospace; color: #9aa2b1;
    \\}
    \\.snippet .no {
    \\display: inline-block; width: 40px; margin-right: 14px; text-align: right;
    \\color: #4d5566; user-select: none;
    \\}
    \\.snippet .hl { background: rgba(239, 68, 68, 0.12); color: #ffd9d9; }
    \\.snippet .hl .no { color: #ff8b8b; }
    \\.foot {
    \\display: flex; justify-content: space-between; gap: 12px; flex-wrap: wrap;
    \\padding: 14px 20px; border-top: 1px solid #232833; background: #12151b;
    \\color: #7d8494; font-size: 13.5px;
    \\}
    \\</style>
    \\</head>
    \\<body>
    \\<main class="card">
    \\<div class="top"><span class="brand">Norsa 🌿</span><span class="badge">SERVER ERROR</span></div>
    \\<div class="body">
;

/// The card footer: how the page behaves while the error is still there.
const page_foot =
    \\<footer class="foot"><span>Fix the file and save — this page refreshes itself.</span>
    \\<span>ns dev keeps running</span></footer>
    \\</main>
    \\</body>
    \\</html>
;

test "positions are 1-based line and column of the failing index" {
    reset();
    at("one\ntwo\nthree", 5);
    try std.testing.expectEqual(@as(usize, 2), where.line);
    try std.testing.expectEqual(@as(usize, 2), where.col);

    at("only", 0);
    try std.testing.expectEqual(@as(usize, 1), where.line);
    try std.testing.expectEqual(@as(usize, 1), where.col);
}

test "file switches clear the position and empty names are ignored" {
    reset();
    beginDocument("src/pages/page.nsn");
    at("<p>\n</p>", 4);
    setFile("");
    try std.testing.expectEqualStrings("src/pages/page.nsn", where.file.slice());
    try std.testing.expectEqual(@as(usize, 2), where.line);

    setFile("src/pages/layout.nsn");
    try std.testing.expectEqualStrings("src/pages/layout.nsn", where.file.slice());
    try std.testing.expectEqual(@as(usize, 0), where.line);
}

test "snippets mark the failing line and escape the source" {
    const allocator = std.testing.allocator;
    const source = "line one\nline two\nline three\nline four\nline five\nline six";
    const html = (try snippetAlloc(allocator, source, 3)) orelse return error.TestUnexpectedResult;
    defer allocator.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "class=\"line hl\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, ">3</span>line three") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "line one") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "line six") == null);

    const escaping = (try snippetAlloc(allocator, "<div class=\"{x}\">", 1)) orelse return error.TestUnexpectedResult;
    defer allocator.free(escaping);
    try std.testing.expect(std.mem.indexOf(u8, escaping, "&lt;div") != null);
    try std.testing.expect(std.mem.indexOf(u8, escaping, "&quot;") != null);

    // a position the source does not have invents nothing
    try std.testing.expect((try snippetAlloc(allocator, source, 99)) == null);
    try std.testing.expect((try snippetAlloc(allocator, "", 1)) == null);
}

test "every render error explains itself" {
    const errors = [_]anyerror{
        error.ComponentNotFound,
        error.UnclosedBinding,
        error.MissingIfCondition,
        error.MissingHtmlHead,
        error.SomethingNeverSeen,
    };
    for (errors) |err| {
        const message = describe(err);
        try std.testing.expect(message.title.len > 0);
        try std.testing.expect(message.guidance.len > 0);
    }
    try std.testing.expect(!std.mem.eql(u8, describe(error.UnclosedBinding).title, describe(error.ComponentNotFound).title));
}

test "binding failures are recognised for re-attribution" {
    try std.testing.expect(isBindingError(error.UnclosedEach));
    try std.testing.expect(isBindingError(error.MissingIfCondition));
    try std.testing.expect(!isBindingError(error.ComponentNotFound));
    try std.testing.expect(!isBindingError(error.MissingHtmlHead));
}

test "the error page carries the report and stays deterministic" {
    const allocator = std.testing.allocator;
    reset();
    beginDocument("src/pages/about/page.nsn");
    setHint("no file matching \"SideBar.nsn\" anywhere under src/");

    const report = capture(std.testing.io, error.ComponentNotFound, "/about/test1");
    const first = try errorPageAlloc(std.testing.io, allocator, report);
    defer allocator.free(first);
    const second = try errorPageAlloc(std.testing.io, allocator, report);
    defer allocator.free(second);

    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(std.mem.indexOf(u8, first, "Component not found") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "error.ComponentNotFound") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "/about/test1") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "SideBar.nsn") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "data-norsa-runtime=\"nav\"") != null);
    // no position was recorded, so no source is invented
    try std.testing.expect(std.mem.indexOf(u8, first, "class=\"snippet\"") == null);
}

test "the terminal block names the request, the file and the fix" {
    const allocator = std.testing.allocator;
    reset();
    beginDocument("src/pages/about/layout.nsn");
    at("<a>\n<SideBar />", 4);

    const report = capture(std.testing.io, error.UnclosedComponent, "/about?x=1");
    const text = try formatReportAlloc(allocator, report);
    defer allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "✗ Norsa could not render") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "/about?x=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "error.UnclosedComponent") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "src/pages/about/layout.nsn:2:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "closing tag") != null);
}

test "capture finds the recorded line in the real file, not the scanned copy" {
    const allocator = std.testing.allocator;
    // The scan runs against a script-stripped copy, so its line numbers are
    // wrong; the line's text is what leads back to the file. The fixture is
    // this very module, and the expectation is derived from it so the test
    // does not break when the file is edited.
    const source = std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/diagnostic.zig", allocator, .limited(512 * 1024)) catch return error.SkipZigTest;
    defer allocator.free(source);

    var unique: ?struct { text: []const u8, line: usize } = null;
    {
        var line: usize = 1;
        var start: usize = 0;
        while (start <= source.len) : (line += 1) {
            const end = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
            const text = source[start..end];
            if (text.len > 0 and countLines(source, text) == 1) {
                unique = .{ .text = text, .line = line };
                break;
            }
            if (end == source.len) break;
            start = end + 1;
        }
    }
    const chosen = unique orelse return error.SkipZigTest;

    // The scanned copy puts that same line somewhere else entirely.
    reset();
    beginDocument("src/diagnostic.zig");
    var scanned: std.ArrayList(u8) = .empty;
    defer scanned.deinit(allocator);
    try scanned.appendSlice(allocator, "filler one\nfiller two\n");
    try scanned.appendSlice(allocator, chosen.text);
    try scanned.appendSlice(allocator, "\n");
    at(scanned.items, scanned.items.len - chosen.text.len - 1);

    const report = capture(std.testing.io, error.ComponentNotFound, "/");
    try std.testing.expectEqual(chosen.line, report.where.line);

    // A line that is not unique in the file resolves to no line at all:
    // reporting some other occurrence would send the reader to wrong code.
    reset();
    beginDocument("src/diagnostic.zig");
    const duplicated = findDuplicatedLine(source) orelse return error.SkipZigTest;
    var copy: std.ArrayList(u8) = .empty;
    defer copy.deinit(allocator);
    try copy.appendSlice(allocator, duplicated);
    at(copy.items, 0);
    const ambiguous = capture(std.testing.io, error.ComponentNotFound, "/");
    try std.testing.expectEqual(@as(usize, 0), ambiguous.where.line);
}

fn countLines(source: []const u8, text: []const u8) usize {
    var found: usize = 0;
    var start: usize = 0;
    while (start <= source.len) {
        const end = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
        if (std.mem.eql(u8, source[start..end], text)) found += 1;
        if (end == source.len) break;
        start = end + 1;
    }
    return found;
}

fn findDuplicatedLine(source: []const u8) ?[]const u8 {
    var start: usize = 0;
    while (start <= source.len) {
        const end = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
        const text = source[start..end];
        if (text.len > 0 and countLines(source, text) > 1) return text;
        if (end == source.len) break;
        start = end + 1;
    }
    return null;
}

test "reports copy the context they capture" {
    reset();
    beginDocument("src/pages/page.nsn");
    at("{#if }\n</p>", 4);
    const report = capture(std.testing.io, error.MissingIfCondition, "/");

    // the thread moves on: the report must not follow it
    beginDocument("src/pages/other.nsn");
    try std.testing.expectEqualStrings("src/pages/page.nsn", report.file());
    try std.testing.expectEqual(@as(usize, 1), report.where.line);
    try std.testing.expectEqual(@as(usize, 5), report.where.col);
    const location = (try report.locationAlloc(std.testing.allocator)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(location);
    try std.testing.expectEqualStrings("src/pages/page.nsn:1:5", location);
}
