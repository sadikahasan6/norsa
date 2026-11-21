const std = @import("std");
const script = @import("script.zig");
const bindings = @import("bindings.zig");
const navigation = @import("navigation.zig");

pub fn composeDocumentAlloc(io: std.Io, allocator: std.mem.Allocator, index: []const u8, layout: ?[]const u8, page: []const u8) ![]u8 {
    if (layout) |single| {
        const layouts = [_][]const u8{single};
        return composeDocumentWithLayoutsAlloc(io, allocator, index, &layouts, page);
    }
    const layouts = [_][]const u8{};
    return composeDocumentWithLayoutsAlloc(io, allocator, index, &layouts, page);
}

/// Composes `page` inside every layout of `layouts`, which is ordered
/// outermost-first: `layouts[0]` is the project root layout and the last entry
/// is the layout sitting directly next to the page. Markup nests from the
/// inside out (each `<slot />` receives the result of the previous layout),
/// while `<norsa:head>` contents and `<norsa:script>` blocks are emitted in
/// the opposite order so the outermost layout always comes first.
pub fn composeDocumentWithLayoutsAlloc(io: std.Io, allocator: std.mem.Allocator, index: []const u8, layouts: []const []const u8, page: []const u8) ![]u8 {
    const page_extracted = try script.extractAlloc(allocator, page);
    defer allocator.free(page_extracted.source);
    defer allocator.free(page_extracted.script);

    var component_scripts: std.ArrayList(u8) = .empty;
    defer component_scripts.deinit(allocator);
    var component_id: usize = 0;
    const expanded_page = try expandComponentsAlloc(io, allocator, page_extracted.source, 0, &component_scripts, &component_id);
    defer allocator.free(expanded_page);
    const page_parts = try extractHeadAlloc(allocator, expanded_page);
    defer allocator.free(page_parts.body);
    defer allocator.free(page_parts.head);

    var app: []u8 = try allocator.dupe(u8, page_parts.body);
    defer allocator.free(app);
    var head_contents: []u8 = try allocator.dupe(u8, page_parts.head);
    defer allocator.free(head_contents);

    // Layout scripts run outermost-first, so they are collected up front while
    // the markup below is folded inside-out.
    var layout_scripts: std.ArrayList(u8) = .empty;
    defer layout_scripts.deinit(allocator);
    for (layouts) |layout_source| {
        const extracted = try script.extractAlloc(allocator, layout_source);
        defer allocator.free(extracted.source);
        defer allocator.free(extracted.script);
        if (extracted.script.len == 0) continue;
        try layout_scripts.appendSlice(allocator, extracted.script);
        try layout_scripts.append(allocator, '\n');
    }

    var layout_index = layouts.len;
    while (layout_index > 0) {
        layout_index -= 1;
        const extracted = try script.extractAlloc(allocator, layouts[layout_index]);
        defer allocator.free(extracted.source);
        defer allocator.free(extracted.script);

        const expanded_layout = try expandComponentsAlloc(io, allocator, extracted.source, 0, &component_scripts, &component_id);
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

    // Compile bindings once for head and body so marker ids stay unique, and
    // collect the JavaScript that rebinds them to the script state.
    var next_id: usize = 0;
    var bindings_js: std.ArrayList(u8) = .empty;
    defer bindings_js.deinit(allocator);

    const compiled_head = try compileAndCollectAlloc(allocator, head_contents, &next_id, &bindings_js);
    defer allocator.free(compiled_head);
    const compiled_app = try compileAndCollectAlloc(allocator, app, &next_id, &bindings_js);
    defer allocator.free(compiled_app);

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

    const needs_script = layout_scripts.items.len > 0 or page_extracted.script.len > 0 or component_scripts.items.len > 0 or bindings_js.items.len > 0;
    const document_with_script = if (needs_script) blk: {
        const block = try buildScriptBlockAlloc(allocator, layout_scripts.items, page_extracted.script, component_scripts.items, bindings_js.items);
        defer allocator.free(block);
        break :blk try insertBeforeCloseTagAlloc(allocator, document_with_head, "</body>", block);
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

/// Runs the binding compiler and appends the produced JavaScript to `js_out`,
/// returning the rewritten markup.
fn compileAndCollectAlloc(allocator: std.mem.Allocator, source: []const u8, next_id: *usize, js_out: *std.ArrayList(u8)) ![]u8 {
    const compiled = try bindings.compileAlloc(allocator, source, next_id);
    errdefer allocator.free(compiled.html);
    errdefer allocator.free(compiled.js);
    try js_out.appendSlice(allocator, compiled.js);
    allocator.free(compiled.js);
    return compiled.html;
}

/// Wraps the runtime, the transpiled `<norsa:script>` code and the binding
/// updates into one blocking script that runs after the markup it targets.
fn buildScriptBlockAlloc(allocator: std.mem.Allocator, layout_script: []const u8, page_script: []const u8, component_scripts: []const u8, bindings_js: []const u8) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);
    try body.appendSlice(allocator, bindings.runtime_js);
    try body.append(allocator, '\n');
    if (layout_script.len > 0) {
        try body.appendSlice(allocator, layout_script);
        try body.append(allocator, '\n');
    }
    if (page_script.len > 0) {
        try body.appendSlice(allocator, page_script);
        try body.append(allocator, '\n');
    }
    if (component_scripts.len > 0) {
        try body.appendSlice(allocator, component_scripts);
        try body.append(allocator, '\n');
    }
    try body.appendSlice(allocator, bindings_js);
    // Flush renders the initial state, then the mount callbacks registered with
    // `onMount` run (still before the load event) and flush once more so any
    // state they changed is visible.
    try body.appendSlice(allocator, "__n.flush();\n__n.mount();\n");

    const escaped = try escapeScriptEndTagsAlloc(allocator, body.items);
    body.deinit(allocator);
    defer allocator.free(escaped);
    return std.fmt.allocPrint(allocator, "<script>(function () {{\n{s}\n}})();</script>", .{escaped});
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

fn readComponentTemplateAlloc(io: std.Io, allocator: std.mem.Allocator, component_name: []const u8) !?[]u8 {
    const filename = try std.fmt.allocPrint(allocator, "{s}.nsn", .{component_name});
    defer allocator.free(filename);

    var src_dir = std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer src_dir.close(io);

    var walker = try src_dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or std.mem.startsWith(u8, entry.path, "pages/")) continue;
        if (!std.ascii.eqlIgnoreCase(entry.basename, filename)) continue;
        const path = try std.fmt.allocPrint(allocator, "src/{s}", .{entry.path});
        defer allocator.free(path);
        return try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));
    }
    return null;
}

