"use strict";

// Pure parsing helpers for the editor-side view of a Norsa component.
//
// Norsa's compiler treats these as props:
//   * `type variant = variants.default("default");` (map form)
//   * `type open = default("false");`               (literal default form)
//   * `{#if name}` when `name` is not declared in the script
//
// Everything here works on plain strings so it can be exercised under Node
// without the vscode module.

const TYPE_RE =
  /^\s*type\s+([A-Za-z_$][\w$]*)\s*=\s*(?:([A-Za-z_$][\w$]*)\.default\(\s*(['"])(.*?)\3\s*\)|default\(\s*(['"])(.*?)\5\s*\))\s*;?\s*$/;
const DECLARATION_RE = /^\s*(?:let|const|var|function)\s+([A-Za-z_$][\w$]*)/;
const IF_RE = /\{#if\s+([A-Za-z_$][\w$]*)\s*\}/g;
const SCRIPT_RE = /<norsa:script\b[^>]*>([\s\S]*?)<\/norsa:script>/gi;

function scriptOf(text) {
  let script = "";
  SCRIPT_RE.lastIndex = 0;
  let match;
  while ((match = SCRIPT_RE.exec(text)) !== null) script += match[1] + "\n";
  return script;
}

function markupOf(text) {
  return text.replace(/<norsa:script\b[^>]*>[\s\S]*?<\/norsa:script>/gi, "");
}

function readQuoted(text, start) {
  const quote = text[start];
  let value = "";
  let i = start + 1;
  while (i < text.length) {
    const c = text[i];
    if (c === "\\") {
      value += text[i + 1] || "";
      i += 2;
      continue;
    }
    if (c === quote) return { value, end: i + 1 };
    value += c;
    i++;
  }
  return { value, end: text.length };
}

function skipComment(text, i) {
  if (text[i] !== "/") return i;
  if (text[i + 1] === "/") {
    const end = text.indexOf("\n", i + 2);
    return end === -1 ? text.length : end + 1;
  }
  if (text[i + 1] === "*") {
    const end = text.indexOf("*/", i + 2);
    return end === -1 ? text.length : end + 2;
  }
  return i;
}

function skipWhitespaceAndComments(text, i) {
  while (i < text.length) {
    if (/\s/.test(text[i])) {
      i++;
      continue;
    }
    const next = skipComment(text, i);
    if (next !== i) {
      i = next;
      continue;
    }
    break;
  }
  return i;
}

// Skips one object value up to the next top-level comma. Strings, nested
// objects, arrays and comments are consumed without matching their commas.
function skipValue(text, i) {
  let depth = 0;
  while (i < text.length) {
    const c = text[i];
    if (c === '"' || c === "'" || c === "`") {
      i = readQuoted(text, i).end;
      continue;
    }
    const next = skipComment(text, i);
    if (next !== i) {
      i = next;
      continue;
    }
    if (c === "{" || c === "[" || c === "(") depth++;
    else if (c === "}" || c === "]" || c === ")") {
      if (depth === 0) return i;
      depth--;
    } else if (c === "," && depth === 0) return i + 1;
    i++;
  }
  return i;
}

function keysOfObjectBody(body) {
  const keys = [];
  let i = 0;
  while (i < body.length) {
    i = skipWhitespaceAndComments(body, i);
    if (i >= body.length) break;
    if (body[i] === ",") {
      i++;
      continue;
    }
    let key = null;
    if (body[i] === '"' || body[i] === "'") {
      const quoted = readQuoted(body, i);
      key = quoted.value;
      i = quoted.end;
    } else {
      const match = /^[A-Za-z_$][\w$-]*/.exec(body.slice(i));
      if (!match) {
        i++;
        continue;
      }
      key = match[0];
      i += key.length;
    }
    i = skipWhitespaceAndComments(body, i);
    if (body[i] !== ":") {
      // Shorthand/default export; not a usable variant key.
      i = skipValue(body, i);
      continue;
    }
    i++;
    if (key) keys.push(key);
    i = skipValue(body, i);
  }
  return keys;
}

function objectBody(script, name) {
  const escaped = name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const re = new RegExp(
    "(?:^|[;\\s])(?:const|let|var)\\s+" + escaped + "\\s*=\\s*\\{",
    "m",
  );
  const match = re.exec(script);
  if (!match) return null;
  const open = script.indexOf("{", match.index + match[0].length - 1);
  if (open === -1) return null;
  let depth = 0;
  for (let i = open; i < script.length; i++) {
    const c = script[i];
    if (c === '"' || c === "'" || c === "`") {
      i = readQuoted(script, i).end - 1;
      continue;
    }
    const next = skipComment(script, i);
    if (next !== i) {
      i = next - 1;
      continue;
    }
    if (c === "{") depth++;
    else if (c === "}") {
      depth--;
      if (depth === 0) return script.slice(open + 1, i);
    }
  }
  return null;
}

function parseComponentProps(text) {
  const script = scriptOf(text);
  const declared = new Set();
  const props = new Map();

  for (const line of script.split(/\r?\n/)) {
    const type = TYPE_RE.exec(line);
    if (type) {
      const name = type[1];
      const map = type[2] || null;
      const key = map ? type[4] : type[6];
      const values = map
        ? (() => {
            const body = objectBody(script, map);
            return body == null ? null : keysOfObjectBody(body);
          })()
        : /^(true|false)$/i.test(key)
          ? ["true", "false"]
          : key
            ? [key]
            : null;
      props.set(name, {
        name,
        values,
        defaultValue: key,
        source: "type",
        map,
      });
      continue;
    }

    const declaration = DECLARATION_RE.exec(line);
    if (declaration) declared.add(declaration[1]);
  }

  IF_RE.lastIndex = 0;
  let match;
  const markup = markupOf(text);
  while ((match = IF_RE.exec(markup)) !== null) {
    const name = match[1];
    if (declared.has(name) || props.has(name)) continue;
    props.set(name, {
      name,
      values: null,
      defaultValue: null,
      source: "conditional",
      map: null,
    });
  }

  return [...props.values()];
}

// Finds the opening component tag containing `offset` and says whether the
// cursor is in an attribute name or an attribute value. Returns null when the
// cursor is not inside an opening tag.
function getComponentAttributeContext(text, offset) {
  if (offset <= 0) return null;
  const lt = text.lastIndexOf("<", offset - 1);
  if (lt < 0) return null;
  if (text[lt + 1] === "/" || text[lt + 1] === "!" || text[lt + 1] === "?") return null;

  const nameMatch = /^[A-Za-z][A-Za-z0-9_:-]*/.exec(text.slice(lt + 1));
  if (!nameMatch) return null;
  const tagName = nameMatch[0];
  const nameEnd = lt + 1 + tagName.length;
  if (offset <= nameEnd) return null;

  let quote = null;
  let quoteStart = -1;
  let braces = 0;
  for (let i = nameEnd; i < offset; i++) {
    const c = text[i];
    if (quote) {
      if (c === "\\") i++;
      else if (c === quote) quote = null;
      continue;
    }
    if (c === '"' || c === "'") {
      quote = c;
      quoteStart = i;
    } else if (c === "{") braces++;
    else if (c === "}") braces = Math.max(0, braces - 1);
    else if (c === ">" && braces === 0) return null;
  }

  if (braces > 0) return null;

  const attrText = text.slice(nameEnd, offset);

  if (quote) {
    const prefix = text.slice(nameEnd, quoteStart);
    const assignment = /([A-Za-z_:][\w:.-]*)\s*=\s*$/.exec(prefix);
    if (!assignment) return null;
    let valueEnd = offset;
    for (let i = offset; i < text.length; i++) {
      if (text[i] === "\\") {
        i++;
        continue;
      }
      if (text[i] === quote) {
        valueEnd = i;
        break;
      }
    }
    const valueStart = quoteStart + 1;
    return {
      tagName,
      kind: "value",
      propName: assignment[1],
      token: text.slice(valueStart, offset),
      start: valueStart,
      end: valueEnd,
      quoted: true,
    };
  }

  const unquoted = /([A-Za-z_:][\w:.-]*)\s*=\s*$/.exec(attrText);
  if (unquoted) {
    return {
      tagName,
      kind: "value",
      propName: unquoted[1],
      token: "",
      start: offset,
      end: offset,
      quoted: false,
    };
  }

  const lastSpace = Math.max(
    attrText.lastIndexOf(" "),
    attrText.lastIndexOf("\n"),
    attrText.lastIndexOf("\t"),
  );
  const segment = attrText.slice(lastSpace + 1);
  if (segment.includes("=")) return null;
  const partial = /([A-Za-z_:][\w:.-]*)$/.exec(attrText);
  const token = partial ? partial[1] : "";
  return {
    tagName,
    kind: "name",
    token,
    start: offset - token.length,
    end: offset,
    existing: existingAttributeNames(attrText),
  };
}

function existingAttributeNames(attrText) {
  const names = [];
  const re = /(?:^|\s)([A-Za-z_:][\w:.-]*)\s*=/g;
  let match;
  while ((match = re.exec(attrText)) !== null) names.push(match[1].toLowerCase());
  return names;
}

module.exports = {
  parseComponentProps,
  getComponentAttributeContext,
  scriptOf,
  objectBody,
  keysOfObjectBody,
};
