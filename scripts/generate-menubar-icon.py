#!/usr/bin/env python3
"""Generate the macOS menu-bar template icon for ShotSumo.

The mark is a "viewfinder reticle + mini sumo": four L-shaped corner brackets
(a camera-viewfinder frame, matching the app icon's crop-frame motif) enclosing
a small, simplified solid-black sumo silhouette. This replaces the old
menu-bar mark (a full-size solid sumo silhouette), which read as an
unrecognizable dark blob at 18px — the reticle brackets give the icon a
distinct, legible outline at menu-bar size, while the mini sumo inside keeps
it recognizably "ShotSumo" rather than a generic camera glyph.

By default, compose_reticle_master() builds the 1024x1024 RGBA master
in-process: the brackets are drawn directly, and the sumo figure is cropped
out of images/logo/logo3.jpeg (same flood-fill extraction used by
generate-appicon.py), flattened to a silhouette, trimmed, scaled down, and
centered inside the brackets with a clear gap around it.

To swap in a different sumo source image, or a fully custom ready-made
master, use --source / --master:

    python3 scripts/generate-menubar-icon.py --source path/to/logo.jpeg
    python3 scripts/generate-menubar-icon.py --master path/to/master.png

Either way, the resulting figure (brackets + mini sumo, or a custom master) is
flattened to a solid black-on-transparent silhouette, trimmed to its tight
bounding box, padded, and exported at the sizes macOS expects for an 18pt
menu-bar (status item) image: 18x18 (@1x), 36x36 (@2x), 54x54 (@3x).

The resulting images are meant to be used as a template image (NSImage
isTemplate / Xcode asset "template-rendering-intent": the system derives the
on-screen color from the alpha channel, so only the alpha mask matters and the
RGB channels are irrelevant (black is used by convention).

Requires Pillow (pip3 install pillow).
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

REPO = Path(__file__).resolve().parent.parent
SOURCE = REPO / "images/logo/logo3.jpeg"
IMAGESET = REPO / "Resources/Assets.xcassets/MenuBarIcon.imageset"

# Same crop box used by generate-appicon.py so the menu-bar figure matches the
# app icon (text below the figure is excluded).
FIGURE_CROP = (147, 286, 669, 755)

# Menu-bar item sizes: 18pt base size at 1x/2x/3x.
BASE_SIZE = 18
SCALES = [1, 2, 3]

# Padding around the trimmed figure as a fraction of the square canvas side.
PADDING_RATIO = 0.08

# Alpha threshold above which a pixel is considered part of the figure.
ALPHA_THRESHOLD = 10

# --- Reticle master geometry (1024x1024 working canvas) -------------------
RETICLE_CANVAS = 1024
BLACK = (0, 0, 0, 255)

# Content square: inset from each edge of the 1024 canvas.
RETICLE_INSET_RATIO = 0.09

# Corner-bracket arm length and stroke width, as a fraction of the content
# square's side.
BRACKET_ARM_RATIO = 0.26
BRACKET_STROKE_RATIO = 0.10

# Mini-sumo height, as a fraction of the content square's side. Kept well
# below the bracket arm span so a visible gap survives down to 18px.
SUMO_HEIGHT_RATIO = 0.42

# The source silhouette (sumo + camera, extracted from the flat logo) carries
# fine detail — fingers, a lens ring, facial lines — sized for a full app
# icon. At mini-sumo scale (a small fraction of an 18px menu-bar glyph) that
# detail is far below one output pixel and only renders as anti-aliased
# haze. SIMPLIFY_DESIGN_HEIGHT is the low-resolution "design grid" the
# silhouette is quantized to before being placed in the reticle: downscaling
# to this height with a small blur first merges sub-pixel-scale detail into
# solid blobs, then thresholding snaps every pixel back to fully opaque or
# fully transparent, giving a simplified silhouette that stays crisp (not
# muddy) once it is scaled back down for the final 18/36/54px export.
SIMPLIFY_DESIGN_HEIGHT = 64
SIMPLIFY_BLUR_RADIUS = 3
SIMPLIFY_THRESHOLD = 90


def extract_figure(source: Path) -> Image.Image:
    """Crop the figure out of the flat logo and remove its background.

    Returns an RGBA image where only the figure is opaque (same approach as
    compose_master_from_logo in generate-appicon.py).
    """
    logo = Image.open(source).convert("RGB")
    figure = logo.crop(FIGURE_CROP)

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

    return rgba


def make_silhouette(figure_rgba: Image.Image) -> Image.Image:
    """Flatten the figure to a solid black silhouette, keeping the alpha mask."""
    silhouette = figure_rgba.copy()
    pixels = silhouette.load()
    w, h = silhouette.size
    for y in range(h):
        for x in range(w):
            r, g, b, a = pixels[x, y]
            if a > ALPHA_THRESHOLD:
                pixels[x, y] = (0, 0, 0, a)
            else:
                pixels[x, y] = (0, 0, 0, 0)
    return silhouette


def trim_to_content(image: Image.Image) -> Image.Image:
    """Crop to the tight bounding box of the opaque region."""
    alpha = image.split()[-1]
    bbox = alpha.getbbox()
    if bbox is None:
        return image
    return image.crop(bbox)


def _draw_bracket_arm(
    draw: ImageDraw.ImageDraw,
    corner: tuple[float, float],
    tip: tuple[float, float],
    stroke: float,
) -> None:
    """Draw one arm of an L-shaped corner bracket.

    The arm is a straight capsule from `corner` to `tip`: a rectangle plus a
    round cap at the free end (`tip`). The end at `corner` is extended by
    half the stroke width *behind* the corner (away from the tip), so the two
    arms of a bracket overlap into a solid square block at the joint instead
    of leaving a notch — only the free end needs a rounded cap.
    """
    half = stroke / 2.0
    cx, cy = corner
    tx, ty = tip

    if cy == ty:  # horizontal arm
        back = cx - half if tx > cx else cx + half
        left_x, right_x = sorted((back, tx))
        draw.rectangle([left_x, cy - half, right_x, cy + half], fill=BLACK)
    else:  # vertical arm
        back = cy - half if ty > cy else cy + half
        top_y, bottom_y = sorted((back, ty))
        draw.rectangle([cx - half, top_y, cx + half, bottom_y], fill=BLACK)

    draw.ellipse([tx - half, ty - half, tx + half, ty + half], fill=BLACK)


def _draw_viewfinder_brackets(draw: ImageDraw.ImageDraw, canvas_side: int) -> None:
    """Draw the four L-shaped corner brackets of the viewfinder reticle."""
    inset = canvas_side * RETICLE_INSET_RATIO
    content_side = canvas_side - 2 * inset
    arm = content_side * BRACKET_ARM_RATIO
    stroke = content_side * BRACKET_STROKE_RATIO

    left, top = inset, inset
    right, bottom = canvas_side - inset, canvas_side - inset

    # (corner, horizontal tip, vertical tip) for each of the four corners.
    brackets = [
        ((left, top), (left + arm, top), (left, top + arm)),
        ((right, top), (right - arm, top), (right, top + arm)),
        ((left, bottom), (left + arm, bottom), (left, bottom - arm)),
        ((right, bottom), (right - arm, bottom), (right, bottom - arm)),
    ]
    for corner, h_tip, v_tip in brackets:
        _draw_bracket_arm(draw, corner, h_tip, stroke)
        _draw_bracket_arm(draw, corner, v_tip, stroke)


def simplify_silhouette(image: Image.Image) -> Image.Image:
    """Reduce a detailed silhouette to a small, blobby "design grid" shape.

    Downscales to SIMPLIFY_DESIGN_HEIGHT (anti-aliased), blurs slightly to
    merge sub-pixel-scale detail (fingers, lens ring, facial lines) into
    solid regions, then thresholds the alpha back to pure 0/255 so the shape
    stays crisp — not gray/muddy — when it is later scaled to its final
    on-canvas size and, eventually, down to 18/36/54px.
    """
    w, h = image.size
    scale = SIMPLIFY_DESIGN_HEIGHT / h
    design_w = max(1, round(w * scale))
    small = image.resize((design_w, SIMPLIFY_DESIGN_HEIGHT), Image.LANCZOS)

    alpha = small.split()[-1]
    alpha = alpha.filter(ImageFilter.GaussianBlur(SIMPLIFY_BLUR_RADIUS))
    alpha = alpha.point(lambda p: 255 if p >= SIMPLIFY_THRESHOLD else 0)

    simplified = Image.new("RGBA", small.size, (0, 0, 0, 0))
    black = Image.new("RGBA", small.size, BLACK)
    simplified.paste(black, (0, 0), alpha)
    return trim_to_content(simplified)


def compose_reticle_master(source: Path) -> Image.Image:
    """Compose the default menu-bar mark: reticle brackets + mini sumo.

    Returns a RETICLE_CANVAS x RETICLE_CANVAS transparent RGBA image with the
    four corner brackets and a small centered sumo silhouette, solid black,
    ready to be flattened/trimmed/padded by the standard pipeline.
    """
    canvas = Image.new("RGBA", (RETICLE_CANVAS, RETICLE_CANVAS), (0, 0, 0, 0))
    draw = ImageDraw.Draw(canvas)
    _draw_viewfinder_brackets(draw, RETICLE_CANVAS)

    inset = RETICLE_CANVAS * RETICLE_INSET_RATIO
    content_side = RETICLE_CANVAS - 2 * inset

    sumo = trim_to_content(make_silhouette(extract_figure(source)))
    sumo = simplify_silhouette(sumo)
    target_h = content_side * SUMO_HEIGHT_RATIO
    scale = target_h / sumo.height
    target_w = max(1, round(sumo.width * scale))
    target_h = max(1, round(target_h))
    sumo = sumo.resize((target_w, target_h), Image.LANCZOS)

    offset = ((RETICLE_CANVAS - target_w) // 2, (RETICLE_CANVAS - target_h) // 2)
    canvas.paste(sumo, offset, sumo)
    return canvas


def pad_to_square(image: Image.Image, padding_ratio: float) -> Image.Image:
    """Center the (trimmed) figure on a square transparent canvas with padding."""
    w, h = image.size
    content_side = max(w, h)
    canvas_side = int(round(content_side / (1 - 2 * padding_ratio)))

    canvas = Image.new("RGBA", (canvas_side, canvas_side), (0, 0, 0, 0))
    offset = ((canvas_side - w) // 2, (canvas_side - h) // 2)
    canvas.paste(image, offset, image)
    return canvas


def write_imageset(square: Image.Image) -> list[Path]:
    IMAGESET.mkdir(parents=True, exist_ok=True)
    outputs = []
    for scale in SCALES:
        px = BASE_SIZE * scale
        filename = f"menubar_{px}.png"
        path = IMAGESET / filename
        square.resize((px, px), Image.LANCZOS).save(path)
        outputs.append(path)

    contents = {
        "images": [
            {"idiom": "mac", "scale": "1x", "filename": "menubar_18.png"},
            {"idiom": "mac", "scale": "2x", "filename": "menubar_36.png"},
            {"idiom": "mac", "scale": "3x", "filename": "menubar_54.png"},
        ],
        "info": {"author": "xcode", "version": 1},
        "properties": {"template-rendering-intent": "template"},
    }
    (IMAGESET / "Contents.json").write_text(json.dumps(contents, indent=2) + "\n")
    return outputs


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--master", type=Path,
        help="ready RGBA PNG with a transparent background (skips flood-fill "
             "extraction from the flat logo JPEG)",
    )
    parser.add_argument(
        "--source", type=Path, default=SOURCE,
        help="flat logo to extract the mini-sumo figure from for the default "
             "reticle composition (default: images/logo/logo3.jpeg)",
    )
    args = parser.parse_args()

    if args.master:
        figure = Image.open(args.master).convert("RGBA")
    else:
        figure = compose_reticle_master(args.source)

    silhouette = make_silhouette(figure)
    trimmed = trim_to_content(silhouette)
    square = pad_to_square(trimmed, PADDING_RATIO)
    outputs = write_imageset(square)
    for path in outputs:
        print(f"-> {path.relative_to(REPO)}")


if __name__ == "__main__":
    main()
