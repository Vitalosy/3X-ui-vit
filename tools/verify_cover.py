#!/usr/bin/env python3
"""3X-ui-vit — Static cover site validator (zero external dependencies).

Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)
"""

from __future__ import annotations

import re
import sys
import xml.etree.ElementTree as ET
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import urlsplit


class SitePageParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.lang = ""
        self.in_title = False
        self.title_parts: list[str] = []
        self.description = ""
        self.h1_count = 0
        self.refs: list[tuple[str, str]] = []
        self.ids: list[str] = []
        self.inline_events: list[str] = []
        self.hidden_depth = 0
        self.words: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        d = {k: (v or "") for k, v in attrs}
        if tag in ("head", "style", "script"):
            self.hidden_depth += 1
        if tag == "html":
            self.lang = d.get("lang", "")
        if tag == "title":
            self.in_title = True
        if tag == "meta" and d.get("name") == "description":
            self.description = d.get("content", "")
        if tag == "h1":
            self.h1_count += 1
        if d.get("id"):
            self.ids.append(d["id"])
        for attr in ("href", "src"):
            if d.get(attr):
                self.refs.append((attr, d[attr]))
        for k in d:
            if k.lower().startswith("on"):
                self.inline_events.append(f"{tag}.{k}")

    def handle_endtag(self, tag: str) -> None:
        if tag == "title":
            self.in_title = False
        if tag in ("head", "style", "script"):
            self.hidden_depth = max(0, self.hidden_depth - 1)

    def handle_data(self, data: str) -> None:
        if self.in_title:
            self.title_parts.append(data)
        if not self.hidden_depth:
            self.words.extend(re.findall(r"\b[A-Za-z0-9]+(?:[-'][A-Za-z0-9]+)*\b", data))


def verify_site(root: Path) -> list[str]:
    errors: list[str] = []
    for req in ("index.html", "404.html", "static/style.css", "static/hero.svg", "favicon.svg", "robots.txt"):
        if not (root / req).is_file():
            errors.append(f"{root.name}: missing required file {req}")

    titles: set[str] = set()
    descriptions: set[str] = set()

    for page in sorted(root.rglob("*.html")):
        rel = page.relative_to(root).as_posix()
        parser = SitePageParser()
        parser.feed(page.read_text(encoding="utf-8"))
        parser.close()

        title = "".join(parser.title_parts).strip()
        if not parser.lang:
            errors.append(f"{root.name}/{rel}: missing <html lang>")
        if not title:
            errors.append(f"{root.name}/{rel}: missing <title>")
        elif title in titles:
            errors.append(f"{root.name}/{rel}: duplicate <title>: {title}")
        else:
            titles.add(title)

        if not parser.description:
            errors.append(f"{root.name}/{rel}: missing meta description")
        elif parser.description in descriptions:
            errors.append(f"{root.name}/{rel}: duplicate meta description")
        else:
            descriptions.add(parser.description)

        if parser.h1_count != 1:
            errors.append(f"{root.name}/{rel}: expected 1 <h1>, got {parser.h1_count}")
        if parser.inline_events:
            errors.append(f"{root.name}/{rel}: inline handlers not allowed: {parser.inline_events}")
        if len(parser.ids) != len(set(parser.ids)):
            errors.append(f"{root.name}/{rel}: duplicate DOM ids")
        if rel != "404.html" and len(parser.words) < 150:
            errors.append(f"{root.name}/{rel}: too few visible words ({len(parser.words)} < 150)")

        for attr, ref in parser.refs:
            parts = urlsplit(ref)
            if parts.scheme or parts.netloc:
                errors.append(f"{root.name}/{rel}: external {attr} URL forbidden: {ref}")
                continue
            target_path = parts.path
            if not target_path:
                continue
            dest = (root / target_path.lstrip("/")) if target_path.startswith("/") else (page.parent / target_path)
            if dest.is_dir():
                dest = dest / "index.html"
            if not dest.is_file():
                errors.append(f"{root.name}/{rel}: broken local link {ref}")

    for css in root.rglob("*.css"):
        text = css.read_text(encoding="utf-8")
        if re.search(r"@import\b|url\s*\(\s*['\"]?\s*(?:https?:|//)", text, re.I):
            errors.append(f"{root.name}/{css.relative_to(root).as_posix()}: external CSS resource forbidden")

    for svg in root.rglob("*.svg"):
        try:
            ET.parse(svg)
        except ET.ParseError as exc:
            errors.append(f"{root.name}/{svg.relative_to(root).as_posix()}: invalid SVG XML: {exc}")

    return errors


def main(argv: list[str]) -> int:
    if not argv:
        print("Usage: verify_cover.py <site_dir> [<site_dir> ...]", file=sys.stderr)
        return 2
    all_errors: list[str] = []
    for item in argv:
        site_dir = Path(item)
        errs = verify_site(site_dir)
        status = "PASS" if not errs else "FAIL"
        print(f"cover-check {site_dir.name}: {status}")
        all_errors.extend(errs)
    if all_errors:
        for e in all_errors:
            print("  ERROR:", e, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
