#!/usr/bin/env python3
"""Build app icon PNG exports, review sheets and the icon picker page.

Sources of truth: design/icons/<A|B|C|D>/*.svg (1024x1024, full-bleed square,
background and mark as separate groups where a background is present).
This script does not touch Assets.xcassets or any Xcode project file.

Local dependencies only: rsvg-convert (librsvg) and Pillow. No network.

Usage:
    python3 tools/build-app-icons.py            # PNGs + sheets + picker page
    python3 tools/build-app-icons.py --png      # 1024 PNGs + small preview PNGs only
    python3 tools/build-app-icons.py --sheets   # review sheets only
    python3 tools/build-app-icons.py --html     # picker page only
"""
from __future__ import annotations

import argparse
import html
import math
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
from pathlib import Path

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:  # pragma: no cover
    sys.exit("Pillow is required (python3 -m pip install Pillow); not installing automatically.")

ROOT = Path(__file__).resolve().parent.parent
SRC_DIR = ROOT / "design" / "icons"
ICON_OUT = ROOT / "build" / "icons"
PREVIEW_OUT = ROOT / "build" / "preview" / "icons"
SMALL_OUT = PREVIEW_OUT / "small"
PAGE_OUT = ROOT / "docs" / "prototype" / "app-icons.prototype.html"

FONT_PATH = "/System/Library/Fonts/Hiragino Sans GB.ttc"
FONT_REGULAR_INDEX = 0
FONT_BOLD_INDEX = 2

PAGE_BG = "#e8e9ed"
CARD_BG = "#ffffff"
INK = "#15171c"
INK_2 = "#62656e"
HAIRLINE = "#d9dbe1"

DIRECTIONS = {
    "A": {
        "name": "折扇",
        "idea": "一个轴心展开四片扇叶：从一处分流，是展开而不是散开。",
        "alts": [
            ("A1-pure-bw", "纯黑白"),
            ("A2-paper", "纸本"),
            ("A3-night", "夜航"),
            ("A4-cobalt", "钴蓝"),
            ("A5-four-colors", "四色"),
            ("A6-line-art", "线稿"),
            ("A7-inverse", "反白"),
            ("A8-folded", "折页"),
        ],
    },
    "B": {
        "name": "归流",
        "idea": "四条彩色支线从上方汇入一条暖白主干，四股并成一条隧道。",
        "alts": [
            ("B1-pure-bw", "纯黑白"),
            ("B2-paper-color", "纸本四色"),
            ("B3-night", "夜航"),
            ("B4-cobalt", "钴蓝"),
            ("B5-line-art", "线稿"),
            ("B6-tone-on-tone", "暗纹"),
            ("B7-tonal", "墨阶"),
            ("B8-celadon", "白瓷"),
        ],
    },
    "C": {
        "name": "汇流排",
        "idea": "一个整体向右分出四条长短错落的接线，像四路汇流排或分线器。",
        "alts": [
            ("C1-pure-bw", "纯黑白"),
            ("C2-night", "夜航"),
            ("C3-paper-color", "纸本四色"),
            ("C4-four-colors", "四色"),
            ("C5-cobalt", "钴蓝"),
            ("C6-oxblood", "酒红"),
            ("C7-line-art", "线稿"),
            ("C8-two-tone", "双色"),
        ],
    },
    "D": {
        "name": "漏斗",
        "idea": "四个入口在上方敞开，向下收束成一条短干，像漏斗也像管道入口。",
        "alts": [
            ("D1-pure-bw", "纯黑白"),
            ("D2-paper", "纸本"),
            ("D3-night", "夜航"),
            ("D4-four-colors", "四色"),
            ("D5-oxblood", "酒红"),
            ("D6-line-art", "线稿"),
            ("D7-inverse", "反白"),
            ("D8-halftone", "网点"),
        ],
    },
}
DIR_ORDER = ["A", "B", "C", "D"]
SMALL_SIZES = [(180, "60pt"), (120, "40pt"), (87, "29pt")]

PLACEHOLDERS = [
    ("#8fa392", '<circle cx="12" cy="12" r="5.5" fill="none" stroke="currentColor" stroke-width="1.8"/>'),
    ("#c2a079", '<path d="M7 9h10M7 12h10M7 15h7" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/>'),
    ("#8f97a8", '<rect x="6.5" y="6.5" width="11" height="11" rx="3" fill="none" stroke="currentColor" stroke-width="1.8"/>'),
    ("#ab8a86", '<path d="M12 6.5 17.5 12 12 17.5 6.5 12Z" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round"/>'),
    ("#7f9a94", '<path d="M12 7v10M7 12h10" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/>'),
    ("#b3a37e", '<path d="M6.5 12a5.5 5.5 0 0 1 11 0Z" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round"/>'),
    ("#9295a0", '<path d="M8 16 16 8M8 10.5 13.5 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/>'),
    ("#a78f7a", '<path d="M12 7 17 16H7Z" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round"/>'),
]


# --------------------------------------------------------------------------
# SVG -> PNG
# --------------------------------------------------------------------------

def tool(name: str) -> str:
    path = shutil.which(name)
    if not path:
        sys.exit(f"Missing local tool: {name}. Install it separately; this script does not install dependencies.")
    return path


def rsvg_render(svg_path: Path, size: int, out_png: Path) -> None:
    out_png.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [tool("rsvg-convert"), "-w", str(size), "-h", str(size), "-f", "png", str(svg_path), "-o", str(out_png)],
        check=True,
    )


def svg_files() -> list[tuple[str, str, Path]]:
    """Every SVG master as (direction, key, path)."""
    out = []
    for d in DIR_ORDER:
        folder = SRC_DIR / d
        if not folder.is_dir():
            sys.exit(f"Missing source folder: {folder}")
        for p in sorted(folder.glob("*.svg")):
            out.append((d, p.stem, p))
    return out


def build_pngs() -> None:
    ICON_OUT.mkdir(parents=True, exist_ok=True)
    SMALL_OUT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        tmpdir = Path(tmp)
        for d, key, src in svg_files():
            dst = ICON_OUT / d / f"{key}.png"
            raw = tmpdir / f"{d}-{key}.png"
            rsvg_render(src, 1024, raw)
            im = Image.open(raw)
            if key == "tinted":
                # Transparent grayscale mark; keep RGBA.
                im = im.convert("RGBA")
                alpha = im.getchannel("A")
                if alpha.getextrema()[0] != 0 or alpha.getextrema()[1] != 255:
                    sys.exit(f"{src} is not a clean transparent tinted source")
            else:
                # Everything else must be fully opaque.
                im = im.convert("RGB")
            dst.parent.mkdir(parents=True, exist_ok=True)
            im.save(dst, "PNG", optimize=True)
        # Preview-size PNGs rendered straight from the SVG at @3x pixels.
        for d in DIR_ORDER:
            for key in ("main", "dark"):
                for px, _pt in SMALL_SIZES:
                    rsvg_render(SRC_DIR / d / f"{key}.svg", px, SMALL_OUT / f"{d}-{key}-{px}.png")
    print(f"PNG: {len(svg_files())} x 1024px -> {ICON_OUT.relative_to(ROOT)}")
    print(f"PNG: small previews -> {SMALL_OUT.relative_to(ROOT)}")


