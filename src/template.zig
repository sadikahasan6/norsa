const std = @import("std");
const script = @import("script.zig");
const bindings = @import("bindings.zig");
const diagnostic = @import("diagnostic.zig");
const navigation = @import("navigation.zig");

/// One layout of the chain: its source plus the path it came from, which is
/// what lets a failure inside a layout name that file instead of the page.
pub const Source = struct {
    path: []const u8,
    contents: []const u8,
};

/// One stretch of `<norsa:script>` code inside the composed script body, with
/// everything a browser error needs to name the file, line and word it came
/// from. `file` and `content` are owned by the compose run.
const ScriptSeg = struct {
    /// File the lines come from, e.g. `src/pages/page.nsn`.
    file: []u8,
    /// 1-based line inside the part's text where this segment starts.
    local_line: usize,
    /// 1-based line in `file` the segment's first line comes from.
    line: usize,
    /// How many lines the segment covers.
    n: usize,
    /// The original text of those lines, as they sit in `file`.
    content: []u8,
};

/// A piece of the composed script body together with the segments it carries.
const ScriptPart = struct {
    text: []const u8,
    segs: []const ScriptSeg,
};

/// A segment resolved to its final body line, ready for the source map.
const MappedSeg = struct {
    file: []const u8,
    /// 1-based line inside the composed script body.
    body_line: usize,
    line: usize,
    n: usize,
    content: []const u8,
};

fn countLines(text: []const u8) usize {
    return std.mem.count(u8, text, "\n");
}

/// Line `index` (0-based) of `content`, without its trailing newline.
fn lineSlice(content: []const u8, index: usize) []const u8 {
    var start: usize = 0;
    var seen: usize = 0;
    var i: usize = 0;
    while (i < content.len) : (i += 1) {
        if (content[i] != '\n') continue;
        if (seen == index) return content[start..i];
        seen += 1;
        start = i + 1;
    }
    if (seen == index) return content[start..];
    return "";
}

/// The origin of line `input_line` (1-based within the merged script): the
/// file line it was written on and its original text, or null when the line
/// is a separator the merge inserted rather than something a file holds.
fn originOf(merged: []const u8, blocks: []const script.Block, input_line: usize) ?struct { line: usize, text: []const u8 } {
    for (blocks) |block| {
        const first = countLines(merged[0..block.offset]) + 1;
        const last = first + countLines(block.content);
        if (input_line < first or input_line > last) continue;
        const rel = input_line - first;
        return .{ .line = block.line + rel, .text = lineSlice(block.content, rel) };
    }
    return null;
}

fn freeSegments(allocator: std.mem.Allocator, segments: *std.ArrayList(ScriptSeg)) void {
    for (segments.items) |segment| {
        allocator.free(segment.file);
        allocator.free(segment.content);
    }
    segments.deinit(allocator);
}

/// The router's generated `page`/`slug` state scripts that sit in front of the
/// page: they live in no file, so their lines are skipped and every line after
/// them shifted back. A dynamic route carries both blocks, a static one only
/// `page`.
const PagePrefix = struct {
    /// Lines the generated blocks occupy in the composed page.
    lines: usize,
    /// Leading `<norsa:script>` blocks they occupy.
    blocks: usize,
};

fn pageStatePrefix(page: []const u8) PagePrefix {
    // The router's generated state blocks live in no file, so their lines are
    // skipped and every line after them shifted back. Match only the exact
    // injected names so a user script starting with `const` is never hidden.
    const generated = [_][]const u8{
        "<norsa:script>const norsa = ",
        "<norsa:script>const page = ",
        "<norsa:script>const slug = ",
        "<norsa:script>const __n_formAction = ",
        "<norsa:script>const __n_formData = ",
    };
    var lines: usize = 0;
    var blocks: usize = 0;
    var rest = page;
    while (true) {
        var matched = false;
        for (generated) |prefix| {
            if (std.mem.startsWith(u8, rest, prefix)) {
                matched = true;
                break;
            }
        }
        if (!matched) break;
        const close = std.mem.indexOf(u8, rest, "</norsa:script>") orelse break;
        var end = close + "</norsa:script>".len;
        if (end < rest.len and rest[end] == '\n') end += 1;
        lines += countLines(rest[0..end]);
        blocks += 1;
        rest = rest[end..];
    }
    return .{ .lines = lines, .blocks = blocks };
}

/// Seed JSON for `window.__norsaData`, produced by the router from
/// `<norsa:data>` declarations (see data.zig) for the render in flight.
/// Thread-local like the diagnostic file: set before composing, cleared
/// after, so concurrent renders never share a seed.
pub threadlocal var data_seed_json: ?[]const u8 = null;

pub fn composeDocumentAlloc(io: std.Io, allocator: std.mem.Allocator, index: []const u8, layout: ?[]const u8, page: []const u8) ![]u8 {
    if (layout) |single| {
        const layouts = [_]Source{.{ .path = "", .contents = single }};
        return composeDocumentWithLayoutsAlloc(io, allocator, index, &layouts, page);
    }
    const layouts = [_]Source{};
    return composeDocumentWithLayoutsAlloc(io, allocator, index, &layouts, page);
}

/// Composes `page` inside every layout of `layouts`, which is ordered
/// outermost-first: `layouts[0]` is the project root layout and the last entry
/// is the layout sitting directly next to the page. Markup nests from the
/// inside out (each `<slot />` receives the result of the previous layout),
/// while `<norsa:head>` contents and `<norsa:script>` blocks are emitted in
/// the opposite order so the outermost layout always comes first.
///
/// A failure is re-attributed before it leaves: bindings compile against the
/// merged document, so `attributeBindingFailure` recompiles the raw sources to
/// find which of them the error really came from.
/// One component file the composer expanded, and how many times it appeared.
pub const ComponentUse = struct {
    path: []u8,
    count: u32 = 1,
};

/// One named phase of a render, for the toolbar's timeline waterfall.
///
/// `start_ms` is when the phase began, relative to the first mark, and
/// `dur_ms` how long it ran until the next mark closed it. `component`
/// groups phases by the part of the pipeline that ran them (`Timer` for the
/// router's own steps, `Template` for composition), mirroring the segment
/// kinds other frameworks' toolbars show.
pub const Segment = struct {
    name: []u8,
    component: []u8,
    start_ms: f64,
    dur_ms: f64,
};

/// What a composition pulled from disk, for the development toolbar.
///
/// The composer already knows every component it reads; recording them here
/// keeps the toolbar honest (a component nested three levels deep is reported
/// exactly as the renderer saw it) instead of re-scanning sources in the
/// browser. Layouts are recorded by the router, which owns the chain.
pub const Usage = struct {
    components: std.ArrayListUnmanaged(ComponentUse) = .empty,
    /// Closed render phases, in the order they ran. Filled by `mark` calls
    /// from the router and the composer; see `Segment`.
    segments: std.ArrayListUnmanaged(Segment) = .empty,
    /// Nanosecond reading of the first mark; every segment start is relative
    /// to it. Zero until the first `mark`.
    t_origin: i128 = 0,
    /// When the currently open phase started, in nanoseconds.
    t_pending_since: i128 = 0,
    /// The open phase's name and component, owned until it closes.
    t_pending_name: ?[]u8 = null,
    t_pending_component: ?[]u8 = null,

    /// Adds one expansion of `path`, counting repeats instead of listing the
    /// same file again.
    pub fn addComponent(self: *Usage, allocator: std.mem.Allocator, path: []const u8) !void {
        for (self.components.items) |*entry| {
            if (std.mem.eql(u8, entry.path, path)) {
                entry.count += 1;
                return;
            }
        }
        const owned = try allocator.dupe(u8, path);
        errdefer allocator.free(owned);
        try self.components.append(allocator, .{ .path = owned });
    }

    fn nowNs(io: std.Io) i128 {
        return std.Io.Timestamp.now(io, .awake).nanoseconds;
    }

    fn nsToMs(ns: i128) f64 {
        return @as(f64, @floatFromInt(@as(i64, @intCast(ns)))) / 1_000_000.0;
    }

    /// Closes the open phase at `now`, appending it to `segments`.
    fn closePending(self: *Usage, allocator: std.mem.Allocator, now: i128) !void {
        const name = self.t_pending_name orelse return;
        const component = self.t_pending_component.?;
        self.t_pending_name = null;
        self.t_pending_component = null;
        errdefer {
            allocator.free(name);
            allocator.free(component);
        }
        try self.segments.append(allocator, .{
            .name = name,
            .component = component,
            .start_ms = nsToMs(self.t_pending_since - self.t_origin),
            .dur_ms = nsToMs(now - self.t_pending_since),
        });
    }

    /// Opens a new phase named `name` in `component`, closing the previous
    /// one. Marks are sequential boundaries: a phase's duration is the span
    /// until the next mark (or `finish`). Callers guard with `if (usage)`,
    /// so production renders never pay for the clock.
    pub fn mark(self: *Usage, io: std.Io, allocator: std.mem.Allocator, name: []const u8, component: []const u8) !void {
        const now = nowNs(io);
        if (self.t_origin == 0) self.t_origin = now;
        try self.closePending(allocator, now);
        self.t_pending_name = try allocator.dupe(u8, name);
        errdefer if (self.t_pending_name) |pending| {
            allocator.free(pending);
            self.t_pending_name = null;
        };
        self.t_pending_component = try allocator.dupe(u8, component);
        self.t_pending_since = now;
    }

    /// Closes the open phase without opening another. Call once per render,
    /// on both the redirect and the normal return paths.
    pub fn finish(self: *Usage, io: std.Io, allocator: std.mem.Allocator) !void {
        if (self.t_origin == 0) return;
        try self.closePending(allocator, nowNs(io));
    }

    pub fn deinit(self: *Usage, allocator: std.mem.Allocator) void {
        for (self.components.items) |entry| allocator.free(entry.path);
        self.components.deinit(allocator);
        for (self.segments.items) |segment| {
            allocator.free(segment.name);
            allocator.free(segment.component);
        }
        self.segments.deinit(allocator);
        if (self.t_pending_name) |name| allocator.free(name);
        if (self.t_pending_component) |component| allocator.free(component);
    }
};

pub fn composeDocumentWithLayoutsAlloc(io: std.Io, allocator: std.mem.Allocator, index: []const u8, layouts: []const Source, page: []const u8) ![]u8 {
    return composeDocumentWithLayoutsUsageAlloc(io, allocator, index, layouts, page, null);
}

pub fn composeDocumentWithLayoutsUsageAlloc(io: std.Io, allocator: std.mem.Allocator, index: []const u8, layouts: []const Source, page: []const u8, usage: ?*Usage) ![]u8 {
    return composeInnerAlloc(io, allocator, index, layouts, page, usage) catch |err| {
        attributeBindingFailure(io, allocator, err, index, layouts, page);
        return err;
    };
}

