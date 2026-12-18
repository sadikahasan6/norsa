"use strict";

const TAG_NAME_CHAR = /[A-Za-z0-9:_-]/;

const norsaTags = {
  "norsa:head": [
    "**`<norsa:head>`** — Norsa directive",
    "",
    "Content between `<norsa:head>` and `</norsa:head>` is extracted at build time and injected into the document `<head>`.",
    "",
    "- Head content from the page is merged with the layout head.",
    "- A `<title>` in the page replaces the layout title.",
    "- Both tags must be written exactly as `<norsa:head>` and `</norsa:head>`.",
  ].join("\n"),
  "norsa:api": [
    "**`<norsa:api>`** - Norsa JSON endpoint block",
    "",
    "```nsn",
    "<norsa:api>",
    "  GET list: SELECT id, name FROM items ORDER BY id",
    "  POST create(name: required): INSERT INTO items (name) VALUES ($body.name)",
    "</norsa:api>",
    "```",
    "",
    "- Lives under `src/api/**` and answers JSON - no page is involved.",
    "- One `METHOD name(rules)?: SQL` per line; values bind as protocol parameters (`$body.field`, `$query.name`, `$slug`, `$user.username`, `$header.x_api_key`).",
    "- Rules validate and coerce fields before the SQL runs.",
  ],
  "norsa:script": [
    "**`<norsa:script>`** — Norsa client script",
    "",
    "Holds the page's client-side state and handlers. Everything inside is compiled to JavaScript:",
    "",
    "- `const` / `let` declare reactive state used by `{bindings}` in the template (`const` compiles to `let`).",
    "- `fn name() { … }` declares a handler (compiled to `function`).",
    "- Inline handlers: `onclick={increment}` — any `on*` attribute whose value is a single `{expression}` becomes an event listener.",
    "",
    "Both tags must be written exactly as `<norsa:script>` and `</norsa:script>`.",
  ].join("\n"),
  "norsa:data": [
    "**`<norsa:data>`** — Norsa server data",
    "",
    "Declares read queries the server runs while the page renders; the rows seed `window.__norsaData` in the same `{ rows }` shape `query()` returns:",
    "",
    "```nsn",
    "<norsa:data>",
    "    posts: SELECT id, title FROM posts WHERE active = 1",
    "    post: SELECT id, title FROM posts WHERE slug = $slug",
    "</norsa:data>",
    "",
    "const posts = __norsaData.posts.rows;",
    "```",
    "",
    "- One `name: SQL` declaration per line; `SELECT` only, one statement each. Writes stay with form actions and `query()`.",
    "- `$slug` (the dynamic route segment) and `$user.username` (the signed-in user) are bound by the server as parameters.",
    "- Rows ride with the document — per request under `ns serve`, baked in by `ns build` — so no `/_norsa/query` round trip, including on static hosts.",
    "- With no `DB_*` settings the rows are empty; with a database configured, a broken declaration fails the render.",
    "",
    "Both tags must be written exactly as `<norsa:data>` and `</norsa:data>`.",
  ].join("\n"),
  /**
   * Hover documentation for the `<slug />` outlet in Norsa templates.
   * The same route parameter is available through the `{slug}` binding.
   */
  slug: [
    "**`<slug />`** — Norsa dynamic route outlet",
    "",
    "Replaced at build time with the last path segment of the request URL: a page at `src/pages/products/[slug]/page.nsn` renders `/products/pen` with `pen` in its place.",
    "",
    "- The marker must be written exactly as `<slug />` (with the space) to be recognized.",
    "- It is only substituted on dynamic (`[slug]`) routes; on a static page it is left in the output as an unknown element.",
    "- The same value is available as the `{slug}` binding.",
  ].join("\n"),
  slot: [
    "**`<slot />`** — Norsa insertion point",
    "",
    "Replaced at build time with other content:",
    "",
    "- In a **layout** (`src/pages/layout.nsn`): the body of the current page.",
    "- In a **component** (`src/Name.nsn`): the children written between the component tags.",
    "",
    "The marker must be written exactly as `<slot />` (with the space) to be recognized.",
  ].join("\n"),
  "let": [
    "**`<let>`** — Norsa reactive state",
    "",
    "Declares a reactive variable whose value is updated when the expression changes.",
    "",
    "- `<let x={expr} />` — self-closing; declares `x` with the initial value of `expr`.",
    "- `<let x={expr}>…</let>` — declares `x` and updates it whenever `expr` changes; children are rendered with the current value of `x`.",
  ].join("\n"),
};

