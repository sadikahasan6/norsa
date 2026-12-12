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

Connections use TLS by default: `require` encrypts the connection without verifying the server certificate, `verify-full` verifies it against the system CA bundle (or `DB_SSLROOTCERT`), and `disable` is plain TCP, only for a trusted local socket — a local server with `ssl = off` needs it. The password is checked with SCRAM-SHA-256, and parameter values are bound by the protocol, never pasted into the SQL text.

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

## Sample /data page

`ns init db` and `ns init data` write a small todo app at `/data`. The page calls `query(...)` from the browser, so the command that creates it also writes `QUERY_ALLOW_ANONYMOUS=1` into `.env`. An answer the project already gave, in `.env` or in the environment, is left alone; the server then prints a note when the page's queries are refused.

```
# .env
QUERY_ALLOW_ANONYMOUS=1
```

Without that line a production `ns serve` answers the page's queries with `401 sign in required`. Comment the line out to require a signed-in session again: the endpoint runs only statements written in the project's own sources, so it never runs more than the pages already ask for.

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

```
{#if norsa.signedIn}
  <p>Hello, {norsa.user.name}</p>
{/if}
```

## CSRF protection

Norsa protects form actions with a double-submit cookie. The server sets a random token in an HttpOnly-ish cookie and the same value must be echoed back in the request body or an `X-CSRF-Token` header. A cross-site attacker can make the browser send the cookie, but cannot read its value, so they cannot forge the matching field.

- Cookie — csrf_token=abc123 — sent automatically
- Body / header — _csrf=abc123 — must be echoed by client
- Server — cookie == submitted — 403 otherwise

Templates embed a hidden `_csrf` field and fill it client-side before submit (see `fillCsrf` / `handleSignout`). The token is required whenever it is supplied — a plain HTML form that omits it does not silently bypass the check. Capture the cookie and header before reading the request body, since header iteration panics after consumption.

Pair this with the `SameSite=Lax` session cookie and an `Origin` check on mutating requests for defense in depth.
