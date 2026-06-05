#!/usr/bin/env python3
"""Find UI elements on the page.

Three modes:

  --find LABEL        Fuzzy-match a label / text snippet and return the
                      best element with its center coordinates.
  --type TYPE         Return all elements of a given kind
                      (button, link, input, textarea, [role=...], ...).
  --scan              Return every interactive element on the page with
                      its label, role, and bounding box.
  --selector SEL      Return the bounding box of a specific CSS selector.

The agent reads the output and then calls `tool click --x ... --y ...` (or
`--locator SEL`) on the chosen element.
"""

from __future__ import annotations

import argparse
import json
import sys

from _cdp import (
    connect,
    err,
    ok,
    page_url,
    print_result,
)

# JS that walks the DOM and returns interactive elements with their boxes.
SCAN_JS = r"""
() => {
  const SEL = 'a, button, input, textarea, select, [role="button"], '
           + '[role="link"], [role="menuitem"], [role="tab"], '
           + '[role="checkbox"], [role="radio"], [role="textbox"], '
           + '[contenteditable="true"], [tabindex]:not([tabindex="-1"])';
  const els = Array.from(document.querySelectorAll(SEL));
  const out = [];
  for (const el of els) {
    const r = el.getBoundingClientRect();
    if (r.width === 0 || r.height === 0) continue;
    // Skip elements not in the viewport (saves noise).
    if (r.bottom < 0 || r.top > window.innerHeight) continue;
    if (r.right < 0 || r.left > window.innerWidth) continue;

    const label =
      (el.getAttribute('aria-label') ||
       el.getAttribute('title') ||
       el.getAttribute('placeholder') ||
       el.textContent ||
       el.value || '').trim().replace(/\s+/g, ' ').slice(0, 120);

    const role = el.getAttribute('role') || el.tagName.toLowerCase();
    out.push({
      label,
      role,
      tag: el.tagName.toLowerCase(),
      type: el.getAttribute('type') || null,
      x: Math.round(r.left),
      y: Math.round(r.top),
      width: Math.round(r.width),
      height: Math.round(r.height),
      center: [Math.round(r.left + r.width / 2),
               Math.round(r.top + r.height / 2)],
      selector: (() => {
        if (el.id) return '#' + CSS.escape(el.id);
        if (el.getAttribute('data-tid')) return '[data-tid="' + el.getAttribute('data-tid') + '"]';
        if (el.getAttribute('data-testid')) return '[data-testid="' + el.getAttribute('data-testid') + '"]';
        return null;
      })(),
    });
  }
  return out;
}
"""


def main() -> None:
    p = argparse.ArgumentParser(description="Map page elements to coordinates")
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--scan", action="store_true", help="Return every interactive element")
    g.add_argument("--find", metavar="LABEL", help="Fuzzy-match an element by label")
    g.add_argument("--type", metavar="KIND", help="Return elements of one kind (button|link|input|...)")
    g.add_argument("--selector", metavar="SEL", help="Return bounding box of one CSS selector")
    p.add_argument("--threshold", type=int, default=60,
                   help="Fuzzy match threshold 0..100 (default 60)")
    p.add_argument("--first", action="store_true", help="Return only the first match")
    p.add_argument("--limit", type=int, default=50, help="Cap the number of returned elements")
    args = p.parse_args()

    with connect() as (_pw, _browser, _ctx, page):
        try:
            elements = page.evaluate(SCAN_JS)
        except Exception as e:  # noqa: BLE001
            print_result(err(f"DOM scan failed: {e}"))

        if args.selector:
            try:
                loc = page.locator(args.selector)
                count = loc.count()
                box = loc.first.bounding_box() if count else None
                if count == 0 or not box:
                    print_result(err(f"selector '{args.selector}' matched nothing",
                                      selector=args.selector))
                cx = int(box["x"] + box["width"] / 2)
                cy = int(box["y"] + box["height"] / 2)
                print_result(ok(
                    selector=args.selector,
                    matched=count,
                    x=cx, y=cy,
                    box={"x": box["x"], "y": box["y"],
                         "width": box["width"], "height": box["height"]},
                    url=page_url(page),
                ))
            except Exception as e:  # noqa: BLE001
                print_result(err(f"selector query failed: {e}"))

        if args.type:
            want = args.type.lower()
            filtered = [e for e in elements
                        if e["tag"] == want
                        or e["role"] == want
                        or (e.get("type") or "").lower() == want]
            filtered = filtered[:args.limit]
            if args.first and filtered:
                filtered = filtered[0]
            print_result(ok(type=want, count=len(filtered), elements=filtered,
                            url=page_url(page)))

        if args.find:
            query = args.find.lower()
            scored: list[tuple[int, dict]] = []
            for e in elements:
                label = (e.get("label") or "").lower()
                if not label:
                    continue
                # Token-set ratio is what rapidfuzz uses elsewhere; reproduce
                # the basic intuition here without taking the dep into the tool.
                score = _score(query, label)
                if score >= args.threshold:
                    scored.append((score, e))
            scored.sort(key=lambda t: -t[0])
            if not scored:
                print_result(err(f"no element matched '{args.find}'",
                                  threshold=args.threshold))
            if args.first:
                best = scored[0][1]
                best["score"] = scored[0][0]
                print_result(ok(find=args.find, match=best, url=page_url(page)))
            else:
                matches = []
                for s, e in scored[:args.limit]:
                    e2 = dict(e)
                    e2["score"] = s
                    matches.append(e2)
                print_result(ok(find=args.find, count=len(matches),
                                matches=matches, url=page_url(page)))

        if args.scan:
            elements = elements[:args.limit]
            print_result(ok(count=len(elements), elements=elements,
                            url=page_url(page)))


def _score(query: str, label: str) -> int:
    """Cheap fuzzy score in 0..100. Token-set containment, like rapidfuzz's
    token_set_ratio when one string is much shorter than the other."""
    if not query or not label:
        return 0
    q_tokens = set(query.split())
    l_tokens = set(label.split())
    if not q_tokens or not l_tokens:
        return 0
    inter = q_tokens & l_tokens
    # Ratio of intersection to the smaller set.
    return int(100 * len(inter) / max(1, min(len(q_tokens), len(l_tokens))))


if __name__ == "__main__":
    main()
