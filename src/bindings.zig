//! Compiles Norsa template bindings into marker markup plus the client-side
//! JavaScript that keeps those markers in sync with `<norsa:script>` state.
//!
//! Supported syntax (all evaluated in the browser, never on the server):
//!   * `{expr}` inside text          → `<span data-n-t="…">` whose text is updated
//!   * `attr="a{expr}b"`             → `data-n-a` marker, attribute recomputed
//!   * `onclick={handler}`           → `data-n-e` marker + addEventListener
//!   * `{#if cond} … {:else} … {/if}` → `<span data-n-i>` wrappers toggled
//!   * `{#each list as item} … {/each}` → `<template>` cloned per item
//!   * `<title>{expr}</title>`       → `data-n-tt` marker (RCDATA: no inner markup)
//!   * `urlMatch(pat):class="{expr}"` → attribute applied only while the url
//!     guard matches: without a pattern the element's own `href` is compared
//!     against the current url, a pattern without `/` against the url's last
//!     path segment and a pattern with `/` against the whole path
//!   * `:style="{expr}"`            → conditional attribute, no url guard needed
//!
//! Content inside `<script>`, `<style>`, `<textarea>` and HTML comments is
//! copied verbatim, and every `{` in a binding must be balanced.

const std = @import("std");
const diagnostic = @import("diagnostic.zig");
const Allocator = std.mem.Allocator;

pub const Compiled = struct {
    html: []u8,
    js: []u8,
};

/// Rewrites bindings in `source`. `next_id` is shared between calls so marker
/// ids stay unique across the head and the body of one document.
/// The shared runtime ships as one content-hashed asset instead of being
/// inlined into every page: `/_norsa.<hash>.js`, cacheable forever because
/// any runtime change changes its name. The wrapper exports the runtime
/// object the per-page script blocks reference as `__n`.
pub fn runtimeAssetName(allocator: Allocator) ![]u8 {
    return std.fmt.allocPrint(allocator, "_norsa.{x}.js", .{std.hash.Wyhash.hash(0, runtime_js)});
}

pub fn runtimeAssetJs(allocator: Allocator) ![]u8 {
    return std.fmt.allocPrint(allocator, "(function () {{\n{s}\nglobalThis.__n = __n;\n}})();\n", .{runtime_js});
}

pub fn compileAlloc(allocator: Allocator, source: []const u8, next_id: *usize) !Compiled {
    return compileAllocSeeded(allocator, source, next_id, null);
}

/// `compileAlloc` with a static-evaluation environment (JSON object text
/// from `buildEnvJsonAlloc`): bindings that evaluate against it are
/// pre-rendered into the markup and still bound in JS for updates.
pub fn compileAllocSeeded(allocator: Allocator, source: []const u8, next_id: *usize, env_json: ?[]const u8) !Compiled {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var compiler = Compiler{ .a = a, .next_id = next_id };
    if (env_json) |text| {
        if (std.json.parseFromSliceLeaky(std.json.Value, a, text, .{})) |tree| {
            if (tree == .object) {
                var it = tree.object.iterator();
                while (it.next()) |entry| {
                    compiler.env.put(a, entry.key_ptr.*, entry.value_ptr) catch {};
                }
            }
        } else |_| {}
    }
    compiler.run(source) catch |err| {
        // Record where the scan stopped, so a failure can point at the line
        // that produced it instead of only at the file.
        diagnostic.at(source, compiler.at);
        return err;
    };

    const html = try allocator.dupe(u8, compiler.html.items);
    errdefer allocator.free(html);
    const js = try allocator.dupe(u8, compiler.js.items);
    return .{ .html = html, .js = js };
}

