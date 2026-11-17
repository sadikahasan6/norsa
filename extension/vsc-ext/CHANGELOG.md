# Change Log

All notable changes to the "norsa" extension will be documented in this file.

Check [Keep a Changelog](http://keepachangelog.com/) for recommendations on how to structure this file.

## [Unreleased]

- Directive completions that fire as you type: `#if`, `#each`, `#await`, `#key`, `:else`, and closers such as `/if` and `/each`. They previously existed only as snippets, but `#` and `:` are not part of the word pattern, so `#if` and `#each` never expanded
- Binding completions inside tags and expressions (`{title}`, `onclick`, `bind:value`, `style:color`, …), triggered by `{`, `:`, or a key name
- Route parameter support in dynamic `[slug]` pages: `{slug}` completes (wherever the page lives) and hovers, and `<slug />` is completed and documented as the outlet it is
- Hover descriptions for SVG `svg` and `path` tags
- Fixed `<norsa:script>` formatting: the internal tag mask shifted the source width, so a character could be dropped after the closing tag and output was not idempotent
- Prettier formatting for `.nsn` files via the bundled `prettier-plugin-norsa.js` (protects `<norsa:head>`, `<slot />`, and component tag casing)
- Component suggestions: typing `<` in `.nsn` files suggests `<Component />` for `.nsn` files found under `src/` (except `page.nsn`, `layout.nsn`, and `pages/`)
- Hover descriptions for tags in `.nsn` files (Norsa directives, components, and HTML elements)
- Initial release