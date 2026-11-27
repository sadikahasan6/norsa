"use strict";

const vscode = require("vscode");
const prettier = require("prettier");
const norsaPrettierPlugin = require("./prettier-plugin-norsa");
const {
 getTagAt,
 getTagDocumentation,
 getHtmlTagCompletions,
 getNorsaTagContext,
 NORSA_TAG_SNIPPETS,
 VOID_TAGS,
} = require("./tag-hovers");
const {
 KEYWORDS,
 getKeywordHover,
 getTemplateContext,
 DIRECTIVE_SNIPPETS,
 BINDING_SNIPPETS,
 isInsideScript,
 keywordContextOk,
} = require("./keyword-hovers");
const {
 activateComponentDiscovery,
 findComponent,
 getTagContext,
 getMatchingComponents,
} = require("./component-completions");
const { createProvider } = require("./diagnostics");

// Snippet items for a template position: '{#', '{#i', '{:e', '{/if' and the
// brace-less '#if', ':else', '/each'. `slug` is only offered where the router
// actually injects it — files under a '[slug]' directory (src/router.zig) —
// while bindings marked `always` (the `page` object) exist on every page.
function getTemplateItems(document, position, template) {
 const lineText = document.lineAt(position.line).text;
 // The editor auto-closes '{' to '{}', so the brace after the cursor belongs
 // to the snippet; swallowing it keeps '{#if' from expanding to
 // '{#if …}{/if}}'.
 const swallow = lineText[position.character] === "}";
 const range = new vscode.Range(
   position.line,
   position.character - template.back,
   position.line,
   swallow ? position.character + 1 : position.character,
 );
 const dynamic = document.uri.fsPath.includes("[slug]");
 const entries = template.directives.concat(
   template.bindings.filter((entry) => entry.always || dynamic),
 );
 return entries.map((entry) => {
   const item = new vscode.CompletionItem(entry.label, vscode.CompletionItemKind.Snippet);
   item.detail = entry.body != null ? "Norsa directive" : "Norsa binding";
   // The label carries the '{' (and any '#', ':' or '/') that the range
   // replaces, so it doubles as a filterText VS Code scores against '{#i'.
   item.filterText = entry.label;
   item.insertText = new vscode.SnippetString(entry.body != null ? entry.body : entry.insert);
   item.range = range;
   item.sortText = "0" + entry.prefix;
   item.documentation = new vscode.MarkdownString(entry.doc);
   return item;
 });
}