/// Runtime injected next to the compiled bindings. Kept flat: multiline string
/// literals strip only the indentation in front of `\\`.
pub const runtime_js =
    \\const __n = (() => {
    \\const cache = new Map();
    \\let texts = [], attrs = [], props = [], chains = [], titles = [], loops = [];
    \\let scope = null;
    \\const lookup = (attr, id) => {
    \\const key = attr + '=' + id;
    \\const cached = cache.get(key);
    \\// Client-side navigation swaps the whole body, so a cached node can be
    \\// detached from the previous document while a new element with the
    \\// same marker id now lives in its place. Re-query instead of writing
    \\// bindings (and chain displays) into the dead tree.
    \\if (cached && cached.isConnected) return cached;
    \\const el = document.querySelector('[' + attr + '~="' + id + '"]');
    \\cache.set(key, el);
    \\return el;
    \\};
    \\const str = (v) => (v === null || v === undefined ? '' : String(v));
    \\const join = (parts, el) => {
    \\if (parts.length === 1 && typeof parts[0] === 'function') return parts[0](el);
    \\let out = '';
    \\for (const part of parts) out += str(typeof part === 'function' ? part(el) : part);
    \\return out;
    \\};
    \\const cleanPath = (value) => {
    \\if (value == null) return '';
    \\let p = String(value);
    \\const hash = p.indexOf('#');
    \\if (hash >= 0) p = p.slice(0, hash);
    \\const query = p.indexOf('?');
    \\if (query >= 0) p = p.slice(0, query);
    \\const scheme = p.indexOf('://');
    \\if (scheme >= 0) {
    \\const slash = p.indexOf('/', scheme + 3);
    \\p = slash >= 0 ? p.slice(slash) : '/';
    \\}
    \\if (p.charAt(0) !== '/') p = '/' + p;
    \\while (p.length > 1 && p.charAt(p.length - 1) === '/') p = p.slice(0, -1);
    \\return p;
    \\};
    \\const endsWithPath = (current, target) => target.length > 1 && current.length >= target.length && current.slice(current.length - target.length) === target;
    \\// urlMatch(pat, el): with an empty pattern the element's href decides, a
    \\// pattern holding a slash is compared as a path, anything else against the
    \\// last segment of the current url.
    \\const urlMatch = (pattern, el) => {
    \\const current = cleanPath(typeof location === 'undefined' ? '' : location.pathname);
    \\const pat = pattern == null ? '' : String(pattern).trim();
    \\if (!pat) {
    \\if (!el || !el.getAttribute) return false;
    \\const href = el.getAttribute('href');
    \\if (!href) return false;
    \\const target = cleanPath(href);
    \\return current === target || endsWithPath(current, target);
    \\}
    \\if (pat.indexOf('/') >= 0) {
    \\const target = cleanPath(pat);
    \\return current === target || endsWithPath(current, target);
    \\}
    \\return current.slice(current.lastIndexOf('/') + 1) === pat;
    \\};
    \\const applyText = (item) => { const el = lookup('data-n-t', item.id); if (el) el.textContent = str(item.fn()); };
    \\const applyTitle = (item) => { const el = lookup('data-n-tt', item.id); if (el) el.textContent = str(join(item.parts)); };
    \\const applyAttr = (item) => {
    \\const el = lookup('data-n-a', item.id);
    \\if (!el) return;
    \\if (item.parts.length === 1 && typeof item.parts[0] === 'function') {
    \\const value = item.parts[0](el);
    \\if (value === false || value === null || value === undefined) { el.removeAttribute(item.name); return; }
    \\el.setAttribute(item.name, value === true ? item.name : String(value));
    \\return;
    \\}
    \\el.setAttribute(item.name, join(item.parts, el));
    \\};
    \\// Property bindings (bind:value/checked/…) write the live DOM property,
    \\// not the attribute: after the user edits a field the attribute no longer
    \\// reflects what is shown.
    \\const applyProp = (item) => {
    \\const el = lookup('data-n-a', item.id);
    \\if (!el) return;
    \\const value = item.fn(el);
    \\if (el[item.name] === value) return;
    \\el[item.name] = value;
    \\};
    \\const owns = (item, id) => item.scope !== null && item.scope.indexOf(id) >= 0;
    \\const dropScope = (id) => {
    \\// Loop-scope teardown: destroying a loop scope (its clones are about
    \\// to be replaced) fires per-instance onDestroy callbacks registered
    \\// inside those clones before anything else drops.
    \\for (const list of [destroyQueues.page, destroyQueues.layout]) {
    \\    for (let i = list.length - 1; i >= 0; i--) {
    \\        const entry = list[i];
    \\        if (entry && typeof entry === 'object' && entry.scope && entry.scope.indexOf(id) >= 0) {
    \\            list.splice(i, 1);
    \\            runDestroy(entry.fn);
    \\        }
    \\    }
    \\}
    \\for (const item of texts) if (owns(item, id)) cache.delete('data-n-t=' + item.id);
    \\for (const item of attrs) if (owns(item, id)) cache.delete('data-n-a=' + item.id);
    \\for (const item of props) if (owns(item, id)) cache.delete('data-n-a=' + item.id);
    \\for (const item of titles) if (owns(item, id)) cache.delete('data-n-tt=' + item.id);
    \\for (const item of chains) if (owns(item, id)) for (let i = 0; i < item.conds.length; i++) cache.delete('data-n-i=' + item.id + '.' + i);
    \\texts = texts.filter((item) => !owns(item, id));
    \\attrs = attrs.filter((item) => !owns(item, id));
    \\props = props.filter((item) => !owns(item, id));
    \\titles = titles.filter((item) => !owns(item, id));
    \\chains = chains.filter((item) => !owns(item, id));
    \\for (const loop of loops) if (owns(loop, id)) loop.alive = false;
    \\loops = loops.filter((item) => !owns(item, id));
    \\};
    \\const MARKERS = ['data-n-t', 'data-n-tt', 'data-n-a', 'data-n-e', 'data-n-i', 'data-n-each'];
    \\const rewriteIds = (root, prefix) => {
    \\const walk = (node) => {
    \\if (node.nodeType === 1) {
    \\for (const name of MARKERS) {
    \\if (!node.hasAttribute(name)) continue;
    \\let out = '';
    \\for (const token of node.getAttribute(name).split(' ')) if (token) out += (out ? ' ' : '') + prefix + token;
    \\node.setAttribute(name, out);
    \\}
    \\}
    \\for (const child of node.childNodes) walk(child);
    \\};
    \\walk(root);
    \\};
    \\const flush = () => {
    \\for (const loop of loops.slice()) { try { loop.check(); } catch (err) { if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else if (typeof console !== 'undefined') console.error(err); } }
    \\for (const chain of chains) {
    \\let active = -1;
    \\for (let i = 0; i < chain.conds.length && active < 0; i++) {
    \\const cond = chain.conds[i];
    \\if (cond === null) active = i; else { try { if (cond()) active = i; } catch (err) { if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else if (typeof console !== 'undefined') console.error(err); } }
    \\}
    \\for (let i = 0; i < chain.conds.length; i++) {
    \\const el = lookup('data-n-i', chain.id + '.' + i);
    \\if (el) el.style.display = i === active ? 'contents' : 'none';
    \\}
    \\}
    \\for (const item of attrs) { try { applyAttr(item); } catch (err) { if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else if (typeof console !== 'undefined') console.error(err); } }
    \\for (const item of props) { try { applyProp(item); } catch (err) { if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else if (typeof console !== 'undefined') console.error(err); } }
    \\for (const item of titles) { try { applyTitle(item); } catch (err) { if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else if (typeof console !== 'undefined') console.error(err); } }
    \\for (const item of texts) { try { applyText(item); } catch (err) { if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else if (typeof console !== 'undefined') console.error(err); } }
    \\};
    \\// onMount(fn), onMount([fn, …]) and onMount({ name: fn }) queue callbacks
    \\// that run once, in order, while the page mounts: after the first flush
    \\// and before the load event. A callback registered later runs at once.
    \\// Each registration captures the destroy scope active at registration
    \\// time ("layout" or "page", tagged by the compiler at the head of the
    \\// layout and page parts): mount callbacks run after the whole block
    \\// evaluated, when the current scope is no longer the registrar's.
    \\const mountQueue = [];
    \\let mountsRun = false;
    \\let destroyScope = "page";
    \\const runMount = (entry) => {
    \\const prevScope = destroyScope;
    \\destroyScope = entry.scope;
    \\try { entry.fn(); } catch (err) {
    \\// A mount callback that throws is a page error like any other: the
    \\// development overlay names the file and line, production only has the
    \\// console. The queue keeps draining so the other callbacks still run.
    \\if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err);
    \\else if (typeof console !== 'undefined') console.error(err);
    \\}
    \\destroyScope = prevScope;
    \\};
    \\const onMount = (target) => {
    \\const add = (fn) => {
    \\if (typeof fn !== 'function') return;
    \\if (mountsRun) runMount({ fn: fn, scope: destroyScope }); else mountQueue.push({ fn: fn, scope: destroyScope });
    \\};
    \\if (typeof target === 'function') add(target);
    \\else if (Array.isArray(target)) { for (const fn of target) add(fn); }
    \\else if (target) { for (const key in target) if (Object.prototype.hasOwnProperty.call(target, key)) add(target[key]); }
    \\};
    \\// onDestroy(fn) (same target shapes as onMount) registers teardown for
    \\// the current scope: page-scope callbacks fire before a client-side
    \\// navigation swaps the body, layout-scope callbacks only on full
    \\// unload (pagehide) — layouts persist across navigations while their
    \\// scripts re-evaluate. Queues live on globalThis: this runtime
    \\// re-evaluates on every navigation, but the outgoing page's
    \\// registrations must survive until the navigation runtime fires them.
    \\const destroyQueues = globalThis.__norsaDestroyQueues || (globalThis.__norsaDestroyQueues = { page: [], layout: [] });
    \\const runDestroy = (fn) => {
    \\try { fn(); } catch (err) {
    \\if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err);
    \\else if (typeof console !== 'undefined') console.error(err);
    \\}
    \\};
    \\const onDestroy = (target) => {
    \\const add = (fn) => {
    \\if (typeof fn !== 'function') return;
    \\(destroyScope === 'layout' ? destroyQueues.layout : destroyQueues.page).push({ fn: fn, scope: scope ? scope.slice() : null });
    \\};
    \\if (typeof target === 'function') add(target);
    \\else if (Array.isArray(target)) { for (const fn of target) add(fn); }
    \\else if (target) { for (const key in target) if (Object.prototype.hasOwnProperty.call(target, key)) add(target[key]); }
    \\};
    \\const fireDestroy = (which) => {
    \\const lists = which === 'layout' ? [destroyQueues.layout] : which === 'all' ? [destroyQueues.page, destroyQueues.layout] : [destroyQueues.page];
    \\for (const list of lists) { while (list.length > 0) { const entry = list.pop(); runDestroy(typeof entry === 'function' ? entry : entry.fn); } }
    \\};
    \\globalThis.__norsaDestroy = fireDestroy;
    \\if (typeof addEventListener === 'function' && !globalThis.__norsaDestroyWired) {
    \\globalThis.__norsaDestroyWired = true;
    \\addEventListener('pagehide', () => fireDestroy('all'));
    \\}
    \\// Drained once by `__n.mount()` after the initial flush, so mount
    \\// callbacks see mounted markup; their state changes flush afterwards.
    \\const drainMounts = () => {
    \\mountsRun = true;
    \\if (mountQueue.length === 0) return;
    \\while (mountQueue.length > 0) runMount(mountQueue.shift());
    \\flush();
    \\};
    \\return {
    \\text: (id, fn) => texts.push({ id: id, fn: fn, scope: scope }),
    \\title: (id, parts) => titles.push({ id: id, parts: parts, scope: scope }),
    \\attr: (id, name, parts) => attrs.push({ id: id, name: name, parts: parts, scope: scope }),
    \\prop: (id, name, fn) => props.push({ id: id, name: name, fn: fn, scope: scope }),
    \\ref: (id, fn) => {
    \\const el = lookup('data-n-a', id);
    \\if (el) fn(el);
    \\},
    \\join: join,
    \\urlMatch: urlMatch,
    \\ev: (id, name, get) => {
    \\const el = document.querySelector('[data-n-e~="' + id + '"]');
    \\if (!el) return;
    \\el.addEventListener(name, (event) => {
    \\let result;
    \\try {
    \\const handler = get();
    \\if (typeof handler === 'function') result = handler.call(el, event);
    \\} finally {
    \\flush();
    \\}
    \\if (result && typeof result.then === 'function') result.then(flush, (err) => {
    \\flush();
    \\if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err);
    \\else if (typeof console !== 'undefined') console.error(err);
    \\});
    \\});
    \\},
    \\chain: (id, conds) => chains.push({ id: id, conds: conds, scope: scope }),
    \\each: (id, getItems, factory) => {
    \\const loop = { id: id, getItems: getItems, factory: factory, scope: scope, alive: true, prevRaw: undefined, prevIds: null };
    \\loop.check = function () {
    \\if (!this.alive) return;
    \\const raw = this.getItems();
    \\const list = raw == null ? [] : (Array.isArray(raw) ? raw : Array.from(raw));
    \\if (this.prevIds !== null && this.prevRaw === raw && this.prevIds.length === list.length) {
    \\let same = true;
    \\for (let i = 0; i < this.prevIds.length; i++) if (this.prevIds[i] !== list[i]) { same = false; break; }
    \\if (same) return;
    \\}
    \\this.render(list, raw);
    \\};
    \\loop.render = function (list, raw) {
    \\dropScope(this.id);
    \\const anchor = document.querySelector('[data-n-each~="' + this.id + '"]');
    \\if (!anchor) return;
    \\let tpl = null;
    \\for (const child of anchor.children) if (child.tagName === 'TEMPLATE') { tpl = child; break; }
    \\if (!tpl) return;
    \\for (const node of Array.from(anchor.childNodes)) if (node !== tpl) anchor.removeChild(node);
    \\const parentScope = scope;
    \\scope = parentScope === null ? [this.id] : parentScope.concat(this.id);
    \\try {
    \\for (let i = 0; i < list.length; i++) {
    \\const clone = tpl.content.cloneNode(true);
    \\rewriteIds(clone, this.id + '_' + i + '.');
    \\anchor.appendChild(clone);
    \\}
    \\for (let i = 0; i < list.length; i++) this.factory(this.id + '_' + i + '.', list[i], i);
    \\} finally {
    \\scope = parentScope;
    \\}
    \\this.prevRaw = raw;
    \\this.prevIds = list.slice();
    \\};
    \\loops.push(loop);
    \\loop.check();
    \\},
    \\onMount: onMount,
    \\onDestroy: onDestroy,
    \\setScope: (name) => { destroyScope = name; },
    \\mount: drainMounts,
    \\flush: flush,
    \\// Drops every registration and cached element from the PREVIOUS
    \\// document. The compiler emits this at the top of each script block:
    \\// client-side navigation swaps the body and re-evaluates the block,
    \\// and without the reset the old document's getters (closing over its
    \\// script state) would keep flushing alongside the new ones — stale
    \\// values winning for layouts that persist across navigations.
    \\reset: () => {
    \\texts = []; attrs = []; props = []; chains = []; titles = []; loops = [];
    \\cache.clear();
    \\mountQueue.length = 0;
    \\mountsRun = false;
    \\},
    \\};
    \\})();
    \\// Navigation helpers available to every Norsa script: `goto` adds a
    \\// history entry while `redirect` replaces the current one, both landing
    \\// on the url resolved against the page (so relative targets work too).
    \\// When the navigation runtime is present the target url is swapped in
    \\// client-side; otherwise (or for other origins) the browser navigates.
    \\//
    \\// A second argument holds how long to wait first, in milliseconds:
    \\// `goto('/done', 2000)` or `redirect('/done', { delay: 2000 })` lets the
    \\// page stay on screen ("saving…", "signed out") before it leaves. A call
    \\// with a delay is always the browser's: the server only answers a plain
    \\// one-argument call, so a delayed redirect still renders the page first.
    \\// The static build restates HTML attributes under its `--base`, but it
    \\// leaves script strings alone (they are code). A root-absolute target
    \\// handed to goto/redirect is therefore resolved against the base here:
    \\// the base is this asset's own directory (`/norsa/_norsa.<hash>.js` →
    \\// `/norsa`), and an inlined or root-hosted runtime gets ''.
    \\const __n_base = (() => {
    \\try {
    \\if (typeof document === 'undefined') return '';
    \\const script = document.currentScript;
    \\if (!script || !script.src) return '';
    \\const path = new URL(script.src).pathname;
    \\return path.replace(/\/_norsa\.[^/]*\.js$/, '');
    \\} catch (err) { return ''; }
    \\})();
    \\const __n_withBase = (target) => {
    \\const text = String(target);
    \\if (!__n_base || text.charAt(0) !== '/' || text.charAt(1) === '/') return text;
    \\if (text === __n_base || text.indexOf(__n_base + '/') === 0) return text;
    \\return __n_base + text;
    \\};
    \\let nav_timer = 0;
    \\const __n_delay = (options) => {
    \\if (typeof options === 'number') return options > 0 ? options : 0;
    \\if (!options || typeof options !== 'object') return 0;
    \\const wait = options.delay !== undefined ? options.delay : options.after;
    \\return typeof wait === 'number' && wait > 0 ? wait : 0;
    \\};
    \\const __n_navigate = (target, replace, options) => {
    \\if (target === null || target === undefined || typeof location === 'undefined') return;
    \\let url;
    \\try { url = new URL(__n_withBase(target), location.href); } catch (err) { return; }
    \\const wait = __n_delay(options);
    \\// The newest navigation is the one that happens: a queued delay is
    \\// dropped when another goto/redirect takes over, so a page cannot be sent
    \\// to two places at once.
    \\if (nav_timer) { clearTimeout(nav_timer); nav_timer = 0; }
    \\const run = () => {
    \\nav_timer = 0;
    \\const client = typeof window !== 'undefined' && window.Norsa ? window.Norsa.nav : null;
    \\if (typeof client === 'function') { client(url.href, replace === true); return; }
    \\if (replace) location.replace(url.href); else location.assign(url.href);
    \\};
    \\if (wait > 0) { nav_timer = setTimeout(run, wait); return; }
    \\run();
    \\};
    \\const __n_goto = (target, options) => __n_navigate(target, false, options);
    \\const __n_redirect = (target, options) => __n_navigate(target, true, options);
    \\// `ws(path, onMessage, onStatus?)` joins the server room at
    \\// `/_norsa/ws/<room>` (the path names the room) and returns a handle
    \\// with `send(data)` and `close()`. Objects are JSON-encoded on the way
    \\// out and parsed on the way in; strings pass through untouched.
    \\// Everything any client in the room sends is broadcast to the whole
    \\// room, the sender included, so a page renders its own messages through
    \\// the same callback as everyone else's. The socket reconnects with
    \\// backoff on its own; `onStatus` hears "open", "close" and "error".
    \\//
    \\// One socket serves each path per document: calling `ws()` again with
    \\// the same path replaces the callbacks instead of dialling twice, which
    \\// is what a layout script re-evaluating after client-side navigation
    \\// needs — the newest callback belongs to the live scope, the old one
    \\// would mutate a dead one. A full document unload closes every socket.
    \\// `send()` before the socket opens is queued (bounded) and flushed on
    \\// open, so dialling and sending in the same breath still delivers.
    \\const __n_ws_sockets = {};
    \\const __n_ws = (path, onMessage, onStatus) => {
    \\let url;
    \\try { url = new URL(String(path), location.href); } catch (err) { return { send: () => {}, close: () => {} }; }
    \\url.protocol = location.protocol === "https:" ? "wss:" : "ws:";
    \\const key = url.href;
    \\let entry = __n_ws_sockets[key];
    \\if (!entry) {
    \\entry = { socket: null, retry: 0, closed: false, onMessage: null, onStatus: null, queue: [] };
    \\__n_ws_sockets[key] = entry;
    \\const connect = () => {
    \\if (entry.closed) return;
    \\let socket;
    \\try { socket = new WebSocket(key); } catch (err) { return; }
    \\entry.socket = socket;
    \\socket.onopen = () => {
    \\entry.retry = 0;
    \\if (entry.onStatus) entry.onStatus("open");
    \\const pending = entry.queue;
    \\entry.queue = [];
    \\for (const payload of pending) { try { socket.send(payload); } catch (err) {} }
    \\};
    \\socket.onmessage = (event) => {
    \\let data = event.data;
    \\try { data = JSON.parse(event.data); } catch (err) {}
    \\if (entry.onMessage) entry.onMessage(data);
    \\};
    \\socket.onerror = () => { if (entry.onStatus) entry.onStatus("error"); };
    \\socket.onclose = () => {
    \\if (entry.onStatus) entry.onStatus("close");
    \\if (!entry.closed) setTimeout(connect, Math.min(30000, 500 * Math.pow(2, entry.retry++)));
    \\};
    \\};
    \\connect();
    \\addEventListener("pagehide", () => {
    \\entry.closed = true;
    \\if (entry.socket) { try { entry.socket.close(); } catch (err) {} }
    \\delete __n_ws_sockets[key];
    \\});
    \\}
    \\entry.onMessage = onMessage || null;
    \\entry.onStatus = onStatus || null;
    \\if (entry.socket && entry.socket.readyState === 1 && entry.onStatus) entry.onStatus("open");
    \\return {
    \\send: (data) => {
    \\if (entry.closed) return;
    \\const payload = typeof data === "string" ? data : JSON.stringify(data);
    \\if (entry.socket && entry.socket.readyState === 1) entry.socket.send(payload);
    \\else {
    \\if (entry.queue.length > 100) entry.queue.shift();
    \\entry.queue.push(payload);
    \\}
    \\},
    \\close: () => {
    \\entry.closed = true;
    \\if (entry.socket) entry.socket.close();
    \\delete __n_ws_sockets[key];
    \\},
    \\};
    \\};
    \\// Registered on the global object instead of the enclosing scope so a page
    \\// declaring its own `redirect` variable never breaks the whole script.
    \\if (typeof globalThis !== 'undefined') {
    \\globalThis.goto = __n_goto;
    \\globalThis.redirect = __n_redirect;
    \\globalThis.ws = __n_ws;
    \\globalThis.flush = __n.flush;
    \\globalThis.onMount = __n.onMount;
    \\globalThis.onDestroy = __n.onDestroy;
    \\// `formData()` is the fields submitted to a form action, or an empty
    \\// object on a plain page load, so a page can read it without guarding.
    \\// An action page's state blocks run inside the compiled script's `try`
    \\// block, so they publish the fields on `globalThis` for this scope.
    \\globalThis.__n_formData = {};
    \\globalThis.formData = () => (globalThis.__n_formData == null ? {} : globalThis.__n_formData);
    \\// `query(sql, params)` talks to the server's `POST /_norsa/query`,
    \\// which runs the SQL against Postgres and returns `{ rows }`. Synchronous
    \\// so a Norsa script can use its result like an ordinary value. Only
    \\// statements written literally in this project's sources are accepted:
    \\// the server holds that allowlist, so a value must arrive as a
    \\// `$1`-style parameter instead of being pasted into the SQL.
    \\globalThis.__norsaTxId = null;
    \\globalThis.__norsaPost = (payload) => {
    \\if (globalThis.__norsaQueryMissing) return null;
    \\const request = new XMLHttpRequest();
    \\request.open('POST', '/_norsa/query', false);
    \\request.setRequestHeader('content-type', 'application/json');
    \\const csrfMatch = document.cookie.match(/(?:^|; )norsa_csrf=([^;]+)/);
    \\if (csrfMatch) request.setRequestHeader('x-csrf-token', decodeURIComponent(csrfMatch[1]));
    \\request.send(JSON.stringify(payload));
    \\// A static host has no `/_norsa/query`: the browser gets 404 (or 405,
    \\// or a network failure as status 0). Treat that as "no rows" (null
    \\// here) instead of throwing, so the rest of the page script still
    \\// runs and the final `__n.flush()` applies the bindings (icons keep
    \\// their size). A real server error still throws, so a broken query
    \\// stays visible.
    \\if (request.status === 0 || request.status === 404 || request.status === 405) {
    \\globalThis.__norsaQueryMissing = true;
    \\return null;
    \\}
    \\if (request.status < 200 || request.status >= 400)
    \\throw new Error('database query failed (' + request.status + '): ' + request.responseText);
    \\return JSON.parse(request.responseText || '{}');
    \\};
    \\globalThis.query = (sql, params) => {
    \\const payload = { sql, params: params || [] };
    \\if (globalThis.__norsaTxId) payload.tx_id = globalThis.__norsaTxId;
    \\const parsed = globalThis.__norsaPost(payload);
    \\return parsed && parsed.rows ? parsed : { rows: [] };
    \\};
    \\// `tx(fn)` runs every `query()` inside `fn` on one pinned server
    \\// session: all of them commit together, or — if `fn` throws — none
    \\// do. Synchronous like `query()`, so it drops into form actions:
    \\// `tx(() => { query("INSERT … ($1)", [x]); query("UPDATE …"); });`
    \\// Inside a running transaction a nested `tx()` just runs `fn`.
    \\globalThis.tx = (fn) => {
    \\if (globalThis.__norsaTxId) return fn();
    \\const begun = globalThis.__norsaPost({ tx: 'begin' });
    \\const id = begun && begun.tx;
    \\if (!id) return fn();
    \\globalThis.__norsaTxId = id;
    \\try {
    \\const result = fn();
    \\globalThis.__norsaTxId = null;
    \\globalThis.__norsaPost({ tx: 'commit', tx_id: id });
    \\return result;
    \\} catch (error) {
    \\globalThis.__norsaTxId = null;
    \\globalThis.__norsaPost({ tx: 'rollback', tx_id: id });
    \\throw error;
    \\}
    \\};
    \\}
    \\// `mail(to, subject, body, html?)` asks the server to send an email.
    \\// Only calls written in this project's sources are accepted: the
    \\// server holds that allowlist, and the recipient must be a literal
    \\// there, so the browser can never pick an arbitrary address.
    \\globalThis.mail = (to, subject, body, html) => {
    \\const request = new XMLHttpRequest();
    \\request.open('POST', '/_norsa/mail', false);
    \\request.setRequestHeader('content-type', 'application/json');
    \\const csrfMatch = document.cookie.match(/(?:^|; )norsa_csrf=([^;]+)/);
    \\if (csrfMatch) request.setRequestHeader('x-csrf-token', decodeURIComponent(csrfMatch[1]));
    \\const args = [to, subject, body].map((v) => (v == null ? '' : String(v)));
    \\if (html != null && html !== '') args.push(String(html));
    \\request.send(JSON.stringify({ args }));
    \\if (request.status < 200 || request.status >= 400)
    \\throw new Error('mail failed (' + request.status + '): ' + request.responseText);
    \\return JSON.parse(request.responseText || '{}');
    \\};
    \\// `upload(file, fields?)` stores one file via `POST /_norsa/upload`
    \\// and returns `{ key, url, size, type }`. The server sniffs the type
    \\// (images and PDF only) and caps the size, so the browser cannot
    \\// choose how the file is served.
    \\globalThis.upload = (file, fields) => {
    \\if (!file) throw new Error('upload: no file');
    \\const data = new FormData();
    \\data.append('file', file, file.name || 'file');
    \\if (fields) for (const key in fields) data.append(key, fields[key]);
    \\const request = new XMLHttpRequest();
    \\request.open('POST', '/_norsa/upload', false);
    \\const csrfMatch = document.cookie.match(/(?:^|; )norsa_csrf=([^;]+)/);
    \\if (csrfMatch) request.setRequestHeader('x-csrf-token', decodeURIComponent(csrfMatch[1]));
    \\request.send(data);
    \\if (request.status < 200 || request.status >= 400)
    \\throw new Error('upload failed (' + request.status + '): ' + request.responseText);
    \\return JSON.parse(request.responseText || '{}');
    \\};
    \\// `validate(value, rules)` checks one value and returns
    \\// `{ ok, value, errors }`; `validateFields(values, schema)` checks a
    \\// whole form and returns `{ ok, values, errors: { field: message } }`.
    \\// Rules are plain objects: required, email, url, integer, number, min,
    \\// max, minValue, maxValue, oneOf, pattern, matches, custom. Strings are
    \\// trimmed first; empty optional values skip the other rules.
    \\const __ruleChecks = {
    \\required: (v) => (v !== null && v !== undefined && String(v).trim().length > 0) || 'This field is required',
    \\email: (v) => v === '' || /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(String(v)) || 'Enter a valid email address',
    \\url: (v) => v === '' || /^https?:\/\/[^\s]+$/.test(String(v)) || 'Enter a valid URL',
    \\integer: (v) => v === '' || /^-?\d+$/.test(String(v)) || 'Enter a whole number',
    \\number: (v) => v === '' || !isNaN(Number(v)) || 'Enter a number',
    \\min: (v, n) => v === '' || String(v).length >= n || ('Use at least ' + n + ' characters'),
    \\max: (v, n) => v === '' || String(v).length <= n || ('Use at most ' + n + ' characters'),
    \\minValue: (v, n) => v === '' || Number(v) >= n || ('Must be at least ' + n),
    \\maxValue: (v, n) => v === '' || Number(v) <= n || ('Must be at most ' + n),
    \\oneOf: (v, list) => v === '' || (list || []).indexOf(v) >= 0 || ('Choose one of: ' + (list || []).join(', ')),
    \\pattern: (v, re) => v === '' || (re instanceof RegExp ? re.test(String(v)) : new RegExp(String(re)).test(String(v))) || 'Invalid format',
    \\custom: (v, fn) => { const out = fn(v); return out === true || out === undefined ? true : (out ? String(out) : 'Invalid value'); }
    \\};
    \\globalThis.validate = (value, rules) => {
    \\const r = rules || {};
    \\let v = value;
    \\if (typeof v === 'string' && r.trim !== false) v = v.trim();
    \\if (r.number || r.integer) { if (v !== '' && v !== null && v !== undefined && !isNaN(Number(v))) v = Number(v); }
    \\const errors = [];
    \\for (const key in r) {
    \\if (key === 'trim' || key === 'matches' || !__ruleChecks[key]) continue;
    \\const out = __ruleChecks[key](v, r[key]);
    \\if (out !== true) errors.push(out);
    \\}
    \\return { ok: errors.length === 0, value: v, errors, message: errors[0] || '' };
    \\};
    \\globalThis.validateFields = (values, schema) => {
    \\const input = values || {}; const rules = schema || {};
    \\const out = {}; const errors = {};
    \\for (const field in rules) {
    \\const result = validate(input[field], rules[field]);
    \\out[field] = result.value;
    \\if (!result.ok) errors[field] = result.errors[0];
    \\}
    \\for (const field in rules) {
    \\const other = rules[field] && rules[field].matches;
    \\if (!other || errors[field]) continue;
    \\if (String(input[field]) !== String(input[other])) errors[field] = 'Does not match ' + other;
    \\}
    \\return { ok: Object.keys(errors).length === 0, values: out, errors };
    \\};
    \\// i18n: `setMessages({ en: {...}, bn: {...} })` registers catalogs,
    \\// `setLocale('bn')` switches (remembered in localStorage), and
    \\// `t('key', { name: 'x' })` looks a message up, falling back to `en`
    \\// and then to the key itself. `tp` picks `.one`/`.other` by count.
    \\globalThis.__norsaLocale = 'en';
    \\globalThis.__norsaMessages = {};
    \\globalThis.setMessages = (messages) => { globalThis.__norsaMessages = messages || {}; };
    \\globalThis.setLocale = (locale) => {
    \\globalThis.__norsaLocale = locale || 'en';
    \\try { localStorage.setItem('norsa_locale', globalThis.__norsaLocale); } catch (e) {}
    \\try { document.documentElement.lang = globalThis.__norsaLocale; } catch (e) {}
    \\return globalThis.__norsaLocale;
    \\};
    \\globalThis.getLocale = () => globalThis.__norsaLocale;
    \\globalThis.t = (key, params) => {
    \\const catalogs = globalThis.__norsaMessages || {};
    \\const lookup = (catalog) => (catalog && Object.prototype.hasOwnProperty.call(catalog, key) ? catalog[key] : null);
    \\let text = lookup(catalogs[globalThis.__norsaLocale || 'en']);
    \\if (text === null || text === undefined) text = lookup(catalogs.en);
    \\if (text === null || text === undefined) return key;
    \\if (params) for (const name in params) text = text.split('{' + name + '}').join(String(params[name]));
    \\return text;
    \\};
    \\globalThis.tp = (key, count, params) => t(key + (count === 1 ? '.one' : '.other'), Object.assign({ count: count }, params || {}));
    \\try {
    \\const stored = typeof localStorage !== 'undefined' ? localStorage.getItem('norsa_locale') : null;
    \\if (stored) {
    \\globalThis.__norsaLocale = stored;
    \\try { document.documentElement.lang = stored; } catch (e) {}
    \\}
    \\} catch (e) {}
    \\// `model(name, statements)` groups named SQL under one object:
    \\// const Orders = model("orders", { find: "SELECT ... WHERE id = $1" });
    \\// Orders.find(42).first   // -> row or null
    \\// Every method is parameterized and synchronous; the SQL text must be
    \\// written literally in the project sources, as the server allowlist
    \\// requires. Calls return { rows, first }.
    \\globalThis.model = (name, statements) => {
    \\const m = { name: name };
    \\for (const key in statements || {}) {
    \\const sql = typeof statements[key] === 'string' ? statements[key] : String((statements[key] || {}).sql || '');
    \\m[key] = (...params) => {
    \\const result = query(sql, params);
    \\const rows = result && result.rows ? result.rows : [];
    \\return { rows: rows, first: rows.length > 0 ? rows[0] : null };
    \\};
    \\}
    \\return m;
    \\};
    \\// `shrinkImage(file, maxSize)` scales an image down in the browser
    \\// (canvas) before upload, so large photos never leave the machine at
    \\// full size. Resolves with the original file when it already fits.
    \\globalThis.shrinkImage = (file, maxSize) => new Promise((resolve, reject) => {
    \\const limit = Number(maxSize) || 1024;
    \\const url = URL.createObjectURL(file);
    \\const image = new Image();
    \\image.onload = () => {
    \\const scale = Math.min(1, limit / Math.max(image.width, image.height));
    \\if (scale >= 1) { URL.revokeObjectURL(url); resolve(file); return; }
    \\const canvas = document.createElement('canvas');
    \\canvas.width = Math.max(1, Math.round(image.width * scale));
    \\canvas.height = Math.max(1, Math.round(image.height * scale));
    \\canvas.getContext('2d').drawImage(image, 0, 0, canvas.width, canvas.height);
    \\canvas.toBlob((blob) => {
    \\URL.revokeObjectURL(url);
    \\if (!blob) { reject(new Error('shrinkImage: could not encode the image')); return; }
    \\resolve(new File([blob], (file.name || 'image') + '.png', { type: 'image/png' }));
    \\}, 'image/png');
    \\};
    \\image.onerror = () => { URL.revokeObjectURL(url); reject(new Error('shrinkImage: not an image')); };
    \\image.src = url;
    \\});
    \\if (typeof window !== 'undefined') window.Norsa = Object.assign(window.Norsa || {}, { flush: __n.flush, goto: __n_goto, redirect: __n_redirect, ws: __n_ws, onDestroy: __n.onDestroy, onMount: __n.onMount, tx: globalThis.tx, validate: globalThis.validate, validateFields: globalThis.validateFields, t: globalThis.t, tp: globalThis.tp, setLocale: globalThis.setLocale, getLocale: globalThis.getLocale, setMessages: globalThis.setMessages, model: globalThis.model, shrinkImage: globalThis.shrinkImage });