fn composeInnerAlloc(io: std.Io, allocator: std.mem.Allocator, index: []const u8, layouts: []const Source, page: []const u8, usage: ?*Usage) ![]u8 {
    if (usage) |u| try u.mark(io, allocator, "Extract page", "Template");
    const page_extracted = try script.extractAlloc(allocator, page);
    defer allocator.free(page_extracted.source);
    defer allocator.free(page_extracted.script);
    defer allocator.free(page_extracted.blocks);

    // The map the browser reads turns a line inside the composed script back
    // into the file it was written in. The page's own file is the document
    // root the router recorded; without one (a bare compose) there is nothing
    // to name and the page's segments are simply left out.
    // The page's own markup has to balance; an unclosed element would be
    // repaired silently by the browser otherwise.
    const page_file = diagnostic.rootFile();
    try validateMarkup(allocator, page_extracted.source, page_file);

    const page_prefix = pageStatePrefix(page);
    var page_segments: std.ArrayList(ScriptSeg) = .empty;
    defer freeSegments(allocator, &page_segments);
    for (page_extracted.blocks, 0..) |block, block_index| {
        if (page_file.len == 0) break;
        // The router's generated state blocks belong to no file, and they are
        // what shifts the lines of everything after them.
        if (block_index < page_prefix.blocks) continue;
        try page_segments.append(allocator, .{
            .file = try allocator.dupe(u8, page_file),
            .local_line = countLines(page_extracted.script[0..block.offset]) + 1,
            .line = block.line - page_prefix.lines,
            .n = countLines(block.content) + 1,
            .content = try allocator.dupe(u8, block.content),
        });
    }

    var component_scripts: std.ArrayList(u8) = .empty;
    defer component_scripts.deinit(allocator);
    var component_segments: std.ArrayList(ScriptSeg) = .empty;
    defer freeSegments(allocator, &component_segments);
    var component_id: usize = 0;
    // The page is expanded against its own file, not whatever file the caller
    // last recorded: the router names `src/index.html` before it hands the
    // document over for binding attribution, and a component tag that cannot
    // be found has to be reported at the page that wrote it.
    if (usage) |u| try u.mark(io, allocator, "Expand page components", "Template");
    const expanded_page = try expandComponentsAlloc(io, allocator, page_extracted.source, page_file, 0, &component_scripts, &component_segments, &component_id, &.{}, "", &.{}, usage);
    defer allocator.free(expanded_page);
    const page_parts = try extractHeadAlloc(allocator, expanded_page);
    defer allocator.free(page_parts.body);
    defer allocator.free(page_parts.head);

    var app: []u8 = try allocator.dupe(u8, page_parts.body);
    defer allocator.free(app);
    var head_contents: []u8 = try allocator.dupe(u8, page_parts.head);
    defer allocator.free(head_contents);

    if (usage) |u| try u.mark(io, allocator, "Collect layout scripts", "Template");
    // Layout scripts run outermost-first, so they are collected up front while
    // the markup below is folded inside-out.
    var layout_scripts: std.ArrayList(u8) = .empty;
    defer layout_scripts.deinit(allocator);
    var layout_segments: std.ArrayList(ScriptSeg) = .empty;
    defer freeSegments(allocator, &layout_segments);
    for (layouts) |layout| {
        diagnostic.setFile(layout.path);
        const extracted = try script.extractAlloc(allocator, layout.contents);
        defer allocator.free(extracted.source);
        defer allocator.free(extracted.script);
        defer allocator.free(extracted.blocks);
        try validateMarkup(allocator, extracted.source, layout.path);
        if (extracted.script.len == 0) continue;
        // Lines already in the buffer sit above this layout's own, so its
        // segments start counting from the next line the body will use.
        const base = countLines(layout_scripts.items);
        if (layout.path.len > 0) {
            for (extracted.blocks) |block| {
                try layout_segments.append(allocator, .{
                    .file = try allocator.dupe(u8, layout.path),
                    .local_line = base + countLines(extracted.script[0..block.offset]) + 1,
                    .line = block.line,
                    .n = countLines(block.content) + 1,
                    .content = try allocator.dupe(u8, block.content),
                });
            }
        }
        try layout_scripts.appendSlice(allocator, extracted.script);
        try layout_scripts.append(allocator, '\n');
    }

    if (usage) |u| try u.mark(io, allocator, "Expand layouts", "Template");
    var layout_index = layouts.len;
    while (layout_index > 0) {
        layout_index -= 1;
        diagnostic.setFile(layouts[layout_index].path);
        const extracted = try script.extractAlloc(allocator, layouts[layout_index].contents);
        defer allocator.free(extracted.source);
        defer allocator.free(extracted.script);
        defer allocator.free(extracted.blocks);

        const expanded_layout = try expandComponentsAlloc(io, allocator, extracted.source, layouts[layout_index].path, 0, &component_scripts, &component_segments, &component_id, &.{}, "", &.{}, usage);
        defer allocator.free(expanded_layout);
        const layout_parts = try extractHeadAlloc(allocator, expanded_layout);
        defer allocator.free(layout_parts.body);
        defer allocator.free(layout_parts.head);

        const nested_app = try replacePlaceholderAlloc(allocator, layout_parts.body, "<slot />", app);
        allocator.free(app);
        app = nested_app;

        const layout_head = if (containsTitle(page_parts.head))
            try removeTitlesAlloc(allocator, layout_parts.head)
        else
            try allocator.dupe(u8, layout_parts.head);
        defer allocator.free(layout_head);
        const nested_head = try std.fmt.allocPrint(allocator, "{s}{s}", .{ layout_head, head_contents });
        allocator.free(head_contents);
        head_contents = nested_head;
    }

    if (usage) |u| try u.mark(io, allocator, "Compile bindings", "Template");
    // Compile bindings once for head and body so marker ids stay unique, and
    // collect the JavaScript that rebinds them to the script state. The
    // document being compiled is the merged one, so point the report back at
    // the document the request asked for; a failure is re-attributed to the
    // real source file by `attributeBindingFailure` on its way out.
    diagnostic.restoreRoot();
    var next_id: usize = 0;
    var bindings_js: std.ArrayList(u8) = .empty;
    defer bindings_js.deinit(allocator);

    // Static-evaluation environment for server pre-rendering: seeded rows
    // plus literal-initialized script variables, in execution order.
    const env_json = try bindings.buildEnvJsonAlloc(allocator, &.{ layout_scripts.items, page_extracted.script, component_scripts.items }, data_seed_json);
    defer allocator.free(env_json);

    const compiled_head = try compileAndCollectAlloc(allocator, head_contents, &next_id, &bindings_js, env_json);
    defer allocator.free(compiled_head);
    const compiled_app = try compileAndCollectAlloc(allocator, app, &next_id, &bindings_js, env_json);
    defer allocator.free(compiled_app);

    if (usage) |u| try u.mark(io, allocator, "Assemble document", "Template");
    diagnostic.setFile("src/index.html");
    var document = try replacePlaceholderAlloc(allocator, index, "<Norsa />", compiled_app);
    defer allocator.free(document);

    const document_with_head = if (compiled_head.len == 0)
        try allocator.dupe(u8, document)
    else blk: {
        const head_end = std.mem.indexOf(u8, document, "</head>") orelse return error.MissingHtmlHead;
        break :blk try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{
            document[0..head_end],
            compiled_head,
            document[head_end..],
        });
    };
    defer allocator.free(document_with_head);

    // Generated state blocks (form fields, `page`, `norsa`) do not by
    // themselves justify the runtime: `page_prefix` counts how many leading
    // blocks the router injected, and those are only read by user scripts
    // and bindings — both of which trigger the block on their own. A page
    // with neither (a plain text page, say) ships without the ~10 KB
    // bindings preamble. Plain-string event attributes such as
    // onclick="goto('/x')" also need the runtime's globals, so their
    // presence in the merged markup opts the page back in.
    const markup_uses_runtime = std.mem.indexOf(u8, document_with_head, "goto(") != null or
        std.mem.indexOf(u8, document_with_head, "redirect(") != null or
        std.mem.indexOf(u8, document_with_head, "query(") != null or
        std.mem.indexOf(u8, document_with_head, "formData(") != null or
        std.mem.indexOf(u8, document_with_head, "onMount(") != null or
        std.mem.indexOf(u8, document_with_head, "onDestroy(") != null;
    const needs_script = layout_scripts.items.len > 0 or
        page_extracted.blocks.len > page_prefix.blocks or
        component_scripts.items.len > 0 or
        bindings_js.items.len > 0 or
        markup_uses_runtime or
        data_seed_json != null;
    const document_with_script = if (needs_script) blk: {
        // Destroy-scope tags ride on the same line as each part's first line
        // (no newline added), so source-map line numbers stay aligned.
        // Layout registrations are layout-scoped; the page tag resets the
        // scope before page (and component) code runs. See onDestroy in
        // bindings.zig.
        const layout_text = if (layout_scripts.items.len > 0)
            try std.fmt.allocPrint(allocator, "__n.setScope(\"layout\");{s}", .{layout_scripts.items})
        else
            try allocator.dupe(u8, "");
        defer allocator.free(layout_text);
        const page_text = if (page_extracted.script.len > 0)
            try std.fmt.allocPrint(allocator, "__n.setScope(\"page\");{s}", .{page_extracted.script})
        else
            try allocator.dupe(u8, "");
        defer allocator.free(page_text);
        const parts = [_]ScriptPart{
            .{ .text = layout_text, .segs = layout_segments.items },
            .{ .text = page_text, .segs = page_segments.items },
            .{ .text = component_scripts.items, .segs = component_segments.items },
        };
        const block = try buildScriptBlockAlloc(allocator, &parts, bindings_js.items);
        defer allocator.free(block);
        // The seed rides in its own script element immediately before the
        // runtime block, so layout scripts (which run first inside it) and
        // every binding after them can already read `__norsaData`.
        const document_with_payload = payload_blk: {
            // The shared runtime ships once as a hashed asset (see
            // bindings.runtimeAssetName) and its tag rides in <head>: body
            // swaps replace every body script, so a body-hosted tag would
            // be removed and re-appended on each navigation, re-executing
            // the runtime into a fresh instance whose registries race the
            // outgoing instance's listeners. In <head> it executes exactly
            // once (before any body script reads the `__n` global) and
            // survives every swap untouched (mergeHead skips scripts).
            const asset_name = try bindings.runtimeAssetName(allocator);
            defer allocator.free(asset_name);
            const tag = try std.fmt.allocPrint(allocator, "<script src=\"/{s}\"></script>\n", .{asset_name});
            defer allocator.free(tag);
            const with_tag = try insertBeforeCloseTagAlloc(allocator, document_with_head, "</head>", tag);
            defer allocator.free(with_tag);
            if (data_seed_json) |seed| {
                const seeded = try std.fmt.allocPrint(allocator, "<script>globalThis.__norsaData = {s};</script>\n{s}", .{ seed, block });
                defer allocator.free(seeded);
                break :payload_blk try insertBeforeCloseTagAlloc(allocator, with_tag, "</body>", seeded);
            }
            break :payload_blk try insertBeforeCloseTagAlloc(allocator, with_tag, "</body>", block);
        };
        break :blk document_with_payload;
    } else try allocator.dupe(u8, document_with_head);
    defer allocator.free(document_with_script);

    const stylesheet_link = "<link rel=\"stylesheet\" href=\"/_norsa.css\">";
    const with_stylesheet = if (std.mem.indexOf(u8, document_with_script, stylesheet_link) != null)
        try allocator.dupe(u8, document_with_script)
    else blk: {
        const head_end = std.mem.indexOf(u8, document_with_script, "</head>") orelse return error.MissingHtmlHead;
        break :blk try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{
            document_with_script[0..head_end],
            stylesheet_link,
            document_with_script[head_end..],
        });
    };
    defer allocator.free(with_stylesheet);

    // Every document carries the client-side navigation runtime in its head:
    // it is what keeps link clicks, `goto`/`redirect` and dev-server hot
    // updates from reloading the whole page.
    return navigation.injectIntoDocumentAlloc(allocator, with_stylesheet);
}

/// Re-attributes a binding failure to the source file it came from.
///
/// Bindings compile against the merged document — page inside layouts, with
/// components expanded and the `page` state script prepended — so the position
/// recorded there belongs to a document no file on disk holds. Recompiling the
/// raw sources finds the file that fails with the very same error; when none
/// does, the report falls back to the document the request asked for and drops
/// the position rather than guess.
fn attributeBindingFailure(io: std.Io, allocator: std.mem.Allocator, err: anyerror, index: []const u8, layouts: []const Source, page: []const u8) void {
    if (!diagnostic.isBindingError(err)) return;
    diagnostic.clearPosition();

    const root = diagnostic.rootFile();
    if (root.len > 0 and failsWith(allocator, err, stripPageState(page))) {
        diagnostic.nameFile(root);
        return;
    }
    for (layouts) |layout| {
        if (layout.path.len == 0) continue;
        if (failsWith(allocator, err, layout.contents)) {
            diagnostic.nameFile(layout.path);
            return;
        }
    }
    if (index.len > 0 and failsWith(allocator, err, index)) {
        diagnostic.nameFile("src/index.html");
        return;
    }
    if (scanComponentsForFailure(io, allocator, err)) return;
    diagnostic.restoreRoot();
}

/// True when compiling `source` fails with exactly `want`: the same two steps
/// (extract the scripts, then compile the markup) a real render takes.
fn failsWith(allocator: std.mem.Allocator, want: anyerror, source: []const u8) bool {
    var next_id: usize = 0;
    const extracted = script.extractAlloc(allocator, source) catch return false;
    defer allocator.free(extracted.source);
    defer allocator.free(extracted.script);
    defer allocator.free(extracted.blocks);
    const compiled = bindings.compileAlloc(allocator, extracted.source, &next_id) catch |err| {
        return err == want;
    };
    allocator.free(compiled.html);
    allocator.free(compiled.js);
    return false;
}

/// Looks for `want` in the component and section templates under src/, which
/// a page failure can also come from. Only runs once a render has failed.
/// The candidate list comes from the component index (snapshot under lock);
/// the `.nsn` suffix filter stays case-sensitive, as the walk did.
fn scanComponentsForFailure(io: std.Io, allocator: std.mem.Allocator, want: anyerror) bool {
    ensureComponentIndex(io);
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
    }
    {
        component_index_mutex.lockUncancelable(io);
        defer component_index_mutex.unlock(io);
        for (component_index.all.items) |rel| {
            if (!std.mem.endsWith(u8, std.fs.path.basename(rel), ".nsn")) continue;
            const path = std.fmt.allocPrint(allocator, "src/{s}", .{rel}) catch continue;
            paths.append(allocator, path) catch {
                allocator.free(path);
                continue;
            };
        }
    }
    for (paths.items) |path| {
        const source = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch continue;
        defer allocator.free(source);
        if (failsWith(allocator, want, source)) {
            // `nameFile` copies the bytes, so the path can be freed below.
            diagnostic.nameFile(path);
            return true;
        }
    }
    return false;
}

/// The page without the `page` state script the router prepends to it: the
/// raw file is what a recompile has to see for line numbers to line up.
fn stripPageState(page: []const u8) []const u8 {
    const prefix = "<norsa:script>const page = ";
    if (!std.mem.startsWith(u8, page, prefix)) return page;
    const close = std.mem.indexOf(u8, page, "</norsa:script>") orelse return page;
    const rest = page[close + "</norsa:script>".len ..];
    return if (rest.len > 0 and rest[0] == '\n') rest[1..] else rest;
}

/// Runs the binding compiler and appends the produced JavaScript to `js_out`,
/// returning the rewritten markup.
fn compileAndCollectAlloc(allocator: std.mem.Allocator, source: []const u8, next_id: *usize, js_out: *std.ArrayList(u8), env_json: ?[]const u8) ![]u8 {
    const compiled = try bindings.compileAllocSeeded(allocator, source, next_id, env_json);
    errdefer allocator.free(compiled.html);
    errdefer allocator.free(compiled.js);
    try js_out.appendSlice(allocator, compiled.js);
    allocator.free(compiled.js);
    return compiled.html;
}

/// Wraps the runtime, the transpiled `<norsa:script>` code and the binding
/// updates into one blocking script that runs after the markup it targets.
///
/// The script travels with a JSON map of its user-written lines: every line
/// the browser can report an error against is tied to its file, its line in
/// that file and its original text, so the dev overlay can say `file:line`
/// and underline the word instead of showing a line inside an anonymous
/// script. The map is a separate element so it still parses when the script
/// itself does not.
/// Runs the page's `Actions[__n_formAction]()` for the form that was submitted.
///
/// It is appended after every script part, because `Actions` is declared by the
/// page's own script, and before the first flush so an action that only changes
/// state is on screen immediately. A successful action then revisits the path
/// without its action marker: the page script runs again, which is what lets a
/// query see the write instead of the rows fetched before it.
const form_action_dispatch_js =
    \\if (typeof __n_formAction === 'string' && __n_formAction.length > 0 && typeof Actions !== 'undefined' && Actions && typeof Actions[__n_formAction] === 'function') {
    \\let __n_action_result;
    \\try { __n_action_result = Actions[__n_formAction](); }
    \\catch (err) { if (typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else throw err; }
    \\if (__n_action_result && typeof goto === 'function') goto(location.pathname);
    \\}
;

fn buildScriptBlockAlloc(allocator: std.mem.Allocator, parts: []const ScriptPart, bindings_js: []const u8) ![]u8 {
    var mapped: std.ArrayList(MappedSeg) = .empty;
    defer mapped.deinit(allocator);

    // Where each part starts in the body: the shared runtime is an external
    // asset (see payload assembly in composeInnerAlloc), so the body opens
    // with the `try {` line, then the `__n.reset();` line (see below), and
    // every part (when it has text) is followed by one newline of its own.
    var line: usize = 3;
    for (parts) |part| {
        for (part.segs) |segment| {
            try mapped.append(allocator, .{
                .file = segment.file,
                .body_line = line + segment.local_line - 1,
                .line = segment.line,
                .n = segment.n,
                .content = segment.content,
            });
        }
        if (part.text.len > 0) line += countLines(part.text) + 1;
    }

    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);
    // A page script that throws must not skip the flush. `finally` keeps the
    // error visible while it still applies the bindings that were already
    // registered and runs the queued `onMount` callbacks. A static build with
    // no query server is the common case: `query()` returns no rows, but a
    // page script can still throw, and the icons must keep their size.
    try body.appendSlice(allocator, "try {\n");
    // Drop the previous document's bindings before this block registers its
    // own: on client-side navigation the block re-evaluates against a swapped
    // body, and stale registrations would flush stale state over the new
    // document's (see `reset` in bindings.zig). A no-op on first load.
    try body.appendSlice(allocator, "__n.reset();\n");
    for (parts) |part| {
        if (part.text.len == 0) continue;
        try body.appendSlice(allocator, part.text);
        try body.append(allocator, '\n');
    }
    try body.appendSlice(allocator, bindings_js);
    try body.appendSlice(allocator, form_action_dispatch_js);
    try body.appendSlice(allocator, "} finally {\n");
    // Flush renders the initial state, then the mount callbacks registered with
    // `onMount` run (still before the load event) and flush once more so any
    // state they changed is visible.
    try body.appendSlice(allocator, "__n.flush();\n__n.mount();\n}\n");

    const map = if (mapped.items.len > 0) try sourceMapTagAlloc(allocator, mapped.items) else null;
    defer if (map) |tag| allocator.free(tag);

    const escaped = try escapeScriptEndTagsAlloc(allocator, body.items);
    body.deinit(allocator);
    defer allocator.free(escaped);
    if (map) |tag| {
        return std.fmt.allocPrint(allocator, "{s}<script>(function () {{\n{s}\n}})();</script>", .{ tag, escaped });
    }
    return std.fmt.allocPrint(allocator, "<script>(function () {{\n{s}\n}})();</script>", .{escaped});
}

/// The source map as the JSON script element that rides before the script
/// reporting against it. Every string goes through the JSON escaper, which
/// also neutralises `<`, so the element cannot be closed from the inside.
fn sourceMapTagAlloc(allocator: std.mem.Allocator, segs: []const MappedSeg) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "<script type=\"application/json\" id=\"norsa-srcmap\">{\"s\":[");
    for (segs, 0..) |seg, index| {
        if (index > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"f\":");
        try bindings.appendJsonString(allocator, &out, seg.file);
        const fields = try std.fmt.allocPrint(allocator, ",\"b\":{d},\"l\":{d},\"n\":{d},\"x\":", .{ seg.body_line, seg.line, seg.n });
        defer allocator.free(fields);
        try out.appendSlice(allocator, fields);
        try bindings.appendJsonString(allocator, &out, seg.content);
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]}</script>");
    return out.toOwnedSlice(allocator);
}

