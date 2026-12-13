# norsa-components

A shadcn-style component set for Norsa, built entirely with `.nsn` files. The
canonical copy ships in `asset/lib.tar.gz` and is unpacked into
`src/lib/norsa-components/` by `ns init`. The set
follows Norsa's rules strictly:

- Every component is a `.nsn` file under `src/lib/norsa-components/`; the file name is
  the tag name. A component with sub-components keeps its whole family in a
  folder of the same name — `Accordion/Accordion.nsn` next to `AccordionItem.nsn`,
  `AccordionTrigger.nsn` and `AccordionContent.nsn` — so the top level holds one
  file per standalone component and one folder per compound one (55 components,
  163 files). Compound families: Accordion, Alert, AlertDialog, Breadcrumb, Card, Carousel, Collapsible, Command, ContextMenu, Drawer, HoverCard, InputOTP, Menubar, NavigationMenu, Pagination, Popover, RadioGroup, Select, Sheet, Table, Tabs, ToggleGroup, Tooltip.
- Props are declared with Norsa's `type name = default("default")` syntax and
  referenced as `{name}` in markup.
- Styling uses Tailwind utility classes with `dark:` variants, mirroring the
  existing `src/lib/norsa-components/Button.nsn`.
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

55 components in 163 files: 32 single files at the top level and 23 folders
for the compound families.

```
Accordion/           Accordion, AccordionContent, AccordionItem, AccordionTrigger
Alert/               Alert, AlertDescription, AlertTitle
AlertDialog/         AlertDialog, AlertDialogAction, AlertDialogCancel, AlertDialogContent, AlertDialogDescription, AlertDialogFooter, AlertDialogHeader, AlertDialogTitle
Breadcrumb/          Breadcrumb, BreadcrumbItem, BreadcrumbLink, BreadcrumbList, BreadcrumbPage, BreadcrumbSeparator
Card/                Card, CardContent, CardDescription, CardFooter, CardHeader, CardTitle
Carousel/            Carousel, CarouselContent, CarouselItem, CarouselNext, CarouselPrevious
Collapsible/         Collapsible, CollapsibleContent, CollapsibleTrigger
Command/             Command, CommandDialog, CommandEmpty, CommandGroup, CommandInput, CommandItem, CommandList, CommandSeparator, CommandShortcut
ContextMenu/         ContextMenu, ContextMenuCheckboxItem, ContextMenuContent, ContextMenuItem, ContextMenuRadioItem, ContextMenuTrigger
Drawer/              Drawer, DrawerClose, DrawerContent, DrawerDescription, DrawerFooter, DrawerHeader, DrawerTitle, DrawerTrigger
HoverCard/           HoverCard, HoverCardContent, HoverCardTrigger
InputOTP/            InputOTP, InputOTPGroup, InputOTPSeparator, InputOTPSlot
Menubar/             Menubar, MenubarCheckboxItem, MenubarContent, MenubarGroup, MenubarItem, MenubarLabel, MenubarMenu, MenubarRadioGroup, MenubarRadioItem, MenubarSeparator, MenubarShortcut, MenubarSub, MenubarSubContent, MenubarSubTrigger, MenubarTrigger
NavigationMenu/      NavigationMenu, NavigationMenuContent, NavigationMenuIndicator, NavigationMenuItem, NavigationMenuLink, NavigationMenuList, NavigationMenuTrigger
Pagination/          Pagination, PaginationContent, PaginationEllipsis, PaginationItem, PaginationLink, PaginationNext, PaginationPrevious
Popover/             Popover, PopoverContent, PopoverTrigger
RadioGroup/          RadioGroup, RadioGroupItem
Select/              Select, SelectContent, SelectGroup, SelectItem, SelectLabel, SelectSeparator, SelectTrigger, SelectValue
Sheet/               Sheet, SheetClose, SheetContent, SheetDescription, SheetFooter, SheetHeader, SheetTitle, SheetTrigger
Table/               Table, TableBody, TableCaption, TableCell, TableFooter, TableHead, TableHeader, TableRow
Tabs/                TabsContent, TabsList, TabsTrigger
ToggleGroup/         ToggleGroup, ToggleGroupItem
Tooltip/             Tooltip, TooltipContent, TooltipTrigger
```

Single-file components:

