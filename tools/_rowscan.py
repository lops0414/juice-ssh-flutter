import sys
from PIL import Image

path = sys.argv[1]
lo = int(sys.argv[2]) if len(sys.argv) > 2 else 600
hi = int(sys.argv[3]) if len(sys.argv) > 3 else 1100
im = Image.open(path).convert("RGB")
px = im.load()
bands = []
cur = None
for y in range(lo, hi):
    dark = 0
    for x in range(240, 900, 3):
        r, g, b = px[x, y]
        if (r * 299 + g * 587 + b * 114) // 1000 < 110:
            dark += 1
    if dark >= 3:
        cur = [y, y] if cur is None else [cur[0], y]
    else:
        if cur and cur[1] - cur[0] >= 5:
            bands.append(tuple(cur))
        cur = None
if cur:
    bands.append(tuple(cur))
for i, b in enumerate(bands):
    print("band %d: y %d..%d center %d" % (i, b[0], b[1], (b[0] + b[1]) // 2))