# Tabler Icons

The complete [Tabler Icons](https://tabler.io/icons) set, version **3.51.0**,
converted to Norsa components. It ships with every project created by `ns init`:
one `Icon<Name>.nsn` file per icon (6,287 icons) under
`src/lib/tabler-icons v3.51.0/`. The copy in this repository lives under
`example/src/lib/tabler-icons v3.51.0/` and is the source for the bundled
archive.

Every icon is an inline SVG with a `0 0 24 24` viewBox that inherits the text
color through `currentColor` and renders at `1rem` square by default.

## Usage

Point a component tag at the icon file with `nsnsrc`:

```nsn
<IconActivity nsnsrc="src/lib/tabler-icons v3.51.0/IconActivity.nsn" />
<IconBrandGithub nsnsrc="src/lib/tabler-icons v3.51.0/IconBrandGithub.nsn" />
```

Because the SVG uses `currentColor`, color the surrounding text and the icon
follows:

```nsn
<span class="text-slate-500"><IconSearch nsnsrc="src/lib/tabler-icons v3.51.0/IconSearch.nsn" /></span>
```

Filled variants keep the upstream `Filled` suffix (`IconHeartFilled.nsn`), and
most files carry the upstream `tags`, `category`, `version` and `unicode`
metadata in an HTML comment above the SVG.

## License

Tabler Icons is MIT licensed. The original project, license text and icon
updates live at [github.com/tabler/tabler-icons](https://github.com/tabler/tabler-icons).
