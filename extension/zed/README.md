# Norsa support for Zed

Website: https://sadikahasan6.codeberg.page/norsa/

This extension adds basic language registration and syntax highlighting for Norsa `.nsn` template files. It follows the syntax used by the Norsa framework and its VS Code grammar: HTML-like markup, Norsa tags, template directives, JavaScript script blocks, and expression bindings.

## Install for development

1. Open Zed's Extensions view.
2. Choose **Install Dev Extension**.
3. Select this `extension/zed` directory.
4. Open a `.nsn` file and select the Norsa language if it is not detected automatically.

## Current scope

This is an initial syntax extension. It does not currently provide the VS Code extension's completions, component discovery, hovers, or Prettier formatter. It reuses the upstream Tree-sitter HTML grammar, so it provides HTML-oriented parsing rather than a dedicated Norsa parser. Norsa template directives and expressions are highlighted with query-level rules; complex expressions and component syntax may need a custom grammar for more complete editor support.

The Norsa compiler remains in the Zig project under `src/`.