# --------------------------------------------------------------------------
# Review sheets (Pillow)
# --------------------------------------------------------------------------

_ICON_CACHE: dict[tuple[str, int], Image.Image] = {}


def icon_rgba(svg_path: Path, size: int) -> Image.Image:
    key = (str(svg_path), size)
    if key not in _ICON_CACHE:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "i.png"
            rsvg_render(svg_path, size, out)
            _ICON_CACHE[key] = Image.open(out).convert("RGBA").copy()
    return _ICON_CACHE[key]


_SQUIRCLE_CACHE: dict[tuple[int, float], Image.Image] = {}


def squircle_polygon(size: int, n: float = 5.0, steps: int = 180) -> list[tuple[float, float]]:
    a = size / 2.0
    pts = []
    for i in range(steps):
        t = 2.0 * math.pi * i / steps
        c, s = math.cos(t), math.sin(t)
        x = a + a * math.copysign(abs(c) ** (2.0 / n), c)
        y = a + a * math.copysign(abs(s) ** (2.0 / n), s)
        pts.append((x, y))
    return pts


def squircle_mask(size: int, n: float = 5.0, ss: int = 4) -> Image.Image:
    key = (size, n)
    if key not in _SQUIRCLE_CACHE:
        big = size * ss
        im = Image.new("L", (big, big), 0)
        ImageDraw.Draw(im).polygon(squircle_polygon(big, n), fill=255)
        _SQUIRCLE_CACHE[key] = im.resize((size, size), Image.LANCZOS)
    return _SQUIRCLE_CACHE[key]


def squircle_path_data(box: float = 1024.0, n: float = 5.0, steps: int = 96) -> str:
    pts = squircle_polygon(int(box), n, steps)
    return "M" + " L".join(f"{x:.1f} {y:.1f}" for x, y in pts) + " Z"