/// The HTML parser terminates a script element at `</script` regardless of
/// case, so every occurrence inside JavaScript is neutralised.
fn escapeScriptEndTagsAlloc(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < source.len) {
        if (i + 8 <= source.len and source[i] == '<' and source[i + 1] == '/' and std.ascii.eqlIgnoreCase(source[i + 2 .. i + 8], "script")) {
            try out.appendSlice(allocator, "<\\/");
            try out.appendSlice(allocator, source[i + 2 .. i + 8]);
            i += 8;
            continue;
        }
        try out.append(allocator, source[i]);
        i += 1;
    }
    return try out.toOwnedSlice(allocator);
}

fn insertBeforeCloseTagAlloc(allocator: std.mem.Allocator, document: []const u8, close_tag: []const u8, content: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, document, close_tag)) |index| {
        return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ document[0..index], content, document[index..] });
    }
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ document, content });
}

const HeadParts = struct {
    body: []u8,
    head: []u8,
};

fn extractHeadAlloc(allocator: std.mem.Allocator, source: []const u8) !HeadParts {
    const opening = "<norsa:head>";
    const closing = "</norsa:head>";
    var body = try allocator.dupe(u8, source);
    errdefer allocator.free(body);
    var head = try allocator.dupe(u8, "");
    errdefer allocator.free(head);

    while (std.mem.indexOf(u8, body, opening)) |start| {
        const content_start = start + opening.len;
        const close_relative = std.mem.indexOf(u8, body[content_start..], closing) orelse return error.UnclosedNorsaHead;
        const content_end = content_start + close_relative;
        const close_end = content_end + closing.len;

        const next_head = try std.fmt.allocPrint(allocator, "{s}{s}", .{ head, body[content_start..content_end] });
        const next_body = std.fmt.allocPrint(allocator, "{s}{s}", .{ body[0..start], body[close_end..] }) catch |err| {
            allocator.free(next_head);
            return err;
        };
        allocator.free(head);
        allocator.free(body);
        head = next_head;
        body = next_body;
    }

    return .{ .body = body, .head = head };
}

const ComponentTag = struct {
    name: []const u8,
    end: usize,
    self_closing: bool,
    /// Raw attribute source between the tag name and the closing `>`.
    attrs: []const u8,
};

fn componentTagAt(source: []const u8, start: usize) ?ComponentTag {
    if (start + 1 >= source.len or source[start] != '<' or !std.ascii.isUpper(source[start + 1])) return null;

    var name_end = start + 2;
    while (name_end < source.len) : (name_end += 1) {
        const byte = source[name_end];
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') break;
    }
    if (name_end == source.len) return null;

    const tag_end = bindings.findTagEnd(source, name_end) orelse return null;
    var cursor = tag_end;
    while (cursor > name_end and std.ascii.isWhitespace(source[cursor - 1])) : (cursor -= 1) {}
    const self_closing = cursor > name_end and source[cursor - 1] == '/';
    const attrs_end = if (self_closing) cursor - 1 else tag_end;
    return .{
        .name = source[start + 1 .. name_end],
        .end = tag_end + 1,
        .self_closing = self_closing,
        .attrs = std.mem.trim(u8, source[name_end..attrs_end], " \t\r\n"),
    };
}

fn matchingComponentClose(allocator: std.mem.Allocator, source: []const u8, tag: ComponentTag) !?struct { start: usize, end: usize } {
    const closing = try std.fmt.allocPrint(allocator, "</{s}>", .{tag.name});
    defer allocator.free(closing);

    var nesting: usize = 1;
    var cursor = tag.end;
    while (cursor < source.len) {
        const next_open = std.mem.indexOfScalarPos(u8, source, cursor, '<') orelse return null;
        const next_close = std.mem.indexOf(u8, source[next_open..], closing);
        const parsed = componentTagAt(source, next_open);
        if (next_close) |relative_close| {
            const close_start = next_open + relative_close;
            if (parsed == null or parsed.?.end > close_start) {
                nesting -= 1;
                if (nesting == 0) return .{ .start = close_start, .end = close_start + closing.len };
                cursor = close_start + closing.len;
                continue;
            }
        }

        if (parsed) |open_tag| {
            if (std.mem.eql(u8, open_tag.name, tag.name) and !open_tag.self_closing) nesting += 1;
            cursor = open_tag.end;
        } else {
            cursor = next_open + 1;
        }
    }
    return null;
}

// --- markup validation -----------------------------------------------------

/// Elements that never take a closing tag.
const void_elements = [_][]const u8{
    "area", "base", "br",    "col",    "embed", "hr",  "img", "input",
    "link", "meta", "param", "source", "track", "wbr",
};

/// Elements whose end tag HTML lets the author omit. They are not tracked, so
/// markup the browser accepts is never reported as a mistake.
const optional_end_elements = [_][]const u8{
    "html",     "head",     "body",    "p",     "li",    "dt",    "dd",
    "tr",       "td",       "th",      "thead", "tbody", "tfoot", "option",
    "optgroup", "colgroup", "caption", "rt",    "rp",
};

fn listed(list: []const []const u8, name: []const u8) bool {
    for (list) |candidate| {
        if (std.ascii.eqlIgnoreCase(candidate, name)) return true;
    }
    return false;
}

fn tagNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == ':' or byte == '_' or byte == '.';
}

/// Checks that every element a whole source file opens is closed again.
///
/// Without this a missing `</div>` renders as markup the browser silently
/// repairs, so the mistake only shows up later as a broken layout. Void
/// elements (`<img>`, `<br>`, …), the elements whose end tag HTML lets you omit
/// (`<p>`, `<li>`, `<td>`, …) and component tags (uppercase names, which
/// component expansion reports on itself) are not tracked.
///
/// Only whole files are checked — a page, a layout, a component — never a slice
/// of one: a tag written inside `{#if}` still appears in file order, so what
/// matters is whether the file as a whole balances.
fn validateMarkup(allocator: std.mem.Allocator, source: []const u8, file: []const u8) !void {
    const Entry = struct { name: []const u8, at: usize };
    var stack: std.ArrayList(Entry) = .empty;
    defer stack.deinit(allocator);

    var cursor: usize = 0;
    while (std.mem.indexOfScalarPos(u8, source, cursor, '<')) |open| {
        if (std.mem.startsWith(u8, source[open..], "<!--")) {
            const close = std.mem.indexOfPos(u8, source, open + 4, "-->") orelse return;
            cursor = close + 3;
            continue;
        }
        if (open + 1 >= source.len) return;
        const marker = source[open + 1];

        if (marker == '!' or marker == '?') {
            const end = std.mem.indexOfScalarPos(u8, source, open, '>') orelse return;
            cursor = end + 1;
            continue;
        }

        if (marker == '/') {
            var name_end = open + 2;
            while (name_end < source.len and tagNameByte(source[name_end])) name_end += 1;
            const name = source[open + 2 .. name_end];
            const end = std.mem.indexOfScalarPos(u8, source, name_end, '>') orelse return;
            cursor = end + 1;
            if (name.len == 0 or std.ascii.isUpper(name[0])) continue;
            if (listed(&optional_end_elements, name) or listed(&void_elements, name)) continue;

            var match: ?usize = null;
            var index = stack.items.len;
            while (index > 0) {
                index -= 1;
                if (std.ascii.eqlIgnoreCase(stack.items[index].name, name)) {
                    match = index;
                    break;
                }
            }
            const at = match orelse {
                diagnostic.setFile(file);
                diagnostic.at(source, open);
                diagnostic.hintUnmatchedClose(name);
                return error.UnmatchedHtmlClose;
            };
            // An element opened above the one this closer matches is the
            // mistake: `<div><span></div>` is missing `</span>`.
            if (at + 1 != stack.items.len) {
                const unclosed = stack.items[at + 1];
                diagnostic.setFile(file);
                diagnostic.at(source, unclosed.at);
                diagnostic.hintUnclosedTag(unclosed.name, name);
                return error.UnclosedHtmlTag;
            }
            _ = stack.pop();
            continue;
        }

        if (!std.ascii.isAlphabetic(marker)) {
            cursor = open + 1;
            continue;
        }

        var name_end = open + 1;
        while (name_end < source.len and tagNameByte(source[name_end])) name_end += 1;
        const name = source[open + 1 .. name_end];
        const tag_end = bindings.findTagEnd(source, name_end) orelse return;
        var last = tag_end;
        while (last > name_end and std.ascii.isWhitespace(source[last - 1])) last -= 1;
        const self_closing = last > name_end and source[last - 1] == '/';
        cursor = tag_end + 1;

        if (self_closing or std.ascii.isUpper(name[0])) continue;
        if (listed(&optional_end_elements, name) or listed(&void_elements, name)) continue;
        if (std.ascii.eqlIgnoreCase(name, "script") or
            std.ascii.eqlIgnoreCase(name, "style") or
            std.ascii.eqlIgnoreCase(name, "textarea"))
        {
            // Raw text / RCDATA: skip to this element's own closing tag.
            cursor = skipRawText(source, cursor, name) orelse return;
            continue;
        }
        try stack.append(allocator, .{ .name = name, .at = open });
    }

    if (stack.items.len > 0) {
        const unclosed = stack.items[stack.items.len - 1];
        diagnostic.setFile(file);
        diagnostic.at(source, unclosed.at);
        diagnostic.hintUnclosedTag(unclosed.name, "");
        return error.UnclosedHtmlTag;
    }
}

/// The index just past `</name>` inside a raw-text element, or null when the
/// element is never closed (the file is then left to the browser).
fn skipRawText(source: []const u8, from: usize, name: []const u8) ?usize {
    var cursor = from;
    while (std.mem.indexOfScalarPos(u8, source, cursor, '<')) |open| {
        const name_start = open + 2;
        if (open + 1 < source.len and source[open + 1] == '/' and
            name_start + name.len <= source.len and
            std.ascii.eqlIgnoreCase(source[name_start .. name_start + name.len], name))
        {
            const after = name_start + name.len;
            if (after < source.len and (source[after] == '>' or std.ascii.isWhitespace(source[after]))) {
                const end = std.mem.indexOfScalarPos(u8, source, after, '>') orelse return null;
                return end + 1;
            }
        }
        cursor = open + 1;
    }
    return null;
}

/// Reads the template for `component_name`, optionally from the location its
/// `nsnsrc` names.
///
/// Component names are file names without the extension and match
/// case-insensitively. When several files share the name, the tag has to say
/// which one it means: guessing would make a page depend on directory walk
/// order, so `error.DuplicateComponent` is reported with both candidates in the
/// hint, and `nsnsrc` on the tag picks one.
/// Candidates for one component name under `src/`: lowercased basename to
/// src-relative paths in walk order, plus every candidate path for scans.
/// Strings are owned by `allocator`; bucket slices borrow the `all` copies.
const ComponentIndex = struct {
    allocator: std.mem.Allocator,
    byName: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,
    all: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *ComponentIndex) void {
        for (self.all.items) |path| self.allocator.free(path);
        self.all.deinit(self.allocator);
        var it = self.byName.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.byName.deinit(self.allocator);
    }
};

/// The first candidate for a name, the second (named in duplicate reports),
/// and a count of the rest so the hint stays short on a large project.
const ComponentMatch = struct {
    chosen: ?[]const u8 = null,
    other: ?[]const u8 = null,
    extra: usize = 0,
};

fn lowerDuplicated(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, text);
    for (out) |*c| c.* = std.ascii.toLower(c.*);
    return out;
}

fn lowerEndsWithNsn(basename: []const u8) bool {
    if (basename.len < 4) return false;
    return std.ascii.eqlIgnoreCase(basename[basename.len - 4 ..], ".nsn");
}

/// One walk of `root` collecting every non-`pages/` `.nsn` file by lowercased
/// basename. A missing root yields an empty index, like a missing component.
fn buildComponentIndex(io: std.Io, allocator: std.mem.Allocator, root: []const u8) !ComponentIndex {
    var index = ComponentIndex{ .allocator = allocator };
    errdefer index.deinit();

    var root_dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return index,
        else => return err,
    };
    defer root_dir.close(io);

    var walker = try root_dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or std.mem.startsWith(u8, entry.path, "pages/")) continue;
        if (!lowerEndsWithNsn(entry.basename)) continue;
        const stored = try allocator.dupe(u8, entry.path);
        index.all.append(allocator, stored) catch {
            allocator.free(stored);
            return error.OutOfMemory;
        };
        const key = try lowerDuplicated(allocator, entry.basename);
        const gop = try index.byName.getOrPut(allocator, key);
        if (gop.found_existing) {
            allocator.free(key);
        } else {
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.append(allocator, stored);
    }
    return index;
}

fn indexMatch(index: *const ComponentIndex, lowerFilename: []const u8, location: ?[]const u8) ComponentMatch {
    var match: ComponentMatch = .{};
    const bucket = index.byName.get(lowerFilename) orelse return match;
    for (bucket.items) |rel| {
        if (location) |wanted| {
            if (!pathMatchesLocation(rel, wanted)) continue;
        }
        if (match.chosen == null) {
            match.chosen = rel;
        } else if (match.other == null) {
            match.other = rel;
        } else {
            match.extra += 1;
        }
    }
    return match;
}

// The live index and its freshness state, process-wide like the stylesheet
// cache: renders on every server thread share one walk of `src/` instead of
// re-walking per component instance. Freshness is a directory-mtime
// fingerprint: adding, removing or renaming a component bumps its parent
// directory, while content edits never change name→path (contents are read
// fresh per instance regardless). Rechecked at most every 100 ms — inside
// the hot-reload poll's own 300 ms cycle — and always rebuilt when the
// fingerprint moves (or the working directory does, which it folds in).
var component_index_mutex: std.Io.Mutex = .init;
var component_index: ComponentIndex = .{ .allocator = std.heap.page_allocator };
var component_index_ready = false;
var component_index_fingerprint: u64 = 0;
var component_index_checked_ms: i64 = 0;
const component_index_check_ttl_ms: i64 = 100;

fn componentIndexFingerprint(io: std.Io, allocator: std.mem.Allocator) ?u64 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var folded: u64 = 0;
    const fold = struct {
        fn f(acc: *u64, tag: []const u8, path: []const u8, mtime_ns: i128, size: u64) void {
            var hasher = std.hash.Wyhash.init(0);
            hasher.update(tag);
            hasher.update(path);
            hasher.update(std.mem.asBytes(&mtime_ns));
            hasher.update(std.mem.asBytes(&size));
            acc.* ^= hasher.final();
        }
    };

    const cwd = std.process.currentPathAlloc(io, arena) catch "";
    fold.f(&folded, "cwd:", cwd, 0, 0);

    var src_dir = std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch return null;
    defer src_dir.close(io);
    if (std.Io.Dir.cwd().statFile(io, "src", .{})) |st| {
        fold.f(&folded, "dir:", "src", st.mtime.nanoseconds, st.size);
    } else |_| {}

    var walker = src_dir.walk(arena) catch return null;
    defer walker.deinit();
    while (walker.next(io) catch return null) |entry| {
        if (entry.kind != .directory) continue;
        const full = std.fmt.allocPrint(arena, "src/{s}", .{entry.path}) catch continue;
        const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        fold.f(&folded, "dir:", full, st.mtime.nanoseconds, st.size);
    }
    return folded;
}

fn ensureComponentIndex(io: std.Io) void {
    component_index_mutex.lockUncancelable(io);
    defer component_index_mutex.unlock(io);
    const now_ms: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
    if (component_index_ready and now_ms - component_index_checked_ms < component_index_check_ttl_ms) return;
    component_index_checked_ms = now_ms;

    const fingerprint = componentIndexFingerprint(io, std.heap.page_allocator);
    if (component_index_ready and fingerprint != null and fingerprint.? == component_index_fingerprint) return;

    component_index.deinit();
    component_index = buildComponentIndex(io, std.heap.page_allocator, "src") catch .{ .allocator = std.heap.page_allocator };
    component_index_fingerprint = fingerprint orelse 0;
    component_index_ready = true;
}

