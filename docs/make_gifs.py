#!/usr/bin/env python3
"""Renders the README demo GIFs (docs/gifs/<style>.gif), one per built-in style.

The animation is redrawn here with the same geometry and timing as helper/main.swift
(arc, caret cut at both ends, strokeStart/strokeEnd, thinning or fading, rainbow bands,
pixel-art targets), over a sample of code in a dark editor theme. The styles are read
from ChaseTheCaret.sublime-settings, so the GIFs follow the built-in styles.

The GIFs are slowed down (SLOW_MOTION), otherwise a 40 ms flight would be one or two frames.

Requires Pillow; gifsicle, if installed, makes the files several times smaller. Run from anywhere:  python3 docs/make_gifs.py
"""

import json
import math
import os
import re
import shutil
import subprocess

from PIL import Image, ImageDraw, ImageFont

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(ROOT, "docs", "gifs")

SLOW_MOTION = 3          # the GIFs run this many times slower than the real animation
FRAME_MS = 30            # GIF frame delay
SCALE = 1.5              # output pixels per point
SS = 3                   # supersampling for antialiasing

# editor geometry, in points
WIDTH, HEIGHT = 520, 262
GUTTER = 38
TAB_H = 26
STATUS_H = 20
LINE_H = 20.0
FONT_SIZE = 12.5
TEXT_TOP = TAB_H + 8

# dark theme
BG = (0x23, 0x25, 0x2e)
TAB_BG = (0x1b, 0x1d, 0x24)
TAB_ACTIVE = (0x2b, 0x2e, 0x39)
STATUS_BG = (0x1b, 0x1d, 0x24)
GUTTER_FG = (0x5c, 0x61, 0x70)
STATUS_FG = (0x9a, 0xa0, 0xb0)
CARET = (0xf8, 0xf8, 0xf0)
SYNTAX = {
    "t": (0xd8, 0xdb, 0xe2),   # text
    "k": (0xc5, 0x94, 0xe5),   # keyword
    "f": (0x7d, 0xc4, 0xe4),   # function name
    "s": (0xa5, 0xd6, 0x8a),   # string
    "n": (0xf2, 0xa9, 0x6b),   # number
    "c": (0x6a, 0x72, 0x84),   # comment
}

# sample code: each line is a list of (syntax class, text)
CODE = [
    [("c", "# follow the White Rabbit down the hole")],
    [("k", "def "), ("f", "chase"), ("t", "(rabbit, hole, depth="), ("n", "0"), ("t", "):")],
    [("t", "    "), ("k", "while "), ("t", "rabbit.running "), ("k", "and "), ("t", "depth < "), ("n", "12"), ("t", ":")],
    [("t", "        step = rabbit.hop(hole.width / "), ("n", "2"), ("t", ")")],
    [("t", "        depth += step.down")],
    [("t", "        "), ("k", "if "), ("t", "step.late:")],
    [("t", "            say("), ("s", "\"Oh dear! I shall be too late!\""), ("t", ")")],
    [("t", "    "), ("k", "return "), ("t", "Wonderland(depth)")],
    [],
    [("t", "chase(White.Rabbit, hole=Hole(width="), ("n", "3"), ("t", "))")],
]

# cursor jumps: (line, column), 0-based; the first one is the start position
JUMPS = [(1, 4), (6, 41), (3, 13), (3, 39), (9, 6), (2, 32)]
PAUSE_MS = 330           # real time between the end of one animation and the next jump

RAINBOW = [(1.00, 0.23, 0.19), (1.00, 0.58, 0.00), (1.00, 0.84, 0.04),
           (0.20, 0.78, 0.35), (0.04, 0.52, 1.00), (0.69, 0.32, 0.87)]