function componentDoc(name, templatePath) {
  const lines = [
    "**`<" + name + ">`** — Norsa component",
    "",
    "Expanded at build time: the tag is replaced with the template in `" + name + ".nsn`, searched recursively under `src/` (excluding `pages/`, matched case-insensitively).",
    "",
    "- Children between `<" + name + ">` and `</" + name + ">` replace every `<slot />` in the component template.",
    "- Write `<" + name + " />` to render the component without children.",
  ];
  if (templatePath) {
    lines.push("- Template: `" + templatePath + "`.");
  } else {
    lines.push("- If no matching file exists, the build fails with `ComponentNotFound`.");
  }
  return lines.join("\n");
}

const htmlTags = {
  a: "**`<a>`** — Creates a hyperlink to a URL, file, in-page target, or email address.",
  abbr: "**`<abbr>`** — Represents an abbreviation or acronym; add a `title` attribute with the expansion.",
  address: "**`<address>`** — Contains the contact information for its nearest `<article>` or `<body>` ancestor.",
  area: "**`<area>`** — Defines a clickable region inside an image map (`<map>`); usually self-closing.",
  article: "**`<article>`** — Represents a self-contained piece of content that could stand on its own (post, card, comment).",
  aside: "**`<aside>`** — Content tangentially related to the surrounding content (sidebars, related links).",
  audio: "**`<audio>`** — Embeds sound content; use with `<source>` for multiple formats and optional fallback text.",
  b: "**`<b>`** — Draws attention to text without conveying extra importance (bold).",
  base: "**`<base>`** — Specifies the base URL for all relative URLs in the document; must appear in `<head>`.",
  bdi: "**`<bdi>`** — Isolates a span of text whose directionality might differ from the surrounding text.",
  bdo: "**`<bdo>`** — Overrides the current text direction for its contents.",
  blockquote: "**`<blockquote>`** — Indicates an extended quotation from another source; cite it with the `cite` attribute.",
  body: "**`<body>`** — Represents the document content; usually omitted because the parser creates it.",
  br: "**`<br>`** — Produces a line break.",
  button: "**`<button>`** — Clickable button for submitting forms or triggering an action; prefer it over a styled `<div>`.",
  canvas: "**`<canvas>`** — Provides a drawable region controlled with JavaScript for graphics, games, or data visualization.",
  caption: "**`<caption>`** — Represents the title of a `<table>`; must be its first child.",
  cite: "**`<cite>`** — Titles a creative work (book, song, film); the text itself is not the author.",
  code: "**`<code>`** — Represents a fragment of computer code; combine with `<pre>` for multi-line listings.",
  col: "**`<col>`** — Defines a column within a `<colgroup>`; allows styling or sizing whole columns.",
  colgroup: "**`<colgroup>`** — Groups one or more `<col>` elements to apply column-level properties.",
  data: "**`<data>`** — Associates a machine-readable value with human-readable text.",
  datalist: "**`<datalist>`** — Provides predefined options for an `<input>` via its `list` attribute; options may be hidden.",
  dd: "**`<dd>`** — Describes the term of the preceding `<dt>` inside a description list (`<dl>`).",
  del: "**`<del>`** — Marks text that has been deleted from the document.",
  details: "**`<details>`** — Creates an interactive disclosure widget; visible content when the `open` attribute is set.",
  dfn: "**`<dfn>`** — Represents the defining instance of a term.",
  dialog: "**`<dialog>`** — Represents a dialog box or other interactive component; toggle it with the `show()` or `showModal()` APIs.",
  div: "**`<div>`** — Generic block-level container with no semantics; use semantic elements when possible.",
  dl: "**`<dl>`** — Description list of term–description pairs (`<dt>` and `<dd>`).",
  dt: "**`<dt>`** — Introduces a term in a description list (`<dl>`).",
  em: "**`<em>`** — Emphasizes text, which can change the meaning of a sentence.",
  embed: "**`<embed>`** — Embeds external content (media, plugin) at a given size.",
  fieldset: "**`<fieldset>`** — Groups related form controls and their labels inside a `<form>`.",
  figcaption: "**`<figcaption>`** — Caption describing its parent `<figure>`.",
  figure: "**`<figure>`** — Self-contained content (image, diagram, code) with an optional caption.",
  footer: "**`<footer>`** — Closing content for its nearest sectioning ancestor (author info, copyright, related links).",
  form: "**`<form>`** — Document section with interactive controls for submitting data to a server.",
  h1: "**`<h1>`** — Main document or page heading; the top level of the sectioning outline.",
  h2: "**`<h2>`** — Section heading, one level below `<h1>`.",
  h3: "**`<h3>`** — Section heading, one level below `<h2>`.",
  h4: "**`<h4>`** — Section heading, one level below `<h3>`.",
  h5: "**`<h5>`** — Section heading, one level below `<h4>`.",
  h6: "**`<h6>`** — Section heading, one level below `<h5>`; the lowest level.",
  head: "**`<head>`** — Machine-readable metadata container for the document (title, links, scripts, styles).",
  header: "**`<header>`** — Introductory content for its nearest sectioning ancestor (logo, navigation, headings).",
  hgroup: "**`<hgroup>`** — Groups a heading with its supporting content (subtitle, tagline).",
  hr: "**`<hr>`** — Thematic break between sections (horizontal rule).",
  html: "**`<html>`** — Root element of the document; usually written as `<html lang=\"...\">`.",
  i: "**`<i>`** — Alternate voice or mood (idioms, technical terms); typically rendered italic.",
  iframe: "**`<iframe>`** — Embeds another HTML document inline.",
  img: "**`<img>`** — Embeds an image; requires `src` and, for accessibility, `alt`.",
  input: "**`<input>`** — Form control for text, dates, checkboxes, radios, files, and more, selected by `type`.",
  ins: "**`<ins>`** — Marks text that has been inserted into the document.",
  kbd: "**`<kbd>`** — Represents user keyboard input.",
  label: "**`<label>`** — Caption for a form control; clicking it focuses the associated control.",
  legend: "**`<legend>`** — Caption for the first child of a `<fieldset>`.",
  li: "**`<li>`** — Represents an item in a list (`<ul>`, `<ol>`, or `<menu>`).",
  link: "**`<link>`** — Relates an external resource to the document, most often a stylesheet; usually in `<head>`.",
  main: "**`<main>`** — Dominant content of the document body; at most one should be visible.",
  map: "**`<map>`** — Container for the `<area>` elements of an image map.",
  mark: "**`<mark>`** — Highlights text for reference purposes (search matches, relevant terms).",
  menu: "**`<menu>`** — Semantic list of commands (unordered, like `<ul>`).",
  meta: "**`<meta>`** — Metadata about the document: charset, viewport, description, social preview tags.",
  meter: "**`<meter>`** — Represents a scalar measurement within a known range (disk usage, score).",
  nav: "**`<nav>`** — Section with navigation links.",
  noscript: "**`<noscript>`** — Alternative content shown when scripting is disabled.",
  object: "**`<object>`** — Embeds an external resource (PDF, media) with fallback content.",
  ol: "**`<ol>`** — Ordered list whose items are meaningful in sequence.",
  optgroup: "**`<optgroup>`** — Groups `<option>` elements under a label inside a `<select>`.",
  option: "**`<option>`** — Represents an option in a `<select>` or `<datalist>`.",
  output: "**`<output>`** — Displays the result of a calculation from form inputs.",
  p: "**`<p>`** — Represents a paragraph of text; cannot contain block-level elements.",
  param: "**`<param>`** — Defines parameters for an `<object>`; deprecated.",
  path: "**`<path>`** — SVG shape drawn from a `d` attribute; always a child of `<svg>`.",
  picture: "**`<picture>`** — Responsive image container with `<source>` alternatives and an `<img>` fallback.",
  pre: "**`<pre>`** — Preformatted text; whitespace and line breaks are preserved.",
  progress: "**`<progress>`** — Displays the completion progress of a task.",
  q: "**`<q>`** — Inline quotation; browsers add quotation marks automatically.",
  rp: "**`<rp>`** — Fallback for browsers that do not support ruby annotations.",
  rt: "**`<rt>`** — Pronunciation or reading guide for ruby base text.",
  ruby: "**`<ruby>`** — Ruby annotation for East Asian typography (furigana, pinyin).",
  s: "**`<s>`** — Text that is no longer accurate or relevant (struck through).",
  samp: "**`<samp>`** — Sample output from a program or computing system.",
  script: "**`<script>`** — Embeds executable JavaScript; use `type=module` for modules.",
  search: "**`<search>`** — Encapsulates search functionality or site search content.",
  section: "**`<section>`** — Thematic grouping of content, typically with a heading.",
  select: "**`<select>`** — Drop-down list control; options go in `<option>` or `<optgroup>`.",
  small: "**`<small>`** — Side comments or small print (copyright, legal notices).",
  source: "**`<source>`** — Provides media sources for `<picture>`, `<audio>`, and `<video>`.",
  span: "**`<span>`** — Inline container with no semantics; for grouping text when no other element fits.",
  strong: "**`<strong>`** — Strong importance, seriousness, or urgency for its contents.",
  svg: "**`<svg>`** — Container for inline vector graphics; holds `<path>`, `<circle>`, and the other SVG shapes.",
  style: "**`<style>`** — Contains CSS style rules for the document; normally in `<head>`.",
  sub: "**`<sub>`** — Subscript text (footnotes, chemical formulas).",
  summary: "**`<summary>`** — Summary or caption for a `<details>` element; clicking it toggles the widget.",
  sup: "**`<sup>`** — Superscript text (footnotes, exponents).",
  table: "**`<table>`** — Tabular data made of rows and cells.",
  tbody: "**`<tbody>`** — Groups the body rows of a `<table>` (implicit if omitted).",
  td: "**`<td>`** — Standard data cell in a `<table>` row.",
  template: "**`<template>`** — Inert content cloned by JavaScript; not rendered until instantiated.",
  textarea: "**`<textarea>`** — Multi-line plain-text input control.",
  tfoot: "**`<tfoot>`** — Groups the footer rows of a `<table>`.",
  th: "**`<th>`** — Header cell describing a row or column; use `scope` for accessibility.",
  thead: "**`<thead>`** — Groups the header rows of a `<table>`.",
  time: "**`<time>`** — Represents a machine-readable date, time, or duration.",
  title: "**`<title>`** — Document title shown in the browser tab and bookmarks; the first one wins.",
  tr: "**`<tr>`** — Row of cells in a `<table>`.",
  track: "**`<track>`** — Text track (captions, subtitles, descriptions) for `<video>` or `<audio>`.",
  u: "**`<u>`** — Unarticulated text (proper names, misspellings); typically underlined.",
  ul: "**`<ul>`** — Unordered list whose item order is not meaningful.",
  var: "**`<var>`** — Mathematical or program variable name.",
  video: "**`<video>`** — Embeds video content; add `<source>` children and fallback content.",
  wbr: "**`<wbr>`** — Zero-width word break opportunity for long words or URLs.",

  acronym: "**`<acronym>`** — Deprecated; use `<abbr>` instead.",
  applet: "**`<applet>`** — Deprecated Java applet embed; use `<object>` or `<embed>`.",
  basefont: "**`<basefont>`** — Deprecated; sets the default font size for the document.",
  big: "**`<big>`** — Deprecated; increases text size. Use CSS instead.",
  center: "**`<center>`** — Deprecated; centers block content. Use CSS instead.",
  dir: "**`<dir>`** — Deprecated directory list; use `<ul>` instead.",
  font: "**`<font>`** — Deprecated; sets text color, size, and face. Use CSS instead.",
  frame: "**`<frame>`** — Deprecated sub-window of a frameset.",
  frameset: "**`<frameset>`** — Deprecated container for `<frame>` elements; use `<iframe>` or a normal layout.",
  isindex: "**`<isindex>`** — Deprecated single-line search input.",
  marquee: "**`<marquee>`** — Deprecated scrolling text; use a CSS animation instead.",
  nobr: "**`<nobr>`** — Deprecated; prevents line breaks. Use CSS `white-space: nowrap`.",
  noframes: "**`<noframes>`** — Content shown when frames are unsupported.",
  spacer: "**`<spacer>`** — Deprecated layout helper; use CSS margins instead.",
  strike: "**`<strike>`** — Deprecated; use `<s>` instead.",
  tt: "**`<tt>`** — Deprecated teletype text; use `<code>` or CSS.",
  xmp: "**`<xmp>`** — Deprecated preformatted text; use `<pre>`.",
};