fn readComponentTemplateAlloc(
    io: std.Io,
    allocator: std.mem.Allocator,
    component_name: []const u8,
    location: ?[]const u8,
) !?ComponentTemplate {
    const filename = try std.fmt.allocPrint(allocator, "{s}.nsn", .{component_name});
    defer allocator.free(filename);
    for (filename) |*c| c.* = std.ascii.toLower(c.*);

    ensureComponentIndex(io);

    // Snapshot the match as caller-owned `src/…` paths under the lock; the
    // index strings themselves stay owned by the index.
    var chosen: ?[]u8 = null;
    var other: ?[]u8 = null;
    var extra: usize = 0;
    {
        component_index_mutex.lockUncancelable(io);
        defer component_index_mutex.unlock(io);
        const match = indexMatch(&component_index, filename, location);
        if (match.chosen) |rel| chosen = try std.fmt.allocPrint(allocator, "src/{s}", .{rel});
        if (match.other) |rel| other = try std.fmt.allocPrint(allocator, "src/{s}", .{rel});
        extra = match.extra;
    }

    const path = chosen orelse return null;
    if (other) |second| {
        // `hintDuplicateComponent` copies what it keeps, so both paths can be
        // released right after it.
        diagnostic.hintDuplicateComponent(component_name, path, second, extra);
        allocator.free(path);
        allocator.free(second);
        return error.DuplicateComponent;
    }

    const contents = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        // Gone between the walk and the read: treat it like any other missing
        // component instead of reporting a file-system failure.
        error.FileNotFound => {
            allocator.free(path);
            return null;
        },
        else => {
            allocator.free(path);
            return err;
        },
    };
    return .{ .path = path, .contents = contents };
}

/// True when the `src/`-relative path of a candidate (`components/one/Header.nsn`)
/// is the one `nsnsrc` names. The value may be the folder or the file itself and
/// is written with or without a leading `/`, `./` or `src/`, so
/// `nsnsrc="/components/one"` and `nsnsrc="src/components/one/Header.nsn"`
/// select the same file. Matching ignores case, like the component name does.
fn pathMatchesLocation(component_path: []const u8, location: []const u8) bool {
    var wanted = std.mem.trim(u8, location, " \t\r\n");
    while (true) {
        if (std.mem.startsWith(u8, wanted, "./")) {
            wanted = wanted[2..];
            continue;
        }
        if (std.mem.startsWith(u8, wanted, "src/")) {
            wanted = wanted["src/".len..];
            continue;
        }
        if (wanted.len > 0 and wanted[0] == '/') {
            wanted = wanted[1..];
            continue;
        }
        break;
    }
    while (wanted.len > 1 and wanted[wanted.len - 1] == '/') wanted = wanted[0 .. wanted.len - 1];
    if (wanted.len == 0) return false;

    if (std.ascii.eqlIgnoreCase(wanted, component_path)) return true;
    const directory = std.fs.path.dirname(component_path) orelse "";
    return std.ascii.eqlIgnoreCase(wanted, directory);
}

/// The `nsnsrc` value on a component tag, when it has one.
fn componentLocation(attrs: []const bindings.Attribute) ?[]const u8 {
    for (attrs) |attr| {
        if (!std.ascii.eqlIgnoreCase(attr.name, "nsnsrc")) continue;
        const value = attr.value orelse continue;
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

/// The tag's raw attribute text without every `nsnsrc`. The directive picks a
/// file, so it must not be forwarded into the component's markup as if it were
/// a real HTML attribute.
fn withoutLocationAttrAlloc(
    allocator: std.mem.Allocator,
    attrs: []const u8,
    parsed: []const bindings.Attribute,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var cursor: usize = 0;
    var removed = false;
    for (parsed) |attr| {
        if (!std.ascii.eqlIgnoreCase(attr.name, "nsnsrc")) continue;
        try out.appendSlice(allocator, attrs[cursor..attr.span_start]);
        cursor = attr.span_end;
        removed = true;
    }
    if (!removed) return allocator.dupe(u8, attrs);

    try out.appendSlice(allocator, attrs[cursor..]);
    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    const result = try allocator.dupe(u8, trimmed);
    out.deinit(allocator);
    return result;
}

/// A component template together with the file it was read from, so the
/// report can name the component while its own source is being expanded.
const ComponentTemplate = struct {
    path: []u8,
    contents: []u8,
};

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

fn isLoopIdent(text: []const u8) bool {
    if (text.len == 0) return false;
    if (!std.ascii.isAlphabetic(text[0]) and text[0] != '_' and text[0] != '$') return false;
    for (text) |c| {
        if (!isIdentChar(c)) return false;
    }
    return true;
}

/// Tracks `{#each … as var}` / `{/each}` tokens in a text segment between
/// tags, pushing/popping loop variable names (borrowed from the segment).
/// Mirrors the header parse in bindings.zig: whitespace after `{#each`,
/// last ` as ` separates the expression, an optional `(key)` follows the
/// identifier. Text inside tags never reaches here (segments end at `<`).
fn scanLoopTokens(allocator: std.mem.Allocator, chunk: []const u8, stack: *std.ArrayList([]const u8)) !void {
    var i: usize = 0;
    while (i < chunk.len) {
        if (std.mem.startsWith(u8, chunk[i..], "{#each") and i + "{#each".len < chunk.len and std.ascii.isWhitespace(chunk[i + "{#each".len])) {
            const close = std.mem.indexOfScalarPos(u8, chunk, i, '}') orelse break;
            const header = chunk[i + "{#each".len .. close];
            if (std.mem.lastIndexOf(u8, header, " as ")) |sep| {
                const binding = header[sep + " as ".len ..];
                const ident_end = std.mem.indexOfScalar(u8, binding, '(') orelse binding.len;
                const ident = std.mem.trim(u8, binding[0..ident_end], " \t\r\n");
                if (isLoopIdent(ident)) try stack.append(allocator, ident);
            }
            i = close + 1;
            continue;
        }
        if (std.mem.startsWith(u8, chunk[i..], "{/each}")) {
            if (stack.items.len > 0) _ = stack.pop();
            i += "{/each}".len;
            continue;
        }
        i += 1;
    }
}

/// Expands every component tag in `source`, which came from `file` (empty
/// when unknown: the caller's context is left alone then). Naming the file on
/// the way in is what lets a failure inside this source name it back.
fn expandComponentsAlloc(io: std.Io, allocator: std.mem.Allocator, source: []const u8, file: []const u8, depth: usize, component_scripts: *std.ArrayList(u8), component_segments: *std.ArrayList(ScriptSeg), component_id: *usize, scope_exports: []const []const u8, scope_instance: []const u8, loop_vars: []const []const u8, usage: ?*Usage) anyerror![]u8 {
    diagnostic.setFile(file);
    if (depth > 64) return error.ComponentNestingTooDeep;
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);

    // A component's own instance is declared before the instances nested in
    // its template, because their props read it (`__n_component_3.code`).
    // Descendants therefore collect their JavaScript here and this frame
    // flushes it right after its own instance is emitted.
    var pending_scripts: std.ArrayList(u8) = .empty;
    defer pending_scripts.deinit(allocator);
    var pending_segments: std.ArrayList(ScriptSeg) = .empty;
    defer pending_segments.deinit(allocator);

    // Loop variables enclosing the scan point (`{#each … as item}`), seeded
    // from the caller for slot children and tracked across this source's own
    // loop tokens. A component tag met while this is non-empty may not read
    // any of them (see the guard at the tag below).
    var loop_stack: std.ArrayList([]const u8) = .empty;
    defer loop_stack.deinit(allocator);
    try loop_stack.appendSlice(allocator, loop_vars);

    var cursor: usize = 0;
    while (cursor < source.len) {
        const open = std.mem.indexOfScalarPos(u8, source, cursor, '<') orelse {
            try output.appendSlice(allocator, source[cursor..]);
            break;
        };
        try scanLoopTokens(allocator, source[cursor..open], &loop_stack);
        try output.appendSlice(allocator, source[cursor..open]);

        if (std.mem.startsWith(u8, source[open..], "<!--")) {
            const comment_end = std.mem.indexOf(u8, source[open + 4 ..], "-->") orelse {
                try output.appendSlice(allocator, source[open..]);
                break;
            };
            const end = open + 4 + comment_end + 3;
            try output.appendSlice(allocator, source[open..end]);
            cursor = end;
            continue;
        }

        // Nested expansions rename the file for their own source, so every
        // iteration points back at the document it is scanning.
        diagnostic.setFile(file);
        const tag = componentTagAt(source, open) orelse {
            try output.append(allocator, source[open]);
            cursor = open + 1;
            continue;
        };
        const closing = if (tag.self_closing) null else try matchingComponentClose(allocator, source, tag);
        if (!tag.self_closing and closing == null) {
            diagnostic.at(source, open);
            diagnostic.hintUnclosedComponent(tag.name);
            return error.UnclosedComponent;
        }

        const children_source = if (closing) |span| source[tag.end..span.start] else "";
        const expanded_children = try expandComponentsAlloc(io, allocator, children_source, file, depth + 1, &pending_scripts, &pending_segments, component_id, scope_exports, scope_instance, loop_stack.items, usage);
        defer allocator.free(expanded_children);

        // `nsnsrc` chooses which file a component name refers to when several
        // share it. It is a resolution directive, so it is consumed here and
        // never reaches the rendered markup.
        const parsed_attrs = try bindings.parseAttributes(allocator, tag.attrs, 0, tag.attrs.len);
        defer allocator.free(parsed_attrs);
        const location = componentLocation(parsed_attrs);
        const remaining_attrs = try withoutLocationAttrAlloc(allocator, tag.attrs, parsed_attrs);
        defer allocator.free(remaining_attrs);
        // Attribute values written inside a component are evaluated in that
        // component's scope, so `code="{code}"` on a nested tag reads the
        // enclosing instance instead of an undefined page-level name.
        const scoped_attrs = if (scope_instance.len > 0)
            try rewriteComponentBindingsAlloc(allocator, remaining_attrs, scope_exports, scope_instance)
        else
            try allocator.dupe(u8, remaining_attrs);
        defer allocator.free(scoped_attrs);

        const template = readComponentTemplateAlloc(io, allocator, tag.name, location) catch |err| {
            // A duplicate name is reported at the tag that is ambiguous.
            diagnostic.setFile(file);
            diagnostic.at(source, open);
            return err;
        } orelse {
            diagnostic.setFile(file);
            diagnostic.at(source, open);
            if (location) |wanted| {
                diagnostic.hintMissingComponentAt(tag.name, wanted);
            } else {
                diagnostic.hintMissingComponent(tag.name);
            }
            return error.ComponentNotFound;
        };
        defer allocator.free(template.path);
        defer allocator.free(template.contents);
        if (usage) |collector| try collector.addComponent(allocator, template.path);
        const component = try script.extractAlloc(allocator, template.contents);
        defer allocator.free(component.source);
        defer allocator.free(component.script);
        defer allocator.free(component.blocks);
        try validateMarkup(allocator, component.source, template.path);
        // A component's own template may nest other components whose attribute
        // values read this component's props (`<DocsCodeBlock code="{code}">`).
        // Its instance name and exported names are known before the template is
        // expanded, so nested tags can rewrite those values to this instance.
        var template_exports: std.ArrayList([]const u8) = .empty;
        defer template_exports.deinit(allocator);
        var template_instance: []const u8 = "";
        var own_id: usize = 0;
        if (component.script.len > 0) {
            component_id.* += 1;
            own_id = component_id.*;
            template_instance = try std.fmt.allocPrint(allocator, "__n_component_{d}", .{own_id});
            var info_props: std.ArrayList(ComponentProp) = .empty;
            defer info_props.deinit(allocator);
            var info_declarations: std.ArrayList(u8) = .empty;
            defer info_declarations.deinit(allocator);
            var info_mutable: std.ArrayList([]const u8) = .empty;
            defer info_mutable.deinit(allocator);
            try parseComponentScriptInto(allocator, component.script, &info_props, &info_declarations, &template_exports, &info_mutable);
            for (info_props.items) |prop| try appendUniqueName(allocator, &template_exports, prop.name);
        }
        defer if (template_instance.len > 0) allocator.free(template_instance);
        const expanded_template = try expandComponentsAlloc(io, allocator, component.source, template.path, depth + 1, &pending_scripts, &pending_segments, component_id, template_exports.items, template_instance, &.{}, usage);
        defer allocator.free(expanded_template);
        var rendered = try replaceAllSlotsAlloc(allocator, expanded_template, expanded_children);
        defer allocator.free(rendered);
        var forwarded_attrs: ?[]u8 = null;
        if (component.script.len > 0) {
            const prepared = try prepareComponentAlloc(io, allocator, rendered, component.script, scoped_attrs, own_id, loop_stack.items.len > 0);
            allocator.free(rendered);
            rendered = prepared.markup;
            forwarded_attrs = prepared.forwarded_attrs;
            // The instance wrapper shifts every line down by one, and prop
            // lines are parsed as props instead of being emitted, so each
            // surviving line is mapped on its own rather than as a range.
            if (template.path.len > 0 and loop_stack.items.len == 0) {
                const base = countLines(component_scripts.items);
                var kept: usize = 0;
                var input: usize = 1;
                var part = std.mem.splitScalar(u8, component.script, '\n');
                while (part.next()) |line| {
                    const trimmed = std.mem.trim(u8, line, " \t\r");
                    if (parseComponentProp(trimmed) == null) {
                        kept += 1;
                        if (originOf(component.script, component.blocks, input)) |origin| {
                            try component_segments.append(allocator, .{
                                .file = try allocator.dupe(u8, template.path),
                                .local_line = base + kept + 1,
                                .line = origin.line,
                                .n = 1,
                                .content = try allocator.dupe(u8, origin.text),
                            });
                        }
                    }
                    input += 1;
                }
            }
            try component_scripts.appendSlice(allocator, prepared.javascript);
            try component_scripts.append(allocator, '\n');
            allocator.free(prepared.javascript);
            try component_scripts.appendSlice(allocator, pending_scripts.items);
            try component_segments.appendSlice(allocator, pending_segments.items);
            pending_scripts.clearRetainingCapacity();
            pending_segments.clearRetainingCapacity();
        }
        if (scoped_attrs.len > 0) {
            const attrs = forwarded_attrs orelse try allocator.dupe(u8, scoped_attrs);
            const merged = try mergeAttributesAlloc(allocator, rendered, attrs);
            allocator.free(rendered);
            rendered = merged;
            allocator.free(attrs);
            forwarded_attrs = null;
        }
        if (forwarded_attrs) |attrs| allocator.free(attrs);
        try output.appendSlice(allocator, rendered);

        cursor = if (closing) |span| span.end else tag.end;
    }

    try component_scripts.appendSlice(allocator, pending_scripts.items);
    try component_segments.appendSlice(allocator, pending_segments.items);

    return try output.toOwnedSlice(allocator);
}

const ComponentProp = struct {
    name: []const u8,
    map: ?[]const u8,
    default_key: []const u8,
    /// `type name = default("…")` — the attribute value itself, with the
    /// literal standing in when the attribute is absent. Unlike the map form
    /// the value is not restricted to known keys, which is what props such as
    /// a calendar's `year` or `selected` need.
    literal_default: bool = false,
};

const PreparedComponent = struct {
    markup: []u8,
    javascript: []u8,
    forwarded_attrs: []u8,
};

fn parseComponentScriptInto(
    allocator: std.mem.Allocator,
    component_script: []const u8,
    props: *std.ArrayList(ComponentProp),
    declarations: *std.ArrayList(u8),
    exports: *std.ArrayList([]const u8),
    mutable_exports: *std.ArrayList([]const u8),
) !void {
    // The script's own top level is its least-indented code: components are
    // written either flush left or entirely indented (the Tabler icons), and
    // anything deeper is a local of a function body. Locals must not become
    // component exports: the markup rewriter prefixes every matching
    // identifier, so a local `preset` would corrupt a child component's
    // `{#each … as preset}` binding.
    var min_indent: usize = std.math.maxInt(usize);
    {
        var scan = std.mem.splitScalar(u8, component_script, '\n');
        while (scan.next()) |line| {
            if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
            min_indent = @min(min_indent, lineIndent(line));
        }
        if (min_indent == std.math.maxInt(usize)) min_indent = 0;
    }

    var lines = std.mem.splitScalar(u8, component_script, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (parseComponentProp(trimmed)) |prop| {
            try props.append(allocator, prop);
        } else {
            try declarations.appendSlice(allocator, line);
            try declarations.append(allocator, '\n');
            if (lineIndent(line) == min_indent) {
                if (declaredName(trimmed)) |name| {
                    try appendUniqueName(allocator, exports, name);
                    if (std.mem.startsWith(u8, trimmed, "let ")) try appendUniqueName(allocator, mutable_exports, name);
                }
            }
        }
    }
}

/// Parsed component analysis shared by every instance of the same
/// (script, markup) pair: declared + conditional props, declaration text,
/// export and mutable-export names. `parseComponentScriptInto` and
/// `collectConditionalProps` depend only on those two strings, so the cache
/// is content-addressed — a changed file simply hashes elsewhere, no mtime
/// bookkeeping needed. Entries are immutable once stored and never evicted
/// (page-allocator owned), so borrowed slices stay valid for the process
/// life; growth is bounded by the distinct component contents a project
/// actually renders.
const CachedAnalysis = struct {
    script: []const u8,
    markup: []const u8,
    props: []const ComponentProp,
    declarations: []const u8,
    exports: []const []const u8,
    mutable_exports: []const []const u8,
};

var analysis_mutex: std.Io.Mutex = .init;
var analysis_cache: std.AutoHashMapUnmanaged(u64, *CachedAnalysis) = .empty;
const analysis_allocator = std.heap.page_allocator;

fn getOrParseAnalysis(io: std.Io, markup: []const u8, component_script: []const u8) !*const CachedAnalysis {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(component_script);
    hasher.update("\x00");
    hasher.update(markup);
    const key = hasher.final();

    analysis_mutex.lockUncancelable(io);
    defer analysis_mutex.unlock(io);
    if (analysis_cache.get(key)) |cached| {
        if (std.mem.eql(u8, cached.script, component_script) and std.mem.eql(u8, cached.markup, markup)) return cached;
        // Hash collision with different content: replace below. The evicted
        // entry's slices stay valid (page allocator, never freed), so any
        // borrower from an in-flight prepare keeps working.
    }

    const a = analysis_allocator;
    var props: std.ArrayList(ComponentProp) = .empty;
    var declarations: std.ArrayList(u8) = .empty;
    var exports: std.ArrayList([]const u8) = .empty;
    var mutable_exports: std.ArrayList([]const u8) = .empty;
    try parseComponentScriptInto(a, component_script, &props, &declarations, &exports, &mutable_exports);
    try collectConditionalProps(a, markup, &props, exports.items);

    // Re-home every borrowed slice into cache-owned copies: prop fields
    // point into the caller's script/markup buffers, which die with the
    // render that supplied them.
    const owned_props = try a.alloc(ComponentProp, props.items.len);
    for (props.items, 0..) |prop, i| {
        owned_props[i] = .{
            .name = try a.dupe(u8, prop.name),
            .map = if (prop.map) |m| try a.dupe(u8, m) else null,
            .default_key = try a.dupe(u8, prop.default_key),
            .literal_default = prop.literal_default,
        };
    }
    const owned_exports = try a.alloc([]const u8, exports.items.len);
    for (exports.items, 0..) |name, i| owned_exports[i] = try a.dupe(u8, name);
    const owned_mutable = try a.alloc([]const u8, mutable_exports.items.len);
    for (mutable_exports.items, 0..) |name, i| owned_mutable[i] = try a.dupe(u8, name);

    const entry = try a.create(CachedAnalysis);
    entry.* = .{
        .script = try a.dupe(u8, component_script),
        .markup = try a.dupe(u8, markup),
        .props = owned_props,
        .declarations = try declarations.toOwnedSlice(a),
        .exports = owned_exports,
        .mutable_exports = owned_mutable,
    };
    try analysis_cache.put(a, key, entry);
    return entry;
}

fn prepareComponentAlloc(io: std.Io, allocator: std.mem.Allocator, markup: []const u8, component_script: []const u8, usage_attrs: []const u8, instance_id: usize, in_loop: bool) !PreparedComponent {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // The parsed analysis is shared across instances (see CachedAnalysis);
    // this instance works on arena copies of its lists, since prop names
    // are appended to exports below. The strings stay borrowed from the
    // cache — they are immutable and outlive the render.
    const analysis = try getOrParseAnalysis(io, markup, component_script);
    var props: std.ArrayList(ComponentProp) = .empty;
    try props.appendSlice(a, analysis.props);
    var exports: std.ArrayList([]const u8) = .empty;
    try exports.appendSlice(a, analysis.exports);
    const mutable_exports = analysis.mutable_exports;

    const parsed_attrs = try bindings.parseAttributes(a, usage_attrs, 0, usage_attrs.len);
    // Loop instances evaluate prop initializers per clone at runtime, so
    // static folding against usage attrs (which may read the loop variable)
    // is skipped; the loop factory and its chains decide branches live.
    const static_markup = if (in_loop) markup else try foldStaticConditionalsAlloc(a, markup, props.items, parsed_attrs, 0);
    var consumed = try a.alloc(bool, parsed_attrs.len);
    @memset(consumed, false);
    var forwarded: std.ArrayList(u8) = .empty;
    var forwarded_cursor: usize = 0;
    for (props.items) |prop| {
        try appendUniqueName(a, &exports, prop.name);
        for (parsed_attrs, 0..) |attr, index| {
            if (std.mem.eql(u8, attr.name, prop.name)) consumed[index] = true;
        }
    }
    for (parsed_attrs, 0..) |attr, index| {
        if (!consumed[index]) try forwarded.appendSlice(a, usage_attrs[forwarded_cursor..attr.span_end]);
        forwarded_cursor = attr.span_end;
    }
    try forwarded.appendSlice(a, usage_attrs[forwarded_cursor..]);

    const instance_name = try std.fmt.allocPrint(a, "__n_component_{d}", .{instance_id});
    var javascript: std.ArrayList(u8) = .empty;
    if (!in_loop) {
        try javascript.appendSlice(a, "const ");
        try javascript.appendSlice(a, instance_name);
        try javascript.appendSlice(a, " = ");
    }
    try javascript.appendSlice(a, "(() => {\n");
    try javascript.appendSlice(a, analysis.declarations);
    // Props are locals as well as getters, so the component's own functions and
    // `onMount` can read `checked` or `year` by name instead of only the markup
    // being able to resolve them.
    for (props.items) |prop| {
        try javascript.appendSlice(a, "let ");
        try javascript.appendSlice(a, prop.name);
        try javascript.appendSlice(a, " = ");
        try appendPropInitializer(a, &javascript, prop, parsed_attrs);
        try javascript.appendSlice(a, ";\n");
    }
    try javascript.appendSlice(a, "return {");
    var has_export = false;
    for (exports.items) |name| {
        var is_prop = false;
        for (props.items) |prop| if (std.mem.eql(u8, name, prop.name)) {
            is_prop = true;
            break;
        };
        if (is_prop) continue;
        if (has_export) try javascript.append(a, ',');
        if (hasName(mutable_exports, name)) {
            try javascript.appendSlice(a, "get ");
            try javascript.appendSlice(a, name);
            try javascript.appendSlice(a, "() { return ");
            try javascript.appendSlice(a, name);
            try javascript.appendSlice(a, "; }");
        } else {
            try javascript.appendSlice(a, name);
        }
        has_export = true;
    }
    for (props.items) |prop| {
        if (has_export) try javascript.append(a, ',');
        const supplied = findAttribute(parsed_attrs, prop.name);
        _ = supplied;
        try javascript.appendSlice(a, "get ");
        try javascript.appendSlice(a, prop.name);
        try javascript.appendSlice(a, "() { return ");
        try javascript.appendSlice(a, prop.name);
        try javascript.appendSlice(a, "; }");
        has_export = true;
    }
    try javascript.appendSlice(a, "};\n})()");
    if (!in_loop) try javascript.appendSlice(a, ";\n");

    const rewritten = try rewriteComponentBindingsAlloc(allocator, static_markup, exports.items, instance_name);
    errdefer allocator.free(rewritten);
    if (in_loop) {
        // Per-clone instantiation: the instance body rides in a marker
        // comment inside the markup; the bindings compiler emits
        // `const <name> = <body>;` inside the loop factory, where the loop
        // variable (the factory parameter) is in scope for the prop
        // initializers. Nothing is emitted at top level for this instance.
        const payload = try std.fmt.allocPrint(a, "[{s},{s}]", .{ try jsonQuoted(a, instance_name), try jsonQuoted(a, javascript.items) });
        defer a.free(payload);
        const encoded_len = std.base64.standard.Encoder.calcSize(payload.len);
        const encoded_buf = try a.alloc(u8, encoded_len);
        defer a.free(encoded_buf);
        const encoded = std.base64.standard.Encoder.encode(encoded_buf, payload);
        defer a.free(encoded);
        const marker = try std.fmt.allocPrint(a, "<!--norsa:inst:{s}-->", .{encoded});
        defer a.free(marker);
        const forwarded_copy = try allocator.dupe(u8, forwarded.items);
        errdefer allocator.free(forwarded_copy);
        const with_marker = try insertAfterFirstTagAlloc(allocator, rewritten, marker);
        allocator.free(rewritten);
        return .{
            .markup = with_marker,
            .javascript = try allocator.dupe(u8, ""),
            .forwarded_attrs = forwarded_copy,
        };
    }
    return .{
        .markup = rewritten,
        .javascript = try allocator.dupe(u8, javascript.items),
        .forwarded_attrs = try allocator.dupe(u8, forwarded.items),
    };
}

fn rewriteComponentBindingsAlloc(allocator: std.mem.Allocator, source: []const u8, exports: []const []const u8, instance_name: []const u8) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);

    var cursor: usize = 0;
    var scan: usize = 0;
    while (scan < source.len) {
        if (source[scan] != '{') {
            scan += 1;
            continue;
        }
        const expression = bindings.readExpr(source, scan) catch {
            scan += 1;
            continue;
        };
        try output.appendSlice(allocator, source[cursor .. scan + 1]);
        try appendScopedIdentifiers(allocator, &output, expression.inner, exports, instance_name);
        try output.append(allocator, '}');
        cursor = expression.end;
        scan = expression.end;
    }
    try output.appendSlice(allocator, source[cursor..]);
    return try output.toOwnedSlice(allocator);
}

