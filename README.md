<img src="extension/vsc-ext/logo.png" alt="Norsa logo" width="64">


# Norsa 🌿️

Norsa is a web framework for building web applications.

Source: [codeberg.org/sadikahasan6/norsa](https://codeberg.org/sadikahasan6/norsa).

## Requirements

- Zig 0.17.1 or later

## Build

```sh
zig build
```

## Create a project

Add `zig-out/bin` to your `PATH`, then run:

```sh
mkdir my-site && cd my-site
ns init
ns dev
```

The development server runs at `http://127.0.0.1:8080` by default. Set `PORT` in `.env` to change the port.

Show the installed Norsa version with:

```sh
ns version
```

## What `ns init` creates

`ns init` scaffolds a complete project in the current directory:

- `src/pages/` — a welcome page, layout, and error page
- `src/lib/shad-norsa/` — 64 shadcn-style components
- `src/lib/tabler-icons v3.51.0/` — the complete Tabler Icons set (6,287 icons)
- `.env` — every supported setting, with examples and safe defaults
- `public/favicon.svg` and the editor-only `src/norsa-tw.css` helper

Components are discovered by tag name, so no imports are needed:

```nsn
<Card>
  <CardHeader>
    <CardTitle>Hello</CardTitle>
  </CardHeader>
  <CardContent>
    <Button variant="default">Save</Button>
  </CardContent>
</Card>
```

Icons are referenced with `nsnsrc`:

```nsn
<IconActivity nsnsrc="src/lib/tabler-icons v3.51.0/IconActivity.nsn" />
```

See the [shad-norsa](example/src/lib/shad-norsa/README.md) and
[Tabler Icons](example/src/lib/tabler-icons%20v3.51.0/README.md) guides for the
full component list and usage notes.

## Dark mode

`dark:` utilities compile to a `.dark` ancestor selector (`.dark .dark\:bg-slate-950`),
so a theme is opt-in instead of following the operating system:

```html
<html class="dark">
```

Add or remove the class to switch themes, for example from a toggle button.

**Breaking change:** earlier versions emitted `@media (prefers-color-scheme: dark)` for
`dark:` classes and switched with the system setting. Nothing follows the operating
system now, so an app that relied on that must put `class="dark"` on a root element, or
set it from a `window.matchMedia('(prefers-color-scheme: dark)')` listener to keep the
old behaviour.

## Database

`query(sql, params)` inside `<norsa:script>` runs against the database configured in
`.env`. PostgreSQL is the default engine:

```sh
DB_ENGINE=postgres
DB_HOST=127.0.0.1
DB_PORT=5432
DB_DATABASE=myapp
DB_USERNAME=postgres
DB_PASSWORD=
```

SQLite uses a single file and needs no server:

```sh
DB_ENGINE=sqlite
DB_DATABASE=app.db
```

The file is created on first use. A `DB_DATABASE` ending in `.db`, `.sqlite` or
`.sqlite3` also selects SQLite without `DB_ENGINE`. `DB_CONNECTION` is accepted as an
alias for `DB_ENGINE`.

Both engines share the same `query` API and `$1`/`?` placeholders. Browse and edit
the database with `ns db:studio`; for SQLite, rows are identified by their primary
key (the engine has no SQL-level `rowid`). Until a database is configured,
`ns db:studio` shows setup instructions instead of opening the default connection.

## Working on the bundled components

`ns init` embeds `asset/lib.tar.gz`, a snapshot of `example/src/lib`. Every
`zig build` compares the archive with the example tree and fails if a file is
missing, extra, or different, so a release cannot silently ship outdated
components.

After editing a component, regenerate the archive:

```sh
tar -C example/src -czf asset/lib.tar.gz lib
```

The archive is checked again on the next `zig build`, including `zig build test`.

## Tests

```sh
zig build test
```