function getTagDocumentation(name, templatePath) {
  if (Object.prototype.hasOwnProperty.call(norsaTags, name)) return norsaTags[name];
  if (/^[A-Z]/.test(name)) return componentDoc(name, templatePath);
  const html = htmlTags[name.toLowerCase()];
  return html || null;
}

// Norsa directive tags served by our own completion provider. They live here
// rather than only in the snippet file because the ':' in the prefix breaks
// VS Code's word-boundary snippet matching (the typed word becomes 'head',
// which never matches the 'norsa:head' prefix).
//
// `label` doubles as the item's `filterText`: the completion's range starts at
// the '<' it swallows, and VS Code scores an item against the *whole* text its
// range replaces (see CompletionModel._createCachedState) — every character of
// '<norsa' has to occur in order inside filterText/label or the item is
// dropped before it is ever shown. It also spells out exactly what is inserted.
const NORSA_TAG_SNIPPETS = [
  { prefix: "norsa:head", label: "<norsa:head>", body: "<norsa:head>\n    $0\n</norsa:head>" },
  { prefix: "norsa:script", label: "<norsa:script>", body: "<norsa:script>\n    $0\n</norsa:script>" },
  { prefix: "norsa:data", label: "<norsa:data>", body: "<norsa:data>\n    ${1:posts}: SELECT $0\n</norsa:data>" },
  { prefix: "slot", label: "<slot />", body: "<slot />" },
  { prefix: "slug", label: "<slug />", body: "<slug />" },
];