fn appendScopedIdentifiers(allocator: std.mem.Allocator, output: *std.ArrayList(u8), expression: []const u8, exports: []const []const u8, instance_name: []const u8) !void {
    var quote: u8 = 0;
    var line_comment = false;
    var block_comment = false;
    // In `{#each list as item (item.id)}` everything from `as` onward is the
    // loop's own binding, not component scope: never prefix it with the
    // component instance.
    var binding_at: usize = expression.len;
    if (std.mem.startsWith(u8, expression, "#each ")) {
        if (std.mem.lastIndexOf(u8, expression, " as ")) |sep| binding_at = sep + " as ".len;
    }
    var i: usize = 0;
    while (i < expression.len) {
        const c = expression[i];
        if (line_comment) {
            try output.append(allocator, c);
            if (c == '\n') line_comment = false;
            i += 1;
            continue;
        }
        if (block_comment) {
            if (c == '*' and i + 1 < expression.len and expression[i + 1] == '/') {
                try output.appendSlice(allocator, "*/");
                i += 2;
                block_comment = false;
            } else {
                try output.append(allocator, c);
                i += 1;
            }
            continue;
        }
        if (quote != 0) {
            try output.append(allocator, c);
            if (c == '\\' and i + 1 < expression.len) {
                try output.append(allocator, expression[i + 1]);
                i += 2;
                continue;
            }
            if (c == quote) quote = 0;
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < expression.len and expression[i + 1] == '/') {
            try output.appendSlice(allocator, "//");
            i += 2;
            line_comment = true;
            continue;
        }
        if (c == '/' and i + 1 < expression.len and expression[i + 1] == '*') {
            try output.appendSlice(allocator, "/*");
            i += 2;
            block_comment = true;
            continue;
        }
        if (c == '\'' or c == '"' or c == '`') {
            quote = c;
            try output.append(allocator, c);
            i += 1;
            continue;
        }
        if (std.ascii.isAlphabetic(c) or c == '_' or c == '$') {
            const start = i;
            i += 1;
            while (i < expression.len and (std.ascii.isAlphanumeric(expression[i]) or expression[i] == '_' or expression[i] == '$')) : (i += 1) {}
            const name = expression[start..i];
            const property_access = start > 0 and expression[start - 1] == '.';
            if (start < binding_at and !property_access and hasName(exports, name)) {
                try output.appendSlice(allocator, instance_name);
                try output.append(allocator, '.');
            }
            try output.appendSlice(allocator, name);
            continue;
        }
        try output.append(allocator, c);
        i += 1;
    }
}

fn foldStaticConditionalsAlloc(allocator: std.mem.Allocator, source: []const u8, props: []const ComponentProp, attrs: []const bindings.Attribute, depth: usize) anyerror![]const u8 {
    if (depth > 64) return error.ComponentNestingTooDeep;
    var output: std.ArrayList(u8) = .empty;
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, "{#if ")) |open| {
        try output.appendSlice(allocator, source[cursor..open]);
        const expr = bindings.readExpr(source, open) catch {
            try output.appendSlice(allocator, source[open..]);
            return try output.toOwnedSlice(allocator);
        };
        const condition = std.mem.trim(u8, expr.inner["#if ".len..], " \t\r\n");
        const condition_end = expr.end - 1;

        var scan = condition_end + 1;
        var nested: usize = 1;
        var else_start: ?usize = null;
        var has_else_if = false;
        var close_start: ?usize = null;
        while (scan < source.len) {
            if (std.mem.startsWith(u8, source[scan..], "{#if ")) {
                nested += 1;
                scan += "{#if ".len;
            } else if (std.mem.startsWith(u8, source[scan..], "{/if}")) {
                nested -= 1;
                if (nested == 0) {
                    close_start = scan;
                    break;
                }
                scan += "{/if}".len;
            } else if (nested == 1 and std.mem.startsWith(u8, source[scan..], "{:else if")) {
                has_else_if = true;
                scan += "{:else if".len;
            } else if (nested == 1 and std.mem.startsWith(u8, source[scan..], "{:else}")) {
                else_start = scan;
                scan += "{:else}".len;
            } else {
                scan += 1;
            }
        }
        const close = close_start orelse {
            try output.appendSlice(allocator, source[open..]);
            return try output.toOwnedSlice(allocator);
        };
        const close_end = close + "{/if}".len;

        if (!has_else_if) {
            if (findProp(props, condition)) |prop| {
                if (prop.map == null) {
                    const effective = findAttribute(attrs, condition) orelse
                        if (prop.literal_default) prop.default_key else null;
                    if (effective) |value| {
                        if (isStaticAttributeValue(value)) {
                            const truthy = staticConditionTruthy(prop, value);
                            const then_end = else_start orelse close;
                            const selected = if (truthy)
                                source[condition_end + 1 .. then_end]
                            else if (else_start) |branch|
                                source[branch + "{:else}".len .. close]
                            else
                                "";
                            const folded = try foldStaticConditionalsAlloc(allocator, selected, props, attrs, depth + 1);
                            try output.appendSlice(allocator, folded);
                            cursor = close_end;
                            continue;
                        }
                    } else {
                        const selected = if (else_start) |branch|
                            source[branch + "{:else}".len .. close]
                        else
                            "";
                        const folded = try foldStaticConditionalsAlloc(allocator, selected, props, attrs, depth + 1);
                        try output.appendSlice(allocator, folded);
                        cursor = close_end;
                        continue;
                    }
                }
            }
        }

        try output.appendSlice(allocator, source[open..close_end]);
        cursor = close_end;
    }
    try output.appendSlice(allocator, source[cursor..]);
    return try output.toOwnedSlice(allocator);
}

