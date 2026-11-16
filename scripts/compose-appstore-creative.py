#!/usr/bin/env python3
"""Universal App Store creative (product page header + search results), 5244x2950.

A large video frame becomes a small one (convert and compress, one idea), with a localized tagline.
No app icon or name: the App Store shows both right beside these assets. Key content stays inside
x 1600-3650, y 450-1800, the area that survives both the iPhone header crop and the search crop.

    python3 scripts/compose-appstore-creative.py <out-dir> [locale ...]

Frames come from design/appstore/bokki/src/clips (ffmpeg extracts one per clip, 2 s in).
"""
import subprocess
import sys
import tempfile
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

W, H = 5244, 2950
CX = W // 2
ROOT = Path(__file__).resolve().parent.parent / "design"
CLIPS = ROOT / "appstore" / "bokki" / "src" / "clips"
FRAMES = Path(tempfile.mkdtemp(prefix="creative-frames-"))
OUT = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("creative-out")


def extract_frames():
    for i in range(1, 5):
        subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-ss", "2", "-i", str(CLIPS / f"Coastal Walk {i}.mp4"),
                        "-frames:v", "1", str(FRAMES / f"c{i}.png")], check=True)

PINGFANG = "/System/Library/AssetsV2/com_apple_MobileAsset_Font8/86ba2c91f017a3749571a82f2c6d890ac7ffb2fb.asset/AssetData/PingFang.ttc"
LOCALES = {
    "en-US": ("Easy Video Convert & Compress", ("/System/Library/Fonts/SFNS.ttf", 0)),
    "ko": ("쉽고 빠른 동영상 변환과 압축", ("/System/Library/Fonts/AppleSDGothicNeo.ttc", 6)),
    "zh-Hans": ("轻松转换与压缩视频", (PINGFANG, 11)),
    "zh-Hant": ("輕鬆轉換與壓縮影片", (PINGFANG, 10)),
    "ja": ("動画をかんたん変換・圧縮", ("/System/Library/Fonts/ヒラギノ角ゴシック W6.ttc", 0)),
}
NAME_FONT = ("/System/Library/Fonts/SFNS.ttf", 0)

INK = (11, 10, 8)
INK2 = (22, 19, 14)
GOLD = (226, 181, 78)
GOLD_LIGHT = (244, 210, 122)
CREAM = (246, 239, 223)


def font(spec, size, weight=None):
    path, index = spec
    f = ImageFont.truetype(path, size, index=index)
    if weight is not None:
        try:
            # SF axes: Width, Optical Size, GRAD, Weight. Normal width, display optical size.
            f.set_variation_by_axes([100, 96, 400, weight])
        except Exception:
            pass
    return f


def background():
    bg = Image.new("RGB", (W, H), INK)
    grad = Image.linear_gradient("L").resize((W, H))
    bg = Image.composite(Image.new("RGB", (W, H), INK2), bg, grad)
    glow = Image.new("L", (W, H), 0)
    d = ImageDraw.Draw(glow)
    d.ellipse((CX - 1500, 1150 - 1000, CX + 1500, 1150 + 1000), fill=120)
    glow = glow.filter(ImageFilter.GaussianBlur(420))
    bg = Image.composite(Image.new("RGB", (W, H), (120, 90, 34)), bg, glow)
    return bg


