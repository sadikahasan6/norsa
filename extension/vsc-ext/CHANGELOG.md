# Change Log

All notable changes to the "norsa" extension will be documented in this file.

Check [Keep a Changelog](http://keepachangelog.com/) for recommendations on how to structure this file.

## [Unreleased]

- Prettier formatting for `.nsn` files via the bundled `prettier-plugin-norsa.js` (protects `<norsa:head>`, `<slot />`, and component tag casing)
- Component suggestions: typing `<` in `.nsn` files suggests `<Component />` for `.nsn` files found under `src/` (except `page.nsn`, `layout.nsn`, and `pages/`)
- Hover descriptions for tags in `.nsn` files (Norsa directives, components, and HTML elements)
- Initial release