;

// ───────────────────────────── compiler ─────────────────────────────

const Part = union(enum) {
    literal: []const u8,
    expression: []const u8,
    /// `urlMatch(…)` guarded value: produced only while the guard matches.
    guarded: Guarded,
};

const Guarded = struct {
    /// Raw source between the parentheses of `urlMatch(…)`.
    pattern: []const u8,
    parts: []Part,
};

const Block = struct {
    id: []const u8,
    branch: usize = 0,
    conds: std.ArrayList(?[]const u8),
    /// Branch index proven at compile time by a static condition, when any.
    static_taken: ?usize = null,
    /// Every condition so far evaluated statically to falsy, so a following
    /// `{:else}` is proven too. Cleared by the first unknown condition.
    static_exhausted: bool = false,
};

// ───────────────────── static evaluation (server pre-render) ─────────────────────
//
// The server never executes page JavaScript, so only a deliberately small,
// side-effect-free subset of expressions can be evaluated at compile time
// and pre-rendered into the markup: literals, identifiers bound to literal
// or `__norsaData`-derived initializers, member/index access, and the pure
// operators below. Anything else (calls, unknown identifiers, template
// literals with interpolation, optional chaining) returns null here and
// keeps today's client-side rendering — pre-rendering is an optimization,
// never a requirement, so the evaluator errs toward "dynamic".

const StaticEnv = std.StringHashMapUnmanaged(*const std.json.Value);

fn staticTruthy(v: std.json.Value) bool {
    return switch (v) {
        .null => false,
        .bool => |b| b,
        .integer => |n| n != 0,
        .float => |n| n != 0 and !std.math.isNan(n),
        .string => |s| s.len > 0,
        .number_string => |s| s.len > 0,
        .array, .object => true,
    };
}

fn staticToFloat(v: std.json.Value) ?f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// JS `String(v)` for the scalar cases the evaluator concatenates and
/// pre-fills. Containers return null (dynamic) except in `+` with a string,
/// where JS joins arrays — kept dynamic for safety.
fn staticToJsString(a: Allocator, v: std.json.Value) ?[]const u8 {
    return switch (v) {
        .null => "null",
        .bool => |b| if (b) "true" else "false",
        .integer => |n| std.fmt.allocPrint(a, "{d}", .{n}) catch null,
        .float => |n| blk: {
            if (std.math.isNan(n)) break :blk "NaN";
            if (std.math.isInf(n)) break :blk if (n > 0) "Infinity" else "-Infinity";
            if (n == @trunc(n) and @abs(n) < 1e15) break :blk std.fmt.allocPrint(a, "{d}", .{@as(i64, @intFromFloat(n))}) catch null;
            break :blk std.fmt.allocPrint(a, "{d}", .{n}) catch null;
        },
        .string => |s| s,
        .number_string => |s| s,
        .array, .object => null,
    };
}

const StaticEval = struct {
    a: Allocator,
    env: *const StaticEnv,
    src: []const u8,
    pos: usize = 0,

    fn skipWs(self: *StaticEval) void {
        while (self.pos < self.src.len and std.ascii.isWhitespace(self.src[self.pos])) self.pos += 1;
    }

    fn peek(self: *StaticEval) ?u8 {
        self.skipWs();
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn eat(self: *StaticEval, text: []const u8) bool {
        self.skipWs();
        if (std.mem.startsWith(u8, self.src[self.pos..], text)) {
            self.pos += text.len;
            return true;
        }
        return false;
    }

    fn parseExpr(self: *StaticEval) ?std.json.Value {
        return self.parseTernary();
    }

    fn parseTernary(self: *StaticEval) ?std.json.Value {
        const cond = (self.parseOr()) orelse return null;
        self.skipWs();
        if (self.pos < self.src.len and self.src[self.pos] == '?') {
            if (self.pos + 1 < self.src.len and (self.src[self.pos + 1] == '.' or self.src[self.pos + 1] == '?')) return null;
            self.pos += 1;
            const yes = (self.parseTernary()) orelse return null;
            self.skipWs();
            if (self.pos >= self.src.len or self.src[self.pos] != ':') return null;
            self.pos += 1;
            const no = (self.parseTernary()) orelse return null;
            return if (staticTruthy(cond)) yes else no;
        }
        return cond;
    }

    fn parseOr(self: *StaticEval) ?std.json.Value {
        var left = (self.parseAnd()) orelse return null;
        while (self.eat("||")) {
            const right = (self.parseAnd()) orelse return null;
            if (!staticTruthy(left)) left = right;
        }
        return left;
    }

    fn parseAnd(self: *StaticEval) ?std.json.Value {
        var left = (self.parseEquality()) orelse return null;
        while (self.eat("&&")) {
            const right = (self.parseEquality()) orelse return null;
            if (staticTruthy(left)) left = right;
        }
        return left;
    }

    fn strictEqual(a: std.json.Value, b: std.json.Value) ?bool {
        if (staticToFloat(a)) |x| {
            const y = staticToFloat(b) orelse return null;
            return x == y;
        }
        return switch (a) {
            .null => b == .null,
            .bool => |x| if (b == .bool) x == b.bool else null,
            .string => |x| if (b == .string) std.mem.eql(u8, x, b.string) else null,
            .integer, .float => null, // unreachable: numeric path returned above
            .number_string => null,
            .array, .object => null,
        };
    }

    fn parseEquality(self: *StaticEval) ?std.json.Value {
        var left = (self.parseRelational()) orelse return null;
        while (true) {
            self.skipWs();
            const op: enum { eq, ne, none } = blk: {
                if (self.eat("===")) break :blk .eq;
                if (self.eat("!==")) break :blk .ne;
                if (self.eat("==")) break :blk .eq;
                if (self.eat("!=")) break :blk .ne;
                break :blk .none;
            };
            if (op == .none) return left;
            const right = (self.parseRelational()) orelse return null;
            const eq = strictEqual(left, right) orelse return null;
            left = .{ .bool = if (op == .eq) eq else !eq };
        }
    }

    fn parseRelational(self: *StaticEval) ?std.json.Value {
        var left = (self.parseAdditive()) orelse return null;
        while (true) {
            self.skipWs();
            const op: enum { lt, le, gt, ge, none } = blk: {
                if (self.eat("<=")) break :blk .le;
                if (self.eat(">=")) break :blk .ge;
                if (self.eat("<")) break :blk .lt;
                if (self.eat(">")) break :blk .gt;
                break :blk .none;
            };
            if (op == .none) return left;
            const right = (self.parseAdditive()) orelse return null;
            const result: bool = blk2: {
                if (staticToFloat(left)) |x| {
                    const y = staticToFloat(right) orelse return null;
                    break :blk2 switch (op) {
                        .lt => x < y,
                        .le => x <= y,
                        .gt => x > y,
                        .ge => x >= y,
                        .none => unreachable,
                    };
                }
                if (left == .string and right == .string) {
                    const ord = std.mem.order(u8, left.string, right.string);
                    break :blk2 switch (op) {
                        .lt => ord == .lt,
                        .le => ord != .gt,
                        .gt => ord == .gt,
                        .ge => ord != .lt,
                        .none => unreachable,
                    };
                }
                return null;
            };
            left = .{ .bool = result };
        }
    }

    fn parseAdditive(self: *StaticEval) ?std.json.Value {
        var left = (self.parseMultiplicative()) orelse return null;
        while (true) {
            self.skipWs();
            if (self.pos >= self.src.len) return left;
            const c = self.src[self.pos];
            if (c != '+' and c != '-') return left;
            self.pos += 1;
            const right = (self.parseMultiplicative()) orelse return null;
            if (c == '+') {
                if (left == .string or right == .string) {
                    const ls = staticToJsString(self.a, left) orelse return null;
                    const rs = staticToJsString(self.a, right) orelse return null;
                    const joined = std.mem.concat(self.a, u8, &.{ ls, rs }) catch return null;
                    left = .{ .string = joined };
                    continue;
                }
                const x = staticToFloat(left) orelse return null;
                const y = staticToFloat(right) orelse return null;
                left = floatOrInt(x + y);
            } else {
                const x = staticToFloat(left) orelse return null;
                const y = staticToFloat(right) orelse return null;
                left = floatOrInt(x - y);
            }
        }
    }

    fn parseMultiplicative(self: *StaticEval) ?std.json.Value {
        var left = (self.parseUnary()) orelse return null;
        while (true) {
            self.skipWs();
            if (self.pos >= self.src.len) return left;
            const c = self.src[self.pos];
            if (c != '*' and c != '/' and c != '%') return left;
            // Not a call/comment context: `//` and `/*` never reach here as
            // operators in a binding expression worth evaluating.
            self.pos += 1;
            const right = (self.parseUnary()) orelse return null;
            const x = staticToFloat(left) orelse return null;
            const y = staticToFloat(right) orelse return null;
            left = floatOrInt(switch (c) {
                '*' => x * y,
                '/' => if (y == 0) return null else x / y,
                else => if (y == 0) return null else @mod(x, y),
            });
        }
    }

    fn floatOrInt(n: f64) std.json.Value {
        if (n == @trunc(n) and @abs(n) < 9.0e15 and !std.math.isNan(n) and !std.math.isInf(n))
            return .{ .integer = @intFromFloat(n) };
        return .{ .float = n };
    }

    fn parseUnary(self: *StaticEval) ?std.json.Value {
        self.skipWs();
        if (self.pos < self.src.len and self.src[self.pos] == '!') {
            if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '=') return self.parsePostfix();
            self.pos += 1;
            const v = (self.parseUnary()) orelse return null;
            return .{ .bool = !staticTruthy(v) };
        }
        if (self.pos < self.src.len and self.src[self.pos] == '-') {
            self.pos += 1;
            const v = (self.parseUnary()) orelse return null;
            const n = staticToFloat(v) orelse return null;
            return floatOrInt(-n);
        }
        return self.parsePostfix();
    }

    fn parsePostfix(self: *StaticEval) ?std.json.Value {
        var value = (self.parsePrimary()) orelse return null;
        while (true) {
            self.skipWs();
            if (self.pos >= self.src.len) return value;
            const c = self.src[self.pos];
            if (c == '.') {
                if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '.') return null;
                self.pos += 1;
                const name = self.parseIdent() orelse return null;
                value = memberOf(value, name) orelse return null;
            } else if (c == '[') {
                self.pos += 1;
                const key = (self.parseTernary()) orelse return null;
                self.skipWs();
                if (self.pos >= self.src.len or self.src[self.pos] != ']') return null;
                self.pos += 1;
                value = indexOf(value, key) orelse return null;
            } else if (c == '(') {
                return null; // calls are dynamic by definition here
            } else return value;
        }
    }

    fn memberOf(v: std.json.Value, name: []const u8) ?std.json.Value {
        if (v == .object) return v.object.get(name) orelse .null;
        if (v == .string and std.mem.eql(u8, name, "length")) return .{ .integer = @intCast(v.string.len) };
        if (v == .array and std.mem.eql(u8, name, "length")) return .{ .integer = @intCast(v.array.items.len) };
        return null;
    }

    fn indexOf(v: std.json.Value, key: std.json.Value) ?std.json.Value {
        if (staticToFloat(key)) |n| {
            if (n != @trunc(n)) return null;
            const idx: i64 = @intFromFloat(n);
            if (v == .array) {
                if (idx < 0 or idx >= @as(i64, @intCast(v.array.items.len))) return .null;
                return v.array.items[@intCast(idx)];
            }
            if (v == .string) {
                if (idx < 0 or idx >= @as(i64, @intCast(v.string.len))) return .null;
                return .{ .string = v.string[@intCast(idx)..][0..1] };
            }
            return null;
        }
        if (key == .string) return memberOf(v, key.string);
        return null;
    }

    fn parseIdent(self: *StaticEval) ?[]const u8 {
        self.skipWs();
        const start = self.pos;
        if (start >= self.src.len or !isIdentStart(self.src[start])) return null;
        self.pos += 1;
        while (self.pos < self.src.len and isIdentChar(self.src[self.pos])) self.pos += 1;
        return self.src[start..self.pos];
    }

    fn parsePrimary(self: *StaticEval) ?std.json.Value {
        self.skipWs();
        if (self.pos >= self.src.len) return null;
        const c = self.src[self.pos];
        if (c == '(') {
            self.pos += 1;
            const inner = (self.parseTernary()) orelse return null;
            self.skipWs();
            if (self.pos >= self.src.len or self.src[self.pos] != ')') return null;
            self.pos += 1;
            return inner;
        }
        if (c == '"' or c == '\'' or c == '`') return self.parseString();
        if (std.ascii.isDigit(c) or (c == '.' and self.pos + 1 < self.src.len and std.ascii.isDigit(self.src[self.pos + 1])))
            return self.parseNumber();
        if (c == '[') return self.parseArrayLiteral();
        if (c == '{') return self.parseObjectLiteral();
        if (isIdentStart(c)) {
            const name = self.parseIdent() orelse return null;
            if (std.mem.eql(u8, name, "true")) return .{ .bool = true };
            if (std.mem.eql(u8, name, "false")) return .{ .bool = false };
            if (std.mem.eql(u8, name, "null") or std.mem.eql(u8, name, "undefined")) return .null;
            const found = self.env.get(name) orelse return null;
            return found.*;
        }
        return null;
    }

    fn parseNumber(self: *StaticEval) ?std.json.Value {
        const start = self.pos;
        var saw_dot = false;
        var saw_exp = false;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (std.ascii.isDigit(c)) {
                self.pos += 1;
            } else if (c == '.' and !saw_dot and !saw_exp) {
                saw_dot = true;
                self.pos += 1;
            } else if ((c == 'e' or c == 'E') and !saw_exp) {
                saw_exp = true;
                self.pos += 1;
                if (self.pos < self.src.len and (self.src[self.pos] == '+' or self.src[self.pos] == '-')) self.pos += 1;
            } else break;
        }
        const text = self.src[start..self.pos];
        if (!saw_dot and !saw_exp) {
            if (std.fmt.parseInt(i64, text, 10)) |n| return .{ .integer = n } else |_| {}
        }
        const f = std.fmt.parseFloat(f64, text) catch return null;
        return floatOrInt(f);
    }

    fn parseString(self: *StaticEval) ?std.json.Value {
        const quote = self.src[self.pos];
        self.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            self.pos += 1;
            if (c == quote) return .{ .string = out.toOwnedSlice(self.a) catch return null };
            if (c == '\n' and quote != '`') return null;
            if (quote == '`' and c == '$' and self.pos < self.src.len and self.src[self.pos] == '{') return null;
            if (c != '\\') {
                out.append(self.a, c) catch return null;
                continue;
            }
            if (self.pos >= self.src.len) return null;
            const esc = self.src[self.pos];
            self.pos += 1;
            switch (esc) {
                'n' => out.append(self.a, '\n') catch return null,
                't' => out.append(self.a, '\t') catch return null,
                'r' => out.append(self.a, '\r') catch return null,
                '0' => out.append(self.a, 0) catch return null,
                'x' => {
                    if (self.pos + 2 > self.src.len) return null;
                    const hex = std.fmt.parseInt(u8, self.src[self.pos..][0..2], 16) catch return null;
                    self.pos += 2;
                    out.append(self.a, hex) catch return null;
                },
                'u' => {
                    if (self.pos < self.src.len and self.src[self.pos] == '{') return null;
                    if (self.pos + 4 > self.src.len) return null;
                    const cp = std.fmt.parseInt(u21, self.src[self.pos..][0..4], 16) catch return null;
                    self.pos += 4;
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &buf) catch return null;
                    out.appendSlice(self.a, buf[0..len]) catch return null;
                },
                '\n' => {},
                else => out.append(self.a, esc) catch return null,
            }
        }
        return null;
    }

    fn parseArrayLiteral(self: *StaticEval) ?std.json.Value {
        self.pos += 1; // [
        var items = std.json.Array.init(self.a);
        self.skipWs();
        if (self.pos < self.src.len and self.src[self.pos] == ']') {
            self.pos += 1;
            return .{ .array = items };
        }
        while (true) {
            const v = (self.parseTernary()) orelse return null;
            items.append(v) catch return null;
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == ',') {
                self.pos += 1;
                self.skipWs();
                if (self.pos < self.src.len and self.src[self.pos] == ']') {
                    self.pos += 1;
                    break;
                }
                continue;
            }
            if (self.pos < self.src.len and self.src[self.pos] == ']') {
                self.pos += 1;
                break;
            }
            return null;
        }
        return .{ .array = items };
    }

    fn parseObjectLiteral(self: *StaticEval) ?std.json.Value {
        self.pos += 1; // {
        var map: std.json.ObjectMap = .empty;
        self.skipWs();
        if (self.pos < self.src.len and self.src[self.pos] == '}') {
            self.pos += 1;
            return .{ .object = map };
        }
        while (true) {
            self.skipWs();
            if (self.pos >= self.src.len) return null;
            const c = self.src[self.pos];
            const key: []const u8 = blk: {
                if (c == '"' or c == '\'' or c == '`') {
                    const s = (self.parseString()) orelse return null;
                    break :blk s.string;
                }
                break :blk self.parseIdent() orelse return null;
            };
            self.skipWs();
            if (self.pos >= self.src.len or self.src[self.pos] != ':') return null;
            self.pos += 1;
            const v = (self.parseTernary()) orelse return null;
            map.put(self.a, key, v) catch return null;
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == ',') {
                self.pos += 1;
                self.skipWs();
                if (self.pos < self.src.len and self.src[self.pos] == '}') {
                    self.pos += 1;
                    break;
                }
                continue;
            }
            if (self.pos < self.src.len and self.src[self.pos] == '}') {
                self.pos += 1;
                break;
            }
            return null;
        }
        return .{ .object = map };
    }
};

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

