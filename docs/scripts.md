<!-- Generated from site/src/pages/docs/scripts/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Scripts

`<norsa:script>` holds page state and functions. The runtime keeps the DOM in sync with that state — no virtual DOM, no hydration bundle to download.

Live counter

Clicks: {count}

```
<norsa:script>
  let count = 0;
  fn increment() { count = count + 1; }
</norsa:script>

<span>{count}</span>
<Button onclick={increment}>Increment</Button>
```

## Helpers the runtime provides

- Helper — What it does

- onMount(fn) — Runs once after the page mounts. Great for themes and focus.
- onDestroy(fn) — Runs the teardown for the scope it was registered in: page registrations fire before client-side navigation swaps the body, layout registrations only on unload. Clear timers, sockets, and listeners there.
- urlMatch(pattern):attr — Attribute directive that applies an attribute only while the current URL matches pattern (or the element's own href when omitted). Used for active-link styling.
- goto(url) — Client-side navigation with active-link updates.
- redirect(url) — Full navigation to another document.
- query(sql, params) — Runs SQL against the configured database and returns rows.
- tx(fn) — Runs every query() inside fn in one transaction: all commit together, or all roll back if fn throws. See Database & auth.
- ws(path, onMessage, onStatus?) — Joins the WebSocket room at /_norsa/ws/<room> and returns { send, close } . Everything a client sends is broadcast to the whole room. See WebSockets below.
- flush() — Re-renders bindings now. Event handlers flush on their own; async callbacks (timers, WebSocket messages) call it explicitly after mutating state.
- __norsaData — Rows the server seeded from <norsa:data> blocks, keyed by declaration name in the same { rows } shape as query() . See Database & auth.
- formData() — Reads the current form in an action handler.
- Actions — Registers named handlers for action= forms.

`onMount` and `onDestroy` pair up per scope. A page script's destroy callbacks run when client-side navigation is about to replace the page; a layout script's run only when the document unloads, because layouts persist across navigations while their scripts re-evaluate. Anything a page starts — an interval, a WebSocket, a window listener — should be released in the matching `onDestroy`, or it keeps firing against a page that no longer exists.

## Form actions

```
<norsa:script>
  fn save() {
    const data = formData();
    if (!data.body) {
      return;
    }
    query("INSERT INTO notes (body) VALUES ($1)", [data.body]);
    goto("/notes");
  }

  Actions = { save };
</norsa:script>

<form method="POST" action="?/save">
  <Input name="body" />
  <Button type="submit">Save note</Button>
</form>
```

The form posts to `?/save`; the page that comes back reads the fields with `formData()` and runs `save()`. `query(sql, params)` is synchronous, so the insert completes before the `goto` that follows it. The empty-field guard keeps a render without submitted fields from running the action a second time.

## Validation

```
<norsa:script>
  let errors = {};

  fn save() {
    const data = formData();
    const check = validateFields({ email: data.email, password: data.password }, {
      email: { required: true, email: true },
      password: { required: true, min: 8 }
    });
    if (!check.ok) {
      errors = check.errors;
      flush();
      return;
    }
    query("INSERT INTO users (email, password) VALUES ($1, $2)", [check.values.email, check.values.password]);
  }
</norsa:script>

<p>{errors.email}</p>
```

`validate(value, rules)` checks one value and returns `{ ok, value, errors, message }`; `validateFields(values, schema)` checks a form and returns `{ ok, values, errors }` with the first message per field. Strings are trimmed, numbers are coerced when the rule asks, and empty optional values skip the other rules. Built-in rules: `required, email, url, integer, number, min, max, minValue, maxValue, oneOf, pattern, matches, custom`.

This is the friendly layer, not the security one: keep real invariants in the database (`NOT NULL`, `UNIQUE`, `CHECK`) through migrations, since a browser can skip any script.

## Translations (i18n)

```
<norsa:script>
  setMessages({
    en: { "cart.total": "Total", "items.one": "{count} item", "items.other": "{count} items" },
    bn: { "cart.total": "মোট", "items.one": "{count} টি পণ্য", "items.other": "{count} টি পণ্য" }
  });
  setLocale("bn");

  let items = 2;
</norsa:script>

<p>{t("cart.total")}: {tp("items", items, { count: items })}</p>
```

`t(key, params)` looks a message up in the active locale, falls back to `en`, then to the key itself, and fills `{name}` placeholders from `params`. `tp(key, count)` picks `key.one` or `key.other`. `setLocale` remembers the choice in localStorage and updates `<html lang>`; catalogs come from `setMessages`, so an app can load them from its own files or database.

## Models

```
<norsa:script>
  const Orders = model("orders", {
    find: "SELECT * FROM orders WHERE id = $1",
    byStatus: "SELECT * FROM orders WHERE status = $1",
    create: "INSERT INTO orders (code, total) VALUES ($1, $2)"
  });

  const order = Orders.find(42).first;   // row or null
  Orders.create("AZM-1", 1200);
</norsa:script>
```

`model(name, statements)` groups named, parameterized SQL under one object. Each method calls `query()` and returns `{ rows, first }`. The SQL text is written literally in your sources, so the server's statement allowlist accepts it - a model is organization, not magic.

## WebSockets

`ws(path, onMessage, onStatus?)` connects the page to a room on the same server, at `/_norsa/ws/<room>` — the path after the prefix names the room, so `/_norsa/ws/chat/lobby` and `/_norsa/ws/room/42` are different rooms. Anything a client sends with `socket.send(data)`, every client in the room receives through its `onMessage` callback — the sender included, so a page renders its own messages through the same callback as everyone else's. Objects travel as JSON and arrive parsed; strings go and arrive untouched. The optional status callback hears `"open"`, `"close"` and `"error"`.

```
<norsa:script>
  let messages = [];
  let draft = "";
  let connected = false;
  let socket = null;

  onMount(() => {
    socket = ws("/_norsa/ws/chat/lobby", (msg) => {
      messages = [...messages, msg.text];
      flush();
    }, (status) => {
      connected = status === "open";
      flush();
    });
  });

  fn onDraft(event) { draft = event.target.value; }

  fn send() {
    if (!draft) return;
    socket.send({ text: draft });
    draft = "";
  }
</norsa:script>

<p>{connected ? "Live" : "Connecting…"}</p>
<ul>{#each messages as msg}<li>{msg}</li>{/each}</ul>
<input value={draft} oninput={onDraft} placeholder="Message" />
<Button onclick={send}>Send</Button>
```

Callbacks run outside event handlers, so they call `flush()` after mutating state, exactly as a timer callback would. One socket serves each path per document: calling `ws()` again with the same path replaces the callbacks rather than dialling twice — that is what a layout script re-evaluating after client-side navigation needs, since the newest callback belongs to the live scope. `socket.close()` hangs up for good, leaving the page closes every socket, and a dropped connection reconnects with backoff on its own.

Rooms are a relay: the server forwards frames live and keeps nothing — no history, no database rows, and a message sent while you are away is gone. Messages are single frames of up to about 8 KiB. Only same-origin pages may join (the handshake's Origin is checked and the session cookie rides along, but rooms are not access-controlled: anyone who can reach the server and knows the path is in the room). Typing indicators and presence are conventions on top — send `{ type: "typing" }` and branch on `msg.type` in the callback. WebSockets need a running Norsa server (`ns dev`, `ns serve`, or the standalone binary); on a static host there is no endpoint to upgrade to and the helper simply keeps retrying in the background.

## API routes

`src/api/**` declares JSON endpoints with the same file routing as pages, but no page is involved: a file like `src/api/v1/invoices/page.nsn` answers `/api/v1/invoices` directly. The [API routes](/docs/api) page covers parameters, validation, responses and CSRF; the short version:

```
<norsa:api>
  GET list: SELECT id, number, total FROM invoices ORDER BY id DESC
  POST create: INSERT INTO invoices (number, total) VALUES ($body.number, $body.total) RETURNING id
  DELETE remove: DELETE FROM invoices WHERE id = $slug
</norsa:api>
```

One statement per declaration, bound as protocol parameters — values are never pasted into SQL. Parameters come from the request: `$slug` (the dynamic segment), `$query.name`, `$body.field` (dotted paths into the JSON body), `$user.username`, and `$header.x_api_key` (header names fold `-` to `_`). For webhook receivers, `$verify.hmac` is 1 when the `x-signature` (or `x-hub-signature-256`) header holds the hex HMAC-SHA256 of the raw body under the `NORSA_SIGNING_SECRET` environment variable — guard the statement with it, e.g. `WHERE $verify.hmac = 1`; unset or mismatched signatures are 0. Responses are `{"rows":[...]}` — 200 for reads and updates, 201 for POST, 204 for a DELETE that matched nothing. Errors are JSON too: 400 for a malformed body or parameter, 401 when a `+` folder (like `src/api/+v1/…`) requires a session, 404 for unknown paths, 405 (with an `Allow` header) for undeclared methods. API routes need a running server — static builds skip them like other dynamic routes — and multi-step logic stays in page actions for now.

### Validating request fields

An endpoint can list rules in parentheses after its name. Fields are looked up in the bound parameters (body, query, slug, user, header) and coerced before the SQL runs (`int`, `number`, `bool`), so a bad value is a clean 400 instead of a database error:

```
<norsa:api>
  POST create(number: required, total: int minValue=0, email: email):
    INSERT INTO invoices (number, total) VALUES ($body.number, $body.total)
</norsa:api>
```

Rules: `required, string, int, number, bool, email, min=N, max=N, minValue=N, maxValue=N, oneOf=a|b`. A failing request answers `400 {"error":"invalid request","fields":{"total":"Must be at least 0"}}` and the statement never runs.

Write methods (POST, PUT, PATCH, DELETE) need a same-origin request and the CSRF token. The browser must send the `norsa_csrf` cookie value in the `X-CSRF-Token` header. A write without a matching token answers `403 {"error":"forbidden"}`. GET routes do not need the token.

## Scope stays local

State declared in a page belongs to that page. Component scripts are compiled into the same document under their own scope, so two instances of a component do not share state.

Try the [playground](/playground) to see bindings, loops, and conditions update live without leaving the browser.
