"use strict";

// Hover + completion documentation for Norsa keywords:
//   * script declarations (let/const/fn) and JavaScript control flow inside
//     <norsa:script>
//   * template directives ({#if ...} {:else ...} {/if}, {#each ...} {/each})
//   * on* event attributes (onclick={handler})
// Shared by the hover provider and the completion provider in extension.js.

const KEYWORDS = {
  let: {
    insert: "let ${1:name} = ${2:value};$0",
    doc: [
      "**`let`** — declares reactive state (inside `<norsa:script>`)",
      "",
      "```nsn",
      "<norsa:script>",
      "    let count = 0;",
      "</norsa:script>",
      "```",
      "",
      "- Reassign it from a handler (`fn increment() { count += 1; }`) and every `{count}` binding in the template updates the DOM.",
      "- The value persists for the lifetime of the page.",
    ].join("\n"),
  },
  const: {
    insert: "const ${1:name} = ${2:value};$0",
    doc: [
      "**`const`** — declares state like `let` (inside `<norsa:script>`)",
      "",
      "```nsn",
      "<norsa:script>",
      "    const title = \"Norsa\";",
      "</norsa:script>",
      "```",
      "",
      "- Norsa compiles `const` to `let` at build time so event handlers can reassign bound state without throwing.",
      "- Use it freely for state; `{title}` bindings read it.",
    ].join("\n"),
  },
  fn: {
    insert: "fn ${1:name}($2) {\n    $0\n}",
    doc: [
      "**`fn`** — Norsa function declaration (inside `<norsa:script>`)",
      "",
      "```nsn",
      "<norsa:script>",
      "    fn increment() {",
      "        count += 1;",
      "    }",
      "</norsa:script>",
      "```",
      "",
      "- Compiles to a standard JavaScript `function`.",
      "- Reference it from the template as an event handler: `onclick={increment}`.",
    ].join("\n"),
  },
  if: {
    insert: "if (${1:condition}) {\n    $0\n}",
    doc: [
      "**`if`** — JavaScript conditional (inside `<norsa:script>`)",
      "",
      "- Evaluated in the browser exactly like standard JavaScript.",
      "- To show or hide **markup**, use the template directive instead: `{#if condition}` … `{/if}`.",
    ].join("\n"),
  },
  ifelse: {
    insert: "if (${1:condition}) {\n    $2\n} else {\n    $0\n}",
    doc: [
      "**`if` / `else`** — JavaScript conditional with a fallback branch (inside `<norsa:script>`)",
      "",
      "- For markup-level branching use `{#if condition}` … `{:else}` … `{/if}` in the template instead.",
    ].join("\n"),
  },
  else: {
    insert: "else {\n    $0\n}",
    doc: [
      "**`else`** — JavaScript else branch (inside `<norsa:script>`)",
      "",
      "- Pairs with an `if` statement in the same script.",
      "- Template conditionals use `{:else}` inside an `{#if}` block instead.",
    ].join("\n"),
  },
  return: {
    insert: "return ${1:value};$0",
    doc: [
      "**`return`** — returns a value from the current `fn` (inside `<norsa:script>`)",
      "",
      "- Works like standard JavaScript; use it when a handler needs to produce a value.",
    ].join("\n"),
  },
  type: {
    insert: "type ${1:name} = ${2:variants}.default('${3:primary}');$0",
    doc: [
      "**`type`** — declares a component prop (inside `<norsa:script>`)",
      "",
      "```nsn",
      "type variant = variants.default('primary');",
      "```",
      "",
      "- Declares `variant` as a prop of this component; `'primary'` is the default key looked up in the `variants` map.",
      "- Callers override it with a plain attribute: `<Button variant=\"secondary\" size=\"lg\">`.",
      "- `{variant}` in the template resolves to the attribute value when supplied, otherwise to the default.",
      "- Must sit on its own line, start with `type ` (with the space), and contain `.default('…')`.",
    ].join("\n"),
  },
  query: {
    insert: "query(\"${1:SELECT id, title FROM todos}\").rows$0",
    doc: [
      "**`query(sql, params)`** — runs SQL against the project database (inside `<norsa:script>`)",
      "",
      "```nsn",
      "<norsa:script>",
      "    const todos = query(\"SELECT id, title FROM todos ORDER BY id DESC\").rows;",
      "    query(\"INSERT INTO todos (title) VALUES ($1)\", [title]);",
      "</norsa:script>",
      "```",
      "",
      "- Runs synchronously and returns `{ rows }`, so read the result as `.rows`.",
      "- Only inside `<norsa:script>`: the call goes through the development server, which runs the SQL against the Postgres database configured in `.env`.",
      "- Use `$1`, `$2`, … placeholders and pass the values in the second argument; never build SQL by concatenating strings.",
      "- Throws when the statement fails, with the database's own error message.",
    ].join("\n"),
  },
  mail: {
    insert: "mail(\"${1:to@example.com}\", \"${2:Subject}\", \"${3:Body}\")$0",
    doc: [
      "**`mail(to, subject, body, html?)`** - asks the server to send an email (inside `<norsa:script>`)",
      "",
      "```nsn",
      "<norsa:script>",
      "    mail(\"you@example.com\", \"Receipt\", \"Thanks for your order!\");",
      "</norsa:script>",
      "```",
      "",
      "- Configured by `MAIL_*` in `.env`; check it with `ns mail:test`.",
      "- Only calls written in this project's sources are accepted, and the recipient must be a string literal.",
    ].join("\n"),
  },
  upload: {
    insert: "upload(${1:file})$0",
    doc: [
      "**`upload(file, fields?)`** - stores a file on the server (inside `<norsa:script>`)",
      "",
      "```nsn",
      "<norsa:script>",
      "    const stored = upload(file);",
      "    // { key, url, size, type, width, height }",
      "</norsa:script>",
      "```",
      "",
      "- Images (PNG, JPEG, GIF, WebP) and PDF only; size capped by `STORAGE_MAX_BYTES`.",
      "- Large photos: `shrinkImage(file, 1024)` first.",
    ].join("\n"),
  },
  validate: {
    insert: "validate(${1:value}, { required: true })$0",
    doc: [
      "**`validate(value, rules)`** - checks one value",
      "",
      "- Returns `{ ok, value, errors, message }`.",
      "- Rules: `required, email, url, integer, number, min, max, minValue, maxValue, oneOf, pattern, custom`.",
    ].join("\n"),
  },
  validateFields: {
    insert: "validateFields(${1:values}, { ${2:name}: { required: true } })$0",
    doc: [
      "**`validateFields(values, schema)`** - checks a whole form",
      "",
      "- Returns `{ ok, values, errors }` with one message per field.",
    ].join("\n"),
  },
  setLocale: {
    insert: "setLocale(\"${1:bn}\")$0",
    doc: [
      "**`setLocale(locale)`** - switches the active language",
      "",
      "- Remembered in localStorage and reflected in `<html lang>`.",
      "- Catalogs come from `setMessages({ en: {...}, bn: {...} })`; strings are read with `t(\"key\")`.",
    ].join("\n"),
  },
  getLocale: {
    insert: "getLocale()$0",
    doc: ["**`getLocale()`** - the active language code (e.g. `en`, `bn`)."].join("\n"),
  },
  setMessages: {
    insert: "setMessages({ en: { ${1:key}: \"${2:Text}\" } })$0",
    doc: ["**`setMessages(catalogs)`** - registers translation catalogs keyed by locale."].join("\n"),
  },
  t: {
    insert: "t(\"${1:key}\")$0",
    doc: [
      "**`t(key, params?)`** - translates a message",
      "",
      "- Falls back to `en`, then to the key itself; `{name}` placeholders come from `params`.",
      "- `tp(key, count)` picks `key.one` / `key.other`.",
    ].join("\n"),
  },
  model: {
    insert: "model(\"${1:orders}\", { ${2:find}: \"SELECT * FROM ${1:orders} WHERE id = $1\" })$0",
    doc: [
      "**`model(name, statements)`** - groups named SQL under one object",
      "",
      "```nsn",
      "const Orders = model(\"orders\", { find: \"SELECT * FROM orders WHERE id = $1\" });",
      "Orders.find(42).first;",
      "```",
      "",
      "- Each method returns `{ rows, first }`; the SQL must be written literally in the project.",
    ].join("\n"),
  },
  shrinkImage: {
    insert: "shrinkImage(${1:file}, ${2:1024}).then((small) => { $0 })",
    doc: ["**`shrinkImage(file, maxSize)`** - resizes an image in the browser before upload; resolves with a PNG `File`."].join("\n"),
  },
  tx: {
    insert: "tx(() => { ${1:query(...);} })$0",
    doc: ["**`tx(fn)`** - runs every `query()` inside `fn` in one transaction: all commit, or all roll back."].join("\n"),
  },
  ws: {
    insert: "ws(\"/_norsa/ws/${1:room}\", (msg) => {\n  $0\n})",
    doc: [
      "**`ws(path, onMessage, onStatus?)`** — joins a WebSocket room on the project server (inside `<norsa:script>`)",
      "",
      "```nsn",
      "<norsa:script>",
      "    let socket = null;",
      "    onMount(() => {",
      "        socket = ws(\"/_norsa/ws/chat/lobby\", (msg) => {",
      "            messages = [...messages, msg.text];",
      "            flush(); // callbacks run outside event handlers",
      "        });",
      "    });",
      "    socket.send({ text: draft });",
      "</norsa:script>",
      "```",
      "",
      "- The path names the room (`/_norsa/ws/<room>`): anything any client in the room sends is broadcast to everyone, the sender included.",
      "- Objects travel as JSON and arrive parsed; strings pass through untouched. Branch on `msg.type` for typed protocols (typing indicators, presence).",
      "- Reconnects with backoff automatically; the optional status callback hears `\"open\"`, `\"close\"` and `\"error\"`. One socket per path — re-calling `ws()` replaces the callbacks.",
      "- Relay only: nothing is stored, so a message sent while you are away is gone. Needs a running server (`ns dev` / `ns serve`); on static hosting it retries quietly.",
    ].join("\n"),
  },
  onDestroy: {
    insert: "onDestroy(() => {\n  $0\n})",
    doc: [
      "**`onDestroy(fn)`** — teardown for the scope it was registered in (inside `<norsa:script>`)",
      "",
      "```nsn",
      "<norsa:script>",
      "    let timer = 0;",
      "    onMount(() => {",
      "        timer = setInterval(tick, 4000);",
      "        onDestroy(() => clearInterval(timer));",
      "    });",
      "</norsa:script>",
      "```",
      "",
      "- Registered in a **page** script, it runs just before client-side navigation swaps the body away; registered in a **layout** script, it runs only on full unload — layouts persist across navigations while their scripts re-evaluate.",
      "- Pair it with `onMount` for anything a page starts: intervals, WebSockets, window listeners. Callbacks run once, newest first; a throwing callback is reported and never blocks the rest.",
      "- Accepts a function, a list, or an object of functions, like `onMount`.",
    ].join("\n"),
  },
  flush: {
    insert: "flush()$0",
    doc: [
      "**`flush()`** — re-renders bindings now (inside `<norsa:script>`)",
      "",
      "- Event handlers flush automatically after they run, so plain handlers never need it.",
      "- Call it after mutating state inside async callbacks — timers, `fetch().then(...)`, WebSocket `onMessage` — or the change stays invisible until the next interaction.",
    ].join("\n"),
  },
  __norsaData: {
    insert: "__norsaData.${1:name}.rows$0",
    doc: [
      "**`__norsaData`** — rows seeded by `<norsa:data>` blocks (inside `<norsa:script>` and bindings)",
      "",
      "```nsn",
      "<norsa:data>",
      "    posts: SELECT id, title FROM posts",
      "</norsa:data>",
      "",
      "const posts = __norsaData.posts.rows;",
      "```",
      "",
      "- Keyed by declaration name; each entry has the same `{ rows }` shape `query()` returns, already fetched by the server for this render.",
      "- `$slug` and `$user.username` tokens in the SQL are bound by the server; the browser makes no `/_norsa/query` request for seeded data.",
      "- With no `DB_*` settings every entry seeds `{ rows: [] }`.",
    ].join("\n"),
  },
  formData: {
    insert: "formData()$0",
    doc: [
      "**`formData()`** — the fields submitted to the current form action (inside `<norsa:script>`)",
      "",
      "```nsn",
      "<form method=\"POST\" action=\"?/create\">",
      "    <input type=\"text\" name=\"title\" />",
      "</form>",
      "",
      "<norsa:script>",
      "    const title = formData().title;",
      "</norsa:script>",
      "```",
      "",
      "- Returns `{ field: value }` for the submitted form, or `{}` on a plain page load, so it never needs a guard.",
      "- Read it at the top level of the script: the same values are still there when an `Actions` handler runs.",
    ].join("\n"),
  },
  Actions: {
    insert: "Actions = { ${1:create} };$0",
    doc: [
      "**`Actions`** — form action handlers for the page (inside `<norsa:script>`)",
      "",
      "```nsn",
      "fn create() {",
      "    query(\"INSERT INTO todos (title) VALUES ($1)\", [formData().title]);",
      "}",
      "",
      "Actions = { create };",
      "```",
      "",
      "- A form posting to `?/create` runs `Actions.create()` once the page has rendered.",
      "- Inside the handler, `formData()` holds the submitted fields.",
      "- Returning a truthy value revisits the page path, so the script's `query()` fetches the rows after the write instead of the ones it read before.",
      "- Handlers run in the browser, so they need the page's script to load.",
    ].join("\n"),
  },
  goto: {
    insert: "goto('${1:/path}')$0",
    doc: [
      "**`goto(url)`** — navigates to another page and adds a history entry",
      "",
      "```nsn",
      "<norsa:script>",
      "    fn openHome() {",
      "        goto('/about/home');",
      "    }",
      "</norsa:script>",
      "```",
      "",
      "- Paths resolve against the current page, so a relative target works too.",
      "- Same-origin pages are swapped in place by the navigation runtime; other origins fall back to a normal browser navigation.",
      "- Use `redirect(url)` when the current page should not stay in the history.",
      "- A top-level `goto('/x')` is answered by the server with a 302 before any markup. Add a delay — `goto('/x', 2000)` or `goto('/x', { delay: 2000 })` — to run in the browser after the page has loaded instead.",
    ].join("\n"),
  },
  redirect: {
    insert: "redirect('${1:/path}')$0",
    doc: [
      "**`redirect(url, options?)`** — navigates to another page, replacing the current history entry",
      "",
      "- Same navigation as `goto(url)`, but pressing Back returns to the page before the current one instead of to the page that redirected.",
      "- A top-level `redirect('/x')` is answered by the server with a 302 before any markup. Add a delay — `redirect('/x', 2000)` or `redirect('/x', { delay: 2000 })` — to keep the page on screen for that long and navigate from the browser.",
      "- Handy in an `onMount` callback for a page that should never be shown again.",
    ].join("\n"),
  },
  onMount: {
    insert: "onMount({ ${1:handler} });$0",
    doc: [
      "**`onMount(fn)`** — runs a callback once the page has mounted (inside `<norsa:script>`)",
      "",
      "```nsn",
      "fn focusSearch() {",
      "    document.querySelector('input')?.focus();",
      "}",
      "",
      "onMount({ focusSearch });",
      "```",
      "",
      "- Accepts a function, an array of functions, or an object of functions.",
      "- Callbacks run after the first flush and before the `load` event, so the bound markup is already on screen.",
      "- A callback registered after mounting runs immediately.",
    ].join("\n"),
  },
};

