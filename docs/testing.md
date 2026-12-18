<!-- Generated from site/src/pages/docs/testing/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Testing

`ns test` starts your app on a free port, sends the requests written in `test/*.test` files, checks the answers, and stops the server. No test framework to install and nothing to configure.

## Write a test

```
# test/home.test
# The home page renders.
GET /
  expect 200
  expect body contains "Checkout"

# Signing in redirects to the protected page.
POST /auth?/signin
  body email=tester@localhost&password=secret
  header accept: application/json
  expect 303

# Unknown routes are 404s.
GET /nope
  expect 404
```

A line starting with an HTTP method (`GET`, `POST`, `PUT`, `PATCH`, `DELETE`, `HEAD`) starts a request; indented lines belong to it:

- Directive — Meaning

- expect <status> — The response status, e.g. expect 200 .
- expect body contains <text> — The body contains the text (quotes around it are optional).
- body <payload> — The request body sent with POST/PUT/PATCH.
- header <name>: <value> — Adds a request header.

Lines starting with `#` are comments. A failing check prints the method, the target, what was expected, and a preview of the response.

## Run it

```
ns build          # tests run the built bundle
ns test           # every .test under test/ or tests/
ns test test/auth.test   # just one file or folder
```

The server runs with the project's own `.env` and database, so tests see the same data the app does. Point `DB_DATABASE` at a copy (SQLite) if a run must not touch the real data. The process exits non-zero when any file fails, which is what CI needs.

## What is not covered

These are HTTP-level tests: they check what the server sends, not what happens after the browser runs your page scripts. For the browser half (clicks, bindings, uploads) use a browser runner such as Playwright against `ns dev`.

[← Jobs](/docs/jobs) [Production →](/docs/production)
