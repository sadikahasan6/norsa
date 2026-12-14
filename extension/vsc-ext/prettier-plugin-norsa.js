"use strict";

const path = require("path");
const prettier = require("prettier");

// Resolve prettier's bundled HTML plugin from, in order: the project's own
// node_modules, then the directory of the Prettier process that loaded us
// (works with prettier-vscode's bundled copy and the CLI alike).
function loadHtmlPlugin() {
  const dirs = [];
  if (require.main && require.main.filename) dirs.push(path.dirname(require.main.filename));
  dirs.push(__dirname);
  for (const dir of dirs) {
    try {
      return require(require.resolve("prettier/plugins/html", { paths: [dir] }));
    } catch (_) {
      // try next location
    }
  }
  throw new Error(
    "prettier-plugin-norsa: could not load prettier/plugins/html. " +
      "Install prettier in this project (npm install --save-dev prettier).",
  );
}

const html = loadHtmlPlugin();

// Doc builders for printing <norsa:script> content byte-for-byte.
const docModule = require("prettier/doc");
const docBuilders = docModule.builders || docModule;
const literalline = docBuilders.literalline;
const joinDocs = docBuilders.join;
const dedentToRoot = docBuilders.dedentToRoot || ((doc) => doc);

// Content of these elements is not markup: never mask inside them.
const RAW_TEXT_TAGS = new Set([
  "script",
  "style",
  "textarea",
  "title",
  "iframe",
  "xmp",
  "noembed",
  "noframes",
  "plaintext",
]);

// Single-letter HTML tags (masks must never collide with real tags).
const ONE_CHAR_HTML_TAGS = new Set(["a", "b", "i", "p", "q", "s", "u"]);
const SAFE_ONE_CHAR = "cdefgjklmnovwxyz";

// Mask tag names the HTML parser would corrupt:
//  - namespaced tags like <norsa:head> (parser crashes when they contain void elements)
//  - capitalized component tags like <Button> (parser lowercases them -> breaks Norsa)
// Masks keep the original length so parser source offsets stay aligned with the input.
function needsMask(name) {
  return name.indexOf(":") >= 0 || /^[A-Z]/.test(name);
}

function collectTagNames(text) {
  const names = new Set();
  const re = /<\/?([A-Za-z][A-Za-z0-9_:]*)/g;
  let m;
  while ((m = re.exec(text))) names.add(m[1].toLowerCase());
  return names;
}