TARGET_PIXELS = {
    "cloud": [
        ".....XXX......",
        "....XWWWX.XX..",
        "..XXWWWWWXWWX.",
        ".XWWWWWWWWWWWX",
        "XWWWWEWWEWWWWX",
        "XWWPPWWWWPPWSX",
        "XSWWWWWWWWWSSX",
        ".XSSSSSSSSSSX.",
        "..XXXXXXXXXX..",
    ],
    "rabbit": [
        "..XX...XX..",
        ".XWPX.XPWX.",
        ".XWPX.XPWX.",
        ".XWPX.XPWX.",
        "..XWXXXWX..",
        ".XWWWWWWWX.",
        "XWWEWWWEWWX",
        "XWPWWNWWPWX",
        "XSWWWWWWWSX",
        ".XSSSSSSSX.",
        "..XXXXXXX..",
    ],
    "dust": [
        ".D....DD.....D",
        "....DDddD.DD..",
        "..DDdddddDddD.",
        ".DdddddddddddD",
        "..DDddddDDddD.",
        "....DDDD..DD..",
        "D..........D..",
    ],
    "sparkles": [
        "......Y......",
        "......Y...p..",
        ".p...YWY.....",
        "..YYYWWWYYY..",
        ".....YWY...Y.",
        "......Y...YWY",
        "..L...Y....Y.",
        ".LWL.........",
        "..L.....p....",
    ],
}
TARGET_PALETTE = {
    "X": (0x8f, 0xa6, 0xc4), "W": (0xff, 0xff, 0xff), "S": (0xd6, 0xe3, 0xf3),
    "E": (0x3b, 0x3b, 0x52), "P": (0xff, 0x9e, 0xc4), "N": (0xff, 0x6f, 0xa3),
    "D": (0xb8, 0xa8, 0x94), "d": (0xe6, 0xdc, 0xcc), "Y": (0xff, 0xd3, 0x4d),
    "L": (0xc9, 0xa7, 0xff), "p": (0xff, 0x9e, 0xc4),
}
POP_AT = 0.8
DEFAULTS = {"kind": "line", "color": "#5ac8fa", "width": 3, "opacity": 0.4, "draw_ms": 140,
            "vanish_ms": 130, "ending": "thin", "arc": "low", "target": "none",
            "target_vanish_ms": 700}


def load_styles():
    """Built-in styles from the settings file (JSON with comments and trailing commas)."""
    with open(os.path.join(ROOT, "ChaseTheCaret.sublime-settings"), encoding="utf-8") as f:
        text = f.read()
    text = re.sub(r'("(?:\\.|[^"\\])*")|//[^\n]*', lambda m: m.group(1) or "", text)
    text = re.sub(r",(\s*[\]}])", r"\1", text)
    return json.loads(text)["styles"]


def parse_color(text):
    text = text.lstrip("#")
    return tuple(int(text[i:i + 2], 16) for i in (0, 2, 4))


# --- timing functions of Core Animation ---

def bezier(p1x, p1y, p2x, p2y):
    def coord(t, a, b):
        return 3 * (1 - t) ** 2 * t * a + 3 * (1 - t) * t * t * b + t ** 3

    def f(x):
        if x <= 0:
            return 0.0
        if x >= 1:
            return 1.0
        lo, hi = 0.0, 1.0
        for _ in range(40):
            mid = (lo + hi) / 2
            if coord(mid, p1x, p2x) < x:
                lo = mid
            else:
                hi = mid
        return coord((lo + hi) / 2, p1y, p2y)
    return f


EASE_OUT = bezier(0, 0, 0.58, 1)
EASE_IN = bezier(0.42, 0, 1, 1)


def keyframes(values, times, x):
    if x <= times[0]:
        return values[0]
    for i in range(1, len(times)):
        if x <= times[i]:
            f = (x - times[i - 1]) / max(times[i] - times[i - 1], 1e-9)
            return values[i - 1] + (values[i] - values[i - 1]) * f
    return values[-1]


# --- geometry (screen coordinates: y down) ---

