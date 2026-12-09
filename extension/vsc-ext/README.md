# Norsa

Website: https://sadikahasan6.codeberg.page/norsa/

Language support for Norsa (`.nsn`) files in Visual Studio Code.

- Syntax highlighting for Norsa scripts, inline event handlers, directives, bindings, and component tags.
- Snippets, file icons, utility-class completions, and CSS details in `.nsn` and HTML files.
- Directive and binding completions (`#if`, `#each`, `:else`, `{title}`, `{page.url}`, …) that insert as you type.
- Script helper completions and hovers for `query(sql, params)`, `formData()`, `Actions`, `goto`, `redirect`, and `onMount`, plus the `urlMatch(…):class` and `:attr` directives.
- Route parameter completions and hovers for dynamic `[slug]` pages, including `<slug />`.
- Tailwind CSS IntelliSense support for `.nsn` files when the Tailwind CSS IntelliSense extension is installed.
- Hover descriptions for Norsa directives, bindings, components, and HTML elements.
- Component suggestions for files under `src/` (excluding `page.nsn`, `layout.nsn`, and `pages/`).
- Component attribute completions from the component's declared props, including variant values from `variants.default(…)` maps, plus a quick fix and typo suggestion for missing components.
- Prettier formatting for `.nsn` files, including Format on Save.

## Formatting with Prettier

The extension bundles Prettier and its Norsa parser plugin. `.nsn` files format with **Format Document** and **Format on Save** without extra setup. The formatter uses the project's Prettier configuration when present, and otherwise follows the editor's tab width and spaces/tabs setting.

For command-line Prettier in a project, copy `prettier-plugin-norsa.js` into that project, install Prettier (`npm install --save-dev prettier`), and configure the plugin:

```json
{
  "plugins": ["./prettier-plugin-norsa.js"],
  "overrides": [{ "files": "*.nsn", "options": { "parser": "norsa" } }]
}
```

Tag names are protected: `<norsa:head>`, `<slot />`, and component casing (`<Button>`, `<Table>`) are preserved.

## Build from Git

Requires Node.js and npm. Clone the repository, install the locked dependencies, and package the extension:

```sh
git clone https://codeberg.org/sadikahasan6/norsa.git
cd norsa/extension/vsc-ext
npm ci
npm run build
```

This creates a `.vsix` package in this directory. To install it in VS Code, run:

```sh
npm run install:code
```

For VSCodium, use `npm run install:codium` instead.