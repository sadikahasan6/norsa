#!/usr/bin/env python3
"""Write a plain Markdown copy of the site docs, under docs/.

The docs in site/src/pages/docs are `.nsn` pages: HTML with `norsa:` blocks and
Tailwind classes. That is hard to read for people and for coding agents. This
script strips the markup and keeps the parts that carry meaning: headings,
paragraphs, lists, tables, inline code and code blocks.

Run it from anywhere:

    python3 scripts/docs-to-text.py

It rewrites every file in docs/. Edit the .nsn page, then run the script again.
"""

import re
import sys
from pathlib import Path
from html.parser import HTMLParser

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "site/src/pages/docs"
OUT = ROOT / "docs"
# The site is deployed under /norsa on Codeberg Pages. The llm files use these
# absolute links because an AI client fetches them from outside the site.
SITE = ROOT / "site/public"
SITE_URL = "https://sadikahasan6.codeberg.page/norsa"
LLM_DIR = SITE / "llms"
# Reading order for the index: what a new user needs first.
ORDER = [
    "installation.md",
    "index.md",
    "routing.md",
    "templates.md",
    "scripts.md",
    "database.md",
    "cli.md",
    "devtools.md",
    "production.md",
]
# Every routable page in the site, for sitemap.xml.
PAGES_ROOT = ROOT / "site/src/pages"
# Component showcase pages, listed in llms.txt so an agent can find all 55
# without crawling the site. Descriptions come from each page's meta tag.
COMPONENTS_ROOT = PAGES_ROOT / "components"

# Blocks whose content is demo code, page metadata or a live demo, not docs.
SKIP = {"norsa:head", "norsa:script", "badge", "button"}
HEADINGS = {"h1": "# ", "h2": "## ", "h3": "### ", "h4": "#### "}