def bulge(a, b, high):
    dx, dy = b[0] - a[0], b[1] - a[1]
    d = max(math.hypot(dx, dy), 1)

    def height(fraction, lo, hi):
        return min(max(LINE_H * lo, d * fraction), LINE_H * hi)
    if abs(dx) >= abs(dy):
        h = height(0.3, 1.2, 4.3) if high else height(0.2, 1.2, 2.5)
        return (0.0, -h)                       # up
    h = height(0.25, 1.5, 3.8) if high else height(0.2, 1.5, 3)
    return (h, 0.0)                            # to the right


def arc_points(a, b, v, offset=0.0, samples=48):
    c = ((a[0] + b[0]) / 2 + v[0] * 2, (a[1] + b[1]) / 2 + v[1] * 2)
    pts = []
    for i in range(samples + 1):
        t = i / samples
        u = 1 - t
        p = (u * u * a[0] + 2 * u * t * c[0] + t * t * b[0],
             u * u * a[1] + 2 * u * t * c[1] + t * t * b[1])
        tx = 2 * u * (c[0] - a[0]) + 2 * t * (b[0] - c[0])
        ty = 2 * u * (c[1] - a[1]) + 2 * t * (b[1] - c[1])
        ln = max(math.hypot(tx, ty), 1e-4)
        nx, ny = -ty / ln, tx / ln
        if nx * v[0] + ny * v[1] < 0:
            nx, ny = -nx, -ny
        pts.append((p[0] + nx * offset, p[1] + ny * offset))
    return pts


def straight_points(a, b, samples=8):
    return [(a[0] + (b[0] - a[0]) * i / samples, a[1] + (b[1] - a[1]) * i / samples)
            for i in range(samples + 1)]


def caret_cut(pts, width):
    """Like caretCut in the helper: steps that extend the path past both ends, and the x
    range (lo, hi) that the mask keeps."""
    bounds = [-1e9, 1e9]

    def cut(p, dx, dy):
        ln = math.hypot(dx, dy)
        if ln < 1e-4:
            return (0.0, 0.0)
        tx, ty = dx / ln, dy / ln
        if abs(tx) <= 0.05:
            return (0.0, 0.0)
        reach = min(width / 2 * abs(ty / tx), LINE_H / 2)
        if tx > 0:
            bounds[1] = min(bounds[1], p[0])
        else:
            bounds[0] = max(bounds[0], p[0])
        return (tx * reach, ty * reach)
    a, a1, b, b1 = pts[0], pts[1], pts[-1], pts[-2]
    start = cut(a, a[0] - a1[0], a[1] - a1[1])
    end = cut(b, b[0] - b1[0], b[1] - b1[1])
    return start, end, bounds


def extend(pts, start, end):
    out = list(pts)
    if start != (0.0, 0.0):
        out.insert(0, (pts[0][0] + start[0], pts[0][1] + start[1]))
    if end != (0.0, 0.0):
        out.append((pts[-1][0] + end[0], pts[-1][1] + end[1]))
    return out


def sub_path(pts, s0, s1):
    """The part of the polyline between the fractions s0 and s1 of its length."""
    lengths = [0.0]
    for p, q in zip(pts, pts[1:]):
        lengths.append(lengths[-1] + math.hypot(q[0] - p[0], q[1] - p[1]))
    total = lengths[-1]
    if total <= 0 or s1 <= s0:
        return []
    d0, d1 = s0 * total, s1 * total

    def at(d):
        for i in range(1, len(lengths)):
            if d <= lengths[i]:
                f = (d - lengths[i - 1]) / max(lengths[i] - lengths[i - 1], 1e-9)
                p, q = pts[i - 1], pts[i]
                return (p[0] + (q[0] - p[0]) * f, p[1] + (q[1] - p[1]) * f)
        return pts[-1]
    out = [at(d0)]
    out += [p for p, d in zip(pts, lengths) if d0 < d < d1]
    out.append(at(d1))
    return out


