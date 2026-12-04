#!/usr/bin/env python3
"""Generate the macOS AppIcon asset set for ShotSumo.

Source of truth is a single 1024x1024 RGBA master PNG. By default the master is
composed from images/logo/logo3.jpeg: the sumo figure is cut out (text dropped),
centered on a dark rounded-rect ("squircle") plate with transparent margins, so
the icon reads cleanly at every size from 1024px down to 16px.

To swap in a different artwork, pass a ready 1024x1024 master:
    python3 scripts/generate-appicon.py --master path/to/master.png

Requires Pillow (pip install pillow).
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path

from PIL import Image, ImageDraw

REPO = Path(__file__).resolve().parent.parent
DEFAULT_SOURCE = REPO / "images/logo/logo3.jpeg"
MASTER_OUT = REPO / "images/icon-master.png"
ICONSET = REPO / "Resources/Assets.xcassets/AppIcon.appiconset"

# Plate geometry on the 1024 canvas (roughly Apple's macOS icon grid).
CANVAS = 1024
PLATE_SIDE = 838
PLATE_RADIUS = 188
PLATE_BG = (25, 30, 36)
FIGURE_WIDTH_RATIO = 0.72  # figure width as a fraction of the plate side

# Figure crop within logo3.jpeg (detected: text lives below and is excluded).
FIGURE_CROP = (147, 286, 669, 755)


def compose_master_from_logo(source: Path) -> Image.Image:
    """Cut the figure out of the flat logo and center it on a squircle plate."""
    logo = Image.open(source).convert("RGB")
    figure = logo.crop(FIGURE_CROP)

    # Flood-fill the border-connected background to a key color, then punch it to
    # transparent. Dark details inside the figure (camera body) are enclosed by
    # light pixels, so they are never reached by the fill.
    key = (255, 0, 255)
    filled = figure.copy()
    w, h = filled.size
    seeds = [
        (0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1),
        (w // 2, 0), (w // 2, h - 1), (0, h // 2), (w - 1, h // 2),
    ]
    for seed in seeds:
        ImageDraw.floodfill(filled, seed, key, thresh=45)

    rgba = figure.convert("RGBA")
    fpx, rpx = filled.load(), rgba.load()
    for y in range(h):
        for x in range(w):
            if fpx[x, y] == key:
                rpx[x, y] = (0, 0, 0, 0)

    return compose_on_plate(rgba)


def compose_on_plate(figure_rgba: Image.Image) -> Image.Image:
    """Center a transparent-background figure on the dark squircle plate."""
    canvas = Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 0))
    margin = (CANVAS - PLATE_SIDE) // 2

    plate = Image.new("RGBA", (PLATE_SIDE, PLATE_SIDE), PLATE_BG + (255,))
    mask = Image.new("L", (PLATE_SIDE, PLATE_SIDE), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        [0, 0, PLATE_SIDE - 1, PLATE_SIDE - 1], radius=PLATE_RADIUS, fill=255
    )
    canvas.paste(plate, (margin, margin), mask)

    target_w = int(PLATE_SIDE * FIGURE_WIDTH_RATIO)
    scale = target_w / figure_rgba.width
    fw, fh = target_w, int(figure_rgba.height * scale)
    resized = figure_rgba.resize((fw, fh), Image.LANCZOS)
    canvas.paste(resized, ((CANVAS - fw) // 2, (CANVAS - fh) // 2), resized)
    return canvas


# macOS AppIcon slots: (size in points, scale) -> pixel size.
SLOTS = [
    (16, 1), (16, 2), (32, 1), (32, 2),
    (128, 1), (128, 2), (256, 1), (256, 2),
    (512, 1), (512, 2),
]


def write_iconset(master: Image.Image) -> None:
    ICONSET.mkdir(parents=True, exist_ok=True)
    images = []
    for size, scale in SLOTS:
        px = size * scale
        filename = f"icon_{px}.png"
        master.resize((px, px), Image.LANCZOS).save(ICONSET / filename)
        images.append({
            "idiom": "mac",
            "size": f"{size}x{size}",
            "scale": f"{scale}x",
            "filename": filename,
        })
    contents = {"images": images, "info": {"version": 1, "author": "xcode"}}
    (ICONSET / "Contents.json").write_text(json.dumps(contents, indent=2) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--master", type=Path,
        help="ready 1024x1024 RGBA master PNG (skips composing from the logo)",
    )
    parser.add_argument(
        "--source", type=Path, default=DEFAULT_SOURCE,
        help="flat logo to compose the master from (default: images/logo/logo3.jpeg)",
    )
    args = parser.parse_args()

    if args.master:
        master = Image.open(args.master).convert("RGBA").resize((CANVAS, CANVAS), Image.LANCZOS)
    else:
        master = compose_master_from_logo(args.source)

    MASTER_OUT.parent.mkdir(parents=True, exist_ok=True)
    master.save(MASTER_OUT)
    write_iconset(master)
    print(f"master -> {MASTER_OUT.relative_to(REPO)}")
    print(f"iconset -> {ICONSET.relative_to(REPO)} ({len(SLOTS)} slots)")


if __name__ == "__main__":
    main()
