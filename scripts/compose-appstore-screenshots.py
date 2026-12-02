#!/usr/bin/env python3
"""Compose the 1.1.15 App Store screenshots (new UI, Stars and Unlimited) for all 18 locales.

    python3 scripts/compose-appstore-screenshots.py                 # iPhone 6.5", every locale
    python3 scripts/compose-appstore-screenshots.py --locale ko en-US
    python3 scripts/compose-appstore-screenshots.py --device ipad

Inputs: design/appstore/bokki/captures2/<device>/ (simulator captures, English UI) and
scripts/appstore-captions.py (one title and subtitle per screen per locale).
Output: design/appstore/bokki/out2/<locale>/<device>-NN.png (iphone 1242x2688, ipad 2064x2752) (RGB, no alpha).

The captures show a live AdMob test banner. The app's own unloaded "Advertisement" slot
(captures2/<device>/empty-clean.png, taken before the ad fills) is pasted over those rectangles.
Screens, in order: list, select, output settings, preview player, Unlimited (gold) home, cut editor.
"""

from __future__ import annotations

import argparse
import importlib.util
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent.parent / "design" / "appstore" / "bokki"
# device -> canvas size, capture names in screen order, ad-slot geometry and frame corner radius factor.
# slots: name -> (clean source box, [paste positions]); a screen listed in "dimmed" shows its top slot dimmed.
DEVICES = {
    "iphone": dict(
        size=(1242, 2688), radius=0.07, ref=(60, 760),
        names=["s1-list", "s2-selected", "s3-settings", "s4-preview", "s5-pro", "s6-cut"],
        clean_box=(148, 310, 1092, 472),
        slots={"s1-list": [(148, 310), (148, 2395)], "s2-selected": [(148, 310), (148, 2395)],
               "s3-settings": [(148, 310)]},
        dimmed={"s3-settings"},
    ),
    "ipad": dict(
        size=(2064, 2752), radius=0.035, ref=(60, 1000),
        names=["p1-list", "p2-selected", "p3-settings", "p4-preview", "p5-pro", "p6-cut"],
        clean_box=(712, 194, 1352, 294),
        slots={"p1-list": [(712, 194), (712, 2590)], "p2-selected": [(712, 194), (712, 2590)],
               "p3-settings": [(712, 194)], "p4-preview": [(712, 15)]},
        dimmed={"p3-settings"},
    ),
}
FOOTER = "HEVC · MP4 / MOV"

SF = "/System/Library/Fonts/SFNS.ttf"
PINGFANG = ("/System/Library/AssetsV2/com_apple_MobileAsset_Font8/"
            "86ba2c91f017a3749571a82f2c6d890ac7ffb2fb.asset/AssetData/PingFang.ttc")

# locale -> (path, variation/face selectors for bold and regular, text direction, language tag)
FONTS = {
    "default": dict(path=SF, bold=("axes", 700), reg=("axes", 400)),
    "ko": dict(path="/System/Library/Fonts/AppleSDGothicNeo.ttc", bold=("index", 6), reg=("index", 0)),
    "ja": dict(path="/System/Library/Fonts/ヒラギノ角ゴシック W6.ttc", bold=("index", 0),
               reg=("path", "/System/Library/Fonts/ヒラギノ角ゴシック W3.ttc")),
    "zh-Hans": dict(path=PINGFANG, bold=("style", "PingFang SC", "Semibold"), reg=("style", "PingFang SC", "Regular")),
    "zh-Hant": dict(path=PINGFANG, bold=("style", "PingFang TC", "Semibold"), reg=("style", "PingFang TC", "Regular")),
    # SF Arabic has no Latin letters, so a subtitle with "MP4 أو MOV" drew empty boxes; Arial has both.
    "ar-SA": dict(path="/System/Library/Fonts/SFArabic.ttf", bold=("name", "Bold"),
                  reg=("path", "/System/Library/Fonts/Supplemental/Arial.ttf"), rtl=True, lang="ar"),
    "hi": dict(path="/System/Library/Fonts/Kohinoor.ttc", bold=("index", 3), reg=("index", 0), lang="hi"),
    "th": dict(path="/System/Library/Fonts/Supplemental/SukhumvitSet.ttc", bold=("index", 5), reg=("index", 2),
               lang="th"),
}


