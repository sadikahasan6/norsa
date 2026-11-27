# shadcn-norsa

A shadcn-style component set for Norsa, built entirely with `.nsn` files so it
follows Norsa's rules strictly:

- Every component is a single `.nsn` file under `src/lib/shadcn-norsa/`.
- Props are declared with Norsa's `type name = default("default")` syntax and
  referenced as `{name}` in markup.
- Styling uses Tailwind utility classes with `dark:` variants, mirroring the
  existing `src/components/Button.nsn`.
- Children are passed through `<slot />`.
- No client-side JavaScript: components are server-rendered and use Norsa
  directives (`{#if}`, `{#each}`, `urlMatch()`) for state.

## Usage

Import a component by its file name (Norsa discovers any `.nsn` under `src/`):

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
TabsContent, Textarea, Toggle, ToggleGroup, Tooltip.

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
- Plain root attributes are declared with `let x = default` and written as
  `x="{x}"`: the usage site (`name="title"`) replaces the root attribute, and
  absent usage falls back to the default. Attributes that are not declared
  anywhere (`for`, `required`, `:checked`) pass through to the root element
  as-is.
- `<textarea>` is a raw element: its attributes are copied verbatim, so it
  uses static attribute values plus usage-site passthrough instead of bindings.
- Prefer semantic slate/zinc palette classes so components work without extra
  theme tokens.
- To add a component, create `src/lib/shadcn-norsa/Name.nsn` and it is picked
  up automatically by Norsa's component discovery.
