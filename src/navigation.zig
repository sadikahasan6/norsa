//! Client-side navigation runtime injected into every composed document.
//!
//! Norsa keeps rendering whole documents on the server, but the browser no
//! longer tears its document down on every link click: the runtime below
//! intercepts same-origin anchor clicks, `goto`/`redirect` calls and history
//! traversal, fetches the target document, and swaps only `<head>` and
//! `<body>` before re-running the new page's script. That is what makes a
//! Norsa site feel like a single page application: no white flash, no lost
//! scroll position, no re-parsing of the stylesheet.
//!
//! Design notes:
//!   * The script lives in `<head>` so a body swap never removes it, and it
//!     registers itself exactly once behind the `window.__norsaNav` guard.
//!   * Every script it injects carries `data-norsa-runtime`: swap passes skip
//!     those elements instead of executing them again.
//!   * Head elements are diffed by `outerHTML`, so a `<title>` or metadata
//!     that differs between pages is replaced while the charset, viewport and
//!     `/_norsa.css` link (identical in every document) stay untouched.
//!   * `window.Norsa.refresh()` re-renders the current url without touching
//!     history; the development server calls it to hot update a page after a
//!     file change instead of reloading the document.
//!   * Anything the runtime cannot handle (other origins, non-html responses,
//!     network failures) falls back to a normal browser navigation.

const std = @import("std");

/// Attribute marking scripts that swaps must never re-execute.
pub const runtime_attribute = "data-norsa-runtime";