fn evalStaticExpr(a: Allocator, env: *const StaticEnv, text: []const u8) ?std.json.Value {
    var ev = StaticEval{ .a = a, .env = env, .src = std.mem.trim(u8, text, " \t\r\n") };
    const value = ev.parseExpr() orelse return null;
    ev.skipWs();
    if (ev.pos != ev.src.len) return null;
    return value;
}

/// Scans initialized declarations (`const|let|var NAME = <expr>;`) in script
/// text and records those whose initializer evaluates statically against
/// the running environment — in source order, like execution. Captured
/// initializers stop at the first top-level semicolon (bracket/string
/// aware); anything unevaluable is skipped, never an error.
fn scanLiteralDecls(a: Allocator, env: *StaticEnv, src: []const u8) void {
    var i: usize = 0;
    while (i < src.len) {
        // Find the next declaration keyword at a word boundary.
        const kw_len: usize = blk: {
            if (startsWithAscii(src[i..], "const ") or startsWithAscii(src[i..], "const\t")) break :blk 6;
            if (startsWithAscii(src[i..], "let ") or startsWithAscii(src[i..], "let\t")) break :blk 4;
            if (startsWithAscii(src[i..], "var ") or startsWithAscii(src[i..], "var\t")) break :blk 4;
            i += 1;
            continue;
        };
        var pos = i + kw_len;
        while (pos < src.len and std.ascii.isWhitespace(src[pos])) pos += 1;
        const name_start = pos;
        // Every path below advances `i` past the keyword first: a malformed
        // declaration (destructuring, comparison, ...) must never respin.
        i = pos;
        if (pos >= src.len or !isIdentStart(src[pos])) continue;
        pos += 1;
        while (pos < src.len and isIdentChar(src[pos])) pos += 1;
        const name = src[name_start..pos];
        while (pos < src.len and std.ascii.isWhitespace(src[pos])) pos += 1;
        if (pos >= src.len or src[pos] != '=') continue;
        if (pos + 1 < src.len and (src[pos + 1] == '=' or src[pos + 1] == '>')) continue;
        pos += 1;
        i = pos;
        // Capture until top-level ';' (or a newline at depth 0 as ASI).
        const init_start = pos;
        var depth_paren: usize = 0;
        var depth_brack: usize = 0;
        var depth_brace: usize = 0;
        var quote: u8 = 0;
        var end: ?usize = null;
        var j = pos;
        while (j < src.len) {
            const c = src[j];
            if (quote != 0) {
                if (c == '\\') {
                    j += 2;
                    continue;
                }
                if (c == quote) quote = 0;
                j += 1;
                continue;
            }
            switch (c) {
                '"', '\'', '`' => quote = c,
                '(' => depth_paren += 1,
                ')' => if (depth_paren > 0) {
                    depth_paren -= 1;
                },
                '[' => depth_brack += 1,
                ']' => if (depth_brack > 0) {
                    depth_brack -= 1;
                },
                '{' => depth_brace += 1,
                '}' => if (depth_brace > 0) {
                    depth_brace -= 1;
                },
                ';' => if (depth_paren == 0 and depth_brack == 0 and depth_brace == 0) {
                    end = j;
                },
                else => {},
                '\n' => if (depth_paren == 0 and depth_brack == 0 and depth_brace == 0 and end == null) {
                    // ASI candidate: only stop if the initializer so far is
                    // complete (balanced and non-empty); the evaluator is
                    // the final judge either way.
                    const so_far = std.mem.trim(u8, src[init_start..j], " \t\r");
                    if (so_far.len > 0) end = j;
                },
            }
            if (end != null) break;
            j += 1;
        }
        const init_end = end orelse src.len;
        if (evalStaticExpr(a, env, src[init_start..init_end])) |value| {
            const holder = a.create(std.json.Value) catch continue;
            holder.* = value;
            env.put(a, name, holder) catch continue;
        }
        i = @max(init_end, i + 1);
    }
}

fn appendJsonValue(out: *std.ArrayList(u8), a: Allocator, v: std.json.Value) !void {
    switch (v) {
        .null => try out.appendSlice(a, "null"),
        .bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .integer => |n| try out.appendSlice(a, try std.fmt.allocPrint(a, "{d}", .{n})),
        .float => |n| try out.appendSlice(a, try std.fmt.allocPrint(a, "{d}", .{n})),
        .number_string => |s| try out.appendSlice(a, s),
        .string => |s| try appendJsonString(a, out, s),
        .array => |arr| {
            try out.append(a, '[');
            for (arr.items, 0..) |item, idx| {
                if (idx > 0) try out.append(a, ',');
                try appendJsonValue(out, a, item);
            }
            try out.append(a, ']');
        },
        .object => |obj| {
            try out.append(a, '{');
            var it = obj.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.append(a, ',');
                first = false;
                try appendJsonString(a, out, entry.key_ptr.*);
                try out.append(a, ':');
                try appendJsonValue(out, a, entry.value_ptr.*);
            }
            try out.append(a, '}');
        },
    }
}

/// Builds the static environment as JSON text: the seeded `__norsaData`
/// object (when given) plus every literal-initialized variable found in
/// `scripts` (layout, page, then component scripts, in execution order).
/// The compiler parses it back into its own arena (see compileAllocSeeded).
pub fn buildEnvJsonAlloc(allocator: Allocator, scripts: []const []const u8, seed_json: ?[]const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env: StaticEnv = .empty;
    if (seed_json) |seed| {
        if (std.json.parseFromSliceLeaky(std.json.Value, a, seed, .{})) |tree| {
            const holder = try a.create(std.json.Value);
            holder.* = tree;
            try env.put(a, "__norsaData", holder);
        } else |_| {}
    }
    for (scripts) |script| scanLiteralDecls(a, &env, script);

    var object: std.json.ObjectMap = .empty;
    var it = env.iterator();
    while (it.next()) |entry| try object.put(a, entry.key_ptr.*, entry.value_ptr.*.*);
    var out: std.ArrayList(u8) = .empty;
    try appendJsonValue(&out, a, .{ .object = object });
    return allocator.dupe(u8, out.items);
}

fn appendHtmlTextEscaped(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        else => try out.append(a, c),
    };
}

pub const Expr = struct { inner: []const u8, end: usize };

/// One text binding inside an `{#each}` body, recorded so server-rendered
/// clones can pre-fill it per item.
const RecText = struct { id: []const u8, expr: []const u8 };
/// One attribute binding inside an `{#each}` body; the emitted template
/// copy carries a `{{norsa:a<id>}}` token clones substitute their value for.
const RecAttr = struct { id: []const u8, parts: []const Part };
/// One `{#if}` chain inside an `{#each}` body, for clone branch reveal.
const RecIf = struct { id: []const u8, conds: []const ?[]const u8 };

