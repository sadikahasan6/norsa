<!-- Generated from site/src/pages/docs/templates/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Templates & components

A Norsa page is ordinary HTML plus a small set of bindings. Components are single `.nsn` files discovered by tag name, with no imports required.

## Bindings

Put an expression in braces to bind text, attributes, events, title, or conditional attributes. Bindings are evaluated in the browser against page state from `<norsa:script>`.

`urlMatch(pattern):attr` is a special attribute directive: it applies `attr` only while the current URL matches `pattern` (or the element's own `href` when `pattern` is omitted). Handy for highlighting the active link, as in `urlMatch('/docs'):class={navActive}`.

```
<h1>{title}</h1>
<input value={draft} />
<button onclick={save}>Save</button>
<a urlMatch('/docs'):class={navActive} href="/docs">Docs</a>
```

`bind:value`, `bind:checked`, `bind:group`, `bind:files`, `bind:open` and `bind:this` are two-way shortcuts: `bind:value={draft}` is exactly `value={draft}` plus an `input` listener that writes the field back. The target must be a plain variable; a handler written on the same element still runs after the binding's listener. Number inputs bind numbers, checkbox groups an array, and `bind:this` the DOM element itself.

```
<input bind:value={draft} />
<input type="number" bind:value={qty} />
<input type="checkbox" bind:checked={done} />
<details bind:open={expanded}>...</details>
```

## Control flow

```
{#if signedIn}
  <p>Welcome back, {user.name}</p>
{:else}
  <Button href="/auth">Sign in</Button>
{/if}

<ul>
  {#each items as item}
    <li>{item.label}</li>
  {/each}
</ul>
```

Static conditions are folded while the page builds. Dynamic ones ship as lightweight markers that update in place when state changes.

## Using norsa-components

`ns init` unpacks 57 components into `src/lib/norsa-components/`. Use the file name as the tag; children pass through `<slot />`. Single-file components sit at the top level; a component with sub-components keeps its whole family in a folder of the same name (`Card/Card.nsn` plus `Card/CardHeader.nsn` and friends).

```
<Card title="Deploy faster" description="One binary, zero runtime.">
  <Badge variant="secondary">New</Badge>
  <Button href="/docs/production">Read more</Button>
</Card>
```

## Icons

The complete Tabler Icons set is unpacked too. Point `nsnsrc` at the icon file and pass a size if needed.

```
<IconBolt nsnsrc="src/lib/tabler-icons v3.51.0/IconBolt.nsn" />
```

Rendered inline, no network request.

## Dark mode

`dark:` utilities compile to a descendant selector. Add `class="dark"` to a root element to switch themes; the starter layout does this from a localStorage setting with a system fallback.

Full component notes ship inside your project at `src/lib/norsa-components/README.md`. See the [visual gallery](/components) for live examples.