function maskSource(text) {
  const present = collectTagNames(text);
  const table = new Map(); // original name -> mask
  const reverse = new Map(); // mask -> original name
  let counter = 0;

  function makeMask(length) {
    for (let guard = 0; guard < 4096; guard++) {
      const c = counter++;
      let mask;
      if (length === 1) {
        mask = SAFE_ONE_CHAR[c % SAFE_ONE_CHAR.length];
      } else {
        mask = "q" + c.toString(36).padStart(length - 1, "0");
        if (mask.length !== length) continue; // counter overflowed this width
      }
      if (present.has(mask) || reverse.has(mask)) continue;
      if (length === 1 && ONE_CHAR_HTML_TAGS.has(mask)) continue;
      return mask;
    }
    throw new Error("prettier-plugin-norsa: could not generate a unique tag mask");
  }

  let out = "";
  let segStart = 0;
  let i = 0;
  const n = text.length;

  while (i < n) {
    if (text[i] !== "<") {
      i++;
      continue;
    }

    // Comments, doctype, processing instructions: never parsed as tags.
    if (text.startsWith("<!--", i)) {
      const end = text.indexOf("-->", i + 4);
      i = end === -1 ? n : end + 3;
      continue;
    }
    if (text.startsWith("<!", i) || text.startsWith("<?", i)) {
      const end = text.indexOf(">", i);
      i = end === -1 ? n : end + 1;
      continue;
    }

    const isClose = text[i + 1] === "/";
    const nameStart = i + (isClose ? 2 : 1);
    const nameMatch = /^[A-Za-z][A-Za-z0-9_:]*/.exec(
      text.substring(nameStart, nameStart + 128),
    );
    if (!nameMatch) {
      i++; // "<" used as plain text (e.g. "a < b")
      continue;
    }

    const name = nameMatch[0];
    // `parserName` is the name the HTML parser ends up seeing; `replacement`
    // is the bytes we emit. They differ only by padding, and the padding is
    // what keeps every mask exactly as wide as the name it replaces.
    // Prettier prints comments (and other raw slices) from options.originalText
    // using the parser's source offsets, so a width-changing mask — the short
    // <script> used for <norsa:script> — shifts those slices by the difference
    // and corrupts the output (a stray `rsa:script>` and a truncated comment).
    let parserName = name;
    let replacement = name;
    if (needsMask(name)) {
      let mask = table.get(name);
      if (!mask) {
        // <norsa:script> masks to the real <script> tag (when free) so the
        // parser treats its content as raw text and the printer formats it
        // with the embedded JS rules (verbatim when it is not parseable JS,
        // e.g. Norsa's `fn` declarations) instead of reflowing it as markup.
        if (name.toLowerCase() === "norsa:script" && !present.has("script") && !reverse.has("script")) {
          mask = "script";
        } else if (name.toLowerCase() === "norsa:data" && !present.has("textarea") && !reverse.has("textarea")) {
          // <norsa:data> masks to <textarea> (raw text) when free, so the
          // parser keeps the `name: SQL` declarations byte-for-byte instead
          // of reflowing them as markup text and altering string literals.
          mask = "textarea";
        } else {
          mask = makeMask(name.length);
        }
        table.set(name, mask);
        reverse.set(mask, name);
      }
      parserName = mask;
      replacement = mask + " ".repeat(name.length - mask.length);
    }

    // Find the tag's ">" so attribute values containing "<" or ">" are skipped.
    let j = nameStart + name.length;
    let quote = "";
    while (j < n) {
      const c = text[j];
      if (quote) {
        if (c === quote) quote = "";
      } else if (c === '"' || c === "'") {
        quote = c;
      } else if (c === ">") {
        break;
      }
      j++;
    }

    out +=
      text.slice(segStart, nameStart) +
      replacement +
      text.slice(nameStart + name.length, j);
    segStart = j;
    i = j + 1;
    if (j >= n) break; // unterminated tag: emit the rest as-is below

    // Skip raw-text content when the tag the parser will see is raw
    // (<script>, <style>, … — including <norsa:script> masked to <script>).
    // Masked lookalikes like <Script> (mask q0) are never raw.
    if (!isClose && RAW_TEXT_TAGS.has(parserName.toLowerCase())) {
      if (name.toLowerCase() === "plaintext") {
        i = n;
        segStart = n;
        break;
      }
      const closeRe = new RegExp("</" + name + "\\s*>", "i");
      const rest = text.slice(i);
      const m = closeRe.exec(rest);
      if (!m) {
        i = n; // no closing tag: rest of file is raw content
        break;
      }
      i = i + m.index; // loop will process the closing tag normally
    }
  }

  out += text.slice(segStart);
  return { masked: out, reverse };
}

// Restore masks only where tag names live: element nodes. Text, attribute
// values and comments never contain masks (masking skips them), and the lookup
// is an exact Map key match, so content cannot be corrupted.
function restoreNames(node, reverse, seen) {
  if (!node || typeof node !== "object" || seen.has(node)) return;
  seen.add(node);
  if (Array.isArray(node)) {
    for (const item of node) restoreNames(item, reverse, seen);
    return;
  }
  if (node.kind === "element" && typeof node.name === "string") {
    const original = reverse.get(node.name);
    if (original !== undefined) node.name = original;
  }
  for (const key of Object.keys(node)) {
    const value = node[key];
    if (value && typeof value === "object") restoreNames(value, reverse, seen);
  }
}

function isNorsaScript(node) {
  return !!node && node.kind === "element" && node.name === "norsa:script";
}

// ---------------------------------------------------------------------------
// Norsa bindings in TEXT must never be split across lines.
//
// Prettier's text printer reflows text on whitespace, which would turn
// `{#each items as x}` into `{#each items as\nx}` (the compiler needs the
// literal " as ") or break string literals inside `{...}` bindings.
//
// Before printing, whitespace inside balanced `{...}` regions of text nodes is
// swapped for private-use placeholder chars: the region then contains no
// whitespace, so prettier's fill treats it as one unbreakable word. Each
// whitespace char maps to a distinct placeholder, so restoring the printed doc
// is byte-exact (tabs/newlines inside bindings survive). The placeholder chars
// are not whitespace for any of prettier's splitters.
// ---------------------------------------------------------------------------
const WS_TO_PLACEHOLDER = new Map([
  [" ", "\uE000"],
  ["\t", "\uE001"],
  ["\n", "\uE002"],
  ["\r", "\uE003"],
  ["\f", "\uE004"],
  ["\v", "\uE005"],
]);
const PLACEHOLDER_TO_WS = new Map(
  Array.from(WS_TO_PLACEHOLDER, ([ws, ph]) => [ph, ws]),
);
const PLACEHOLDER_RE = /[\uE000-\uE005]/g;
const PLACEHOLDER_TEST = /[\uE000-\uE005]/;

