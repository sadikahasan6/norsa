<!-- Generated from site/src/pages/docs/api/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# API routes

A file under `src/api/**` declares JSON endpoints with the same file routing as pages, but no page is involved: `src/api/v1/invoices/page.nsn` answers `/api/v1/invoices` directly.

## Quick start

```
ns init     # also writes src/api/notes/page.nsn over the todos table
```

API routes need a running server (`ns dev`, `ns serve` or the standalone binary); static builds skip them like other dynamic routes.

## Declaring endpoints

```
<norsa:api>
  GET list: SELECT id, number, total FROM invoices ORDER BY id DESC
  POST create(number: required, total: int minValue=0):
    INSERT INTO invoices (number, total) VALUES ($body.number, $body.total) RETURNING id
  DELETE remove: DELETE FROM invoices WHERE id = $query.id
</norsa:api>
```

- One declaration per line: `METHOD name: SQL`, one statement each. Methods: `GET`, `POST`, `PUT`, `PATCH`, `DELETE`.
- `GET` must be a single `SELECT`; other methods may write.
- Values are always bound as protocol parameters, never pasted into the SQL.
- Rules in parentheses after the name validate the bound fields before the SQL runs.

## Parameters

- Token — Value

- $slug — The [slug] dynamic segment of the route.
- $query.name — A query string value ( ?name=… ).
- $body.field — A field of the JSON body; dotted paths reach nested objects.
- $user.username — The signed-in user (empty when signed out).
- $header.x_api_key — A request header; header names fold - to _ .
- $verify.hmac — 1 when x-signature (or x-hub-signature-256 ) holds the hex HMAC-SHA256 of the raw body under NORSA_SIGNING_SECRET , else 0 .

Guard a webhook statement with the signature: `INSERT INTO events (payload) SELECT $body.payload WHERE $verify.hmac = 1`.

## Validation rules

`required`, `string`, `int`, `number`, `bool`, `email`, `min=N`, `max=N`, `minValue=N`, `maxValue=N`, `oneOf=a|b`.

Fields are looked up in the bound parameters (body, query, slug, user, header) and coerced (`int`, `number`, `bool`) before the SQL runs. A failing request answers `400` and the statement never executes:

```
{"error":"invalid request","fields":{"total":"Must be at least 0"}}
```

## Responses and errors

- Status — When

- 200 — Reads and updates: {"rows":[...]} .
- 201 — A POST that ran.
- 204 — A DELETE that matched nothing.
- 400 — Malformed body or parameter, or a failed validation rule.
- 401 — A + folder requires a session.
- 403 — A write without a matching CSRF token, or a cross-site request.
- 404 — No API file answers the path.
- 405 — The path exists but the method is not declared; the Allow header lists the ones that are.

## Writes need the CSRF pair

`POST`, `PUT`, `PATCH` and `DELETE` require a same-origin request with the `norsa_csrf` cookie echoed in the `X-CSRF-Token` header. Browser pages get both for free; from a terminal, copy the cookie:

```
curl -s -X POST -b 'norsa_csrf=TOKEN' -H 'X-CSRF-Token: TOKEN' \
     -H 'Content-Type: application/json' \
     -d '{"title": "from curl"}' http://127.0.0.1:8080/api/notes
```

## Versioning and protection

Folders are just URL segments: `src/api/v1/notes/page.nsn` is `/api/v1/notes`, and `src/api/v2/notes/page.nsn` can evolve separately. A `+` folder requires a session: `src/api/+v2/notes/page.nsn` answers `401` to anonymous callers.

## Notes
- Comments are not parsed inside the block: every non-empty line in it must be a declaration.
- The parser scans for the literal opening tag, so do not write `<norsa:api>` anywhere else in the file (a comment mentioning it shadows the real block).
- Multi-step logic stays in page actions; an API declaration is one statement.
