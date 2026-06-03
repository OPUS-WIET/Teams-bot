#!/usr/bin/env python3
"""Map UI element labels to screen coordinates using fuzzy matching."""

import argparse
import json
import os
import sys

try:
    from rapidfuzz import fuzz, process
except ImportError:
    print("ERROR: rapidfuzz not installed. Run: pip install rapidfuzz", file=sys.stderr)
    sys.exit(1)


def load_elements(elements_path):
    """Load elements from JSON file or parse JSON string."""
    if os.path.exists(elements_path):
        with open(elements_path) as f:
            return json.load(f)
    else:
        return json.loads(elements_path)


def build_label_map(elements):
    """Build a mapping of labels to coordinates."""
    label_map = {}
    for elem in elements:
        label = elem.get("label", "")
        center = elem.get("center", [])
        if label and center and len(center) == 2:
            label_map[label] = center
    return label_map


def fuzzy_find(query, elements, threshold=0.6):
    """Find the best matching element for a query."""
    labels = [e.get("label", "") for e in elements]
    if not labels:
        return None
    
    matches = process.extract(
        query.lower(),
        labels,
        scorer=fuzz.token_set_ratio,
        limit=5
    )
    
    best = matches[0] if matches else None
    if best and best[1] / 100 >= threshold:
        label = best[0]
        for elem in elements:
            if elem.get("label") == label:
                return {
                    "label": label,
                    "coords": elem.get("center", []),
                    "score": best[1] / 100,
                    "element": elem
                }
    
    return None


def find_by_type(elements, elem_type, first=False):
    """Find elements by type."""
    matches = [e for e in elements if e.get("type") == elem_type]
    if first and matches:
        return matches[0]
    return matches


def main():
    parser = argparse.ArgumentParser(description="Map element labels to coordinates")
    parser.add_argument("--elements", "-e", required=True, help="JSON file or string with UI elements")
    parser.add_argument("--find", "-f", help="Find element by description (fuzzy match)")
    parser.add_argument("--type", "-t", help="Filter by element type")
    parser.add_argument("--first", action="store_true", help="Return only first match")
    parser.add_argument("--threshold", type=float, default=0.6, help="Minimum match score (0-1)")
    parser.add_argument("--output", "-o", help="Output JSON file")
    
    args = parser.parse_args()
    
    try:
        elements = load_elements(args.elements)
        
        if args.find:
            result = fuzzy_find(args.find, elements, args.threshold)
            if result:
                output = {
                    "label": result["label"],
                    "coords": result["coords"],
                    "score": result["score"]
                }
            else:
                output = None
        elif args.type:
            matches = find_by_type(elements, args.type, args.first)
            if args.first:
                output = matches if matches else None
            else:
                output = [{"label": e.get("label"), "coords": e.get("center")} for e in matches]
        else:
            # Build full coordinate map
            label_map = build_label_map(elements)
            output = {label: coords for label, coords in label_map.items()}
        
        result_json = json.dumps(output, indent=2)
        
        if args.output:
            with open(args.output, "w") as f:
                f.write(result_json)
        else:
            print(result_json)
        
        sys.exit(0 if output else 1)
    except Exception as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()