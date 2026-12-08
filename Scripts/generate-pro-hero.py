#!/usr/bin/env python3
"""Compose the iMCP Pro README banners from iMCP's hero art.

Keeps iMCP's arc of service icons and lettering, puts the iMCP Pro icon inside the arc,
and sets a "Pro" badge after the lettering. Run after Scripts/generate-hero.py.
Needs rsvg-convert and Pillow.
"""

import subprocess
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parents[1]
ASSETS = ROOT / "Assets"
SCALE = 2  # Render at twice the SVG size for Retina screens.
WIDTH = 1012
# Measured from the hero SVG: the lettering's box, and the free space under the arc.
WORDMARK = (243, 450 + 8, 788, 450 + 209)
ICON_TOP, ICON_SIZE = 262, 150
BADGE_HEIGHT, BADGE_GAP = 82, 26
BADGE_TOP = [0.61176, 0.61176, 0.62745]
BADGE_BOTTOM = [0.47843, 0.47843, 0.49804]


def render(svg: Path) -> Image.Image:
    png = subprocess.run(
        ["rsvg-convert", "-w", str(WIDTH * SCALE), str(svg)], check=True, capture_output=True
    ).stdout
    from io import BytesIO

    return Image.open(BytesIO(png)).convert("RGBA")


def badge_font(size: int) -> ImageFont.FreeTypeFont:
    font = ImageFont.truetype("/System/Library/Fonts/SFNSRounded.ttf", size)
    font.set_variation_by_name("Bold")
    return font


def badge(height: int) -> Image.Image:
    font = badge_font(int(height * 0.56))
    left, top, right, bottom = font.getbbox("Pro")
    width = (right - left) + height
    gradient = Image.new("RGBA", (1, height))
    for y in range(height):
        t = y / max(height - 1, 1)
        rgb = [round((a + (b - a) * t) * 255) for a, b in zip(BADGE_TOP, BADGE_BOTTOM)]
        gradient.putpixel((0, y), (*rgb, 255))
    fill = gradient.resize((width, height))
    mask = Image.new("L", (width, height), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, width - 1, height - 1), radius=height // 2, fill=255)
    out = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    out.paste(fill, (0, 0), mask)
    draw = ImageDraw.Draw(out)
    text_x = (width - (right - left)) / 2 - left
    text_y = (height - (bottom - top)) / 2 - top
    draw.text((text_x, text_y), "Pro", font=font, fill="white")
    return out


def compose(svg: Path, out: Path) -> None:
    hero = render(svg)
    x0, y0, x1, y1 = (v * SCALE for v in WORDMARK)
    lettering = hero.crop((x0, y0, x1, y1))
    pill = badge(BADGE_HEIGHT * SCALE)
    total = lettering.width + BADGE_GAP * SCALE + pill.width
    start = (hero.width - total) // 2
    ImageDraw.Draw(hero).rectangle((x0, y0, x1, y1), fill=(0, 0, 0, 0))
    hero.paste(lettering, (start, y0), lettering)
    # Sit the badge on the lettering's baseline, a little above it, like a superscript tag.
    hero.paste(pill, (start + lettering.width + BADGE_GAP * SCALE, y1 - pill.height - 18 * SCALE), pill)
    icon = Image.open(ASSETS / "imcp-pro-icon-512.png").convert("RGBA").resize((ICON_SIZE * SCALE,) * 2)
    hero.paste(icon, ((hero.width - icon.width) // 2, ICON_TOP * SCALE), icon)
    hero.save(out, optimize=True)


if __name__ == "__main__":
    compose(ASSETS / "hero-light.svg", ASSETS / "hero-pro-light.png")
    compose(ASSETS / "hero-dark.svg", ASSETS / "hero-pro-dark.png")
    sys.exit(0)
