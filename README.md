<img src="extension/vsc-ext/logo.png" alt="Norsa logo" width="64">


# Norsa 🌿️

Norsa is a web framework for building web applications.

Source: [github.com/sadikahasan6/norsa](https://github.com/sadikahasan6/norsa).

Website: [sadikahasan6.github.io/norsa](https://sadikahasan6.github.io/norsa/).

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

On a terminal, `ns init` ends by asking which database the project should use —
SQLite, PostgreSQL, or none — and writes the answer to `.env`. A piped or
scripted `ns init` never waits for an answer: it skips the question and leaves
the database unconfigured, so `ns init db` can be run whenever it suits.

`ns init` prints the useful next commands when it finishes:

```sh
ns init db       # configure SQLite (or Postgres) in .env
ns init auth     # add /auth and /protected demo pages (requires db)
ns dev           # start the development server
ns build          # build the production bundle into dist/
ns build --binary # dist/ plus a standalone production server
ns build --static # self-contained static site in dist-static/ (asks for a base)
ns serve          # serve the production bundle
ns db:studio      # browse the configured database
```

## Static site

`ns build --static` renders every static page into `dist-static/`, copies the
whole `public/` directory, adds `404.html` and `_norsa.css`, and leaves the
normal server bundle in `dist/` untouched. Dynamic (`[slug]`) and protected
(`+name`) routes cannot be resolved without a request; the build reports how
many were skipped. Redirecting routes are skipped for the same reason.

```sh
ns build --static
ns serve --static          # preview the generated site locally
```

### Serving from a sub-path

A static host that serves the project under a sub-path — GitHub Pages
publishes a repository at `sadikahasan6.github.io/norsa` — cannot use a
build made for the domain root: `/_norsa.css` and `/docs` would resolve above
the repository. Tell the build where the site lives and it restates every
root-absolute URL under that base:

```sh
ns build --static --base /norsa
ns serve --static          # answers at /norsa/... exactly like the host
```

Run on a terminal, `ns build --static` asks for the base path instead; press
enter for `/` when the site really is at the domain root. A piped or scripted
build never waits and keeps `/`, so pass `--base` there. The answer is recorded
in `dist-static/.norsa-base`, which `ns serve --static` reads to mount the
preview at the same path. Upload the *contents* of `dist-static/` into that
path on the host; `.norsa-base` is build metadata and is not served.

`--base` belongs to static builds only. A server bundle resolves dynamic
routes, form actions and `/_norsa/query` against the request target itself, so
`ns serve --base /norsa` refuses rather than mount half a site; build with
`ns build --static --base /norsa` and preview with `ns serve --static`.

Plain `ns serve` still serves `dist/`; if only `dist-static/` exists, it
automatically serves that folder instead.

Show the installed Norsa version with:

```sh
ns version
```

## Standalone production binary

`ns build --binary` writes the usual `dist/` bundle and also copies a
standalone production server into the project root (`norsa-server`, or
`norsa-server.exe` on Windows). The bytes are compiled into `ns` when Norsa
itself is built, so a project never needs Zig installed to produce or run its
server:

```sh
ns build --binary
./norsa-server --port 8080
HOST=0.0.0.0 PORT=8080 ./norsa-server
```

The server is compiled for the host target and is about 28 MB on Linux x86-64
(28,682,888 B). It uses the same production HTTP server as `ns serve` (the
vendored `src/httpz` event loop and worker pool). It serves the built bundle
from memory and resolves dynamic routes, protected pages, form actions, and
queries; dynamic route handling is checked on a dynamic site. On Windows the
CLI names the file `norsa-server.exe`; host and port come from `--host`,
`--port`, `HOST`, or `PORT`.

Building the framework itself needs only `zig build`; there is no root `.env`
to configure and none is read by the build.

## What `ns init` creates

`ns init` scaffolds a complete project in the current directory:

- `src/pages/` — a welcome page, layout, and error page
- `src/lib/norsa-components/` — 56 shadcn-style components (164 files: 33 single files
  plus 23 folders for the compound families)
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

After `ns init`, see `src/lib/norsa-components/README.md` and
`src/lib/tabler-icons v3.51.0/README.md` for the full component list and usage
notes.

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
`.env`. Supported database engines: PostgreSQL (the default) and SQLite.
PostgreSQL is the default engine:

```sh
DB_ENGINE=postgres
DB_HOST=127.0.0.1
DB_PORT=5432
DB_DATABASE=myapp
DB_USERNAME=postgres
DB_PASSWORD=
DB_SSLMODE=require
```

Postgres connections use TLS by default (`require`). `verify-full` also checks
the server certificate against the system CA bundle, or `DB_SSLROOTCERT`; `disable`
is plain TCP and only for a trusted local socket (a local server with `ssl = off`
needs it). The password is checked with
SCRAM-SHA-256, and `$1` parameters are bound by the protocol rather than
interpolated into the SQL text, so a value can never change the statement.

SQLite uses a single file and needs no server:

```sh
DB_ENGINE=sqlite
DB_DATABASE=db/app.db
```

The file is created on first use, at the path in `DB_DATABASE`. That path can be
anywhere; `db/app.db` is only the default. A `DB_DATABASE` ending in `.db`,
`.sqlite` or `.sqlite3` also selects SQLite without `DB_ENGINE`. `DB_CONNECTION` is accepted as an
alias for `DB_ENGINE`.

Both engines share the same `query` API and `$1`/`?` placeholders. Browse and edit
the database with `ns db:studio`; for SQLite, rows are identified by their primary
key (the engine has no SQL-level `rowid`). Until a database is configured,
`ns db:studio` shows setup instructions instead of opening the default connection.

Configure a database from the CLI with:

```sh
ns init db                         # SQLite in db/app.db
ns init db --database db/myapp.db  # custom SQLite file path
ns init db --engine postgres       # use PostgreSQL + existing DB_* settings
ns init db --force                 # replace an existing DB_* choice
```

Run on a terminal, `ns init db` asks the engine and the database name instead of
taking the defaults, so `ns init db` on its own is enough to pick a database.

`ns init db` edits only `DB_ENGINE` and `DB_DATABASE`; other `.env` settings are
preserved. When the file already uses the `DB_CONNECTION` alias, that line is
updated instead of adding a second engine setting. Repeat it without flags to see
the current database, or use `--force` to replace it.

The sample `/data` page runs its `query(...)` calls in the browser, so the
command that creates it also writes `QUERY_ALLOW_ANONYMOUS=1` into `.env`. An
answer the project already gave is left alone; the server prints a note when
the page's queries are refused. Without that line a production `ns serve`
answers the page's queries with `401 sign in required`. Comment it out to
require a
signed-in session again; the endpoint still runs only statements written in the
project's own sources.

## Authentication

Norsa has built-in cookie-session authentication. It is only useful when a
database is configured, because accounts and sessions are stored in
`norsa_users` and `norsa_sessions`. Configure one first:

```sh
ns init db
```

Then add the sample auth pages and create the auth tables:

```sh
ns init auth
```

This creates:

- `src/pages/auth/page.nsn` — signup and sign-in forms at `/auth`
- `src/pages/+protected/page.nsn` — a route that requires a signed-in session

The command refuses to run without a configured, reachable database, so a
mostly-static project never gets auth pages it cannot use. If the database is
missing, it prints the `ns init db` step instead of creating the pages.

The server owns these routes; there is no client-side auth library to install:

```text
POST /_norsa/auth/signup   name, username, password -> session + redirect
POST /_norsa/auth/signin   username, password        -> session + redirect
POST /_norsa/auth/signout                           -> redirect
GET  /_norsa/auth/me                                -> session JSON
```

Pages read the resolved identity from `norsa`:

```nsn
{#if norsa.signedIn}
    <p>Hello, {norsa.user.name}</p>
{/if}
```

Passwords are hashed with Argon2id; the session cookie is HttpOnly,
SameSite=Lax, and marked Secure when the request is HTTPS. A folder prefixed
with `+` (like `src/pages/+protected/`) is server-protected: anonymous requests
receive the project's 401 error page before any page code runs.

## Working on the bundled components

`asset/lib.tar.gz` is the source of truth for the starter library that
`ns init` unpacks into `src/lib/`. The build embeds it directly; it does not
depend on a test or example tree.

To change a bundled component, extract the archive, edit the extracted copy,
then repack it:

```sh
rm -rf /tmp/norsa-lib && mkdir -p /tmp/norsa-lib
tar -xzf asset/lib.tar.gz -C /tmp/norsa-lib
# edit /tmp/norsa-lib/lib/...
tar -C /tmp/norsa-lib -czf asset/lib.tar.gz lib
```

The next `zig build` embeds the updated archive.

The preferred workflow is to edit components in `site/src/lib/norsa-components/` (the
single source of truth) and run:

```sh
zig build sync-lib
```

which propagates them to `test/src/lib/norsa-components/` and repacks
`asset/lib.tar.gz`.

## Code signing (Windows releases)

Windows Smart App Control blocks unsigned executables. The `ns.exe` shipped in
the `ns-windows-x64.zip` and `ns-windows-arm64.zip` releases must therefore be signed with a certificate
issued by a certificate authority in Microsoft's Trusted Root Program. A
self-signed certificate is not enough for Smart App Control.

Recommended options:

- **Azure Trusted Signing** (Microsoft) — cloud signing, low cost, fast
  reputation with Smart App Control. Best for an individual maintainer.
- **An OV or EV code-signing certificate** from a CA (DigiCert, Sectigo,
  etc.). EV certificates get immediate Smart App Control reputation; OV
  certificates build reputation over time.

### Release steps

1. Obtain a code-signing certificate (PFX/P12) or set up Azure Trusted
   Signing and export a PFX.
2. Install a signer on the build machine:
   - Linux/macOS: `osslsigncode` (signs Windows PE files)
   - Windows: `signtool` (Windows SDK)
3. Set the environment variables:

   ```sh
   export NORSA_SIGN_CERT=/path/to/cert.pfx
   export NORSA_SIGN_PASSWORD=your-password
   # optional
   export NORSA_SIGN_TOOL=osslsigncode
   export NORSA_SIGN_TIMESTAMP_URL=http://timestamp.digicert.com
   ```
4. Build all release archives. Signing is automatic and env-gated, so builds
   without a certificate are still produced (unsigned):

   ```sh
   bash scripts/build-all.sh
   ```

   `scripts/build-all.sh` signs `ns.exe` (and the loose `norsa-server.exe`)
   for the `windows-x64` and `windows-arm64` targets before zipping them.
   The script now fails when `osslsigncode verify` fails; for a self-signed test
   certificate, pass `--cafile cert.pem` (or set `SIGN_CAFILE`) so that check passes.
5. The embedded standalone server (`norsa-server.exe` extracted by
   `ns build --binary`) is signed at framework build time when
   `NORSA_SIGN_CERT` is set, so the same command also signs it:

   ```sh
   NORSA_SIGN_CERT=/path/to/cert.pfx NORSA_SIGN_PASSWORD=... zig build -Dtarget=x86_64-windows -Doptimize=ReleaseSmall
   NORSA_SIGN_CERT=/path/to/cert.pfx NORSA_SIGN_PASSWORD=... zig build -Dtarget=aarch64-windows -Doptimize=ReleaseSmall
   ```
6. Verify the signature:

   ```sh
   osslsigncode verify -in zig-out/bin/ns.exe
   # or, on Windows:
   signtool verify /pa zig-out\bin\ns.exe
   ```
7. To sign an already-built file by hand, use the helper:

   ```sh
   SIGN_CERT=/path/to/cert.pfx SIGN_PASSWORD=... scripts/sign-windows.sh path/to/ns.exe
   ```
8. Upload `site/public/dist/ns-windows-x64.zip` (and the other archives) to
   the host, update `site/public/version`, and run the deploy steps.

### Notes

- The certificate password is read from the environment; it is never stored in
  the repository. Keep PFX files out of git (already covered by `.gitignore`).
- `ns upgrade` compares against `site/public/version`; bump the version in
  `build.zig.zon` and `site/public/version` together.
- If Smart App Control still blocks a signed build, the certificate may need
  reputation. EV certificates and Azure Trusted Signing get reputation
  fastest; OV certificates improve over time as more users run the binary.
- Users who cannot obtain a certificate can turn Smart App Control off in
  Windows Security > App & browser control > Smart App Control. Microsoft
  says a PC cannot turn it back on without a reset of Windows, so say that
  before you suggest it.

## Docs for AI agents

The site docs live in `site/src/pages/docs` as `.nsn` pages, which mix HTML and
Tailwind classes. `docs/` holds a plain Markdown copy of the same pages, so an
agent can read the docs without parsing markup:

```sh
python3 scripts/docs-to-text.py
```

Run that after editing a docs page. Start at `docs/README.md`.

## Tests

```sh
zig build test
```
