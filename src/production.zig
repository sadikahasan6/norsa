//! Production rendering helpers for `ns build` and `ns serve`.
//!
//! This module is deliberately small and importable from the CLI: it can render
//! one Norsa route to HTML and generate the production stylesheet, without
//! depending on the dev-only hot reload client or fingerprinting polling.

const std = @import("std");
const router = @import("router.zig");
const script = @import("script.zig");
const styles = @import("styles.zig");
const diagnostic = @import("diagnostic.zig");
const navigation = @import("navigation.zig");
const template = @import("template.zig");
const minify = @import("minify.zig");
const mangle = @import("mangle.zig");
const db = @import("db.zig");
const mail = @import("mail.zig");
const middleware = @import("middleware.zig");
const telemetry = @import("telemetry.zig");
const storage = @import("storage.zig");
const auth = @import("auth.zig");
const port_owner = @import("port.zig");
const request_body = @import("body.zig");
const ws = @import("ws.zig");
const bindings = @import("bindings.zig");
const api = @import("api.zig");
const worker_pool_mod = @import("worker_pool.zig");
const migrate = @import("migrate.zig");
const security_headers = @import("security_headers.zig");
const httpz = @import("httpz/httpz.zig");
const posix = @import("httpz/posix.zig");

/// A route that `ns build` precompiled into `dist/`.
pub const Route = struct {
    path: []const u8,
    status: std.http.Status,
    /// The document, or null when `redirect` answered the route instead.
    body: ?[]u8 = null,
    /// A target the page redirects to at render time. `ns build` leaves such a
    /// route out of `dist/` so `ns serve` can answer the 302 per request.
    redirect: ?[]u8 = null,
};

/// Render one request target the way production would serve it, or null when no
/// page exists for it. The returned HTML already includes the stylesheet link
/// and navigation runtime, so `ns serve` can answer from disk without re-doing
/// the Norsa pipeline per request.
pub fn renderRoute(
    io: std.Io,
    allocator: std.mem.Allocator,
    target: []const u8,
) !?Route {
    diagnostic.reset();
    const resolved = try router.resolve(io, allocator, target, null, null);
    const page = resolved orelse return null;
    defer if (page.body) |body| allocator.free(body);
    defer router.freeDebugAlloc(allocator, page);

    diagnostic.recovered();
    if (page.redirect) |location| {
        // A build has no response to send a header from: the route stays out of
        // `dist/` and `ns serve` renders it per request, where the 302 can be
        // answered instead of writing a page that only flickers away.
        return .{ .path = target, .status = page.status, .redirect = try allocator.dupe(u8, location) };
    }
    const body = try productionDocumentAlloc(allocator, page.body.?, page.status);
    return .{ .path = target, .status = page.status, .body = body };
}

/// Generate the production stylesheet from the current project sources.
pub fn stylesheet(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    return styles.generate(io, allocator);
}

/// Render the index page for `/` the way `ns serve` would during production.
pub fn renderIndex(
    io: std.Io,
    allocator: std.mem.Allocator,
) !?Route {
    const index = std.Io.Dir.cwd().readFileAlloc(io, "src/index.html", allocator, .limited(10 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(index);

    diagnostic.reset();
    const page_path = "src/pages/page.nsn";
    const page = std.Io.Dir.cwd().readFileAlloc(io, page_path, allocator, .limited(10 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(page);

    diagnostic.beginDocument(page_path);
    // The root page can redirect too, and it must not be written as a document
    // either: `ns serve` answers the 302 from the project sources.
    if (try script.redirectAlloc(allocator, page, .ok)) |redirect| {
        defer allocator.free(redirect.location);
        return .{
            .path = "/",
            .status = .found,
            .redirect = try router.redirectLocationAlloc(allocator, "/", redirect.location),
        };
    }

    const resolved = try template.composeDocumentAlloc(io, allocator, index, null, page);
    defer allocator.free(resolved);

    diagnostic.recovered();
    const body = try productionDocumentAlloc(allocator, resolved, .ok);
    return .{ .path = "/", .status = .ok, .body = body };
}

/// Render the compiled error page Norsa would show for a missing route, so a
/// host serving `dist/` alone can answer 404s with a filled-in document (the
/// page state and layout are baked in, exactly as a request would render it).
pub fn renderErrorPage(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    diagnostic.reset();
    const resolved = (try router.errorDocumentAlloc(io, allocator, .not_found, "/404")) orelse
        return error.ErrorPageNotFound;
    defer allocator.free(resolved);

    diagnostic.recovered();
    return try productionDocumentAlloc(allocator, resolved, .not_found);
}

/// Wrap a composed page body for production delivery: insert the stylesheet
/// link if it is missing and add the navigation runtime. Production responses
/// do not include the dev hot reload client or fingerprint meta.
fn productionDocumentAlloc(
    allocator: std.mem.Allocator,
    body: []const u8,
    status: std.http.Status,
) ![]u8 {
    _ = status;
    const doc = try navigation.injectIntoDocumentAlloc(allocator, body);
    return doc;
}

// --- `ns build` -----------------------------------------------------------

pub const BuildOptions = struct {
    /// `false` for `ns build --no-minify`: dump the documents as rendered.
    minify_output: bool = true,
    /// `true` for `ns build --static`: write a self-contained static site to
    /// `dist-static/` instead of the server bundle in `dist/`.
    static_site: bool = false,
    /// Destination for the build. `ns build` uses `dist/`; `ns build --static`
    /// uses `dist-static/` so both outputs can coexist.
    output_dir: []const u8 = "dist",
    /// Base URL a static build is served from, like `/norsa` for
    /// sadikahasan6.github.io/norsa/. Every root-absolute URL the
    /// documents and the stylesheet carry is restated under it, so styles
    /// and the other pages keep working once the `dist-static/` contents
    /// are uploaded to that path. `/` (the default) leaves root-absolute
    /// URLs untouched.
    base: []const u8 = "/",
};

pub const BuildReport = struct {
    routes: usize = 0,
    assets: usize = 0,
    html_bytes: usize = 0,
    css_bytes: usize = 0,
    /// Routes whose page redirects at render time. They have no document, so
    /// `ns serve` answers them from the project sources.
    redirects: usize = 0,
    /// Routes skipped because they need a request (dynamic or protected). A
    /// static build warns about these instead of writing an unusable page.
    dynamic_routes: usize = 0,
};

/// `ns build`: render every static route into `dist/`, minify it, generate the
/// stylesheet there and copy only the `public/` files the output links to.
/// Dynamic (`[slug]`) and protected (`+name`) routes are not rendered: they
/// need a request to resolve, and `ns serve` renders them per request.
///
/// A static build (`options.static_site`) instead writes `dist-static/`, copies
/// every `public/` file, and warns about routes that cannot be represented
/// without a server. It never deletes or modifies the regular `dist/`.
pub fn build(io: std.Io, allocator: std.mem.Allocator, options: BuildOptions) !BuildReport {
    const cwd = std.Io.Dir.cwd();
    const output_dir = options.output_dir;
    cwd.deleteTree(io, output_dir) catch {};
    try cwd.createDirPath(io, output_dir);

    // Every document written, so `public/` can be narrowed to what is linked.
    var documents: std.ArrayList([]u8) = .empty;
    defer {
        for (documents.items) |document| allocator.free(document);
        documents.deinit(allocator);
    }

    var pages = cwd.openDir(io, "src/pages", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return error.NoPages,
        else => return err,
    };
    defer pages.close(io);

    var targets: std.ArrayList([]u8) = .empty;
    defer {
        for (targets.items) |target| allocator.free(target);
        targets.deinit(allocator);
    }
    var report = BuildReport{};
    var walker = try pages.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "page.nsn")) continue;
        const directory = std.fs.path.dirname(entry.path) orelse "";
        if (needsRequest(directory)) {
            report.dynamic_routes += 1;
            continue;
        }
        try targets.append(allocator, try routeTargetAlloc(allocator, directory));
    }

    // Routes render in parallel: each target is independent (its own
    // sources in, its own dist file out) and the render caches are already
    // mutex-guarded for the serving threads. Results land in per-target
    // slots and aggregate afterwards, so counts and error order stay
    // deterministic; the lowest-indexed failure is the one reported.
    const BuildSlot = struct {
        body: ?[]u8 = null,
        err: ?anyerror = null,
        is_route: bool = false,
        is_redirect: bool = false,
        html_bytes: usize = 0,
    };
    const BuildState = struct {
        io: std.Io,
        allocator: std.mem.Allocator,
        options: BuildOptions,
        output_dir: []const u8,
        targets: [][]u8,
        slots: []BuildSlot,
        next: std.atomic.Value(usize) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),
    };
    const buildWorker = struct {
        fn run(state: *BuildState) void {
            const bio = state.io;
            const balloc = state.allocator;
            while (!state.failed.load(.acquire)) {
                const idx = state.next.fetchAdd(1, .monotonic);
                if (idx >= state.targets.len) return;
                const target = state.targets[idx];
                const slot = &state.slots[idx];
                const rendered = renderRoute(bio, balloc, target) catch |err| {
                    slot.err = err;
                    state.failed.store(true, .release);
                    return;
                } orelse continue;
                if (rendered.redirect) |location| {
                    balloc.free(location);
                    if (rendered.body) |body| balloc.free(body);
                    // Nothing to write: `ns serve` answers the 302 from the sources.
                    slot.is_redirect = true;
                    continue;
                }
                slot.body = rendered.body;
                slot.is_route = true;
            }
        }
    }.run;

    const slots = try allocator.alloc(BuildSlot, targets.items.len);
    for (slots) |*slot| slot.* = .{};
    defer {
        for (slots) |*slot| {
            if (slot.body) |body| allocator.free(body);
        }
        allocator.free(slots);
    }
    var state = BuildState{
        .io = io,
        .allocator = allocator,
        .options = options,
        .output_dir = output_dir,
        .targets = targets.items,
        .slots = slots,
    };
    const worker_total: usize = if (targets.items.len < 2)
        1
    else
        std.math.clamp(std.Thread.getCpuCount() catch 1, 1, 16);
    var threads: [15]std.Thread = undefined;
    var spawned: usize = 0;
    while (spawned + 1 < worker_total) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(.{}, buildWorker, .{&state}) catch break;
    }
    buildWorker(&state);
    for (threads[0..spawned]) |thread| thread.join();

    for (slots, targets.items) |*slot, target| {
        if (slot.err) |err| {
            // The build stops here: print the route and the source line before
            // the error leaves, so the CLI can stay a one-line status.
            reportBuildFailure(io, allocator, err, target);
            return err;
        }
        if (slot.is_route) report.routes += 1;
        if (slot.is_redirect) report.redirects += 1;
    }

    // The 404 document `ns serve` falls back to for anything not built.
    const error_page = renderErrorPage(io, allocator) catch |err| switch (err) {
        error.ErrorPageNotFound => try allocator.dupe(u8, "<!DOCTYPE html><title>Not Found</title><h1>404</h1>"),
        else => {
            reportBuildFailure(io, allocator, err, "/404");
            return err;
        },
    };
    defer allocator.free(error_page);
    const generated = try stylesheet(io, allocator);
    defer allocator.free(generated);

    // Strip development source maps before collecting names, so the
    // `norsa-srcmap` id never enters the production mapping.
    for (slots) |*slot| {
        if (slot.body) |body| {
            const stripped = try stripSourceMapAlloc(allocator, body);
            allocator.free(body);
            slot.body = stripped;
        }
    }
    const error_doc = try stripSourceMapAlloc(allocator, error_page);
    defer allocator.free(error_doc);

    var mapping = mangle.Mapping.init(allocator);
    defer mapping.deinit();
    if (options.minify_output) {
        for (slots) |slot| {
            if (slot.body) |body| try mangle.collectHtml(&mapping, body);
        }
        try mangle.collectHtml(&mapping, error_doc);
        try mangle.collectCss(&mapping, generated);
        // Scan linked public CSS and JS assets too, so generated codes do
        // not collide with names used there.
        {
            var public_dir = cwd.openDir(io, "public", .{ .iterate = true }) catch null;
            if (public_dir) |*pd| {
                defer pd.close(io);
                var asset_walker = pd.walk(allocator) catch null;
                if (asset_walker) |*w| {
                    defer w.deinit();
                    while (w.next(io) catch null) |entry| {
                        if (entry.kind != .file) continue;
                        const ext = std.fs.path.extension(entry.path);
                        const contents = pd.readFileAlloc(io, entry.path, allocator, .limited(64 * 1024 * 1024)) catch continue;
                        defer allocator.free(contents);
                        if (std.ascii.eqlIgnoreCase(ext, ".css")) {
                            mangle.collectCss(&mapping, contents) catch {};
                        } else if (std.ascii.eqlIgnoreCase(ext, ".js")) {
                            mangle.reserveJsStrings(&mapping, contents) catch {};
                        }
                    }
                }
            }
        }
        try mapping.assignCodes();
        if (!options.static_site) {
            const map_path = try std.fmt.allocPrint(allocator, "{s}/_norsa-mangle.json", .{output_dir});
            defer allocator.free(map_path);
            const map_json = try mapping.writeJson(allocator);
            defer allocator.free(map_json);
            try writeDistFile(io, map_path, map_json);
        }
    }

    for (slots, targets.items) |*slot, target| {
        if (slot.body) |body| {
            const rewritten = if (options.minify_output)
                try mangle.rewriteHtml(allocator, body, &mapping)
            else
                try allocator.dupe(u8, body);
            defer allocator.free(rewritten);
            const final = if (options.minify_output)
                try minify.html(allocator, rewritten)
            else
                try allocator.dupe(u8, rewritten);
            errdefer allocator.free(final);
            const path = try distPathAlloc(allocator, output_dir, target);
            defer allocator.free(path);
            const served = try staticBaseRewrittenAlloc(allocator, final, options);
            defer allocator.free(served);
            try writeDistFile(io, path, served);
            allocator.free(body);
            slot.body = final;
            slot.html_bytes = served.len;
            report.html_bytes += served.len;
        }
    }
    for (slots) |*slot| {
        if (slot.body) |document| {
            try documents.append(allocator, document);
            slot.body = null;
        }
    }

    const error_rewritten = if (options.minify_output)
        try mangle.rewriteHtml(allocator, error_doc, &mapping)
    else
        try allocator.dupe(u8, error_doc);
    defer allocator.free(error_rewritten);
    const not_found = if (options.minify_output)
        try minify.html(allocator, error_rewritten)
    else
        try allocator.dupe(u8, error_rewritten);
    defer allocator.free(not_found);
    const not_found_path = try std.fmt.allocPrint(allocator, "{s}/404.html", .{output_dir});
    defer allocator.free(not_found_path);
    const not_found_served = try staticBaseRewrittenAlloc(allocator, not_found, options);
    defer allocator.free(not_found_served);
    try writeDistFile(io, not_found_path, not_found_served);
    try documents.append(allocator, try allocator.dupe(u8, not_found));

    const minified_css = if (options.minify_output)
        try minify.css(allocator, generated)
    else
        try allocator.dupe(u8, generated);
    defer allocator.free(minified_css);
    const css = if (options.minify_output)
        try mangle.rewriteCss(allocator, minified_css, &mapping)
    else
        try allocator.dupe(u8, minified_css);
    defer allocator.free(css);
    const css_path = try std.fmt.allocPrint(allocator, "{s}/_norsa.css", .{output_dir});
    defer allocator.free(css_path);
    const css_served = try staticBaseRewrittenAlloc(allocator, css, options);
    defer allocator.free(css_served);
    try writeDistFile(io, css_path, css_served);
    report.css_bytes = css_served.len;

    // The shared bindings runtime as a content-hashed asset: pages carry
    // only a <script src> to it (see template.zig payload assembly), so
    // repeat visits and client-side navigations reuse the cached copy.
    const runtime_name = try bindings.runtimeAssetName(allocator);
    defer allocator.free(runtime_name);
    const runtime_js = try bindings.runtimeAssetJs(allocator);
    defer allocator.free(runtime_js);
    const runtime_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ output_dir, runtime_name });
    defer allocator.free(runtime_path);
    // Framework runtime code addresses its own generated data markers, not
    // site classes/ids, so it stays unchanged.
    try writeDistFile(io, runtime_path, runtime_js);

    // The navigation runtime is externalized the same way: a content-hashed,
    // cacheable script that every document references by name.
    const nav_runtime_name = try navigation.runtimeAssetName(allocator);
    defer allocator.free(nav_runtime_name);
    const nav_runtime_js = try navigation.runtimeAssetJs(allocator);
    defer allocator.free(nav_runtime_js);
    const nav_runtime_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ output_dir, nav_runtime_name });
    defer allocator.free(nav_runtime_path);
    try writeDistFile(io, nav_runtime_path, nav_runtime_js);

    var public = cwd.openDir(io, "public", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return report,
        else => return err,
    };
    defer public.close(io);
    var assets = try public.walk(allocator);
    defer assets.deinit();
    while (try assets.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const url = try std.fmt.allocPrint(allocator, "/{s}", .{entry.path});
        defer allocator.free(url);
        if (!options.static_site and !isLinked(documents.items, css, url)) continue;

        const contents = try public.readFileAlloc(io, entry.path, allocator, .limited(64 * 1024 * 1024));
        defer allocator.free(contents);
        const processed = if (options.minify_output)
            try mangle.rewriteAsset(allocator, entry.path, contents, &mapping)
        else
            try allocator.dupe(u8, contents);
        defer allocator.free(processed);
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ output_dir, entry.path });
        defer allocator.free(path);
        try writeDistFile(io, path, processed);
        report.assets += 1;
    }

    // Tells `ns serve --static` which base this build was made for, so the
    // local preview serves it the same way the host will.
    if (options.static_site) {
        const marker_path = try std.fmt.allocPrint(allocator, "{s}/.norsa-base", .{output_dir});
        defer allocator.free(marker_path);
        try writeDistFile(io, marker_path, options.base);
    }

    return report;
}