fn findProp(props: []const ComponentProp, name: []const u8) ?ComponentProp {
    for (props) |prop| if (std.mem.eql(u8, prop.name, name)) return prop;
    return null;
}

fn isStaticAttributeValue(value: []const u8) bool {
    return std.mem.indexOfScalar(u8, value, '{') == null;
}

/// Whether a static attribute value keeps a `{#if name}` branch. Props with a
/// literal default (`type open = default("false")`) are booleans written as
/// strings, so `open="false"` must drop the branch instead of counting as a
/// non-empty string the way `href="/docs"` counts.
fn staticConditionTruthy(prop: ComponentProp, value: []const u8) bool {
    if (!prop.literal_default) return value.len > 0;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(trimmed, "false")) return false;
    return !std.mem.eql(u8, trimmed, "0");
}

fn parseComponentProp(line: []const u8) ?ComponentProp {
    if (!std.mem.startsWith(u8, line, "type ")) return null;
    const assignment = std.mem.indexOf(u8, line, " = ") orelse return null;
    const name = line[5..assignment];
    if (!isJsIdentifier(name)) return null;
    const value = line[assignment + 3 ..];
    if (parseLiteralDefault(name, value)) |prop| return prop;
    const default_call = std.mem.indexOf(u8, value, ".default(") orelse return null;
    const map = value[0..default_call];
    if (!isJsIdentifier(map)) return null;
    const quote_start = default_call + ".default(".len;
    if (quote_start >= value.len or (value[quote_start] != '\'' and value[quote_start] != '"')) return null;
    const quote = value[quote_start];
    const key_end = std.mem.indexOfScalarPos(u8, value, quote_start + 1, quote) orelse return null;
    var end = key_end + 1;
    while (end < value.len and std.ascii.isWhitespace(value[end])) end += 1;
    if (end + 1 >= value.len or value[end] != ')' or value[end + 1] != ';') return null;
    return .{ .name = name, .map = map, .default_key = value[quote_start + 1 .. key_end] };
}

/// `default("literal");` — a prop whose value is whatever the usage site
/// passes, falling back to the literal.
fn parseLiteralDefault(name: []const u8, value: []const u8) ?ComponentProp {
    const prefix = "default(";
    if (!std.mem.startsWith(u8, value, prefix)) return null;
    const quote_start = prefix.len;
    if (quote_start >= value.len or (value[quote_start] != '\'' and value[quote_start] != '"')) return null;
    const quote = value[quote_start];
    const key_end = std.mem.indexOfScalarPos(u8, value, quote_start + 1, quote) orelse return null;
    var end = key_end + 1;
    while (end < value.len and std.ascii.isWhitespace(value[end])) end += 1;
    if (end + 1 >= value.len or value[end] != ')' or value[end + 1] != ';') return null;
    return .{
        .name = name,
        .map = null,
        .default_key = value[quote_start + 1 .. key_end],
        .literal_default = true,
    };
}

fn collectConditionalProps(allocator: std.mem.Allocator, markup: []const u8, props: *std.ArrayList(ComponentProp), exports: []const []const u8) !void {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, markup, cursor, "{#if ")) |start| {
        const name_start = start + "{#if ".len;
        const end = std.mem.indexOfScalarPos(u8, markup, name_start, '}') orelse return;
        const name = std.mem.trim(u8, markup[name_start..end], " \t\r\n");
        if (isJsIdentifier(name) and !hasName(exports, name) and !hasProp(props.items, name)) {
            try props.append(allocator, .{ .name = name, .map = null, .default_key = "" });
        }
        cursor = end + 1;
    }
}

fn hasName(names: []const []const u8, name: []const u8) bool {
    for (names) |existing| if (std.mem.eql(u8, existing, name)) return true;
    return false;
}

fn hasProp(props: []const ComponentProp, name: []const u8) bool {
    for (props) |prop| if (std.mem.eql(u8, prop.name, name)) return true;
    return false;
}

/// Leading whitespace width of one source line.
fn lineIndent(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and (line[n] == ' ' or line[n] == '\t')) n += 1;
    return n;
}

fn declaredName(line: []const u8) ?[]const u8 {
    const prefix: []const u8 = if (std.mem.startsWith(u8, line, "let ")) "let " else if (std.mem.startsWith(u8, line, "function ")) "function " else return null;
    const start = prefix.len;
    var end = start;
    while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_' or line[end] == '$')) : (end += 1) {}
    if (end == start) return null;
    return line[start..end];
}

fn isJsIdentifier(value: []const u8) bool {
    if (value.len == 0 or !(std.ascii.isAlphabetic(value[0]) or value[0] == '_' or value[0] == '$')) return false;
    for (value[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '$') return false;
    }
    return true;
}

fn appendUniqueName(allocator: std.mem.Allocator, names: *std.ArrayList([]const u8), name: []const u8) !void {
    for (names.items) |existing| if (std.mem.eql(u8, existing, name)) return;
    try names.append(allocator, name);
}

fn findAttribute(attrs: []const bindings.Attribute, name: []const u8) ?[]const u8 {
    for (attrs) |attr| if (std.mem.eql(u8, attr.name, name)) return attr.value;
    return null;
}

/// The value a prop starts with: the usage attribute when present, otherwise
/// the default its `type` declaration names.
fn appendPropInitializer(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    prop: ComponentProp,
    attrs: []const bindings.Attribute,
) !void {
    const supplied = findAttribute(attrs, prop.name);
    if (prop.map) |map| {
        try out.appendSlice(allocator, map);
        try out.append(allocator, '[');
        if (supplied) |value| {
            try appendPropValue(allocator, out, value);
        } else {
            try appendJsString(allocator, out, prop.default_key);
        }
        try out.appendSlice(allocator, "] ?? ");
        try out.appendSlice(allocator, map);
        try out.append(allocator, '[');
        try appendJsString(allocator, out, prop.default_key);
        try out.append(allocator, ']');
        return;
    }
    if (supplied) |value| {
        try appendPropValue(allocator, out, value);
    } else if (prop.literal_default) {
        try appendJsString(allocator, out, prop.default_key);
    } else {
        try out.appendSlice(allocator, "undefined");
    }
}

fn appendPropValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    if (value.len >= 2 and value[0] == '{' and value[value.len - 1] == '}') {
        try out.appendSlice(allocator, std.mem.trim(u8, value[1 .. value.len - 1], " \t\r\n"));
    } else if (value.len >= 3 and value[0] == '$' and value[1] == '{' and value[value.len - 1] == '}') {
        try out.appendSlice(allocator, std.mem.trim(u8, value[2 .. value.len - 1], " \t\r\n"));
    } else {
        try appendJsString(allocator, out, value);
    }
}

fn appendJsString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try out.append(allocator, '\'');
    for (value) |byte| {
        switch (byte) {
            '\\', '\'' => {
                try out.append(allocator, '\\');
                try out.append(allocator, byte);
            },
            // Attribute values may span lines (code samples are the usual case),
            // and a raw newline inside a string literal is a syntax error.
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            else => try out.append(allocator, byte),
        }
    }
    try out.append(allocator, '\'');
}

/// A JSON string literal for `value`, for the loop-instance marker payload
/// the bindings compiler decodes back into name + body.
fn jsonQuoted(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '"');
    for (value) |byte| {
        switch (byte) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                if (byte < 0x20) {
                    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\\u{x:0>4}", .{byte}));
                } else {
                    try out.append(allocator, byte);
                }
            },
        }
    }
    try out.append(allocator, '"');
    return out.toOwnedSlice(allocator);
}

/// The loop-instance marker, inserted just after the first tag's `>` so
/// the bindings compiler emits the instantiation before any of the
/// component's own bindings (which follow in document order).
fn insertAfterFirstTagAlloc(allocator: std.mem.Allocator, markup: []const u8, marker: []const u8) ![]u8 {
    const pos = blk: {
        const tag = bindings.findOpenTag(markup, 0) orelse break :blk @as(usize, 0);
        break :blk tag.tag_end + 1;
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, markup[0..pos]);
    try out.appendSlice(allocator, marker);
    try out.appendSlice(allocator, markup[pos..]);
    return out.toOwnedSlice(allocator);
}

fn replaceAllAlloc(allocator: std.mem.Allocator, source: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    if (needle.len == 0) return allocator.dupe(u8, source);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, needle)) |start| {
        try output.appendSlice(allocator, source[cursor..start]);
        try output.appendSlice(allocator, replacement);
        cursor = start + needle.len;
    }
    try output.appendSlice(allocator, source[cursor..]);
    return try output.toOwnedSlice(allocator);
}

/// Applies the attributes written on a component tag (`<Button onclick={…}>`)
/// to the root element of the component template, the way framework attributes
/// fall through to the rendered element. `class` values are joined, every other
/// attribute is overridden by the usage site.
fn mergeAttributesAlloc(allocator: std.mem.Allocator, template: []const u8, usage: []const u8) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var cursor: usize = 0;
    var segment_start: usize = 0;
    var if_depth: usize = 0;
    while (cursor < template.len) {
        if (std.mem.startsWith(u8, template[cursor..], "{#if ")) {
            if_depth += 1;
            cursor += "{#if ".len;
            continue;
        }
        if (std.mem.startsWith(u8, template[cursor..], "{/if}")) {
            if (if_depth > 0) if_depth -= 1;
            cursor += "{/if}".len;
            continue;
        }
        if (if_depth == 1 and std.mem.startsWith(u8, template[cursor..], "{:else")) {
            const branch = try mergeSingleRootAttributesAlloc(allocator, template[segment_start..cursor], usage);
            defer allocator.free(branch);
            try output.appendSlice(allocator, branch);
            const expression_end = std.mem.indexOfScalarPos(u8, template, cursor, '}') orelse break;
            try output.appendSlice(allocator, template[cursor .. expression_end + 1]);
            cursor = expression_end + 1;
            segment_start = cursor;
            continue;
        }
        cursor += 1;
    }
    const tail = try mergeSingleRootAttributesAlloc(allocator, template[segment_start..], usage);
    defer allocator.free(tail);
    try output.appendSlice(allocator, tail);
    return try output.toOwnedSlice(allocator);
}

fn mergeSingleRootAttributesAlloc(allocator: std.mem.Allocator, template: []const u8, usage: []const u8) ![]u8 {
    const tag = bindings.findOpenTag(template, 0) orelse return allocator.dupe(u8, template);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const template_attrs = try bindings.parseAttributes(a, template, tag.name_end, tag.attrs_end);
    const usage_attrs = try bindings.parseAttributes(a, usage, 0, usage.len);
    if (usage_attrs.len == 0) return allocator.dupe(u8, template);

    var consumed = try a.alloc(bool, usage_attrs.len);
    @memset(consumed, false);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, template[0..tag.name_end]);

    for (template_attrs) |attr| {
        const name = attr.name;
        var value = attr.value;
        for (usage_attrs, 0..) |given, index| {
            if (!std.ascii.eqlIgnoreCase(given.name, name)) continue;
            consumed[index] = true;
            if (std.ascii.eqlIgnoreCase(name, "class")) {
                value = if (value) |current|
                    (try std.fmt.allocPrint(a, "{s} {s}", .{ current, given.value orelse "" }))
                else
                    given.value;
            } else {
                value = given.value;
            }
        }
        try out.append(a, ' ');
        try out.appendSlice(a, name);
        if (value) |attr_value| try appendAttributeValue(a, &out, attr_value);
    }
    for (usage_attrs, 0..) |given, index| {
        if (consumed[index]) continue;
        try out.append(a, ' ');
        try out.appendSlice(a, given.name);
        if (given.value) |attr_value| try appendAttributeValue(a, &out, attr_value);
    }
    if (tag.self_closing) try out.appendSlice(a, " />") else try out.append(a, '>');
    try out.appendSlice(a, template[tag.tag_end + 1 ..]);
    return try allocator.dupe(u8, out.items);
}

fn appendAttributeValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try out.appendSlice(allocator, "=\"");
    for (value) |c| {
        if (c == '"') {
            try out.appendSlice(allocator, "&quot;");
        } else {
            try out.append(allocator, c);
        }
    }
    try out.append(allocator, '"');
}

fn replaceAllSlotsAlloc(allocator: std.mem.Allocator, template: []const u8, content: []const u8) ![]u8 {
    const marker = "<slot />";
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, template, cursor, marker)) |start| {
        try output.appendSlice(allocator, template[cursor..start]);
        try output.appendSlice(allocator, content);
        cursor = start + marker.len;
    }
    try output.appendSlice(allocator, template[cursor..]);
    return try output.toOwnedSlice(allocator);
}

fn containsTitle(head: []const u8) bool {
    return std.mem.indexOf(u8, head, "<title>") != null;
}

fn removeTitlesAlloc(allocator: std.mem.Allocator, head: []const u8) ![]u8 {
    const opening = "<title>";
    const closing = "</title>";
    var result = try allocator.dupe(u8, head);
    errdefer allocator.free(result);

    while (std.mem.indexOf(u8, result, opening)) |start| {
        const content_start = start + opening.len;
        const close_relative = std.mem.indexOf(u8, result[content_start..], closing) orelse return error.UnclosedTitle;
        const close_end = content_start + close_relative + closing.len;
        const next = try std.fmt.allocPrint(allocator, "{s}{s}", .{ result[0..start], result[close_end..] });
        allocator.free(result);
        result = next;
    }

    return result;
}

fn replacePlaceholderAlloc(allocator: std.mem.Allocator, template: []const u8, marker: []const u8, content: []const u8) ![]u8 {
    const marker_start = std.mem.indexOf(u8, template, marker) orelse return error.MissingAppPlaceholder;
    const marker_end = marker_start + marker.len;
    return try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{
        template[0..marker_start],
        content,
        template[marker_end..],
    });
}

test "page and layout head data compose with slot and Norsa placeholders" {
    const allocator = std.testing.allocator;
    const document = try composeDocumentAlloc(
        std.testing.io,
        allocator,
        "<html><head><title>Default</title></head><body><Norsa /></body></html>",
        "<norsa:head><meta name=\"theme-color\" content=\"black\"></norsa:head><main><slot /></main>",
        "<norsa:head><title>Home</title></norsa:head><h1>Home</h1>",
    );
    defer allocator.free(document);
    try std.testing.expectEqualStrings(
        "<html><head><title>Default</title><meta name=\"theme-color\" content=\"black\"><title>Home</title><link rel=\"stylesheet\" href=\"/_norsa.css\">" ++ navigation.script_tag ++ "</head><body><main><h1>Home</h1></main></body></html>",
        document,
    );
}

test "a data seed rides before the runtime script and data blocks never reach the markup" {
    const allocator = std.testing.allocator;
    const index = "<html><head></head><body><Norsa /></body></html>";
    const page = "<norsa:data>\nposts: SELECT id FROM posts\n</norsa:data><h1>Home</h1>";

    data_seed_json = "{\"posts\":{\"rows\":[{\"id\":1}]}}";
    defer data_seed_json = null;
    const document = try composeDocumentAlloc(std.testing.io, allocator, index, null, page);
    defer allocator.free(document);

    const seed_at = std.mem.indexOf(u8, document, "<script>globalThis.__norsaData = {\"posts\":{\"rows\":[{\"id\":1}]}};</script>") orelse return error.TestUnexpectedResult;
    const runtime_at = std.mem.indexOf(u8, document, "<script>(function () {") orelse return error.TestUnexpectedResult;
    try std.testing.expect(seed_at < runtime_at);
    try std.testing.expect(std.mem.indexOf(u8, document, "<norsa:data>") == null);
    try std.testing.expect(std.mem.indexOf(u8, document, "<h1>Home</h1>") != null);
}