# --- drawing ---

K = SCALE * SS   # supersampled pixels per point


def stroke(draw, pts, width, fill):
    """A polyline with butt ends and round joins (as CAShapeLayer with lineCap .butt)."""
    if len(pts) < 2 or width <= 0:
        return
    w = width * K
    sp = [(x * K, y * K) for x, y in pts]
    for p, q in zip(sp, sp[1:]):
        dx, dy = q[0] - p[0], q[1] - p[1]
        ln = math.hypot(dx, dy)
        if ln < 1e-6:
            continue
        nx, ny = -dy / ln * w / 2, dx / ln * w / 2
        draw.polygon([(p[0] + nx, p[1] + ny), (q[0] + nx, q[1] + ny),
                      (q[0] - nx, q[1] - ny), (p[0] - nx, p[1] - ny)], fill=fill)
    r = w / 2
    for p in sp[1:-1]:
        draw.ellipse([p[0] - r, p[1] - r, p[0] + r, p[1] + r], fill=fill)


def clip_x(layer, bounds):
    lo, hi = bounds
    w, h = layer.size
    lo_px = int(round(max(lo, -1) * K))
    hi_px = int(round(min(hi, WIDTH + 1) * K))
    mask = Image.new("L", (w, h), 0)
    if hi_px > lo_px:
        ImageDraw.Draw(mask).rectangle([max(lo_px, 0), 0, min(hi_px, w) - 1, h], fill=255)
    return mask


def font(size, bold=False):
    path = "/usr/share/fonts/truetype/jetbrains-mono/JetBrainsMono-%s.ttf" % ("Bold" if bold else "Regular")
    if not os.path.exists(path):
        path = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"
    return ImageFont.truetype(path, size)


def char_width():
    return font(FONT_SIZE * K).getlength("M") / K


def caret_center(line, col):
    return (GUTTER + 8 + col * char_width(), TEXT_TOP + line * LINE_H + LINE_H / 2)


def background(style_name):
    img = Image.new("RGB", (int(WIDTH * K), int(HEIGHT * K)), BG)
    d = ImageDraw.Draw(img)
    f = font(FONT_SIZE * K)
    small = font(11 * K)
    d.rectangle([0, 0, WIDTH * K, TAB_H * K], fill=TAB_BG)
    d.rectangle([8 * K, 5 * K, 128 * K, TAB_H * K], fill=TAB_ACTIVE)
    d.text((20 * K, 9 * K), "wonderland.py", font=small, fill=SYNTAX["t"])
    for i, segments in enumerate(CODE):
        y = (TEXT_TOP + i * LINE_H + (LINE_H - FONT_SIZE * 1.25) / 2) * K
        num = str(i + 1)
        d.text(((GUTTER - 8) * K - small.getlength(num), y + 1 * K), num, font=small, fill=GUTTER_FG)
        x = (GUTTER + 8) * K
        for cls, text in segments:
            d.text((x, y), text, font=f, fill=SYNTAX[cls])
            x += f.getlength(text)
    d.rectangle([0, (HEIGHT - STATUS_H) * K, WIDTH * K, HEIGHT * K], fill=STATUS_BG)
    d.text((10 * K, (HEIGHT - STATUS_H + 4) * K), "Caret trail: " + style_name, font=small, fill=STATUS_FG)
    return img


def draw_caret(img, p):
    d = ImageDraw.Draw(img)
    x = p[0] * K
    d.rectangle([x - 0.75 * K, (p[1] - LINE_H * 0.45) * K, x + 0.75 * K, (p[1] + LINE_H * 0.45) * K], fill=CARET)


def target_image(name):
    rows = TARGET_PIXELS[name]
    w, h = max(len(r) for r in rows), len(rows)
    img = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    for y, row in enumerate(rows):
        for x, ch in enumerate(row):
            if ch in TARGET_PALETTE:
                img.putpixel((x, y), TARGET_PALETTE[ch] + (255,))
    return img