/// True for a route that cannot be rendered without a request: a dynamic
/// `[slug]` or auth protected `+name` directory anywhere in its path.
fn needsRequest(directory: []const u8) bool {
    var segments = std.mem.splitScalar(u8, directory, '/');
    while (segments.next()) |segment| {
        if (segment.len > 0 and (segment[0] == '[' or segment[0] == '+')) return true;
    }
    return false;
}

fn routeTargetAlloc(allocator: std.mem.Allocator, directory: []const u8) ![]u8 {
    if (directory.len == 0) return allocator.dupe(u8, "/");
    return std.fmt.allocPrint(allocator, "/{s}", .{directory});
}

fn distPathAlloc(allocator: std.mem.Allocator, output_dir: []const u8, target: []const u8) ![]u8 {
    if (std.mem.eql(u8, target, "/")) return std.fmt.allocPrint(allocator, "{s}/index.html", .{output_dir});
    return std.fmt.allocPrint(allocator, "{s}{s}/index.html", .{ output_dir, target });
}

fn writeDistFile(io: std.Io, path: []const u8, contents: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |directory| try cwd.createDirPath(io, directory);
    try cwd.writeFile(io, .{ .sub_path = path, .data = contents });
}

/// Prints the report for a route `ns build` could not render: the same block
/// the development server writes, so a failing build can be fixed from its
/// output alone instead of a bare Zig error name.
fn reportBuildFailure(io: std.Io, allocator: std.mem.Allocator, err: anyerror, target: []const u8) void {
    const report = diagnostic.capture(io, err, target);
    const text = diagnostic.formatReportAlloc(allocator, report) catch return;
    defer allocator.free(text);
    std.debug.print("{s}\n", .{text});
}

/// The production form of one document: the development source map removed,
/// then every comment and every avoidable byte of whitespace gone. The inline
/// scripts and `<style>` blocks are minified by `minify.html` itself.
fn finalizeAlloc(allocator: std.mem.Allocator, document: []const u8, run_minify: bool, class_map: ?*const mangle.Mapping) ![]u8 {
    const stripped = try stripSourceMapAlloc(allocator, document);
    if (!run_minify) return stripped;
    defer allocator.free(stripped);
    if (class_map) |map| {
        const rewritten = try mangle.rewriteHtml(allocator, stripped, map);
        defer allocator.free(rewritten);
        return minify.html(allocator, rewritten);
    }
    return minify.html(allocator, stripped);
}

/// Removes the `<script id="norsa-srcmap">` block the development error
/// overlay reads. It names local files and lines, which a deployed page has no
/// use for, so production ships neither the block nor its bytes.
fn stripSourceMapAlloc(allocator: std.mem.Allocator, document: []const u8) ![]u8 {
    const opening = "<script type=\"application/json\" id=\"norsa-srcmap\">";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, document, cursor, opening)) |start| {
        const close = std.mem.indexOfPos(u8, document, start, "</script>") orelse break;
        try out.appendSlice(allocator, document[cursor..start]);
        cursor = close + "</script>".len;
    }
    try out.appendSlice(allocator, document[cursor..]);
    return out.toOwnedSlice(allocator);
}

/// True when one of `documents` or the stylesheet links to `url`. The byte after
/// the match must end the reference, so `/logo` is not satisfied by
/// `/logo-full.png`.
fn isLinked(documents: []const []u8, css: []const u8, url: []const u8) bool {
    for (documents) |document| {
        if (references(document, url)) return true;
    }
    return references(css, url);
}

fn references(contents: []const u8, url: []const u8) bool {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, contents, cursor, url)) |at| {
        const end = at + url.len;
        if (end == contents.len) return true;
        switch (contents[end]) {
            '"', '\'', '?', '#', ')', ' ', '>', ',', '\n', '\r', '\t' => return true,
            else => cursor = end,
        }
    }
    return false;
}

// --- Static site base path ------------------------------------------------

/// True when the base is the site root: documents keep their root-absolute
/// URLs and nothing below applies.
fn baseIsRoot(base: []const u8) bool {
    return std.mem.eql(u8, base, "/");
}

/// The static-site form of `contents` when the build has a `/name` base:
/// every root-absolute URL is restated under the base. Root builds and the
/// server bundle get `contents` unchanged.
fn staticBaseRewrittenAlloc(allocator: std.mem.Allocator, contents: []const u8, options: BuildOptions) ![]u8 {
    if (!options.static_site or baseIsRoot(options.base)) return allocator.dupe(u8, contents);
    return rewriteBaseAlloc(allocator, contents, options.base);
}