/// The typed prefix before the cursor when it could become a Norsa tag
/// ('nor', 'norsa:', '<norsa:s'). Returns null otherwise. Requires at least
/// four typed characters so ordinary prose like "no" never triggers it —
/// except right after a '<', where two characters are enough ('<sl' →
/// <slot /> / <slug />) because there is no prose to confuse it with.
function getNorsaTagContext(linePrefix) {
  const match = /([A-Za-z0-9_:]*)$/.exec(linePrefix);
  const typed = match[1];
  const wordStart = linePrefix.length - typed.length;
  const before = wordStart > 0 ? linePrefix[wordStart - 1] : "";
  if (typed.length < (before === "<" ? 2 : 4)) return null;
  if (!NORSA_TAG_SNIPPETS.some((entry) => entry.prefix.startsWith(typed))) return null;
  // Inside a closing tag ('</norsa:s') these snippets would insert an opening
  // tag right after the '/'; there is no closing-tag snippet, so offer nothing.
  if (before === "/") return null;
  // Swallow a directly preceding '<' so '<norsa' + snippet yields
  // '<norsa:head>' instead of '<<norsa:head>'.
  const start = before === "<" ? wordStart - 1 : wordStart;
  return { typed, start };
}

// HTML void elements: no closing tag, insert as <tag /> (matches the Norsa style).
const VOID_TAGS = new Set([
  "area", "base", "basefont", "br", "col", "embed", "hr", "img", "input",
  "link", "meta", "param", "source", "track", "wbr",
]);

