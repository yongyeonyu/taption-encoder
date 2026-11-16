#!/usr/bin/env python3
"""Compose App Store screenshots: generated background + headline + a real simulator capture.

    python3 scripts/compose-appstore-screenshots.py --device iphone

Inputs live in design/appstore/bokki/: src/bg-indigo-01.png (ElevenLabs background) and
captures/*.png (simctl screenshots of the real app). Output goes to design/appstore/bokki/out/.

The simulator captures show a live AdMob test banner once the ad loads. The app's own unloaded
"Advertisement" slot (captures/shot0-empty.png, taken before the ad fills) is pasted over those
rectangles, so the frame shows the slot as it looks before an ad arrives, the same as earlier sets.
"""

from __future__ import annotations

import argparse
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent.parent / "design" / "appstore" / "bokki"
FONT = "/System/Library/Fonts/AppleSDGothicNeo.ttc"

# (capture, ko title, ko sub, en title, en sub, dimmed-top-ad)
IPHONE_SCREENS = [
    ("shot0-empty", "파일·앨범·폴더에서 바로 추가", "쉽고 빠른 동영상 변환과 압축",
     "Add from Files, Album or Folder", "Easy Video Convert & Compress", False),
    ("shot1-list", "한눈에 보는 영상 목록", "파일명·길이·용량을 간결하게",
     "Your videos at a glance", "Name, length and size, kept simple", False),
    ("shot4-selected", "원하는 영상만 골라 변환", "체크한 영상만 한 번에",
     "Convert only the ones you pick", "Check the videos you want", False),
    ("shot2-settings", "출력 설정을 한곳에서", "해상도·목표 용량·MP4 또는 MOV",
     "All output settings in one place", "Resolution, target size, MP4 or MOV", True),
    ("shot5-folder", "폴더 영상도 한 번에", "폴더에서 목록을 확인하고 가져오기",
     "Import a whole folder at once", "Review the list, then import", False),
]

# Ad slots in the 1242x2688 iPhone 11 Pro Max capture (x0, y0, x1, y1).
IPHONE_AD_SLOTS = [(148, 310, 1092, 472), (148, 2395, 1092, 2556)]


def font(size: int, bold: bool) -> ImageFont.FreeTypeFont:
    f = ImageFont.truetype(FONT, size)
    try:
        f.set_variation_by_name("Bold" if bold else "Regular")
    except Exception:
        pass
    return f


def cover(img: Image.Image, size: tuple[int, int]) -> Image.Image:
    w, h = size
    scale = max(w / img.width, h / img.height)
    img = img.resize((round(img.width * scale), round(img.height * scale)), Image.LANCZOS)
    left = (img.width - w) // 2
    top = (img.height - h) // 2
    return img.crop((left, top, left + w, top + h))


def patch_ads(shot: Image.Image, clean: Image.Image, dimmed: bool) -> Image.Image:
    shot = shot.copy()
    for box in IPHONE_AD_SLOTS:
        patch = clean.crop(box)
        if dimmed:
            # Only the top slot is visible behind a sheet; match the sheet's dimming.
            ref = (60, 760)
            f = sum(shot.getpixel(ref)) / max(1, sum(clean.getpixel(ref)))
            patch = patch.point(lambda v: int(v * f))
            if box[1] > 2000:
                continue
        shot.paste(patch, box[:2])
    return shot


def rounded(img: Image.Image, radius: int) -> Image.Image:
    mask = Image.new("L", img.size, 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, *img.size), radius, fill=255)
    out = img.convert("RGBA")
    out.putalpha(mask)
    return out


def compose(canvas: tuple[int, int], shot: Image.Image, title: str, sub: str, footer: str) -> Image.Image:
    cw, ch = canvas
    bg = cover(Image.open(ROOT / "src" / "bg-indigo-01.png").convert("RGB"), canvas)
    bg = bg.filter(ImageFilter.GaussianBlur(6))
    shade = Image.new("RGB", canvas, (6, 12, 28))
    bg = Image.blend(bg, shade, 0.55)

    pad = round(cw * 0.07)
    d = ImageDraw.Draw(bg)
    d.text((pad, round(ch * 0.035)), "BOKKI Encoder", font=font(round(cw * 0.032), True), fill=(120, 205, 235))
    d.text((pad, round(ch * 0.062)), title, font=font(round(cw * 0.066), True), fill=(255, 255, 255))
    d.text((pad, round(ch * 0.062) + round(cw * 0.098)), sub, font=font(round(cw * 0.036), False),
           fill=(205, 220, 235))
    d.text((pad, ch - round(ch * 0.03)), footer, font=font(round(cw * 0.028), False), fill=(170, 190, 210))

    top = round(ch * 0.175)
    avail_h = ch - top - round(ch * 0.05)
    scale = avail_h / shot.height
    w, h = round(shot.width * scale), round(shot.height * scale)
    frame = rounded(shot.resize((w, h), Image.LANCZOS), round(w * 0.07))
    x = (cw - w) // 2
    shadow = Image.new("RGBA", canvas, (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle((x, top + 20, x + w, top + h + 20), round(w * 0.07), fill=(0, 0, 0, 150))
    bg = Image.alpha_composite(bg.convert("RGBA"), shadow.filter(ImageFilter.GaussianBlur(28)))
    bg.alpha_composite(frame, (x, top))
    return bg.convert("RGB")  # App Store rejects alpha channels


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--device", choices=["iphone"], default="iphone")
    args = ap.parse_args()
    out = ROOT / "out"
    out.mkdir(exist_ok=True)
    clean = Image.open(ROOT / "captures" / "shot0-empty.png").convert("RGB")
    for i, (cap, kt, ks, et, es, dim) in enumerate(IPHONE_SCREENS, 1):
        shot = Image.open(ROOT / "captures" / f"{cap}.png").convert("RGB")
        if cap not in ("shot0-empty", "shot5-folder"):
            shot = patch_ads(shot, clean, dim)
        for loc, t, s in (("ko", kt, ks), ("en-US", et, es)):
            img = compose((1242, 2688), shot, t, s, "HEVC · MP4 / MOV")
            path = out / f"iphone-{loc}-{i:02d}.png"
            img.save(path)
            print(path.name, img.size)


if __name__ == "__main__":
    main()