test "page title overrides layout title while keeping layout metadata" {
    const allocator = std.testing.allocator;
    const index = "<html><head></head><body><Norsa /></body></html>";
    const layout = "<norsa:head><title>Default</title><meta name=\"theme-color\" content=\"black\"></norsa:head><slot />";

    const default_document = try composeDocumentAlloc(std.testing.io, allocator, index, layout, "<h1>Home</h1>");
    defer allocator.free(default_document);
    try std.testing.expectEqualStrings(
        "<html><head><title>Default</title><meta name=\"theme-color\" content=\"black\"><link rel=\"stylesheet\" href=\"/_norsa.css\">" ++ navigation.script_tag ++ "</head><body><h1>Home</h1></body></html>",
        default_document,
    );

    const page_document = try composeDocumentAlloc(
        std.testing.io,
        allocator,
        index,
        layout,
        "<norsa:head><title>About</title></norsa:head><h1>About</h1>",
    );
    defer allocator.free(page_document);
    try std.testing.expectEqualStrings(
        "<html><head><meta name=\"theme-color\" content=\"black\"><title>About</title><link rel=\"stylesheet\" href=\"/_norsa.css\">" ++ navigation.script_tag ++ "</head><body><h1>About</h1></body></html>",
        page_document,
    );
}

test "nested layouts stack outermost around innermost and the page" {
    const allocator = std.testing.allocator;
    const index = "<html><head><title>Default</title></head><body><Norsa /></body></html>";
    const root_layout = "<norsa:head><meta name=\"root\" content=\"1\"></norsa:head><header>nav</header><slot />";
    const about_layout = "<norsa:head><meta name=\"about\" content=\"1\"></norsa:head><aside>sidebar</aside><slot />";

    const document = try composeDocumentWithLayoutsAlloc(
        std.testing.io,
        allocator,
        index,
        &.{
            .{ .path = "", .contents = root_layout },
            .{ .path = "", .contents = about_layout },
        },
        "<norsa:head><title>About</title></norsa:head><h1>About</h1>",
    );
    defer allocator.free(document);

    try std.testing.expectEqualStrings(
        "<html><head><title>Default</title><meta name=\"root\" content=\"1\"><meta name=\"about\" content=\"1\"><title>About</title><link rel=\"stylesheet\" href=\"/_norsa.css\">" ++ navigation.script_tag ++ "</head><body><header>nav</header><aside>sidebar</aside><h1>About</h1></body></html>",
        document,
    );
}

test "component tags detect names and self closing syntax" {
    const button = componentTagAt("<Button size=\"large\">ok</Button>", 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Button", button.name);
    try std.testing.expect(!button.self_closing);

    const icon = componentTagAt("<Icon />", 0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(icon.self_closing);
    try std.testing.expect(componentTagAt("<button>", 0) == null);
}

test "component close matching handles nested same-name components" {
    const source = "<Button><Button>inner</Button>outer</Button>";
    const outer = componentTagAt(source, 0) orelse return error.TestUnexpectedResult;
    const closing = (try matchingComponentClose(std.testing.allocator, source, outer)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("<Button>inner</Button>outer", source[outer.end..closing.start]);
    try std.testing.expectEqual(source.len, closing.end);
}

test "a missing component is reported at the tag that names it" {
    const allocator = std.testing.allocator;
    // The router names the document it is about to compose before this call;
    // a component tag that cannot be matched still belongs to the page file.
    diagnostic.beginDocument("src/pages/missing/page.nsn");
    defer diagnostic.reset();

    const index = "<!DOCTYPE html>\n<html><head></head><body><Norsa /></body></html>";
    const page = "<h1>missing</h1>\n<Nope />\n";
    if (composeDocumentAlloc(std.testing.io, allocator, index, null, page)) |document| {
        allocator.free(document);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.ComponentNotFound, err);
    }

    const report = diagnostic.capture(std.testing.io, error.ComponentNotFound, "/missing");
    try std.testing.expectEqualStrings("src/pages/missing/page.nsn", report.file());
    try std.testing.expectEqual(@as(usize, 2), report.where.line);
    try std.testing.expectEqual(@as(usize, 1), report.where.col);
}

test "a component prepared inside a loop carries a per-clone instantiation marker" {
    const allocator = std.testing.allocator;
    const prepared = try prepareComponentAlloc(std.testing.io, allocator, "<span>{text}</span>", "let text = '';", "text={item.name}", 7, true);
    defer allocator.free(prepared.markup);
    defer allocator.free(prepared.javascript);
    defer allocator.free(prepared.forwarded_attrs);

    // Nothing top-level: the bindings compiler emits the instantiation
    // inside the loop factory, where `item` is in scope.
    try std.testing.expectEqualStrings("", prepared.javascript);
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "<!--norsa:inst:") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "{__n_component_7.text}") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "item.name") == null);
}

test "loop token scanning tracks nested {#each} variables" {
    const allocator = std.testing.allocator;
    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(allocator);

    try scanLoopTokens(allocator, "{#each groups as group}text{#each group.members as member (member.id)}x", &stack);
    try std.testing.expectEqual(@as(usize, 2), stack.items.len);
    try std.testing.expectEqualStrings("group", stack.items[0]);
    try std.testing.expectEqualStrings("member", stack.items[1]);

    try scanLoopTokens(allocator, "{/each}y{/each}z{/each}", &stack);
    try std.testing.expectEqual(@as(usize, 0), stack.items.len);
}

test "nsnsrc picks a component location and is stripped from the markup" {
    const allocator = std.testing.allocator;
    const attrs = "nsnsrc=\"/components/one\" class=\"chip\"";
    const parsed = try bindings.parseAttributes(allocator, attrs, 0, attrs.len);
    defer allocator.free(parsed);

    try std.testing.expectEqualStrings("/components/one", componentLocation(parsed).?);

    const stripped = try withoutLocationAttrAlloc(allocator, attrs, parsed);
    defer allocator.free(stripped);
    try std.testing.expectEqualStrings("class=\"chip\"", stripped);

    // A tag without the directive forwards its attributes untouched.
    const plain = "class=\"chip\" data-x=\"1\"";
    const plain_parsed = try bindings.parseAttributes(allocator, plain, 0, plain.len);
    defer allocator.free(plain_parsed);
    const kept = try withoutLocationAttrAlloc(allocator, plain, plain_parsed);
    defer allocator.free(kept);
    try std.testing.expectEqualStrings(plain, kept);
}

test "a component location names a folder or its file" {
    try std.testing.expect(pathMatchesLocation("components/one/Header.nsn", "/components/one"));
    try std.testing.expect(pathMatchesLocation("components/one/Header.nsn", "./components/one"));
    try std.testing.expect(pathMatchesLocation("components/one/Header.nsn", "src/components/one"));
    try std.testing.expect(pathMatchesLocation("components/one/Header.nsn", "components/one/Header.nsn"));
    try std.testing.expect(pathMatchesLocation("components/one/Header.nsn", "Components/One"));
    try std.testing.expect(pathMatchesLocation("components/one/Header.nsn", "components/one/"));

    try std.testing.expect(!pathMatchesLocation("components/one/Header.nsn", "components/two"));
    try std.testing.expect(!pathMatchesLocation("components/one/Header.nsn", "components"));
    try std.testing.expect(!pathMatchesLocation("Header.nsn", "/"));
}

test "balanced markup passes validation" {
    const cases = [_][]const u8{
        "<div><p>x</p></div>",
        "<img src=\"a.png\"><br><input type=\"text\">",
        "<ul><li>a<li>b</ul>",
        "<div title=\"a>b\">x</div>",
        "<script>var html = '<div>';</script>",
        "<div>{#if open}<span>x</span>{/if}</div>",
        "<Card><div>x</div></Card>",
        "<!-- <div> -->",
        "<div>{value}</div>",
    };
    for (cases) |source| {
        try validateMarkup(std.testing.allocator, source, "src/pages/test/page.nsn");
    }
}

test "markup validation reports elements that are never closed" {
    const file = "src/pages/test/page.nsn";
    try std.testing.expectError(error.UnclosedHtmlTag, validateMarkup(std.testing.allocator, "<div>hello\n", file));
    try std.testing.expectError(error.UnclosedHtmlTag, validateMarkup(std.testing.allocator, "<section><div>x</div>", file));
    // The inner element is the one left open when the outer one closes.
    try std.testing.expectError(error.UnclosedHtmlTag, validateMarkup(std.testing.allocator, "<div><span>x</div>", file));
}

test "markup validation reports a closer without an opener" {
    try std.testing.expectError(
        error.UnmatchedHtmlClose,
        validateMarkup(std.testing.allocator, "<div></div></span>", "src/pages/test/page.nsn"),
    );
}

test "component slots replace every insertion point" {
    const result = try replaceAllSlotsAlloc(std.testing.allocator, "<b><slot /></b><slot />", "child");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("<b>child</b>child", result);
}

test "component usage attributes fall through to the template root element" {
    const allocator = std.testing.allocator;
    const merged = try mergeAttributesAlloc(
        allocator,
        "<button class=\"shadow-sm border\">\n    Get Started\n</button>",
        "onclick={increment}",
    );
    defer allocator.free(merged);
    try std.testing.expectEqualStrings(
        "<button class=\"shadow-sm border\" onclick=\"{increment}\">\n    Get Started\n</button>",
        merged,
    );

    const class_merged = try mergeAttributesAlloc(allocator, "<button class=\"a\"></button>", "class=\"b c\"");
    defer allocator.free(class_merged);
    try std.testing.expectEqualStrings("<button class=\"a b c\"></button>", class_merged);
}

test "component type declarations provide default and usage props to bindings" {
    const allocator = std.testing.allocator;
    const component_script =
        \\let baseline = 'base';
        \\let variants = { primary: 'p', secondary: 's' };
        \\let sizes = { md: 'm', lg: 'l' };
        \\type variant = variants.default('primary');
        \\type size = sizes.default('md');
    ;
    const prepared = try prepareComponentAlloc(
        std.testing.io,
        allocator,
        "<button class=\"{baseline} {variant} {size}\"></button>",
        component_script,
        "variant=\"secondary\" size=\"lg\" aria-label=\"action\"",
        1,
        false,
    );
    defer allocator.free(prepared.markup);
    defer allocator.free(prepared.javascript);
    defer allocator.free(prepared.forwarded_attrs);

    try std.testing.expectEqualStrings(
        "<button class=\"{__n_component_1.baseline} {__n_component_1.variant} {__n_component_1.size}\"></button>",
        prepared.markup,
    );
    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "let variant = variants['secondary'] ?? variants['primary'];") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "let size = sizes['lg'] ?? sizes['md'];") != null);
    try std.testing.expectEqualStrings(" aria-label=\"action\"", prepared.forwarded_attrs);

    const defaults = try prepareComponentAlloc(std.testing.io, allocator, "<button>{variant} {size}</button>", component_script, "", 2, false);
    defer allocator.free(defaults.markup);
    defer allocator.free(defaults.javascript);
    defer allocator.free(defaults.forwarded_attrs);
    try std.testing.expect(std.mem.indexOf(u8, defaults.javascript, "let variant = variants['primary'] ?? variants['primary'];") != null);
    try std.testing.expect(std.mem.indexOf(u8, defaults.javascript, "let size = sizes['md'] ?? sizes['md'];") != null);

    const dynamic = try prepareComponentAlloc(std.testing.io, allocator, "<button class=\"{variant}\"></button>", component_script, "variant=\"{open ? 'secondary' : 'primary'}\"", 3, false);
    defer allocator.free(dynamic.markup);
    defer allocator.free(dynamic.javascript);
    defer allocator.free(dynamic.forwarded_attrs);
    try std.testing.expect(std.mem.indexOf(u8, dynamic.javascript, "let variant = variants[open ? 'secondary' : 'primary'] ?? variants['primary'];") != null);

    const template_literal = try prepareComponentAlloc(std.testing.io, allocator, "<button class=\"{variant}\"></button>", component_script, "variant=`${open ? 'secondary' : 'primary'}`", 4, false);
    defer allocator.free(template_literal.markup);
    defer allocator.free(template_literal.javascript);
    defer allocator.free(template_literal.forwarded_attrs);
    try std.testing.expect(std.mem.indexOf(u8, template_literal.javascript, "let variant = variants[open ? 'secondary' : 'primary'] ?? variants['primary'];") != null);
}

test "a nested function local is not a component export" {
    const allocator = std.testing.allocator;
    // `preset` is local to the onMount callback. Treating it as an export
    // would prefix a child component's loop binding with the instance name,
    // which is not a valid loop variable.
    const prepared = try prepareComponentAlloc(
        std.testing.io,
        allocator,
        "<div>{#each presets as preset}<button data-color={preset}></button>{/each}</div>",
        "let items = ['a'];\nonMount(() => {\n    const preset = 1;\n});",
        "",
        1,
        false,
    );
    defer allocator.free(prepared.markup);
    defer allocator.free(prepared.javascript);
    defer allocator.free(prepared.forwarded_attrs);

    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "as __n_component_1.preset") == null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "{#each presets as preset}") != null);
}

test "loop bindings are never prefixed with the component instance" {
    const allocator = std.testing.allocator;
    const prepared = try prepareComponentAlloc(
        std.testing.io,
        allocator,
        "{#each groups as item (item.id)}<span>x</span>{/each}",
        "let groups = [];\nfunction item() {}",
        "",
        1,
        false,
    );
    defer allocator.free(prepared.markup);
    defer allocator.free(prepared.javascript);
    defer allocator.free(prepared.forwarded_attrs);

    // The iterable is component scope; the binding and its key are not.
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "{#each __n_component_1.groups as item (item.id)}") != null);
}

test "mutable component state exports a live getter" {
    const allocator = std.testing.allocator;
    const prepared = try prepareComponentAlloc(
        std.testing.io,
        allocator,
        "<ul class=\"{menuShow ? 'bg-blue-500' : 'bg-green-500'}\"></ul><button onclick={toggleMenu}></button>",
        "let menuShow = false;\nfunction toggleMenu() { menuShow = !menuShow; }",
        "",
        1,
        false,
    );
    defer allocator.free(prepared.markup);
    defer allocator.free(prepared.javascript);
    defer allocator.free(prepared.forwarded_attrs);

    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "get menuShow() { return menuShow; }") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "toggleMenu") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "__n_component_1.menuShow ? 'bg-blue-500' : 'bg-green-500'") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "{__n_component_1.toggleMenu}") != null);
}

test "conditional component href prop selects link branch and binds href" {
    const allocator = std.testing.allocator;
    const markup = "{#if href}<a href={href} class=\"{variant}\"><slot /></a>{:else}<button class=\"{variant}\"><slot /></button>{/if}";
    const prepared = try prepareComponentAlloc(
        std.testing.io,
        allocator,
        markup,
        "let variant = 'button';",
        "href=\"/docs\"",
        1,
        false,
    );
    defer allocator.free(prepared.markup);
    defer allocator.free(prepared.javascript);
    defer allocator.free(prepared.forwarded_attrs);

    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "{#if") == null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "href={__n_component_1.href}") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "<a ") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "<button") == null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "let href = '/docs';") != null);
    try std.testing.expectEqualStrings("", prepared.forwarded_attrs);

    var next_id: usize = 0;
    const compiled = try bindings.compileAlloc(allocator, prepared.markup, &next_id);
    defer allocator.free(compiled.html);
    defer allocator.free(compiled.js);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, "data-n-i") == null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, "<button") == null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "() => (__n_component_1.href)") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "__n.attr('") != null);

    const with_handler = try mergeAttributesAlloc(allocator, markup, "onclick={toggle}");
    defer allocator.free(with_handler);
    try std.testing.expect(std.mem.indexOf(u8, with_handler, "<a href=\"{href}\" class=\"{variant}\" onclick=\"{toggle}\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_handler, "<button class=\"{variant}\" onclick=\"{toggle}\">") != null);

    const without_href = try prepareComponentAlloc(std.testing.io, allocator, markup, "let variant = 'button';", "", 2, false);
    defer allocator.free(without_href.markup);
    defer allocator.free(without_href.javascript);
    defer allocator.free(without_href.forwarded_attrs);
    try std.testing.expect(std.mem.indexOf(u8, without_href.javascript, "let href = undefined;") != null);
    try std.testing.expect(std.mem.indexOf(u8, without_href.markup, "<a ") == null);
    try std.testing.expect(std.mem.indexOf(u8, without_href.markup, "<button") != null);

    const dynamic_href = try prepareComponentAlloc(std.testing.io, allocator, markup, "let variant = 'button';", "href=\"{target}\"", 3, false);
    defer allocator.free(dynamic_href.markup);
    defer allocator.free(dynamic_href.javascript);
    defer allocator.free(dynamic_href.forwarded_attrs);
    try std.testing.expect(std.mem.indexOf(u8, dynamic_href.markup, "{#if __n_component_3.href}") != null);
    try std.testing.expect(std.mem.indexOf(u8, dynamic_href.markup, "<a ") != null);
    try std.testing.expect(std.mem.indexOf(u8, dynamic_href.markup, "<button") != null);
}