const Compiler = struct {
    a: Allocator,
    html: std.ArrayList(u8) = .empty,
    js: std.ArrayList(u8) = .empty,
    next_id: *usize,
    blocks: std.ArrayList(Block) = .empty,
    /// Server-evaluation environment: seeded `__norsaData` and variables
    /// bound to literal initializers (plus loop item/index while cloning).
    env: StaticEnv = .empty,
    /// True while compiling an `{#each}` body: bindings are recorded so
    /// static iterations can be cloned with per-item values pre-filled.
    recording: bool = false,
    rec_text: std.ArrayList(RecText) = .empty,
    rec_attr: std.ArrayList(RecAttr) = .empty,
    rec_ifs: std.ArrayList(RecIf) = .empty,
    /// True while compiling inside a `{#each}` body: emitted ids must be
    /// prefixed with the runtime `prefix` parameter of the loop factory.
    each_prefix: bool = false,
    inst_seen: bool = false,
    /// Where the scan currently is, kept so a failure can report a position.
    at: usize = 0,

    fn run(self: *Compiler, source: []const u8) !void {
        var i: usize = 0;
        while (i < source.len) {
            self.at = i;
            const c = source[i];
            if (c == '<') {
                if (try self.instMarkerAt(source, i)) |end| {
                    i = end;
                } else {
                    i = try self.tagAt(source, i);
                }
            } else if (c == '{') {
                i = try self.braceAt(source, i);
            } else {
                try self.html.append(self.a, c);
                i += 1;
            }
        }
    }

    fn nextId(self: *Compiler, prefix: u8) ![]const u8 {
        self.next_id.* += 1;
        return std.fmt.allocPrint(self.a, "{c}{d}", .{ prefix, self.next_id.* });
    }

    fn emit(self: *Compiler, comptime fmt: []const u8, args: anytype) !void {
        const text = try std.fmt.allocPrint(self.a, fmt, args);
        try self.html.appendSlice(self.a, text);
    }

    fn emitJs(self: *Compiler, comptime fmt: []const u8, args: anytype) !void {
        const text = try std.fmt.allocPrint(self.a, fmt, args);
        try self.js.appendSlice(self.a, text);
    }

    /// How an id is written into the runtime JavaScript: plain at the top
    /// level, prefixed with the loop factory's `prefix` inside a `{#each}` body
    /// so every cloned instance registers its own markers.
    fn jsId(self: *Compiler, id: []const u8) ![]const u8 {
        if (self.each_prefix) return std.fmt.allocPrint(self.a, "prefix + '{s}'", .{id});
        return std.fmt.allocPrint(self.a, "'{s}'", .{id});
    }

    fn evalStatic(self: *Compiler, text: []const u8) ?std.json.Value {
        return evalStaticExpr(self.a, &self.env, text);
    }

    /// The text a static value pre-fills with, mirroring the runtime's
    /// `str()` (null/undefined render empty). Containers stay dynamic.
    fn staticText(self: *Compiler, v: std.json.Value) ?[]const u8 {
        return switch (v) {
            .null => "",
            .bool => |b| if (b) "true" else "false",
            .integer, .float, .string, .number_string => staticToJsString(self.a, v),
            .array, .object => null,
        };
    }

    /// The full value of a bound attribute when every part is static
    /// (guarded parts never are), else null.
    fn staticPartsText(self: *Compiler, parts: []const Part) ?[]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (parts) |part| switch (part) {
            .literal => out.appendSlice(self.a, part.literal) catch return null,
            .expression => |expr| {
                const v = self.evalStatic(expr) orelse return null;
                const text = self.staticText(v) orelse return null;
                out.appendSlice(self.a, text) catch return null;
            },
            .guarded => return null,
        };
        return out.toOwnedSlice(self.a) catch null;
    }

    // ── `{ … }` handling ──

    fn braceAt(self: *Compiler, source: []const u8, start: usize) !usize {
        self.at = start;
        if (startsWithAscii(source[start..], "{#if")) {
            if (start + "{#if".len >= source.len or !std.ascii.isWhitespace(source[start + "{#if".len]))
                return self.textBinding(source, start);
            const parsed = try readExpr(source, start);
            const condition = std.mem.trim(u8, parsed.inner["{#if".len - 1 ..], " \t\r\n");
            if (condition.len == 0) return error.MissingIfCondition;
            const id = try self.nextId('c');
            var block = Block{ .id = id, .conds = .empty };
            if (self.evalStatic(condition)) |v| {
                if (staticTruthy(v)) {
                    block.static_taken = 0;
                } else {
                    block.static_exhausted = true;
                }
            }
            // Branches ship hidden: the condition is normally only known once
            // the runtime flush runs, and a closed overlay must not be
            // visible (or readable) before that. A statically proven branch
            // ships visible instead; the flush sets the same state either
            // way, so hydration agrees.
            try self.emit("<span data-n-i=\"{s}.0\"{s}>", .{ id, if (block.static_taken == 0) " style=\"display:contents\"" else " style=\"display:none\"" });
            try self.blocks.append(self.a, block);
            try self.blocks.items[self.blocks.items.len - 1].conds.append(self.a, condition);
            return parsed.end;
        }
        if (startsWithAscii(source[start..], "{:else if")) {
            if (start + "{:else if".len >= source.len or !std.ascii.isWhitespace(source[start + "{:else if".len]))
                return error.UnsupportedBlock;
            const parsed = try readExpr(source, start);
            const condition = std.mem.trim(u8, parsed.inner["{:else if".len - 1 ..], " \t\r\n");
            if (condition.len == 0) return error.MissingIfCondition;
            try self.startBranch(condition);
            return parsed.end;
        }
        if (startsWithAscii(source[start..], "{:else}")) {
            try self.startBranch(null);
            return start + "{:else}".len;
        }
        if (startsWithAscii(source[start..], "{/if}")) {
            try self.endChain();
            return start + "{/if}".len;
        }
        if (startsWithAscii(source[start..], "{#each")) {
            if (start + "{#each".len >= source.len or !std.ascii.isWhitespace(source[start + "{#each".len]))
                return self.textBinding(source, start);
            const parsed = try readExpr(source, start);
            const header = std.mem.trim(u8, parsed.inner["{#each".len - 1 ..], " \t\r\n");
            const sep = std.mem.lastIndexOf(u8, header, " as ") orelse return error.MissingEachBinding;
            const expr = std.mem.trim(u8, header[0..sep], " \t\r\n");
            const binding = std.mem.trim(u8, header[sep + " as ".len ..], " \t\r\n");
            // Svelte-style keyed each: `{#each items as item (item.id)}`. The
            // key is optional and used only for readability here — `__n.each`
            // re-renders its children from the template on each flush anyway.
            const ident_end = std.mem.indexOfScalar(u8, binding, '(') orelse binding.len;
            const ident = std.mem.trim(u8, binding[0..ident_end], " \t\r\n");
            if (expr.len == 0) return error.MissingEachBinding;
            if (!isJsIdent(ident)) return error.BadEachBinding;
            const id = try self.nextId('L');
            try self.emit("<span data-n-each=\"{s}\" style=\"display:contents\"><template>", .{id});
            const saved_html = self.html;
            const saved_js = self.js;
            const saved_prefix = self.each_prefix;
            const saved_recording = self.recording;
            const saved_rec_text = self.rec_text;
            const saved_rec_attr = self.rec_attr;
            const saved_rec_ifs = self.rec_ifs;
            const saved_inst = self.inst_seen;
            self.html = .empty;
            self.js = .empty;
            self.each_prefix = true;
            self.recording = true;
            self.rec_text = .empty;
            self.rec_attr = .empty;
            self.rec_ifs = .empty;
            self.inst_seen = false;
            const body_end = try self.runEachBody(source, parsed.end);
            const body_html = self.html;
            const body_js = self.js;
            const rec_text = self.rec_text;
            const rec_attr = self.rec_attr;
            const rec_ifs = self.rec_ifs;
            self.html = saved_html;
            self.js = saved_js;
            self.each_prefix = saved_prefix;
            self.recording = saved_recording;
            self.rec_text = saved_rec_text;
            self.rec_attr = saved_rec_attr;
            self.rec_ifs = saved_rec_ifs;
            const saw_inst = self.inst_seen;
            self.inst_seen = saved_inst;
            try self.html.appendSlice(self.a, body_html.items);
            try self.html.appendSlice(self.a, "</template>");
            // Server-rendered clones: when the iterable evaluates statically
            // (seeded rows, literal arrays), one pre-filled copy per item
            // follows the template for first paint / no-JS readers. The
            // loop factory removes non-template children on its first run
            // and re-clones identically, so hydration agrees either way.
            if (!saw_inst) {
                if (self.evalStatic(expr)) |iterable| {
                    if (iterable == .array and iterable.array.items.len <= 200) {
                        try self.appendEachClones(&self.html, body_html.items, rec_text.items, rec_attr.items, rec_ifs.items, ident, iterable.array.items);
                    }
                }
            }
            try self.html.appendSlice(self.a, "</span>");
            try self.emitJs("__n.each({s}, () => ({s}), (prefix, {s}, __ni) => {{\n", .{ try self.jsId(id), expr, ident });
            try self.js.appendSlice(self.a, body_js.items);
            try self.js.appendSlice(self.a, "});\n");
            return body_end;
        }
        if (start + 1 < source.len and (source[start + 1] == '#' or source[start + 1] == ':' or source[start + 1] == '/'))
            return error.UnsupportedBlock;
        return self.textBinding(source, start);
    }

    /// Compiles the body of a `{#each}` up to its matching `{/each}`, into the
    /// swapped-out html/js buffers. Nested `{#each}` blocks recurse through
    /// `braceAt` and consume their own closer. The error set is explicit
    /// (`anyerror`) to break the inference cycle with `braceAt`.
    fn runEachBody(self: *Compiler, source: []const u8, start: usize) anyerror!usize {
        self.at = start;
        var i = start;
        while (i < source.len) {
            const c = source[i];
            if (c == '<') {
                if (try self.instMarkerAt(source, i)) |end| {
                    i = end;
                } else {
                    i = try self.tagAt(source, i);
                }
            } else if (c == '{') {
                if (startsWithAscii(source[i..], "{/each}")) return i + "{/each}".len;
                i = try self.braceAt(source, i);
            } else {
                try self.html.append(self.a, c);
                i += 1;
            }
        }
        return error.UnclosedEach;
    }

    /// Appends one pre-filled clone of an `{#each}` body per item: text
    /// bindings evaluated with the item bound, attribute tokens substituted,
    /// and statically-decided `{#if}` branches revealed. Anything that does
    /// not evaluate keeps the template's literal-only rendering (the
    /// runtime fills it on flush, as today).
    fn appendEachClones(self: *Compiler, out: *std.ArrayList(u8), body_html: []const u8, rec_text: []const RecText, rec_attr: []const RecAttr, rec_ifs: []const RecIf, ident: []const u8, items: []const std.json.Value) !void {
        const saved_item = self.env.get(ident);
        const saved_index = self.env.get("__ni");
        defer {
            if (saved_item) |p| {
                _ = self.env.put(self.a, ident, p) catch {};
            } else {
                _ = self.env.remove(ident);
            }
            if (saved_index) |p| {
                _ = self.env.put(self.a, "__ni", p) catch {};
            } else {
                _ = self.env.remove("__ni");
            }
        }
        for (items, 0..) |elem, idx| {
            _ = self.env.put(self.a, ident, &items[idx]) catch return;
            const idx_holder = try self.a.create(std.json.Value);
            idx_holder.* = .{ .integer = @intCast(idx) };
            _ = self.env.put(self.a, "__ni", idx_holder) catch return;
            _ = elem;

            var clone: []const u8 = body_html;
            for (rec_text) |rec| {
                const v = self.evalStatic(rec.expr) orelse continue;
                const text = self.staticText(v) orelse continue;
                const needle = try std.fmt.allocPrint(self.a, "<span data-n-t=\"{s}\">", .{rec.id});
                clone = try self.replacePrefilledText(clone, needle, text);
            }
            for (rec_attr) |rec| {
                const token = try std.fmt.allocPrint(self.a, "{{{{norsa:a{s}}}}}", .{rec.id});
                const value = self.staticPartsText(rec.parts) orelse literalsOnlyParts(self.a, rec.parts);
                var escaped: std.ArrayList(u8) = .empty;
                try appendAttrEscaped(self.a, &escaped, value);
                clone = try replaceOnceAlloc(self.a, clone, token, escaped.items);
            }
            for (rec_ifs) |rec| {
                var taken: ?usize = null;
                for (rec.conds, 0..) |cond, ci| {
                    if (cond) |expr| {
                        const v = self.evalStatic(expr) orelse break;
                        if (staticTruthy(v)) {
                            taken = ci;
                            break;
                        }
                    } else {
                        taken = ci;
                        break;
                    }
                }
                if (taken) |t| {
                    const needle = try std.fmt.allocPrint(self.a, "data-n-i=\"{s}.{d}\" style=\"display:none\"", .{ rec.id, t });
                    const repl = try std.fmt.allocPrint(self.a, "data-n-i=\"{s}.{d}\" style=\"display:contents\"", .{ rec.id, t });
                    clone = try replaceOnceAlloc(self.a, clone, needle, repl);
                }
            }
            try out.appendSlice(self.a, clone);
        }
    }

    /// Replaces the inner text of the first span matching `open_tag` with
    /// escaped `text` (used to pre-fill SSR clones).
    fn replacePrefilledText(self: *Compiler, haystack: []const u8, open_tag: []const u8, text: []const u8) ![]const u8 {
        const at = std.mem.indexOf(u8, haystack, open_tag) orelse return haystack;
        const after_open = at + open_tag.len;
        const close = std.mem.indexOfPos(u8, haystack, after_open, "</span>") orelse return haystack;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(self.a, haystack[0..after_open]);
        try appendHtmlTextEscaped(self.a, &out, text);
        try out.appendSlice(self.a, haystack[close..]);
        return out.toOwnedSlice(self.a);
    }

    fn textBinding(self: *Compiler, source: []const u8, start: usize) !usize {
        const parsed = try readExpr(source, start);
        if (parsed.inner.len == 0) {
            try self.html.appendSlice(self.a, source[start..parsed.end]);
            return parsed.end;
        }
        const id = try self.nextId('t');
        if (self.recording) try self.rec_text.append(self.a, .{ .id = id, .expr = parsed.inner });
        // Server pre-render: a statically evaluable expression ships with
        // its initial text already inside the span. The runtime flush
        // writes the same value, so hydration is invisible either way.
        if (self.evalStatic(parsed.inner)) |v| {
            if (self.staticText(v)) |text| {
                try self.emit("<span data-n-t=\"{s}\">", .{id});
                try appendHtmlTextEscaped(self.a, &self.html, text);
                try self.html.appendSlice(self.a, "</span>");
                try self.emitJs("__n.text({s}, () => ({s}));\n", .{ try self.jsId(id), parsed.inner });
                return parsed.end;
            }
        }
        try self.emit("<span data-n-t=\"{s}\"></span>", .{id});
        try self.emitJs("__n.text({s}, () => ({s}));\n", .{ try self.jsId(id), parsed.inner });
        return parsed.end;
    }

    fn currentBlock(self: *Compiler) !*Block {
        if (self.blocks.items.len == 0) return error.NoOpenIf;
        return &self.blocks.items[self.blocks.items.len - 1];
    }

    fn startBranch(self: *Compiler, condition: ?[]const u8) !void {
        const block = try self.currentBlock();
        if (condition == null and block.conds.items.len > 0 and block.conds.items[block.conds.items.len - 1] == null)
            return error.ElseAfterElse;
        try self.html.appendSlice(self.a, "</span>");
        block.branch += 1;
        var visible = false;
        if (block.static_taken == null and block.static_exhausted) {
            if (condition) |expr| {
                if (self.evalStatic(expr)) |v| {
                    if (staticTruthy(v)) {
                        block.static_taken = block.branch;
                        visible = true;
                    }
                    // known falsy: stays exhausted for a following {:else}
                } else {
                    block.static_exhausted = false;
                }
            } else {
                visible = true; // {:else} after an all-false static chain
            }
        }
        try self.emit("<span data-n-i=\"{s}.{d}\"{s}>", .{ block.id, block.branch, if (visible) " style=\"display:contents\"" else " style=\"display:none\"" });
        try block.conds.append(self.a, condition);
    }

    fn endChain(self: *Compiler) !void {
        const block = try self.currentBlock();
        if (self.recording) try self.rec_ifs.append(self.a, .{ .id = block.id, .conds = block.conds.items });
        try self.html.appendSlice(self.a, "</span>");
        try self.emitJs("__n.chain({s}, [", .{try self.jsId(block.id)});
        for (block.conds.items, 0..) |condition, index| {
            if (index > 0) try self.js.append(self.a, ',');
            if (condition) |expr|
                try self.emitJs("() => ({s})", .{expr})
            else
                try self.js.appendSlice(self.a, "null");
        }
        try self.js.appendSlice(self.a, "]);\n");
        _ = self.blocks.pop();
    }

    // ── markup handling ──

    /// A loop-instance marker emitted by template expansion for a
    /// component inside {#each} (see template.zig): carries the instance
    /// name and its IIFE body, base64 of a JSON pair. Emits the per-clone
    /// instantiation into the current JS stream (the loop factory when
    /// inside a body) and consumes the comment so it never reaches the DOM.
    fn instMarkerAt(self: *Compiler, source: []const u8, start: usize) !?usize {
        const prefix = "<!--norsa:inst:";
        if (!startsWithAscii(source[start..], prefix)) return null;
        const payload_start = start + prefix.len;
        const rel_end = std.mem.indexOf(u8, source[payload_start..], "-->") orelse return error.BadInstMarker;
        const payload_end = payload_start + rel_end;
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(source[payload_start..payload_end]) catch return error.BadInstMarker;
        const decoded = self.a.alloc(u8, decoded_len) catch return error.BadInstMarker;
        errdefer self.a.free(decoded);
        std.base64.standard.Decoder.decode(decoded, source[payload_start..payload_end]) catch return error.BadInstMarker;
        const parsed = std.json.parseFromSlice(std.json.Value, self.a, decoded, .{}) catch return error.BadInstMarker;
        defer parsed.deinit();
        if (parsed.value != .array or parsed.value.array.items.len != 2) return error.BadInstMarker;
        const inst_name = parsed.value.array.items[0].string;
        const body = parsed.value.array.items[1].string;
        try self.emitJs("const {s} = {s};\n", .{ inst_name, body });
        self.inst_seen = true;
        return payload_end + "-->".len;
    }

    fn tagAt(self: *Compiler, source: []const u8, start: usize) !usize {
        self.at = start;
        if (startsWithAscii(source[start..], "<!--")) {
            const end = if (std.mem.indexOf(u8, source[start + 4 ..], "-->")) |relative|
                start + 4 + relative + "-->".len
            else
                source.len;
            try self.html.appendSlice(self.a, source[start..end]);
            return end;
        }
        if (start + 1 >= source.len) {
            try self.html.append(self.a, '<');
            return start + 1;
        }
        const next = source[start + 1];
        if (next == '/' or next == '!' or next == '?') {
            const end = if (std.mem.indexOfScalarPos(u8, source, start + 1, '>')) |gt| gt + 1 else source.len;
            try self.html.appendSlice(self.a, source[start..end]);
            return end;
        }
        const tag = findOpenTag(source, start) orelse {
            try self.html.append(self.a, '<');
            return start + 1;
        };
        const name = source[start + 1 .. tag.name_end];
        if (isRawElement(name)) return self.copyRawElement(source, tag, name);
        if (std.ascii.eqlIgnoreCase(name, "title")) return self.compileTitle(source, tag);
        return self.compileTag(source, tag);
    }

    fn copyRawElement(self: *Compiler, source: []const u8, tag: OpenTag, name: []const u8) !usize {
        const end = findCloseTagEnd(source, tag.tag_end + 1, name) orelse source.len;
        try self.html.appendSlice(self.a, source[tag.start..end]);
        return end;
    }

    fn compileTitle(self: *Compiler, source: []const u8, tag: OpenTag) !usize {
        const close_start = indexOfCloseTag(source, tag.tag_end + 1, "title") orelse {
            try self.html.appendSlice(self.a, source[tag.start .. tag.tag_end + 1]);
            return tag.tag_end + 1;
        };
        const close_end = findCloseTagEnd(source, close_start, "title") orelse source.len;
        const inner = source[tag.tag_end + 1 .. close_start];
        if (std.mem.indexOf(u8, inner, "{") == null) {
            try self.html.appendSlice(self.a, source[tag.start..close_end]);
            return close_end;
        }
        const parts = try self.parseParts(inner);
        const id = try self.nextId('T');
        try self.html.appendSlice(self.a, source[tag.start..tag.tag_end]);
        try self.emit(" data-n-tt=\"{s}\">", .{id});
        var joined: std.ArrayList(u8) = .empty;
        var all_static = true;
        blk_loop: for (parts) |part| {
            switch (part) {
                .literal => try joined.appendSlice(self.a, part.literal),
                .expression => |expr| {
                    const v = self.evalStatic(expr) orelse {
                        all_static = false;
                        break :blk_loop;
                    };
                    const text = self.staticText(v) orelse {
                        all_static = false;
                        break :blk_loop;
                    };
                    try joined.appendSlice(self.a, text);
                },
                .guarded => {
                    all_static = false;
                    break :blk_loop;
                },
            }
        }
        if (all_static) {
            try appendHtmlTextEscaped(self.a, &self.html, joined.items);
        } else {
            for (parts) |part| switch (part) {
                .literal => try self.html.appendSlice(self.a, part.literal),
                .expression, .guarded => {},
            };
        }
        try self.emitJs("__n.title({s}, ", .{try self.jsId(id)});
        try self.appendPartsJs(parts);
        try self.js.appendSlice(self.a, ");\n");
        try self.html.appendSlice(self.a, source[close_start..close_end]);
        return close_end;
    }

    fn compileTag(self: *Compiler, source: []const u8, tag: OpenTag) !usize {
        const tag_name = std.mem.trim(u8, source[tag.start + 1 .. tag.name_end], " \t\r\n");
        const attrs = try parseAttributes(self.a, source, tag.name_end, tag.attrs_end);

        var directives: std.ArrayList(Directive) = .empty;
        var binding = false;
        var pending_guard: ?[]const u8 = null;
        for (attrs) |attr| {
            if (parseDirectiveName(attr.name)) |parsed| {
                binding = true;
                if (parsed.target) |target| {
                    try directives.append(self.a, .{
                        .target = target,
                        .guard = parsed.guard orelse pending_guard,
                        .value = attr.value,
                    });
                } else {
                    pending_guard = parsed.guard;
                }
                continue;
            }
            if (attr.value) |value| {
                if (std.mem.indexOf(u8, value, "{") != null) binding = true;
            }
        }
        if (!binding) {
            try self.html.appendSlice(self.a, source[tag.start .. tag.tag_end + 1]);
            return tag.tag_end + 1;
        }

        var marker_attrs: std.ArrayList([]const u8) = .empty;
        var marker_events: std.ArrayList([]const u8) = .empty;
        // Targets whose directives were already written into this tag.
        var written: std.ArrayList([]const u8) = .empty;

        try self.html.appendSlice(self.a, source[tag.start..tag.name_end]);
        for (attrs) |attr| {
            if (std.mem.startsWith(u8, attr.name, "bind:")) {
                try self.compileBind(tag_name, attrs, attr, &marker_attrs, &marker_events);
                continue;
            }
            if (parseDirectiveName(attr.name)) |parsed| {
                const target = parsed.target orelse continue;
                // A plain attribute of the same name carries the directives.
                if (attrByName(attrs, target) != null) continue;
                if (hasName(written.items, target)) continue;
                try written.append(self.a, target);
                const group = try self.groupDirectives(directives.items, target);
                const parts = try self.directiveParts(null, group);
                try self.emitBinding(target, parts, false, &marker_attrs);
                continue;
            }
            const group = try self.groupDirectives(directives.items, attr.name);
            if (group.len > 0 and !hasName(written.items, attr.name)) {
                try written.append(self.a, attr.name);
                const parts = try self.directiveParts(attr, group);
                try self.emitBinding(attr.name, parts, true, &marker_attrs);
                continue;
            }
            const value = attr.value orelse {
                try self.html.append(self.a, ' ');
                try self.html.appendSlice(self.a, source[attr.span_start..attr.span_end]);
                continue;
            };
            if (std.mem.indexOf(u8, value, "{") == null) {
                try self.html.append(self.a, ' ');
                try self.html.appendSlice(self.a, source[attr.span_start..attr.span_end]);
                continue;
            }
            if (attr.name.len > 2 and std.mem.startsWith(u8, attr.name, "on") and isSingleExpression(value)) {
                const id = try self.nextId('e');
                const event_name = try self.a.alloc(u8, attr.name.len - 2);
                for (attr.name[2..], 0..) |c, index| event_name[index] = std.ascii.toLower(c);
                try marker_events.append(self.a, id);
                try self.emitJs("__n.ev({s}, '{s}', () => ({s}));\n", .{ try self.jsId(id), event_name, value[1 .. value.len - 1] });
                continue;
            }
            try self.emitBinding(attr.name, try self.parseParts(value), false, &marker_attrs);
        }
        if (marker_attrs.items.len > 0) {
            const joined = try std.mem.join(self.a, " ", marker_attrs.items);
            try self.emit(" data-n-a=\"{s}\"", .{joined});
        }
        if (marker_events.items.len > 0) {
            const joined = try std.mem.join(self.a, " ", marker_events.items);
            try self.emit(" data-n-e=\"{s}\"", .{joined});
        }
        if (tag.self_closing) try self.html.appendSlice(self.a, " />") else try self.html.append(self.a, '>');
        return tag.tag_end + 1;
    }

    /// `bind:value={x}` and friends: a live property sync plus the DOM event
    /// that writes the element's state back into `x`. The expansion is the
    /// hand-written pattern (`value={x}` + `oninput={(event) => { x =
    /// event.target.value; }}`), with a property helper instead of the
    /// attribute so the live value survives after the user edits the field.
    /// Only plain identifiers are bound, and a handler written on the same
    /// element keeps running after the binding's listener (source order).
    fn compileBind(
        self: *Compiler,
        tag: []const u8,
        attrs: []const Attribute,
        attr: Attribute,
        marker_attrs: *std.ArrayList([]const u8),
        marker_events: *std.ArrayList([]const u8),
    ) !void {
        const target = attr.name["bind:".len..];
        const raw = attr.value orelse return error.BadBindTarget;
        if (!isSingleExpression(raw)) return error.BadBindTarget;
        const expr = std.mem.trim(u8, raw[1 .. raw.len - 1], " \t\r\n");
        if (!isJsIdent(expr)) return error.BadBindTarget;

        const input = std.mem.eql(u8, tag, "input");
        const type_attr = attrByName(attrs, "type");
        const input_type = if (type_attr) |ta| std.mem.trim(u8, ta.value orelse "", " \t\"'") else "";
        const numeric = std.mem.eql(u8, input_type, "number") or std.mem.eql(u8, input_type, "range");

        const Helpers = struct {
            fn prop(comp: *Compiler, markers: *std.ArrayList([]const u8), name: []const u8, body: []const u8) !void {
                const id = try comp.nextId('a');
                try markers.append(comp.a, id);
                try comp.emitJs("__n.prop({s}, '{s}', (el) => ({s}));\n", .{ try comp.jsId(id), name, body });
            }
            fn event(comp: *Compiler, markers: *std.ArrayList([]const u8), name: []const u8, handler: []const u8) !void {
                const id = try comp.nextId('e');
                try markers.append(comp.a, id);
                try comp.emitJs("__n.ev({s}, '{s}', () => {s});\n", .{ try comp.jsId(id), name, handler });
            }
        };

        if (std.mem.eql(u8, target, "this")) {
            const id = try self.nextId('a');
            try marker_attrs.append(self.a, id);
            try self.emitJs("__n.ref({s}, (el) => {{ {s} = el; }});\n", .{ try self.jsId(id), expr });
            return;
        }
        if (std.mem.eql(u8, target, "value")) {
            if (!input and !std.mem.eql(u8, tag, "textarea") and !std.mem.eql(u8, tag, "select")) return error.BadBindTarget;
            if (input and (std.mem.eql(u8, input_type, "checkbox") or std.mem.eql(u8, input_type, "radio"))) return error.BadBindTarget;
            const a = self.a;
            try Helpers.prop(self, marker_attrs, "value", expr);
            if (numeric) {
                try Helpers.event(self, marker_events, "input", try std.fmt.allocPrint(a, "(event) => {{ {s} = event.target.valueAsNumber; }}", .{expr}));
            } else if (std.mem.eql(u8, tag, "select")) {
                try Helpers.event(self, marker_events, "input", try std.fmt.allocPrint(a, "(event) => {{ {s} = event.target.multiple ? Array.from(event.target.selectedOptions).map((option) => option.value) : event.target.value; }}", .{expr}));
            } else {
                try Helpers.event(self, marker_events, "input", try std.fmt.allocPrint(a, "(event) => {{ {s} = event.target.value; }}", .{expr}));
            }
            return;
        }
        if (std.mem.eql(u8, target, "checked")) {
            if (!input) return error.BadBindTarget;
            try Helpers.prop(self, marker_attrs, "checked", expr);
            try Helpers.event(self, marker_events, "change", try std.fmt.allocPrint(self.a, "(event) => {{ {s} = event.target.checked; }}", .{expr}));
            return;
        }
        if (std.mem.eql(u8, target, "group")) {
            if (!input) return error.BadBindTarget;
            if (std.mem.eql(u8, input_type, "radio")) {
                try Helpers.prop(self, marker_attrs, "checked", try std.fmt.allocPrint(self.a, "el.value === {s}", .{expr}));
                try Helpers.event(self, marker_events, "change", try std.fmt.allocPrint(self.a, "(event) => {{ if (event.target.checked) {s} = event.target.value; }}", .{expr}));
                return;
            }
            if (std.mem.eql(u8, input_type, "checkbox")) {
                try Helpers.prop(self, marker_attrs, "checked", try std.fmt.allocPrint(self.a, "Array.isArray({s}) && {s}.indexOf(el.value) >= 0", .{ expr, expr }));
                try Helpers.event(self, marker_events, "change", try std.fmt.allocPrint(self.a, "(event) => {{ const value = event.target.value; const list = Array.isArray({s}) ? {s} : []; {s} = event.target.checked ? (list.indexOf(value) >= 0 ? list : list.concat([value])) : list.filter((item) => item !== value); }}", .{ expr, expr, expr }));
                return;
            }
            return error.BadBindTarget;
        }
        if (std.mem.eql(u8, target, "files")) {
            if (!input or !std.mem.eql(u8, input_type, "file")) return error.BadBindTarget;
            // input.files is read-only: only the DOM-to-state direction exists.
            try Helpers.event(self, marker_events, "change", try std.fmt.allocPrint(self.a, "(event) => {{ {s} = event.target.files; }}", .{expr}));
            return;
        }
        if (std.mem.eql(u8, target, "open")) {
            if (std.mem.eql(u8, tag, "details")) {
                try Helpers.prop(self, marker_attrs, "open", expr);
                try Helpers.event(self, marker_events, "toggle", try std.fmt.allocPrint(self.a, "(event) => {{ {s} = event.target.open; }}", .{expr}));
                return;
            }
            if (std.mem.eql(u8, tag, "dialog")) {
                try Helpers.prop(self, marker_attrs, "open", expr);
                try Helpers.event(self, marker_events, "close", try std.fmt.allocPrint(self.a, "(event) => {{ {s} = event.target.open; }}", .{expr}));
                return;
            }
            return error.BadBindTarget;
        }
        return error.BadBindTarget;
    }

    /// Registers a bound attribute: marker id, update JavaScript and whatever
    /// literal value already belongs in the markup. `static_present` keeps an
    /// explicitly written (but empty) attribute such as `class=""` in place.
    fn emitBinding(self: *Compiler, name: []const u8, parts: []const Part, static_present: bool, marker_attrs: *std.ArrayList([]const u8)) !void {
        const id = try self.nextId('a');
        try marker_attrs.append(self.a, id);
        try self.emitJs("__n.attr({s}, ", .{try self.jsId(id)});
        try appendJsonString(self.a, &self.js, name);
        try self.js.appendSlice(self.a, ", ");
        try self.appendPartsJs(parts);
        try self.js.appendSlice(self.a, ");\n");
        var literals: std.ArrayList(u8) = .empty;
        for (parts) |part| switch (part) {
            .literal => try literals.appendSlice(self.a, part.literal),
            .expression, .guarded => {},
        };
        if (self.each_prefix) {
            // Template copy: literal text plus a per-binding token the SSR
            // clones substitute their computed value for (see braceAt). The
            // runtime overwrites the attribute on flush either way.
            if (self.recording) try self.rec_attr.append(self.a, .{ .id = id, .parts = parts });
            try self.html.append(self.a, ' ');
            try self.html.appendSlice(self.a, name);
            try self.html.appendSlice(self.a, "=\"");
            try appendAttrEscaped(self.a, &self.html, literals.items);
            try self.emit("{{{{norsa:a{s}}}}}", .{id});
            try self.html.append(self.a, '"');
            return;
        }
        if (self.staticPartsText(parts)) |computed| {
            // Fully static value: ship it whole instead of literals-only.
            if (computed.len > 0 or static_present) {
                try self.html.append(self.a, ' ');
                try self.html.appendSlice(self.a, name);
                try self.html.appendSlice(self.a, "=\"");
                try appendAttrEscaped(self.a, &self.html, computed);
                try self.html.append(self.a, '"');
            }
            return;
        }
        if (literals.items.len > 0 or static_present) {
            try self.html.append(self.a, ' ');
            try self.html.appendSlice(self.a, name);
            try self.html.appendSlice(self.a, "=\"");
            try appendAttrEscaped(self.a, &self.html, literals.items);
            try self.html.append(self.a, '"');
        }
    }

    fn groupDirectives(self: *Compiler, directives: []const Directive, target: []const u8) ![]const Directive {
        var group: std.ArrayList(Directive) = .empty;
        for (directives) |directive| {
            if (std.mem.eql(u8, directive.target, target)) try group.append(self.a, directive);
        }
        return try group.toOwnedSlice(self.a);
    }

    /// Parts of a bound attribute: the plain attribute value (when the tag has
    /// one) followed by every directive targeting that name.
    fn directiveParts(self: *Compiler, static: ?Attribute, group: []const Directive) ![]Part {
        var parts: std.ArrayList(Part) = .empty;
        if (static) |attr| {
            const static_parts = try self.parseParts(attr.value orelse "");
            // An explicitly written `class=""` must survive as a literal so
            // the attribute stays in the markup and in the joined value.
            if (static_parts.len == 0)
                try parts.append(self.a, .{ .literal = "" })
            else
                try parts.appendSlice(self.a, static_parts);
        }
        for (group) |directive| {
            const value_parts = try self.parseParts(directive.value orelse "");
            if (directive.guard) |guard| {
                try parts.append(self.a, .{ .guarded = .{ .pattern = guard, .parts = value_parts } });
            } else {
                try parts.appendSlice(self.a, value_parts);
            }
        }
        return try parts.toOwnedSlice(self.a);
    }

    fn parseParts(self: *Compiler, value: []const u8) ![]Part {
        var parts: std.ArrayList(Part) = .empty;
        var literal_start: usize = 0;
        var i: usize = 0;
        while (i < value.len) {
            if (value[i] != '{') {
                i += 1;
                continue;
            }
            const parsed = try readExpr(value, i);
            if (parsed.inner.len == 0) {
                i = parsed.end;
                continue;
            }
            if (i > literal_start) try parts.append(self.a, .{ .literal = value[literal_start..i] });
            try parts.append(self.a, .{ .expression = parsed.inner });
            i = parsed.end;
            literal_start = i;
        }
        if (literal_start < value.len) try parts.append(self.a, .{ .literal = value[literal_start..] });
        return try parts.toOwnedSlice(self.a);
    }

    fn appendPartsJs(self: *Compiler, parts: []const Part) !void {
        try self.js.append(self.a, '[');
        for (parts, 0..) |part, index| {
            if (index > 0) try self.js.append(self.a, ',');
            switch (part) {
                .literal => try appendJsonString(self.a, &self.js, part.literal),
                .expression => try self.emitJs("() => ({s})", .{part.expression}),
                .guarded => try self.appendGuardedPartJs(part.guarded),
            }
        }
        try self.js.append(self.a, ']');
    }

    /// `(el) => (__n.urlMatch(pattern, el) ? <value> : null)`: the value is
    /// only produced when the url guard matches, otherwise the attribute is
    /// dropped from the element.
    fn appendGuardedPartJs(self: *Compiler, guarded: Guarded) !void {
        try self.js.appendSlice(self.a, "(el) => (__n.urlMatch(");
        try self.appendPatternJs(guarded.pattern);
        try self.js.appendSlice(self.a, ", el) ? ");
        try self.appendGuardedValueJs(guarded.parts);
        try self.js.appendSlice(self.a, " : null)");
    }

    /// The `urlMatch(…)` argument as JavaScript: an empty or quoted source is
    /// a plain string, anything else is passed through as an expression.
    fn appendPatternJs(self: *Compiler, pattern: []const u8) !void {
        const trimmed = std.mem.trim(u8, pattern, " \t\r\n");
        if (trimmed.len == 0) {
            try self.js.appendSlice(self.a, "\"\"");
            return;
        }
        const quote = trimmed[0];
        if ((quote == '"' or quote == '\'' or quote == '`') and trimmed.len >= 2 and trimmed[trimmed.len - 1] == quote) {
            const inner = trimmed[1 .. trimmed.len - 1];
            const interpolated = quote == '`' and std.mem.indexOf(u8, inner, "${") != null;
            if (!interpolated) {
                try appendJsonString(self.a, &self.js, inner);
                return;
            }
        }
        try self.js.appendSlice(self.a, trimmed);
    }

    /// The guarded value: a single part stays inline, anything richer reuses
    /// the runtime join so `null` parts render as an empty string. The error
    /// set is explicit to break the inference cycle with `appendGuardedPartJs`.
    fn appendGuardedValueJs(self: *Compiler, parts: []const Part) anyerror!void {
        if (parts.len == 0) {
            try self.js.appendSlice(self.a, "\"\"");
            return;
        }
        if (parts.len == 1) {
            switch (parts[0]) {
                .literal => try appendJsonString(self.a, &self.js, parts[0].literal),
                .expression => try self.emitJs("({s})", .{parts[0].expression}),
                .guarded => try self.appendGuardedPartJs(parts[0].guarded),
            }
            return;
        }
        try self.js.appendSlice(self.a, "__n.join(");
        try self.appendPartsJs(parts);
        try self.js.appendSlice(self.a, ", el)");
    }
};

