<!-- Generated from site/src/pages/docs/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Build with Norsa

Norsa turns a folder of `.nsn` files into a fast, self-contained web app. This guide walks from a fresh directory to a single production binary.

01 · Installation

Install the Zig toolchain, build the CLI, and scaffold your first project.

Start here →
[01 · Installation Install the Zig toolchain, build the CLI, and scaffold your first project. Start here →](/docs/installation)
02 · Routing

Pages, nested layouts, dynamic slugs, and protected routes.

Learn the file map →
[02 · Routing Pages, nested layouts, dynamic slugs, and protected routes. Learn the file map →](/docs/routing)
03 · Templates

Bindings, control flow, shad-norsa components, and icons.

Write a page →
[03 · Templates Bindings, control flow, shad-norsa components, and icons. Write a page →](/docs/templates)
04 · Scripts

Reactive state, actions, and client-side behavior with .nsn scripts.

Add interactivity →
[04 · Scripts Reactive state, actions, and client-side behavior with .nsn scripts. Add interactivity →](/docs/scripts)
05 · Database & auth

Sessions, users, and SQLite through the built-in auth and db modules.

Store data →
[05 · Database & auth Sessions, users, and SQLite through the built-in auth and db modules. Store data →](/docs/database)
06 · Production

Build the bundle, emit a standalone binary, and deploy without Zig.

Ship it →
[06 · Production Build the bundle, emit a standalone binary, and deploy without Zig. Ship it →](/docs/production)
07 · Components

Browse all 55 shad-norsa components with previews and API references.

Browse components →
[07 · Components Browse all 55 shad-norsa components with previews and API references. Browse components →](/components)

## The whole loop

```
mkdir my-app && cd my-app
ns init
ns dev
ns build --binary
./norsa-server --port 8080
```

Development re-renders pages as you save. Production precompiles what it can, then serves static routes from memory and resolves dynamic ones in the same binary. Either way, the source tree stays the source of truth — no generated framework code to commit.

Good to know

SQLite files always live in `db/`. Run `zig build` from the framework root; it does not need a `.env` file.
