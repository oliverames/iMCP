#!/usr/bin/env python3
"""Compose the iMCP+ README banners from iMCP's hero art.

Keeps iMCP's arc of service icons and its lettering, and sets a yellow plus after the lettering. The plus is
EB Garamond SemiBold's own "+" (SIL Open Font License 1.1, Copyright 2017 The EB Garamond Project Authors,
https://github.com/octaviopardo/EBGaramond12), at the size EB Garamond sets it beside capitals as tall as iMCP's.
Run after Scripts/generate-hero.py. Needs rsvg-convert and Pillow.
"""

import subprocess
from io import BytesIO
from pathlib import Path

from PIL import Image, ImageDraw

ASSETS = Path(__file__).resolve().parents[1] / "Assets"
SCALE = 2  # Twice the SVG size, for Retina screens.
WIDTH = 1012
# Measured from the hero SVG: the lettering's box, whose bottom is the baseline, and its capital height.
WORDMARK = (243, 458, 788, 659)
CAP_HEIGHT = 201
GAP = 10
YELLOW = {"light": "#FFCC00", "dark": "#FFD60A"}

# EB Garamond SemiBold "+", in font units at 1000 per em (y down, baseline at 0); its capitals are 650 tall.
PLUS_PATH = "M283.00 10.00Q279.00 10.00 275.00 5.50Q271.00 1.00 271.00 -5.00L271.00 -211.00Q271.00 -220.00 262.00 -220.00L55.00 -220.00Q49.00 -220.00 44.00 -224.50Q39.00 -229.00 39.00 -233.00Q39.00 -240.00 42.00 -250.00Q45.00 -260.00 50.50 -268.50Q56.00 -277.00 66.00 -277.00L260.00 -277.00Q267.00 -277.00 269.00 -280.00Q271.00 -283.00 271.00 -289.00L271.00 -466.00Q271.00 -476.00 279.50 -483.50Q288.00 -491.00 299.50 -494.50Q311.00 -498.00 317.00 -498.00Q324.00 -498.00 328.00 -492.50Q332.00 -487.00 332.00 -480.00L332.00 -288.00Q332.00 -277.00 340.00 -277.00L545.00 -277.00Q552.00 -277.00 557.50 -274.00Q563.00 -271.00 563.00 -264.00Q563.00 -251.00 554.00 -235.50Q545.00 -220.00 531.00 -220.00L341.00 -220.00Q332.00 -220.00 332.00 -211.00L332.00 -17.00Q332.00 -7.00 322.50 -0.50Q313.00 6.00 301.50 8.00Q290.00 10.00 283.00 10.00Z"
PLUS_CAP_HEIGHT = 650
PLUS_BOX = (39, -498, 597, 10)  # left, top, right, bottom


def rasterize(svg: str, width: int) -> Image.Image:
    png = subprocess.run(["rsvg-convert", "-w", str(width)], input=svg.encode(), check=True, capture_output=True).stdout
    return Image.open(BytesIO(png)).convert("RGBA")


def plus(color: str) -> tuple[Image.Image, int]:
    """The plus at banner scale, and how far its top sits above the baseline, in pixels."""
    left, top, right, bottom = PLUS_BOX
    units = (right - left, bottom - top)
    svg = (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{left} {top} {units[0]} {units[1]}">'
        f'<path fill="{color}" d="{PLUS_PATH}"/></svg>'
    )
    scale = CAP_HEIGHT * SCALE / PLUS_CAP_HEIGHT
    return rasterize(svg, round(units[0] * scale)), round(-top * scale)


def compose(theme: str) -> None:
    hero = rasterize((ASSETS / f"hero-{theme}.svg").read_text(), WIDTH * SCALE)
    x0, y0, x1, y1 = (v * SCALE for v in WORDMARK)
    lettering = hero.crop((x0, y0, x1, y1))
    sign, rise = plus(YELLOW[theme])
    gap = GAP * SCALE
    start = (hero.width - (lettering.width + gap + sign.width)) // 2
    ImageDraw.Draw(hero).rectangle((x0, y0, x1, y1), fill=(0, 0, 0, 0))
    hero.paste(lettering, (start, y0), lettering)
    hero.paste(sign, (start + lettering.width + gap, y1 - rise), sign)
    hero.save(ASSETS / f"hero-plus-{theme}.png", optimize=True)


if __name__ == "__main__":
    compose("light")
    compose("dark")