/// Prefixes every root-absolute URL in `contents` with `base` (say `/norsa`):
/// the `href`, `src` and `action` attributes and CSS `url()` values. A
/// document's other references — `#fragment`, `?query`, protocol-relative
/// `//cdn…` URLs, form actions written `?/name` — are left as they were,
/// and a base of `/` changes nothing.
///
/// Script strings are left alone too: they are code, not markup. A string
/// like `"/docs"` may be a path comparison, a join operand, or an API call
/// (`path.indexOf("/docs")`, `base + "/search-index.json"`), and restating
/// it corrupted the value instead of the URL it was meant for. Root-absolute
/// targets handed to `goto()`/`redirect()` are resolved against the base at
/// runtime instead (see `bindings.zig`).
fn rewriteBaseAlloc(allocator: std.mem.Allocator, contents: []const u8, base: []const u8) ![]u8 {
    if (baseIsRoot(base)) return allocator.dupe(u8, contents);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var cursor: usize = 0;
    while (cursor < contents.len) {
        const prefix = attributePrefixLengthAt(contents, cursor) orelse cssUrlPrefixLengthAt(contents, cursor);
        if (prefix == null) {
            try out.append(allocator, contents[cursor]);
            cursor += 1;
            continue;
        }
        // The prefix (`href=`, `src=`, `action=`, `url(`) is emitted byte for
        // byte; what follows decides whether the value is restated.
        try out.appendSlice(allocator, contents[cursor .. cursor + prefix.?]);
        cursor += prefix.?;
        // The value may open with a quote; either way the bytes at `cursor`
        // start the value itself.
        if (cursor < contents.len and (contents[cursor] == '"' or contents[cursor] == '\'')) {
            try out.append(allocator, contents[cursor]);
            cursor += 1;
        }
        // A root-absolute value starts with `/` and is not protocol-relative:
        // the base takes the place of the leading `/`, which stays in place as
        // the separator (`/docs` under `/norsa` is `/norsa/docs`).
        if (cursor + 1 < contents.len and contents[cursor] == '/' and contents[cursor + 1] != '/') {
            try out.appendSlice(allocator, base);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Length of the attribute prefix (`href=`, `src=`, `action=`) starting at
/// `at`, case-insensitive like HTML attribute names, and only when the byte
/// before it could open a tag or separate attributes. Null otherwise.
fn attributePrefixLengthAt(contents: []const u8, at: usize) ?usize {
    const prefixes = [_][]const u8{ "href=", "src=", "action=" };
    for (prefixes) |prefix| {
        if (at + prefix.len > contents.len) continue;
        if (!std.ascii.eqlIgnoreCase(contents[at .. at + prefix.len], prefix)) continue;
        if (at == 0) return prefix.len;
        switch (contents[at - 1]) {
            ' ', '\t', '\n', '\r', '<', '/' => return prefix.len,
            else => {},
        }
    }
    return null;
}

/// Length of the CSS `url(` prefix starting at `at` (case-insensitive), only
/// when the byte before it could separate declarations. Null otherwise.
fn cssUrlPrefixLengthAt(contents: []const u8, at: usize) ?usize {
    if (at + 4 > contents.len) return null;
    if (!std.ascii.eqlIgnoreCase(contents[at .. at + 4], "url(")) return null;
    if (at == 0) return 4;
    switch (contents[at - 1]) {
        ' ', '\t', '\n', '\r', '(', ':', ';', '}', ',' => return 4,
        else => {},
    }
    return null;
}

// --- Graceful shutdown ----------------------------------------------------
//
// `ns serve` must not drop a response because it was told to stop: a deploy, a
// `docker stop`, or Ctrl+C sends SIGTERM/SIGINT, and the process should finish
// what it is writing and then leave. The signal handlers below stop the accept
// loop; `serve` then waits for the requests already in flight.

/// How long `serve` keeps answering in-flight requests after a signal before
/// it exits anyway. A process manager's stop timeout is usually 10–30 s, so the
/// drain has to end on its own rather than wait forever.
const drain_timeout_ms: usize = 10 * 1000;

/// How often the drain loop re-checks the in-flight count.
const drain_poll_ms: usize = 10;

/// Set by `onSignal` and only read afterwards; the accept loop stops when it is
/// true. Written by a signal handler, so it is an atomic and nothing else.
var stop_requested: std.atomic.Value(bool) = .init(false);

/// Requests whose response is not finished yet. A request is counted from the
/// moment its head is read until its response is written, which is exactly the
/// work `serve` must not cut off. `accept` and idle keep-alive connections are
/// not counted: those can be closed at once.
var in_flight: std.atomic.Value(usize) = .init(0);

/// The listening socket, published before the handlers are installed so the
/// handler can shut it down. Stored as an integer because the handle type is a
/// file descriptor on POSIX but a pointer-sized `HANDLE` on Windows; `0` means
/// no server is listening.
var listener_handle: std.atomic.Value(usize) = .init(0);

/// Whether `std.posix.fd_t` is a pointer, as it is on Windows, rather than an
/// integer file descriptor, as it is on POSIX.
const handle_is_pointer = @typeInfo(std.posix.fd_t) == .pointer;

fn handleToInt(handle: std.posix.fd_t) usize {
    if (comptime handle_is_pointer) return @intFromPtr(handle);
    return @intCast(handle);
}

fn intToHandle(value: usize) std.posix.fd_t {
    if (comptime handle_is_pointer) return @ptrFromInt(value);
    return @intCast(value);
}

/// Handles SIGINT (Ctrl+C) and SIGTERM (`docker stop`, process managers).
///
/// `accept` retries `EINTR`, so setting a flag cannot interrupt a blocked
/// accept: the handler shuts the listening socket down instead, and the pending
/// accept then fails with `SocketNotListening`, which the loop treats as the
/// stop signal. Only async-signal-safe work happens here: an atomic store and
/// one `shutdown` syscall.
fn onSignal(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
    const handle = listener_handle.load(.acquire);
    if (handle == 0) return;
    _ = std.posix.system.shutdown(intToHandle(handle), std.posix.SHUT.RDWR);
}

/// Routes SIGINT and SIGTERM to `onSignal`. Without these the process dies on
/// the spot, mid-response, whenever it is asked to stop.
fn installSignalHandlers() void {
    // Windows has no POSIX signals to catch; the process keeps its default
    // termination behaviour there.
    if (@import("builtin").os.tag == .windows) return;

    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);
}

/// Waits up to `drain_timeout_ms` for the requests already being answered, so
/// their responses leave instead of dying with the process.
fn drain(io: std.Io) void {
    const pending = in_flight.load(.acquire);
    if (pending > 0) {
        std.debug.print(
            "\x1b[33mShutting down\x1b[0m: waiting for {d} in-flight request(s) to finish...\n",
            .{pending},
        );
    }

    var waited_ms: usize = 0;
    while (in_flight.load(.acquire) > 0 and waited_ms < drain_timeout_ms) : (waited_ms += drain_poll_ms) {
        std.Io.sleep(io, .{ .nanoseconds = drain_poll_ms * std.time.ns_per_ms }, .awake) catch break;
    }

    const remaining = in_flight.load(.acquire);
    if (remaining > 0) {
        std.debug.print(
            "\x1b[31mShutdown deadline reached\x1b[0m: {d} request(s) still running; exiting.\n",
            .{remaining},
        );
    }
    std.debug.print("\x1b[32mStopped\x1b[0m: production server closed.\n", .{});
}

// --- `ns serve` -----------------------------------------------------------

/// One pre-built wire form of a static asset: the body and the header blocks
/// that precede it. The header blocks end with the Content-Length line and CRLF
/// (no blank line), so a response is a short writev of header, optional cookie,
/// blank line and body.
pub const WireVariant = struct {
    body: []const u8,
    plain_head: []const u8,
    secure_head: []const u8,
};

pub const StaticWire = struct {
    html: bool,
    identity: WireVariant,
    gzip: ?WireVariant,
};

/// One file of the built bundle, ready to write: no per-request rendering, no
/// per-request allocation and no disk read.
pub const Asset = struct {
    body: []const u8,
    content_type: []const u8,
    cache_control: []const u8,
    status: std.http.Status = .ok,
    /// Precompressed form of `body`, computed once when the asset enters
    /// memory (bundle load or dynamic-cache put) so serving a gzipping
    /// client never pays compression cost per request. Null when the body
    /// is not worth compressing.
    gzipped: ?[]const u8 = null,
    /// Pre-built static response heads, filled once when the bundle loads.
    wire: ?*const StaticWire = null,
};

fn buildWireHead(
    allocator: std.mem.Allocator,
    asset: Asset,
    body_len: usize,
    gzipped: bool,
    secure: bool,
) ![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, 512);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("HTTP/1.1 {d} \r\n", .{@backingInt(asset.status)});
    try w.print("content-type: {s}\r\n", .{asset.content_type});
    try w.print("cache-control: {s}\r\n", .{asset.cache_control});
    try w.writeAll("x-content-type-options: nosniff\r\n");
    try w.print("content-security-policy: {s}\r\n", .{security_headers.content_security_policy});
    try w.print("x-frame-options: {s}\r\n", .{security_headers.frame_options});
    try w.print("referrer-policy: {s}\r\n", .{security_headers.referrer_policy});
    if (secure) try w.print("strict-transport-security: {s}\r\n", .{security_headers.hsts});
    if (gzipped) try w.writeAll("content-encoding: gzip\r\nvary: Accept-Encoding\r\n");
    try w.print("content-length: {d}\r\n", .{body_len});
    return out.toOwnedSlice();
}

fn buildWireVariant(allocator: std.mem.Allocator, asset: Asset, body: []const u8, gzipped: bool) !WireVariant {
    return .{
        .body = body,
        .plain_head = try buildWireHead(allocator, asset, body.len, gzipped, false),
        .secure_head = try buildWireHead(allocator, asset, body.len, gzipped, true),
    };
}

fn buildStaticWire(allocator: std.mem.Allocator, asset: Asset) !*const StaticWire {
    const wire = try allocator.create(StaticWire);
    const identity = try buildWireVariant(allocator, asset, asset.body, false);
    var gz: ?WireVariant = null;
    if (asset.gzipped) |compressed| {
        gz = try buildWireVariant(allocator, asset, compressed, true);
    }
    wire.* = .{
        .html = std.mem.startsWith(u8, asset.content_type, "text/html"),
        .identity = identity,
        .gzip = gz,
    };
    return wire;
}

pub const Bundle = std.StringHashMapUnmanaged(Asset);

/// Finished HTML for anonymous dynamic GETs, keyed by the full request target.
///
/// Norsa renders no server-side data: a page is a pure function of its source
/// files, the request target (`page.url`, `[slug]` outlets) and the signed-in
/// user read from the session cookie. `ns serve` runs against immutable
/// production sources, so an anonymous GET can be rendered once and reused for
/// the life of the process. Requests with a session cookie, POSTs and non-200
/// responses are deliberately never cached: they can carry user state, form
/// fields or a redirect. The browser still receives `no-store`; this cache is
/// strictly server-side.
const DynamicCache = struct {
    /// A cached document in both wire forms: the identity body every
    /// client can read, and its gzipped variant (computed once, on put)
    /// for clients that accept it. Null when not worth compressing.
    const Entry = struct {
        body: []const u8,
        gzipped: ?[]const u8,
    };

    mutex: std.Io.Mutex = .init,
    allocator: std.mem.Allocator,
    map: std.StringHashMapUnmanaged(Entry) = .empty,

    /// A cap keeps a long-running process with many distinct slugs bounded.
    /// Past it, new targets are simply rendered per request instead.
    const max_entries = 512;

    fn init(allocator: std.mem.Allocator) DynamicCache {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *DynamicCache, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*.body);
            if (entry.value_ptr.*.gzipped) |gz| self.allocator.free(gz);
        }
        self.map.deinit(self.allocator);
    }

    /// Returns an entry owned by the cache. Entries are only ever added, so
    /// the slices stay valid after the lock is released and can be written
    /// without holding up other requests.
    fn get(self: *DynamicCache, io: std.Io, target: []const u8) ?Entry {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.map.get(target);
    }

    /// Stores `body` (and its gzipped variant, computed once here) and
    /// returns the stored entry, or null when the cache is full, already
    /// holds the target, or allocation failed.
    fn put(self: *DynamicCache, io: std.Io, target: []const u8, body: []const u8) ?Entry {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.map.count() >= max_entries or self.map.contains(target)) return null;
        const allocator = self.allocator;
        const key = allocator.dupe(u8, target) catch return null;
        const value = allocator.dupe(u8, body) catch {
            allocator.free(key);
            return null;
        };
        const entry = Entry{
            .body = value,
            .gzipped = gzipVariantAlloc(allocator, value, "text/html; charset=utf-8"),
        };
        self.map.put(allocator, key, entry) catch {
            allocator.free(key);
            allocator.free(value);
            if (entry.gzipped) |gz| allocator.free(gz);
            return null;
        };
        return entry;
    }
};

pub const ServeOptions = struct {
    /// Directory holding the build to serve. Defaults to `dist/`; `--static`
    /// selects the self-contained `dist-static/` output.
    dist_dir: []const u8 = "dist",
    /// Render targets the build could not precompile (`[slug]`, `+protected`,
    /// form actions, `/_norsa/query`) from the project sources at request time.
    /// Static pages still come straight out of `dist/`.
    dynamic: bool = true,
    /// Largest request body accepted. A bigger one is answered with 413 before
    /// a byte of it is read.
    max_request_bytes: usize = 1024 * 1024,
    /// Deadline for one request on a connection, in seconds. A client that
    /// opens a socket and then stops talking, or that never finishes its
    /// request, is dropped instead of holding its thread forever. 0 disables
    /// the deadline.
    timeout_seconds: u32 = 30,
    /// Believe `x-forwarded-proto` when deciding whether a session cookie is
    /// `Secure`. Off by default: the header comes from the client, so only a
    /// deployment behind a TLS-terminating proxy may turn it on (the CLI reads
    /// `TRUST_PROXY_PROTO`).
    trust_proxy_proto: bool = false,
    /// Allow `POST /_norsa/query` without a session cookie. Off by default: the
    /// endpoint runs the project's SQL with the server's database identity, so
    /// only a project whose registered statements are safe for anyone (say,
    /// read-only data on a public page) should opt out with
    /// `QUERY_ALLOW_ANONYMOUS=1`.
    allow_anonymous_queries: bool = false,
    /// Serve the bundle from a base URL like `/norsa`, matching a static
    /// build made with `ns build --static --base /norsa` (recorded in
    /// `dist-static/.norsa-base`). `/` (default) serves at the root.
    base: []const u8 = "/",
};