// ───────────────────────────── shared parsing ─────────────────────────────

pub const OpenTag = struct {
    start: usize,
    name_end: usize,
    /// Index of the `>` that closes the tag.
    tag_end: usize,
    /// Byte range holding the attributes (excludes the tag name, the trailing
    /// `/` of a self closing tag and surrounding whitespace).
    attrs_end: usize,
    self_closing: bool,
};

pub fn findOpenTag(source: []const u8, from: usize) ?OpenTag {
    var i = from;
    while (i < source.len) {
        const lt = std.mem.indexOfScalarPos(u8, source, i, '<') orelse return null;
        if (startsWithAscii(source[lt..], "<!--")) {
            // Skip the whole comment: a tag or marker written inside it is
            // still part of the comment, not a real element.
            i = if (std.mem.indexOf(u8, source[lt + 4 ..], "-->")) |relative|
                lt + 4 + relative + 3
            else
                source.len;
            continue;
        }
        if (lt + 1 >= source.len or !std.ascii.isAlphabetic(source[lt + 1])) {
            i = lt + 1;
            continue;
        }
        var name_end = lt + 1;
        while (name_end < source.len and isNameChar(source[name_end])) name_end += 1;
        const tag_end = findTagEnd(source, name_end) orelse return null;
        var cursor = tag_end;
        while (cursor > name_end and std.ascii.isWhitespace(source[cursor - 1])) cursor -= 1;
        const self_closing = cursor > name_end and source[cursor - 1] == '/';
        return .{
            .start = lt,
            .name_end = name_end,
            .tag_end = tag_end,
            .attrs_end = if (self_closing) cursor - 1 else tag_end,
            .self_closing = self_closing,
        };
    }
    return null;
}

