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
- urlMatch(pattern):attr — Attribute directive that applies an attribute only while the current URL matches pattern (or the element's own href when omitted). Used for active-link styling.
- goto(url) — Client-side navigation with active-link updates.
- redirect(url) — Full navigation to another document.
- query(sql, params) — Runs SQL against the configured database and returns rows.
- __norsaData — Rows the server seeded from <norsa:data> blocks, keyed by declaration name in the same { rows } shape as query() . See Database & auth.
- formData() — Reads the current form in an action handler.
- Actions — Registers named handlers for action= forms.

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

## Scope stays local

State declared in a page belongs to that page. Component scripts are compiled into the same document under their own scope, so two instances of a component do not share state.

Try the [playground](/playground) to see bindings, loops, and conditions update live without leaving the browser.