/// `ns serve`: load `dist/` into memory once and answer static requests from
/// it. Only a target with no built file (a dynamic route, a form action, the
/// `query()` endpoint) touches the project sources.
///
/// `host` is the address to bind: a literal IP such as `127.0.0.1`,
/// `0.0.0.0` or `::`. The CLI resolves it from `--host`, `HOST` in the
/// environment, or `HOST` in `.env`.
pub fn serve(io: std.Io, allocator: std.mem.Allocator, host: []const u8, port: u16, options: ServeOptions) !void {
    const cwd = std.Io.Dir.cwd();
    var dist = cwd.openDir(io, options.dist_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return error.NoDistBundle,
        else => return err,
    };
    defer dist.close(io);

    // The build's class/id map, when present, lets dynamic routes render the
    // same mangled names as the prebuilt documents and stylesheet.
    var class_map: ?mangle.Mapping = null;
    defer if (class_map) |*map| map.deinit();
    {
        const map_path = try std.fmt.allocPrint(allocator, "{s}/_norsa-mangle.json", .{options.dist_dir});
        defer allocator.free(map_path);
        if (cwd.readFileAlloc(io, map_path, allocator, .limited(16 * 1024 * 1024))) |map_text| {
            defer allocator.free(map_text);
            if (mangle.Mapping.loadJson(allocator, map_text)) |loaded| {
                class_map = loaded;
            } else |err| {
                std.debug.print("ignoring invalid class map: {}\n", .{err});
            }
        } else |_| {}
    }

    // The bundle lives for the whole process: its arena is never reset, which
    // is what makes every response a plain write of bytes loaded at startup.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const bundle_allocator = arena_state.allocator();

    var bundle: Bundle = .empty;
    var walker = try dist.walk(bundle_allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        // The base marker and class map are build metadata for `ns serve`,
        // not something a visitor downloads.
        if (std.mem.eql(u8, entry.path, ".norsa-base") or std.mem.eql(u8, entry.path, "_norsa-mangle.json")) continue;

        const asset_body = try dist.readFileAlloc(io, entry.path, bundle_allocator, .limited(64 * 1024 * 1024));
        const asset_type = contentType(entry.path);
        var asset = Asset{
            .body = asset_body,
            // A document with no markup is plain text, even when the build
            // stored it under the usual route file name `index.html`.
            .content_type = if (std.mem.eql(u8, asset_type, "text/html; charset=utf-8") and
                std.mem.indexOfScalar(u8, asset_body, '<') == null)
                "text/plain; charset=utf-8"
            else
                asset_type,
            .cache_control = if (isHtml(entry.path))
                "no-cache"
            else if (std.mem.startsWith(u8, entry.basename, "_norsa.") and std.mem.endsWith(u8, entry.basename, ".js"))
                // Content-hashed runtime asset: its name changes iff its
                // contents do, so it can be cached forever.
                "public, max-age=31536000, immutable"
            else
                "public, max-age=86400",
            .status = if (std.mem.eql(u8, entry.path, "404.html")) .not_found else .ok,
        };
        // Bundle bytes are immutable for the process's life, so the gzipped
        // variant is computed once here (arena-owned) instead of per request.
        asset.gzipped = gzipVariantAlloc(bundle_allocator, asset.body, asset.content_type);
        asset.wire = try buildStaticWire(bundle_allocator, asset);
        // The base restates `/path` as `<base>/path`, matching how a static
        // build rewrote its documents. The bare form is kept too, so the
        // preview also answers at the root and `ns serve` keeps working for
        // server bundles either way.
        const url = try std.fmt.allocPrint(bundle_allocator, "/{s}", .{entry.path});
        if (!baseIsRoot(options.base)) {
            try bundle.put(bundle_allocator, try std.fmt.allocPrint(bundle_allocator, "{s}{s}", .{ options.base, url }), asset);
        }
        try bundle.put(bundle_allocator, url, asset);

        // `/about/index.html` also answers `/about` and `/about/`, so the
        // lookup below stays a single hash map read.
        if (std.mem.eql(u8, entry.basename, "index.html")) {
            const directory = std.fs.path.dirname(entry.path) orelse "";
            if (directory.len == 0) {
                try bundle.put(bundle_allocator, "/", asset);
                if (!baseIsRoot(options.base)) {
                    try bundle.put(bundle_allocator, options.base, asset);
                    try bundle.put(bundle_allocator, try std.fmt.allocPrint(bundle_allocator, "{s}/", .{options.base}), asset);
                }
            } else {
                const bare = try std.fmt.allocPrint(bundle_allocator, "/{s}", .{directory});
                try bundle.put(bundle_allocator, bare, asset);
                try bundle.put(bundle_allocator, try std.fmt.allocPrint(bundle_allocator, "{s}/", .{bare}), asset);
                if (!baseIsRoot(options.base)) {
                    try bundle.put(bundle_allocator, try std.fmt.allocPrint(bundle_allocator, "{s}{s}", .{ options.base, bare }), asset);
                    try bundle.put(bundle_allocator, try std.fmt.allocPrint(bundle_allocator, "{s}{s}/", .{ options.base, bare }), asset);
                }
            }
        }
    }

    // The statements the browser's `query()` may run are the ones written in
    // the project sources; the endpoint refuses anything else.
    db.loadProjectStatements(io, allocator) catch |err| {
        std.debug.print("\x1b[31mquery allowlist: {}\x1b[0m\n", .{err});
    };

    const not_found: Asset = bundle.get("/404.html") orelse blk: {
        var fallback = Asset{
            .body = "<!DOCTYPE html><title>Not Found</title><h1>404</h1>",
            .content_type = "text/html; charset=utf-8",
            .cache_control = "no-cache",
            .status = .not_found,
        };
        fallback.gzipped = gzipVariantAlloc(bundle_allocator, fallback.body, fallback.content_type);
        fallback.wire = try buildStaticWire(bundle_allocator, fallback);
        break :blk fallback;
    };

    var dynamic_cache = DynamicCache.init(allocator);
    defer dynamic_cache.deinit(io);

    const context = ServeContext{
        .io = io,
        .allocator = allocator,
        .bundle = &bundle,
        .not_found = not_found,
        .cache = &dynamic_cache,
        .dynamic = options.dynamic,
        .mangle_map = if (class_map) |*map| @as(*const mangle.Mapping, map) else null,
        .max_request_bytes = options.max_request_bytes,
        .timeout_seconds = options.timeout_seconds,
        .timeout_watcher = null,
        .trust_proxy_proto = options.trust_proxy_proto,
        .allow_anonymous_queries = options.allow_anonymous_queries,
    };

    const address = std.Io.net.IpAddress.parse(host, port) catch |err| {
        std.debug.print(
            "\x1b[31mInvalid HOST value '{s}': {}. Use a literal IP address such as 127.0.0.1, 0.0.0.0 or ::.\x1b[0m\n",
            .{ host, err },
        );
        return err;
    };
    // Refuse to share the port with a server that is already running. The
    // listen below uses reuse_address, which also sets SO_REUSEPORT: without
    // this check a second process would bind successfully and the kernel
    // would silently split traffic between the two. (The dev server has
    // checked this way since port_owner existed; production now does too.)
    if (port_owner.find(io, allocator, port) catch null) |conflict| {
        conflict.deinit();
        return error.AddressInUse;
    }
    // A fresh process starts accepting; a previous `serve` in this one would
    // otherwise leave the stop flag set.
    stop_requested.store(false, .release);
    in_flight.store(0, .release);
    listener_handle.store(0, .release);
    installSignalHandlers();

    // An IPv6 literal needs brackets in a URL, so the address stays usable
    // when copied out of the terminal.
    // A base build serves under its sub-path, so the printed address is
    // the one a browser can be pointed at.
    const url_suffix = if (baseIsRoot(options.base)) "" else options.base;
    if (std.mem.indexOfScalar(u8, host, ':') != null) {
        std.debug.print(
            "\x1b[32mProduction\x1b[0m: serving {s}/ at http://[{s}]:{d}{s}/ (Ctrl+C to stop)\n",
            .{ options.dist_dir, host, port, url_suffix },
        );
    } else {
        std.debug.print(
            "\x1b[32mProduction\x1b[0m: serving {s}/ at http://{s}:{d}{s}/ (Ctrl+C to stop)\n",
            .{ options.dist_dir, host, port, url_suffix },
        );
    }

    // Pending schema migrations apply before the first request (a missing
    // migrations/ folder is a no-op); failures are loud but not fatal,
    // matching how the auth schema is ensured by the callers.
    if (options.dynamic and db.configured) {
        if (migrate.applyAll(io, allocator)) |report| {
            _ = report;
        } else |err| std.debug.print("\x1b[31mmigrations: {}\x1b[0m\n", .{err});
    }

    // Serve connections on the vendored httpz event loop. One event-loop
    // worker accepts and parses requests, and a small handler pool runs them;
    // static assets are written straight from pre-built wire blocks.
    var config: httpz.Config = .{};
    config.address = .{ .ip = address };
    // More event-loop workers parse requests in parallel; the handler pool
    // below runs the work itself.
    config.workers.count = @intCast(std.math.clamp(std.Thread.getCpuCount() catch 4, 1, 4));
    const worker_count = worker_pool_mod.defaultWorkerCount();
    // Handlers mostly block on socket writes, so more threads than cores
    // raises throughput; 32 is the tested floor on a small machine.
    config.thread_pool.count = @intCast(@min(@max(worker_count, 32), 1024));
    config.thread_pool.buffer_size = 8192;
    config.request.buffer_size = 8192;
    config.request.max_header_count = 64;
    config.request.max_query_count = 32;
    config.request.max_body_size = options.max_request_bytes;
    // Leave declared oversized bodies unread: the handler answers them with
    // the same 413 response and security headers as before, without buffering.
    config.request.lazy_read_size = options.max_request_bytes + 1;
    config.response.max_header_count = 32;
    config.timeout.request = if (options.timeout_seconds > 0) options.timeout_seconds else null;
    config.timeout.keepalive = if (options.timeout_seconds > 0) options.timeout_seconds else null;
    config.websocket.small_buffer_size = 8192;

    var server = try httpz.Server(*ServeContext).init(io, allocator, config, @constCast(&context));
    defer server.deinit();
    const server_thread = server.listenInNewThread() catch |err| {
        if (port_owner.find(io, allocator, port) catch null) |conflict| {
            conflict.deinit();
            return error.AddressInUse;
        }
        return err;
    };
    while (!stop_requested.load(.acquire)) {
        std.Io.sleep(io, .{ .nanoseconds = 20 * std.time.ns_per_ms }, .awake) catch break;
    }
    server.stop();
    server_thread.join();
    drain(io);
}

/// Everything one connection needs, shared by its thread.
const ServeContext = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    bundle: *const Bundle,
    not_found: Asset,
    cache: *DynamicCache,
    dynamic: bool,
    mangle_map: ?*const mangle.Mapping = null,
    max_request_bytes: usize,
    timeout_seconds: u32,
    timeout_watcher: ?*TimeoutWatcher,
    trust_proxy_proto: bool,
    allow_anonymous_queries: bool,

    pub const WebsocketHandler = ws.HttpzHandler;

    pub fn handle(self: *ServeContext, req: *httpz.Request, res: *httpz.Response) void {
        handleHttpzRequest(self, req, res);
    }
};

fn handleHttpzRequest(context: *ServeContext, req: *httpz.Request, res: *httpz.Response) void {
    const target = req.url.raw;
    if (ws.isWsTarget(target)) {
        handleHttpzWebSocket(context, req, res);
        return;
    }
    _ = in_flight.fetchAdd(1, .acq_rel);
    defer _ = in_flight.fetchSub(1, .acq_rel);

    if (req.body_len > context.max_request_bytes) {
        respondHttpzTooLarge(context, req, res);
        return;
    }
    if (serveStaticWire(context, req, res)) return;
    bridgeHttpzRequest(context, req, res) catch |err| {
        std.debug.print("\x1b[31mconnection error: {}\x1b[0m\n", .{err});
        if (!res.written) {
            res.setStatus(.internal_server_error);
            res.body = "Internal Server Error\n";
            res.header("content-type", "text/plain; charset=utf-8");
            res.header("cache-control", "no-store");
            res.header("content-security-policy", security_headers.content_security_policy);
            res.header("x-frame-options", security_headers.frame_options);
            res.header("referrer-policy", security_headers.referrer_policy);
        }
    };
}

fn gzipAcceptedIn(value: ?[]const u8) bool {
    const header = value orelse return false;
    var i: usize = 0;
    while (i + 4 <= header.len) : (i += 1) {
        if (std.ascii.toLower(header[i]) == 'g' and
            std.ascii.toLower(header[i + 1]) == 'z' and
            std.ascii.toLower(header[i + 2]) == 'i' and
            std.ascii.toLower(header[i + 3]) == 'p')
        {
            return true;
        }
    }
    return false;
}