class Jump:
    def __init__(self, style, a, b, index):
        self.s, self.a, self.b, self.index = style, a, b, index
        self.draw_t = style["draw_ms"] / 1000
        self.vanish_t = style["vanish_ms"] / 1000
        self.total = self.draw_t + self.vanish_t
        self.target_start = self.draw_t * POP_AT
        self.hold = self.draw_t - self.target_start + 0.08
        self.target_life = self.hold + style["target_vanish_ms"] / 1000
        self.dismissed_at = None   # when a newer jump dismisses this target

    def end(self):
        t = self.total
        if self.s["target"] != "none":
            t = max(t, self.target_start + self.target_life)
        return t

    # the line or rainbow at time t since the jump
    def draw_trail(self, img, t):
        if t < 0 or t >= self.total:
            return
        if self.s["kind"] == "rainbow":
            self.draw_rainbow(img, t)
        else:
            self.draw_line(img, t)

    def draw_line(self, img, t):
        s, a, b = self.s, self.a, self.b
        width = s["width"]
        if s["kind"] == "streaks":
            h = LINE_H * 0.45
            paths = [straight_points((a[0], a[1] + dy), (b[0], b[1] + dy)) for dy in (-h, h)]
        else:
            paths = [arc_points(a, b, bulge(a, b, s["arc"] == "high"))]
        dr, vn, total = self.draw_t, self.vanish_t, self.total
        end = EASE_OUT(t / dr)
        start = EASE_IN((t - dr) / vn) if t > dr else 0.0
        fade = s["ending"] == "fade"
        w = width if fade or t <= dr else width * (1 - EASE_IN((t - dr) / vn))
        if fade:
            alpha = keyframes([s["opacity"], s["opacity"], 0], [0, min(dr / total + 0.1, 0.95), 1], t / total)
        else:
            alpha = s["opacity"]
        color = parse_color(s["color"]) if s["color"] != "caret" else CARET
        for pts in paths:
            st, en, bounds = caret_cut(pts, width)
            path = sub_path(extend(pts, st, en), start, end)
            layer = Image.new("L", img.size, 0)
            stroke(ImageDraw.Draw(layer), path, w, 255)
            mask = Image.composite(layer, Image.new("L", img.size, 0), clip_x(layer, bounds))
            mask = mask.point(lambda v, al=alpha: int(v * al))
            img.paste(Image.new("RGB", img.size, color), (0, 0), mask)

    def draw_rainbow(self, img, t):
        s, a, b = self.s, self.a, self.b
        n = len(RAINBOW)
        band = max(s["width"] / n, 1)
        v = bulge(a, b, s["arc"] == "high")
        st, en, bounds = caret_cut(arc_points(a, b, v), band * n)
        dr, total = self.draw_t, self.total
        end = EASE_OUT(t / dr)
        alpha = keyframes([s["opacity"], s["opacity"], 0],
                          [0, (dr + self.vanish_t * 0.3) / total, 1], t / total)
        layer = Image.new("RGB", img.size, (0, 0, 0))
        cover = Image.new("L", img.size, 0)
        dl, dc = ImageDraw.Draw(layer), ImageDraw.Draw(cover)
        for i, c in enumerate(RAINBOW):
            offset = ((n - 1) / 2 - i) * band
            path = sub_path(extend(arc_points(a, b, v, offset), st, en), 0, end)
            rgb = tuple(int(x * 255) for x in c)
            stroke(dl, path, band + 0.5, rgb)
            stroke(dc, path, band + 0.5, 255)
        clip = clip_x(cover, bounds)
        mask = Image.composite(cover, Image.new("L", img.size, 0), clip)
        mask = mask.point(lambda val: int(val * alpha))
        img.paste(layer, (0, 0), mask)

    def draw_target(self, img, t, sprite):
        if sprite is None:
            return
        lt = t - self.target_start
        if lt < 0 or lt >= self.target_life:
            return
        alpha = keyframes([0.6, 0.6, 0], [0, self.hold / self.target_life, 1], lt / self.target_life)
        if self.dismissed_at is not None and t >= self.dismissed_at:
            f = (t - self.dismissed_at) / 0.12
            if f >= 1:
                return
            at_dismiss = keyframes([0.6, 0.6, 0], [0, self.hold / self.target_life, 1],
                                   max(self.dismissed_at - self.target_start, 0) / self.target_life)
            alpha = at_dismiss * (1 - f)
        scale = keyframes([0.4, 1.15, 1], [0, 0.6, 1], lt / 0.18) if lt < 0.18 else 1.0
        px = max(round(LINE_H / 8), 2)
        size = (sprite.width * px * scale, sprite.height * px * scale)
        cx, cy = self.b[0], self.b[1] + LINE_H / 2
        w, h = max(int(size[0] * K), 1), max(int(size[1] * K), 1)
        big = sprite.resize((w, h), Image.NEAREST)
        a = big.getchannel("A").point(lambda val: int(val * alpha))
        img.paste(big.convert("RGB"), (int(round((cx * K) - w / 2)), int(round((cy * K) - h / 2))), a)


