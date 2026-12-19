(function () {
const __n = (() => {
const cache = new Map();
let texts = [], attrs = [], props = [], chains = [], titles = [], loops = [];
let scope = null;
const lookup = (attr, id) => {
const key = attr + '=' + id;
const cached = cache.get(key);
// Client-side navigation swaps the whole body, so a cached node can be
// detached from the previous document while a new element with the
// same marker id now lives in its place. Re-query instead of writing
// bindings (and chain displays) into the dead tree.
if (cached && cached.isConnected) return cached;
const el = document.querySelector('[' + attr + '~="' + id + '"]');
cache.set(key, el);
return el;
};
const str = (v) => (v === null || v === undefined ? '' : String(v));
const join = (parts, el) => {
if (parts.length === 1 && typeof parts[0] === 'function') return parts[0](el);
let out = '';
for (const part of parts) out += str(typeof part === 'function' ? part(el) : part);
return out;
};
const cleanPath = (value) => {
if (value == null) return '';
let p = String(value);
const hash = p.indexOf('#');
if (hash >= 0) p = p.slice(0, hash);
const query = p.indexOf('?');
if (query >= 0) p = p.slice(0, query);
const scheme = p.indexOf('://');
if (scheme >= 0) {
const slash = p.indexOf('/', scheme + 3);
p = slash >= 0 ? p.slice(slash) : '/';
}
if (p.charAt(0) !== '/') p = '/' + p;
while (p.length > 1 && p.charAt(p.length - 1) === '/') p = p.slice(0, -1);
return p;
};
const endsWithPath = (current, target) => target.length > 1 && current.length >= target.length && current.slice(current.length - target.length) === target;
// urlMatch(pat, el): with an empty pattern the element's href decides, a
// pattern holding a slash is compared as a path, anything else against the
// last segment of the current url.
const urlMatch = (pattern, el) => {
const current = cleanPath(typeof location === 'undefined' ? '' : location.pathname);
const pat = pattern == null ? '' : String(pattern).trim();
if (!pat) {
if (!el || !el.getAttribute) return false;
const href = el.getAttribute('href');
if (!href) return false;
const target = cleanPath(href);
return current === target || endsWithPath(current, target);
}
if (pat.indexOf('/') >= 0) {
const target = cleanPath(pat);
return current === target || endsWithPath(current, target);
}
return current.slice(current.lastIndexOf('/') + 1) === pat;
};
const applyText = (item) => { const el = lookup('data-n-t', item.id); if (el) el.textContent = str(item.fn()); };
const applyTitle = (item) => { const el = lookup('data-n-tt', item.id); if (el) el.textContent = str(join(item.parts)); };
const applyAttr = (item) => {
const el = lookup('data-n-a', item.id);
if (!el) return;
if (item.parts.length === 1 && typeof item.parts[0] === 'function') {
const value = item.parts[0](el);
if (value === false || value === null || value === undefined) { el.removeAttribute(item.name); return; }
el.setAttribute(item.name, value === true ? item.name : String(value));
return;
}
el.setAttribute(item.name, join(item.parts, el));
};
// Property bindings (bind:value/checked/…) write the live DOM property,
// not the attribute: after the user edits a field the attribute no longer
// reflects what is shown.
const applyProp = (item) => {
const el = lookup('data-n-a', item.id);
if (!el) return;
const value = item.fn(el);
if (el[item.name] === value) return;
el[item.name] = value;
};
const owns = (item, id) => item.scope !== null && item.scope.indexOf(id) >= 0;
const dropScope = (id) => {
// Loop-scope teardown: destroying a loop scope (its clones are about
// to be replaced) fires per-instance onDestroy callbacks registered
// inside those clones before anything else drops.
for (const list of [destroyQueues.page, destroyQueues.layout]) {
    for (let i = list.length - 1; i >= 0; i--) {
        const entry = list[i];
        if (entry && typeof entry === 'object' && entry.scope && entry.scope.indexOf(id) >= 0) {
            list.splice(i, 1);
            runDestroy(entry.fn);
        }
    }
}
for (const item of texts) if (owns(item, id)) cache.delete('data-n-t=' + item.id);
for (const item of attrs) if (owns(item, id)) cache.delete('data-n-a=' + item.id);
for (const item of props) if (owns(item, id)) cache.delete('data-n-a=' + item.id);
for (const item of titles) if (owns(item, id)) cache.delete('data-n-tt=' + item.id);
for (const item of chains) if (owns(item, id)) for (let i = 0; i < item.conds.length; i++) cache.delete('data-n-i=' + item.id + '.' + i);
texts = texts.filter((item) => !owns(item, id));
attrs = attrs.filter((item) => !owns(item, id));
props = props.filter((item) => !owns(item, id));
titles = titles.filter((item) => !owns(item, id));
chains = chains.filter((item) => !owns(item, id));
for (const loop of loops) if (owns(loop, id)) loop.alive = false;
loops = loops.filter((item) => !owns(item, id));
};
const MARKERS = ['data-n-t', 'data-n-tt', 'data-n-a', 'data-n-e', 'data-n-i', 'data-n-each'];
const rewriteIds = (root, prefix) => {
const walk = (node) => {
if (node.nodeType === 1) {
for (const name of MARKERS) {
if (!node.hasAttribute(name)) continue;
let out = '';
for (const token of node.getAttribute(name).split(' ')) if (token) out += (out ? ' ' : '') + prefix + token;
node.setAttribute(name, out);
}
}
for (const child of node.childNodes) walk(child);
};
walk(root);
};
const flush = () => {
for (const loop of loops.slice()) { try { loop.check(); } catch (err) { if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else if (typeof console !== 'undefined') console.error(err); } }
for (const chain of chains) {
let active = -1;
for (let i = 0; i < chain.conds.length && active < 0; i++) {
const cond = chain.conds[i];
if (cond === null) active = i; else { try { if (cond()) active = i; } catch (err) { if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else if (typeof console !== 'undefined') console.error(err); } }
}
for (let i = 0; i < chain.conds.length; i++) {
const el = lookup('data-n-i', chain.id + '.' + i);
if (el) el.style.display = i === active ? 'contents' : 'none';
}
}
for (const item of attrs) { try { applyAttr(item); } catch (err) { if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else if (typeof console !== 'undefined') console.error(err); } }
for (const item of props) { try { applyProp(item); } catch (err) { if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else if (typeof console !== 'undefined') console.error(err); } }
for (const item of titles) { try { applyTitle(item); } catch (err) { if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else if (typeof console !== 'undefined') console.error(err); } }
for (const item of texts) { try { applyText(item); } catch (err) { if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err); else if (typeof console !== 'undefined') console.error(err); } }
};
// onMount(fn), onMount([fn, …]) and onMount({ name: fn }) queue callbacks
// that run once, in order, while the page mounts: after the first flush
// and before the load event. A callback registered later runs at once.
// Each registration captures the destroy scope active at registration
// time ("layout" or "page", tagged by the compiler at the head of the
// layout and page parts): mount callbacks run after the whole block
// evaluated, when the current scope is no longer the registrar's.
const mountQueue = [];
let mountsRun = false;
let destroyScope = "page";
const runMount = (entry) => {
const prevScope = destroyScope;
destroyScope = entry.scope;
try { entry.fn(); } catch (err) {
// A mount callback that throws is a page error like any other: the
// development overlay names the file and line, production only has the
// console. The queue keeps draining so the other callbacks still run.
if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err);
else if (typeof console !== 'undefined') console.error(err);
}
destroyScope = prevScope;
};
const onMount = (target) => {
const add = (fn) => {
if (typeof fn !== 'function') return;
if (mountsRun) runMount({ fn: fn, scope: destroyScope }); else mountQueue.push({ fn: fn, scope: destroyScope });
};
if (typeof target === 'function') add(target);
else if (Array.isArray(target)) { for (const fn of target) add(fn); }
else if (target) { for (const key in target) if (Object.prototype.hasOwnProperty.call(target, key)) add(target[key]); }
};
// onDestroy(fn) (same target shapes as onMount) registers teardown for
// the current scope: page-scope callbacks fire before a client-side
// navigation swaps the body, layout-scope callbacks only on full
// unload (pagehide) — layouts persist across navigations while their
// scripts re-evaluate. Queues live on globalThis: this runtime
// re-evaluates on every navigation, but the outgoing page's
// registrations must survive until the navigation runtime fires them.
const destroyQueues = globalThis.__norsaDestroyQueues || (globalThis.__norsaDestroyQueues = { page: [], layout: [] });
const runDestroy = (fn) => {
try { fn(); } catch (err) {
if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err);
else if (typeof console !== 'undefined') console.error(err);
}
};
const onDestroy = (target) => {
const add = (fn) => {
if (typeof fn !== 'function') return;
(destroyScope === 'layout' ? destroyQueues.layout : destroyQueues.page).push({ fn: fn, scope: scope ? scope.slice() : null });
};
if (typeof target === 'function') add(target);
else if (Array.isArray(target)) { for (const fn of target) add(fn); }
else if (target) { for (const key in target) if (Object.prototype.hasOwnProperty.call(target, key)) add(target[key]); }
};
const fireDestroy = (which) => {
const lists = which === 'layout' ? [destroyQueues.layout] : which === 'all' ? [destroyQueues.page, destroyQueues.layout] : [destroyQueues.page];
for (const list of lists) { while (list.length > 0) { const entry = list.pop(); runDestroy(typeof entry === 'function' ? entry : entry.fn); } }
};
globalThis.__norsaDestroy = fireDestroy;
if (typeof addEventListener === 'function' && !globalThis.__norsaDestroyWired) {
globalThis.__norsaDestroyWired = true;
addEventListener('pagehide', () => fireDestroy('all'));
}
// Drained once by `__n.mount()` after the initial flush, so mount
// callbacks see mounted markup; their state changes flush afterwards.
const drainMounts = () => {
mountsRun = true;
if (mountQueue.length === 0) return;
while (mountQueue.length > 0) runMount(mountQueue.shift());
flush();
};
return {
text: (id, fn) => texts.push({ id: id, fn: fn, scope: scope }),
title: (id, parts) => titles.push({ id: id, parts: parts, scope: scope }),
attr: (id, name, parts) => attrs.push({ id: id, name: name, parts: parts, scope: scope }),
prop: (id, name, fn) => props.push({ id: id, name: name, fn: fn, scope: scope }),
ref: (id, fn) => {
const el = lookup('data-n-a', id);
if (el) fn(el);
},
join: join,
urlMatch: urlMatch,
ev: (id, name, get) => {
const el = document.querySelector('[data-n-e~="' + id + '"]');
if (!el) return;
el.addEventListener(name, (event) => {
let result;
try {
const handler = get();
if (typeof handler === 'function') result = handler.call(el, event);
} finally {
flush();
}
if (result && typeof result.then === 'function') result.then(flush, (err) => {
flush();
if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') window.__norsaShowError(err);
else if (typeof console !== 'undefined') console.error(err);
});
});
},
chain: (id, conds) => chains.push({ id: id, conds: conds, scope: scope }),
each: (id, getItems, factory) => {
const loop = { id: id, getItems: getItems, factory: factory, scope: scope, alive: true, prevRaw: undefined, prevIds: null };
loop.check = function () {
if (!this.alive) return;
const raw = this.getItems();
const list = raw == null ? [] : (Array.isArray(raw) ? raw : Array.from(raw));
if (this.prevIds !== null && this.prevRaw === raw && this.prevIds.length === list.length) {
let same = true;
for (let i = 0; i < this.prevIds.length; i++) if (this.prevIds[i] !== list[i]) { same = false; break; }
if (same) return;
}
this.render(list, raw);
};
loop.render = function (list, raw) {
dropScope(this.id);
const anchor = document.querySelector('[data-n-each~="' + this.id + '"]');
if (!anchor) return;
let tpl = null;
for (const child of anchor.children) if (child.tagName === 'TEMPLATE') { tpl = child; break; }
if (!tpl) return;
for (const node of Array.from(anchor.childNodes)) if (node !== tpl) anchor.removeChild(node);
const parentScope = scope;
scope = parentScope === null ? [this.id] : parentScope.concat(this.id);
try {
for (let i = 0; i < list.length; i++) {
const clone = tpl.content.cloneNode(true);
rewriteIds(clone, this.id + '_' + i + '.');
anchor.appendChild(clone);
}
for (let i = 0; i < list.length; i++) this.factory(this.id + '_' + i + '.', list[i], i);
} finally {
scope = parentScope;
}
this.prevRaw = raw;
this.prevIds = list.slice();
};
loops.push(loop);
loop.check();
},
onMount: onMount,
onDestroy: onDestroy,
setScope: (name) => { destroyScope = name; },
mount: drainMounts,
flush: flush,
// Drops every registration and cached element from the PREVIOUS
// document. The compiler emits this at the top of each script block:
// client-side navigation swaps the body and re-evaluates the block,
// and without the reset the old document's getters (closing over its
// script state) would keep flushing alongside the new ones — stale
// values winning for layouts that persist across navigations.
reset: () => {
texts = []; attrs = []; props = []; chains = []; titles = []; loops = [];
cache.clear();
mountQueue.length = 0;
mountsRun = false;
},
};
})();
// Navigation helpers available to every Norsa script: `goto` adds a
// history entry while `redirect` replaces the current one, both landing
// on the url resolved against the page (so relative targets work too).
// When the navigation runtime is present the target url is swapped in
// client-side; otherwise (or for other origins) the browser navigates.
//
// A second argument holds how long to wait first, in milliseconds:
// `goto('/done', 2000)` or `redirect('/done', { delay: 2000 })` lets the
// page stay on screen ("saving…", "signed out") before it leaves. A call
// with a delay is always the browser's: the server only answers a plain
// one-argument call, so a delayed redirect still renders the page first.
// The static build restates HTML attributes under its `--base`, but it
// leaves script strings alone (they are code). A root-absolute target
// handed to goto/redirect is therefore resolved against the base here:
// the base is this asset's own directory (`/norsa/_norsa.<hash>.js` →
// `/norsa`), and an inlined or root-hosted runtime gets ''.
const __n_base = (() => {
try {
if (typeof document === 'undefined') return '';
const script = document.currentScript;
if (!script || !script.src) return '';
const path = new URL(script.src).pathname;
return path.replace(/\/_norsa\.[^/]*\.js$/, '');
} catch (err) { return ''; }
})();
const __n_withBase = (target) => {
const text = String(target);
if (!__n_base || text.charAt(0) !== '/' || text.charAt(1) === '/') return text;
if (text === __n_base || text.indexOf(__n_base + '/') === 0) return text;
return __n_base + text;
};
let nav_timer = 0;
const __n_delay = (options) => {
if (typeof options === 'number') return options > 0 ? options : 0;
if (!options || typeof options !== 'object') return 0;
const wait = options.delay !== undefined ? options.delay : options.after;
return typeof wait === 'number' && wait > 0 ? wait : 0;
};
const __n_navigate = (target, replace, options) => {
if (target === null || target === undefined || typeof location === 'undefined') return;
let url;
try { url = new URL(__n_withBase(target), location.href); } catch (err) { return; }
const wait = __n_delay(options);
// The newest navigation is the one that happens: a queued delay is
// dropped when another goto/redirect takes over, so a page cannot be sent
// to two places at once.
if (nav_timer) { clearTimeout(nav_timer); nav_timer = 0; }
const run = () => {
nav_timer = 0;
const client = typeof window !== 'undefined' && window.Norsa ? window.Norsa.nav : null;
if (typeof client === 'function') { client(url.href, replace === true); return; }
if (replace) location.replace(url.href); else location.assign(url.href);
};
if (wait > 0) { nav_timer = setTimeout(run, wait); return; }
run();
};
const __n_goto = (target, options) => __n_navigate(target, false, options);
const __n_redirect = (target, options) => __n_navigate(target, true, options);
// `ws(path, onMessage, onStatus?)` joins the server room at
// `/_norsa/ws/<room>` (the path names the room) and returns a handle
// with `send(data)` and `close()`. Objects are JSON-encoded on the way
// out and parsed on the way in; strings pass through untouched.
// Everything any client in the room sends is broadcast to the whole
// room, the sender included, so a page renders its own messages through
// the same callback as everyone else's. The socket reconnects with
// backoff on its own; `onStatus` hears "open", "close" and "error".
//
// One socket serves each path per document: calling `ws()` again with
// the same path replaces the callbacks instead of dialling twice, which
// is what a layout script re-evaluating after client-side navigation
// needs — the newest callback belongs to the live scope, the old one
// would mutate a dead one. A full document unload closes every socket.
// `send()` before the socket opens is queued (bounded) and flushed on
// open, so dialling and sending in the same breath still delivers.
const __n_ws_sockets = {};
const __n_ws = (path, onMessage, onStatus) => {
let url;
try { url = new URL(String(path), location.href); } catch (err) { return { send: () => {}, close: () => {} }; }
url.protocol = location.protocol === "https:" ? "wss:" : "ws:";
const key = url.href;
let entry = __n_ws_sockets[key];
if (!entry) {
entry = { socket: null, retry: 0, closed: false, onMessage: null, onStatus: null, queue: [] };
__n_ws_sockets[key] = entry;
const connect = () => {
if (entry.closed) return;
let socket;
try { socket = new WebSocket(key); } catch (err) { return; }
entry.socket = socket;
socket.onopen = () => {
entry.retry = 0;
if (entry.onStatus) entry.onStatus("open");
const pending = entry.queue;
entry.queue = [];
for (const payload of pending) { try { socket.send(payload); } catch (err) {} }
};
socket.onmessage = (event) => {
let data = event.data;
try { data = JSON.parse(event.data); } catch (err) {}
if (entry.onMessage) entry.onMessage(data);
};
socket.onerror = () => { if (entry.onStatus) entry.onStatus("error"); };
socket.onclose = () => {
if (entry.onStatus) entry.onStatus("close");
if (!entry.closed) setTimeout(connect, Math.min(30000, 500 * Math.pow(2, entry.retry++)));
};
};
connect();
addEventListener("pagehide", () => {
entry.closed = true;
if (entry.socket) { try { entry.socket.close(); } catch (err) {} }
delete __n_ws_sockets[key];
});
}
entry.onMessage = onMessage || null;
entry.onStatus = onStatus || null;
if (entry.socket && entry.socket.readyState === 1 && entry.onStatus) entry.onStatus("open");
return {
send: (data) => {
if (entry.closed) return;
const payload = typeof data === "string" ? data : JSON.stringify(data);
if (entry.socket && entry.socket.readyState === 1) entry.socket.send(payload);
else {
if (entry.queue.length > 100) entry.queue.shift();
entry.queue.push(payload);
}
},
close: () => {
entry.closed = true;
if (entry.socket) entry.socket.close();
delete __n_ws_sockets[key];
},
};
};
// Registered on the global object instead of the enclosing scope so a page
// declaring its own `redirect` variable never breaks the whole script.
if (typeof globalThis !== 'undefined') {
globalThis.goto = __n_goto;
globalThis.redirect = __n_redirect;
globalThis.ws = __n_ws;
globalThis.flush = __n.flush;
globalThis.onMount = __n.onMount;
globalThis.onDestroy = __n.onDestroy;
// `formData()` is the fields submitted to a form action, or an empty
// object on a plain page load, so a page can read it without guarding.
// An action page's state blocks run inside the compiled script's `try`
// block, so they publish the fields on `globalThis` for this scope.
globalThis.__n_formData = {};
globalThis.formData = () => (globalThis.__n_formData == null ? {} : globalThis.__n_formData);
// `query(sql, params)` talks to the server's `POST /_norsa/query`,
// which runs the SQL against Postgres and returns `{ rows }`. Synchronous
// so a Norsa script can use its result like an ordinary value. Only
// statements written literally in this project's sources are accepted:
// the server holds that allowlist, so a value must arrive as a
// `$1`-style parameter instead of being pasted into the SQL.
globalThis.__norsaTxId = null;
globalThis.__norsaPost = (payload) => {
if (globalThis.__norsaQueryMissing) return null;
const request = new XMLHttpRequest();
request.open('POST', '/_norsa/query', false);
request.setRequestHeader('content-type', 'application/json');
const csrfMatch = document.cookie.match(/(?:^|; )norsa_csrf=([^;]+)/);
if (csrfMatch) request.setRequestHeader('x-csrf-token', decodeURIComponent(csrfMatch[1]));
request.send(JSON.stringify(payload));
// A static host has no `/_norsa/query`: the browser gets 404 (or 405,
// or a network failure as status 0). Treat that as "no rows" (null
// here) instead of throwing, so the rest of the page script still
// runs and the final `__n.flush()` applies the bindings (icons keep
// their size). A real server error still throws, so a broken query
// stays visible.
if (request.status === 0 || request.status === 404 || request.status === 405) {
globalThis.__norsaQueryMissing = true;
return null;
}
if (request.status < 200 || request.status >= 400)
throw new Error('database query failed (' + request.status + '): ' + request.responseText);
return JSON.parse(request.responseText || '{}');
};
globalThis.query = (sql, params) => {
const payload = { sql, params: params || [] };
if (globalThis.__norsaTxId) payload.tx_id = globalThis.__norsaTxId;
const parsed = globalThis.__norsaPost(payload);
return parsed && parsed.rows ? parsed : { rows: [] };
};
// `tx(fn)` runs every `query()` inside `fn` on one pinned server
// session: all of them commit together, or — if `fn` throws — none
// do. Synchronous like `query()`, so it drops into form actions:
// `tx(() => { query("INSERT … ($1)", [x]); query("UPDATE …"); });`
// Inside a running transaction a nested `tx()` just runs `fn`.
globalThis.tx = (fn) => {
if (globalThis.__norsaTxId) return fn();
const begun = globalThis.__norsaPost({ tx: 'begin' });
const id = begun && begun.tx;
if (!id) return fn();
globalThis.__norsaTxId = id;
try {
const result = fn();
globalThis.__norsaTxId = null;
globalThis.__norsaPost({ tx: 'commit', tx_id: id });
return result;
} catch (error) {
globalThis.__norsaTxId = null;
globalThis.__norsaPost({ tx: 'rollback', tx_id: id });
throw error;
}
};
}
// `mail(to, subject, body, html?)` asks the server to send an email.
// Only calls written in this project's sources are accepted: the
// server holds that allowlist, and the recipient must be a literal
// there, so the browser can never pick an arbitrary address.
globalThis.mail = (to, subject, body, html) => {
const request = new XMLHttpRequest();
request.open('POST', '/_norsa/mail', false);
request.setRequestHeader('content-type', 'application/json');
const csrfMatch = document.cookie.match(/(?:^|; )norsa_csrf=([^;]+)/);
if (csrfMatch) request.setRequestHeader('x-csrf-token', decodeURIComponent(csrfMatch[1]));
const args = [to, subject, body].map((v) => (v == null ? '' : String(v)));
if (html != null && html !== '') args.push(String(html));
request.send(JSON.stringify({ args }));
if (request.status < 200 || request.status >= 400)
throw new Error('mail failed (' + request.status + '): ' + request.responseText);
return JSON.parse(request.responseText || '{}');
};
// `upload(file, fields?)` stores one file via `POST /_norsa/upload`
// and returns `{ key, url, size, type }`. The server sniffs the type
// (images and PDF only) and caps the size, so the browser cannot
// choose how the file is served.
globalThis.upload = (file, fields) => {
if (!file) throw new Error('upload: no file');
const data = new FormData();
data.append('file', file, file.name || 'file');
if (fields) for (const key in fields) data.append(key, fields[key]);
const request = new XMLHttpRequest();
request.open('POST', '/_norsa/upload', false);
const csrfMatch = document.cookie.match(/(?:^|; )norsa_csrf=([^;]+)/);
if (csrfMatch) request.setRequestHeader('x-csrf-token', decodeURIComponent(csrfMatch[1]));
request.send(data);
if (request.status < 200 || request.status >= 400)
throw new Error('upload failed (' + request.status + '): ' + request.responseText);
return JSON.parse(request.responseText || '{}');
};
// `validate(value, rules)` checks one value and returns
// `{ ok, value, errors }`; `validateFields(values, schema)` checks a
// whole form and returns `{ ok, values, errors: { field: message } }`.
// Rules are plain objects: required, email, url, integer, number, min,
// max, minValue, maxValue, oneOf, pattern, matches, custom. Strings are
// trimmed first; empty optional values skip the other rules.
const __ruleChecks = {
required: (v) => (v !== null && v !== undefined && String(v).trim().length > 0) || 'This field is required',
email: (v) => v === '' || /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(String(v)) || 'Enter a valid email address',
url: (v) => v === '' || /^https?:\/\/[^\s]+$/.test(String(v)) || 'Enter a valid URL',
integer: (v) => v === '' || /^-?\d+$/.test(String(v)) || 'Enter a whole number',
number: (v) => v === '' || !isNaN(Number(v)) || 'Enter a number',
min: (v, n) => v === '' || String(v).length >= n || ('Use at least ' + n + ' characters'),
max: (v, n) => v === '' || String(v).length <= n || ('Use at most ' + n + ' characters'),
minValue: (v, n) => v === '' || Number(v) >= n || ('Must be at least ' + n),
maxValue: (v, n) => v === '' || Number(v) <= n || ('Must be at most ' + n),
oneOf: (v, list) => v === '' || (list || []).indexOf(v) >= 0 || ('Choose one of: ' + (list || []).join(', ')),
pattern: (v, re) => v === '' || (re instanceof RegExp ? re.test(String(v)) : new RegExp(String(re)).test(String(v))) || 'Invalid format',
custom: (v, fn) => { const out = fn(v); return out === true || out === undefined ? true : (out ? String(out) : 'Invalid value'); }
};
globalThis.validate = (value, rules) => {
const r = rules || {};
let v = value;
if (typeof v === 'string' && r.trim !== false) v = v.trim();
if (r.number || r.integer) { if (v !== '' && v !== null && v !== undefined && !isNaN(Number(v))) v = Number(v); }
const errors = [];
for (const key in r) {
if (key === 'trim' || key === 'matches' || !__ruleChecks[key]) continue;
const out = __ruleChecks[key](v, r[key]);
if (out !== true) errors.push(out);
}
return { ok: errors.length === 0, value: v, errors, message: errors[0] || '' };
};
globalThis.validateFields = (values, schema) => {
const input = values || {}; const rules = schema || {};
const out = {}; const errors = {};
for (const field in rules) {
const result = validate(input[field], rules[field]);
out[field] = result.value;
if (!result.ok) errors[field] = result.errors[0];
}
for (const field in rules) {
const other = rules[field] && rules[field].matches;
if (!other || errors[field]) continue;
if (String(input[field]) !== String(input[other])) errors[field] = 'Does not match ' + other;
}
return { ok: Object.keys(errors).length === 0, values: out, errors };
};
// i18n: `setMessages({ en: {...}, bn: {...} })` registers catalogs,
// `setLocale('bn')` switches (remembered in localStorage), and
// `t('key', { name: 'x' })` looks a message up, falling back to `en`
// and then to the key itself. `tp` picks `.one`/`.other` by count.
globalThis.__norsaLocale = 'en';
globalThis.__norsaMessages = {};
globalThis.setMessages = (messages) => { globalThis.__norsaMessages = messages || {}; };
globalThis.setLocale = (locale) => {
globalThis.__norsaLocale = locale || 'en';
try { localStorage.setItem('norsa_locale', globalThis.__norsaLocale); } catch (e) {}
try { document.documentElement.lang = globalThis.__norsaLocale; } catch (e) {}
return globalThis.__norsaLocale;
};
globalThis.getLocale = () => globalThis.__norsaLocale;
globalThis.t = (key, params) => {
const catalogs = globalThis.__norsaMessages || {};
const lookup = (catalog) => (catalog && Object.prototype.hasOwnProperty.call(catalog, key) ? catalog[key] : null);
let text = lookup(catalogs[globalThis.__norsaLocale || 'en']);
if (text === null || text === undefined) text = lookup(catalogs.en);
if (text === null || text === undefined) return key;
if (params) for (const name in params) text = text.split('{' + name + '}').join(String(params[name]));
return text;
};
globalThis.tp = (key, count, params) => t(key + (count === 1 ? '.one' : '.other'), Object.assign({ count: count }, params || {}));
try {
const stored = typeof localStorage !== 'undefined' ? localStorage.getItem('norsa_locale') : null;
if (stored) {
globalThis.__norsaLocale = stored;
try { document.documentElement.lang = stored; } catch (e) {}
}
} catch (e) {}
// `model(name, statements)` groups named SQL under one object:
// const Orders = model("orders", { find: "SELECT ... WHERE id = $1" });
// Orders.find(42).first   // -> row or null
// Every method is parameterized and synchronous; the SQL text must be
// written literally in the project sources, as the server allowlist
// requires. Calls return { rows, first }.
globalThis.model = (name, statements) => {
const m = { name: name };
for (const key in statements || {}) {
const sql = typeof statements[key] === 'string' ? statements[key] : String((statements[key] || {}).sql || '');
m[key] = (...params) => {
const result = query(sql, params);
const rows = result && result.rows ? result.rows : [];
return { rows: rows, first: rows.length > 0 ? rows[0] : null };
};
}
return m;
};
// `shrinkImage(file, maxSize)` scales an image down in the browser
// (canvas) before upload, so large photos never leave the machine at
// full size. Resolves with the original file when it already fits.
globalThis.shrinkImage = (file, maxSize) => new Promise((resolve, reject) => {
const limit = Number(maxSize) || 1024;
const url = URL.createObjectURL(file);
const image = new Image();
image.onload = () => {
const scale = Math.min(1, limit / Math.max(image.width, image.height));
if (scale >= 1) { URL.revokeObjectURL(url); resolve(file); return; }
const canvas = document.createElement('canvas');
canvas.width = Math.max(1, Math.round(image.width * scale));
canvas.height = Math.max(1, Math.round(image.height * scale));
canvas.getContext('2d').drawImage(image, 0, 0, canvas.width, canvas.height);
canvas.toBlob((blob) => {
URL.revokeObjectURL(url);
if (!blob) { reject(new Error('shrinkImage: could not encode the image')); return; }
resolve(new File([blob], (file.name || 'image') + '.png', { type: 'image/png' }));
}, 'image/png');
};
image.onerror = () => { URL.revokeObjectURL(url); reject(new Error('shrinkImage: not an image')); };
image.src = url;
});
if (typeof window !== 'undefined') window.Norsa = Object.assign(window.Norsa || {}, { flush: __n.flush, goto: __n_goto, redirect: __n_redirect, ws: __n_ws, onDestroy: __n.onDestroy, onMount: __n.onMount, tx: globalThis.tx, validate: globalThis.validate, validateFields: globalThis.validateFields, t: globalThis.t, tp: globalThis.tp, setLocale: globalThis.setLocale, getLocale: globalThis.getLocale, setMessages: globalThis.setMessages, model: globalThis.model, shrinkImage: globalThis.shrinkImage });
globalThis.__n = __n;
})();
