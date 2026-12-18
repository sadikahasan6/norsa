<!-- Generated from site/src/pages/docs/database/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Database & auth

Norsa ships with SQLite and PostgreSQL support, one query API, a browser studio, and cookie sessions. A project can stay database-free until it needs one. Supported database engines: PostgreSQL (the default) and SQLite.

## Configure SQLite

```
ns init db
ns init db --database db/myapp.db
ns init db --force
```

`DB_DATABASE` is a file path, so the file can live anywhere, for example `data/myapp.db`. `ns init db` writes `db/app.db` when you give no path. A `DB_DATABASE` ending in `.db`, `.sqlite`, or `.sqlite3` selects SQLite even without `DB_ENGINE`.

```
# .env
DB_ENGINE=sqlite
DB_DATABASE=db/app.db
```

Writes commit crash-safely through the rollback journal, rewriting only the pages that changed, and the automatic backup copies (`DB_BACKUPS`) are taken at most once every 30 seconds. The engine still re-encodes the whole database in memory per commit, so write cost grows with database size — fine for small projects; choose PostgreSQL for write-heavy or large ones.

## Configure PostgreSQL

PostgreSQL is the default engine when `DB_ENGINE` is unset.

```
# .env
DB_ENGINE=postgres
DB_HOST=127.0.0.1
DB_PORT=5432
DB_DATABASE=myapp
DB_USERNAME=postgres
DB_PASSWORD=secret
DB_SSLMODE=require
```

Connections use TLS by default: `require` encrypts the connection without verifying the server certificate, `verify-full` verifies it against the system CA bundle (or `DB_SSLROOTCERT`), and `disable` is plain TCP, only for a trusted local socket — a local server with `ssl = off` needs it. The password is checked with SCRAM-SHA-256, and parameter values are bound by the protocol, never pasted into the SQL text. Open connections are pooled and reused (`DB_POOL`, default 8, range 1–64), so queries do not pay a fresh handshake each time, and repeat statements reuse a prepared statement cached on their connection.

## Query from a page

```
<norsa:script>
  const posts = query("SELECT id, title FROM posts ORDER BY id DESC LIMIT 10").rows;
</norsa:script>

<ul>
  {#each posts as post}
    <li>{post.title}</li>
  {/each}
</ul>
```

`query(sql, params)` is synchronous and returns `{ rows }`, so the page script reads the rows before the first render; no `await` is needed. The same call works with PostgreSQL. PostgreSQL statements use `$1` placeholders; SQLite accepts both `$1` and `?`.

## Server data with <norsa:data>

`query(sql, params)` runs in the browser and talks to `/_norsa/query`. A `<norsa:data>` block instead names read queries the server runs itself while the page renders, and seeds the rows into the document as `__norsaData` — in the same `{ rows }` shape `query()` returns:

```
<norsa:data>
  posts: SELECT id, title FROM posts WHERE active = 1 ORDER BY id
  post: SELECT id, title FROM posts WHERE slug = $slug
</norsa:data>

<norsa:script>
  const posts = __norsaData.posts.rows;
</norsa:script>

<ul>
  {#each posts as post}
    <li>{post.title}</li>
  {/each}
</ul>
```

Rules. One declaration per line, `name: SQL`, and `SELECT` only — one statement, never a write. Writes stay with form actions and `query()`.

Parameters are named tokens bound by the server as protocol parameters, never pasted into the SQL: `$slug` is the dynamic route segment (empty on static routes) and `$user.username` is the signed-in user (empty when signed out).

Where the rows come from. The seed rides with the document: rendered per request by `ns dev`, `ns serve` and the standalone server, and baked in by `ns build` — so a static host serves the rows too, with no `/_norsa/query` round trip. Bindings still fill from page state as usual; the seed is simply there before the page script runs.

Merging and failures. Declarations are collected layout-first with the page last, so a page re-declaring a layout's name wins. A project with no `DB_*` settings seeds empty rows, matching `query()` on a static host. With a database configured, a broken declaration fails the render instead of seeding silently wrong data — fix the SQL and the page is honest again.

## Sample /data page

`ns init db` and `ns init data` write a small todo app at `/data`. Its reads come from a `<norsa:data>` block seeded by the server, and the commands create its `todos` table when the configured database answers. Its form actions write through the browser's `query(...)`, so the command that creates the page also writes `QUERY_ALLOW_ANONYMOUS=1` into `.env`. An answer the project already gave, in `.env` or in the environment, is left alone; the server then prints a note when the page's queries are refused.

```
# .env
QUERY_ALLOW_ANONYMOUS=1
```

Without that line a production `ns serve` answers the page's queries with `401 sign in required`. Comment the line out to require a signed-in session again: the endpoint runs only statements written in the project's own sources, so it never runs more than the pages already ask for.

