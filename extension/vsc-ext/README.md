# Norsa

Norsa language support for Visual Studio Code.

## Build from Git

Requires Node.js and npm. Clone the repository, install the locked dependencies, and package the extension:

```sh
git clone https://codeberg.org/sadikahasan6/norsa.git
cd norsa/extension/vsc-ext
npm ci
npm run build
```

This creates `norsa-0.0.1.vsix` in this directory. To install it in VS Code, run:

```sh
npm run install:code
```

For VSCodium, use `npm run install:codium` instead.

## Publishing to Open VSX

Open VSX is the extension registry used by VSCodium and some other VS Code-compatible editors. To publish there, first sign in at [open-vsx.org](https://open-vsx.org/), accept the publisher agreement, and create an access token. The first publication also requires creating the `sadikahasan6` namespace, which must match the `publisher` field in `package.json`.

Set the token in your shell without adding it to the command history, then create the namespace once and publish:

```sh
export OVSX_PAT="your-open-vsx-token"
npx ovsx create-namespace sadikahasan6
npm run publish:openvsx
```

After the namespace exists, future releases only need `npm run publish:openvsx`. Bump the `version` in `package.json` before publishing each release. The token can be revoked from your Open VSX account settings when no longer needed.

- Syntax highlighting for `.nsn` files: `<norsa:script>` JavaScript (`const`/`let`/`fn`), inline `onclick={handler}` expressions, `{#if}`/`{#each}` directives, `{bindings}`, and normal-colored self-closing/component tags — plus snippets and file icons.
- Utility-class completions and CSS details in `.nsn` and HTML files.
- Tailwind CSS IntelliSense support for `.nsn` files when the Tailwind CSS IntelliSense extension is installed.
- Hover descriptions for Norsa directives, components, and HTML elements.
- Typing `<` suggests components found under `src/` as `<Component />` (excluding `page.nsn`, `layout.nsn`, and `pages/`).
- Prettier formatting for `.nsn` files via the bundled plugin (see below).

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
