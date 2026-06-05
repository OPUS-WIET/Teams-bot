---
name: button-mapper
description: "Maps UI element labels to screen coordinates using fuzzy text matching. Returns {label: [x, y]} for use by the clicker tool. Run after screen-capture to get click coordinates. Coordinates are relative to 1920x1080 viewport."
---

# Button Mapper

## Build full coordinate map

    tool map -e '[{"label": "New chat", "center": [142, 87], ...}]'

Prints JSON: { "New chat": [142, 87], "Search": [400, 45], ... }

## Find element by description (fuzzy match)

    tool map -e '/tmp/ui_elements.json' --find "accept call"

Returns: { "label": "Answer", "coords": [820, 42], "score": 0.88 }

`score` is match similarity 0–1. Below 0.6 the match is uncertain – do not
use uncertain coordinates. Re-run with a different description or inspect
the element list manually.

## Find first element of a type

    tool map -e '/tmp/ui_elements.json' --type button --first

Returns the first button element found.

## Filter by type

    tool map -e '/tmp/ui_elements.json' --type input

Returns all input fields.

## Search tips

Use functional descriptions:
- Good: "send message", "search field", "end call"
- Bad: CSS selectors or class names

## Coordinate System

Coordinates returned are relative to the standard 1920x1080 viewport:
- x: 0-1920
- y: 0-1080

## Workflow

    tool capture -o /tmp/screen.png
    tool map -e '{"label": "element", "center": [x, y]}' --find "name"
    # Returns: { "label": "Name", "coords": [820, 42], "score": 0.88 }
    tool click --x 820 --y 42

## Audit Log

    tool audit --tool map --params '{"find": "accept call", "score": 0.88, "coords": [820, 42]}'