def checker_tile(size: int, cell: int = 14) -> Image.Image:
    im = Image.new("RGBA", (size, size), (75, 77, 83, 255))
    px = im.load()
    for y in range(size):
        for x in range(size):
            if ((x // cell) + (y // cell)) % 2 == 0:
                px[x, y] = (90, 92, 99, 255)
    return im


def icon_tile_image(svg_path: Path, size: int, checker: bool = False) -> tuple[Image.Image, Image.Image]:
    im = icon_rgba(svg_path, size)
    if checker:
        base = checker_tile(size, max(4, round(size / 8)))
        base.alpha_composite(im)
        im = base
    return im.convert("RGB"), squircle_mask(size)


def put_icon(canvas: Image.Image, svg_path: Path, size: int, xy: tuple[int, int], checker: bool = False) -> None:
    im, mask = icon_tile_image(svg_path, size, checker)
    canvas.paste(im, xy, mask)


def font(size: int, bold: bool = False) -> ImageFont.FreeTypeFont:
    if not Path(FONT_PATH).exists():
        sys.exit(f"Font missing: {FONT_PATH}")
    return ImageFont.truetype(FONT_PATH, size, index=FONT_BOLD_INDEX if bold else FONT_REGULAR_INDEX)


def text_w(draw: ImageDraw.ImageDraw, text: str, fnt) -> float:
    return draw.textlength(text, font=fnt)


def wrap_lines(draw: ImageDraw.ImageDraw, text: str, fnt, max_w: float) -> list[str]:
    lines, cur = [], ""
    for ch in text:
        if ch == "\n":
            lines.append(cur)
            cur = ""
            continue
        if text_w(draw, cur + ch, fnt) > max_w and cur:
            lines.append(cur)
            cur = ch
        else:
            cur += ch
    if cur:
        lines.append(cur)
    return lines


def draw_text(draw, xy, text, fnt, fill=INK, anchor="la"):
    draw.text(xy, text, font=fnt, fill=fill, anchor=anchor)


def card(draw: ImageDraw.ImageDraw, box, radius=28, fill=CARD_BG, outline=None, width=1):
    draw.rounded_rectangle(box, radius=radius, fill=fill, outline=outline, width=width)


def build_overview() -> None:
    W = 2000
    margin = 56
    gap = 28
    col_w = (W - 2 * margin - 3 * gap) // 4
    card_top = 148
    card_h = 1044
    H = card_top + card_h + 56
    canvas = Image.new("RGB", (W, H), PAGE_BG)
    draw = ImageDraw.Draw(canvas)

    draw_text(draw, (margin, 44), "App 图标 · 四个方向总览", font(38, True))
    draw_text(
        draw,
        (margin, 100),
        "每个方向：主图标、8 款备选（App 内可切换）、29pt @3x 小图（87px）。",
        font(19),
        INK_2,
    )
    draw_text(draw, (W - margin, 68), "1024px 满版方图 · 页面展示用连续圆角", font(16), INK_2, anchor="ra")

    for i, d in enumerate(DIR_ORDER):
        meta = DIRECTIONS[d]
        x0 = margin + i * (col_w + gap)
        y0 = card_top
        card(draw, (x0, y0, x0 + col_w, y0 + card_h), radius=30, fill=CARD_BG, outline=HAIRLINE)
        inner_x = x0 + 24
        inner_w = col_w - 48

        draw_text(draw, (inner_x, y0 + 22), d, font(56, True))
        draw_text(draw, (inner_x + 64, y0 + 40), meta["name"], font(30, True))
        idea_f = font(17)
        lines = wrap_lines(draw, meta["idea"], idea_f, inner_w)[:2]
        for li, line in enumerate(lines):
            draw_text(draw, (inner_x, y0 + 96 + li * 25), line, idea_f, INK_2)

        main_size = 348
        main_x = x0 + (col_w - main_size) // 2
        main_y = y0 + 156
        put_icon(canvas, SRC_DIR / d / "main.svg", main_size, (main_x, main_y))
        draw_text(draw, (x0 + col_w // 2, main_y + main_size + 10), "主图标", font(15), INK_2, anchor="ma")

        div_y = y0 + 566
        draw.line([(inner_x, div_y), (inner_x + inner_w, div_y)], fill=HAIRLINE, width=2)
        draw_text(draw, (inner_x, div_y + 16), "备选 8 款", font(17, True))
        draw_text(draw, (inner_x + inner_w, div_y + 19), "同标 · 不同明暗 / 材质 / 线色", font(14), INK_2, anchor="ra")

        cell_gap = 10
        cell_w = (inner_w - 3 * cell_gap) / 4
        alt_size = 84
        alts_top = div_y + 52
        for j, (stem, label) in enumerate(meta["alts"]):
            row, col = divmod(j, 4)
            cx = inner_x + col * (cell_w + cell_gap) + cell_w / 2
            iy = alts_top + row * 124
            put_icon(canvas, SRC_DIR / d / f"{stem}.svg", alt_size, (int(round(cx - alt_size / 2)), int(iy)))
            draw_text(draw, (cx, iy + alt_size + 7), f"{stem[:2]} {label}", font(13), INK, anchor="ma")

        div2_y = alts_top + 2 * 124 + 2
        draw.line([(inner_x, div2_y), (inner_x + inner_w, div2_y)], fill=HAIRLINE, width=2)
        draw_text(draw, (inner_x, div2_y + 16), "29pt · @3x（87px）", font(16, True))
        small_y = div2_y + 52
        put_icon(canvas, SRC_DIR / d / "main.svg", 87, (inner_x, small_y))
        tx = inner_x + 87 + 26
        draw_text(draw, (tx, small_y + 12), "87px · 实际像素", font(15), INK_2)
        draw_text(draw, (tx, small_y + 38), "主图标缩到 29pt 仍可分辨", font(15), INK_2)

    canvas.save(PREVIEW_OUT / "overview.png", "PNG", optimize=True)
    print(f"Sheet: {PREVIEW_OUT / 'overview.png'}")


def build_direction_sheets() -> None:
    W, H = 1600, 920
    margin = 64
    for d in DIR_ORDER:
        meta = DIRECTIONS[d]
        canvas = Image.new("RGB", (W, H), PAGE_BG)
        draw = ImageDraw.Draw(canvas)
        card(draw, (margin - 24, margin - 28, W - margin + 24, H - margin + 20), radius=32, fill=CARD_BG, outline=HAIRLINE)

        draw_text(draw, (margin, 50), f"{d} · {meta['name']}", font(48, True))
        draw_text(draw, (margin, 118), meta["idea"], font(21), INK_2)

        # Appearance row
        row_y = 178
        main_size = 372
        put_icon(canvas, SRC_DIR / d / "main.svg", main_size, (margin, row_y))
        draw_text(draw, (margin, row_y + main_size + 12), "主图标", font(17), INK_2)

        x = margin + main_size + 46
        dark_size = 238
        put_icon(canvas, SRC_DIR / d / "dark.svg", dark_size, (x, row_y + 12))
        draw_text(draw, (x, row_y + dark_size + 26), "深色版（系统 dark）", font(16), INK_2)
        x += dark_size + 36
        put_icon(canvas, SRC_DIR / d / "tinted.svg", dark_size, (x, row_y + 12), checker=True)
        draw_text(draw, (x, row_y + dark_size + 26), "tinted（灰度 · 透明底）", font(16), INK_2)

        # Small sizes, bottom-aligned to the dark/tinted row
        x = x + dark_size + 48
        base_y = row_y + 12 + dark_size
        draw_text(draw, (x, base_y - 232 - 8), "小尺寸 @3x", font(16, True))
        sx = x
        for px, label in [(180, "60pt"), (120, "40pt"), (87, "29pt")]:
            put_icon(canvas, SRC_DIR / d / "main.svg", px, (sx, base_y - px))
            draw_text(draw, (sx + px / 2, base_y + 10), f"{label} · {px}px", font(14), INK_2, anchor="ma")
            sx += px + 22

        draw.line([(margin, 612), (W - margin, 612)], fill=HAIRLINE, width=2)
        draw_text(draw, (margin, 632), "备选 8 款", font(22, True))
        alt_size = 150
        gap = (W - 2 * margin - 8 * alt_size) / 7
        for j, (stem, label) in enumerate(meta["alts"]):
            ax = int(round(margin + j * (alt_size + gap)))
            ay = 680
            put_icon(canvas, SRC_DIR / d / f"{stem}.svg", alt_size, (ax, ay))
            draw_text(draw, (ax + alt_size / 2, ay + alt_size + 12), f"{stem[:2]} {label}", font(18), INK, anchor="ma")

        out = PREVIEW_OUT / f"{d}.png"
        canvas.save(out, "PNG", optimize=True)
        print(f"Sheet: {out}")


# --------------------------------------------------------------------------
# B final review sheets (light / dark home-screen backgrounds) + size matrix
# --------------------------------------------------------------------------

B_VARIANTS = [
    ("main", "B 主图标"),
    ("dark", "B 深色版"),
    ("tinted", "B tinted"),
] + [(stem, f"{stem.split('-')[0]} {label}") for stem, label in DIRECTIONS["B"]["alts"]]


def _hex(c: str) -> tuple[int, int, int]:
    c = c.lstrip("#")
    return tuple(int(c[i:i + 2], 16) for i in (0, 2, 4))


def wallpaper_image(w: int, h: int, mode: str) -> Image.Image:
    stops = (
        [(0.0, _hex("#f3e8d6")), (0.5, _hex("#d9e2d8")), (1.0, _hex("#e9ccb5"))]
        if mode == "light"
        else [(0.0, _hex("#151b20")), (0.5, _hex("#252b2f")), (1.0, _hex("#1e1714"))]
    )
    img = Image.new("RGB", (w, h))
    draw = ImageDraw.Draw(img)
    for y in range(h):
        t = y / max(1, h - 1)
        if t <= stops[1][0]:
            u = t / stops[1][0]
            a, b = stops[0][1], stops[1][1]
        else:
            u = (t - stops[1][0]) / (1.0 - stops[1][0])
            a, b = stops[1][1], stops[2][1]
        c = tuple(int(round(a[i] + (b[i] - a[i]) * u)) for i in range(3))
        draw.line([(0, y), (w, y)], fill=c)
    # soft side light, no banding
    overlay = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    od = ImageDraw.Draw(overlay)
    for x in range(w):
        t = x / max(1, w - 1)
        if mode == "light":
            alpha = int(round(46 * (1.0 - t) ** 2))
            col = (255, 252, 244, alpha)
        else:
            alpha = int(round(26 * t ** 2))
            col = (160, 180, 190, alpha)
        od.line([(x, 0), (x, h)], fill=col)
    img = Image.alpha_composite(img.convert("RGBA"), overlay).convert("RGB")
    return img


def build_b_final_sheets() -> None:
    W, H = 1800, 1100
    light_bg = wallpaper_image(W, H, "light")
    dark_bg = wallpaper_image(W, H, "dark")
    for mode, bg in (("light", light_bg), ("dark", dark_bg)):
        canvas = bg.copy()
        draw = ImageDraw.Draw(canvas)
        ink = "#1c1e22" if mode == "light" else "#f2f4f6"
        muted = "#4d535a" if mode == "light" else "#b8bfc7"

        draw_text(draw, (56, 38), "Wayknot · B 归流", font(42, True), ink)
        draw_text(
            draw,
            (56, 94),
            f"主图标 + 8 款备选 + 小尺寸对比 · {'浅色' if mode == 'light' else '深色'}主屏背景",
            font(19),
            muted,
        )
        draw_text(draw, (W - 56, 64), "每个图标标编号 · 连续圆角仅作展示", font(15), muted, anchor="ra")

        # 1) main + system appearances + main small sizes
        draw_text(draw, (56, 132), "主图标与系统外观", font(22, True), ink)
        draw_text(draw, (770, 136), "小尺寸 · 主图标（2x / 3x）", font(19, True), ink)
        base_y = 410
        main_size = 240
        put_icon(canvas, SRC_DIR / "B" / "main.svg", main_size, (56, base_y - main_size))
        draw_text(draw, (56 + main_size / 2, base_y + 10), "B 主图标", font(16), ink, anchor="ma")

        dark_size = 188
        dx = 330
        put_icon(canvas, SRC_DIR / "B" / "dark.svg", dark_size, (dx, base_y - dark_size))
        draw_text(draw, (dx + dark_size / 2, base_y + 10), "深色版 dark", font(15), muted, anchor="ma")
        tx = 544
        put_icon(canvas, SRC_DIR / "B" / "tinted.svg", dark_size, (tx, base_y - dark_size), checker=True)
        draw_text(draw, (tx + dark_size / 2, base_y + 10), "tinted · 透明底", font(15), muted, anchor="ma")

        size_specs = [(120, "60pt @2x", "120px"), (180, "60pt @3x", "180px"),
                      (80, "40pt @2x", "80px"), (120, "40pt @3x", "120px"),
                      (58, "29pt @2x", "58px"), (87, "29pt @3x", "87px")]
        cell_x, cell_w = 770, 161
        for i, (sz, l1, l2) in enumerate(size_specs):
            cx = cell_x + i * cell_w
            put_icon(canvas, SRC_DIR / "B" / "main.svg", sz, (int(cx + (cell_w - sz) / 2), base_y - sz))
            draw_text(draw, (cx + cell_w / 2, base_y + 12), l1, font(13), muted, anchor="ma")
            draw_text(draw, (cx + cell_w / 2, base_y + 30), l2, font(13), ink, anchor="ma")

        rule = "#b9b7ae" if mode == "light" else "#5d646b"
        draw.line([(56, 462), (W - 56, 462)], fill=rule, width=2)

        # 2) eight alternates
        draw_text(draw, (56, 486), "备选 8 款", font(22, True), ink)
        draw_text(draw, (W - 56, 494), "同一标志：变明暗 / 线色 / 材质", font(14), muted, anchor="ra")
        alt_size = 160
        gap = (W - 112 - 8 * alt_size) / 7
        for j, (stem, label) in enumerate(DIRECTIONS["B"]["alts"]):
            ax = int(round(56 + j * (alt_size + gap)))
            ay = 534
            put_icon(canvas, SRC_DIR / "B" / f"{stem}.svg", alt_size, (ax, ay))
            draw_text(draw, (ax + alt_size / 2, ay + alt_size + 12), f"{stem.split('-')[0]} {label}", font(17), ink, anchor="ma")

        draw.line([(56, 752), (W - 56, 752)], fill=rule, width=2)

        # 3) all variants at 29pt @2x and @3x
        draw_text(draw, (56, 776), "小尺寸 · 全部版本", font(22, True), ink)
        draw_text(draw, (W - 56, 784), "29pt @2x = 58px · 29pt @3x = 87px", font(14), muted, anchor="ra")
        cols_x, cols_w = 176, (W - 56 - 176) / len(B_VARIANTS)
        for row_i, (sz, title, yy) in enumerate([(58, "29pt @2x · 58px", 836), (87, "29pt @3x · 87px", 938)]):
            draw_text(draw, (56, yy + sz / 2 - 10), title.split(" · ")[0], font(15, True), ink)
            draw_text(draw, (56, yy + sz / 2 + 8), title.split(" · ")[1], font(13), muted)
            for ci, (stem, label) in enumerate(B_VARIANTS):
                cx = cols_x + ci * cols_w + cols_w / 2
                put_icon(canvas, SRC_DIR / "B" / f"{stem}.svg", sz, (int(round(cx - sz / 2)), yy), checker=(stem == "tinted"))
                tag = "B 主" if stem == "main" else "B 深" if stem == "dark" else "tinted" if stem == "tinted" else stem.split("-")[0]
                draw_text(draw, (cx, yy + sz + 6), tag, font(12.5), muted, anchor="ma")

        out = PREVIEW_OUT / f"B-final-{mode}.png"
        canvas.save(out, "PNG", optimize=True)
        print(f"Sheet: {out}")


ORIGINAL_B_MAIN_SVG = '''<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
  <g id="background"><rect x="0" y="0" width="1024" height="1024" fill="#14161b"/></g>
  <g id="mark">
    <path d="M224 -160 V400 C224 560 360 610 460 690" fill="none" stroke="#16ad90" stroke-width="116" stroke-linecap="round"/>
    <path d="M800 -160 V400 C800 560 664 610 564 690" fill="none" stroke="#eeb63c" stroke-width="116" stroke-linecap="round"/>
    <path d="M416 -160 V380 C416 520 470 540 492 660" fill="none" stroke="#907bf2" stroke-width="116" stroke-linecap="round"/>
    <path d="M608 -160 V380 C608 520 554 540 532 660" fill="none" stroke="#f0744c" stroke-width="116" stroke-linecap="round"/>
    <rect x="414" y="610" width="196" height="620" rx="98" fill="#f4efe3"/>
  </g>
</svg>
'''  # design/icons/B/main.svg at commit 0a497d6 (user-picked four-strand B)


def build_b_compare() -> None:
    W, H = 1440, 950
    canvas = Image.new("RGB", (W, H), PAGE_BG)
    draw = ImageDraw.Draw(canvas)
    draw_text(draw, (64, 34), "Wayknot · B 归流 · 原版 vs 新版", font(36, True))
    draw_text(draw, (64, 86), "左：0a497d6 用户选中的四股原版 · 右：本次细修版 · 各含放大图、60pt @3x（180px）、29pt @3x（87px）", font(17), INK_2)
    with tempfile.TemporaryDirectory() as tmp:
        orig_svg = Path(tmp) / "orig.svg"
        orig_svg.write_text(ORIGINAL_B_MAIN_SVG, encoding="utf-8")
        new_svg = SRC_DIR / "B" / "main.svg"
        col_w = 616
        cols = [(84, "原版 B（0a497d6）", orig_svg), (84 + col_w + 40, "新版 B（本次）", new_svg)]
        for mode, row_y in (("light", 146), ("dark", 538)):
            strip_w, strip_h = W - 80, 366
            strip = wallpaper_image(strip_w, strip_h, mode)
            mask = Image.new("L", (strip_w, strip_h), 0)
            ImageDraw.Draw(mask).rounded_rectangle((0, 0, strip_w - 1, strip_h - 1), radius=28, fill=255)
            canvas.paste(strip, (40, row_y), mask)
            ink = "#1c1e22" if mode == "light" else "#f2f4f6"
            muted = "#4d535a" if mode == "light" else "#b8bfc7"
            draw_text(draw, (84, row_y + 22), f"{'浅色' if mode == 'light' else '深色'}主屏背景", font(20, True), ink)
            for col_x, title, svg_path in cols:
                draw_text(draw, (col_x, row_y + 58), title, font(17, True), ink)
                put_icon(canvas, svg_path, 206, (col_x, row_y + 88))
                draw_text(draw, (col_x + 103, row_y + 306), "放大 206px", font(13), muted, anchor="ma")
                sx = col_x + 236
                put_icon(canvas, svg_path, 180, (sx, row_y + 114))
                draw_text(draw, (sx + 90, row_y + 306), "60pt @3x · 180px", font(13), muted, anchor="ma")
                sx2 = sx + 180 + 34
                put_icon(canvas, svg_path, 87, (sx2, row_y + 207))
                draw_text(draw, (sx2 + 43.5, row_y + 306), "29pt @3x · 87px", font(13), muted, anchor="ma")
    out = PREVIEW_OUT / "B-compare.png"
    canvas.save(out, "PNG", optimize=True)
    print(f"Sheet: {out}")


def build_b_size_matrix() -> None:
    W = 1520
    col_specs = [(58, "29pt @2x", "58px"), (87, "29pt @3x", "87px"),
                 (80, "40pt @2x", "80px"), (120, "40pt @3x", "120px"),
                 (120, "60pt @2x", "120px"), (180, "60pt @3x", "180px")]
    label_w = 190
    col_w = (W - 112 - label_w) / len(col_specs)
    row_h = 204
    top = 150
    H = top + row_h * len(B_VARIANTS) + 24
    canvas = Image.new("RGB", (W, H), "#e8e9ed")
    draw = ImageDraw.Draw(canvas)
    draw_text(draw, (56, 30), "B 归流 · 全版本小尺寸矩阵", font(30, True), INK)
    draw_text(draw, (56, 68), "每格按目标像素直接由 SVG 渲染：29 / 40 / 60pt 的 @2x 与 @3x。", font(15), INK_2)
    for ci, (sz, l1, l2) in enumerate(col_specs):
        cx = 56 + label_w + ci * col_w + col_w / 2
        draw_text(draw, (cx, 98), l1, font(13), INK_2, anchor="ma")
        draw_text(draw, (cx, 116), l2, font(13, True), INK, anchor="ma")
    for ri, (stem, label) in enumerate(B_VARIANTS):
        ry = top + ri * row_h
        if ri % 2 == 0:
            draw.rectangle([(56, ry + 6), (W - 56, ry + row_h - 6)], fill="#f4f4f6")
        draw_text(draw, (72, ry + row_h / 2 - 12), label, font(17, True), INK)
        for ci, (sz, _l1, _l2) in enumerate(col_specs):
            cx = 56 + label_w + ci * col_w + col_w / 2
            put_icon(canvas, SRC_DIR / "B" / f"{stem}.svg", sz, (int(round(cx - sz / 2)), int(ry + (row_h - sz) / 2)), checker=(stem == "tinted"))
    out = PREVIEW_OUT / "B-size-matrix.png"
    canvas.save(out, "PNG", optimize=True)
    print(f"Matrix: {out}")


# --------------------------------------------------------------------------
# Picker page (single offline HTML)
# --------------------------------------------------------------------------

SVG_OPEN_RE = re.compile(r"<svg\b[^>]*>", re.S)


def load_svg_parts(path: Path) -> tuple[str, str]:
    raw = path.read_text(encoding="utf-8")
    defs = "".join(re.findall(r"<defs>.*?</defs>", raw, flags=re.S))
    body = re.sub(r"<defs>.*?</defs>", "", raw, flags=re.S)
    body = re.sub(r"^.*?<svg\b[^>]*>", "", body, flags=re.S)
    body = re.sub(r"</svg>\s*$", "", body, flags=re.S)
    body = body.replace(' id="background"', "").replace(' id="mark"', "")
    body = re.sub(r">\s+<", "><", body).strip()
    return defs, body


def squircle_css_uri() -> str:
    path = squircle_path_data(1024.0, 5.0, 96)
    svg = (
        "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 1024 1024'>"
        f"<path fill='#000' d='{path}'/></svg>"
    )
    return "data:image/svg+xml," + urllib.parse.quote(svg, safe="")


def build_html() -> None:
    symbols: dict[str, str] = {}
    global_defs: list[str] = []
    for d, key, path in svg_files():
        defs, body = load_svg_parts(path)
        if defs:
            global_defs.append(defs)
        symbols[f"ic-{d}-{key}"] = body

    # Unwrap <defs>...</defs> into one global defs block.
    defs_inner = "\n".join(re.sub(r"</?defs>", "", x) for x in global_defs)

    # ---- helpers producing small HTML fragments ----
    def tile(symbol: str, cls: str = "", w: str = "", label: str = "") -> str:
        style = f' style="--w:{w}"' if w else ""
        aria = f' role="img" aria-label="{html.escape(label)}"' if label else ' aria-hidden="true"'
        return (
            f'<div class="tile {cls}"{style}>'
            f'<svg viewBox="0 0 1024 1024"{aria}><use href="#{symbol}"/></svg></div>'
        )

    def placeholder(i: int) -> str:
        bg, glyph = PLACEHOLDERS[i % len(PLACEHOLDERS)]
        return (
            f'<div class="tile ph"><span class="ph-in" style="background:{bg}">'
            f'<svg viewBox="0 0 24 24" aria-hidden="true">{glyph}</svg></span></div>'
        )

    def phone(d: str, mode: str) -> str:
        cells = []
        ph_idx = 0
        for i in range(8):
            if i == 1:
                cells.append(
                    f'<div class="cell"><div class="home-tile">{tile(f"ic-{d}-main", label=f"{d} 主图标")}</div>'
                    f'<span class="lbl own">本应用</span></div>'
                )
            else:
                cells.append(
                    f'<div class="cell">{placeholder(ph_idx)}<span class="lbl">占位</span></div>'
                )
                ph_idx += 1
        dock = "".join(f'<div class="dock-tile">{placeholder(7 - (i % 4) if i >= 2 else i)}</div>' for i in range(4))
        caption = "浅色壁纸" if mode == "light" else "深色壁纸"
        return (
            f'<figure class="homeshot"><div class="phone {mode}"><div class="screen">'
            f'<div class="wall"></div>'
            f'<div class="status"><span>9:41</span><span class="status-r"><i class="sig"></i><i class="bat"></i></span></div>'
            f'<div class="hgrid">{"".join(cells)}</div>'
            f'<div class="page-dots"><i class="on"></i><i></i></div>'
            f'<div class="dock">{dock}</div>'
            f'</div></div><figcaption>{caption}</figcaption></figure>'
        )

    top_cards = []
    for d in DIR_ORDER:
        m = DIRECTIONS[d]
        top_cards.append(
            f'<article class="top-card">'
            f'<div class="top-tile">{tile(f"ic-{d}-main", label=f"方向 {d} {m['name']} 主图标")}</div>'
            f'<h2><span class="letter">{d}</span><span>{html.escape(m["name"])}</span>'
            f'{"<span class=\"picked\">已选定</span>" if d == "B" else ""}</h2>'
            f'<p class="idea">{html.escape(m["idea"])}</p>'
            f'</article>'
        )

    sections = []
    for d in DIR_ORDER:
        m = DIRECTIONS[d]
        alts_html = []
        for stem, label in m["alts"]:
            alts_html.append(
                f'<figure class="alt">'
                f'<div class="alt-tile">{tile(f"ic-{d}-{stem}", label=f"{stem} {label}")}</div>'
                f'<figcaption><b>{stem.split("-")[0]}</b> {html.escape(label)}</figcaption>'
                f'</figure>'
            )
        sizes_html = []
        for px, pt in [(180, "60pt"), (120, "40pt"), (87, "29pt")]:
            sizes_html.append(
                f'<div class="sz"><div class="sz-tile">{tile(f"ic-{d}-main", w=f"{px}px", label=f"{pt} 主图标")}</div>'
                f'<span>{pt} · @3x = {px}px</span></div>'
            )
        sections.append(
            f'<section class="dir" id="dir-{d}">'
            f'<header class="dir-head"><div class="dir-title"><span class="letter">{d}</span>'
            f'<h2>{html.escape(m["name"])}</h2>{"<span class=\"picked\">已选定</span>" if d == "B" else ""}</div>'
            f'<p class="idea">{html.escape(m["idea"])}</p></header>'
            f'<div class="subhead"><h3>主图标与系统外观</h3><span>连续圆角遮罩仅为预览；SVG 源文件是满版方形。</span></div>'
            f'<div class="appearance">'
            f'<figure class="app-item"><div class="app-tile main">{tile(f"ic-{d}-main", label="主图标")}</div><figcaption>主图标</figcaption></figure>'
            f'<figure class="app-item"><div class="app-tile sm">{tile(f"ic-{d}-dark", label="深色版")}</div><figcaption>深色版 dark</figcaption></figure>'
            f'<figure class="app-item"><div class="app-tile sm">{tile(f"ic-{d}-tinted", cls="checker", label="tinted 灰度透明底")}</div><figcaption>tinted · 灰度透明底</figcaption></figure>'
            f'</div>'
            f'<div class="subhead"><h3>备选 8 款</h3><span>同一标志，变明暗、材质或线色；可在 App 内切换。</span></div>'
            f'<div class="alts">{"".join(alts_html)}</div>'
            f'<div class="subhead"><h3>小尺寸对照 @3x</h3><span>按实际像素 180 / 120 / 87 渲染，不是缩小的截图。</span></div>'
            f'<div class="sizes">{"".join(sizes_html)}</div>'
            f'<div class="subhead"><h3>主屏效果</h3><span>周围为自绘中性占位图标，不是真实 App 图标。</span></div>'
            f'<div class="homes">{phone(d, "light")}{phone(d, "dark")}</div>'
            f'</section>'
        )

    side_by_side = "".join(
        f'<div class="sb"><div class="sb-tile">{tile(f"ic-{d}-main", w="87px", label=f"{d} 主图标 29pt")}</div>'
        f'<span><b>{d}</b> {html.escape(DIRECTIONS[d]["name"])}</span></div>'
        for d in DIR_ORDER
    )

    squircle_uri = squircle_css_uri()
    symbol_markup = "\n".join(
        f'<symbol id="{sid}" viewBox="0 0 1024 1024">{body}</symbol>' for sid, body in symbols.items()
    )
    js = """
(function () {
  var root = document.documentElement;
  var btn = document.getElementById('themeBtn');
  var mq = window.matchMedia('(prefers-color-scheme: dark)');
  function effective() {
    return root.dataset.theme || (mq.matches ? 'dark' : 'light');
  }
  function sync() {
    var mode = effective();
    btn.textContent = mode === 'dark' ? '切到浅色' : '切到深色';
    btn.setAttribute('aria-label', mode === 'dark' ? '切换到浅色页面' : '切换到深色页面');
  }
  var q = new URLSearchParams(location.search).get('theme');
  if (q === 'dark' || q === 'light') root.dataset.theme = q;
  btn.addEventListener('click', function () {
    root.dataset.theme = effective() === 'dark' ? 'light' : 'dark';
    sync();
  });
  mq.addEventListener && mq.addEventListener('change', sync);
  sync();
})();
"""

    page = f"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>Wayknot · App 图标挑选页</title>
<style>
:root {{
  color-scheme: light;
  --bg: #f2f2f7;
  --stage: #e9e9ee;
  --card: #ffffff;
  --ink: #17181c;
  --ink2: #62656e;
  --ink3: #8e919a;
  --line: rgba(23, 24, 28, .10);
  --chip: #eff0f4;
  --shadow: 0 1px 0 rgba(23, 24, 28, .04);
  --squircle: url("{squircle_uri}");
}}
@media (prefers-color-scheme: dark) {{
  :root:not([data-theme="light"]) {{
    color-scheme: dark;
    --bg: #0d0e11;
    --stage: #16171b;
    --card: #1c1c1f;
    --ink: #f3f3f5;
    --ink2: #a6a9b2;
    --ink3: #7b7e87;
    --line: rgba(255, 255, 255, .10);
    --chip: #26272c;
    --shadow: none;
  }}
}}
:root[data-theme="dark"] {{
  color-scheme: dark;
  --bg: #0d0e11;
  --stage: #16171b;
  --card: #1c1c1f;
  --ink: #f3f3f5;
  --ink2: #a6a9b2;
  --ink3: #7b7e87;
  --line: rgba(255, 255, 255, .10);
  --chip: #26272c;
  --shadow: none;
}}
* {{ box-sizing: border-box; }}
html {{ -webkit-text-size-adjust: 100%; }}
body {{
  margin: 0;
  background: var(--bg);
  color: var(--ink);
  font: 15px/1.55 -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Hiragino Sans GB", "Helvetica Neue", sans-serif;
  -webkit-font-smoothing: antialiased;
}}
a {{ color: inherit; }}
.wrap {{ max-width: 1180px; margin: 0 auto; padding: 28px 24px 72px; }}
.tile {{
  width: var(--w, 100%);
  aspect-ratio: 1 / 1;
  flex: none;
  position: relative;
  overflow: hidden;
  -webkit-mask-image: var(--squircle);
  mask-image: var(--squircle);
  -webkit-mask-size: 100% 100%;
  mask-size: 100% 100%;
  -webkit-mask-repeat: no-repeat;
  mask-repeat: no-repeat;
}}
.tile svg {{ display: block; width: 100%; height: 100%; }}
.tile.checker {{ background: repeating-conic-gradient(#4b4d53 0 25%, #5a5c63 0 50%) 50% / 14px 14px; }}

header.top {{ display: flex; align-items: flex-start; justify-content: space-between; gap: 16px; margin-bottom: 18px; }}
header.top h1 {{ font-size: clamp(22px, 3vw, 30px); line-height: 1.2; margin: 0 0 6px; letter-spacing: -.01em; }}
header.top p {{ margin: 0; color: var(--ink2); font-size: 14px; max-width: 760px; }}
.theme-btn {{
  flex: none; border: 1px solid var(--line); background: var(--card); color: var(--ink);
  height: 36px; padding: 0 14px; border-radius: 999px; font: inherit; font-size: 13px; cursor: pointer;
}}
.theme-btn:hover {{ border-color: var(--ink3); }}
.jump {{ display: flex; flex-wrap: wrap; gap: 8px; margin: 14px 0 0; }}
.jump a {{
  text-decoration: none; display: inline-flex; gap: 6px; align-items: baseline;
  padding: 6px 12px; border-radius: 999px; background: var(--chip); font-size: 13px; color: var(--ink);
}}
.jump b {{ font-variant-numeric: tabular-nums; }}

.tops {{ display: grid; grid-template-columns: repeat(4, 1fr); gap: 14px; margin-top: 18px; }}
.top-card {{
  background: var(--card); border-radius: 26px; padding: 22px 20px 20px; border: 1px solid var(--line);
  display: flex; flex-direction: column; align-items: flex-start;
}}
.top-tile {{ width: min(232px, 78%); margin: 2px auto 18px; }}
.top-card h2 {{ margin: 0; display: flex; align-items: baseline; gap: 10px; font-size: 22px; line-height: 1.2; }}
.picked {{
  font-size: 11px; font-weight: 650; line-height: 1; padding: 4px 7px; border-radius: 999px;
  background: var(--ink); color: var(--card); letter-spacing: .02em; transform: translateY(-1px);
}}
.letter {{
  font: 700 22px/1 -apple-system, BlinkMacSystemFont, "SF Pro Display", sans-serif;
  letter-spacing: .01em; color: var(--ink);
}}
.top-card .idea {{ margin: 8px 0 0; color: var(--ink2); font-size: 14px; line-height: 1.55; }}

.dir {{ background: var(--card); border: 1px solid var(--line); border-radius: 28px; padding: 28px 28px 26px; margin-top: 30px; }}
.dir-head {{ display: flex; flex-wrap: wrap; align-items: baseline; gap: 6px 16px; }}
.dir-title {{ display: flex; align-items: baseline; gap: 12px; }}
.dir-title .letter {{ font-size: 38px; line-height: 1; }}
.dir-title h2 {{ margin: 0; font-size: 26px; line-height: 1.2; }}
.dir-head .idea {{ margin: 0; color: var(--ink2); font-size: 15px; }}
.subhead {{ display: flex; flex-wrap: wrap; align-items: baseline; gap: 4px 12px; margin: 24px 0 12px; padding-top: 18px; border-top: 1px solid var(--line); }}
.subhead h3 {{ margin: 0; font-size: 14px; letter-spacing: .02em; }}
.subhead span {{ color: var(--ink3); font-size: 12.5px; }}

.appearance {{ display: flex; flex-wrap: wrap; align-items: flex-end; gap: 26px; }}
.app-item {{ margin: 0; display: flex; flex-direction: column; align-items: center; gap: 8px; }}
.app-item figcaption {{ color: var(--ink2); font-size: 12.5px; }}
.app-tile.main {{ width: 200px; max-width: 52vw; }}
.app-tile.sm {{ width: 154px; max-width: 40vw; }}

.alts {{ display: grid; grid-template-columns: repeat(4, 1fr); gap: 16px 12px; }}
.alt {{ margin: 0; display: flex; flex-direction: column; align-items: center; gap: 8px; min-width: 0; }}
.alt-tile {{ width: min(100%, 136px); }}
.alt figcaption {{ font-size: 13px; color: var(--ink2); text-align: center; white-space: nowrap; }}
.alt figcaption b {{ color: var(--ink); font-weight: 650; font-variant-numeric: tabular-nums; margin-right: 2px; }}

.sizes {{ display: flex; flex-wrap: wrap; align-items: flex-end; gap: 22px 26px; }}
.sz {{ display: flex; flex-direction: column; align-items: center; gap: 8px; }}
.sz span {{ color: var(--ink2); font-size: 12.5px; white-space: nowrap; }}
.sz-tile {{ display: flex; }}

.homes {{ display: flex; flex-wrap: wrap; justify-content: center; gap: 26px 34px; padding: 4px 0 6px; }}
.homeshot {{ margin: 0; display: flex; flex-direction: column; align-items: center; gap: 10px; }}
.homeshot figcaption {{ color: var(--ink2); font-size: 12.5px; }}
.phone {{ width: 292px; padding: 8px; border-radius: 46px; background: #08090b; box-shadow: inset 0 0 0 1px rgba(255,255,255,.10); }}
.screen {{ position: relative; width: 276px; height: 596px; border-radius: 38px; overflow: hidden; color: #fff; }}
.wall {{ position: absolute; inset: 0; }}
.phone.light .wall {{ background: linear-gradient(155deg, #f3e8d6 0%, #d7e1d7 46%, #e9ccb5 100%); }}
.phone.light .wall::after {{ content: ""; position: absolute; inset: 0; background: radial-gradient(120% 70% at 20% 0%, rgba(255,255,255,.55), transparent 60%); }}
.phone.dark .wall {{ background: linear-gradient(158deg, #151b20 0%, #252b2f 48%, #1e1714 100%); }}
.phone.dark .wall::after {{ content: ""; position: absolute; inset: 0; background: radial-gradient(120% 70% at 80% 0%, rgba(160,180,190,.14), transparent 62%); }}
.status {{ position: relative; z-index: 2; height: 34px; padding: 10px 20px 0 22px; display: flex; align-items: center; justify-content: space-between; font-size: 12px; font-weight: 650; letter-spacing: .01em; }}
.phone.light .status {{ color: #1b1c20; }}
.status-r {{ display: inline-flex; align-items: center; gap: 5px; }}
.sig {{ width: 14px; height: 9px; background: currentColor; clip-path: polygon(0 100%, 100% 0, 100% 100%); opacity: .85; }}
.bat {{ width: 20px; height: 10px; border: 1.4px solid currentColor; border-radius: 3px; position: relative; display: inline-block; }}
.bat::after {{ content: ""; position: absolute; inset: 1.6px; right: 5px; background: currentColor; border-radius: 1px; }}
.hgrid {{ position: relative; z-index: 2; display: grid; grid-template-columns: repeat(4, 1fr); gap: 17px 14px; padding: 18px 16px 0; }}
.cell {{ display: flex; flex-direction: column; align-items: center; gap: 4px; min-width: 0; }}
.home-tile, .dock-tile {{ width: 48px; height: 48px; }}
.home-tile .tile, .dock-tile .tile {{ width: 48px; height: 48px; }}
.lbl {{ font-size: 9px; line-height: 1.25; white-space: nowrap; letter-spacing: .01em; }}
.phone.light .lbl {{ color: rgba(22,23,27,.78); }}
.phone.dark .lbl {{ color: rgba(255,255,255,.80); }}
.lbl.own {{ font-weight: 650; }}
.tile.ph {{ background: transparent; }}
.ph-in {{ display: flex; width: 100%; height: 100%; align-items: center; justify-content: center; color: rgba(255,255,255,.9); }}
.ph-in svg {{ width: 52%; height: 52%; }}
.phone.light .ph-in {{ color: rgba(28,28,32,.72); }}
.page-dots {{ position: absolute; z-index: 2; left: 0; right: 0; bottom: 86px; display: flex; justify-content: center; gap: 5px; }}
.page-dots i {{ width: 5px; height: 5px; border-radius: 50%; background: rgba(255,255,255,.42); }}
.phone.light .page-dots i {{ background: rgba(25,26,30,.28); }}
.page-dots i.on {{ background: currentColor; }}
.phone.light .page-dots i.on {{ background: rgba(25,26,30,.75); }}
.phone.dark .page-dots i.on {{ background: rgba(255,255,255,.85); }}
.dock {{
  position: absolute; z-index: 2; left: 12px; right: 12px; bottom: 14px; height: 70px; border-radius: 24px;
  display: flex; align-items: center; justify-content: space-around; padding: 0 10px;
  background: rgba(255,255,255,.26); -webkit-backdrop-filter: blur(8px); backdrop-filter: blur(8px);
}}
.phone.dark .dock {{ background: rgba(255,255,255,.12); }}

.compare {{ margin-top: 30px; background: var(--card); border: 1px solid var(--line); border-radius: 28px; padding: 22px 28px 24px; }}
.compare h3 {{ margin: 0 0 4px; font-size: 14px; }}
.compare p {{ margin: 0 0 16px; color: var(--ink3); font-size: 12.5px; }}
.sb-row {{ display: flex; flex-wrap: wrap; gap: 18px 26px; align-items: flex-end; }}
.sb {{ display: flex; flex-direction: column; align-items: center; gap: 8px; }}
.sb span {{ color: var(--ink2); font-size: 12.5px; }}
.sb span b {{ color: var(--ink); }}
footer {{ margin-top: 22px; color: var(--ink3); font-size: 12px; }}

@media (max-width: 860px) {{
  .tops {{ grid-template-columns: repeat(2, 1fr); }}
}}
@media (max-width: 620px) {{
  .wrap {{ padding: 18px 14px 56px; }}
  header.top {{ flex-direction: column; }}
  .tops {{ gap: 10px; }}
  .top-card {{ padding: 16px 14px 14px; border-radius: 22px; }}
  .top-tile {{ width: min(100%, 150px); margin-bottom: 12px; }}
  .top-card h2 {{ font-size: 18px; }}
  .top-card .idea {{ font-size: 12.5px; }}
  .dir {{ padding: 20px 16px 20px; border-radius: 22px; }}
  .dir-title .letter {{ font-size: 30px; }}
  .dir-title h2 {{ font-size: 21px; }}
  .app-tile.main {{ width: 150px; }}
  .app-tile.sm {{ width: 118px; }}
  .appearance {{ gap: 18px 16px; }}
  .alts {{ gap: 14px 8px; }}
  .alt-tile {{ width: min(100%, 84px); }}
  .alt figcaption {{ font-size: 11.5px; }}
  .sizes {{ gap: 16px; }}
  .sz span {{ font-size: 11px; }}
  .phone {{ width: 276px; }}
  .screen {{ width: 260px; height: 562px; }}
  .home-tile, .dock-tile, .home-tile .tile, .dock-tile .tile {{ width: 45px; height: 45px; }}
  .hgrid {{ gap: 16px 12px; padding: 16px 14px 0; }}
  .compare {{ padding: 18px 16px 20px; border-radius: 22px; }}
}}
</style>
</head>
<body>
<svg width="0" height="0" style="position:absolute" aria-hidden="true" focusable="false">
  <defs>
    {defs_inner}
  </defs>
  {symbol_markup}
</svg>

<div class="wrap">
  <header class="top">
    <div>
      <h1>Wayknot · App 图标挑选页</h1>
      <p>方向 B「归流」已选定，A / C / D 保留供对照。股数由构图决定：B 用四股汇流，其余四股留白。主图标不用任一网络色：A 酒红、B 墨底 + 四色 + 暖白、C 纸白 + 墨、D 钴蓝。</p>
      <nav class="jump" aria-label="方向索引">
        <a href="#dir-A"><b>A</b> 折扇</a>
        <a href="#dir-B"><b>B</b> 归流</a>
        <a href="#dir-C"><b>C</b> 汇流排</a>
        <a href="#dir-D"><b>D</b> 漏斗</a>
      </nav>
    </div>
    <button class="theme-btn" id="themeBtn" type="button">切到深色</button>
  </header>

  <main>
    <section class="tops" aria-label="四个方向的主图标">
      {"".join(top_cards)}
    </section>
    {"".join(sections)}
    <section class="compare">
      <h3>四个方向并排 · 29pt @3x（87px）</h3>
      <p>按实际像素渲染，用来确认彼此仍能分清。</p>
      <div class="sb-row">{side_by_side}</div>
    </section>
  </main>
  <footer>所有图标由 design/icons 下的 SVG 生成；页面不加载外部资源，可离线打开。</footer>
</div>
<script>{js}</script>
</body>
</html>
"""
    PAGE_OUT.parent.mkdir(parents=True, exist_ok=True)
    PAGE_OUT.write_text(page, encoding="utf-8")
    size_kb = PAGE_OUT.stat().st_size / 1024
    print(f"HTML: {PAGE_OUT} ({size_kb:.0f} KB)")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--png", action="store_true", help="only export PNGs (1024 + small)")
    ap.add_argument("--sheets", action="store_true", help="only build overview / per-direction sheets")
    ap.add_argument("--html", action="store_true", help="only build the picker page")
    args = ap.parse_args()
    any_flag = args.png or args.sheets or args.html
    if not any_flag or args.png:
        build_pngs()
    if not any_flag or args.sheets:
        PREVIEW_OUT.mkdir(parents=True, exist_ok=True)
        build_overview()
        build_direction_sheets()
        build_b_final_sheets()
        build_b_size_matrix()
        build_b_compare()
    if not any_flag or args.html:
        build_html()


if __name__ == "__main__":
    main()
