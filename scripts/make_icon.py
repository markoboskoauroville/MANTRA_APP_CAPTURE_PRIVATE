#!/usr/bin/env python3
"""Draws the Mantra App Capture icon and writes Resources/AppIcon.iconset/*.png.

Concept: an app window with a red record dot, and sound waves coming out of it, on a deep
indigo -> violet tile (macOS "Big Sur" rounded-square proportions).

Needs Pillow:  pip install pillow
The generated PNGs are committed, so you only need to re-run this to change the design.
`scripts/build_app.sh` turns the iconset into AppIcon.icns with `iconutil`.
"""
import math
import os
import sys

from PIL import Image, ImageDraw, ImageFilter

SUPER = 2          # supersampling factor for smooth edges
SIZE = 1024
S = SIZE * SUPER


def px(v):
    return int(round(v * SUPER))


def vertical_gradient(top, bottom):
    mask = Image.linear_gradient("L").resize((S, S))
    return Image.composite(Image.new("RGBA", (S, S), bottom), Image.new("RGBA", (S, S), top), mask)


def rounded_mask(box, radius):
    mask = Image.new("L", (S, S), 0)
    ImageDraw.Draw(mask).rounded_rectangle([px(v) for v in box], radius=px(radius), fill=255)
    return mask


def arc_stroke(draw, cx, cy, r, a0, a1, width, color):
    """Arc with round end caps (angles in degrees, 0 = right, clockwise)."""
    # PIL strokes an arc *inward* from its bounding box, so grow the box by half the width to make
    # `r` the centre line of the stroke (which is where the round caps are placed).
    outer = r + width / 2
    box = [px(cx - outer), px(cy - outer), px(cx + outer), px(cy + outer)]
    draw.arc(box, a0, a1, fill=color, width=px(width))
    for angle in (a0, a1):
        x = cx + r * math.cos(math.radians(angle))
        y = cy + r * math.sin(math.radians(angle))
        draw.ellipse([px(x - width / 2), px(y - width / 2), px(x + width / 2), px(y + width / 2)], fill=color)


def draw_icon():
    canvas = Image.new("RGBA", (S, S), (0, 0, 0, 0))

    # Tile: 824 x 824 centred in the 1024 canvas, corner radius ~22.4 %.
    tile_box = (100, 100, 924, 924)
    tile_radius = 185

    # Soft shadow.
    shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    shadow.paste((0, 0, 0, 120), mask=rounded_mask((100, 112, 924, 936), tile_radius))
    canvas = Image.alpha_composite(canvas, shadow.filter(ImageFilter.GaussianBlur(px(22))))

    # Gradient tile.
    tile = vertical_gradient((86, 56, 214, 255), (26, 16, 78, 255))
    tile.putalpha(rounded_mask(tile_box, tile_radius))
    canvas = Image.alpha_composite(canvas, tile)

    # Subtle top highlight.
    highlight = Image.new("RGBA", (S, S), (255, 255, 255, 0))
    hl_mask = Image.linear_gradient("L").rotate(180).resize((S, S)).point(lambda v: int(v * 0.16))
    highlight.putalpha(Image.composite(hl_mask, Image.new("L", (S, S), 0), rounded_mask(tile_box, tile_radius)))
    canvas = Image.alpha_composite(canvas, highlight)

    layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)

    # App window.
    win = (170, 300, 650, 724)
    d.rounded_rectangle([px(v) for v in win], radius=px(46), fill=(248, 247, 255, 255))
    # Title bar.
    bar = Image.new("L", (S, S), 0)
    ImageDraw.Draw(bar).rounded_rectangle([px(v) for v in (win[0], win[1], win[2], win[1] + 84)],
                                          radius=px(46), fill=255)
    ImageDraw.Draw(bar).rectangle([px(win[0]), px(win[1] + 46), px(win[2]), px(win[1] + 84)], fill=255)
    layer.paste((222, 219, 244, 255), mask=bar)
    for i, color in enumerate(((255, 96, 92), (255, 189, 68), (0, 202, 78))):
        cx, cy = win[0] + 44 + i * 40, win[1] + 42
        d.ellipse([px(cx - 12), px(cy - 12), px(cx + 12), px(cy + 12)], fill=color + (255,))

    # Record dot (with a faint ring).
    dot_cx, dot_cy = (win[0] + win[2]) / 2, (win[1] + 84 + win[3]) / 2
    ring = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(ring).ellipse([px(dot_cx - 118), px(dot_cy - 118), px(dot_cx + 118), px(dot_cy + 118)],
                                 fill=(255, 59, 71, 56))
    layer = Image.alpha_composite(layer, ring)  # blend over the white window instead of replacing it
    dot = vertical_gradient((255, 98, 98, 255), (226, 24, 52, 255))
    dot_mask = Image.new("L", (S, S), 0)
    ImageDraw.Draw(dot_mask).ellipse([px(dot_cx - 88), px(dot_cy - 88), px(dot_cx + 88), px(dot_cy + 88)], fill=255)
    layer = Image.alpha_composite(layer, Image.composite(dot, Image.new("RGBA", (S, S), (0, 0, 0, 0)), dot_mask))
    d = ImageDraw.Draw(layer)

    # Sound waves leaving the window.
    wx, wy = 668, 512
    for r, alpha in ((74, 255), (136, 215), (198, 170)):
        arc_stroke(d, wx, wy, r, -42, 42, 36, (255, 255, 255, alpha))

    canvas = Image.alpha_composite(canvas, layer)
    return canvas.resize((SIZE, SIZE), Image.LANCZOS)


def main():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = os.path.join(root, "Resources", "AppIcon.iconset")
    os.makedirs(out, exist_ok=True)
    master = draw_icon()
    master.save(os.path.join(root, "Resources", "AppIcon-1024.png"))
    sizes = {
        "icon_16x16.png": 16, "icon_16x16@2x.png": 32,
        "icon_32x32.png": 32, "icon_32x32@2x.png": 64,
        "icon_128x128.png": 128, "icon_128x128@2x.png": 256,
        "icon_256x256.png": 256, "icon_256x256@2x.png": 512,
        "icon_512x512.png": 512, "icon_512x512@2x.png": 1024,
    }
    for name, size in sizes.items():
        master.resize((size, size), Image.LANCZOS).save(os.path.join(out, name))
    print(f"wrote {len(sizes)} icons to {out}")


if __name__ == "__main__":
    sys.exit(main())