const DIRECTIVES = {
  "#if": [
    "**`{#if condition}`** — template conditional block",
    "",
    "Renders the markup while `condition` (a JavaScript expression, evaluated in the browser) is truthy.",
    "",
    "- Branches: `{:else if condition}`, `{:else}` — then close with `{/if}`.",
    "- The space after `if` is required: `{#if open}`.",
    "- Nesting `{#if}` blocks is allowed.",
  ].join("\n"),
  ":else if": [
    "**`{:else if condition}`** — additional branch of an `{#if}` block",
    "",
    "- Must follow an `{#if}` or another `{:else if}`.",
    "- The space after `else` is required: `{:else if count > 2}`.",
  ].join("\n"),
  ":else": [
    "**`{:else}`** — fallback branch of an `{#if}` block",
    "",
    "- Must be the last branch before `{/if}`.",
    "- Written exactly `{:else}` (no condition).",
  ].join("\n"),
  "/if": [
    "**`{/if}`** — closes an `{#if}` block",
    "",
    "- Must match the number of open `{#if}` blocks (nesting allowed).",
  ].join("\n"),
  "#each": [
    "**`{#each list as item}`** — template loop block",
    "",
    "Renders the markup once per element of `list` (a JavaScript expression, evaluated in the browser), binding each element to `item`.",
    "",
    "- The ` as item` binding is required: `{#each data.users as user}`.",
    "- Close with `{/each}`; nesting is allowed, including `{#if}` blocks and event handlers inside the loop.",
    "- Bindings inside the block (`{user.name}`) update per item on every flush.",
  ].join("\n"),
  "/each": [
    "**`{/each}`** — closes a `{#each}` block",
    "",
    "- Must match the number of open `{#each}` blocks (nesting allowed).",
  ].join("\n"),
};

