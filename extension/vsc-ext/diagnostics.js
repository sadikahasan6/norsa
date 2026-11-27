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

// Pure scanner: returns an array of { message, start, end, severity } where
// start/end are flat character offsets into `text`. No vscode dependency.
function scan(text) {
  const findings = [];
  const matching = { "{": "}", "(": ")", "[": "]" };
  const closing = new Set(["}", ")", "]"]);

  const tagStack = []; // { name, offset }
  const bracketStack = []; // { char, offset }

  let i = 0;
  const n = text.length;
  while (i < n) {
    const c = text[i];

    // Line comments.
    if (c === "/" && text[i + 1] === "/") {
      while (i < n && text[i] !== "\n") i++;
      continue;
    }
    if (c === "/" && text[i + 1] === "*") {
      const end = text.indexOf("*/", i + 2);
      i = end === -1 ? n : end + 2;
      continue;
    }
    // HTML comments.
    if (c === "<" && text.startsWith("<!--", i)) {
      const end = text.indexOf("-->", i + 4);
      i = end === -1 ? n : end + 3;
      continue;
    }
    // String literals.
    if (c === '"' || c === "'" || c === "`") {
      const quote = c;
      i++;
      while (i < n) {
        if (text[i] === "\\") {
          i += 2;
          continue;
        }
        if (text[i] === quote) {
          i++;
          break;
        }
        i++;
      }
      continue;
    }

    if (c === "<") {
      // Closing tag.
      if (text[i + 1] === "/") {
        const m = /^<\/([A-Za-z0-9_:-]+)/.exec(text.slice(i));
        if (m) {
          const name = m[1];
          const startOffset = i;
          const gt = text.indexOf(">", i);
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
          continue;
        }
      }
      // Opening tag.
      const m = /^<([A-Za-z0-9_:-]+)/.exec(text.slice(i));
      if (m) {
        const name = m[1];
        const lower = name.toLowerCase();
        const startOffset = i;
        const gt = text.indexOf(">", i);
        const selfClosing = gt !== -1 && text[gt - 1] === "/";
        i = gt === -1 ? n : gt + 1;
        if (!selfClosing && !VOID_TAGS.has(lower)) {
          tagStack.push({ name, offset: startOffset + 1 });
        }
        continue;
      }
    }

    if (c === "{" || c === "(" || c === "[") {
      bracketStack.push({ char: c, offset: i });
      i++;
      continue;
    }
    if (closing.has(c)) {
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

function validate(text) {
  if (!vscode) return scan(text);
  const findings = scan(text);
  return findings.map((f) => {
    const range = new vscode.Range(toPosition(text, f.start), toPosition(text, f.end));
    const d = new vscode.Diagnostic(range, f.message, vscode.DiagnosticSeverity.Error);
    d.source = "norsa";
    return d;
  });
}

function createProvider() {
  if (!vscode) return null;
  const collection = vscode.languages.createDiagnosticCollection("norsa");
  const timers = new Map();

  function schedule(document) {
    if (document.languageId !== "norsa") return;
    const existing = timers.get(document.uri.toString());
    if (existing) clearTimeout(existing);
    const handle = setTimeout(() => {
      timers.delete(document.uri.toString());
      collection.set(document.uri, validate(document.getText()));
    }, 300);
    timers.set(document.uri.toString(), handle);
  }

  return {
    collection,
    schedule,
    validateNow(document) {
      if (document.languageId !== "norsa") return;
      collection.set(document.uri, validate(document.getText()));
    },
  };
}

module.exports = { scan, validate, createProvider };
