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
pub fn compileAlloc(allocator: Allocator, source: []const u8, next_id: *usize) !Compiled {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var compiler = Compiler{ .a = a, .next_id = next_id };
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
    \\let texts = [], attrs = [], chains = [], titles = [], loops = [];
    \\let scope = null;
    \\const lookup = (attr, id) => {
    \\const key = attr + '=' + id;
    \\if (cache.has(key)) return cache.get(key);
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
    \\const owns = (item, id) => item.scope !== null && item.scope.indexOf(id) >= 0;
    \\const dropScope = (id) => {
    \\for (const item of texts) if (owns(item, id)) cache.delete('data-n-t=' + item.id);
    \\for (const item of attrs) if (owns(item, id)) cache.delete('data-n-a=' + item.id);
    \\for (const item of titles) if (owns(item, id)) cache.delete('data-n-tt=' + item.id);
    \\for (const item of chains) if (owns(item, id)) for (let i = 0; i < item.conds.length; i++) cache.delete('data-n-i=' + item.id + '.' + i);
    \\texts = texts.filter((item) => !owns(item, id));
    \\attrs = attrs.filter((item) => !owns(item, id));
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
    \\(destroyScope === 'layout' ? destroyQueues.layout : destroyQueues.page).push(fn);
    \\};
    \\if (typeof target === 'function') add(target);
    \\else if (Array.isArray(target)) { for (const fn of target) add(fn); }
    \\else if (target) { for (const key in target) if (Object.prototype.hasOwnProperty.call(target, key)) add(target[key]); }
    \\};
    \\const fireDestroy = (which) => {
    \\const lists = which === 'layout' ? [destroyQueues.layout] : which === 'all' ? [destroyQueues.page, destroyQueues.layout] : [destroyQueues.page];
    \\for (const list of lists) { while (list.length > 0) runDestroy(list.pop()); }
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
    \\try { url = new URL(String(target), location.href); } catch (err) { return; }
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
    \\globalThis.query = (sql, params) => { if (globalThis.__norsaQueryMissing) return globalThis.__norsaQueryMissing = true, { rows: [] };
    \\const request = new XMLHttpRequest();
    \\request.open('POST', '/_norsa/query', false);
    \\request.setRequestHeader('content-type', 'application/json');
    \\const csrfMatch = document.cookie.match(/(?:^|; )norsa_csrf=([^;]+)/);
    \\if (csrfMatch) request.setRequestHeader('x-csrf-token', decodeURIComponent(csrfMatch[1]));
    \\request.send(JSON.stringify({ sql, params: params || [] }));
    \\// A static host has no `/_norsa/query`: the browser gets 404 (or 405,
    \\// or a network failure as status 0). Treat that as "no rows" instead
    \\// of throwing, so the rest of the page script still runs and the final
    \\// `__n.flush()` applies the bindings (icons keep their size). A real
    \\// server error still throws, so a broken query stays visible.
    \\if (request.status === 0 || request.status === 404 || request.status === 405)
    \\return globalThis.__norsaQueryMissing = true, { rows: [] };
    \\if (request.status < 200 || request.status >= 400)
    \\throw new Error('database query failed (' + request.status + '): ' + request.responseText);
    \\const parsed = JSON.parse(request.responseText || '{}');
    \\return parsed && parsed.rows ? parsed : { rows: [] };
    \\};
    \\}
    \\if (typeof window !== 'undefined') window.Norsa = Object.assign(window.Norsa || {}, { flush: __n.flush, goto: __n_goto, redirect: __n_redirect, ws: __n_ws, onDestroy: __n.onDestroy, onMount: __n.onMount });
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
};

pub const Expr = struct { inner: []const u8, end: usize };

const Compiler = struct {
    a: Allocator,
    html: std.ArrayList(u8) = .empty,
    js: std.ArrayList(u8) = .empty,
    next_id: *usize,
    blocks: std.ArrayList(Block) = .empty,
    /// True while compiling inside a `{#each}` body: emitted ids must be
    /// prefixed with the runtime `prefix` parameter of the loop factory.
    each_prefix: bool = false,
    /// Where the scan currently is, kept so a failure can report a position.
    at: usize = 0,

    fn run(self: *Compiler, source: []const u8) !void {
        var i: usize = 0;
        while (i < source.len) {
            self.at = i;
            const c = source[i];
            if (c == '<') {
                i = try self.tagAt(source, i);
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
            // Every branch ships hidden: the condition is only known once the
            // runtime flush runs, and a closed overlay must not be visible (or
            // readable) before that. The flush sets the active branch back to
            // `display:contents`.
            try self.emit("<span data-n-i=\"{s}.0\" style=\"display:none\">", .{id});
            try self.blocks.append(self.a, .{ .id = id, .conds = .empty });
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
            self.html = .empty;
            self.js = .empty;
            self.each_prefix = true;
            const body_end = try self.runEachBody(source, parsed.end);
            const body_html = self.html;
            const body_js = self.js;
            self.html = saved_html;
            self.js = saved_js;
            self.each_prefix = saved_prefix;
            try self.html.appendSlice(self.a, body_html.items);
            try self.html.appendSlice(self.a, "</template></span>");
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
                i = try self.tagAt(source, i);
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

    fn textBinding(self: *Compiler, source: []const u8, start: usize) !usize {
        const parsed = try readExpr(source, start);
        if (parsed.inner.len == 0) {
            try self.html.appendSlice(self.a, source[start..parsed.end]);
            return parsed.end;
        }
        const id = try self.nextId('t');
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
        try self.emit("<span data-n-i=\"{s}.{d}\" style=\"display:none\">", .{ block.id, block.branch });
        try block.conds.append(self.a, condition);
    }

    fn endChain(self: *Compiler) !void {
        const block = try self.currentBlock();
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
        for (parts) |part| switch (part) {
            .literal => try self.html.appendSlice(self.a, part.literal),
            .expression, .guarded => {},
        };
        try self.emitJs("__n.title({s}, ", .{try self.jsId(id)});
        try self.appendPartsJs(parts);
        try self.js.appendSlice(self.a, ");\n");
        try self.html.appendSlice(self.a, source[close_start..close_end]);
        return close_end;
    }

    fn compileTag(self: *Compiler, source: []const u8, tag: OpenTag) !usize {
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
            i = lt + 4;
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
