"use strict";

// The vscode module is only available inside VS Code. Keep a lazy require so
// the pure scanning logic can be exercised under Node for tests.
let vscode = null;
try {
  vscode = require("vscode");
} catch (e) {
  vscode = null;
}

const VOID_TAGS = new Set([
  "area", "base", "br", "col", "embed", "hr", "img", "input",
  "link", "meta", "param", "source", "track", "wbr",
]);

// Finds the `>` that ends a tag without stopping on one inside a quoted
// attribute or a `{ … }` expression such as onclick={() => save()}.
function findTagEnd(text, start) {
  let quote = null;
  let braces = 0;
  for (let i = start; i < text.length; i++) {
    const c = text[i];
    if (quote) {
      if (c === "\\") i++;
      else if (c === quote) quote = null;
      continue;
    }
    if (c === '"' || c === "'") quote = c;
    else if (c === "{") braces++;
    else if (c === "}") braces = Math.max(0, braces - 1);
    else if (c === ">" && braces === 0) return i;
  }
  return -1;
}

// Skips a JavaScript string literal. Used only inside script blocks and
// template expressions; quotes in ordinary markup are prose, not code.
function skipString(text, start) {
  const quote = text[start];
  let i = start + 1;
  while (i < text.length) {
    if (text[i] === "\\") {
      i += 2;
      continue;
    }
    if (text[i] === quote) return i + 1;
    i++;
  }
  return i;
}

function isScriptClose(text, i) {
  return /^<\/norsa:script\b/i.test(text.slice(i, i + 20));
}

function isDataClose(text, i) {
  return /^<\/norsa:data\b/i.test(text.slice(i, i + 20));
}

// Pure scanner: returns an array of { message, start, end, severity } where
// start/end are flat character offsets into `text`. No vscode dependency.
//
// Norsa is mixed markup and JavaScript, so the scanner tracks the context:
// quotes and // comments are code only inside <norsa:script> or a {…}
// expression. Treating prose as code made the apostrophe in "What's included"
// open a string that swallowed the rest of the file.
//
// `options.components` is an optional {
//   ready(), find(name), suggest(name)
// } index; when it has finished loading, capitalized opening tags that do not
// resolve are reported as missing components.
function scan(text, options) {
  const findings = [];
  const components = options && options.components;
  const matching = { "{": "}", "(": ")", "[": "]" };
  const closing = new Set(["}", ")", "]"]);

  const tagStack = []; // { name, offset }
  const bracketStack = []; // { char, offset }
  let inScript = false;
  let inData = false;

  let i = 0;
  const n = text.length;
  while (i < n) {
    const c = text[i];

    // Inside JavaScript, or inside a Norsa expression, quotes and comments
    // follow code rules. Everywhere else they are ordinary text.
    if (inScript || bracketStack.length > 0) {
      if (c === "/" && text[i + 1] === "/") {
        while (i < n && text[i] !== "\n") i++;
        continue;
      }
      if (c === "/" && text[i + 1] === "*") {
        const end = text.indexOf("*/", i + 2);
        i = end === -1 ? n : end + 2;
        continue;
      }
      if (c === '"' || c === "'" || c === "`") {
        i = skipString(text, i);
        continue;
      }
    }

    if (inData && c === "<" && !isDataClose(text, i)) {
      // SQL comparison operators and '<' inside literals are text, not tags.
      i++;
      continue;
    }
    if (inData && c === "{") {
      i++;
      continue;
    }

    if (c === "<" && !inScript && bracketStack.length === 0 && text.startsWith("<!--", i)) {
      const end = text.indexOf("-->", i + 4);
      i = end === -1 ? n : end + 3;
      continue;
    }

    if (c === "<" && bracketStack.length === 0 && (!inScript || isScriptClose(text, i) || (inData && isDataClose(text, i)))) {
      // Closing tag.
      if (text[i + 1] === "/") {
        const m = /^<\/([A-Za-z0-9_:-]+)/.exec(text.slice(i));
        if (m) {
          const name = m[1];
          const startOffset = i;
          const gt = findTagEnd(text, i);
          i = gt === -1 ? n : gt + 1;
          let popped = false;
          for (let k = tagStack.length - 1; k >= 0; k--) {
            if (tagStack[k].name.toLowerCase() === name.toLowerCase()) {
              for (let j = tagStack.length - 1; j > k; j--) {
                const unclosed = tagStack[j];
                findings.push({
                  message: `Unclosed tag <${unclosed.name}>.`,
                  start: unclosed.offset,
                  end: unclosed.offset + unclosed.name.length + 1,
                  severity: 0,
                });
              }
              tagStack.length = k;
              popped = true;
              break;
            }
          }
          if (!popped) {
            findings.push({
              message: `Unexpected closing tag </${name}>.`,
              start: startOffset,
              end: startOffset + m[0].length,
              severity: 0,
            });
          }
          if (name.toLowerCase() === "norsa:script") inScript = false;
          if (name.toLowerCase() === "norsa:data") inData = false;
          continue;
        }
      }
      // Opening tag.
      const m = /^<([A-Za-z0-9_:-]+)/.exec(text.slice(i));
      if (m) {
        const name = m[1];
        const lower = name.toLowerCase();
        const startOffset = i;
        const gt = findTagEnd(text, i);
        const selfClosing = gt !== -1 && text[gt - 1] === "/";
        i = gt === -1 ? n : gt + 1;
        if (components && components.ready() && /^[A-Z]/.test(name) && !components.find(name)) {
          const suggestion = components.suggest(name);
          findings.push({
            message: suggestion
              ? `Component <${name}> was not found. Did you mean <${suggestion.name}>?`
              : `Component <${name}> was not found. Add ${name}.nsn under src/ (not pages/) or check nsnsrc.`,
            start: startOffset + 1,
            end: startOffset + 1 + name.length,
            severity: 0,
            code: "component-not-found",
            suggestion: suggestion ? suggestion.name : null,
          });
        }
        if (!selfClosing && !VOID_TAGS.has(lower)) {
          tagStack.push({ name, offset: startOffset + 1 });
          if (lower === "norsa:script") inScript = true;
          if (lower === "norsa:data") inData = true;
        }
        continue;
      }
    }

    if (c === "<" && inScript) {
      // A comparison operator, not a tag.
      i++;
      continue;
    }

    if (c === "{") {
      bracketStack.push({ char: c, offset: i });
      i++;
      continue;
    }
    if (bracketStack.length > 0 && (c === "(" || c === "[")) {
      bracketStack.push({ char: c, offset: i });
      i++;
      continue;
    }
    if (bracketStack.length > 0 && closing.has(c)) {
      const top = bracketStack[bracketStack.length - 1];
      if (top && matching[top.char] === c) {
        bracketStack.pop();
      } else {
        findings.push({
          message: `Unexpected '${c}'.`,
          start: i,
          end: i + 1,
          severity: 0,
        });
      }
      i++;
      continue;
    }

    i++;
  }

  for (const t of tagStack) {
    findings.push({
      message: `Unclosed tag <${t.name}>.`,
      start: t.offset,
      end: t.offset + t.name.length,
      severity: 0,
    });
  }
  for (const b of bracketStack) {
    findings.push({
      message: `Unclosed '${b.char}'.`,
      start: b.offset,
      end: b.offset + 1,
      severity: 0,
    });
  }

  return findings;
}

