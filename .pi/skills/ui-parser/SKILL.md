---
name: ui-parser
description: Identifies interactive UI elements on a Teams screenshot –
  buttons, text inputs, icons, links. Returns a JSON array with functional
  labels and bounding boxes. Run after every screen-capture.
---

# UI Parser

## Usage

Parse a saved screenshot:

    python tools/parse_ui.py --image /tmp/teams_screen.png

Parse directly from base64 input:

    python tools/parse_ui.py --base64 <base64_string>

## Output Format

JSON array on stdout:

    [
      {
        "id": 1,
        "label": "New chat",
        "type": "button",
        "bbox": [x1, y1, x2, y2],
        "center": [cx, cy],
        "confidence": 0.91
      }
    ]

- `label`: functional description of the element
- `type`: button | input | icon | text | image
- `center`: use these coordinates for clicking
- `confidence`: detection certainty 0–1; treat values below 0.6 as uncertain

## Parsing Modes

OmniParser mode (local model, GPU recommended):

    python tools/parse_ui.py --image /tmp/teams_screen.png --mode omniparser

GPT-4o Vision mode (requires OPENAI_API_KEY, ~3s/frame, no GPU needed):

    python tools/parse_ui.py --image /tmp/teams_screen.png --mode gpt4o

Auto mode (default): uses OmniParser if GPU available, falls back to GPT-4o.

## Filters

Filter by element type:

    python tools/parse_ui.py --image /tmp/screen.png --type button

Filter by minimum confidence:

    python tools/parse_ui.py --image /tmp/screen.png --min-confidence 0.8

## Notes

- Elements are sorted top-left to bottom-right
- If the list is empty, Teams may be minimized or obscured
- Always parse a fresh screenshot; never reuse a stale element list

## Audit Log

    python tools/audit_logger.py --tool ui-parser --params '{"image": "/tmp/teams_screen.png", "mode": "auto"}'