pub const runtime_js =
    \\(() => {
    \\if (window.__norsaNav) return;
    \\window.__norsaNav = true;
    \\let sequence = 0;
    \\let renderedPath = location.pathname + location.search;
    \\
    \\const urlOf = (target) => {
    \\try { return new URL(String(target), location.href); } catch (err) { return null; }
    \\};
    \\const fallback = (url, replace) => {
    \\if (replace) location.replace(url.href); else location.assign(url.href);
    \\};
    \\const logError = (err) => {
    \\if (typeof console !== 'undefined' && console.error) console.error(err);
    \\// The development client exposes the runtime error overlay; without it
    \\// the failure stays a console message, exactly as before. The error is
    \\// handed over as an object so the overlay can read its stack and point
    \\// at the file the failing line came from.
    \\if (typeof window !== 'undefined' && typeof window.__norsaShowError === 'function') {
    \\window.__norsaShowError(err);
    \\}
    \\};
    \\const reducedMotion = () =>
    \\typeof window.matchMedia === 'function' && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
    \\
    \\// Fetches the target document as html; null means "not a page", which
    \\// sends the browser to a plain navigation instead.
    \\const load = async (url) => {
    \\const response = await fetch(url.href, { headers: { accept: 'text/html' } });
    \\const type = (response.headers.get('content-type') || '').toLowerCase();
    \\if (type.indexOf('text/html') < 0) return null;
    \\const doc = new DOMParser().parseFromString(await response.text(), 'text/html');
    \\return { doc: doc, url: urlOf(response.url || url.href) || url };
    \\};
    \\
    \\// Head elements present in both documents (charset, viewport, the
    \\// generated stylesheet) keep their place so they are never re-fetched;
    \\// everything else is replaced. Scripts are never appended here: the
    \\// incoming ones are executed by runScripts below instead.
    \\const mergeHead = (fresh) => {
    \\const isNorsaCss = (el) => el.tagName === 'LINK' && String(el.getAttribute('rel') || '').toLowerCase() === 'stylesheet' && String(el.getAttribute('href') || '').indexOf('/_norsa.css') >= 0;
    \\const incoming = Array.from(fresh.head.children);
    \\const incomingHtml = new Set(incoming.map((el) => el.outerHTML));
    \\for (const el of Array.from(document.head.children)) {
    \\if (el.hasAttribute('data-norsa-runtime')) continue;
    \\if (el.tagName === 'SCRIPT') continue;
    \\if (isNorsaCss(el)) continue;
    \\if (incomingHtml.has(el.outerHTML)) continue;
    \\el.remove();
    \\}
    \\const presentHtml = new Set(Array.from(document.head.children).map((el) => el.outerHTML));
    \\for (const el of incoming) {
    \\if (el.tagName === 'SCRIPT' || el.hasAttribute('data-norsa-runtime')) continue;
    \\if (isNorsaCss(el) && Array.from(document.head.children).some(isNorsaCss)) continue;
    \\if (presentHtml.has(el.outerHTML)) continue;
    \\document.head.appendChild(document.importNode(el, true));
    \\presentHtml.add(el.outerHTML);
    \\}
    \\};
    \\
    \\// Scripts are stripped before the markup moves into the live document:
    \\// elements parsed by DOMParser are inert, and runScripts decides exactly
    \\// when (and whether) each of them executes.
    \\const replaceBody = (fresh) => {
    \\const clone = document.importNode(fresh.body, true);
    \\for (const el of Array.from(clone.querySelectorAll('script'))) el.remove();
    \\document.body.replaceChildren(...Array.from(clone.childNodes));
    \\};
    \\
    \\const hasExternalScript = (src) =>
    \\Array.from(document.querySelectorAll('script[src]')).some((el) => el.getAttribute('src') === src);
    \\
    \\const runScripts = (fresh) => {
    \\for (const el of Array.from(fresh.querySelectorAll('script'))) {
    \\if (el.hasAttribute('data-norsa-runtime')) continue;
    \\// The source map is data, not code: keep it for the error overlay and
    \\// never evaluate it (as an object literal it would be a syntax error).
    \\if (el.getAttribute('id') === 'norsa-srcmap') {
    \\try { window.__norsaSrcMap = JSON.parse(el.textContent); } catch (e) {}
    \\continue;
    \\}
    \\const type = (el.getAttribute('type') || '').toLowerCase();
    \\if (type && type.indexOf('javascript') < 0 && type !== 'module') continue;
    \\const src = el.getAttribute('src');
    \\if (src) {
    \\if (!hasExternalScript(src)) {
    \\const external = document.createElement('script');
    \\external.src = src;
    \\document.body.appendChild(external);
    \\}
    \\continue;
    \\}
    \\const code = el.textContent;
    \\if (!code) continue;
    \\const devParseError = typeof window !== 'undefined' && typeof window.__norsaShowParseError === 'function';
    \\const isModule = type === 'module';
    \\// Dev keeps error reporting: eval runs in global scope and throws a
    \\// synchronous SyntaxError the overlay can locate. Production has no
    \\// overlay and its CSP forbids eval, so a script element is injected
    \\// instead (no eval, no unsafe-eval needed).
    \\if (devParseError && !isModule) {
    \\try { window.eval(code); } catch (err) {
    \\if (err instanceof SyntaxError) {
    \\window.__norsaShowParseError(err, code);
    \\} else {
    \\logError(err);
    \\}
    \\}
    \\continue;
    \\}
    \\const injected = document.createElement('script');
    \\if (type) injected.type = type;
    \\injected.textContent = code;
    \\try { document.body.appendChild(injected); } catch (err) {
    \\logError(err);
    \\}
    \\injected.remove();
    \\}
    \\};
    \\
    \\const saveScroll = () => {
    \\history.replaceState(Object.assign({}, history.state, { norsa: true, norsaScroll: { x: window.scrollX, y: window.scrollY } }), '');
    \\};
    \\
    \\const anchorFor = (hash) => {
    \\if (!hash || hash.length < 2) return null;
    \\let id = hash.slice(1);
    \\try { id = decodeURIComponent(id); } catch (err) { return null; }
    \\return id ? document.getElementById(id) : null;
    \\};
    \\
    \\const applyScroll = (url, mode, scroll) => {
    \\if (scroll) { window.scrollTo(scroll.x || 0, scroll.y || 0); return; }
    \\const anchor = anchorFor(url.hash);
    \\if (anchor) { anchor.scrollIntoView(); return; }
    \\if (mode === 'push' || mode === 'pop') window.scrollTo(0, 0);
    \\};
    \\
    \\// mode 'push'/'replace' add or overwrite a history entry, 'pop' renders
    \\// an entry the browser already moved to, and 'refresh' re-renders the
    \\// current url without touching history (used by the dev server).
    \\const navigate = async (target, mode, scroll) => {
    \\const url = urlOf(target);
    \\if (!url) return;
    \\if (url.origin !== location.origin) { fallback(url, mode === 'replace'); return; }
    \\const token = ++sequence;
    \\if (mode === 'push') saveScroll();
    \\const keepScroll = mode === 'refresh' ? { x: window.scrollX, y: window.scrollY } : scroll;
    \\let page = null;
    \\try {
    \\page = await load(url);
    \\} catch (err) {
    \\if (token === sequence) fallback(url, mode === 'replace');
    \\return;
    \\}
    \\// A newer navigation started while this one was in flight: drop it.
    \\if (token !== sequence) return;
    \\if (!page) { fallback(url, mode === 'replace'); return; }
    \\if (mode === 'push') history.pushState({ norsa: true }, '', page.url.href);
    \\else if (mode === 'replace') history.replaceState({ norsa: true }, '', page.url.href);
    \\const apply = () => {
    \\if (token !== sequence) return;
    \\// Tear down the outgoing page scope (timers, sockets, listeners)
    \\// before its DOM is replaced; layout scope survives (see bindings).
    \\try { if (typeof window.__norsaDestroy === 'function') window.__norsaDestroy('page'); } catch (err) { logError(err); }
    \\try {
    \\mergeHead(page.doc);
    \\replaceBody(page.doc);
    \\runScripts(page.doc);
    \\} catch (err) {
    \\logError(err);
    \\fallback(page.url, mode === 'replace');
    \\return;
    \\}
    \\renderedPath = page.url.pathname + page.url.search;
    \\applyScroll(page.url, mode, keepScroll);
    \\// The script block's mount flush ran inside apply(), before this
    \\// navigation's bindings had a chance to settle (loop renders register
    \\// their per-item bindings mid-flush). One flush on the next frame —
    \\// after pushState and the view transition commit — applies everything
    \\// registered during the swap with the new location already in effect.
    \\};
    \\if (mode !== 'refresh' && typeof document.startViewTransition === 'function' && !reducedMotion()) {
    \\try {
    \\let vtApplied = false;
    \\const runApply = () => { if (vtApplied) return; vtApplied = true; apply(); };
    \\const transition = document.startViewTransition(runApply);
    \\if (transition && transition.finished && typeof transition.finished.then === 'function') transition.finished.then(runApply, runApply);
    \\// A stalled transition (hidden tab, interrupted frame production)
    \\// may never invoke its callback: apply directly after a beat so
    \\// the URL and the DOM can never disagree for long.
    \\setTimeout(runApply, 300);
    \\return;
    \\} catch (err) { logError(err); }
    \\}
    \\apply();
    \\};
    \\
    \\document.addEventListener('click', (event) => {
    \\if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    \\const node = event.target;
    \\const anchor = node && typeof node.closest === 'function' ? node.closest('a') : null;
    \\if (!anchor) return;
    \\// `download` and `data-norsa-reload` opt a link out of client navigation.
    \\if (anchor.hasAttribute('download') || anchor.hasAttribute('data-norsa-reload')) return;
    \\const target = anchor.getAttribute('target');
    \\if (target && target !== '_self') return;
    \\const href = anchor.getAttribute('href');
    \\if (!href || href.charAt(0) === '#') return;
    \\const url = urlOf(href);
    \\if (!url || url.origin !== location.origin) return;
    \\// A link that only changes the hash of the current page keeps the
    \\// browser's own scrolling behaviour.
    \\if (url.pathname === location.pathname && url.search === location.search && url.hash !== location.hash) return;
    \\event.preventDefault();
    \\navigate(url.href, 'push', null);
    \\});
    \\
    \\// Warm the HTTP cache for links the pointer (or a touch about to tap)
    \\// is heading for, so the likely next navigation is already fetched.
    \\// Same-origin HTML only, each URL once; failures are silent and the
    \\// navigation load below re-fetches as needed.
    \\const prefetched = new Set();
    \\document.addEventListener('mouseover', (event) => {
    \\const node = event.target;
    \\const anchor = node && typeof node.closest === 'function' ? node.closest('a[href]') : null;
    \\if (!anchor || anchor.hasAttribute('download')) return;
    \\const url = urlOf(anchor.getAttribute('href'));
    \\if (!url || url.origin !== location.origin) return;
    \\if (prefetched.has(url.href)) return;
    \\prefetched.add(url.href);
    \\fetch(url.href, { headers: { accept: 'text/html' } }).catch(() => {});
    \\});
    \\
    \\window.addEventListener('popstate', (event) => {
    \\const state = event.state || {};
    \\const scroll = state.norsaScroll || null;
    \\const url = urlOf(location.href);
    \\if (!url) return;
    \\// Traversal between entries of the same page (hash changes included) has
    \\// nothing to re-render: only the scroll position needs restoring.
    \\if (url.pathname + url.search === renderedPath) {
    \\applyScroll(url, 'keep', scroll);
    \\return;
    \\}
    \\navigate(url.href, 'pop', scroll);
    \\});
    \\
    \\try { history.scrollRestoration = 'manual'; } catch (err) {}
    \\history.replaceState(Object.assign({}, history.state, { norsa: true }), '');
    \\
    \\window.Norsa = Object.assign(window.Norsa || {}, {
    \\nav: (target, replace) => navigate(String(target), replace ? 'replace' : 'push', null),
    \\refresh: () => navigate(location.href, 'refresh', null),
    \\});
    \\})();
