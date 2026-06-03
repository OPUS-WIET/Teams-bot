#!/usr/bin/env python3
"""Parse UI elements from screenshots."""

import argparse
import json
import sys
import os

try:
    import cv2
    import numpy as np
except ImportError:
    print("ERROR: opencv-python not installed. Run: pip install opencv-python", file=sys.stderr)
    sys.exit(1)


def parse_with_omniparser(image_path):
    """Parse UI elements using local CV2 heuristics (placeholder for OmniParser)."""
    img = cv2.imread(image_path)
    if img is None:
        raise ValueError(f"Could not read image: {image_path}")
    
    # Convert to grayscale for edge detection
    gray = cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
    
    # Simple heuristic: detect rectangular regions with high contrast edges
    # This is a placeholder - real implementation would use OmniParser ML model
    edges = cv2.Canny(gray, 50, 150)
    contours, _ = cv2.findContours(edges, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    
    elements = []
    h, w = img.shape[:2]
    
    for i, cnt in enumerate(contours):
        x, y, cw, ch = cv2.boundingRect(cnt)
        area = cw * ch
        aspect = cw / float(ch) if ch > 0 else 0
        
        # Filter small regions and extreme aspect ratios
        if area > 500 and 0.2 < aspect < 10:
            # Determine element type based on characteristics
            if ch < 30 and cw > 100:
                elem_type = "button"
            elif ch > 50 and cw > 200:
                elem_type = "input"
            else:
                elem_type = "icon"
            
            elements.append({
                "id": i + 1,
                "label": f"element_{i + 1}",
                "type": elem_type,
                "bbox": [int(x), int(y), int(x + cw), int(y + ch)],
                "center": [int(x + cw / 2), int(y + ch / 2)],
                "confidence": 0.7
            })
    
    # Sort by position (top-left to bottom-right)
    elements.sort(key=lambda e: (e["bbox"][1] // 50, e["bbox"][0] // 50))
    
    return elements


def parse_with_gpt4o(image_path, api_key):
    """Parse UI elements using GPT-4o Vision (requires OPENAI_API_KEY)."""
    import base64
    
    with open(image_path, "rb") as f:
        img_data = base64.b64encode(f.read()).decode()
    
    try:
        from openai import OpenAI
        client = OpenAI(api_key=api_key)
        
        response = client.chat.completions.create(
            model="gpt-4o",
            messages=[{
                "role": "user",
                "content": [
                    {
                        "type": "text",
                        "text": """Analyze this Teams UI screenshot. Return a JSON array of interactive elements:
[
  {"id": 1, "label": "New chat", "type": "button", "bbox": [x1,y1,x2,y2], "center": [cx,cy], "confidence": 0.9}
]

Types: button, input, icon, text, link
Bbox: [left, top, right, bottom]
Center: [center_x, center_y]
Confidence: 0-1

Only include interactive elements with confidence > 0.6."""
                    },
                    {
                        "type": "image_url",
                        "image_url": {"url": f"data:image/png;base64,{img_data}"}
                    }
                ]
            }],
            max_tokens=2048
        )
        
        result_text = response.choices[0].message.content
        # Extract JSON from response
        start = result_text.find("[")
        end = result_text.rfind("]") + 1
        if start >= 0 and end > start:
            return json.loads(result_text[start:end])
    except Exception as e:
        print(f"GPT-4o error: {e}", file=sys.stderr)
    
    return []


def main():
    parser = argparse.ArgumentParser(description="Parse UI elements from Teams screenshots")
    parser.add_argument("--image", "-i", required=True, help="Path to screenshot")
    parser.add_argument("--base64", help="Base64-encoded image instead of file path")
    parser.add_argument("--mode", choices=["omniparser", "gpt4o", "auto"], default="auto", help="Parsing mode")
    parser.add_argument("--type", help="Filter by element type")
    parser.add_argument("--min-confidence", type=float, default=0.0, help="Minimum confidence threshold")
    parser.add_argument("--output", "-o", help="Output JSON file")
    
    args = parser.parse_args()
    
    if args.base64:
        import tempfile
        import base64
        with tempfile.NamedTemporaryFile(suffix=".png", delete=False) as f:
            f.write(base64.b64decode(args.base64))
            image_path = f.name
    else:
        image_path = args.image
    
    try:
        mode = args.mode
        if mode == "auto":
            # Check if GPU available for OmniParser or API key for GPT-4o
            api_key = os.environ.get("OPENAI_API_KEY")
            mode = "gpt4o" if api_key else "omniparser"
        
        if mode == "gpt4o":
            api_key = os.environ.get("OPENAI_API_KEY")
            if not api_key:
                print("ERROR: OPENAI_API_KEY not set for GPT-4o mode", file=sys.stderr)
                sys.exit(1)
            elements = parse_with_gpt4o(image_path, api_key)
        else:
            elements = parse_with_omniparser(image_path)
        
        # Apply filters
        if args.type:
            elements = [e for e in elements if e["type"] == args.type]
        
        elements = [e for e in elements if e["confidence"] >= args.min_confidence]
        
        output = json.dumps(elements, indent=2)
        
        if args.output:
            with open(args.output, "w") as f:
                f.write(output)
        else:
            print(output)
        
        sys.exit(0)
    except Exception as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()