AspectRatio, Avatar, Badge, Button, ButtonGroup, Calendar,
Chart, Checkbox, DatePicker, Dialog, DropdownMenu, Empty,
Field, Form, Input, InputGroup, Item, Kbd,
Label, NativeSelect, Progress, Resizable, ScrollArea, Separator,
Sidebar, Skeleton, Slider, Sonner, Spinner, Switch,
Textarea, Toggle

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
- `InputOTP` fills `length` slots by itself when no slot children are given;
  `InputOTPGroup` wraps a group of slots and `InputOTPSeparator` splits slot
  groups, so `<InputOTP length="6">` can be composed as
  group/slot/separator without hand-written inputs.
- `Avatar` shows its fallback text both when `src` is empty and when the image
  fails to load, so a dead URL never leaves a broken-image icon behind.
- `Progress` carries `role="progressbar"` with `aria-valuenow` from `value`.
- Prefer semantic slate/zinc palette classes so components work without extra
  theme tokens.
- To add a component, create `src/lib/norsa-components/Name.nsn` (or
  `src/lib/norsa-components/Name/Name.nsn` when it has sub-components) and it is
  picked up automatically by Norsa's component discovery.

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

## Sonner

`Sonner` is the toast region, pinned to the bottom-right corner, not a single
card. Stack toast markup inside it, or ask for one from a page script:

```nsn
<Sonner>
  <div data-sonner-toast data-duration="0" class="flex w-full items-start gap-1.5 rounded-lg border border-slate-200 bg-white p-4 text-[13px] shadow-lg dark:border-slate-800 dark:bg-slate-900">
    <div class="min-w-0 flex-1">
      <div data-sonner-title class="font-medium leading-5">Saved</div>
      <div data-sonner-description class="leading-5 text-slate-500">All changes are live.</div>
    </div>
    <button type="button" data-sonner-close aria-label="Close">×</button>
  </div>
</Sonner>

<norsa:script>
  fn save() {
    window.norsaToast({ title: "Saved", description: "All changes are live." });
  }
</norsa:script>
```

Every toast needs `data-sonner-toast`, a `data-sonner-close` button and an
optional `data-duration` in milliseconds (`0` keeps it until closed).
`window.norsaToast` clones the component's template card, so the toast styles
live in `Sonner.nsn` alone.

## InputGroup

`InputGroup` owns the border, radius and focus ring; its input is borderless, so
the addon and the field read as one control. Use the props rather than nesting
`Input`, which would draw a second border:

```nsn
<InputGroup prefix="https://" name="domain" placeholder="example.com" />
```

## Inputs

`Input`, `Textarea`, `Select`, `NativeSelect`, `Checkbox` and the boxes
`InputOTP` creates all draw the same focus treatment on click as on keyboard
focus: a `slate-400` border and a 2px `slate-400/40` ring. Keep both the `focus:`
and `focus-visible:` classes when restyling them, because a mouse click on a
choice control does not match `:focus-visible` in every browser.

## Accordion

The header of every item gets a Tabler chevron that rotates as the panel opens,
and the panel height eases between `0` and `auto`, so nothing snaps. `open`
seeds an item that starts expanded:

```nsn
<Accordion>
  <AccordionItem open="true">
    <div class="py-4 text-sm font-medium">Is it accessible?</div>
    <p class="pb-4 text-sm text-slate-600 dark:text-slate-400">Yes.</p>
  </AccordionItem>
</Accordion>
```

## Alert

`variant` takes `default`, `success`, `caution` or `destructive`. The icon is
yours to add and inherits the variant's text colour, so `stroke="currentColor"`
icons stay readable in every variant.

## AlertDialog

A controlled modal that ships closed. `window.norsaAlertDialog(true)` opens it;
Escape, the overlay and any `data-alert-dialog-close` element close it. The
overlay fades and the panel rises from `scale-95`.

## Carousel

Every direct child is one slide. The component turns the track into a
snap-scrolling row and adds the arrows and dots; no extra markup is needed:

```nsn
<Carousel>
  <div class="flex h-36 items-center justify-center bg-slate-100">1</div>
  <div class="flex h-36 items-center justify-center bg-slate-200">2</div>
</Carousel>
```

## ContextMenu

The component draws the right-click surface and places the menu at the pointer.
Children are items; give each one `data-context-menu-item` so choosing it closes
the menu:

```nsn
<ContextMenu>
  <button type="button" data-context-menu-item class="w-full rounded-sm px-2 py-1.5 text-left text-sm hover:bg-slate-100 dark:hover:bg-slate-800">Back</button>
</ContextMenu>
```

## ButtonGroup

Children are fused into one control: inner corners square off, borders overlap,
and the focused child gets `focus:z-10` so its ring is not clipped by the next
button.

## DatePicker