fn requestIsSecure(context: *const ServeContext, req: *const httpz.Request) bool {
    if (!context.trust_proxy_proto) return false;
    const proto = req.header("x-forwarded-proto") orelse return false;
    return auth.protoHeaderIsHttps(proto);
}

fn serveStaticWire(context: *const ServeContext, req: *httpz.Request, res: *httpz.Response) bool {
    if (telemetry.isEnabled() or telemetry.logsJson()) return false;
    const mw = middleware.active();
    if (mw.maintenance or mw.redirect_host != null) return false;
    if (req.method != .GET and req.method != .HEAD) return false;
    const target = req.url.raw;
    if (std.mem.indexOfScalar(u8, target, '?') != null) return false;
    if (req.body_len != 0 or req.unread_body != 0) return false;
    if (api.isApiPath(target)) return false;
    const asset = context.bundle.get(target) orelse return false;
    const wire = asset.wire orelse return false;

    const use_gzip = wire.gzip != null and gzipAcceptedIn(req.header("accept-encoding"));
    const variant = if (use_gzip) wire.gzip.? else wire.identity;
    const secure = requestIsSecure(context, req);
    const head = if (secure) variant.secure_head else variant.plain_head;

    var vecs: [4]posix.iovec_const = undefined;
    var n: usize = 0;
    vecs[n] = .{ .base = head.ptr, .len = head.len };
    n += 1;

    var cookie_line_buf: [256]u8 = undefined;
    if (wire.html) {
        var cookie_check: [128]u8 = undefined;
        if (auth.readCookieHeader(req.header("cookie"), auth.csrf_cookie_name, &cookie_check) == null) {
            var token: [32]u8 = undefined;
            auth.generateCsrfTokenBuf(context.io, &token);
            var cookie: [160]u8 = undefined;
            const cookie_len = auth.formatCsrfCookie(&cookie, &token, secure);
            if (cookie_len > 0) {
                const line = std.fmt.bufPrint(&cookie_line_buf, "set-cookie: {s}\r\n", .{cookie[0..cookie_len]}) catch "";
                if (line.len > 0) {
                    vecs[n] = .{ .base = line.ptr, .len = line.len };
                    n += 1;
                }
            }
        }
    }

    const blank = "\r\n";
    vecs[n] = .{ .base = blank.ptr, .len = blank.len };
    n += 1;
    if (req.method != .HEAD and variant.body.len > 0) {
        vecs[n] = .{ .base = variant.body.ptr, .len = variant.body.len };
        n += 1;
    }
    res.conn.writeAllIOVec(vecs[0..n]) catch {};
    res.written = true;
    return true;
}

fn respondHttpzTooLarge(context: *const ServeContext, req: *httpz.Request, res: *httpz.Response) void {
    res.setStatus(.payload_too_large);
    res.body = "Request body too large\n";
    res.header("content-type", "text/plain; charset=utf-8");
    res.header("cache-control", "no-store");
    res.header("content-security-policy", security_headers.content_security_policy);
    res.header("x-frame-options", security_headers.frame_options);
    res.header("referrer-policy", security_headers.referrer_policy);
    if (requestIsSecure(context, req)) res.header("strict-transport-security", security_headers.hsts);
    res.keepalive = false;
    req.conn.handover = .close;
}

fn originAllowedHttpz(req: *const httpz.Request, trust_proxy_proto: bool) bool {
    const origin = req.header("origin");
    if (trust_proxy_proto) {
        if (req.header("x-forwarded-host")) |raw| {
            const first = std.mem.trim(u8, std.mem.sliceTo(raw, ','), " \t");
            if (first.len > 0 and auth.originMatches(origin, first)) return true;
        }
    }
    return auth.originMatches(origin, req.header("host"));
}

fn respondHttpzWsStatus(res: *httpz.Response, status: std.http.Status, body: []const u8) void {
    res.setStatus(status);
    res.body = body;
    res.header("content-type", "text/plain; charset=utf-8");
    res.header("cache-control", "no-store");
}

fn handleHttpzWebSocket(context: *ServeContext, req: *httpz.Request, res: *httpz.Response) void {
    const target = req.url.raw;
    const upgrade = req.header("upgrade");
    if (upgrade == null) {
        respondHttpzWsStatus(res, .upgrade_required, "Upgrade Required\n");
        return;
    }
    if (!std.ascii.eqlIgnoreCase(upgrade.?, "websocket")) {
        respondHttpzWsStatus(res, .bad_request, "Unsupported upgrade\n");
        return;
    }
    const version = req.header("sec-websocket-version");
    const connection = req.header("connection");
    const key = req.header("sec-websocket-key");
    if (version == null or !std.ascii.eqlIgnoreCase(version.?, "13") or
        connection == null or std.ascii.findIgnoreCase(connection.?, "upgrade") == null or
        key == null)
    {
        respondHttpzWsStatus(res, .bad_request, "Bad WebSocket handshake\n");
        return;
    }
    if (!originAllowedHttpz(req, context.trust_proxy_proto)) {
        respondHttpzWsStatus(res, .forbidden, "Forbidden\n");
        return;
    }
    const upgraded = httpz.upgradeWebsocket(
        ServeContext.WebsocketHandler,
        req,
        res,
        ws.HttpzHandler.Init{ .io = context.io, .room = ws.roomFromTarget(target) },
    ) catch false;
    if (!upgraded) respondHttpzWsStatus(res, .bad_request, "Bad WebSocket handshake\n");
}

fn bridgeHttpzRequest(context: *const ServeContext, req: *httpz.Request, res: *httpz.Response) !void {
    const allocator = context.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);

    const method_name: []const u8 = switch (req.method) {
        .GET => "GET",
        .HEAD => "HEAD",
        .POST => "POST",
        .PUT => "PUT",
        .PATCH => "PATCH",
        .DELETE => "DELETE",
        .OPTIONS => "OPTIONS",
        .CONNECT => "CONNECT",
        .OTHER => req.method_string,
    };
    try raw.appendSlice(allocator, method_name);
    try raw.append(allocator, ' ');
    try raw.appendSlice(allocator, req.url.raw);
    try raw.append(allocator, ' ');
    try raw.appendSlice(allocator, if (req.protocol == .HTTP11) "HTTP/1.1\r\n" else "HTTP/1.0\r\n");

    var it = req.headers.iterator();
    while (it.next()) |kv| {
        const name = kv.key;
        const value = kv.value;
        if (std.ascii.eqlIgnoreCase(name, "content-length") or
            std.ascii.eqlIgnoreCase(name, "transfer-encoding") or
            std.ascii.eqlIgnoreCase(name, "expect") or
            std.ascii.eqlIgnoreCase(name, "connection")) continue;
        try raw.appendSlice(allocator, name);
        try raw.appendSlice(allocator, ": ");
        try raw.appendSlice(allocator, value);
        try raw.appendSlice(allocator, "\r\n");
    }
    const body = req.body() orelse "";
    if (body.len > 0) {
        var len_buf: [32]u8 = undefined;
        const len_text = try std.fmt.bufPrint(&len_buf, "content-length: {d}\r\n", .{body.len});
        try raw.appendSlice(allocator, len_text);
    }
    try raw.appendSlice(allocator, "\r\n");
    if (body.len > 0) try raw.appendSlice(allocator, body);

    var reader = std.Io.Reader.fixed(raw.items);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var srv = std.http.Server.init(&reader, &out.writer);
    var std_req = try srv.receiveHead();
    try serveOneRequest(context, &std_req);

    const captured = out.written();
    const sep = std.mem.indexOf(u8, captured, "\r\n\r\n") orelse return error.InvalidServerResponse;
    const head_bytes = captured[0..sep];
    const captured_body = captured[sep + 4 ..];
    const line_end = std.mem.indexOf(u8, head_bytes, "\r\n") orelse head_bytes.len;
    const first_line = head_bytes[0..line_end];
    const status_text = blk: {
        const space = std.mem.indexOfScalar(u8, first_line, ' ') orelse return error.InvalidServerResponse;
        const rest = first_line[space + 1 ..];
        const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        break :blk rest[0..end];
    };
    res.status = try std.fmt.parseInt(u16, status_text, 10);

    var captured_content_length: ?[]const u8 = null;
    var close_connection = false;
    var pos = if (line_end < head_bytes.len) line_end + 2 else head_bytes.len;
    while (pos < head_bytes.len) {
        const end = std.mem.indexOfPos(u8, head_bytes, pos, "\r\n") orelse head_bytes.len;
        const line = head_bytes[pos..end];
        if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
            const name = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                captured_content_length = value;
            } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
                // Body is sent with Content-Length by httpz.
            } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
                if (std.ascii.findIgnoreCase(value, "close") != null) close_connection = true;
            } else {
                res.header(name, value);
            }
        }
        pos = if (end < head_bytes.len) end + 2 else head_bytes.len;
    }
    if (req.method == .HEAD) {
        if (captured_content_length) |value| res.header("Content-Length", value);
    }
    if (captured_body.len > 0) res.body = captured_body;
    if (close_connection) {
        res.keepalive = false;
        req.conn.handover = .close;
    }
    try res.write();
}

/// Ends connections whose client goes quiet or that take longer than the
/// configured deadline to finish a request.
///
/// The obvious `SO_RCVTIMEO` socket option cannot be used: this Zig version
/// treats the `EAGAIN` such a timeout produces as a programming error and
/// panics the whole process. One background thread checks all connections a
/// few times per second and shuts down any socket past its deadline, which
/// unblocks the request thread's pending read with end-of-stream. Only the
/// request thread closes the descriptor, and only after removing the guard
/// from the list, so a recycled descriptor can never be shut down by mistake.
///
/// The thread is process-lifetime (like the worker pool): it is never joined
/// or freed, because the process exits right after `serve` returns.
const TimeoutWatcher = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    guards: std.ArrayList(*ConnectionGuard) = .empty,

    fn start(io: std.Io) !*TimeoutWatcher {
        const self = try std.heap.page_allocator.create(TimeoutWatcher);
        self.* = .{ .io = io };
        const thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            std.heap.page_allocator.destroy(self);
            return err;
        };
        thread.detach();
        return self;
    }

    fn add(self: *TimeoutWatcher, guard: *ConnectionGuard) void {
        self.mutex.lockUncancelable(self.io);
        self.guards.append(std.heap.page_allocator, guard) catch {};
        self.mutex.unlock(self.io);
    }

    fn remove(self: *TimeoutWatcher, guard: *ConnectionGuard) void {
        self.mutex.lockUncancelable(self.io);
        if (std.mem.indexOfScalar(*ConnectionGuard, self.guards.items, guard)) |index| {
            _ = self.guards.swapRemove(index);
        }
        self.mutex.unlock(self.io);
    }

    fn run(self: *TimeoutWatcher) void {
        while (true) {
            std.Io.sleep(self.io, .{ .nanoseconds = 250 * std.time.ns_per_ms }, .awake) catch return;
            const now: i64 = @intCast(std.Io.Clock.awake.now(self.io).nanoseconds);
            self.mutex.lockUncancelable(self.io);
            for (self.guards.items) |guard| {
                // A completed request only raises a flag: the watcher takes
                // the clock reading, so the hot path pays no syscall per request.
                if (guard.active.swap(false, .acq_rel)) {
                    guard.last_activity_ns.store(now, .release);
                    continue;
                }
                if (guard.expired.load(.acquire)) continue;
                const timeout_ns: i64 = @as(i64, guard.timeout_seconds) * std.time.ns_per_s;
                if (now - guard.last_activity_ns.load(.acquire) >= timeout_ns) {
                    guard.expired.store(true, .release);
                    guard.stream.shutdown(self.io, .both) catch {};
                }
            }
            self.mutex.unlock(self.io);
        }
    }
};

/// Per-connection deadline state, registered with the shared watcher.
const ConnectionGuard = struct {
    watcher: ?*TimeoutWatcher = null,
    stream: std.Io.net.Stream = undefined,
    timeout_seconds: u32 = 0,
    last_activity_ns: std.atomic.Value(i64) = .init(0),
    active: std.atomic.Value(bool) = .init(false),
    expired: std.atomic.Value(bool) = .init(false),

    fn start(self: *ConnectionGuard, io: std.Io, watcher: ?*TimeoutWatcher, stream: std.Io.net.Stream, seconds: u32) void {
        self.* = .{ .watcher = watcher, .stream = stream, .timeout_seconds = seconds };
        if (seconds == 0 or watcher == null) return;
        self.last_activity_ns.store(@intCast(std.Io.Clock.awake.now(io).nanoseconds), .release);
        watcher.?.add(self);
    }

    /// Marks that a request finished. The watcher resets the deadline at its
    /// next tick (at most 250 ms later).
    fn requestDone(self: *ConnectionGuard) void {
        if (self.watcher == null or self.timeout_seconds == 0) return;
        self.active.store(true, .release);
    }

    /// Stops watching the connection. Runs before the socket is closed.
    fn stop(self: *ConnectionGuard) void {
        if (self.watcher) |watcher| watcher.remove(self);
        self.watcher = null;
    }
};

