#!/usr/bin/env python3
"""Build Resources/AppIcon.icns and the asset-catalog PNG from the full-bleed artwork.

Usage: uv run --no-project --with pillow python scripts/make-app-icon.py

The artwork (Resources/AppIconSource/artwork-1024.png) is square and full bleed.
This script masks it to the macOS icon shape on the 1024 px grid (824 px tile),
adds the standard soft shadow, and leaves real transparency outside the tile.
"""
import math
import pathlib
import subprocess
import tempfile

from PIL import Image, ImageDraw, ImageFilter

ROOT = pathlib.Path(__file__).resolve().parent.parent
ARTWORK = ROOT / "Resources/AppIconSource/artwork-1024.png"
ICNS = ROOT / "Resources/AppIcon.icns"
CATALOG_PNG = ROOT / "Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
README_PNG = ROOT / "docs/assets/conduit-icon-256.png"
CANVAS, TILE = 1024, 824
SUPERELLIPSE_N = 5.0  # approximates Apple's continuous-corner icon shape


def tile_mask() -> Image.Image:
    scale = 4
    size = TILE * scale
    half = size / 2
    points = []
    for i in range(2000):
        t = 2 * math.pi * i / 2000
        c, s = math.cos(t), math.sin(t)
        points.append((half + half * math.copysign(abs(c) ** (2 / SUPERELLIPSE_N), c),
                       half + half * math.copysign(abs(s) ** (2 / SUPERELLIPSE_N), s)))
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).polygon(points, fill=255)
    return mask.resize((TILE, TILE), Image.LANCZOS)


def build_icon() -> Image.Image:
    offset = (CANVAS - TILE) // 2
    mask = tile_mask()
    art = Image.open(ARTWORK).convert("RGBA").resize((TILE, TILE), Image.LANCZOS)
    art.putalpha(mask)
    shadow_tile = Image.new("RGBA", (TILE, TILE), (0, 0, 0, 0))
    shadow_tile.putalpha(mask.point(lambda v: v * 90 // 255))
    shadow = Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 0))
    shadow.paste(shadow_tile, (offset, offset + 12), shadow_tile)
    icon = shadow.filter(ImageFilter.GaussianBlur(14))
    icon.alpha_composite(art, (offset, offset))
    return icon


def main() -> None:
    icon = build_icon()
    icon.save(CATALOG_PNG)
    icon.resize((256, 256), Image.LANCZOS).save(README_PNG)
    with tempfile.TemporaryDirectory() as tmp:
        iconset = pathlib.Path(tmp) / "AppIcon.iconset"
        iconset.mkdir()
        for points in (16, 32, 128, 256, 512):
            icon.resize((points, points), Image.LANCZOS).save(iconset / f"icon_{points}x{points}.png")
            icon.resize((points * 2, points * 2), Image.LANCZOS).save(iconset / f"icon_{points}x{points}@2x.png")
        subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(ICNS)], check=True)


if __name__ == "__main__":
    main()