// Index of the `}` closing the `{` at `start`, honouring quotes, nested braces
// and template-literal `${…}` interpolations. -1 when unbalanced.
function findCloseBrace(s, start) {
  const n = s.length;
  let i = start;
  let depth = 0;
  let mode = "code"; // code | sq | dq | tpl
  const tplStack = []; // brace depth at which each open `${` started
  while (i < n) {
    const c = s[i];
    if (mode === "sq" || mode === "dq") {
      const q = mode === "sq" ? "'" : '"';
      if (c === "\\") {
        i += 2;
        continue;
      }
      if (c === q) mode = "code";
      i++;
      continue;
    }
    if (mode === "tpl") {
      if (c === "\\") {
        i += 2;
        continue;
      }
      if (c === "`") {
        mode = "code";
        i++;
        continue;
      }
      if (c === "$" && s[i + 1] === "{") {
        tplStack.push(depth);
        depth++;
        mode = "code";
        i += 2;
        continue;
      }
      i++;
      continue;
    }
    if (c === "'") {
      mode = "sq";
      i++;
      continue;
    }
    if (c === '"') {
      mode = "dq";
      i++;
      continue;
    }
    if (c === "`") {
      mode = "tpl";
      i++;
      continue;
    }
    if (c === "{") {
      depth++;
      i++;
      continue;
    }
    if (c === "}") {
      depth--;
      i++;
      if (depth === 0) return i - 1;
      if (tplStack.length && tplStack[tplStack.length - 1] === depth) {
        tplStack.pop();
        mode = "tpl";
      }
      continue;
    }
    i++;
  }
  return -1;
}

// Replace whitespace inside every balanced `{...}` with placeholders.
function protectBraceWhitespace(value) {
  if (value.indexOf("{") === -1) return value;
  let out = "";
  let i = 0;
  const n = value.length;
  while (i < n) {
    if (value[i] !== "{") {
      out += value[i++];
      continue;
    }
    const close = findCloseBrace(value, i);
    if (close === -1) {
      out += value[i++]; // unbalanced `{`: leave it for the compiler to judge
      continue;
    }
    out += value
      .slice(i, close + 1)
      .replace(/\s/g, (c) => WS_TO_PLACEHOLDER.get(c) || c);
    i = close + 1;
  }
  return out;
}

function restorePlaceholders(str) {
  return str.replace(PLACEHOLDER_RE, (c) => PLACEHOLDER_TO_WS.get(c));
}

// Walk a printer doc and put the real whitespace back into every string.
function restoreDoc(doc) {
  if (typeof doc === "string") {
    return PLACEHOLDER_TEST.test(doc) ? restorePlaceholders(doc) : doc;
  }
  if (Array.isArray(doc)) {
    let changed = false;
    const out = doc.map((part) => {
      const restored = restoreDoc(part);
      if (restored !== part) changed = true;
      return restored;
    });
    return changed ? out : doc;
  }
  if (doc && typeof doc === "object") {
    let changed = false;
    const out = {};
    for (const key of Object.keys(doc)) {
      const restored = restoreDoc(doc[key]);
      if (restored !== doc[key]) changed = true;
      out[key] = restored;
    }
    return changed ? out : doc;
  }
  return doc;
}

// Protect text nodes (skipping raw-text elements, whose content is code/CSS
// printed verbatim or embedded — placeholders must never reach them).
function protectTextNodes(node, parent, seen) {
  if (!node || typeof node !== "object" || seen.has(node)) return;
  seen.add(node);
  if (Array.isArray(node)) {
    for (const item of node) protectTextNodes(item, parent, seen);
    return;
  }
  const rawParent =
    parent &&
    parent.kind === "element" &&
    (RAW_TEXT_TAGS.has(parent.name) || parent.name === "norsa:script");
  if (!rawParent && node.kind === "text" && typeof node.value === "string") {
    const protectedValue = protectBraceWhitespace(node.value);
    if (protectedValue !== node.value) node.value = protectedValue;
  }
  for (const key of Object.keys(node)) {
    const value = node[key];
    if (value && typeof value === "object") protectTextNodes(value, node, seen);
  }
}

// Exact source of every attribute, sliced from the masked text (masking only
// ever rewrites tag names, so attribute bytes are identical to the input, and
// the parser's offsets are masked offsets). Needed at print time because
// `originalText` offsets drift after length-changing masks like
// <norsa:script> → <script>.
const attributeSource = new WeakMap();