;

/// Content-hashed name of the external navigation runtime asset. Kept in sync
/// with `runtime_js`: any change to the runtime changes the hash, so a stale
/// cached copy can never outlive the code that produced it.
pub const asset_hash = blk: {
    @setEvalBranchQuota(1000000);
    break :blk std.hash.Wyhash.hash(0, runtime_js);
};
pub const asset_name = "_norsa.nav." ++ std.fmt.comptimePrint("{x}", .{asset_hash}) ++ ".js";

/// The runtime as a standalone, cacheable JavaScript file. The source already
/// is a self-executing IIFE, so it needs no wrapping before being served.
pub fn runtimeAssetName(allocator: std.mem.Allocator) ![]u8 {
    return allocator.dupe(u8, asset_name);
}

pub fn runtimeAssetJs(allocator: std.mem.Allocator) ![]u8 {
    return allocator.dupe(u8, runtime_js);
}

/// The runtime referenced from `<head>` as an external, cacheable script. The
/// `data-norsa-runtime="nav"` attribute keeps head diffing from re-executing
/// it during a client-side navigation.
pub const script_tag = "<script src=\"/" ++ asset_name ++ "\" " ++ runtime_attribute ++ "=\"nav\"></script>";

/// Places `script_tag` in `document`: before `</head>` when the document has
/// one (the normal case, so the runtime survives every body swap), before
/// `</body>` otherwise, and appended at the end as a last resort. A document
/// that already carries the runtime is returned unchanged.
pub fn injectIntoDocumentAlloc(allocator: std.mem.Allocator, document: []const u8) ![]u8 {
    const marker = runtime_attribute ++ "=\"nav\"";
    if (std.mem.indexOf(u8, document, marker) != null) return allocator.dupe(u8, document);
    if (std.mem.indexOf(u8, document, "</head>")) |index| {
        return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ document[0..index], script_tag, document[index..] });
    }
    if (std.mem.indexOf(u8, document, "</body>")) |index| {
        return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ document[0..index], script_tag, document[index..] });
    }
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ document, script_tag });
}

