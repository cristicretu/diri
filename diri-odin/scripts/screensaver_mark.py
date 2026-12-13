# Cuts the white ribbon "d" out of the app icon as a white-on-transparent mask for the screensaver
# (src/screensaver.odin). Run from diri-odin/ after the icon changes:
#   uv run --with pillow python -I scripts/screensaver_mark.py assets/icon.png assets/screensaver-mark.png
# then update SS_MARK_ASPECT to the printed size's width / height.
import sys
from PIL import Image
src, out = sys.argv[1], sys.argv[2]
im = Image.open(src).convert("RGBA")
w, h = im.size
px = im.load()
mask = Image.new("L", (w, h), 0)
mp = mask.load()
for y in range(h):
    for x in range(w):
        r, g, b, a = px[x, y]
        m = min(r, g, b) / 255.0
        # The ribbon is pure white; the lightest background (peach, bottom) stays under 0.80.
        t = max(0.0, min(1.0, (m - 0.84) / (0.98 - 0.84)))
        inside = 200 <= x < 860 and 150 <= y < 900  # the ribbon; the tile's light rim is outside
        mp[x, y] = int(round(t * (a / 255.0) * 255)) if inside else 0
bbox = mask.point(lambda v: 255 if v > 8 else 0).getbbox()
pad = 8
x0, y0, x1, y1 = max(0, bbox[0]-pad), max(0, bbox[1]-pad), min(w, bbox[2]+pad), min(h, bbox[3]+pad)
mask = mask.crop((x0, y0, x1, y1))
H = 320
mask = mask.resize((round(mask.width * H / mask.height), H), Image.LANCZOS)
outim = Image.new("RGBA", mask.size, (255, 255, 255, 0))
outim.putalpha(mask)
outim.save(out, optimize=True)
print(bbox, mask.size)
