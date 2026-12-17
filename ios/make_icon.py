"""Zeichnet das App-Icon (1024x1024, ohne Alpha, wie App Store Connect es verlangt)."""
import sys
from pathlib import Path
from PIL import Image, ImageDraw

S = 4  # Supersampling für glatte Kanten
W = 1024 * S
img = Image.new("RGB", (W, W), "#0F172A")
d = ImageDraw.Draw(img)

# Sprechblase
x0, y0, x1, y1 = 200 * S, 250 * S, 824 * S, 690 * S
d.rounded_rectangle((x0, y0, x1, y1), radius=150 * S, fill="#F8F5EE")
d.polygon([(330 * S, 660 * S), (300 * S, 820 * S), (470 * S, 680 * S)], fill="#F8F5EE")

# Tonwellen
heights = [120, 220, 300, 200, 110]
bar, gap = 56 * S, 40 * S
total = len(heights) * bar + (len(heights) - 1) * gap
x = (W - total) // 2
cy = (y0 + y1) // 2
for h in heights:
    h *= S
    d.rounded_rectangle((x, cy - h // 2, x + bar, cy + h // 2), radius=bar // 2, fill="#C9A227")
    x += bar + gap

out = Path(sys.argv[1])
out.parent.mkdir(parents=True, exist_ok=True)
img.resize((1024, 1024), Image.LANCZOS).save(out)
print("geschrieben:", out)