pub const Attribute = struct {
    name: []const u8,
    /// Inner value with the surrounding quotes removed; null for a valueless
    /// attribute.
    value: ?[]const u8,
    span_start: usize,
    span_end: usize,
};

pub fn parseAttributes(allocator: Allocator, source: []const u8, from: usize, until: usize) ![]Attribute {
    var list: std.ArrayList(Attribute) = .empty;
    var i = from;
    while (i < until) {
        while (i < until and std.ascii.isWhitespace(source[i])) i += 1;
        if (i >= until) break;
        const name_start = i;
        while (i < until and !std.ascii.isWhitespace(source[i]) and source[i] != '=' and source[i] != '>') {
            // `/` only ends a name when it closes the tag, so a pattern like
            // `urlMatch(`about/test`)` stays a single attribute.
            if (source[i] == '/' and closesTagAt(source, i, until)) break;
            i += 1;
        }
        if (i == name_start) {
            i += 1;
            continue;
        }
        const name = source[name_start..i];
        var span_end = i;
        var j = i;
        while (j < until and std.ascii.isWhitespace(source[j])) j += 1;
        if (j < until and source[j] == '=') {
            j += 1;
            while (j < until and std.ascii.isWhitespace(source[j])) j += 1;
            var value: []const u8 = "";
            if (j < until and (source[j] == '"' or source[j] == '\'' or source[j] == '`')) {
                const quote = source[j];
                j += 1;
                const value_start = j;
                while (j < until and source[j] != quote) j += 1;
                value = source[value_start..j];
                if (j < until) j += 1;
            } else if (j < until and source[j] == '{') {
                // A binding is one balanced expression, so an inline handler
                // like `onclick={()=> go("/x")}` keeps the `>` of `=>` and its
                // quotes instead of being cut short.
                const parsed = readExpr(source, j) catch null;
                if (parsed) |expr| {
                    if (expr.end <= until) {
                        value = source[j..expr.end];
                        j = expr.end;
                    }
                }
                if (value.len == 0) {
                    const value_start = j;
                    while (j < until and !std.ascii.isWhitespace(source[j]) and source[j] != '>') j += 1;
                    value = source[value_start..j];
                }
            } else {
                const value_start = j;
                while (j < until and !std.ascii.isWhitespace(source[j]) and source[j] != '>') j += 1;
                value = source[value_start..j];
            }
            span_end = j;
            // Quotes written into markup by the component attribute merger come
            // back as `&quot;`; decode them so the expression stays valid JS.
            if (std.mem.indexOf(u8, value, "&quot;") != null) value = try decodeQuotes(allocator, value);
            try list.append(allocator, .{ .name = name, .value = value, .span_start = name_start, .span_end = span_end });
        } else {
            try list.append(allocator, .{ .name = name, .value = null, .span_start = name_start, .span_end = span_end });
        }
        i = if (span_end > i) span_end else i;
    }
    return try list.toOwnedSlice(allocator);
}

/// The component attribute merger writes `"` into markup as `&quot;`; decoding
/// it while reading keeps a binding expression such as
/// `onclick={()=> go("/x")}` intact.
fn decodeQuotes(allocator: Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < value.len) {
        if (i + 6 <= value.len and std.mem.eql(u8, value[i .. i + 6], "&quot;")) {
            try out.append(allocator, '"');
            i += 6;
            continue;
        }
        try out.append(allocator, value[i]);
        i += 1;
    }
    return try out.toOwnedSlice(allocator);
}

/// True when the `/` at `at` is the self closing slash of a tag rather than a
/// character inside an attribute name.
fn closesTagAt(source: []const u8, at: usize, until: usize) bool {
    var j = at + 1;
    while (j < until and std.ascii.isWhitespace(source[j])) j += 1;
    return j >= until or source[j] == '>';
}

/// Index of the `>` that closes the tag starting at `from`, honouring quoted
/// attribute values and `{ … }` bindings that may contain `>`.
pub fn findTagEnd(source: []const u8, from: usize) ?usize {
    var i = from;
    var quote: u8 = 0;
    var depth: usize = 0;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        switch (c) {
            '\'', '"', '`' => quote = c,
            '{' => depth += 1,
            '}' => {
                if (depth > 0) depth -= 1;
            },
            '>' => {
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

/// A `urlMatch(…)` or `:attr` attribute name.
const DirectiveName = struct {
    /// Source between the parentheses of `urlMatch(…)`, null when the name
    /// carries no guard of its own.
    guard: ?[]const u8,
    /// Attribute the directive drives; null for a bare `urlMatch(…)` that only
    /// guards the `:attr` names following it.
    target: ?[]const u8,
};

/// An attribute directive collected from one tag.
const Directive = struct {
    target: []const u8,
    /// `urlMatch(…)` argument source, null when no guard applies.
    guard: ?[]const u8,
    /// Attribute value with the quotes removed; null when written without one.
    value: ?[]const u8,
};

/// Recognises `:class` (no guard), `urlMatch():class` (guard the element's
/// `href`), `urlMatch(`test2`):class` (guard the last url segment) and a bare
/// `urlMatch(…)` that guards every `:attr` written after it.
fn parseDirectiveName(name: []const u8) ?DirectiveName {
    if (name.len > 1 and name[0] == ':') return .{ .guard = null, .target = name[1..] };
    const prefix = "urlMatch(";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const close = matchParen(name, prefix.len) orelse return null;
    const rest = name[close + 1 ..];
    if (rest.len == 0) return .{ .guard = name[prefix.len..close], .target = null };
    if (rest.len > 1 and rest[0] == ':') return .{ .guard = name[prefix.len..close], .target = rest[1..] };
    return null;
}

/// Index of the `)` closing the parenthesis opened at `open`, honouring quoted
/// patterns such as `urlMatch(`a)b`)`.
fn matchParen(source: []const u8, open: usize) ?usize {
    var quote: u8 = 0;
    var i = open;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '\'' or c == '"' or c == '`') {
            quote = c;
            continue;
        }
        if (c == ')') return i;
    }
    return null;
}

fn attrByName(attrs: []const Attribute, name: []const u8) ?Attribute {
    for (attrs) |attr| if (std.mem.eql(u8, attr.name, name)) return attr;
    return null;
}

fn hasName(names: []const []const u8, name: []const u8) bool {
    for (names) |existing| if (std.mem.eql(u8, existing, name)) return true;
    return false;
}

fn findCloseTagEnd(source: []const u8, from: usize, name: []const u8) ?usize {
    var i = from;
    while (i < source.len) {
        const lt = std.mem.indexOfScalarPos(u8, source, i, '<') orelse return null;
        if (isCloseTagAt(source, lt, name)) {
            const after_name = lt + 2 + name.len;
            const gt = std.mem.indexOfScalarPos(u8, source, after_name, '>') orelse return source.len;
            return gt + 1;
        }
        i = lt + 1;
    }
    return null;
}

fn indexOfCloseTag(source: []const u8, from: usize, name: []const u8) ?usize {
    var i = from;
    while (i < source.len) {
        const lt = std.mem.indexOfScalarPos(u8, source, i, '<') orelse return null;
        if (isCloseTagAt(source, lt, name)) return lt;
        i = lt + 1;
    }
    return null;
}

fn isCloseTagAt(source: []const u8, at: usize, name: []const u8) bool {
    if (at + 2 + name.len > source.len) return false;
    if (source[at] != '<' or source[at + 1] != '/') return false;
    if (!std.ascii.eqlIgnoreCase(source[at + 2 .. at + 2 + name.len], name)) return false;
    const after = at + 2 + name.len;
    return after >= source.len or source[after] == '>' or std.ascii.isWhitespace(source[after]);
}

/// Reads the expression of a `{ … }` starting at `start`, skipping strings and
/// nested braces. Returns the inner text and the index just past the `}`.
/// Replaces the first occurrence of `needle` in `haystack`. Absent needle
/// returns the haystack unchanged (arena-owned by the caller either way).
fn replaceOnceAlloc(a: Allocator, haystack: []const u8, needle: []const u8, replacement: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, haystack, needle) orelse return haystack;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, haystack[0..at]);
    try out.appendSlice(a, replacement);
    try out.appendSlice(a, haystack[at + needle.len ..]);
    return out.toOwnedSlice(a);
}

fn literalsOnlyParts(a: Allocator, parts: []const Part) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (parts) |part| {
        if (part == .literal) out.appendSlice(a, part.literal) catch return "";
    }
    return out.toOwnedSlice(a) catch "";
}

pub fn readExpr(source: []const u8, start: usize) !Expr {
    if (start >= source.len or source[start] != '{') return error.NotABinding;
    var depth: usize = 1;
    var quote: u8 = 0;
    var i = start + 1;
    while (i < source.len) {
        const c = source[i];
        if (quote != 0) {
            if (c == '\\' and i + 1 < source.len) {
                i += 2;
                continue;
            }
            if (c == quote) quote = 0;
            i += 1;
            continue;
        }
        switch (c) {
            '\'', '"', '`' => {
                quote = c;
                i += 1;
            },
            '{' => {
                depth += 1;
                i += 1;
            },
            '}' => {
                depth -= 1;
                if (depth == 0) return .{ .inner = source[start + 1 .. i], .end = i + 1 };
                i += 1;
            },
            else => i += 1,
        }
    }
    return error.UnclosedBinding;
}

fn isSingleExpression(value: []const u8) bool {
    if (value.len < 2 or value[0] != '{') return false;
    const parsed = readExpr(value, 0) catch return false;
    return parsed.end == value.len;
}

fn isJsIdent(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_' and name[0] != '$') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '$') return false;
    }
    return true;
}

fn isRawElement(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "script") or
        std.ascii.eqlIgnoreCase(name, "style") or
        std.ascii.eqlIgnoreCase(name, "textarea");
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == ':';
}

fn startsWithAscii(haystack: []const u8, needle: []const u8) bool {
    return haystack.len >= needle.len and std.mem.eql(u8, haystack[0..needle.len], needle);
}

pub fn appendJsonString(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            '<' => try out.appendSlice(allocator, "\\u003c"),
            else => {
                if (c < 0x20) {
                    var buf: [8]u8 = undefined;
                    const escaped = try std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c});
                    try out.appendSlice(allocator, escaped);
                } else {
                    try out.append(allocator, c);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

fn appendAttrEscaped(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        if (c == '"') {
            try out.appendSlice(allocator, "&quot;");
        } else {
            try out.append(allocator, c);
        }
    }
}

// ───────────────────────────── tests ─────────────────────────────

test "text bindings become marker spans with reactive javascript" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<p>Hi {name}, you are {age}</p>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings(
        "<p>Hi <span data-n-t=\"t1\"></span>, you are <span data-n-t=\"t2\"></span></p>",
        compiled.html,
    );
    try std.testing.expectEqualStrings(
        "__n.text('t1', () => (name));\n__n.text('t2', () => (age));\n",
        compiled.js,
    );
}

test "attribute bindings keep literal parts and register updates" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<div class=\"py-3 {open ? 'block' : 'hidden'}\"></div>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings(
        "<div class=\"py-3 \" data-n-a=\"a1\"></div>",
        compiled.html,
    );
    try std.testing.expectEqualStrings(
        "__n.attr('a1', \"class\", [\"py-3 \",() => (open ? 'block' : 'hidden')]);\n",
        compiled.js,
    );
}

test "single expression attributes are left out of the markup" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<a href={url}>x</a>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings("<a data-n-a=\"a1\">x</a>", compiled.html);
    try std.testing.expectEqualStrings("__n.attr('a1', \"href\", [() => (url)]);\n", compiled.js);
}

test "on handlers become event listeners" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<button onclick={increment}>go</button>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings("<button data-n-e=\"e1\">go</button>", compiled.html);
    try std.testing.expectEqualStrings("__n.ev('e1', 'click', () => (increment));\n", compiled.js);
}

test "bind:value syncs the property and writes typed text back" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<input bind:value={name} />", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings("<input data-n-a=\"a1\" data-n-e=\"e2\" />", compiled.html);
    try std.testing.expectEqualStrings(
        "__n.prop('a1', 'value', (el) => (name));\n__n.ev('e2', 'input', () => (event) => { name = event.target.value; });\n",
        compiled.js,
    );
}