def load_captions() -> dict:
    spec = importlib.util.spec_from_file_location("captions", Path(__file__).with_name("appstore-captions.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.CAPTIONS


def make_font(locale: str, size: int, bold: bool) -> ImageFont.FreeTypeFont:
    cfg = FONTS.get(locale, FONTS["default"])
    kind = cfg["bold" if bold else "reg"]
    path = cfg["path"]
    if kind[0] == "path":
        path = kind[1]
    f = ImageFont.truetype(path, size, index=kind[1] if kind[0] == "index" else 0,
                           layout_engine=ImageFont.Layout.RAQM)
    if kind[0] == "axes":
        # SF axes: width, optical size, grade, weight
        f.set_variation_by_axes([100, 96, 400, kind[1]])
    elif kind[0] == "name":
        f.set_variation_by_name(kind[1])
    elif kind[0] == "style":
        for i in range(60):
            try:
                cand = ImageFont.truetype(path, size, index=i, layout_engine=ImageFont.Layout.RAQM)
            except Exception:
                break
            if cand.getname() == (kind[1], kind[2]):
                return cand
    return f


def text_width(draw: ImageDraw.ImageDraw, text: str, font: ImageFont.FreeTypeFont, cfg: dict) -> int:
    box = draw.textbbox((0, 0), text, font=font, direction="rtl" if cfg.get("rtl") else None,
                        language=cfg.get("lang"))
    return box[2] - box[0]


def wrap(draw, text, font, cfg, max_w) -> list[str]:
    if " " not in text.strip() or text_width(draw, text, font, cfg) <= max_w:
        return [text]
    words, lines, cur = text.split(" "), [], ""
    for w in words:
        trial = (cur + " " + w).strip()
        if text_width(draw, trial, font, cfg) <= max_w or not cur:
            cur = trial
        else:
            lines.append(cur)
            cur = w
    lines.append(cur)
    return lines


def cover(img: Image.Image, size: tuple[int, int]) -> Image.Image:
    w, h = size
    scale = max(w / img.width, h / img.height)
    img = img.resize((round(img.width * scale), round(img.height * scale)), Image.LANCZOS)
    left, top = (img.width - w) // 2, (img.height - h) // 2
    return img.crop((left, top, left + w, top + h))


def rounded(img: Image.Image, radius: int) -> Image.Image:
    mask = Image.new("L", img.size, 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, *img.size), radius, fill=255)
    out = img.convert("RGBA")
    out.putalpha(mask)
    return out


def patch_ads(shot: Image.Image, clean: Image.Image, dev: dict, name: str) -> Image.Image:
    """Paste the app's unloaded "Advertisement" slot over the live test banners."""
    shot = shot.copy()
    patch = clean.crop(dev["clean_box"])
    if name in dev["dimmed"]:
        f = sum(shot.getpixel(dev["ref"])) / max(1, sum(clean.getpixel(dev["ref"])))
        patch = patch.point(lambda v: int(v * f))
    for pos in dev["slots"].get(name, []):
        shot.paste(patch, pos)
    return shot


def compose(canvas: tuple[int, int], shot: Image.Image, title: str, sub: str, locale: str, radius: float) -> Image.Image:
    cw, ch = canvas
    cfg = FONTS.get(locale, FONTS["default"])
    rtl = bool(cfg.get("rtl"))
    bg = cover(Image.open(ROOT / "src" / "bg-indigo-01.png").convert("RGB"), canvas).filter(ImageFilter.GaussianBlur(6))
    bg = Image.blend(bg, Image.new("RGB", canvas, (6, 12, 28)), 0.55)
    d = ImageDraw.Draw(bg)

    pad = round(cw * 0.07)
    max_w = cw - 2 * pad

    def place(text, font, y, fill):
        for line in text:
            w = text_width(d, line, font, cfg)
            x = cw - pad - w if rtl else pad
            d.text((x, y), line, font=font, fill=fill, direction="rtl" if rtl else None, language=cfg.get("lang"))
            y += round(font.size * 1.22)
        return y

    brand_font = make_font("default", round(cw * 0.032), True)
    brand = "BOKKI Encoder"
    bw = text_width(d, brand, brand_font, FONTS["default"])
    d.text((cw - pad - bw if rtl else pad, round(ch * 0.035)), brand, font=brand_font, fill=(120, 205, 235))

    size = round(cw * 0.066)
    tfont = make_font(locale, size, True)
    while text_width(d, title, tfont, cfg) > max_w and size > round(cw * 0.046):
        size -= 2
        tfont = make_font(locale, size, True)
    tlines = wrap(d, title, tfont, cfg, max_w)
    y = place(tlines, tfont, round(ch * 0.062), (255, 255, 255))

    ssize = round(cw * 0.036)
    sfont = make_font(locale, ssize, False)
    while text_width(d, sub, sfont, cfg) > max_w and ssize > round(cw * 0.028):
        ssize -= 1
        sfont = make_font(locale, ssize, False)
    slines = wrap(d, sub, sfont, cfg, max_w)
    y = place(slines, sfont, y + round(cw * 0.012), (205, 220, 235))

    footer_font = make_font("default", round(cw * 0.028), False)
    fw = text_width(d, FOOTER, footer_font, FONTS["default"])
    d.text((cw - pad - fw if rtl else pad, ch - round(ch * 0.03)), FOOTER, font=footer_font, fill=(170, 190, 210))

    top = max(round(ch * 0.175), y + round(ch * 0.012))
    avail_h = ch - top - round(ch * 0.05)
    scale = avail_h / shot.height
    w, h = round(shot.width * scale), round(shot.height * scale)
    frame = rounded(shot.resize((w, h), Image.LANCZOS), round(w * radius))
    x = (cw - w) // 2
    shadow = Image.new("RGBA", canvas, (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle((x, top + 20, x + w, top + h + 20), round(w * radius), fill=(0, 0, 0, 150))
    out = Image.alpha_composite(bg.convert("RGBA"), shadow.filter(ImageFilter.GaussianBlur(28)))
    out.alpha_composite(frame, (x, top))
    return out.convert("RGB")  # App Store rejects alpha channels


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--device", choices=list(DEVICES), default="iphone")
    ap.add_argument("--locale", nargs="*")
    args = ap.parse_args()
    captions = load_captions()
    locales = args.locale or list(captions)
    dev = DEVICES[args.device]
    cap_dir = ROOT / "captures2" / args.device
    clean = Image.open(cap_dir / "empty-clean.png").convert("RGB")
    for locale in locales:
        out_dir = ROOT / "out2" / locale
        out_dir.mkdir(parents=True, exist_ok=True)
        for i, name in enumerate(dev["names"]):
            shot = Image.open(cap_dir / f"{name}.png").convert("RGB")
            shot = patch_ads(shot, clean, dev, name)
            title, sub = captions[locale][i]
            img = compose(dev["size"], shot, title, sub, locale, dev["radius"])
            path = out_dir / f"{args.device}-{i + 1:02d}.png"
            img.save(path)
        print(locale, "ok")


if __name__ == "__main__":
    main()
