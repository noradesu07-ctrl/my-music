#!/usr/bin/env python3
"""Generate AppIcon 1024 PNG (green record) with stdlib only.
Binary PNG cannot be pushed via the GitHub connector, so a build phase
runs this before Resources to (re)create icon-1024.png in the asset catalog."""
import math, os, struct, zlib

SIZE = 1024
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                   "MyMusic", "Assets.xcassets", "AppIcon.appiconset", "icon-1024.png")

def px(x, y):
    cx, cy = SIZE / 2, SIZE / 2
    dx, dy = x - cx, y - cy
    d = math.hypot(dx, dy)
    # green background with subtle vertical gradient
    t = y / SIZE
    r, g, b = int(30 - 8 * t), int(215 - 45 * t), int(96 - 26 * t)
    # black record
    if d < 360:
        groove = 18 if int(d) % 26 < 3 else 0
        shade = int(28 + groove + 14 * max(0.0, (-dx - dy) / (d + 1)))
        r, g, b = shade, shade, shade + 4
    # green center label
    if d < 128:
        r, g, b = 24, 200, 88
    if d < 34:
        r, g, b = 245, 245, 245
    # tonearm
    ax, ay, bx, by = 790, 210, 640, 520
    vx, vy, wx, wy = bx - ax, by - ay, x - ax, y - ay
    tt = max(0.0, min(1.0, (wx * vx + wy * vy) / (vx * vx + vy * vy)))
    if math.hypot(x - (ax + tt * vx), y - (ay + tt * vy)) < 17:
        r, g, b = 240, 240, 240
    if math.hypot(x - ax, y - ay) < 46:
        r, g, b = 240, 240, 240
    return bytes((r, g, b))

rows = b"".join(b"\x00" + b"".join(px(x, y) for x in range(SIZE)) for y in range(SIZE))
def chunk(tag, data):
    c = struct.pack(">I", len(data)) + tag + data
    return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
png = (b"\x89PNG\r\n\x1a\n"
       + chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(rows, 6))
       + chunk(b"IEND", b""))
os.makedirs(os.path.dirname(OUT), exist_ok=True)
with open(OUT, "wb") as f:
    f.write(png)
print("icon written:", OUT, len(png))