/// Lowercase HTML tags starting with `token`. Case-sensitive on purpose so a
/// capitalized token only ever matches Norsa components. An empty token (the
/// user just typed `<` or `</`) offers the whole list, as VS Code does in HTML.
/// When `closing` is set, void elements are excluded because </img> is invalid.
function getHtmlTagCompletions(token, closing) {
  if (token && !/^[a-z]/.test(token)) return [];
  return Object.keys(htmlTags).filter(
    (tag) => (!token || tag.startsWith(token)) && (!closing || !VOID_TAGS.has(tag)),
  );
}

function getTagAt(text, offset) {
  let start = Math.min(offset + 1, text.length);
  while (start > 0) {
    const char = text[start - 1];
    if (char === "<") break;
    if (char === ">") return null;
    start--;
  }
  if (start === 0 || text[start - 1] !== "<") return null;

  const lt = start - 1;
  let cursor = lt + 1;
  if (cursor < text.length && text[cursor] === "/") cursor++;
  const nameStart = cursor;
  while (cursor < text.length && TAG_NAME_CHAR.test(text[cursor])) cursor++;
  if (cursor === nameStart) return null;
  if (offset < lt || offset >= cursor) return null;

  return { name: text.slice(nameStart, cursor), start: lt, end: cursor };
}

module.exports = {
  getTagAt,
  getTagDocumentation,
  getHtmlTagCompletions,
  getNorsaTagContext,
  NORSA_TAG_SNIPPETS,
  VOID_TAGS,
};