/// One accepted connection's state, heap-held so any worker thread can
/// serve its next request: workers take one request at a time (see
/// worker_pool.zig), so the socket buffers and HTTP server state travel
/// with the job across threads. Buffers are fields (not stack) because
/// the HTTP server borrows them between requests.
const ConnJob = struct {
    stream: std.Io.net.Stream,
    reader_buf: [8192]u8 = undefined,
    writer_buf: [64 * 1024]u8 = undefined,
    reader_impl: std.Io.net.Stream.Reader = undefined,
    writer_impl: std.Io.net.Stream.Writer = undefined,
    http_server: std.http.Server = undefined,
    guard: ConnectionGuard = undefined,
    started: bool = false,
};

fn connJobFinish(context: *const ServeContext, job: *ConnJob) void {
    job.guard.stop();
    job.stream.close(context.io);
    std.heap.page_allocator.destroy(job);
}

fn connJobFail(context: *const ServeContext, job: *ConnJob, err: anyerror) worker_pool_mod.Step {
    // The client went away, or the deadline guard shut the socket down
    // under a stalled request: closing the connection is the whole
    // handling for that, so it is not reported as a server fault.
    // Ordinary client disconnects are not server faults.
    if (err != error.EndOfStream and err != error.ReadFailed) {
        std.debug.print("\x1b[31mconnection error: {}\x1b[0m\n", .{err});
    }
    connJobFinish(context, job);
    return .done;
}

/// Serves one request from `job`'s connection. `.again` means keep-alive:
/// the pool requeues the job for its next request (possibly on another
/// worker); `.done` means the job is finished, closed, and freed here.
fn serveConnStep(context: *ServeContext, job: *ConnJob) worker_pool_mod.Step {
    const io = context.io;
    if (!job.started) {
        job.started = true;
        // The deadline covers every wait in this connection, from the
        // first request head to the last response.
        job.guard.start(io, context.timeout_watcher, job.stream, context.timeout_seconds);
        // The writer holds a whole minified page plus its headers, so a
        // response leaves in one write instead of a syscall per 4 KiB.
        job.reader_impl = job.stream.reader(io, &job.reader_buf);
        job.writer_impl = job.stream.writer(io, &job.writer_buf);
        job.http_server = std.http.Server.init(&job.reader_impl.interface, &job.writer_impl.interface);
    }

    var request = job.http_server.receiveHead() catch |err| {
        if (err == error.HttpConnectionClosing) {
            connJobFinish(context, job);
            return .done;
        }
        return connJobFail(context, job, err);
    };
    const persistent = request.head.keep_alive;

    // A WebSocket room request never comes back: the upgrade turns this
    // thread into the socket's reader for the connection's whole life.
    // The deadline guard would shut an idle socket down at the timeout,
    // so it stops here (the finish below stops it again, a no-op).
    // Upgraded connections stay out of `in_flight` so they cannot hold a
    // graceful shutdown open.
    if (ws.isWsTarget(request.head.target)) {
        job.guard.stop();
        _ = ws.handleWebSocket(io, &request, .{ .trust_proxy_proto = context.trust_proxy_proto }) catch |err| {
            return connJobFail(context, job, err);
        };
        connJobFinish(context, job);
        return .done;
    }

    // Counted only around the request itself, so a signal lets the process
    // leave as soon as the response in progress is written. Idle keep-alive
    // connections are not work and do not hold shutdown open.
    {
        _ = in_flight.fetchAdd(1, .acq_rel);
        defer _ = in_flight.fetchSub(1, .acq_rel);
        serveOneRequest(context, &request) catch |err| return connJobFail(context, job, err);
    }

    if (!persistent or job.http_server.reader.state != .ready) {
        connJobFinish(context, job);
        return .done;
    }
    job.guard.requestDone();
    return .again;
}

/// Answers one request whose head has been read. Kept separate so the caller
/// counts it as in flight for exactly as long as its response is being written.
fn serveOneRequest(context: *const ServeContext, request: *std.http.Server.Request) !void {
    // An oversized body is refused before it is read. The connection is
    // then closed: the unread bytes would otherwise be parsed as the next
    // request on it.
    if (request.head.content_length) |declared| {
        if (declared > @as(u64, context.max_request_bytes)) {
            const secure = auth.isSecureRequest(request, .{ .trust_proxy_proto = context.trust_proxy_proto });
            try respondTooLarge(context.allocator, request, secure);
            return;
        }
    }

    // Request metrics: /metrics answers here when enabled, and every
    // request's latency is recorded for the histogram. The whole block is
    // skipped when neither metrics nor JSON access logs are on, so the hot
    // static path pays no clock reads or header scans.
    const metrics_on = telemetry.isEnabled();
    const json_logs = telemetry.logsJson();
    if (metrics_on or json_logs) {
        const started = std.Io.Clock.awake.now(context.io);
        const method = request.head.method;
        const target = request.head.target;
        defer {
            const elapsed_ns: u64 = blk: {
                const delta = std.Io.Clock.awake.now(context.io).nanoseconds - started.nanoseconds;
                break :blk @intCast(@max(delta, 0));
            };
            telemetry.recordRequest(elapsed_ns, false);
            telemetry.logRequest(@tagName(method), target, elapsed_ns, false);
        }
        if (metrics_on) {
            const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
            if (std.mem.eql(u8, target[0..path_end], "/metrics")) {
                if (try telemetry.respondMetrics(context.io, context.allocator, request, target, auth.headerValue(request, "authorization") orelse "")) return;
            }
        }
    }

    // Native middleware (maintenance, canonical host) may answer instead.
    // Skip the Host header scan entirely when no middleware is configured.
    const mw = middleware.active();
    if (mw.maintenance or mw.redirect_host != null) {
        const host = auth.headerValue(request, "host") orelse "";
        if (try middleware.check(context.allocator, request.head.target, host)) |blocked| {
            defer if (blocked.location) |location| context.allocator.free(location);
            var headers: [1]std.http.Header = undefined;
            var count: usize = 0;
            if (blocked.location) |location| {
                headers[0] = .{ .name = "location", .value = location };
                count = 1;
            }
            try request.respond(blocked.body, .{ .status = blocked.status, .extra_headers = headers[0..count] });
            return;
        }
    }

    // JSON API routes (`src/api/**`) are answered from sources at request
    // time; they never match a built file and are absent from static
    // builds, like other dynamic routes.
    if (api.isApiPath(std.mem.sliceTo(request.head.target, '?'))) {
        _ = try api.handle(context.io, context.allocator, request, context.max_request_bytes, context.trust_proxy_proto);
        return;
    }

    // A POST never matches a built file: form actions and the `query()`
    // endpoint carry their intent in the query string or the body.
    // A GET whose target carries a query string is also rendered dynamically,
    // so `page.url`/`page.query` reflect the request instead of the
    // query-less document baked at build time.
    const has_query = std.mem.indexOfScalar(u8, request.head.target, '?') != null;
    const built: ?Asset = if (request.head.method == .POST) null else if (context.dynamic and has_query) null else assetFor(context.bundle, request.head.target);

    if (built) |asset| {
        try respondAsset(context, request, asset);
    } else if (context.dynamic) {
        // Read the cookie before anything iterates the body: header iteration
        // is only valid while the head is the reader's current state. Static
        // answers skip the scan entirely.
        var token_buf: [128]u8 = undefined;
        const auth_token = auth.readCookie(request, auth.cookie_name, &token_buf);

        // A cached anonymous GET is a finished document: answer before the
        // `public/` fallback even looks for a file on disk.
        if (request.head.method == .GET and auth_token == null) {
            if (context.cache.get(context.io, request.head.target)) |cached| {
                try respondAsset(context, request, .{
                    .body = cached.body,
                    .gzipped = cached.gzipped,
                    .content_type = "text/html; charset=utf-8",
                    .cache_control = "no-store",
                });
                return;
            }
        }
        // A dynamic page can link a `public/` file no built page mentions,
        // so the build could not copy it; serve it from the source folder.
        if (!try respondPublicFile(context, request)) try respondDynamic(context, request, auth_token);
    } else {
        try respondAsset(context, request, context.not_found);
    }
}

/// `POST /_norsa/mail`: the browser side of `mail(...)`. The body is
/// `{"args": [...]}`; the server only sends calls written in the project.
fn respondMailRequest(io: std.Io, allocator: std.mem.Allocator, request: *std.http.Server.Request, body: []const u8, secure: bool) !void {
    const bad_request = struct {
        fn respond(a: std.mem.Allocator, req: *std.http.Server.Request, sec: bool) !void {
            try security_headers.respond(a, req, .bad_request, "{\"ok\":false,\"error\":\"expected {\\\"args\\\": [strings]}\"}", &.{
                .{ .name = "content-type", .value = "application/json; charset=utf-8" },
            }, sec);
        }
    }.respond;

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return bad_request(allocator, request, secure);
    defer parsed.deinit();
    const args_value = switch (parsed.value) {
        .object => |object| object.get("args") orelse return bad_request(allocator, request, secure),
        else => return bad_request(allocator, request, secure),
    };
    var args: std.ArrayListUnmanaged([]const u8) = .empty;
    defer args.deinit(allocator);
    switch (args_value) {
        .array => |items| for (items.items) |item| switch (item) {
            .string => |text| try args.append(allocator, text),
            else => return bad_request(allocator, request, secure),
        },
        else => return bad_request(allocator, request, secure),
    }

    mail.dispatch(io, allocator, args.items) catch |err| {
        const status: std.http.Status = switch (err) {
            error.MailNotConfigured => .service_unavailable,
            error.MailNotAllowed, error.NoRecipients => .forbidden,
            else => .bad_gateway,
        };
        std.debug.print("mail: {}\n", .{err});
        try security_headers.respond(allocator, request, status, "{\"ok\":false,\"error\":\"mail not sent\"}", &.{
            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
        }, secure);
        return;
    };
    try security_headers.respond(allocator, request, .ok, "{\"ok\":true}", &.{
        .{ .name = "content-type", .value = "application/json; charset=utf-8" },
    }, secure);
}

fn respondTooLarge(allocator: std.mem.Allocator, request: *std.http.Server.Request, secure: bool) !void {
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(allocator);
    try headers.append(allocator, .{ .name = "content-type", .value = "text/plain; charset=utf-8" });
    try headers.append(allocator, .{ .name = "cache-control", .value = "no-store" });
    try security_headers.append(allocator, &headers, secure);
    try request.respond("Request body too large\n", .{
        .status = .payload_too_large,
        .keep_alive = false,
        .extra_headers = headers.items,
    });
}

/// Bodies smaller than this are sent as-is: gzip framing costs more than it
/// saves below it.
const gzip_min_bytes: usize = 1024;

/// Whether `content_type` is worth compressing: text formats shrink well;
/// already-compressed media (images, archives) does not.
fn compressibleContentType(content_type: []const u8) bool {
    if (std.mem.startsWith(u8, content_type, "text/")) return true;
    if (std.mem.indexOf(u8, content_type, "javascript") != null) return true;
    if (std.mem.indexOf(u8, content_type, "json") != null) return true;
    if (std.mem.indexOf(u8, content_type, "svg") != null) return true;
    if (std.mem.indexOf(u8, content_type, "xml") != null) return true;
    return false;
}

fn acceptsGzip(request: *const std.http.Server.Request) bool {
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "accept-encoding")) continue;
        var i: usize = 0;
        while (i + 4 <= header.value.len) : (i += 1) {
            if (std.ascii.toLower(header.value[i]) == 'g' and
                std.ascii.toLower(header.value[i + 1]) == 'z' and
                std.ascii.toLower(header.value[i + 2]) == 'i' and
                std.ascii.toLower(header.value[i + 3]) == 'p')
            {
                return true;
            }
        }
        return false;
    }
    return false;
}

