#!/usr/bin/env python3
"""Prepare the iPhone Duo App Store screenshots from the raw simulator captures.

    python3 scripts/compose-appstore-duo.py

Duo accepts only the raw sizes, so there is no marketing frame: inner 2007x2853, outer 1398x2034.
The live AdMob test banners are replaced by the app's own unloaded "Advertisement" slot:
  * inner: pasted from captures2/duo/inner-empty.png (taken before the ad filled);
  * outer: drawn in the same colours, because no unloaded frame could be caught on the outer screen.
Output: design/appstore/bokki/out2/<locale>/duo-01.png (inner) and duo-02.png (outer).
Upload with scripts/replace-appstore-screenshots.py --display-type APP_IPHONE_DUO --prefix duo.
"""

from __future__ import annotations

from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent / "design" / "appstore" / "bokki"
CAP = ROOT / "captures2" / "duo"
LOCALES = ["en-US", "ko"]  # the only locales that had a Duo set


def inner() -> Image.Image:
    shot = Image.open(CAP / "inner-list.png").convert("RGB")
    clean = Image.open(CAP / "inner-empty.png").convert("RGB")
    patch = clean.crop((606, 412, 1400, 540))
    shot.paste(patch, (606, 412))
    shot.paste(patch, (606, 2606))
    return shot


def outer() -> Image.Image:
    shot = Image.open(CAP / "outer-list.png").convert("RGB")
    d = ImageDraw.Draw(shot)
    # fill is the unloaded slot colour measured on the inner panel; the bands cover the test
    # banners measured on the 2026-12-02 capture (x 228-918, y 164-271 and 1807-1914) with 4 px spare.
    bg, fill, ink = (15, 25, 30), (24, 41, 49), (143, 160, 170)
    font = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", 44)
    for y0, y1 in ((160, 275), (1803, 1918)):
        d.rectangle((216, y0, 930, y1), fill=bg)
        top, bottom = y0 + 4, y1 - 4
        d.rounded_rectangle((226, top, 920, bottom), 24, fill=fill)
        box = d.textbbox((0, 0), "Advertisement", font=font)
        d.text((573 - (box[2] - box[0]) // 2 - box[0], (top + bottom) // 2 - (box[3] - box[1]) // 2 - box[1]),
               "Advertisement", font=font, fill=ink)
    return shot


def main() -> None:
    images = [inner(), outer()]
    for locale in LOCALES:
        out = ROOT / "out2" / locale
        out.mkdir(parents=True, exist_ok=True)
        for i, img in enumerate(images, 1):
            img.save(out / f"duo-{i:02d}.png")
        print(locale, [im.size for im in images])


if __name__ == "__main__":
    main()