// Bindings the compiler itself provides, with hover text. `slug` is injected
// by the router (src/router.zig) as `const slug = "…"` for dynamic routes, so
// it resolves in the page and in everything it renders.
const BINDINGS = {
  page: [
    "**`{page.*}`** — state about the current response",
    "",
    "Available in every page, layout and component:",
    "",
    "- `{page.url}` — the request target the page was rendered for, e.g. `/products/pen`.",
    "- `{page.status}` — the HTTP status of the response, e.g. `404`.",
    "- `{page.error.message}` — the error message; `page.error` is `null` on a successful response.",
    "",
    "`src/pages/error.nsn` uses these to render its own not-found and failure views.",
  ].join("\n"),
  slug: [
    "**`{slug}`** — current route parameter",
    "",
    "The last path segment of the request URL, e.g. `pen` for `/products/pen`.",
    "",
    "- Available on dynamic routes only — pages under a directory named `[slug]`, such as `src/pages/products/[slug]/page.nsn`.",
    "- Norsa injects `const slug = \"…\"` into the page at build time, so it behaves like any other state read by a binding.",
    "- The same value can be printed inline with the `<slug />` outlet.",
  ].join("\n"),
};

// Snippet forms of the directives above, served by the completion provider in
// extension.js rather than by the snippet file. '#' and ':' are not word
// characters for this language (see language-configuration.json `wordPattern`),
// so VS Code pairs the typed word 'if' with a '#if' prefix only by accident of
// fuzzy matching, and never triggers while the word is still empty ('{#').
// Owning the replace range and the filterText makes both the '{#' and the bare
// '#if' forms behave. `label` doubles as filterText: it has to contain every
// character of the replaced text ('{#i', '#i') in order.
const DIRECTIVE_SNIPPETS = [
  { prefix: "#if", label: "{#if condition}", body: "{#if ${1:condition}}\n    $0\n{/if}", doc: DIRECTIVES["#if"] },
  {
    prefix: "#ifelse",
    label: "{#if condition} {:else}",
    body: "{#if ${1:condition}}\n    $2\n{:else}\n    $0\n{/if}",
    doc: DIRECTIVES["#if"],
  },
  {
    prefix: "#each",
    label: "{#each list as item}",
    body: "{#each ${1:list} as ${2:item}}\n    $0\n{/each}",
    doc: DIRECTIVES["#each"],
  },
  { prefix: ":else", label: "{:else}", body: "{:else}$0", doc: DIRECTIVES[":else"] },
  { prefix: ":elseif", label: "{:else if condition}", body: "{:else if ${1:condition}}$0", doc: DIRECTIVES[":else if"] },
  { prefix: "/if", label: "{/if}", body: "{/if}", doc: DIRECTIVES["/if"] },
  { prefix: "/each", label: "{/each}", body: "{/each}", doc: DIRECTIVES["/each"] },
];

