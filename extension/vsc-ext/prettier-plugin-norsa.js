"use strict";

const path = require("path");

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
    let replacement = name;
    if (needsMask(name)) {
      let mask = table.get(name);
      if (!mask) {
        mask = makeMask(name.length);
        table.set(name, mask);
        reverse.set(mask, name);
      }
      replacement = mask;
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

    // Skip raw-text content (only for genuinely raw tags, not masked lookalikes
    // like a <Script> component, which the parser sees as a normal element).
    if (!isClose && replacement === name && RAW_TEXT_TAGS.has(name.toLowerCase())) {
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

const norsaParser = {
  ...html.parsers.html,
  parse: async (text, options) => {
    const { masked, reverse } = maskSource(text);
    const ast = await html.parsers.html.parse(masked, options);
    restoreNames(ast, reverse, new Set());
    return ast;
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
};