function stashAttributeSources(node, masked, seen) {
  if (!node || typeof node !== "object" || seen.has(node)) return;
  seen.add(node);
  if (Array.isArray(node)) {
    for (const item of node) stashAttributeSources(item, masked, seen);
    return;
  }
  if (node.kind === "attribute" && node.sourceSpan) {
    attributeSource.set(
      node,
      masked.slice(node.sourceSpan.start.offset, node.sourceSpan.end.offset),
    );
  }
  for (const key of Object.keys(node)) {
    const value = node[key];
    if (value && typeof value === "object")
      stashAttributeSources(value, masked, seen);
  }
}

// `onclick={handler}` (and every other on* attribute holding a `{...}`
// expression): prettier's HTML printer embeds the value as a babel *block
// statement*, reformatting it to `"{\n  handler;\n}"`. Norsa compiles
// `on*` single-expression values to `() => (…)`, and a statement list in
// parentheses is a syntax error that kills the whole page script — so these
// attributes are printed byte-for-byte from the source instead.
function isProtectedAttribute(node) {
  if (!node || node.kind !== "attribute") return false;
  if (typeof node.name !== "string" || !/^on/i.test(node.name)) return false;
  return typeof node.value === "string" && node.value.trimStart().startsWith("{");
}

// Exact content bytes of each <norsa:script>, captured at parse time. At
// print time they are unrecoverable: the base printer's `preprocess` trims
// the raw text child (boundary newlines/indentation), and the source spans
// point into the MASKED text, so slicing originalText with them starts
// inside the tag name. Element identity survives preprocess, so a WeakMap
// keyed by the node is a safe place for the bytes.
const scriptContent = new WeakMap();

function stashScriptContent(node, seen) {
  if (!node || typeof node !== "object" || seen.has(node)) return;
  seen.add(node);
  if (Array.isArray(node)) {
    for (const item of node) stashScriptContent(item, seen);
    return;
  }
  if (isNorsaScript(node) && Array.isArray(node.children)) {
    // At parse time the raw text child holds the source between the tags
    // byte-for-byte (raw text is never masked and never entity-decoded).
    scriptContent.set(
      node,
      node.children.map((child) => (child.value == null ? "" : child.value)).join(""),
    );
  }
  for (const key of Object.keys(node)) {
    const value = node[key];
    if (value && typeof value === "object") stashScriptContent(value, seen);
  }
}