test "navigation runtime is injected once before the head close tag" {
    const allocator = std.testing.allocator;
    const document = try injectIntoDocumentAlloc(allocator, "<html><head><title>Hi</title></head><body></body></html>");
    defer allocator.free(document);

    const injected = std.mem.indexOf(u8, document, "data-norsa-runtime=\"nav\"") orelse return error.TestUnexpectedResult;
    const head_close = std.mem.indexOf(u8, document, "</head>") orelse return error.TestUnexpectedResult;
    try std.testing.expect(injected < head_close);
    try std.testing.expect(std.mem.indexOf(u8, document, asset_name) != null);
    // the outgoing page scope is torn down before the body swap
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "__norsaDestroy('page')") != null);

    // a second pass recognises the runtime and leaves the document alone
    const again = try injectIntoDocumentAlloc(allocator, document);
    defer allocator.free(again);
    try std.testing.expectEqualStrings(document, again);
}

test "navigation runtime falls back to the body when the head is missing" {
    const allocator = std.testing.allocator;
    const document = try injectIntoDocumentAlloc(allocator, "<html><body><p>Hi</p></body></html>");
    defer allocator.free(document);
    const injected = std.mem.indexOf(u8, document, "data-norsa-runtime=\"nav\"") orelse return error.TestUnexpectedResult;
    const body_close = std.mem.indexOf(u8, document, "</body>") orelse return error.TestUnexpectedResult;
    try std.testing.expect(injected < body_close);
}

test "navigation runtime exposes the client side hooks" {
    // history, the public api and the hot update entry point used by `ns dev`
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "history.pushState") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "window.addEventListener('popstate'") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "nav: (target, replace)") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "refresh: () => navigate(location.href, 'refresh', null)") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "document.startViewTransition") != null);
    // a parse error is reported in place; it must never reload the document
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "__norsaShowParseError") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "location.reload") == null);
    // the script element must never be terminated early by its own source
    try std.testing.expect(std.mem.indexOf(u8, runtime_js, "</") == null);
}