class Converter(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.parts = []
        self.skip = 0
        self.pre = 0
        self.href = None
        self.link_text = []
        self.cells = None
        self.cell = []
        self.in_cell = False

    def text(self, data):
        if self.skip:
            return
        if self.pre:
            self.parts.append(data)
            return
        self.parts.append(re.sub(r"\s+", " ", data))

    def handle_starttag(self, tag, attrs):
        if tag in SKIP:
            self.skip += 1
            return
        if self.skip:
            return
        attrs = dict(attrs)
        if tag == "br":
            self.parts.append("\n")
        elif tag in HEADINGS:
            self.parts.append("\n\n" + HEADINGS[tag])
        elif tag == "p":
            self.parts.append("\n\n")
        elif tag == "li":
            self.parts.append("\n- ")
        elif tag == "pre":
            self.pre = 1
            self.parts.append("\n\n```\n")
        elif tag == "code" and not self.pre and not self.in_cell:
            self.parts.append("`")
        elif tag == "a":
            self.href = attrs.get("href")
            self.link_text = []
        elif tag == "tr":
            self.cells = []
        elif tag in ("td", "th") and self.cells is not None:
            self.cell = []
            self.in_cell = True
        elif tag in ("div", "section", "article", "table", "thead", "tbody"):
            self.parts.append("\n")

    def handle_endtag(self, tag):
        if tag in SKIP:
            self.skip = max(0, self.skip - 1)
            return
        if self.skip:
            return
        if tag == "pre":
            self.pre = 0
            self.parts.append("\n```\n\n")
        elif tag == "code" and not self.pre and not self.in_cell:
            self.parts.append("`")
        elif tag == "a" and self.href is not None:
            label = "".join(self.link_text).strip()
            href = self.href
            self.href = None
            if not label:
                return
            text = label if (not href or href.startswith("#") or href.startswith("mailto:")) else "[%s](%s)" % (label, href)
            # A link inside a table cell belongs to that cell, or the row would
            # print its link before its label.
            if self.in_cell:
                self.cell.append(text)
            else:
                self.parts.append(text)
        elif tag in ("td", "th") and self.cells is not None:
            self.in_cell = False
            self.cells.append(" ".join(self.cell).strip())
        elif tag == "tr" and self.cells is not None:
            row = [cell for cell in self.cells if cell]
            self.cells = None
            if row:
                self.parts.append("\n- " + " — ".join(row))
        elif tag in ("p", "div", "section", "article", "table", "ul", "ol", "blockquote"):
            self.parts.append("\n")

    def handle_data(self, data):
        if self.skip:
            return
        # A link's label is written once, wrapped, when the `</a>` arrives.
        if self.href is not None and not self.pre:
            self.link_text.append(re.sub(r"\s+", " ", data))
            return
        # A table cell holds its own text: appending it here would print every
        # cell twice, once raw and once in its row line.
        if self.in_cell and not self.pre:
            self.cell.append(re.sub(r"\s+", " ", data))
            return
        self.text(data)


def clean(body):
    """Collapse the whitespace the converter leaves between the blocks."""
    out = []
    fence = False
    for line in body.split("\n"):
        if line.startswith("```"):
            fence = not fence
            out.append(line)
            continue
        if fence:
            out.append(line.rstrip())
            continue
        line = line.strip()
        line = re.sub(r"\s{2,}", " ", line)
        if line == "" and (not out or out[-1] == ""):
            continue
        out.append(line)
    while out and out[-1] == "":
        out.pop()
    return "\n".join(out) + "\n"


def convert(path):
    parser = Converter()
    parser.feed(path.read_text(encoding="utf-8"))
    parser.close()
    body = clean("".join(parser.parts))
    source = path.relative_to(ROOT).as_posix()
    header = (
        "<!-- Generated from %s by scripts/docs-to-text.py. Do not edit by hand. -->\n\n" % source
    )
    return header + body


def describe(body):
    """The first paragraph after the title, with inline markup removed."""
    started = False
    para = []
    for line in body.split("\n"):
        text = line.strip()
        if text.startswith("<!--"):
            continue
        if text == "":
            if started and para:
                break
            continue
        if text.startswith("# ") and not started:
            started = True
            continue
        if not started:
            continue
        para.append(text)
    joined = " ".join(para)
    joined = re.sub(r"`([^`]*)`", r"\1", joined)
    joined = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", joined)
    if len(joined) > 150:
        joined = joined[:147].rsplit(" ", 1)[0] + "..."
    return joined


def site_version():
    """The framework version, from build.zig.zon (the single source the
    binary is built with); falls back to the copied public/version file."""
    zon = (ROOT / "build.zig.zon").read_text(encoding="utf-8")
    match = re.search(r'\.version\s*=\s*"([^"]+)"', zon)
    if match:
        return match.group(1)
    return (SITE / "version").read_text(encoding="utf-8").strip()


def write_llm(written, texts):
    """Write the files an AI client reads: /llms.txt, /llms-full.txt and one
    plain-text copy of every page under /llms/."""
    version = site_version()
    blurb = (
        "Norsa is a web framework for Zig. Pages are `.nsn` files, the build is "
        "one binary, and a project gets optional auth, browser SQL over "
        "SQLite or Postgres, and static or dynamic builds."
    )
    LLM_DIR.mkdir(parents=True, exist_ok=True)
    index = [
        "# Norsa",
        "",
        "> " + blurb,
        "",
        "Version %s. Every page below is also one plain-text file, so a client "
        "can read only what it needs. %s/llms-full.txt has all of them in one "
        "file." % (version, SITE_URL),
        "",
        "## Docs",
        "",
    ]
    for name, title, page in written:
        body = texts[name]
        index.append("- [%s](%s/llms/%s): %s" % (title, SITE_URL, name[:-3] + ".txt", describe(body)))
    index += [
        "",
        "## Components",
        "",
        "All 55 shad-norsa components, each with a live preview, install snippet, usage code, and API reference:",
        "",
    ]
    for page in sorted(COMPONENTS_ROOT.glob("*/page.nsn")):
        source = page.read_text(encoding="utf-8")
        title_match = re.search(r"<title>([^<]+?) —", source)
        desc_match = re.search(r'<meta name="description" content="([^"]+)"', source)
        title = title_match.group(1).strip() if title_match else page.parent.name.title()
        desc = desc_match.group(1).strip() if desc_match else ""
        url = "%s/components/%s/" % (SITE_URL, page.parent.name)
        index.append("- [%s](%s): %s" % (title, url, desc) if desc else "- [%s](%s)" % (title, url))
    index += [
        "",
        "## More",
        "",
        "- [Source code](https://codeberg.org/sadikahasan6/Norsa)",
        "- [Download the CLI](%s/dist/)" % SITE_URL,
        "- [Sitemap](%s/sitemap.xml)" % SITE_URL,
        "- [Norsa docs for agents](%s/llms/index.txt): the same index as a page" % SITE_URL,
    ]
    (SITE / "llms.txt").write_text("\n".join(index) + "\n", encoding="utf-8")

    full = [
        "# Norsa - full documentation",
        "",
        "> " + blurb,
        "",
        "Version %s. Site: %s" % (version, SITE_URL),
        "",
    ]
    for name, title, page in written:
        full += ["", "---", "", texts[name].strip(), ""]
    (SITE / "llms-full.txt").write_text("\n".join(full) + "\n", encoding="utf-8")

    for name, title, page in written:
        plain = texts[name].split("\n", 1)[1].lstrip("\n") if texts[name].startswith("<!--") else texts[name]
        (LLM_DIR / (name[:-3] + ".txt")).write_text(plain, encoding="utf-8")
    return "%d page(s)" % len(written)


def write_sitemap():
    """Write sitemap.xml covering every routable page (docs, components,
    tutorials, playground), so search engines and AI crawlers can enumerate
    the site without guessing URLs."""
    from datetime import datetime, timezone

    entries = []
    for page in sorted(PAGES_ROOT.rglob("page.nsn")):
        rel = page.parent.relative_to(PAGES_ROOT).as_posix()
        path = "/" if rel == "." else "/" + rel + "/"
        if path == "/":
            priority = "1.0"
        elif path.startswith("/docs"):
            priority = "0.8"
        else:
            priority = "0.6"
        modified = datetime.fromtimestamp(page.stat().st_mtime, timezone.utc).strftime("%Y-%m-%d")
        entries.append(
            "  <url><loc>%s%s</loc><lastmod>%s</lastmod><priority>%s</priority></url>"
            % (SITE_URL, path, modified, priority)
        )
    body = ['<?xml version="1.0" encoding="UTF-8"?>', '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">']
    body += entries
    body.append("</urlset>")
    (SITE / "sitemap.xml").write_text("\n".join(body) + "\n", encoding="utf-8")
    return len(entries)


def main():
    pages = sorted(SRC.rglob("page.nsn"))
    if not pages:
        print("no docs pages found under %s" % SRC, file=sys.stderr)
        return 1
    OUT.mkdir(exist_ok=True)
    written = []
    texts = {}
    for page in pages:
        rel = page.parent.relative_to(SRC)
        name = "index.md" if rel == Path(".") else rel.as_posix().replace("/", "-") + ".md"
        text = convert(page)
        (OUT / name).write_text(text, encoding="utf-8")
        texts[name] = text
        title = ""
        for line in text.split("\n"):
            if line.startswith("# "):
                title = line[2:].strip()
                break
        written.append((name, title or rel.as_posix(), page))
    index = [
        "<!-- Generated by scripts/docs-to-text.py. Do not edit by hand. -->",
        "",
        "# Norsa docs for agents",
        "",
        "Plain text copies of the site docs. Edit the `.nsn` page in",
        "`site/src/pages/docs/`, then run `python3 scripts/docs-to-text.py`.",
        "",
    ]
    for name, title, page in written:
        index.append("- [%s](%s) — `%s`" % (title, name, page.relative_to(ROOT).as_posix()))
    index += [
        "",
        "The same docs as files an AI client can fetch: `site/public/llms.txt`",
        "(a short index) and `site/public/llms-full.txt` (every page in one file).",
        "They are regenerated here too.",
        "",
    ]
    (OUT / "README.md").write_text("\n".join(index) + "\n", encoding="utf-8")

    # Sort the llm index by reading order, then by name.
    rank = {name: i for i, name in enumerate(ORDER)}
    ordered = sorted(written, key=lambda row: (rank.get(row[0], len(ORDER)), row[0]))
    count = write_llm(ordered, texts)
    routes = write_sitemap()

    print("wrote %d page(s) to %s" % (len(written), OUT.relative_to(ROOT)))
    print("wrote llms.txt, llms-full.txt and %s to %s" % (count, SITE.relative_to(ROOT)))
    print("wrote sitemap.xml with %d route(s) to %s" % (routes, SITE.relative_to(ROOT)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
