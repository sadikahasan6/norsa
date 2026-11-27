"use strict";

const vscode = require("vscode");

// Every .nsn file under src/: { name, displayPath, suggestable }
// suggestable is false for pages/ subtrees, page.nsn and layout.nsn.
let components = [];
let generation = 0;

function isSuggestable(withinParts) {
  if (withinParts[0] === "pages") return false;
  const base = withinParts[withinParts.length - 1].toLowerCase();
  return base !== "page.nsn" && base !== "layout.nsn";
}

async function refreshComponents() {
  const token = ++generation;
  const files = await vscode.workspace.findFiles("src/**/*.nsn", "**/node_modules/**", 500);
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
    list.push({ name, displayPath: rel, suggestable: isSuggestable(parts) });
  }
  list.sort((a, b) => a.name.localeCompare(b.name));
  components = list;
}

function activateComponentDiscovery(context) {
  const watcher = vscode.workspace.createFileSystemWatcher("src/**/*.nsn");
  watcher.onDidCreate(() => void refreshComponents());
  watcher.onDidDelete(() => void refreshComponents());
  context.subscriptions.push(
    watcher,
    vscode.workspace.onDidChangeWorkspaceFolders(() => void refreshComponents()),
  );
  return refreshComponents();
}

function getComponents() {
  return components;
}

function findComponent(name) {
  const lower = name.toLowerCase();
  return components.find((entry) => entry.name.toLowerCase() === lower) || null;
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
  return components.filter((entry) => entry.suggestable && entry.name.toLowerCase().startsWith(query));
}

module.exports = {
  activateComponentDiscovery,
  refreshComponents,
  getComponents,
  findComponent,
  getTagContext,
  getMatchingComponents,
};