A calendar inside a popover. The trigger shows `value` as a formatted date, the
children are the panel, and choosing a day updates the label, closes the panel
and fires a `datechange` event on the trigger:

```nsn
<DatePicker value="2026-11-27">
  <Calendar year="2026" month="11" selected="27" />
</DatePicker>
```

## Card

One component: `title` and `description` build the header, `footer` adds a
bordered footer, and the children are the body. Cards without a `title` keep
full padding on the body.

```nsn
<Card title="Create project" description="Deploy your new project in one click." footer="You can rename it later.">
  <Input placeholder="Name of your project" />
</Card>
```

`CardHeader`, `CardTitle`, `CardDescription`, `CardFooter` and `CardContent`
still exist for custom layouts, but a card no longer needs them.

## Drawer

A bottom sheet opened by `<DrawerTrigger>`; Escape, the overlay or any
`data-drawer-close` element closes it. The panel slides up from the edge over a
fading overlay.

## Collapsible

The root owns the open state. Mark the control with `data-collapsible-trigger`
and the panel with `data-collapsible-content`; the trigger toggles the panel
with a 200ms height and opacity transition, updates `aria-expanded` and
`data-state`, and an optional `data-collapsible-chevron` rotates while open.
`open="true"` starts expanded.

```nsn
<Collapsible>
  <button type="button" data-collapsible-trigger class="flex w-full items-center justify-between rounded-md border px-4 py-2.5 text-sm font-medium">
    <span>@peduarte starred 3 repositories</span>
    <span data-collapsible-chevron class="inline-flex size-4 shrink-0 items-center justify-center">
      <svg class="size-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M6 9l6 6l6 -6"></path></svg>
    </span>
  </button>
  <div data-collapsible-content class="mt-2 flex flex-col gap-2">
    <div class="rounded-md border px-4 py-2 text-sm">@radix-ui/primitives</div>
  </div>
</Collapsible>
```

## Sidebar

Fills its container height and scrolls on its own, so put it in a flex row with
a fixed height. Children marked `data-sidebar-item` act like links: the one with
`data-sidebar-active` starts current, and a click moves the current item, sets
`aria-current="page"` and swaps its background.

```nsn
<div class="flex h-80 overflow-hidden rounded-xl border">
  <Sidebar>
    <div class="border-b p-4 text-sm font-semibold">Acme Inc</div>
    <nav class="flex flex-1 flex-col gap-1 p-2 text-sm">
      <button type="button" data-sidebar-item data-sidebar-active class="rounded-md px-3 py-2">Dashboard</button>
      <button type="button" data-sidebar-item class="rounded-md px-3 py-2">Settings</button>
    </nav>
  </Sidebar>
</div>
```

## Context menu clicks

A left click anywhere outside the menu panel closes it, including on the
right-click surface itself.

## Menubar and NavigationMenu

Both bars take `[data-menubar-menu]` / `[data-navigation-menu-item]` wrappers,
each holding a trigger and its panel. Hovering a trigger opens that menu and
closes the others; a click toggles; an item click, an outside click or Escape
closes. Style items with `hover:bg-slate-100` — they are ordinary buttons.

## Popover, Tooltip and HoverCard

All three use a trigger/content pair: `[data-*-trigger]` plus
`[data-*-content]`. Popover opens on click, Tooltip and HoverCard on hover or
focus. Each closes on Escape and an outside click, and Tooltip and HoverCard
keep the delay timers separate so a pointer moving into the panel never leaves
it stuck on screen.

## Sheet

A side panel over a fading overlay: `<SheetTrigger>` opens it, and Escape,
an overlay click or any `data-sheet-close` element closes it. Pass
`side="left"` to slide in from the left edge.

## Slider

A custom horizontal slider: one thumb, or two when `value2` is set. Drag a
thumb or click the track, use the arrow keys for `step`, and Home/End for the
ends. The root emits `slide` with the current values.

```nsn
<Slider name="price" min="0" max="1000" step="10" value="200" value2="800" />
```

## ToggleGroup

Items opt in with `data-toggle-group-item`; the default single mode keeps one
pressed and `type="multiple"` toggles each on its own. `data-pressed="true"`
marks the starting selection and the group emits `togglegroup`.

## Accordion

Items are plain markup: a `[data-accordion-item]` with a
`[data-accordion-header]` and a `[data-accordion-panel]`. The header gets the
chevron and toggles the panel with a height transition; the default single type
closes the others, `type="multiple"` keeps them open.

## License




norsa-components is part of Norsa and is distributed under the MIT license. See the
repository's `LICENSE` file.
