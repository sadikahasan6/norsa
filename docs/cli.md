<!-- Generated from site/src/pages/docs/cli/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# CLI reference

One binary scaffolds, runs, builds, and ships a Norsa app. Every command works from the project root and reads the `.nsn` config when present.

## Commands

- Command — Description

- ns create — Create a project in a new folder named after the app: ns create my-app . Refuses a folder that exists and is not empty.
- ns init — Scaffold a new app in the current directory with pages, layouts, public/ , and the norsa-components. On a terminal it asks for the app name (written as APP_NAME in .env ).
- ns init db — Configure PostgreSQL or SQLite in .env .
- ns init data — Write the sample todo page at /data , and allow its browser queries in .env .
- ns init auth — Add session auth with login, register, and logout routes.
- ns init api — Write the JSON API example at /api/notes with <norsa:api> .
- ns dev — Start the development server with hot reload and the [development toolbar](/docs/devtools) . Defaults to 127.0.0.1:8080 .
- ns build — Build the production bundle into dist/ .
- ns build --binary — Emit a standalone server binary that runs without Zig installed.
- ns build --static — Write a self-contained static site to dist-static/ for any static host.
- ns build --vercel — Write dist-vercel/ : the bundle, a linux-musl x86_64 server, and the Vercel files.
- ns serve — Serve dist/ without rebuilding it.
- ns serve --static — Serve dist-static/ as a static site, without dynamic rendering.
- ns db:studio — Open a local browser for the project database.
- ns db:migrate — Apply pending migrations from migrations/ (also applied automatically at ns dev / ns serve startup).
- ns version — Print the installed CLI version.

## Common workflows

### Scaffold and run

```
ns create my-app
cd my-app
ns dev
```

### Build a standalone server

```
ns build --binary
./my-app --port 8080   # named after APP_NAME (norsa-server when unset)
```

### Build a static site

On a terminal the build asks for the base path the site will be served from, because hosts such as GitHub Pages put a repository under `/repo-name`. Answer with that path, or pass it as `--base`; press enter for `/` when the site lives at the domain root.

```
ns build --static --base /norsa
ns serve --static
```

Every root-absolute link, script, form action and stylesheet `url()` is restated under the base, and the answer is kept in `dist-static/.norsa-base`. `ns serve --static` reads it, so the preview answers at the same `/norsa/…` urls the host will.

### Build for Vercel

```
ns build --vercel
cd dist-vercel
vercel --cwd .
```

`dist-vercel/` holds the bundle, a linux-musl x86_64 server, and the Vercel files. The project's `.env` is copied in when it exists; otherwise set the variables in Vercel. The server reads `.env` from the bundle root.

### Add a database

```
ns init db
ns db:studio
```

`ns init db` also writes the sample `/data` todo page and, unless `.env` already answers it, sets `QUERY_ALLOW_ANONYMOUS=1` there, so the page's browser queries work under `ns serve` too.

## Flags

- Flag — Commands — Description

- --port <port> — dev, serve — Port to listen on. Defaults to 8080 .
- --host <host> — dev, serve — Host to bind. Defaults to 127.0.0.1 .
- --binary — build — Emit a standalone executable instead of only the bundle.
- --static — build, serve — Build to, or serve from, dist-static/ .
- --base <path> — build, serve — Sub-path the site is served from, like /norsa . Asked for when building --static on a terminal; a static build remembers it for ns serve .
- --help — all — Print usage for the CLI or a subcommand.

## Project config

Optional project settings live in a `.nsn` file at the project root. The supported keys are `port`, `host`, `database`, `auth`, and `publicDir`. Command-line flags win over the config file.

[← Installation](/docs/installation) [Deploy to production →](/docs/production)