function toPosition(text, offset) {
  let line = 0;
  let col = 0;
  for (let i = 0; i < offset && i < text.length; i++) {
    if (text[i] === "\n") {
      line++;
      col = 0;
    } else {
      col++;
    }
  }
  return vscode ? new vscode.Position(line, col) : { line, character: col };
}

function validate(text, components) {
  if (!vscode) return scan(text, components ? { components } : undefined);
  const findings = scan(text, components ? { components } : undefined);
  return findings.map((f) => {
    const range = new vscode.Range(toPosition(text, f.start), toPosition(text, f.end));
    const d = new vscode.Diagnostic(range, f.message, vscode.DiagnosticSeverity.Error);
    d.source = "norsa";
    if (f.code) d.code = f.code;
    if (f.suggestion) d.suggestion = f.suggestion;
    return d;
  });
}

function createProvider(options) {
  if (!vscode) return null;
  const components = options && options.components;
  const collection = vscode.languages.createDiagnosticCollection("norsa");
  const timers = new Map();

  function schedule(document) {
    if (document.languageId !== "norsa") return;
    const existing = timers.get(document.uri.toString());
    if (existing) clearTimeout(existing);
    const handle = setTimeout(() => {
      timers.delete(document.uri.toString());
      collection.set(document.uri, validate(document.getText(), components));
    }, 300);
    timers.set(document.uri.toString(), handle);
  }

  return {
    collection,
    schedule,
    validateNow(document) {
      if (document.languageId !== "norsa") return;
      collection.set(document.uri, validate(document.getText(), components));
    },
    validateAll() {
      for (const document of vscode.workspace.textDocuments) {
        if (document.languageId !== "norsa") continue;
        collection.set(document.uri, validate(document.getText(), components));
      }
    },
  };
}

module.exports = { scan, validate, createProvider };
