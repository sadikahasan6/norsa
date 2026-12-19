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
 BIND_ATTRIBUTES,
 bindAttributeDoc,
 getBindCompletionContext,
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
 getComponentProps,
 isComponentsReady,
 suggestComponent,
} = require("./component-completions");
const { getComponentAttributeContext } = require("./component-props");
const { createProvider } = require("./diagnostics");

const COMMON_COMPONENT_ATTRIBUTES = [
 {
   name: "class",
   detail: "HTML class · merged with the component root",
   doc: "**`class`** — added to the root element's class list, after the component's own classes.",
 },
 {
   name: "id",
   detail: "HTML attribute · forwarded to the component root",
   doc: "**`id`** — forwarded to the component's root element.",
 },
 {
   name: "style",
   detail: "HTML attribute · forwarded to the component root",
   doc: "**`style`** — forwarded to the component's root element.",
 },
 {
   name: "nsnsrc",
   detail: "Norsa · choose the component file",
   doc: "**`nsnsrc`** — picks a specific component file when more than one file has the same name. For example `nsnsrc=\"/components/one\"`.",
 },
];

function completionRange(document, start, end) {
 return new vscode.Range(document.positionAt(start), document.positionAt(end));
}

function propDocumentation(prop) {
 const lines = ["**`" + prop.name + "`** — component prop"];
 if (prop.defaultValue != null) lines.push("Default: `" + prop.defaultValue + "`");
 if (prop.values && prop.values.length) {
   lines.push("Values: " + prop.values.map((value) => "`" + value + "`").join(", "));
 }
 if (prop.source === "conditional") {
   lines.push("Used by the component's `{#if " + prop.name + "}` branch. Pass a value to render that branch.");
 } else {
   lines.push("Set it as an attribute on the component tag. Undeclared attributes are forwarded to the component root.");
 }
 return new vscode.MarkdownString(lines.join("\n\n"));
}

function componentAttributeItems(document, context, props) {
 if (context.kind === "value") {
   const prop = props.find((entry) => entry.name === context.propName);
   if (!prop) return [];
   let values = prop.values || [];
   if (!values.length && prop.source === "type" && prop.defaultValue) {
     values = [prop.defaultValue];
   }
   if (!values.length) return [];
   const range = completionRange(document, context.start, context.end);
   return values.map((value) => {
     const item = new vscode.CompletionItem(value, vscode.CompletionItemKind.EnumMember);
     item.detail = value === prop.defaultValue ? "Default value" : "Allowed value";
     item.filterText = value;
     item.insertText = context.quoted ? value : '"' + value.replace(/"/g, "&quot;") + '"';
     item.range = range;
     item.sortText = (value === prop.defaultValue ? "0" : "1") + value;
     item.documentation = propDocumentation(prop);
     return item;
   });
 }

 const used = new Set(context.existing || []);
 const range = completionRange(document, context.start, context.end);
 const items = [];
 for (const prop of props) {
   if (used.has(prop.name.toLowerCase())) continue;
   const item = new vscode.CompletionItem(prop.name, vscode.CompletionItemKind.Property);
   item.detail = prop.defaultValue != null ? "Prop · default \"" + prop.defaultValue + "\"" : "Component prop";
   item.filterText = prop.name;
   item.insertText = new vscode.SnippetString(prop.name + '="$1"');
   item.range = range;
   item.sortText = "0" + prop.name;
   item.documentation = propDocumentation(prop);
   items.push(item);
 }
 for (const attribute of COMMON_COMPONENT_ATTRIBUTES) {
   if (used.has(attribute.name)) continue;
   const item = new vscode.CompletionItem(attribute.name, vscode.CompletionItemKind.Property);
   item.detail = attribute.detail;
   item.filterText = attribute.name;
   item.insertText = new vscode.SnippetString(attribute.name + '="$1"');
   item.range = range;
   item.sortText = "1" + attribute.name;
   item.documentation = new vscode.MarkdownString(attribute.doc);
   items.push(item);
 }
 return items;
}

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
 const componentIndex = {
   ready: isComponentsReady,
   find: (name) => findComponent(name, true),
   suggest: suggestComponent,
 };
 const diagnostics = createProvider({ components: componentIndex });
 context.subscriptions.push(diagnostics.collection);
 for (const document of vscode.workspace.textDocuments) {
   diagnostics.validateNow(document);
 }
 context.subscriptions.push(
   vscode.workspace.onDidOpenTextDocument((document) => diagnostics.validateNow(document)),
   vscode.workspace.onDidChangeTextDocument((event) => diagnostics.schedule(event.document)),
   vscode.workspace.onDidSaveTextDocument((document) => diagnostics.validateNow(document)),
 );
 const discovery = activateComponentDiscovery(context, () => diagnostics.validateAll());
 void discovery.then(() => diagnostics.validateAll()).catch(() => {});

 const provider = {
 async provideCompletionItems(document, position) {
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

 // bind:… attributes on any element: two-way state for the native inputs.
 const bindContext = getBindCompletionContext(text, offset);
 if (bindContext) {
 const items = [];
 for (const name of BIND_ATTRIBUTES) {
 if (!name.startsWith(bindContext.typed)) continue;
 const item = new vscode.CompletionItem(name, vscode.CompletionItemKind.Keyword);
 item.detail = "Norsa binding";
 item.filterText = name;
 item.insertText = new vscode.SnippetString(name + "={$1}");
 item.range = completionRange(document, bindContext.start, position.character);
 item.sortText = "0" + name;
 item.documentation = new vscode.MarkdownString(bindAttributeDoc(name));
 items.push(item);
 }
 if (items.length) return items;
 }

 const attributeContext = getComponentAttributeContext(text, offset);
 if (attributeContext && /^[A-Z]/.test(attributeContext.tagName)) {
 const component = findComponent(attributeContext.tagName, true);
 if (component) {
 const props = await getComponentProps(component);
 return componentAttributeItems(document, attributeContext, props);
 }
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
 " ", "-", ":", "/", "[", "<", "{", "#", "=", '"', "'",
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

 const codeActionProvider = {
 provideCodeActions(document, range, context) {
 return context.diagnostics
 .filter((diagnostic) => diagnostic.code === "component-not-found" && diagnostic.suggestion)
 .map((diagnostic) => {
 const action = new vscode.CodeAction(
 `Replace with <${diagnostic.suggestion}>`,
 vscode.CodeActionKind.QuickFix,
 );
 action.diagnostics = [diagnostic];
 action.isPreferred = true;
 action.edit = new vscode.WorkspaceEdit();
 action.edit.replace(document.uri, diagnostic.range, diagnostic.suggestion);
 return action;
 });
 },
 };

 context.subscriptions.push(
 vscode.languages.registerCodeActionsProvider({ language: "norsa" }, codeActionProvider, {
 providedCodeActionKinds: [vscode.CodeActionKind.QuickFix],
 }),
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