def film_band(canvas, y, h):
    """A faint perforated film strip running behind the frames and the icon."""
    band = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    d = ImageDraw.Draw(band)
    d.rectangle((0, y - h // 2, W, y + h // 2), fill=(*GOLD, 22))
    hole_w, hole_h, gap = 46, 30, 96
    for row in (y - h // 2 + 34, y + h // 2 - 34 - hole_h):
        for x in range(30, W, gap):
            d.rounded_rectangle((x, row, x + hole_w, row + hole_h), 8, fill=(*GOLD, 40))
    canvas.alpha_composite(band)


def card(img_path, w, h, radius, border):
    src = Image.open(img_path).convert("RGB")
    scale = max(w / src.width, h / src.height)
    src = src.resize((round(src.width * scale), round(src.height * scale)), Image.LANCZOS)
    left, top = (src.width - w) // 2, (src.height - h) // 2
    src = src.crop((left, top, left + w, top + h)).convert("RGBA")
    mask = Image.new("L", (w, h), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, w - 1, h - 1), radius, fill=255)
    out = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    out.paste(src, (0, 0), mask)
    ImageDraw.Draw(out).rounded_rectangle((0, 0, w - 1, h - 1), radius, outline=(*GOLD, 200), width=border)
    return out


def place(canvas, im, cx, cy, angle=0.0, shadow=True, opacity=1.0):
    if angle:
        im = im.rotate(angle, resample=Image.BICUBIC, expand=True)
    if opacity < 1:
        a = im.getchannel("A").point(lambda v: int(v * opacity))
        im.putalpha(a)
    x, y = cx - im.width // 2, cy - im.height // 2
    if shadow:
        sh = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
        sh.paste((0, 0, 0, 170), (x + 30, y + 50), im.getchannel("A"))
        canvas.alpha_composite(sh.filter(ImageFilter.GaussianBlur(60)))
    canvas.alpha_composite(im, (x, y))


def icon(size):
    src = Image.open(ROOT / "appicon-proposals/A-gold-noir.png").convert("RGBA").resize((size, size), Image.LANCZOS)
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, size - 1, size - 1), int(size * 0.225), fill=255)
    out = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    out.paste(src, (0, 0), mask)
    ImageDraw.Draw(out).rounded_rectangle((0, 0, size - 1, size - 1), int(size * 0.225), outline=(*GOLD, 160), width=6)
    return out


def arrow(canvas, x0, x1, y):
    layer = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    for i, x in enumerate(range(x0, x1, 70)):
        a = int(70 + 150 * i / max(1, (x1 - x0) // 70))
        d.ellipse((x - 11, y - 11, x + 11, y + 11), fill=(*GOLD_LIGHT, a))
    canvas.alpha_composite(layer)


def centered_text(canvas, text, f, y, fill):
    d = ImageDraw.Draw(canvas)
    box = d.textbbox((0, 0), text, font=f)
    d.text((CX - (box[2] - box[0]) // 2 - box[0], y), text, font=f, fill=fill)


def chevrons(canvas, cx, cy, size):
    layer = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    step = int(size * 0.55)
    for i in range(3):
        x = cx - step + i * step
        a = 110 + 70 * i
        w = int(size * 0.16)
        pts = [(x - size // 2, cy - size), (x + size // 2, cy), (x - size // 2, cy + size)]
        d.line(pts, fill=(*GOLD_LIGHT, a), width=w, joint="curve")
    canvas.alpha_composite(layer.filter(ImageFilter.GaussianBlur(2)))


def render(locale, tagline, tag_font):
    # Both App Store crops (iPhone header, search result) keep roughly x 1600-3650, y 450-1800.
    canvas = background().convert("RGBA")
    band_y = 1080
    film_band(canvas, band_y, 1000)
    frames = [FRAMES / f"c{i}.png" for i in (1, 3, 2, 4)]

    # Decorative frames outside the safe area, seen only in the full 16:9 view.
    place(canvas, card(frames[1], 520, 690, 40, 7), 640, band_y + 30, angle=6, opacity=0.55)
    place(canvas, card(frames[3], 260, 345, 24, 5), 4650, band_y, angle=-4, opacity=0.55)

    # The idea, inside the safe area: a large video becomes a small one.
    place(canvas, card(frames[0], 600, 800, 46, 8), 1990, band_y, angle=-3)
    chevrons(canvas, 2650, band_y, 120)
    place(canvas, card(frames[2], 330, 440, 28, 6), 3300, band_y, angle=3)

    centered_text(canvas, tagline, font(tag_font, 112, 650), 1620, GOLD_LIGHT)

    OUT.mkdir(parents=True, exist_ok=True)
    path = OUT / f"creative-{locale}-5244x2950.png"
    canvas.convert("RGB").save(path, optimize=True)
    return path


if __name__ == "__main__":
    extract_frames()
    only = sys.argv[2:] or list(LOCALES)
    for loc in only:
        tag, f = LOCALES[loc]
        print(render(loc, tag, f))
