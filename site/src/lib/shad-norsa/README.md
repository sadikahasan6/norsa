# shad-norsa

A shadcn-style component set for Norsa, built entirely with `.nsn` files. The
canonical copy ships in `asset/lib.tar.gz` and is unpacked into
`src/lib/shad-norsa/` by `ns init`. The set
follows Norsa's rules strictly:

- Every component is a single `.nsn` file under `src/lib/shad-norsa/`.
- Props are declared with Norsa's `type name = default("default")` syntax and
  referenced as `{name}` in markup.
- Styling uses Tailwind utility classes with `dark:` variants, mirroring the
  existing `src/lib/shad-norsa/Button.nsn`.
- Children are passed through `<slot />`.
- Presentational components are server-rendered and use Norsa directives
  (`{#if}`, `{#each}`, `urlMatch()`); interactive components enhance their
  markup in `onMount` (Calendar, Switch, Resizable, Toggle, AccordionItem,
  TabsList, InputOTP and Command).

## Usage

Use a component by its file name (Norsa discovers any `.nsn` under `src/`):

```nsn
<Card>
  <CardHeader>
    <CardTitle>Hello</CardTitle>
    <CardDescription>A short description.</CardDescription>
  </CardHeader>
  <CardContent>
    <Input type="text" placeholder="Type here" />
  </CardContent>
  <CardFooter>
    <Button variant="default">Save</Button>
    <Button variant="ghost">Cancel</Button>
  </CardFooter>
</Card>
```

## Components

Accordion, AccordionItem, AlertDialog, Alert, AlertTitle, AlertDescription,
AspectRatio, Avatar, Badge, Breadcrumb, Button, ButtonGroup, Calendar, Card,
CardHeader, CardTitle, CardDescription, CardContent, CardFooter, Carousel,
Chart, Checkbox, Collapsible, Command, ContextMenu, Dialog, Drawer,
DropdownMenu, Empty, Field, Form, HoverCard, Input, InputGroup, InputOTP,
Item, Kbd, Label, Menubar, NativeSelect, NavigationMenu, Pagination, Popover,
Progress, RadioGroup, Resizable, ScrollArea, Select, Separator, Sheet, Sidebar,
Skeleton, Slider, Spinner, Sonner, Switch, Table, TabsList, TabsTrigger,
TabsContent, Textarea, Toggle, ToggleGroup, Tooltip

## Conventions

- Variant keys live in a `variants` object; the active one is selected with
  `type variant = variants.default("default")`.
- Two-state style props (`pressed`, `active`, `checked`) use the same map form
  with `true`/`false` keys:
  `type pressed = pressedStyles.default("false")`.
- Props that drive markup are collected with a content-position `{#if name}`
  (e.g. `{#if open}`, `{#if value}`); a usage like `<Dialog open={flag}>` then
  reaches every `{name}` binding. `{#if}` cannot appear inside an attribute —
  use a ternary there (`class="{pressed ? 'x' : ''}"`).
- Values that are not a variant key are declared the same way with a literal
  default: `type year = default("2026")`, then used as `{year}`. The usage site
  (`year="2025"`) replaces the default; absent usage keeps it, and a prop is
  also a plain local, so functions and `onMount` can read `year` by name.
  Attributes that are not declared anywhere (`for`, `required`, `:checked`)
  pass through to the root element as-is.
- `<textarea>` is a raw element: its attributes are copied verbatim, so it
  uses static attribute values plus usage-site passthrough instead of bindings.
- Prefer semantic slate/zinc palette classes so components work without extra
  theme tokens.
- To add a component, create `src/lib/shad-norsa/Name.nsn` and it is picked
  up automatically by Norsa's component discovery.

## Dark mode

`dark:` utilities are emitted as descendant selectors (`.dark .dark\:bg-slate-950`),
the same opt-in strategy shadcn uses. Put the class on the root element:

```html
<html class="dark">
```

Nothing follows the operating system automatically, so a page can offer a theme
toggle by adding or removing `dark` on `<html>`.

## Prop values

A component only receives a prop when it declares one with `type`, so a plain
`let name = "..."` is never filled in from an attribute. Pass strings, not
boolean expressions: `<Switch checked="true" />` starts switched on, while
`checked={true}` arrives as an empty attribute.

`Switch` takes one `checked` prop (`"true"`/`"false"`). It seeds its local
state from that prop once mounted and toggles on click, keeping
`aria-checked` and the track/thumb styles in sync.

## Overlays

`Tooltip`, `Popover`, `HoverCard`, `DropdownMenu`, `ContextMenu` and `Dialog`
wrap their content in `{#if open}` and declare `type open = default("false")`,
so a closed overlay is left out of the page entirely:

```nsn
<Tooltip open="true">Saved</Tooltip>
```

Because `open` has a literal default, the `{#if}` folds while the page is built:
no `open`, or `open="false"`, ships no markup at all. Only a computed value
(`open={isOpen}`) keeps the branch in the HTML, and every `{#if}` branch now
ships with `display:none` until the runtime picks the active one, so closed
content is never visible mid-load.

## Calendar

`Calendar` draws a real six-week month grid with a weekday header, outside-month
days muted, today ringed and the selected day filled:

```nsn
<Calendar year="2026" month="11" selected="27" />
```

`year`, `month` and `selected` are declared props, so passing them changes the
caption, the first day of the grid and the filled day. All three default to
November 2026 with the 27th selected.

## License

shad-norsa is part of Norsa and is distributed under the MIT license. See the
repository's `LICENSE` file.