fn gzipAlloc(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    // Seeded capacity matters: Compress.init asserts the output buffer is
    // longer than its 10-byte gzip header, and a fresh Allocating starts
    // with an empty one.
    var allocating: std.Io.Writer.Allocating = try .initCapacity(allocator, 8192);
    errdefer allocating.deinit();
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    var compressor = try std.compress.flate.Compress.init(&allocating.writer, window, .gzip, .default);
    try compressor.writer.writeAll(data);
    try compressor.finish();
    return allocating.toOwnedSlice();
}

/// The bytes to actually send for `body`: gzipped when the client accepts
/// it, the type compresses, and the body is large enough to be worth it;
/// otherwise the body itself. The result is owned (free with `allocator`)
/// only when `gzipped` is set. Compression failures and bodies that do not
/// shrink fall back to identity.
pub const EncodedBody = struct {
    bytes: []const u8,
    gzipped: bool,
};

/// The gzipped form of `body` for precomputed serving, or null when the
/// body is not worth compressing (too small, wrong type, compression
/// failed, or it did not shrink). Owned by `allocator`.
pub fn gzipVariantAlloc(allocator: std.mem.Allocator, body: []const u8, content_type: []const u8) ?[]u8 {
    if (body.len < gzip_min_bytes or !compressibleContentType(content_type)) return null;
    const compressed = gzipAlloc(allocator, body) catch return null;
    if (compressed.len >= body.len) {
        allocator.free(compressed);
        return null;
    }
    return compressed;
}

pub fn encodeBodyAlloc(
    allocator: std.mem.Allocator,
    request: *const std.http.Server.Request,
    body: []const u8,
    content_type: []const u8,
) !EncodedBody {
    if (!acceptsGzip(request)) return .{ .bytes = body, .gzipped = false };
    if (gzipVariantAlloc(allocator, body, content_type)) |compressed| {
        return .{ .bytes = compressed, .gzipped = true };
    }
    return .{ .bytes = body, .gzipped = false };
}

/// Appends the two headers a gzipped body needs, when it was gzipped.
fn appendEncodingHeaders(headers: *std.ArrayList(std.http.Header), allocator: std.mem.Allocator, gzipped: bool) !void {
    if (!gzipped) return;
    try headers.append(allocator, .{ .name = "content-encoding", .value = "gzip" });
    try headers.append(allocator, .{ .name = "vary", .value = "Accept-Encoding" });
}

fn respondAsset(context: *const ServeContext, request: *std.http.Server.Request, asset: Asset) !void {
    const secure = auth.isSecureRequest(request, .{ .trust_proxy_proto = context.trust_proxy_proto });
    // Assets carry their precompressed variant (computed once when they
    // entered memory), so this path never compresses per request.
    const use_gzip = asset.gzipped != null and acceptsGzip(request);
    const bytes = if (use_gzip) asset.gzipped.? else asset.body;

    // Stack-allocated header buffer: avoids a per-request heap allocation on
    // the hot path. 16 slots cover every combination above.
    var header_buf: [16]std.http.Header = undefined;
    var header_count: usize = 0;
    const addHeader = struct {
        fn f(buf: []std.http.Header, count: *usize, name: []const u8, value: []const u8) void {
            buf[count.*] = .{ .name = name, .value = value };
            count.* += 1;
        }
    }.f;
    addHeader(&header_buf, &header_count, "content-type", asset.content_type);
    addHeader(&header_buf, &header_count, "cache-control", asset.cache_control);
    addHeader(&header_buf, &header_count, "x-content-type-options", "nosniff");
    addHeader(&header_buf, &header_count, "content-security-policy", security_headers.content_security_policy);
    addHeader(&header_buf, &header_count, "x-frame-options", security_headers.frame_options);
    addHeader(&header_buf, &header_count, "referrer-policy", security_headers.referrer_policy);
    if (secure) {
        addHeader(&header_buf, &header_count, "strict-transport-security", security_headers.hsts);
    }
    if (use_gzip) {
        addHeader(&header_buf, &header_count, "content-encoding", "gzip");
        addHeader(&header_buf, &header_count, "vary", "Accept-Encoding");
    }

    // A built HTML page is sent as a plain file, without the dynamic renderer
    // that issues the CSRF double-submit cookie. Without that cookie the
    // browser cannot answer `query()`, form actions or auth POSTs, so issue it
    // here too. A request that already carries the cookie keeps it. Stack
    // buffers keep this off the heap on the hot path.
    var csrf_token_buf: [32]u8 = undefined;
    var csrf_cookie_buf: [160]u8 = undefined;
    if (std.mem.startsWith(u8, asset.content_type, "text/html")) {
        var csrf_buf: [128]u8 = undefined;
        if (auth.readCookie(request, auth.csrf_cookie_name, &csrf_buf) == null) {
            auth.generateCsrfTokenBuf(context.io, &csrf_token_buf);
            const n = auth.formatCsrfCookie(&csrf_cookie_buf, &csrf_token_buf, secure);
            if (n > 0) addHeader(&header_buf, &header_count, "set-cookie", csrf_cookie_buf[0..n]);
        }
    }
    try request.respond(bytes, .{
        .status = asset.status,
        .extra_headers = header_buf[0..header_count],
    });
}

/// Serves `public/<path>` for a GET/HEAD the bundle does not contain. Returns
/// false when there is no such file, or for anything but a plain path.
fn respondPublicFile(context: *const ServeContext, request: *std.http.Server.Request) !bool {
    if (request.head.method != .GET and request.head.method != .HEAD) return false;
    const end = std.mem.indexOfScalar(u8, request.head.target, '?') orelse request.head.target.len;
    const path = request.head.target[0..end];
    if (path.len < 2 or path[0] != '/') return false;
    if (std.mem.indexOf(u8, path, "..") != null) return false;
    const secure = auth.isSecureRequest(request, .{ .trust_proxy_proto = context.trust_proxy_proto });

    const io = context.io;
    const cwd = std.Io.Dir.cwd();
    var public = cwd.openDir(io, "public", .{}) catch return false;
    defer public.close(io);
    const body = public.readFileAlloc(io, path[1..], context.allocator, .limited(64 * 1024 * 1024)) catch return false;
    defer context.allocator.free(body);
    const processed = if (context.mangle_map) |map|
        try mangle.rewriteAsset(context.allocator, path, body, map)
    else
        try context.allocator.dupe(u8, body);
    defer context.allocator.free(processed);

    const encoded = try encodeBodyAlloc(context.allocator, request, processed, contentType(path));
    defer if (encoded.gzipped) context.allocator.free(encoded.bytes);
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(context.allocator);
    try headers.append(context.allocator, .{ .name = "content-type", .value = contentType(path) });
    try headers.append(context.allocator, .{ .name = "cache-control", .value = "public, max-age=86400" });
    try headers.append(context.allocator, .{ .name = "x-content-type-options", .value = "nosniff" });
    try security_headers.append(context.allocator, &headers, secure);
    try appendEncodingHeaders(&headers, context.allocator, encoded.gzipped);
    try request.respond(encoded.bytes, .{
        .extra_headers = headers.items,
    });
    return true;
}

/// Answers a request the bundle has no file for: the auth endpoints, the
/// `query()` endpoint, form actions and dynamic (`[slug]`, `+protected`) routes.
/// The page is rendered from the project sources and minified; only an
/// anonymous GET that cannot embed user state is kept in the dynamic cache.
fn respondDynamic(context: *const ServeContext, request: *std.http.Server.Request, auth_token: ?[]const u8) !void {
    const io = context.io;
    const allocator = context.allocator;
    const target = try allocator.dupe(u8, request.head.target);
    defer allocator.free(target);
    const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    const path = target[0..path_end];
    const secure = auth.isSecureRequest(request, .{ .trust_proxy_proto = context.trust_proxy_proto });

    if (request.head.method == .POST and std.mem.eql(u8, path, "/_norsa/query")) {
        var q_csrf_buf: [128]u8 = undefined;
        const q_csrf_cookie = auth.readCookie(request, auth.csrf_cookie_name, &q_csrf_buf);
        const q_csrf_header = auth.headerValue(request, "x-csrf-token");
        if (!auth.originAllowedFor(request, .{ .trust_proxy_proto = context.trust_proxy_proto }) or
            !auth.csrfValidAlloc(allocator, "", q_csrf_cookie, q_csrf_header))
        {
            try security_headers.respond(allocator, request, .forbidden, "Forbidden\n", &.{
                .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            }, secure);
            return;
        }
        // `query(sql, params)` runs project SQL with the server's database
        // identity, so it needs a session unless the project opted out. The
        // statement allowlist inside `respondQueryRequest` still decides which
        // SQL may run; this decides who may ask for it.
        if (!try auth.queryAuthorized(io, allocator, request, context.allow_anonymous_queries)) {
            try db.respondSignInRequired(allocator, request, secure);
            return;
        }
        try db.respondQueryRequest(io, allocator, request, context.max_request_bytes, secure);
        return;
    }
    if (request.head.method == .POST and std.mem.eql(u8, path, "/_norsa/mail")) {
        var m_csrf_buf: [128]u8 = undefined;
        const m_csrf_cookie = auth.readCookie(request, auth.csrf_cookie_name, &m_csrf_buf);
        const m_csrf_header = auth.headerValue(request, "x-csrf-token");
        if (!auth.originAllowedFor(request, .{ .trust_proxy_proto = context.trust_proxy_proto }) or
            !auth.csrfValidAlloc(allocator, "", m_csrf_cookie, m_csrf_header))
        {
            try security_headers.respond(allocator, request, .forbidden, "Forbidden\n", &.{
                .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            }, secure);
            return;
        }
        const mail_body = request_body.readAlloc(allocator, request, context.max_request_bytes) catch |err| switch (err) {
            error.BodyTooLarge => {
                try respondTooLarge(allocator, request, secure);
                return;
            },
            else => return err,
        };
        defer allocator.free(mail_body);
        try respondMailRequest(io, allocator, request, mail_body, secure);
        return;
    }
    if (request.head.method == .POST and std.mem.eql(u8, path, "/_norsa/upload")) {
        var u_csrf_buf: [128]u8 = undefined;
        const u_csrf_cookie = auth.readCookie(request, auth.csrf_cookie_name, &u_csrf_buf);
        const u_csrf_header = auth.headerValue(request, "x-csrf-token");
        if (!auth.originAllowedFor(request, .{ .trust_proxy_proto = context.trust_proxy_proto }) or
            !auth.csrfValidAlloc(allocator, "", u_csrf_cookie, u_csrf_header))
        {
            try security_headers.respond(allocator, request, .forbidden, "Forbidden\n", &.{
                .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            }, secure);
            return;
        }
        try storage.respondUploadRequest(io, allocator, request, secure);
        return;
    }
    if (try auth.handle(io, allocator, request, target, .{
        .trust_proxy_proto = context.trust_proxy_proto,
    })) return;

    // `auth_token` was read by `serveOneRequest` while the head was current.
    // A GET with no session can only vary with its target, so once rendered its
    // finished document is reused for the life of the process.
    const cacheable = request.head.method == .GET and auth_token == null;

    // Capture origin + CSRF inputs (and the secure flag) before the body is
    // read: `iterateHeaders` panics once the head has been consumed.
    var form_origin_ok = true;
    var form_csrf_buf: [128]u8 = undefined;
    const form_csrf_cookie = auth.readCookie(request, auth.csrf_cookie_name, &form_csrf_buf);
    var form_csrf_header_buf: [256]u8 = undefined;
    var form_csrf_header_len: usize = 0;
    if (auth.headerValue(request, "x-csrf-token")) |h| {
        const n = @min(h.len, form_csrf_header_buf.len);
        @memcpy(form_csrf_header_buf[0..n], h[0..n]);
        form_csrf_header_len = n;
    }
    const form_csrf_header: ?[]const u8 = if (form_csrf_header_len > 0) form_csrf_header_buf[0..form_csrf_header_len] else null;
    if (request.head.method == .POST and router.parseFormAction(target) != null) {
        form_origin_ok = auth.originAllowedFor(request, .{ .trust_proxy_proto = context.trust_proxy_proto });
    }

    // Form actions put their fields in the body; read it so keep-alive can
    // carry the next request on this connection.
    var post_body: ?[]const u8 = null;
    if (request.head.method == .POST and router.parseFormAction(target) != null) {
        post_body = request_body.readAlloc(allocator, request, context.max_request_bytes) catch |err| switch (err) {
            error.BodyTooLarge => {
                try respondTooLarge(allocator, request, secure);
                return;
            },
            else => return err,
        };
    }
    defer if (post_body) |body| allocator.free(body);

    if (request.head.method == .POST and router.parseFormAction(target) != null) {
        if (!form_origin_ok or !auth.csrfValidAlloc(allocator, post_body orelse "", form_csrf_cookie, form_csrf_header)) {
            try security_headers.respond(allocator, request, .forbidden, "Forbidden\n", &.{
                .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            }, secure);
            return;
        }
    }

    if (try storage.readPublic(io, allocator, target)) |file| {
        defer allocator.free(file);
        try request.respond(file, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = storage.publicContentType(target) },
                .{ .name = "cache-control", .value = "public, max-age=86400" },
            },
        });
        return;
    }

    diagnostic.reset();
    const resolved = router.resolve(io, allocator, target, post_body, auth_token) catch |err| {
        // Project sources produce the error in `ns dev`; production must not
        // leak them, so the client only sees the status.
        std.debug.print("\x1b[31mrender {s}: {}\x1b[0m\n", .{ target, err });
        try security_headers.respond(allocator, request, .internal_server_error, "Internal Server Error\n", &.{
            .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
        }, secure);
        return;
    };
    const page = resolved orelse {
        try respondAsset(context, request, context.not_found);
        return;
    };
    defer if (page.body) |body| allocator.free(body);
    defer if (page.redirect) |location| allocator.free(location);
    defer router.freeDebugAlloc(allocator, page);

    diagnostic.recovered();
    if (page.redirect) |location| {
        try security_headers.respond(allocator, request, page.status, "", &.{
            .{ .name = "location", .value = location },
            .{ .name = "cache-control", .value = "no-store" },
            .{ .name = "x-content-type-options", .value = "nosniff" },
        }, secure);
        return;
    }
    const document = try productionDocumentAlloc(allocator, page.body.?, page.status);
    defer allocator.free(document);
    const minified = try finalizeAlloc(allocator, document, true, context.mangle_map);
    defer allocator.free(minified);

    // Cacheable responses compress once, when the cache stores them; the
    // entry's gzipped variant is then served at zero compression cost.
    // Anything uncacheable (session, POST, non-200) falls back to per-request
    // encoding below.
    var encoded = EncodedBody{ .bytes = minified, .gzipped = false };
    var encoded_owned = false;
    if (cacheable and page.status == .ok) {
        if (context.cache.put(io, target, minified)) |entry| {
            if (entry.gzipped) |gz| {
                if (acceptsGzip(request)) encoded = .{ .bytes = gz, .gzipped = true };
            }
        }
    }
    if (!encoded.gzipped) {
        encoded = try encodeBodyAlloc(allocator, request, minified, "text/html; charset=utf-8");
        encoded_owned = encoded.gzipped;
    }
    defer if (encoded_owned) allocator.free(encoded.bytes);

    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(allocator);
    try headers.append(allocator, .{ .name = "content-type", .value = "text/html; charset=utf-8" });
    try headers.append(allocator, .{ .name = "cache-control", .value = "no-store" });
    try headers.append(allocator, .{ .name = "x-content-type-options", .value = "nosniff" });
    try security_headers.append(allocator, &headers, secure);
    try appendEncodingHeaders(&headers, allocator, encoded.gzipped);
    // Same lifetime rule as respondAsset: the cookie header slice must
    // outlive the `respond` call below, so the frees sit at function scope.
    var csrf_token: ?[]u8 = null;
    defer if (csrf_token) |token| allocator.free(token);
    var csrf_cookie: ?[]u8 = null;
    defer if (csrf_cookie) |cookie| allocator.free(cookie);
    if (form_csrf_cookie == null) {
        csrf_token = try auth.generateCsrfToken(io, allocator);
        csrf_cookie = try auth.csrfCookieAlloc(allocator, csrf_token.?, secure);
        try headers.append(allocator, .{ .name = "set-cookie", .value = csrf_cookie.? });
    }
    try request.respond(encoded.bytes, .{
        .status = page.status,
        .extra_headers = headers.items,
    });
}

