"use strict";

const vscode = require("vscode");
const { parseComponentProps } = require("./component-props");

// Every .nsn file under src/: { name, displayPath, uri, suggestable }
// suggestable is false for pages/ subtrees, page.nsn and layout.nsn.
let components = [];
let generation = 0;
let ready = false;
let changeListener = null;
const propsCache = new Map();

function isSuggestable(withinParts) {
  if (withinParts[0] === "pages") return false;
  const base = withinParts[withinParts.length - 1].toLowerCase();
  return base !== "page.nsn" && base !== "layout.nsn";
}

async function refreshComponents() {
  const token = ++generation;
  const files = await vscode.workspace.findFiles(
    "src/**/*.nsn",
    "**/node_modules/**",
    10000,
  );
  if (token !== generation) return;

  const seen = new Set();
  const list = [];
  for (const uri of files) {
    const rel = vscode.workspace.asRelativePath(uri, false);
    if (!rel.startsWith("src/")) continue;
    const within = rel.slice(4);
    const parts = within.split("/");
    const base = parts[parts.length - 1];
    if (!base.toLowerCase().endsWith(".nsn")) continue;
    const raw = base.slice(0, -4);
    // Grab any template under src/, not just identifiers: a component is any
    // .nsn file, and its display name is derived from the file name.
    if (raw.length === 0) continue;
    const name = raw.charAt(0).toUpperCase() + raw.slice(1);
    const key = name.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    list.push({
      name,
      displayPath: rel,
      uri,
      suggestable: isSuggestable(parts),
    });
  }
  list.sort((a, b) => a.name.localeCompare(b.name));
  components = list;
  propsCache.clear();
  ready = true;
}

function notifyChange() {
  if (changeListener) changeListener();
}

function activateComponentDiscovery(context, onChange) {
  changeListener = onChange || null;
  const watcher = vscode.workspace.createFileSystemWatcher("src/**/*.nsn");
  const refresh = () => {
    void refreshComponents()
      .then(notifyChange)
      .catch(() => {});
  };
  watcher.onDidCreate(refresh);
  watcher.onDidDelete(refresh);
  watcher.onDidChange(() => {
    propsCache.clear();
    notifyChange();
  });
  context.subscriptions.push(
    watcher,
    vscode.workspace.onDidChangeWorkspaceFolders(refresh),
  );
  return refreshComponents().then(notifyChange);
}

function getComponents() {
  return components;
}

function isComponentsReady() {
  return ready;
}

function findComponent(name, suggestableOnly) {
  const lower = name.toLowerCase();
  return (
    components.find(
      (entry) =>
        entry.name.toLowerCase() === lower &&
        (!suggestableOnly || entry.suggestable),
    ) || null
  );
}

async function getComponentProps(component) {
  if (!component || !component.uri) return [];
  const key = component.displayPath;
  if (propsCache.has(key)) return propsCache.get(key);
  try {
    const bytes = await vscode.workspace.fs.readFile(component.uri);
    const text = Buffer.from(bytes).toString("utf8");
    const props = parseComponentProps(text);
    propsCache.set(key, props);
    return props;
  } catch (error) {
    return [];
  }
}

function editDistance(a, b) {
  const previous = new Array(b.length + 1);
  for (let j = 0; j <= b.length; j++) previous[j] = j;
  for (let i = 1; i <= a.length; i++) {
    let diagonal = previous[0];
    previous[0] = i;
    for (let j = 1; j <= b.length; j++) {
      const saved = previous[j];
      previous[j] = Math.min(
        previous[j] + 1,
        previous[j - 1] + 1,
        diagonal + (a[i - 1] === b[j - 1] ? 0 : 1),
      );
      diagonal = saved;
    }
  }
  return previous[b.length];
}

function suggestComponent(name) {
  const query = name.toLowerCase();
  if (query.length < 3) return null;
  let best = null;
  let bestScore = Infinity;
  for (const entry of components) {
    if (!entry.suggestable) continue;
    const candidate = entry.name.toLowerCase();
    let score = editDistance(query, candidate);
    if (candidate.startsWith(query) || query.startsWith(candidate)) {
      score = Math.min(score, Math.abs(candidate.length - query.length));
    }
    if (score < bestScore) {
      bestScore = score;
      best = entry;
    }
  }
  const limit = Math.max(1, Math.ceil(query.length * 0.34));
  return bestScore <= limit ? best : null;
}

function getTagContext(linePrefix) {
  const match = /<\/?([A-Za-z0-9_-]*)$/.exec(linePrefix);
  if (!match) return null;
  return {
    token: match[1],
    closing: match[0][1] === "/",
    start: match.index,
  };
}

function getMatchingComponents(token) {
  const query = token.toLowerCase();
  return components.filter(
    (entry) => entry.suggestable && entry.name.toLowerCase().startsWith(query),
  );
}

module.exports = {
  activateComponentDiscovery,
  refreshComponents,
  getComponents,
  isComponentsReady,
  findComponent,
  getComponentProps,
  suggestComponent,
  getTagContext,
  getMatchingComponents,
};