def render(style):
    style = dict(DEFAULTS, **style)
    sprite = target_image(style["target"]) if style["target"] in TARGET_PIXELS else None
    bg = background(style["name"])
    points = [caret_center(l, c) for l, c in JUMPS]

    jumps, t = [], 0.4
    for i in range(1, len(points)):
        j = Jump(style, points[i - 1], points[i], i)
        j.t0 = t
        jumps.append(j)
        t += j.total + PAUSE_MS / 1000
    # at most two jumps' targets on screen: a jump dismisses the target two jumps back
    for i, j in enumerate(jumps):
        if i >= 2:
            jumps[i - 2].dismissed_at = j.t0 - jumps[i - 2].t0
    length = max(t, jumps[-1].t0 + jumps[-1].end() + 0.1)

    out_w, out_h = int(WIDTH * SCALE), int(HEIGHT * SCALE)
    frames = []
    step = FRAME_MS / 1000 / SLOW_MOTION
    n = int(math.ceil(length / step))
    for f in range(n):
        now = f * step
        img = bg.copy()
        caret = points[0]
        for j in jumps:
            if now >= j.t0:
                caret = j.b
        draw_caret(img, caret)
        # targets behind the lines
        for j in jumps:
            j.draw_target(img, now - j.t0, sprite)
        for j in jumps:
            j.draw_trail(img, now - j.t0)
        frames.append(img.resize((out_w, out_h), Image.LANCZOS))
    return frames


def save_gif(frames, path):
    # one palette for all frames (no flicker), built from frames with animation in them
    w, h = frames[0].size
    picks = frames[:: max(len(frames) // 24, 1)]
    sheet = Image.new("RGB", (w, h * len(picks)))
    for i, fr in enumerate(picks):
        sheet.paste(fr, (0, i * h))
    palette = sheet.quantize(colors=255, method=Image.Quantize.MEDIANCUT)
    q = [fr.quantize(palette=palette, dither=Image.Dither.NONE) for fr in frames]
    q[0].save(path, save_all=True, append_images=q[1:], duration=FRAME_MS, loop=0,
              optimize=False, disposal=1)
    # gifsicle (optional) shrinks the file several times, losslessly
    if shutil.which("gifsicle"):
        subprocess.run(["gifsicle", "-b", "-O3", path], check=True)


def slug(name):
    return re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")


def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    for style in load_styles():
        path = os.path.join(OUT_DIR, slug(style["name"]) + ".gif")
        save_gif(render(style), path)
        print("%-14s %s  %d KB" % (style["name"], os.path.relpath(path, ROOT), os.path.getsize(path) // 1024))


if __name__ == "__main__":
    main()
