---
name: button-mapper
description: Maps UI element labels to screen coordinates using fuzzy text
  matching. Returns {label: [x, y]} for use by the clicker tool.
  Run after ui-parser to get the full coordinate map.
---

# Button Mapper

## Build full coordinate map

    python tools/map_buttons.py --elements /tmp/ui_elements.json

Prints JSON: { "New chat": [142, 87], "Search": [400, 45], ... }

## Find element by description (fuzzy match)

    python tools/map_buttons.py --elements /tmp/ui_elements.json --find "accept call button"

Returns: { "label": "Answer", "coords": [820, 42], "score": 0.88 }

`score` is match similarity 0–1. Below 0.6 the match is uncertain – do not
use uncertain coordinates. Re-run with a different description or inspect
the element list manually.

## Find first element of a type

    python tools/map_buttons.py --elements /tmp/ui_elements.json --type input --first

Returns the first text input field found.

## Search tips

Use functional descriptions:
- Good: "send message button", "search contacts field", "end call button"
- Bad: CSS selectors or class names

## Audit Log

    python tools/audit_logger.py --tool button-mapper --params '{"find": "accept call button", "score": 0.88, "coords": [820, 42]}'