/// The bundle entry for a request target, or null when nothing was built for
/// it. The aliases made at load time mean the query string is the only thing
/// to strip here.
fn assetFor(bundle: *const Bundle, target: []const u8) ?Asset {
    const end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    return bundle.get(target[0..end]);
}

fn isHtml(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".html");
}

pub fn contentType(path: []const u8) []const u8 {
    const extension = std.fs.path.extension(path);
    const table = [_]struct { extension: []const u8, type: []const u8 }{
        .{ .extension = ".html", .type = "text/html; charset=utf-8" },
        .{ .extension = ".css", .type = "text/css; charset=utf-8" },
        .{ .extension = ".js", .type = "text/javascript; charset=utf-8" },
        .{ .extension = ".mjs", .type = "text/javascript; charset=utf-8" },
        .{ .extension = ".json", .type = "application/json; charset=utf-8" },
        .{ .extension = ".svg", .type = "image/svg+xml" },
        .{ .extension = ".png", .type = "image/png" },
        .{ .extension = ".jpg", .type = "image/jpeg" },
        .{ .extension = ".jpeg", .type = "image/jpeg" },
        .{ .extension = ".webp", .type = "image/webp" },
        .{ .extension = ".gif", .type = "image/gif" },
        .{ .extension = ".ico", .type = "image/x-icon" },
        .{ .extension = ".woff", .type = "font/woff" },
        .{ .extension = ".woff2", .type = "font/woff2" },
        .{ .extension = ".ttf", .type = "font/ttf" },
        .{ .extension = ".txt", .type = "text/plain; charset=utf-8" },
        .{ .extension = ".xml", .type = "application/xml; charset=utf-8" },
        .{ .extension = ".wasm", .type = "application/wasm" },
        .{ .extension = ".mp4", .type = "video/mp4" },
        .{ .extension = ".pdf", .type = "application/pdf" },
    };
    for (table) |row| {
        if (std.ascii.eqlIgnoreCase(extension, row.extension)) return row.type;
    }
    return "application/octet-stream";
}

test "gzip round-trips and shrinks repetitive bodies" {
    const allocator = std.testing.allocator;
    const data = try allocator.alloc(u8, 8192);
    defer allocator.free(data);
    @memset(data, 'a');

    const compressed = try gzipAlloc(allocator, data);
    defer allocator.free(compressed);
    try std.testing.expect(compressed.len < data.len / 10);
    try std.testing.expectEqual(@as(u8, 0x1f), compressed[0]);
    try std.testing.expectEqual(@as(u8, 0x8b), compressed[1]);

    var source = std.Io.Reader.fixed(compressed);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress = std.compress.flate.Decompress.init(&source, .gzip, &window);
    const restored = try decompress.reader.readAllocAll(allocator, data.len);
    defer allocator.free(restored);
    try std.testing.expectEqual(data.len, restored.len);
    try std.testing.expectEqualSlices(u8, data, restored);
}

test "only static route directories are built" {
    try std.testing.expect(!needsRequest(""));
    try std.testing.expect(!needsRequest("about/home"));
    try std.testing.expect(needsRequest("products/[slug]"));
    try std.testing.expect(needsRequest("+protected"));
}

test "routes map to their dist index document" {
    const allocator = std.testing.allocator;
    const root = try distPathAlloc(allocator, "dist", "/");
    defer allocator.free(root);
    try std.testing.expectEqualStrings("dist/index.html", root);

    const nested = try distPathAlloc(allocator, "dist", "/about/home");
    defer allocator.free(nested);
    try std.testing.expectEqualStrings("dist/about/home/index.html", nested);

    const static_root = try distPathAlloc(allocator, "dist-static", "/");
    defer allocator.free(static_root);
    try std.testing.expectEqualStrings("dist-static/index.html", static_root);
}

test "public assets count only when the output links to them" {
    const documents = [_][]u8{
        try std.testing.allocator.dupe(u8, "<link href=\"/favicon.svg\"><img src=\"/logo-full.png\">"),
    };
    defer std.testing.allocator.free(documents[0]);

    try std.testing.expect(isLinked(&documents, "", "/favicon.svg"));
    try std.testing.expect(!isLinked(&documents, "", "/logo"));
    try std.testing.expect(!isLinked(&documents, "", "/unused.png"));
}

test "the development source map is stripped from a production document" {
    const allocator = std.testing.allocator;
    const document = "<head><script type=\"application/json\" id=\"norsa-srcmap\">{\"s\":[]}</script></head><body></body>";
    const stripped = try stripSourceMapAlloc(allocator, document);
    defer allocator.free(stripped);
    try std.testing.expectEqualStrings("<head></head><body></body>", stripped);
}

test "the static base restates root-absolute urls and keeps the rest" {
    const allocator = std.testing.allocator;
    const contents =
        "<a href=\"/docs\">Docs</a><img src=\"/favicon.svg\"><form action=\"/save\"></form>" ++
        "<a href='/about'>About</a><a href=\"#top\">Top</a><a href=\"//cdn.example/x\">Cdn</a>" ++
        "<a href=\"?/act\">Act</a><a href=/unquoted>Unquoted</a>";
    const html = try rewriteBaseAlloc(allocator, contents, "/norsa");
    defer allocator.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, "href=\"/norsa/docs\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "src=\"/norsa/favicon.svg\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "action=\"/norsa/save\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "href='/norsa/about'") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "href=\"#top\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "href=\"//cdn.example/x\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "href=\"?/act\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "href=/norsa/unquoted") != null);
    // The separator `/` is still there: `/docs` under `/norsa` is not
    // `/norsadocs`.
    try std.testing.expect(std.mem.indexOf(u8, html, "/norsadocs") == null);
    // The stylesheet and the server bundle root stay untouched.
    const css = try rewriteBaseAlloc(allocator, "a{background-image:url(/img.png);list-style:url('/i.svg')}", "/norsa");
    defer allocator.free(css);
    try std.testing.expect(std.mem.indexOf(u8, css, "url(/norsa/img.png)") != null);
    try std.testing.expect(std.mem.indexOf(u8, css, "url('/norsa/i.svg')") != null);
    const untouched = try rewriteBaseAlloc(allocator, "<a href=\"/docs\">", "/");
    defer allocator.free(untouched);
    try std.testing.expectEqualStrings("<a href=\"/docs\">", untouched);

    // Script strings are code, not URLs: path fragments used for comparisons
    // and joins keep their bytes (navigation helpers add the base at runtime
    // instead). Rewriting them here produced `/norsa/norsa/…` on sub-path
    // sites and broke the site's own search index fetch.
    const script_source = "<script>const m=['/docs','/components'];if(p.indexOf('/docs')===0){f(b+'/search-index.json');}goto('/docs');</script>";
    const untouched_script = try rewriteBaseAlloc(allocator, script_source, "/norsa");
    defer allocator.free(untouched_script);
    try std.testing.expectEqualStrings(script_source, untouched_script);
}

test "dynamic cache keys on the full target and owns its copy" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cache = DynamicCache.init(allocator);
    defer cache.deinit(io);

    try std.testing.expect(cache.get(io, "/user/123") == null);
    _ = cache.put(io, "/user/123?x=1", "<main>one</main>");
    _ = cache.put(io, "/user/123?x=2", "<main>two</main>");
    try std.testing.expectEqualStrings("<main>one</main>", cache.get(io, "/user/123?x=1").?.body);
    try std.testing.expectEqualStrings("<main>two</main>", cache.get(io, "/user/123?x=2").?.body);
    try std.testing.expect(cache.get(io, "/user/123") == null);

    // Small bodies are not worth a gzipped variant.
    try std.testing.expect(cache.get(io, "/user/123?x=1").?.gzipped == null);

    // A second put for the same key must not leak another copy.
    _ = cache.put(io, "/user/123?x=1", "<main>replaced</main>");
    try std.testing.expectEqualStrings("<main>one</main>", cache.get(io, "/user/123?x=1").?.body);
}

test "dynamic cache stores a gzipped variant for large bodies" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cache = DynamicCache.init(allocator);
    defer cache.deinit(io);

    const body = try allocator.alloc(u8, 8192);
    defer allocator.free(body);
    @memset(body, 'a');

    const entry = cache.put(io, "/big", body).?;
    try std.testing.expect(entry.gzipped != null);
    try std.testing.expect(entry.gzipped.?.len < body.len / 10);

    // The variant is a real gzip stream of the stored body.
    var source = std.Io.Reader.fixed(entry.gzipped.?);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress = std.compress.flate.Decompress.init(&source, .gzip, &window);
    const restored = try decompress.reader.readAllocAll(allocator, body.len);
    defer allocator.free(restored);
    try std.testing.expectEqualSlices(u8, entry.body, restored);
}