fn expandComponentsAlloc(io: std.Io, allocator: std.mem.Allocator, source: []const u8, depth: usize, component_scripts: *std.ArrayList(u8), component_id: *usize) anyerror![]u8 {
    if (depth > 64) return error.ComponentNestingTooDeep;
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);

    var cursor: usize = 0;
    while (cursor < source.len) {
        const open = std.mem.indexOfScalarPos(u8, source, cursor, '<') orelse {
            try output.appendSlice(allocator, source[cursor..]);
            break;
        };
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

        const tag = componentTagAt(source, open) orelse {
            try output.append(allocator, source[open]);
            cursor = open + 1;
            continue;
        };
        const closing = if (tag.self_closing) null else try matchingComponentClose(allocator, source, tag);
        if (!tag.self_closing and closing == null) return error.UnclosedComponent;

        const children_source = if (closing) |span| source[tag.end..span.start] else "";
        const expanded_children = try expandComponentsAlloc(io, allocator, children_source, depth + 1, component_scripts, component_id);
        defer allocator.free(expanded_children);

        const template_file = (try readComponentTemplateAlloc(io, allocator, tag.name)) orelse return error.ComponentNotFound;
        defer allocator.free(template_file);
        const component = try script.extractAlloc(allocator, template_file);
        defer allocator.free(component.source);
        defer allocator.free(component.script);
        const expanded_template = try expandComponentsAlloc(io, allocator, component.source, depth + 1, component_scripts, component_id);
        defer allocator.free(expanded_template);
        var rendered = try replaceAllSlotsAlloc(allocator, expanded_template, expanded_children);
        defer allocator.free(rendered);
        var forwarded_attrs: ?[]u8 = null;
        if (component.script.len > 0) {
            component_id.* += 1;
            const prepared = try prepareComponentAlloc(allocator, rendered, component.script, tag.attrs, component_id.*);
            allocator.free(rendered);
            rendered = prepared.markup;
            forwarded_attrs = prepared.forwarded_attrs;
            try component_scripts.appendSlice(allocator, prepared.javascript);
            try component_scripts.append(allocator, '\n');
            allocator.free(prepared.javascript);
        }
        if (tag.attrs.len > 0) {
            const attrs = forwarded_attrs orelse try allocator.dupe(u8, tag.attrs);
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

    return try output.toOwnedSlice(allocator);
}

const ComponentProp = struct {
    name: []const u8,
    map: ?[]const u8,
    default_key: []const u8,
};

const PreparedComponent = struct {
    markup: []u8,
    javascript: []u8,
    forwarded_attrs: []u8,
};

fn prepareComponentAlloc(allocator: std.mem.Allocator, markup: []const u8, component_script: []const u8, usage_attrs: []const u8, instance_id: usize) !PreparedComponent {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var props: std.ArrayList(ComponentProp) = .empty;
    var declarations: std.ArrayList(u8) = .empty;
    var exports: std.ArrayList([]const u8) = .empty;
    var mutable_exports: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, component_script, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (parseComponentProp(trimmed)) |prop| {
            try props.append(a, prop);
        } else {
            try declarations.appendSlice(a, line);
            try declarations.append(a, '\n');
            if (declaredName(trimmed)) |name| {
                try appendUniqueName(a, &exports, name);
                if (std.mem.startsWith(u8, trimmed, "let ")) try appendUniqueName(a, &mutable_exports, name);
            }
        }
    }

    try collectConditionalProps(a, markup, &props, exports.items);

    const parsed_attrs = try bindings.parseAttributes(a, usage_attrs, 0, usage_attrs.len);
    const static_markup = try foldStaticConditionalsAlloc(a, markup, props.items, parsed_attrs, 0);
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
    try javascript.appendSlice(a, "const ");
    try javascript.appendSlice(a, instance_name);
    try javascript.appendSlice(a, " = (() => {\n");
    try javascript.appendSlice(a, declarations.items);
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
        if (hasName(mutable_exports.items, name)) {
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
        try javascript.appendSlice(a, "get ");
        try javascript.appendSlice(a, prop.name);
        try javascript.appendSlice(a, "() { return ");
        if (prop.map) |map| {
            try javascript.appendSlice(a, map);
            try javascript.append(a, '[');
            if (supplied) |value| {
                try appendPropValue(a, &javascript, value);
            } else {
                try appendJsString(a, &javascript, prop.default_key);
            }
            try javascript.appendSlice(a, "] ?? ");
            try javascript.appendSlice(a, map);
            try javascript.append(a, '[');
            try appendJsString(a, &javascript, prop.default_key);
            try javascript.append(a, ']');
        } else {
            if (supplied) |value| {
                try appendPropValue(a, &javascript, value);
            } else {
                try javascript.appendSlice(a, "undefined");
            }
        }
        try javascript.appendSlice(a, "; }");
        has_export = true;
    }
    try javascript.appendSlice(a, "};\n})();\n");

    const rewritten = try rewriteComponentBindingsAlloc(allocator, static_markup, exports.items, instance_name);
    errdefer allocator.free(rewritten);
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
            if (!property_access and hasName(exports, name)) {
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
        const condition_start = open + "{#if ".len;
        const condition_end = std.mem.indexOfScalarPos(u8, source, condition_start, '}') orelse {
            try output.appendSlice(allocator, source[open..]);
            return try output.toOwnedSlice(allocator);
        };
        const condition = std.mem.trim(u8, source[condition_start..condition_end], " \t\r\n");

        var scan = condition_end + 1;
        var nested: usize = 1;
        var else_start: ?usize = null;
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

        if (findProp(props, condition)) |prop| {
            if (prop.map == null) {
                if (findAttribute(attrs, condition)) |value| {
                    if (isStaticAttributeValue(value)) {
                        const truthy = value.len > 0;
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

fn parseComponentProp(line: []const u8) ?ComponentProp {
    if (!std.mem.startsWith(u8, line, "type ")) return null;
    const assignment = std.mem.indexOf(u8, line, " = ") orelse return null;
    const name = line[5..assignment];
    if (!isJsIdentifier(name)) return null;
    const value = line[assignment + 3 ..];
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
        if (byte == '\\' or byte == '\'') try out.append(allocator, '\\');
        try out.append(allocator, byte);
    }
    try out.append(allocator, '\'');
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
        &.{ root_layout, about_layout },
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
        allocator,
        "<button class=\"{baseline} {variant} {size}\"></button>",
        component_script,
        "variant=\"secondary\" size=\"lg\" aria-label=\"action\"",
        1,
    );
    defer allocator.free(prepared.markup);
    defer allocator.free(prepared.javascript);
    defer allocator.free(prepared.forwarded_attrs);

    try std.testing.expectEqualStrings(
        "<button class=\"{__n_component_1.baseline} {__n_component_1.variant} {__n_component_1.size}\"></button>",
        prepared.markup,
    );
    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "get variant() { return variants['secondary'] ?? variants['primary']; }") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "get size() { return sizes['lg'] ?? sizes['md']; }") != null);
    try std.testing.expectEqualStrings(" aria-label=\"action\"", prepared.forwarded_attrs);

    const defaults = try prepareComponentAlloc(allocator, "<button>{variant} {size}</button>", component_script, "", 2);
    defer allocator.free(defaults.markup);
    defer allocator.free(defaults.javascript);
    defer allocator.free(defaults.forwarded_attrs);
    try std.testing.expect(std.mem.indexOf(u8, defaults.javascript, "get variant() { return variants['primary'] ?? variants['primary']; }") != null);
    try std.testing.expect(std.mem.indexOf(u8, defaults.javascript, "get size() { return sizes['md'] ?? sizes['md']; }") != null);

    const dynamic = try prepareComponentAlloc(allocator, "<button class=\"{variant}\"></button>", component_script, "variant=\"{open ? 'secondary' : 'primary'}\"", 3);
    defer allocator.free(dynamic.markup);
    defer allocator.free(dynamic.javascript);
    defer allocator.free(dynamic.forwarded_attrs);
    try std.testing.expect(std.mem.indexOf(u8, dynamic.javascript, "get variant() { return variants[open ? 'secondary' : 'primary'] ?? variants['primary']; }") != null);

    const template_literal = try prepareComponentAlloc(allocator, "<button class=\"{variant}\"></button>", component_script, "variant=`${open ? 'secondary' : 'primary'}`", 4);
    defer allocator.free(template_literal.markup);
    defer allocator.free(template_literal.javascript);
    defer allocator.free(template_literal.forwarded_attrs);
    try std.testing.expect(std.mem.indexOf(u8, template_literal.javascript, "get variant() { return variants[open ? 'secondary' : 'primary'] ?? variants['primary']; }") != null);
}

test "mutable component state exports a live getter" {
    const allocator = std.testing.allocator;
    const prepared = try prepareComponentAlloc(
        allocator,
        "<ul class=\"{menuShow ? 'bg-blue-500' : 'bg-green-500'}\"></ul><button onclick={toggleMenu}></button>",
        "let menuShow = false;\nfunction toggleMenu() { menuShow = !menuShow; }",
        "",
        1,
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
        allocator,
        markup,
        "let variant = 'button';",
        "href=\"/docs\"",
        1,
    );
    defer allocator.free(prepared.markup);
    defer allocator.free(prepared.javascript);
    defer allocator.free(prepared.forwarded_attrs);

    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "{#if") == null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "href={__n_component_1.href}") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "<a ") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.markup, "<button") == null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.javascript, "get href() { return '/docs'; }") != null);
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

    const without_href = try prepareComponentAlloc(allocator, markup, "let variant = 'button';", "", 2);
    defer allocator.free(without_href.markup);
    defer allocator.free(without_href.javascript);
    defer allocator.free(without_href.forwarded_attrs);
    try std.testing.expect(std.mem.indexOf(u8, without_href.javascript, "get href() { return undefined; }") != null);
    try std.testing.expect(std.mem.indexOf(u8, without_href.markup, "<a ") == null);
    try std.testing.expect(std.mem.indexOf(u8, without_href.markup, "<button") != null);

    const dynamic_href = try prepareComponentAlloc(allocator, markup, "let variant = 'button';", "href=\"{target}\"", 3);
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

    // and the runtime registers redirect/goto before the page script runs
    const registered = std.mem.indexOf(u8, document, "globalThis.redirect = __n_redirect") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, document, "globalThis.goto = __n_goto") != null);
    const handler = std.mem.indexOf(u8, document, "function redirect2home()") orelse return error.TestUnexpectedResult;
    try std.testing.expect(registered < handler);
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
    try std.testing.expect(std.mem.indexOf(u8, document, "globalThis.onMount = __n.onMount") != null);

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