## Transactions

A single statement is atomic on its own. To group several statements so they all commit or none do, wrap them in `tx()`:

```
<norsa:script>
  fn placeOrder() {
    tx(() => {
      query("INSERT INTO orders (customer_id, total) VALUES ($1, $2) RETURNING id", [customer.id, total]);
      query("UPDATE stock SET on_hand = on_hand - $1 WHERE sku = $2", [qty, sku]);
    });
  }
</norsa:script>
```

Inside the callback every `query()` runs on one pinned server session (one pooled connection on PostgreSQL, the engine transaction on SQLite). If the callback throws — a failed query throws — the whole group rolls back and the error propagates; otherwise it commits when the callback returns. A nested `tx()` simply joins the outer transaction. A session left idle for two minutes (its page vanished mid-transaction) is rolled back and its connection returned.

## Migrations

Schema changes live as SQL files in a `migrations/` folder at the project root (`ns init db` creates it with a README). Name them in apply order — `0001_create_invoices.sql`, `0002_add_totals.sql` — and `ns dev` / `ns serve` apply the pending ones at startup, each file in its own transaction. `ns db:migrate` applies them by hand and prints what ran.

Applied files are recorded in a `norsa_migrations` table with a checksum of their contents. Editing a file after it applied fails startup with a checksum mismatch instead of silently drifting from the deployed schema — add a new migration instead. The auth tables (`norsa_users`, `norsa_sessions`) stay framework-managed and are not migrations. A project with no `migrations/` folder is unaffected.

## Studio

`ns db:studio` opens a local browser UI for tables, rows, and ad-hoc SQL. If no database is configured, it shows setup instructions instead of opening a default connection.

## Authentication

```
ns init db
ns init auth
```

This creates `/auth` and a protected demo route, then adds the auth tables. Passwords are hashed with Argon2id; sessions are HttpOnly, SameSite=Lax, and Secure on HTTPS.

- POST — /_norsa/auth/signup — session + redirect
- POST — /_norsa/auth/signin — session + redirect
- POST — /_norsa/auth/signout — redirect
- GET — /_norsa/auth/me — session JSON

Send `Accept: application/json` with a sign-in or sign-up POST and the endpoint answers JSON instead of redirecting: `401 {"ok":false,"error":"Wrong username or password"}` on bad credentials, `200 {"ok":true,"redirect":"/protected"}` (with the session cookie set) on success — so a form can show the error inline, with no reload. The demo auth page that `ns init auth` writes already submits this way.

```
{#if norsa.signedIn}
  <p>Hello, {norsa.user.name}</p>
{/if}
```

## Password reset

With mail configured, the auth module can mail a reset link. Two extra endpoints join the table above:

- POST — /_norsa/auth/forgot — username → mails a reset link
- POST — /_norsa/auth/reset — token + password → new password

The answer to `forgot` is always the same, so it never reveals whether an account exists. Only a SHA-256 hash of the one-hour token is stored (`norsa_resets`), and it is deleted as soon as the password changes. The link points at `/auth?mode=reset&token=…`; set `SITE_URL` in `.env` so the link uses your public address instead of the request's Host.

## Email verification

New accounts start unverified (`norsa_users.verified = 0`) and a confirmation link is mailed at sign-up when mail is configured. Accounts from before the column existed stay verified. The signed-in user carries the flag as `norsa.user.verified` and in `/_norsa/auth/me`, so a page can decide what to gate:

```
{#if !norsa.user.verified}
  <p>Please confirm your email address.</p>
{/if}
```

The link is `GET /_norsa/auth/verify?token=…` (valid for an hour, single use, stored as a SHA-256 hash in `norsa_verifications`). Resend it with `POST /_norsa/auth/verify-email` (`username` field) - it always answers the same way, so it never reveals whether an account exists. Set `SITE_URL` so links use your public address.

## CSRF protection

Norsa protects form actions with a double-submit cookie. The server sets a random token in an HttpOnly-ish cookie and the same value must be echoed back in the request body or an `X-CSRF-Token` header. A cross-site attacker can make the browser send the cookie, but cannot read its value, so they cannot forge the matching field.

- Cookie — csrf_token=abc123 — sent automatically
- Body / header — _csrf=abc123 — must be echoed by client
- Server — cookie == submitted — 403 otherwise

Templates embed a hidden `_csrf` field and fill it client-side before submit (see `fillCsrf` / `handleSignout`). The token is required whenever it is supplied — a plain HTML form that omits it does not silently bypass the check. Capture the cookie and header before reading the request body, since header iteration panics after consumption.

Pair this with the `SameSite=Lax` session cookie and an `Origin` check on mutating requests for defense in depth.