function activate(context) {
 void activateComponentDiscovery(context);

 const diagnostics = createProvider();
 context.subscriptions.push(diagnostics.collection);
 for (const document of vscode.workspace.textDocuments) {
   diagnostics.validateNow(document);
 }
 context.subscriptions.push(
   vscode.workspace.onDidOpenTextDocument((document) => diagnostics.validateNow(document)),
   vscode.workspace.onDidChangeTextDocument((event) => diagnostics.schedule(event.document)),
   vscode.workspace.onDidSaveTextDocument((document) => diagnostics.validateNow(document)),
 );

 const provider = {
 provideCompletionItems(document, position) {
 const linePrefix = document.lineAt(position.line).text.slice(0, position.character);
 if (document.languageId !== "norsa") return undefined;
 const offset = document.offsetAt(position);
 const text = document.getText();

 if (isInsideScript(text, offset)) {
 if (!keywordContextOk(linePrefix)) return undefined;
 return Object.entries(KEYWORDS).map(([word, entry]) => {
 const item = new vscode.CompletionItem(word, vscode.CompletionItemKind.Snippet);
 item.detail = "Norsa keyword";
 item.filterText = word;
 item.insertText = new vscode.SnippetString(entry.insert);
 item.sortText = "0" + word;
 item.documentation = new vscode.MarkdownString(entry.doc);
 return item;
 });
 }

 const template = getTemplateContext(text.slice(0, offset));
 const tagSnippet = getNorsaTagContext(linePrefix);
 const tagContext = getTagContext(linePrefix);
 if (!template && !tagContext && !tagSnippet) return undefined;
 const matches = tagContext ? getMatchingComponents(tagContext.token) : [];
 const componentNames = new Set(matches.map((entry) => entry.name.toLowerCase()));
 const htmlNames = (tagContext
 ? getHtmlTagCompletions(tagContext.token, tagContext.closing)
 : []
 ).filter((name) => !componentNames.has(name));
 if (!template && !matches.length && !htmlNames.length && !tagSnippet) return undefined;
 const replaceRange = tagContext
 ? new vscode.Range(position.line, tagContext.start, position.line, position.character)
 : undefined;
 const items = template ? getTemplateItems(document, position, template) : [];
 items.push(...matches.map((component) => {
 const insert = tagContext.closing ? `</${component.name}>` : `<${component.name} />`;
 const item = new vscode.CompletionItem(insert, vscode.CompletionItemKind.Snippet);
 item.detail = component.displayPath;
 item.filterText = tagContext.closing ? `</${component.name}` : `<${component.name}`;
 item.insertText = insert;
 item.range = replaceRange;
 item.sortText = "0" + component.name;
 item.documentation = new vscode.MarkdownString(
 getTagDocumentation(component.name, component.displayPath),
 );
 return item;
 }));
 for (const name of htmlNames) {
 let insertText;
 if (tagContext.closing) insertText = `</${name}>`;
 else if (name === "img") insertText = new vscode.SnippetString('<img src="$1" />');
 else if (VOID_TAGS.has(name)) insertText = `<${name} />`;
 else insertText = new vscode.SnippetString(`<${name}>$0</${name}>`);
 const item = new vscode.CompletionItem(name, vscode.CompletionItemKind.Keyword);
 item.detail = "HTML tag";
 item.filterText = (tagContext.closing ? "</" : "<") + name;
 item.insertText = insertText;
 item.range = replaceRange;
 item.sortText = "1" + name;
 item.documentation = new vscode.MarkdownString(getTagDocumentation(name));
 items.push(item);
 }
 if (tagSnippet) {
 const snippetRange = new vscode.Range(
 position.line,
 tagSnippet.start,
 position.line,
 position.character,
 );
 for (const entry of NORSA_TAG_SNIPPETS) {
 if (!entry.prefix.startsWith(tagSnippet.typed)) continue;
 const item = new vscode.CompletionItem(entry.label, vscode.CompletionItemKind.Snippet);
 item.detail = "Norsa tag";
 // The label carries the '<' that snippetRange replaces, so it doubles as a
 // filterText that survives VS Code's fuzzy filter (see NORSA_TAG_SNIPPETS).
 item.filterText = entry.label;
 item.insertText = new vscode.SnippetString(entry.body);
 item.range = snippetRange;
 item.sortText = "0" + entry.prefix;
 item.documentation = new vscode.MarkdownString(getTagDocumentation(entry.prefix));
 items.push(item);
 }
 }
 return items;
 },
 };

 context.subscriptions.push(
 vscode.languages.registerCompletionItemProvider(
 [{ language: "norsa" }, { language: "html" }],
 provider,
 " ", "-", ":", "/", "[", "<", "{", "#",
 ),
 );

 const hoverProvider = {
 provideHover(document, position) {
 const text = document.getText();
 const offset = document.offsetAt(position);
 const tag = getTagAt(text, offset);
 if (!tag) {
 const keyword = getKeywordHover(text, offset);
 if (!keyword) return undefined;
 return new vscode.Hover(
 new vscode.MarkdownString(keyword.documentation),
 new vscode.Range(document.positionAt(keyword.start), document.positionAt(keyword.end)),
 );
 }
 const component = findComponent(tag.name);
 const templatePath = component && component.suggestable ? component.displayPath : undefined;
 const documentation = getTagDocumentation(tag.name, templatePath);
 if (!documentation) return undefined;
 const range = new vscode.Range(
 document.positionAt(tag.start),
 document.positionAt(tag.end),
 );
 return new vscode.Hover(new vscode.MarkdownString(documentation), range);
 },
 };

 context.subscriptions.push(
 vscode.languages.registerHoverProvider({ language: "norsa" }, hoverProvider),
 );

 const formatterProvider = {
  async provideDocumentFormattingEdits(document, options) {
   const text = document.getText();
   const config = (await prettier.resolveConfig(document.uri.fsPath)) || {};
   const formatted = await prettier.format(text, {
	...config,
	parser: "norsa",
	plugins: [...(config.plugins || []), norsaPrettierPlugin],
	tabWidth: config.tabWidth || options.tabSize,
	useTabs: config.useTabs ?? !options.insertSpaces,
   });
   return [
	vscode.TextEdit.replace(
	 new vscode.Range(document.positionAt(0), document.positionAt(text.length)),
	 formatted,
	),
   ];
  },
 };

 context.subscriptions.push(
  vscode.languages.registerDocumentFormattingEditProvider(
   { language: "norsa" },
   formatterProvider,
  ),
 );
}

function deactivate() {}

module.exports = { activate, deactivate };