async function formatNorsaScriptContent(content, options) {
  const functionNames = new Set();
  const propNames = new Set();
  let javascript = content.replace(
    /^([ \t]*)fn[ \t]+([A-Za-z_$][\w$]*)[ \t]*\(/gm,
    (_, indent, name) => {
      functionNames.add(name);
      return `${indent}function ${name}(`;
    },
  );
  javascript = javascript.replace(
    /^([ \t]*)type ([A-Za-z_$][\w$]*) = ([A-Za-z_$][\w$]*)\.default\((['"])(.*?)\4\);[ \t]*$/gm,
    (_, indent, name, map, quote, key) => {
      propNames.add(name);
      return `${indent}const ${name} = ${map}.default(${quote}${key}${quote});`;
    },
  );

  const formattingOptions = { parser: "babel" };
  for (const key of [
    "tabWidth",
    "useTabs",
    "printWidth",
    "semi",
    "singleQuote",
    "quoteProps",
    "trailingComma",
    "bracketSpacing",
    "arrowParens",
    "endOfLine",
  ]) {
    if (options[key] !== undefined) formattingOptions[key] = options[key];
  }

  let formatted = await prettier.format(javascript, formattingOptions);
  formatted = formatted.replace(
    /^([ \t]*)function[ \t]+([A-Za-z_$][\w$]*)[ \t]*\(/gm,
    (match, indent, name) =>
      functionNames.has(name) ? `${indent}fn ${name}(` : match,
  );
  formatted = formatted.replace(
    /^([ \t]*)const[ \t]+([A-Za-z_$][\w$]*)[ \t]*=[ \t]*([A-Za-z_$][\w$]*)\.default\((.*)\);?$/gm,
    (match, indent, name, map, key) =>
      propNames.has(name) ? `${indent}type ${name} = ${map}.default(${key});` : match,
  );
  if (content.trim() === "") return content;
  const endOfLine = options.endOfLine === "crlf" ? "\r\n" : options.endOfLine === "cr" ? "\r" : "\n";
  const indent = options.useTabs ? "\t" : " ".repeat(options.tabWidth || 2);
  const lines = formatted.trim().split(/\r\n|\r|\n/);
  return endOfLine + lines.map((line) => (line ? indent + line : "")).join(endOfLine) + endOfLine;
}

async function formatNorsaScripts(node, options, seen) {
  if (!node || typeof node !== "object" || seen.has(node)) return;
  seen.add(node);
  if (Array.isArray(node)) {
    for (const item of node) await formatNorsaScripts(item, options, seen);
    return;
  }
  if (isNorsaScript(node)) {
    const content = scriptContent.get(node);
    if (content != null) {
      scriptContent.set(node, await formatNorsaScriptContent(content, options));
    }
  }
  for (const key of Object.keys(node)) {
    const value = node[key];
    if (value && typeof value === "object") {
      await formatNorsaScripts(value, options, seen);
    }
  }
}

const norsaParser = {
  ...html.parsers.html,
  parse: async (text, options) => {
    const { masked, reverse } = maskSource(text);
    const ast = await html.parsers.html.parse(masked, options);
    restoreNames(ast, reverse, new Set());
    stashScriptContent(ast, new Set());
    await formatNorsaScripts(ast, options, new Set());
    stashAttributeSources(ast, masked, new Set());
    protectTextNodes(ast, null, new Set());
    return ast;
  },
};

// Prints <norsa:script> verbatim: open tag, original content (byte-for-byte,
// line breaks included), close tag. Prettier's HTML printer would otherwise
// reflow the JS as markup — joining and hard-wrapping lines, which can split
// `fn name()` or `return` across lines and corrupt the script.
function printNorsaScript(node, options) {
  const parts = ["<" + node.name];
  for (const attr of node.attrs || []) {
    parts.push(" " + attr.name);
    if (attr.value != null && attr.value !== "") {
      parts.push('="' + String(attr.value).replace(/"/g, "&quot;") + '"');
    }
  }
  if (node.isSelfClosing) {
    parts.push(" />");
    return parts;
  }
  parts.push(">");
  // Prefer the bytes stashed at parse time: preprocess trims the raw text
  // child, and the spans point into the masked text (offsets drift by the
  // mask length difference), so neither is reliable at print time.
  let content = scriptContent.get(node);
  if (content == null) {
    content = "";
    if (Array.isArray(node.children)) {
      content = node.children
        .map((child) => (child.value == null ? "" : child.value))
        .join("");
    } else if (node.startSourceSpan && node.endSourceSpan && options.originalText) {
      content = options.originalText.slice(
        node.startSourceSpan.end.offset,
        node.endSourceSpan.start.offset,
      );
    }
  }
  if (content !== "") {
    // dedentToRoot keeps every line at its original column regardless of the
    // element's own indentation, so reformatting is idempotent.
    parts.push(dedentToRoot(joinDocs(literalline, content.split("\n"))));
  }
  parts.push("</" + node.name + ">");
  return parts;
}

const basePrinter = html.printers.html;
const norsaPrinter = {
  ...basePrinter,
  embed(path, options) {
    const node = path.getValue();
    // Never let the embedded-language rules touch <norsa:script>: the print
    // path below always emits its content verbatim.
    if (isNorsaScript(node)) return undefined;
    // on* attributes holding `{…}` and text nodes with protected bindings are
    // printed by our own print() paths below — skip the base embed for them.
    if (isProtectedAttribute(node)) return undefined;
    if (
      node &&
      node.kind === "text" &&
      typeof node.value === "string" &&
      PLACEHOLDER_TEST.test(node.value)
    ) {
      return undefined;
    }
    return basePrinter.embed ? basePrinter.embed(path, options) : undefined;
  },
  print(path, options, ...rest) {
    const node = path.getValue();
    if (isNorsaScript(node)) return printNorsaScript(node, options);
    if (isProtectedAttribute(node)) {
      const source = attributeSource.get(node);
      if (source != null) return source;
      // Attribute synthesised during preprocess (no source span): rebuild it.
      const value = node.value;
      return node.name + "=" + (/\s/.test(value) ? JSON.stringify(value) : value);
    }
    const doc = basePrinter.print(path, options, ...rest);
    if (
      node &&
      node.kind === "text" &&
      typeof node.value === "string" &&
      PLACEHOLDER_TEST.test(node.value)
    ) {
      // Put the real whitespace back into the unbreakable words.
      return restoreDoc(doc);
    }
    return doc;
  },
};

module.exports = {
  languages: [
    {
      name: "norsa",
      extensions: [".nsn"],
      parser: "norsa",
    },
  ],
  parsers: { norsa: norsaParser },
  // Selected by prettier because it belongs to the same plugin as the parser.
  printers: { html: norsaPrinter },
};