test "bind:value coerces number inputs" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<input type=\"number\" bind:value={qty} />", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "qty = event.target.valueAsNumber;") != null);
}

test "bind:checked reads and writes the checked property" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<input type=\"checkbox\" bind:checked={done} />", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "__n.prop('a1', 'checked', (el) => (done));") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "__n.ev('e2', 'change', () => (event) => { done = event.target.checked; });") != null);
}

test "bind:group joins radios by value and checkboxes into an array" {
    var counter: usize = 0;
    const radio = try compileAlloc(std.testing.allocator, "<input type=\"radio\" value=\"a\" bind:group={choice} />", &counter);
    defer std.testing.allocator.free(radio.html);
    defer std.testing.allocator.free(radio.js);
    try std.testing.expect(std.mem.indexOf(u8, radio.js, "__n.prop('a1', 'checked', (el) => (el.value === choice));") != null);
    try std.testing.expect(std.mem.indexOf(u8, radio.js, "if (event.target.checked) choice = event.target.value;") != null);

    var counter2: usize = 0;
    const box = try compileAlloc(std.testing.allocator, "<input type=\"checkbox\" value=\"a\" bind:group={tags} />", &counter2);
    defer std.testing.allocator.free(box.html);
    defer std.testing.allocator.free(box.js);
    try std.testing.expect(std.mem.indexOf(u8, box.js, "Array.isArray(tags) && tags.indexOf(el.value) >= 0") != null);
}

test "bind:files and bind:open and bind:this" {
    var counter: usize = 0;
    const files = try compileAlloc(std.testing.allocator, "<input type=\"file\" bind:files={picked} />", &counter);
    defer std.testing.allocator.free(files.html);
    defer std.testing.allocator.free(files.js);
    // files is read-only in the DOM: only the listener exists, no property sync.
    try std.testing.expectEqualStrings("<input type=\"file\" data-n-e=\"e1\" />", files.html);
    try std.testing.expect(std.mem.indexOf(u8, files.js, "picked = event.target.files;") != null);

    var counter2: usize = 0;
    const open = try compileAlloc(std.testing.allocator, "<details bind:open={expanded}></details>", &counter2);
    defer std.testing.allocator.free(open.html);
    defer std.testing.allocator.free(open.js);
    try std.testing.expect(std.mem.indexOf(u8, open.js, "__n.prop('a1', 'open', (el) => (expanded));") != null);
    try std.testing.expect(std.mem.indexOf(u8, open.js, "__n.ev('e2', 'toggle', () => (event) => { expanded = event.target.open; });") != null);

    var counter3: usize = 0;
    const self_ref = try compileAlloc(std.testing.allocator, "<canvas bind:this={surface}></canvas>", &counter3);
    defer std.testing.allocator.free(self_ref.html);
    defer std.testing.allocator.free(self_ref.js);
    try std.testing.expectEqualStrings("<canvas data-n-a=\"a1\"></canvas>", self_ref.html);
    try std.testing.expectEqualStrings("__n.ref('a1', (el) => { surface = el; });\n", self_ref.js);
}

test "bind composes with a handler written on the same element" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<input bind:value={email} oninput={validate} />", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    const bind_at = std.mem.indexOf(u8, compiled.js, "email = event.target.value;").?;
    const handler_at = std.mem.indexOf(u8, compiled.js, "() => (validate)").?;
    try std.testing.expect(bind_at < handler_at);
}

test "bind rejects unsupported targets and non-identifier expressions" {
    var counter: usize = 0;
    try std.testing.expectError(error.BadBindTarget, compileAlloc(std.testing.allocator, "<div bind:value={x}></div>", &counter));
    var counter2: usize = 0;
    try std.testing.expectError(error.BadBindTarget, compileAlloc(std.testing.allocator, "<input bind:value={user.email} />", &counter2));
    var counter3: usize = 0;
    try std.testing.expectError(error.BadBindTarget, compileAlloc(std.testing.allocator, "<input bind:wat={x} />", &counter3));
}

test "urlMatch guards an attribute against the element href" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<a urlMatch():class=\"{active}\" class=\"\" href=\"about/test1\">Test 1</a>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, "urlMatch") == null);
    try std.testing.expectEqualStrings("<a class=\"\" href=\"about/test1\" data-n-a=\"a1\">Test 1</a>", compiled.html);
    try std.testing.expectEqualStrings(
        "__n.attr('a1', \"class\", [\"\",(el) => (__n.urlMatch(\"\", el) ? (active) : null)]);\n",
        compiled.js,
    );
}

test "urlMatch patterns compare against the last url segment" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<a urlMatch(`test2`):class=\"{active}\" class=\"\" href=\"about/test2\">Test 2</a>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings("<a class=\"\" href=\"about/test2\" data-n-a=\"a1\">Test 2</a>", compiled.html);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "__n.urlMatch(\"test2\", el) ? (active) : null") != null);
}

test "urlMatch with a path pattern drives a standalone directive" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<a urlMatch(`about/test2`):style=\"{active}\" href=\"about/test2\">x</a>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    // Without a matching url the directive never lands, so the markup keeps no
    // style attribute at all.
    try std.testing.expectEqualStrings("<a href=\"about/test2\" data-n-a=\"a1\">x</a>", compiled.html);
    try std.testing.expectEqualStrings(
        "__n.attr('a1', \"style\", [(el) => (__n.urlMatch(\"about/test2\", el) ? (active) : null)]);\n",
        compiled.js,
    );
}

test "a bare urlMatch guard applies to the attributes written after it" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<a urlMatch() :class=\"{active}\" href=\"about/test1\">x</a>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, "urlMatch") == null);
    try std.testing.expectEqualStrings("<a href=\"about/test1\" data-n-a=\"a1\">x</a>", compiled.html);
    try std.testing.expectEqualStrings(
        "__n.attr('a1', \"class\", [(el) => (__n.urlMatch(\"\", el) ? (active) : null)]);\n",
        compiled.js,
    );
}

test "a directive without a urlMatch guard is a plain attribute" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<a :class=\"static\" href=\"x\">y</a>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings("<a class=\"static\" href=\"x\" data-n-a=\"a1\">y</a>", compiled.html);
    try std.testing.expectEqualStrings("__n.attr('a1', \"class\", [\"static\"]);\n", compiled.js);
}

test "slash heavy attribute names do not break self closing tags" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<a href=\"x\" />", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings("<a href=\"x\" />", compiled.html);
    try std.testing.expectEqualStrings("", compiled.js);
}

test "page url bindings read the injected page object" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<p>At {page.url}</p>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings("<p>At <span data-n-t=\"t1\"></span></p>", compiled.html);
    try std.testing.expectEqualStrings("__n.text('t1', () => (page.url));\n", compiled.js);
}

test "if else blocks wrap branches and register a condition chain" {
    var counter: usize = 0;
    const source = "{#if open}<p>yes</p>{:else}<p>no</p>{/if}";
    const compiled = try compileAlloc(std.testing.allocator, source, &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings(
        "<span data-n-i=\"c1.0\" style=\"display:none\"><p>yes</p></span><span data-n-i=\"c1.1\" style=\"display:none\"><p>no</p></span>",
        compiled.html,
    );
    try std.testing.expectEqualStrings("__n.chain('c1', [() => (open),null]);\n", compiled.js);
}

test "nested if blocks and else if conditions" {
    var counter: usize = 0;
    const source = "{#if a}{#if b}ab{:else if c}ac{:else}ax{/if}{/if}";
    const compiled = try compileAlloc(std.testing.allocator, source, &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "__n.chain('c2', [() => (b),() => (c),null]);") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "__n.chain('c1', [() => (a)]);") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, "data-n-i=\"c1.0\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, "data-n-i=\"c2.1\"") != null);
}

test "scripts styles comments and raw elements keep their braces" {
    var counter: usize = 0;
    const source = "<style>.a { color: red; }</style><script>const x = { a: 1 };</script><!-- {not a binding} --><textarea>{raw}</textarea>";
    const compiled = try compileAlloc(std.testing.allocator, source, &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings(source, compiled.html);
    try std.testing.expectEqualStrings("", compiled.js);
}

test "title bindings set the document title from parts" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<title>Home - {title}</title>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings("<title data-n-tt=\"T1\">Home - </title>", compiled.html);
    try std.testing.expectEqualStrings("__n.title('T1', [\"Home - \",() => (title)]);\n", compiled.js);
}

test "each blocks compile into a template cloned by a runtime loop" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "{#each users as user}<li>{user.name}</li>{/each}", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings(
        "<span data-n-each=\"L1\" style=\"display:contents\"><template><li><span data-n-t=\"t2\"></span></li></template></span>",
        compiled.html,
    );
    try std.testing.expectEqualStrings(
        "__n.each('L1', () => (users), (prefix, user, __ni) => {\n__n.text(prefix + 't2', () => (user.name));\n});\n",
        compiled.js,
    );
}

test "nested each blocks and conditionals prefix their markers" {
    var counter: usize = 0;
    const source = "{#each rows as row}{#each row.cells as cell}{#if cell.ok}{cell.v}{/if}{/each}{/each}";
    const compiled = try compileAlloc(std.testing.allocator, source, &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "__n.each(prefix + 'L2', () => (row.cells)") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "__n.text(prefix + 't4', () => (cell.v))") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "__n.chain(prefix + 'c3', [() => (cell.ok)])") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, "<template><span data-n-each=\"L2\"") != null);
}

test "event handlers inside an each body target the cloned prefix" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "{#each items as item}<button onclick={item.go}>x</button>{/each}", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, "<template><button data-n-e=\"e2\">x</button></template>") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "__n.ev(prefix + 'e2', 'click', () => (item.go));") != null);
}

test "loop instance markers instantiate per clone and skip SSR clones" {
    const allocator = std.testing.allocator;
    const payload = "[\"__n_component_7\",\"(() => { return { get text() { return item.name; } }; })()\"]";
    const encoded_buf = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(payload.len));
    defer allocator.free(encoded_buf);
    const encoded = std.base64.standard.Encoder.encode(encoded_buf, payload);
    const source = try std.fmt.allocPrint(allocator, "{{#each [\"x\"] as item}}<span><!--norsa:inst:{s}--><b>{{__n_component_7.text}}</b></span>{{/each}}", .{encoded});
    defer allocator.free(source);

    var counter: usize = 0;
    const compiled = try compileAlloc(allocator, source, &counter);
    defer allocator.free(compiled.html);
    defer allocator.free(compiled.js);
    // Instantiation lands in the loop factory JS, marker never reaches DOM,
    // and the static iterable does not pre-fill clones for this loop.
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "const __n_component_7 = (() => {") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, "norsa:inst") == null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, ">x<") == null);
}

test "runtime registers the redirect and goto navigation helpers" {
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "globalThis.redirect = __n_redirect") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "globalThis.goto = __n_goto") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "location.replace(url.href)") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "location.assign(url.href)") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "goto: __n_goto, redirect: __n_redirect") != null);
    // navigation prefers the client-side runtime injected into every document
    // and only falls back to a full browser navigation without it
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "window.Norsa.nav") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "typeof client === 'function'") != null);
    // a delayed call keeps the page on screen first: the second argument is a
    // number of milliseconds or `{ delay: ms }`, and only the browser can wait
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "const __n_goto = (target, options)") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "const __n_redirect = (target, options)") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "options.delay") != null);
    // root-absolute targets are restated under the static build's base at
    // runtime, since the build no longer rewrites script strings
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "__n_withBase") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "new URL(__n_withBase(target), location.href)") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "document.currentScript") != null);
    // per-instance loop teardown: destroy entries carry their loop scope
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "entry.scope") != null);
    // after a client-side body swap the cache must not hand back detached
    // nodes from the previous document
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "cached.isConnected") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "reset: () =>") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "nav_timer = setTimeout(run, wait)") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "clearTimeout(nav_timer)") != null);
}

test "runtime queues onMount callbacks until the page mounts" {
    // A callback that throws is handed to the development overlay, which names
    // the file and line; without one it only reaches the console.
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "__norsaShowError") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "globalThis.onMount = __n.onMount") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "onMount: onMount,") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "mount: drainMounts,") != null);
    // a function, a list of functions and an object of functions all queue
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "if (typeof target === 'function') add(target);") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "else if (Array.isArray(target))") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "for (const key in target)") != null);
    // callbacks registered after the mount run immediately, and every
    // registration captures the destroy scope active at the call site
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "if (mountsRun) runMount({ fn: fn, scope: destroyScope }); else mountQueue.push({ fn: fn, scope: destroyScope });") != null);
    // onDestroy mirrors onMount's shapes into per-scope queues on globalThis
    // (the runtime re-evaluates per navigation; registrations must not), and
    // the navigation runtime fires the page queue before swapping bodies.
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "globalThis.onDestroy = __n.onDestroy") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "onDestroy: onDestroy,") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "globalThis.__norsaDestroyQueues") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "globalThis.__norsaDestroy = fireDestroy") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "setScope: (name) => { destroyScope = name; }") != null);
}

test "static bindings pre-render from seeded rows and literal variables" {
    const allocator = std.testing.allocator;
    const scripts = [_][]const u8{"const greeting = 'hi';\nlet unused = computeThing();\nconst { destructured } = source;\n"};
    const env_json = try buildEnvJsonAlloc(allocator, &scripts, "{\"todos\":{\"rows\":[{\"title\":\"milk\"}]}}");
    defer allocator.free(env_json);

    var next_id: usize = 0;
    const compiled = try compileAllocSeeded(allocator, "<p>{greeting} {__norsaData.todos.rows[0].title} {missingName}</p>", &next_id, env_json);
    defer allocator.free(compiled.html);
    defer allocator.free(compiled.js);
    // Literal-initialized and seeded values ship pre-filled; anything the
    // evaluator cannot prove stays an empty span for the runtime.
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, ">hi<") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, ">milk<") != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.html, "data-n-t=\"t3\"></span>") != null);
    // The bindings themselves are still registered for updates.
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "__n.text('t1'") != null);
}

test "inline arrow handlers compile into event bindings" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<button onclick={()=> redirect ('/about/home')}>Redirect</button>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings("<button data-n-e=\"e1\">Redirect</button>", compiled.html);
    try std.testing.expectEqualStrings("__n.ev('e1', 'click', () => (()=> redirect ('/about/home')));\n", compiled.js);
}

test "quotes and arrows inside an inline handler survive attribute parsing" {
    var counter: usize = 0;
    const compiled = try compileAlloc(std.testing.allocator, "<button onclick={()=> redirect(\"/about/home\")}>Go</button>", &counter);
    defer std.testing.allocator.free(compiled.html);
    defer std.testing.allocator.free(compiled.js);
    try std.testing.expectEqualStrings("<button data-n-e=\"e1\">Go</button>", compiled.html);
    try std.testing.expect(std.mem.indexOf(u8, compiled.js, "()=> redirect(\"/about/home\")") != null);
}

test "unbalanced bindings are rejected" {
    var counter: usize = 0;
    try std.testing.expectError(error.UnclosedBinding, compileAlloc(std.testing.allocator, "<p>{value</p>", &counter));
    try std.testing.expectError(error.NoOpenIf, compileAlloc(std.testing.allocator, "{/if}", &counter));
    try std.testing.expectError(error.ElseAfterElse, compileAlloc(std.testing.allocator, "{#if a}{:else}{:else}{/if}", &counter));
    try std.testing.expectError(error.UnsupportedBlock, compileAlloc(std.testing.allocator, "{/each}", &counter));
    try std.testing.expectError(error.MissingEachBinding, compileAlloc(std.testing.allocator, "{#each items}{/each}", &counter));
    try std.testing.expectError(error.BadEachBinding, compileAlloc(std.testing.allocator, "{#each items as 1x}{/each}", &counter));
    try std.testing.expectError(error.UnclosedEach, compileAlloc(std.testing.allocator, "{#each items as item}", &counter));
}

test "findOpenTag skips tags inside HTML comments" {
    // An Icon component starts with a comment that mentions <Icon ... />.
    // Treating that mention as the root tag let loop-instance markers land
    // inside the comment, where the compiler never saw them.
    const source = "<!--\n  Usage: <Icon name=\"bag\" size=\"18\" />\n-->\n<svg width={size}></svg>";
    const tag = findOpenTag(source, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("svg", source[tag.start + 1 .. tag.name_end]);
    try std.testing.expectEqual(@as(usize, 0), tag.start - std.mem.indexOf(u8, source, "<svg").?);

    const no_tag = findOpenTag("<!-- <span>only in a comment</span> -->text", 0);
    try std.testing.expect(no_tag == null);
}