// Bindings worth completing inside '{ … }'. `slug` only exists on dynamic
// routes, so extension.js offers it only for files under a `[slug]` directory.
// The insert carries its own '}' because the provider swallows the editor's
// auto-closed brace when there is one.
const BINDING_SNIPPETS = [
  { prefix: "page", label: "{page.url}", insert: "page.url}", doc: BINDINGS.page, always: true },
  {
    prefix: "page.error",
    label: "{page.error.message}",
    insert: "page.error.message}",
    doc: BINDINGS.page,
    always: true,
  },
  { prefix: "slug", label: "{slug}", insert: "slug}", doc: BINDINGS.slug },
];

/// Typed text that could become a template directive or binding, plus how far
/// back from the cursor it starts: '{', '{#', '{#i', '{:e', '{/if' — and the
/// brace-less forms '#if', ':else', '/each', which is how the old snippet
/// prefixes were meant to be typed. Returns null inside a tag or comment,
/// right after a '<', or when nothing known can follow what was typed.
/// `back` is a count of characters, not an index, so it stays valid once the
/// caller turns it into a column on a line other than the first.
function getTemplateContext(text) {
  // '<div class="' … '>' is markup, not a template position. Scanning the
  // whole prefix (not just the line) keeps multi-line tags covered.
  if (text.lastIndexOf("<") > text.lastIndexOf(">")) return null;
  const withBrace = /\{([A-Za-z0-9_:#\/]*)$/.exec(text);
  let start;
  let typed;
  if (withBrace) {
    start = withBrace.index;
    typed = withBrace[1];
  } else {
    const bare = /([#:/][A-Za-z0-9_:]*)$/.exec(text);
    if (!bare) return null;
    start = bare.index;
    typed = bare[1];
    // 'label:' and 'foo#bar' end in ':'/'#' too, but they are words, not a
    // directive being typed at a boundary.
    if (start > 0 && WORD_CHAR.test(text[start - 1])) return null;
  }
  // '</' belongs to the closing-tag completions, not to '{/if}'.
  if (start > 0 && text[start - 1] === "<") return null;
  const directives = DIRECTIVE_SNIPPETS.filter((entry) => entry.prefix.startsWith(typed));
  const bindings = BINDING_SNIPPETS.filter((entry) => entry.prefix.startsWith(typed));
  if (!directives.length && !bindings.length) return null;
  return { typed, back: text.length - start, directives, bindings };
}

const WORD_CHAR = /[A-Za-z0-9_$]/;

function getWordAt(text, offset) {
  if (
    offset > 0 &&
    offset < text.length &&
    !WORD_CHAR.test(text[offset]) &&
    WORD_CHAR.test(text[offset - 1])
  ) {
    offset--;
  }
  let start = offset;
  while (start > 0 && WORD_CHAR.test(text[start - 1])) start--;
  let end = offset;
  while (end < text.length && WORD_CHAR.test(text[end])) end++;
  if (start === end) return null;
  return { word: text.slice(start, end), start, end };
}

function isInsideScript(text, offset) {
  const before = text.slice(0, offset).toLowerCase();
  const open = before.lastIndexOf("<norsa:script");
  if (open === -1) return false;
  // The opening tag must be closed ('<norsa:script>') — while it is still
  // being typed the cursor is on a tag, not inside a script block, and
  // keyword completions would hide the <norsa:script> snippet.
  const openEnd = before.indexOf(">", open);
  if (openEnd === -1) return false;
  const close = before.lastIndexOf("</norsa:script");
  return openEnd > close;
}

function getDirectiveAt(text, offset) {
  if (offset <= 0) return null;
  const lineStart = text.lastIndexOf("\n", offset - 1) + 1;
  const brace = text.lastIndexOf("{", offset - 1);
  if (brace < lineStart) return null;
  const close = text.indexOf("}", brace + 1);
  if (close === -1 || offset > close) return null;
  const first = text[brace + 1];
  if (first !== "#" && first !== ":" && first !== "/") return null;
  let k = brace + 1;
  while (k < close && !/\s/.test(text[k])) k++;
  let name = text.slice(brace + 1, k);
  if (name === ":else" && /^\s+if\b/.test(text.slice(k, close))) {
    name = ":else if";
    k = text.indexOf("if", k) + 2;
  }
  if (!Object.prototype.hasOwnProperty.call(DIRECTIVES, name)) return null;
  if (offset < brace + 1 || offset >= k) return null;
  return { name, start: brace + 1, end: k };
}

/// The identifier at `offset` when it sits inside a `{ … }` binding that is
/// not a directive ('{#if …}', '{:else}', '{/if}').
function getBindingAt(text, offset) {
  if (offset <= 0) return null;
  const brace = text.lastIndexOf("{", offset - 1);
  if (brace === -1) return null;
  const close = text.indexOf("}", brace + 1);
  if (close === -1 || offset > close) return null;
  const first = text[brace + 1];
  if (first === "#" || first === ":" || first === "/") return null;
  const word = getWordAt(text, offset);
  if (!word) return null;
  if (word.start <= brace || word.end > close) return null;
  return word;
}

function getEventAttributeAt(text, offset) {
  const word = getWordAt(text, offset);
  if (!word || !/^on[a-z]+$/.test(word.word)) return null;
  let lt = offset;
  while (lt > 0) {
    const char = text[lt - 1];
    if (char === "<") break;
    if (char === ">") return null;
    lt--;
  }
  if (lt === 0 || text[lt - 1] !== "<") return null;
  let gt = offset;
  while (gt < text.length && text[gt] !== ">") gt++;
  if (word.start < lt || word.end > gt) return null;
  const before = text.slice(lt, word.start);
  if ((before.split('"').length - 1) % 2 !== 0) return null;
  if ((before.split("'").length - 1) % 2 !== 0) return null;
  return { name: word.word, start: word.start, end: word.end };
}

const BIND_ATTRIBUTES = ["bind:value", "bind:checked", "bind:group", "bind:files", "bind:open", "bind:this"];

function bindAttributeDoc(name) {
  const docs = {
    "bind:value": [
      "**`bind:value={state}`** — two-way value for `<input>`, `<textarea>` and `<select>`",
      "",
      "- Desugars to `value={state}` plus an `input` listener that writes the field back into `state`.",
      "- `type=\"number\"` and `type=\"range\"` bind numbers; a `multiple` select binds an array of values.",
    ],
    "bind:checked": [
      "**`bind:checked={state}`** — two-way boolean for `<input type=\"checkbox\">`",
      "",
      "- Desugars to `checked={state}` plus a `change` listener that writes `event.target.checked` back.",
    ],
    "bind:group": [
      "**`bind:group={state}`** — one value for radios, an array for checkboxes",
      "",
      "- Radios sharing a group set `state` to the checked input's `value`.",
      "- Checkboxes add their `value` to the array when checked and remove it when unchecked.",
    ],
    "bind:files": [
      "**`bind:files={state}`** — the `FileList` of `<input type=\"file\">`",
      "",
      "- Read-only by nature: the DOM forbids assigning `input.files`, so only the `change` direction exists.",
    ],
    "bind:open": [
      "**`bind:open={state}`** — the open state of `<details>` or `<dialog>`",
      "",
      "- Reads and writes the element's `open` property; updates on `toggle` (details) or `close` (dialog).",
    ],
    "bind:this": [
      "**`bind:this={element}`** — the DOM element itself",
      "",
      "- Assigns the node once it exists, e.g. `<canvas bind:this={canvas}>` for drawing code.",
    ],
  }[name];
  return (docs || []).join("\n");
}

/// What is being typed for a bind attribute inside an open tag: 'bind', 'bind:v',
/// ... Returns the full typed prefix and where it starts.
function getBindCompletionContext(text, offset) {
  let lt = offset;
  while (lt > 0) {
    const char = text[lt - 1];
    if (char === "<") break;
    if (char === ">") return null;
    lt--;
  }
  if (lt === 0 || text[lt - 1] !== "<") return null;
  const lineStart = text.lastIndexOf("\n", offset - 1) + 1;
  const before = text.slice(lineStart, offset);
  const match = /(?:^|\s)(bind:?)([a-z]*)$/.exec(before);
  if (!match) return null;
  const typed = match[1] + match[2];
  const start = lineStart + match.index + match[0].indexOf("bind");
  return { typed, start };
}

/// `bind:value` (or any supported target) inside an open tag.
function getBindAttributeAt(text, offset) {
  const word = getWordAt(text, offset);
  if (!word) return null;
  let start = word.start;
  let end = word.end;
  if (start >= 5 && text.slice(start - 5, start) === "bind:") {
    start -= 5;
  } else if (word.word === "bind" && text[end] === ":") {
    let k = end + 1;
    while (k < text.length && WORD_CHAR.test(text[k])) k++;
    end = k;
  }
  const name = text.slice(start, end);
  if (!BIND_ATTRIBUTES.includes(name)) return null;
  let lt = start;
  while (lt > 0) {
    const char = text[lt - 1];
    if (char === "<") break;
    if (char === ">") return null;
    lt--;
  }
  if (lt === 0 || text[lt - 1] !== "<") return null;
  const before = text.slice(lt, start);
  if ((before.split('"').length - 1) % 2 !== 0) return null;
  if ((before.split("'").length - 1) % 2 !== 0) return null;
  return { name, start, end };
}

function eventAttributeDoc(name) {
  const event = name.slice(2);
  return [
    "**`" + name + "={handler}`** — Norsa event attribute",
    "",
    "Runs `handler` for each `" + event + "` event on the element.",
    "",
    "- The value must be a single `{expression}` that evaluates to a function, e.g. `onclick={increment}`.",
    "- Norsa wires it with `addEventListener` at build time; the handler runs in the browser.",
  ].join("\n");
}

/// True when `offset` sits inside an open tag ('<a …|… >'), not in text.
function insideTag(text, offset) {
  let i = offset;
  while (i > 0) {
    const char = text[i - 1];
    if (char === "<") return true;
    if (char === ">") return false;
    i--;
  }
  return false;
}

/// `urlMatch` inside a tag. It guards the `:attr` directives written after it:
/// `urlMatch():class="{active}"` compares the element's own `href` with the
/// current url, `urlMatch('test2'):class` compares the last path segment.
function getUrlMatchAt(text, offset) {
  const word = getWordAt(text, offset);
  if (!word || word.word !== "urlMatch") return null;
  if (!insideTag(text, word.start)) return null;
  return { start: word.start, end: word.end };
}

/// `:class`, `:style`, … — an attribute applied only while its expression is
/// truthy. The word itself loses the ':' to the word pattern, so the caller
/// looks at the character before it.
function getConditionalAttributeAt(text, offset) {
  const word = getWordAt(text, offset);
  if (!word || word.start === 0) return null;
  if (text[word.start - 1] !== ":") return null;
  if (!insideTag(text, word.start)) return null;
  return { start: word.start - 1, end: word.end, name: word.word };
}

function urlMatchDoc() {
  return [
    "**`urlMatch(…):attr`** — Norsa attribute directive",
    "",
    "Applies the attribute only while the current url matches:",
    "",
    "```nsn",
    "<a urlMatch():class=\"{active}\" href=\"/home\">Home</a>",
    "<a urlMatch('test2'):class=\"{active}\" href=\"/test2\">Test 2</a>",
    "```",
    "",
    "- With no argument, the element's own `href` is compared with the current url.",
    "- A pattern without `/` is compared with the last path segment; a pattern containing `/` with the whole path.",
    "- The expression is re-evaluated after every client-side navigation, so the active link follows the page.",
  ].join("\n");
}

function conditionalAttributeDoc(name) {
  return [
    "**`:" + name + "=\"{expr}\"`** — conditional attribute",
    "",
    "Sets `" + name + "` on the element only while `expr` is truthy, and removes it otherwise.",
    "",
    "```nsn",
    "<button :disabled=\"{saving}\" class=\"{base}\">Save</button>",
    "```",
    "",
    "- Combine it with a `urlMatch(…)` guard to react to navigation: `urlMatch():class=\"{active}\"`.",
    "- The expression is evaluated in the browser and re-applied on every flush.",
  ].join("\n");
}

/// Cursor hover lookup: template directive > urlMatch / :attr > on* attribute >
/// binding > script keyword.
function getKeywordHover(text, offset) {
  const guard = getUrlMatchAt(text, offset);
  if (guard) return { documentation: urlMatchDoc(), start: guard.start, end: guard.end };
  const conditional = getConditionalAttributeAt(text, offset);
  if (conditional) {
    return {
      documentation: conditionalAttributeDoc(conditional.name),
      start: conditional.start,
      end: conditional.end,
    };
  }
  const directive = getDirectiveAt(text, offset);
  if (directive) {
    return {
      documentation: DIRECTIVES[directive.name],
      start: directive.start,
      end: directive.end,
    };
  }
  const bind = getBindAttributeAt(text, offset);
  if (bind) {
    return {
      documentation: bindAttributeDoc(bind.name),
      start: bind.start,
      end: bind.end,
    };
  }
  const attr = getEventAttributeAt(text, offset);
  if (attr) {
    return {
      documentation: eventAttributeDoc(attr.name),
      start: attr.start,
      end: attr.end,
    };
  }
  // '{slug}' — a binding the compiler itself provides, not a script keyword.
  if (!isInsideScript(text, offset)) {
    const binding = getBindingAt(text, offset);
    if (binding && Object.prototype.hasOwnProperty.call(BINDINGS, binding.word)) {
      return {
        documentation: BINDINGS[binding.word],
        start: binding.start,
        end: binding.end,
      };
    }
  }
  const word = getWordAt(text, offset);
  if (!word) return null;
  const entry = KEYWORDS[word.word];
  if (!entry) return null;
  if (!isInsideScript(text, offset)) return null;
  return { documentation: entry.doc, start: word.start, end: word.end };
}

/// Guards the keyword completion list: no keywords after '.', inside strings,
/// or inside comments.
function keywordContextOk(linePrefix) {
  if (/\.\w*$/.test(linePrefix)) return false;
  const blockOpen = linePrefix.lastIndexOf("/*");
  const blockClose = linePrefix.lastIndexOf("*/");
  if (blockOpen !== -1 && blockOpen > blockClose) return false;
  const lineComment = linePrefix.indexOf("//");
  if (lineComment !== -1 && linePrefix[lineComment - 1] !== ":") return false;
  const doubleQuotes = (linePrefix.match(/"/g) || []).length;
  const singleQuotes = (linePrefix.match(/'/g) || []).length;
  if (doubleQuotes % 2 === 1 || singleQuotes % 2 === 1) return false;
  return true;
}

module.exports = {
  KEYWORDS,
  BINDINGS,
  DIRECTIVE_SNIPPETS,
  BINDING_SNIPPETS,
  getKeywordHover,
  BIND_ATTRIBUTES,
  bindAttributeDoc,
  getBindAttributeAt,
  getBindCompletionContext,
  getTemplateContext,
  isInsideScript,
  keywordContextOk,
};
