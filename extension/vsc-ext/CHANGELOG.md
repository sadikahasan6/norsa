# Change Log

All notable changes to the "norsa" extension will be documented in this file.

Check [Keep a Changelog](http://keepachangelog.com/) for recommendations on how to structure this file.

## [Unreleased]

- `bind:` two-way attributes (`bind:value`, `bind:checked`, `bind:group`, `bind:files`, `bind:open`, `bind:this`): the attribute name is highlighted as a Norsa keyword, completed inside tags with a `{state}` placeholder, available as a `bind` snippet, and documented on hover (including the exact desugaring each one emits)
- `ws(path, onMessage, onStatus?)` WebSocket rooms: highlighted as a runtime global, completed as a snippet, and documented on hover (room path, JSON framing, reconnect, relay-only semantics)
- `onDestroy(fn)` lifecycle teardown: highlighted as a runtime global, snippet + hover documenting page-scope (fires before client-side navigation) vs layout-scope (fires on unload) semantics
- `flush()` re-render helper: highlighted, completed, and hovered
- `<norsa:data>` server data blocks: named `SELECT` declarations run by the server at render time and seeded as `window.__norsaData` (same `{ rows }` shape as `query()`), with `$slug` / `$user.username` bound server-side — highlighted as SQL with declaration names and parameters, completed as a tag snippet, documented on hover, masked in diagnostics and Prettier formatting, and `__norsaData` completed/hovered in scripts. Zed grammar setup learns the same SQL injection.
- Component tags report an error when no matching `.nsn` file exists, with a "Did you mean" suggestion and a quick fix to replace the tag name
- Component attribute completions read the component's `type … default(…)` props and `{#if …}` props, and complete variant values from the named `variants.default(…)` map

- Diagnostic scanner now separates markup prose from JavaScript: apostrophes in text such as “What's included” no longer start a string and falsely report unclosed tags
- Double quotes auto-close consistently in Norsa files, including after a word; single-quote auto-pairing is removed so apostrophes in prose stay normal
- `<form>` tags get their own rule: `method` and `action` are highlighted as the attributes Norsa gives meaning to, and the handler name in `action="?/create"` is highlighted too
- `Actions`, `query`, `formData`, `goto`, `redirect` and `onMount` are highlighted inside `<norsa:script>`, and `Actions` / form-to-action snippets are available
- Completions and hovers for the script helpers the runtime provides: `query(sql, params)`, `formData()`, `Actions`, `goto(url)`, `redirect(url)` and `onMount(fn)`. They previously had no editor support at all
- `{page.url}`, `{page.status}` and `{page.error.message}` complete in every template and are documented on hover, and `{page.url}` / `{page.error.message}` are offered as bindings
- Hovers for the attribute directives: `urlMatch(…):class` (with or without a pattern) and conditional attributes such as `:class` and `:disabled`
- Directive completions that fire as you type: `#if`, `#each`, `:else`, and closers such as `/if` and `/each`. They previously existed only as snippets, but `#` and `:` are not part of the word pattern, so `#if` and `#each` never expanded
- Binding completions inside tags and expressions (`{title}`, `onclick`, `bind:value`, `style:color`, …), triggered by `{`, `:`, or a key name
- Route parameter support in dynamic `[slug]` pages: `{slug}` completes (wherever the page lives) and hovers, and `<slug />` is completed and documented as the outlet it is
- Hover descriptions for SVG `svg` and `path` tags
- Fixed `<norsa:script>` formatting: the internal tag mask shifted the source width, so a character could be dropped after the closing tag and output was not idempotent
- Prettier formatting for `.nsn` files via the bundled `prettier-plugin-norsa.js` (protects `<norsa:head>`, `<slot />`, and component tag casing)
- Component suggestions: typing `<` in `.nsn` files suggests `<Component />` for `.nsn` files found under `src/` (except `page.nsn`, `layout.nsn`, and `pages/`)
- Hover descriptions for tags in `.nsn` files (Norsa directives, components, and HTML elements)
- Initial release