test "norsa script and bindings compose into one reactive document" {
    const allocator = std.testing.allocator;
    const index = "<!DOCTYPE html>\n<html><head></head><body><Norsa /></body></html>";
    const page =
        \\<norsa:script>
        \\    const value = "Hello, Norsa!";
        \\    let count = 0;
        \\    fn increment() {
        \\        count += 1;
        \\        value = `Count: ${count}`;
        \\    }
        \\</norsa:script>
        \\<div class="py-3 {open ? 'block' : 'hidden'}">
        \\    <button onclick={increment}>Get Started</button>
        \\    {#if count}
        \\    <p>Count: {count} Value: {value}</p>
        \\    {:else}
        \\    <p>Nothing</p>
        \\    {/if}
        \\</div>
    ;

    const document = try composeDocumentAlloc(std.testing.io, allocator, index, null, page);
    defer allocator.free(document);

    // the script block is extracted and transpiled into the injected script
    try std.testing.expect(std.mem.indexOf(u8, document, "<norsa:script>") == null);
    try std.testing.expect(std.mem.indexOf(u8, document, "function increment()") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "let value = \"Hello, Norsa!\";") != null);

    // every binding kind is compiled to a marker plus its update call
    try std.testing.expect(std.mem.indexOf(u8, document, "data-n-t=") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "__n.attr('") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "__n.ev('") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "__n.chain('") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "data-n-i=") != null);

    // the script runs after the markup it targets and flushes the first render
    const script_at = std.mem.indexOf(u8, document, "<script>").?;
    const body_close = std.mem.indexOf(u8, document, "</body>").?;
    try std.testing.expect(script_at < body_close);
    try std.testing.expect(std.mem.indexOf(u8, document, "__n.flush();") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "_norsa.css") != null);
}

test "the router state prefix counts every generated block" {
    // A dynamic route is prefixed with both the `page` and the `slug` state
    // script; both live in no file and must be skipped and subtracted.
    const dynamic =
        \\<norsa:script>const page = { status: 200, error: null, url: "/x" };</norsa:script>
        \\<norsa:script>const slug = "x";</norsa:script>
        \\<norsa:script>
        \\fn go() {}
        \\</norsa:script>
    ;
    const prefix = pageStatePrefix(dynamic);
    try std.testing.expectEqual(@as(usize, 2), prefix.blocks);
    try std.testing.expectEqual(@as(usize, 2), prefix.lines);

    // A static route only carries `page`.
    const static =
        \\<norsa:script>const page = { status: 200 };</norsa:script>
        \\<norsa:script>
        \\fn go() {}
        \\</norsa:script>
    ;
    const one = pageStatePrefix(static);
    try std.testing.expectEqual(@as(usize, 1), one.blocks);
    try std.testing.expectEqual(@as(usize, 1), one.lines);

    // Compose without a router has no generated prefix at all.
    const bare = pageStatePrefix("<p>hi</p>");
    try std.testing.expectEqual(@as(usize, 0), bare.blocks);
    try std.testing.expectEqual(@as(usize, 0), bare.lines);
}

test "the composed script carries a map of its source lines" {
    const allocator = std.testing.allocator;
    diagnostic.beginDocument("src/pages/demo.nsn");
    defer diagnostic.reset();

    const index = "<!DOCTYPE html>\n<html><head></head><body><Norsa /></body></html>";
    const page =
        \\<norsa:script>
        \\    let boom = missingName;
        \\</norsa:script>
        \\<p>x</p>
    ;

    const document = try composeDocumentAlloc(std.testing.io, allocator, index, null, page);
    defer allocator.free(document);

    // The map is a data element riding before the script that reports on it.
    const opening = "<script type=\"application/json\" id=\"norsa-srcmap\">";
    const tag_start = std.mem.indexOf(u8, document, opening) orelse return error.TestUnexpectedResult;
    const tag_end = std.mem.indexOfPos(u8, document, tag_start, "</script>") orelse return error.TestUnexpectedResult;
    const json = document[tag_start + opening.len .. tag_end];
    const main_script = std.mem.indexOf(u8, document, "<script>(function () {") orelse return error.TestUnexpectedResult;
    try std.testing.expect(tag_start < main_script);

    // Every line the browser can fail on is tied to its file, its line there
    // and the text as it was written.
    try std.testing.expect(std.mem.indexOf(u8, json, "\"f\":\"src/pages/demo.nsn\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"l\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "let boom = missingName;") != null);
    // The runtime is an external asset now: the body opens with the `try {`
    // and `__n.reset();` lines, so the page's first line lands on body line 3.
    const expected = try std.fmt.allocPrint(allocator, "\"b\":{d}", .{3});
    defer allocator.free(expected);
    try std.testing.expect(std.mem.indexOf(u8, json, expected) != null);
}

test "a redirect handler compiles into a bound click listener" {
    const allocator = std.testing.allocator;
    const index = "<!DOCTYPE html>\n<html><head></head><body><Norsa /></body></html>";
    const page =
        \\<norsa:script>
        \\    fn redirect2home() {
        \\        redirect ('/about/home');
        \\        // Or, goto ('/about/home'); would work the same way ;
        \\    }
        \\</norsa:script>
        \\{page.url}
        \\
        \\<button onclick={redirect2home}>Redirect</button>
    ;

    const document = try composeDocumentAlloc(std.testing.io, allocator, index, null, page);
    defer allocator.free(document);

    // the declaration is transpiled and stays callable from the handler
    try std.testing.expect(std.mem.indexOf(u8, document, "<norsa:script>") == null);
    try std.testing.expect(std.mem.indexOf(u8, document, "function redirect2home()") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "redirect ('/about/home')") != null);

    // the click is bound through a runtime event marker
    try std.testing.expect(std.mem.indexOf(u8, document, "<button data-n-e=") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "'click', () => (redirect2home));") != null);

    // and the runtime registers redirect/goto from its hashed asset, which
    // the document loads before the page script runs
    const asset_js = try bindings.runtimeAssetJs(allocator);
    defer allocator.free(asset_js);
    try std.testing.expect(std.mem.indexOf(u8, asset_js, "globalThis.redirect = __n_redirect") != null);
    try std.testing.expect(std.mem.indexOf(u8, asset_js, "globalThis.goto = __n_goto") != null);
    const asset_name = try bindings.runtimeAssetName(allocator);
    defer allocator.free(asset_name);
    const asset_tag = std.mem.indexOf(u8, document, asset_name) orelse return error.TestUnexpectedResult;
    const handler = std.mem.indexOf(u8, document, "function redirect2home()") orelse return error.TestUnexpectedResult;
    try std.testing.expect(asset_tag < handler);
}

test "onMount callbacks drain during the initial load and inline arrows bind" {
    const allocator = std.testing.allocator;
    const index = "<!DOCTYPE html>\n<html><head></head><body><Norsa /></body></html>";
    const page =
        \\<norsa:script>
        \\    fn redirect1() {
        \\        redirect ('/about/home');
        \\        // Or, goto ('/about/home'); would work the same way ;
        \\    }
        \\
        \\    onMount({redirect1});
        \\</norsa:script>
        \\
        \\<button onclick={()=> redirect ('/about/home')}>Redirect</button>
    ;

    const document = try composeDocumentAlloc(std.testing.io, allocator, index, null, page);
    defer allocator.free(document);

    // the registration survives transpilation and reaches the runtime hook
    try std.testing.expect(std.mem.indexOf(u8, document, "onMount({redirect1});") != null);
    const asset_js = try bindings.runtimeAssetJs(allocator);
    defer allocator.free(asset_js);
    try std.testing.expect(std.mem.indexOf(u8, asset_js, "globalThis.onMount = __n.onMount") != null);

    // mounts drain right after the first flush, inside the initial script, so
    // they run before the load event
    try std.testing.expect(std.mem.indexOf(u8, document, "__n.flush();\n__n.mount();") != null);

    // the inline arrow becomes a click listener
    try std.testing.expect(std.mem.indexOf(u8, document, "<button data-n-e=") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "'click', () => (()=> redirect ('/about/home')));") != null);
}

test "merged component attributes keep inline handlers intact" {
    const allocator = std.testing.allocator;
    const merged = try mergeAttributesAlloc(allocator, "<button class=\"base\"></button>", "onclick={()=> redirect(\"/about/home\")}");
    defer allocator.free(merged);
    try std.testing.expect(std.mem.indexOf(u8, merged, "onclick=\"{()=> redirect(&quot;/about/home&quot;)}\"") != null);

    var counter: usize = 0;
    const compiled = try bindings.compileAlloc(allocator, merged, &counter);
    defer allocator.free(compiled.html);
    defer allocator.free(compiled.js);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, "data-n-e=") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "__n.ev(") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "()=> redirect(\"/about/home\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "&quot;") == null);
}

test "component default() props bind arbitrary values" {
    const allocator = std.testing.allocator;
    const component_script =
        \\type year = default('2026');
        \\type month = default('11');
        \\type selected = default('27');
    ;
    const prepared = try prepareComponentAlloc(
        std.testing.io,
        allocator,
        "<span>{year}-{month}-{selected}</span>",
        component_script,
        "year=\"2025\" month=\"12\"",
        1,
        false,
    );
    defer allocator.free(prepared.markup);
    defer allocator.free(prepared.javascript);
    defer allocator.free(prepared.forwarded_attrs);

    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "let year = '2025';") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "let month = '12';") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "let selected = '27';") != null);
}

test "multi-line props are escaped into valid javascript" {
    const allocator = std.testing.allocator;
    const component_script = "type code = default('');";
    const prepared = try prepareComponentAlloc(
        std.testing.io,
        allocator,
        "<pre>{code}</pre>",
        component_script,
        "code=\"line one\nline two\"",
        1,
        false,
    );
    defer allocator.free(prepared.markup);
    defer allocator.free(prepared.javascript);
    defer allocator.free(prepared.forwarded_attrs);

    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "let code = 'line one\\nline two';") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "\n\n") == null);
}

test "literal default props fold closed overlay conditionals out of the markup" {
    const allocator = std.testing.allocator;
    const overlay_script = "type open = default('false');";
    const overlay_markup = "<div>{#if open}<b>body</b>{/if}</div>";

    const absent = try prepareComponentAlloc(std.testing.io, allocator, overlay_markup, overlay_script, "", 1, false);
    defer allocator.free(absent.markup);
    defer allocator.free(absent.javascript);
    defer allocator.free(absent.forwarded_attrs);
    try std.testing.expectEqualStrings("<div></div>", absent.markup);

    const closed = try prepareComponentAlloc(std.testing.io, allocator, overlay_markup, overlay_script, "open=\"false\"", 2, false);
    defer allocator.free(closed.markup);
    defer allocator.free(closed.javascript);
    defer allocator.free(closed.forwarded_attrs);
    try std.testing.expectEqualStrings("<div></div>", closed.markup);

    const opened = try prepareComponentAlloc(std.testing.io, allocator, overlay_markup, overlay_script, "open=\"true\"", 3, false);
    defer allocator.free(opened.markup);
    defer allocator.free(opened.javascript);
    defer allocator.free(opened.forwarded_attrs);
    try std.testing.expectEqualStrings("<div><b>body</b></div>", opened.markup);
}

test "component index resolves case-insensitively, skips pages, and splits duplicates by location" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const write = struct {
        fn w(dir: std.Io.Dir, io_: std.Io, path: []const u8) !void {
            if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io_, parent);
            try dir.writeFile(io_, .{ .sub_path = path, .data = "<p>x</p>" });
        }
    }.w;
    try write(tmp.dir, io, "src/lib/Button.nsn");
    try write(tmp.dir, io, "src/lib/icons/IconAB.nsn");
    try write(tmp.dir, io, "src/pages/Button.nsn");
    try write(tmp.dir, io, "src/a/Header.nsn");
    try write(tmp.dir, io, "src/b/Header.nsn");
    try write(tmp.dir, io, "src/lib/notes.txt");

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/src", .{tmp.sub_path});
    defer allocator.free(root);
    var index = try buildComponentIndex(io, allocator, root);
    defer index.deinit();

    // The pages/ copy never shadows the component; case folds both ways.
    const button = indexMatch(&index, "button.nsn", null);
    try std.testing.expectEqualStrings("lib/Button.nsn", button.chosen orelse return error.TestUnexpectedResult);
    try std.testing.expect(button.other == null);

    const icon = indexMatch(&index, "iconab.nsn", null);
    try std.testing.expectEqualStrings("lib/icons/IconAB.nsn", icon.chosen orelse return error.TestUnexpectedResult);

    // Unlocated duplicates report chosen + other; a location picks one.
    const dup = indexMatch(&index, "header.nsn", null);
    try std.testing.expect(dup.chosen != null and dup.other != null and dup.extra == 0);

    const locatedB = indexMatch(&index, "header.nsn", "b");
    try std.testing.expectEqualStrings("b/Header.nsn", locatedB.chosen orelse return error.TestUnexpectedResult);
    try std.testing.expect(locatedB.other == null);

    const locatedA = indexMatch(&index, "header.nsn", "src/a");
    try std.testing.expectEqualStrings("a/Header.nsn", locatedA.chosen orelse return error.TestUnexpectedResult);

    const missing = indexMatch(&index, "missing.nsn", null);
    try std.testing.expect(missing.chosen == null);
}

test "component analysis is parsed once per distinct script and markup" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const before = analysis_cache.count();

    const first = try prepareComponentAlloc(io, allocator, "<p>{x}</p>", "let x = 1;", "", 901, false);
    defer allocator.free(first.markup);
    defer allocator.free(first.javascript);
    defer allocator.free(first.forwarded_attrs);
    try std.testing.expectEqualStrings("<p>{__n_component_901.x}</p>", first.markup);
    const afterFirst = analysis_cache.count();
    try std.testing.expectEqual(before + 1, afterFirst);

    // Same script and markup, new instance: cache hit, still correct.
    const second = try prepareComponentAlloc(io, allocator, "<p>{x}</p>", "let x = 1;", "", 902, false);
    defer allocator.free(second.markup);
    defer allocator.free(second.javascript);
    defer allocator.free(second.forwarded_attrs);
    try std.testing.expectEqualStrings("<p>{__n_component_902.x}</p>", second.markup);
    try std.testing.expectEqual(afterFirst, analysis_cache.count());

    // Different markup is a different entry and still prepares correctly.
    const third = try prepareComponentAlloc(io, allocator, "<p>{x}{x}</p>", "let x = 1;", "", 903, false);
    defer allocator.free(third.markup);
    defer allocator.free(third.javascript);
    defer allocator.free(third.forwarded_attrs);
    try std.testing.expectEqualStrings("<p>{__n_component_903.x}{__n_component_903.x}</p>", third.markup);
    try std.testing.expectEqual(afterFirst + 1, analysis_cache.count());
}
