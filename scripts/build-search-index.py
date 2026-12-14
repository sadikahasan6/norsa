#!/usr/bin/env python3
"""Builds site/public/search-index.json for the site's client-side search.

Reads every page under site/src/pages/ (78 routes: docs, tutorials, the
component showcase and the rest), extracts its title and plain text, and
writes one compact JSON document the header search overlay fetches lazily.
The file is generated output: regenerate it after editing a page, and the
deploy scripts (deploy.sh, site/deploy-vercel.sh) run it before every build
so a stale index never ships. Run from the project root:

    python3 scripts/build-search-index.py
"""

import html
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PAGES = ROOT / "site" / "src" / "pages"
OUT = ROOT / "site" / "public" / "search-index.json"

SECTIONS = {
    "components": "Components",
    "docs": "Docs",
    "tutorials": "Tutorials",
    "playground": "Playground",
}

TEXT_LIMIT = 6000
SNIPPET_LIMIT = 220


def clean_text(fragment: str) -> str:
    text = re.sub(r"<!--.*?-->", " ", fragment, flags=re.S)
    text = re.sub(r"<norsa:script\b.*?</norsa:script>", " ", text, flags=re.S | re.I)
    text = re.sub(r"<norsa:head\b.*?</norsa:head>", " ", text, flags=re.S | re.I)
    # Attribute values carry searchable words too (a component's description
    # lives in an attribute on the showcase page): keep them, after the text.
    attrs = " ".join(re.findall(r'="([^"]{2,})"', text))
    # Strip whole tags. Keep only component/custom tag names as words
    # (<Button> in a demo is a searchable keyword); generic HTML tags
    # (div, p, td…) would just fill every snippet with soup. Attribute
    # values were collected above and appended after the text.
    def keep_name(match):
        name = match.group(1)
        return f" {name} " if name[0].isupper() or ":" in name or "-" in name else " "

    text = re.sub(r"</?([A-Za-z][\w:-]*)[^>]*>", keep_name, text)
    text = re.sub(r"<[^>]*>", " ", text)
    main = re.sub(r"\s+", " ", html.unescape(text)).strip()
    extra = re.sub(r"\s+", " ", html.unescape(attrs)).strip()
    return f"{main} {extra}".strip()


def page_title(source: str, fallback: str) -> str:
    m = re.search(r"<title>(.*?)</title>", source, flags=re.S | re.I)
    if m:
        title = clean_text(m.group(1))
        if title:
            return title
    m = re.search(r"<h1[^>]*>(.*?)</h1>", source, flags=re.S | re.I)
    if m:
        title = clean_text(m.group(1))
        if title:
            return title
    return fallback


def main() -> int:
    entries = []
    for page in sorted(PAGES.rglob("page.nsn")):
        route_parts = page.relative_to(PAGES).parts[:-1]
        url = "/" + "/".join(route_parts) if route_parts else "/"
        section = SECTIONS.get(route_parts[0], "Site") if route_parts else "Home"
        source = page.read_text(encoding="utf-8")
        fallback = (route_parts[-1] if route_parts else "home").replace("-", " ").title()
        text = clean_text(source)
        entries.append(
            {
                "t": page_title(source, fallback),
                "u": url,
                "s": section,
                "d": text[:SNIPPET_LIMIT],
                "x": text[:TEXT_LIMIT],
            }
        )

    entries.sort(key=lambda e: (e["s"], e["t"].lower()))
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(
        json.dumps(entries, ensure_ascii=False, separators=(",", ":")) + "\n",
        encoding="utf-8",
    )
    print(f"wrote {len(entries)} entries to {OUT.relative_to(ROOT)} ({OUT.stat().st_size} B)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
