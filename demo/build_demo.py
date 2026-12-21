#!/usr/bin/env python3
"""Record and compose the coterie.nvim README demo GIF.

The terminal part is recorded from a real Neovim TUI by VHS, driven by the
deterministic ACP agent in demo/demo_acp_agent.py. An arcade monochrome frame,
scene labels, and commentary captions are composed around the recording with
Pillow + ffmpeg.

Usage (from the repository root):
    python3 demo/build_demo.py

Requirements: Neovim, VHS, ffmpeg/ffprobe, Pillow, numpy. The arcade fonts in
demo/fonts/ are vendored (Press Start 2P, Silkscreen, VT323; SIL OFL).

Builds are cached automatically: the VHS terminal recording is reused when the
tape and demo agent have not changed, and unchanged outputs return immediately.
Pass --fresh to force a full re-record and re-encode.

Outputs:
    assets/coterie-demo.gif
    assets/coterie-demo.mp4
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import random
import shutil
import subprocess
import time
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent.parent
WORK = Path(os.environ.get("COTERIE_DEMO_WORK", "/tmp/opencode/coterie-demo"))
ASSETS = ROOT / "assets"
FONT_DIR = ROOT / "demo" / "fonts"

W, H = 1280, 800
TERM_W, TERM_H = 1200, 590
TERM_X, TERM_Y = 40, 92
CARD_TOP, CARD_BOTTOM = 64, 682
PANEL_X, PANEL_W = 40, 1200
PANEL_TOP, PANEL_BOTTOM = 692, 790
INTRO_SECONDS = 4.2
XFADE = 0.5

# Arcade monochrome phosphor palette: one green hue, plus off-white and black.
INK = "#050a07"
INK_SOFT = "#07110b"
PANEL_BG = "#08130d"
GRID_DIM = "#143322"
PHOSPHOR_DARK = "#1f4a33"
PHOSPHOR_DIM = "#4f9e68"
PHOSPHOR_MID = "#7bd695"
PHOSPHOR = "#9dff8a"
PHOSPHOR_PALE = "#e9ffe5"
BORDER = "#3f8a5a"

FONT_PIXEL_BOLD = str(FONT_DIR / "Silkscreen-Bold.ttf")
FONT_PIXEL = str(FONT_DIR / "Silkscreen-Regular.ttf")
FONT_HUD = str(FONT_DIR / "PressStart2P-Regular.ttf")
FONT_BODY = str(FONT_DIR / "VT323-Regular.ttf")


def font(path: str, size: int) -> ImageFont.FreeTypeFont:
    return ImageFont.truetype(path, size)


def hex_rgb(value: str, alpha: int = 255) -> tuple[int, int, int, int]:
    value = value.lstrip("#")
    return (int(value[0:2], 16), int(value[2:4], 16), int(value[4:6], 16), alpha)


class Tape:
    def __init__(self) -> None:
        self.lines: list[str] = []
        self.t = 0.0

    def raw(self, line: str) -> None:
        self.lines.append(line)

    def sleep(self, seconds: float) -> None:
        ms = int(round(seconds * 1000))
        self.lines.append(f"Sleep {ms}ms")
        self.t += ms / 1000.0

    def type_text(self, text: str, ms: int = 15) -> None:
        escaped = text.replace("\\", "\\\\").replace('"', '\\"')
        self.lines.append(f'Type@{ms}ms "{escaped}"')
        self.t += len(text) * ms / 1000.0

    def press(self, chars: str) -> None:
        escaped = chars.replace("\\", "\\\\").replace('"', '\\"')
        self.lines.append(f'Type@0ms "{escaped}"')
        self.t += 0.02

    def key(self, name: str) -> None:
        self.lines.append(name)
        self.t += 0.02

    def cmd(self, text: str, ms: int = 6) -> None:
        self.type_text(text, ms)
        self.key("Enter")

    def mark(self, name: str, times: dict[str, float]) -> None:
        times[name] = self.t


def build_tape(times: dict[str, float]) -> Tape:
    tape = Tape()
    state = WORK / "state"
    data = WORK / "data"
    cache = WORK / "cache"
    tape.raw(f'Output "{WORK / "terminal.mp4"}"')
    tape.raw('Set Shell "bash"')
    tape.raw("Set FontSize 19")
    tape.raw('Set FontFamily "Iosevka"')
    tape.raw(f"Set Width {TERM_W}")
    tape.raw(f"Set Height {TERM_H}")
    tape.raw("Set Padding 0")
    tape.raw('Set Theme "Catppuccin Mocha"')
    tape.raw("Set Framerate 30")
    tape.raw("Set TypingSpeed 15ms")
    tape.raw("Set CursorBlink false")
    tape.raw("")
    tape.raw("Hide")
    launch = (
        f"env XDG_STATE_HOME={state} XDG_DATA_HOME={data} XDG_CACHE_HOME={cache} "
        "nvim -u demo/init.lua"
    )
    tape.raw(f'Type@0ms "{launch}"')
    tape.raw("Enter")
    tape.raw("Sleep 1200ms")
    tape.raw("Show")

    # The recording clock starts here.
    tape.t = 0.0
    tape.sleep(0.8)
    tape.cmd(":Acp forge", 10)
    tape.sleep(1.6)
    tape.sleep(0.6)
    tape.mark("open_done", times)

    # Scene 1: plain buffer, send, streamed reply, inline diff.
    tape.press("i")
    tape.type_text("Add a retry helper to lua/http.lua and wire it into the client.", 28)
    tape.key("Escape")
    tape.sleep(0.45)
    tape.cmd(":w", 25)
    tape.mark("send_1", times)
    tape.sleep(6.6)
    tape.sleep(1.2)
    tape.mark("reply_1", times)

    tape.cmd(":Acp diffs on", 10)
    tape.sleep(1.3)
    tape.mark("diff_on", times)
    tape.sleep(4.0)
    tape.cmd(":Acp diffs off", 10)
    tape.sleep(1.4)
    tape.mark("diff_off", times)

    # Scene 2: inline question, answered in place, queued follow-up.
    tape.press("G")
    tape.press("i")
    tape.type_text("Add tests for the retry helper.", 28)
    tape.key("Escape")
    tape.sleep(0.35)
    tape.cmd(":w", 25)
    tape.mark("tests_sent", times)
    tape.sleep(2.2)
    tape.mark("question", times)
    tape.sleep(3.0)
    tape.press("i")
    tape.type_text("4", 40)
    tape.key("Escape")
    tape.sleep(0.35)
    tape.cmd(":w", 25)
    tape.mark("answer_sent", times)
    tape.sleep(1.6)

    tape.press("G")
    tape.press("i")
    tape.type_text("Also add a changelog entry.", 28)
    tape.key("Escape")
    tape.sleep(0.35)
    tape.cmd(":w", 25)
    tape.mark("queue_sent", times)
    tape.sleep(1.0)
    tape.sleep(2.8)
    tape.sleep(2.2)
    tape.sleep(2.4)
    tape.press("G")
    tape.sleep(2.6)
    tape.mark("queue_done", times)

    # Scene 3: search, edit an earlier message, rewind and resend.
    tape.type_text("?Also add", 30)
    tape.key("Enter")
    tape.sleep(2.2)
    tape.mark("search_done", times)
    tape.press("A")
    tape.sleep(0.4)
    tape.type_text(" Mention the retry default.", 26)
    tape.sleep(0.5)
    tape.key("Escape")
    tape.sleep(2.4)
    tape.mark("edit_done", times)
    tape.cmd(":w", 25)
    tape.mark("rewind_sent", times)
    tape.sleep(1.0)
    tape.sleep(3.2)
    tape.sleep(2.2)
    tape.mark("rewind_done", times)

    # Scene 4: model, effort, then a different harness; same thread.
    tape.cmd(":Acp model forge-pro", 10)
    tape.sleep(2.0)
    tape.cmd(":Acp effort high", 10)
    tape.sleep(2.0)
    tape.sleep(1.4)
    tape.mark("model_done", times)
    tape.cmd(":Acp harness atlas", 10)
    tape.sleep(2.8)
    tape.sleep(2.2)
    tape.mark("harness_done", times)
    tape.press("G")
    tape.press("i")
    tape.type_text("Summarize what changed.", 28)
    tape.key("Escape")
    tape.sleep(0.4)
    tape.cmd(":w", 25)
    tape.mark("summary_sent", times)
    tape.sleep(3.2)
    tape.press("G")
    tape.sleep(3.8)
    tape.mark("end", times)
    return tape


# ---------------------------------------------------------------------------
# Overlay rendering


SPRITES = [
    [
        "..XXXX..",
        ".XXXXXX.",
        "XX.XX.XX",
        "XXXXXXXX",
        ".XX..XX.",
        "..X..X..",
        ".X.XX.X.",
        "X.X..X.X",
    ],
    [
        "..X..X..",
        "...XX...",
        ".XXXXXX.",
        "XX.XX.XX",
        "XXXXXXXX",
        "..XXXX..",
        ".XX..XX.",
        "XX....XX",
    ],
    [
        "...XX...",
        "..XXXX..",
        ".XXXXXX.",
        "XX.XX.XX",
        "XXXXXXXX",
        "..X..X..",
        ".X.XX.X.",
        "X.X..X.X",
    ],
]


def draw_sprite(
    d: ImageDraw.ImageDraw,
    x: int,
    y: int,
    pattern: list[str],
    scale: int,
    fill: str,
    alpha: int = 255,
) -> None:
    color = hex_rgb(fill, alpha)
    for row, line in enumerate(pattern):
        for col, ch in enumerate(line):
            if ch == "X":
                d.rectangle(
                    [x + col * scale, y + row * scale, x + (col + 1) * scale - 1, y + (row + 1) * scale - 1],
                    fill=color,
                )


def add_scanlines(img: Image.Image, alpha: int = 26, step: int = 4) -> Image.Image:
    overlay = Image.new("RGBA", img.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(overlay)
    for y in range(1, img.size[1], step):
        d.line([(0, y), (img.size[0], y)], fill=(0, 0, 0, alpha))
    return Image.alpha_composite(img.convert("RGBA"), overlay).convert("RGB")


def make_background() -> Image.Image:
    img = Image.new("RGB", (W, H), INK)
    draw = ImageDraw.Draw(img)
    top = (4, 9, 6)
    bottom = (7, 17, 12)
    for y in range(H):
        f = y / (H - 1)
        color = tuple(int(top[i] + (bottom[i] - top[i]) * f) for i in range(3))
        draw.line([(0, y), (W, y)], fill=color)

    def glow(cx: int, cy: int, rx: int, ry: int, color: str, alpha: int, blur: int) -> None:
        layer = Image.new("RGBA", (W, H), (0, 0, 0, 0))
        d = ImageDraw.Draw(layer)
        d.ellipse([cx - rx, cy - ry, cx + rx, cy + ry], fill=hex_rgb(color, alpha))
        layer = layer.filter(ImageFilter.GaussianBlur(blur))
        img.paste(Image.alpha_composite(img.convert("RGBA"), layer).convert("RGB"))

    glow(640, 360, 560, 360, "#1e6a48", 78, 170)
    glow(80, 50, 270, 190, "#2bd67b", 30, 120)
    glow(1210, 760, 280, 190, "#2bd67b", 26, 120)

    # Pixel starfield: tiny squares and plus-shaped glints in the phosphor hue.
    rng = random.Random(1978)
    stars = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    sd = ImageDraw.Draw(stars)
    for _ in range(96):
        x = rng.randrange(8, W - 8)
        y = rng.randrange(6, H - 8)
        size = rng.choice([2, 2, 3, 4])
        color = rng.choice([PHOSPHOR_DIM, PHOSPHOR_MID, "#2b6b4a"])
        alpha = rng.randrange(70, 195)
        sd.rectangle([x, y, x + size - 1, y + size - 1], fill=hex_rgb(color, alpha))
        if rng.random() < 0.22:
            sd.rectangle([x - 3, y + size // 2, x + size + 2, y + size // 2], fill=hex_rgb(color, alpha // 2))
            sd.rectangle([x + size // 2, y - 3, x + size // 2, y + size + 2], fill=hex_rgb(color, alpha // 2))
    img = Image.alpha_composite(img.convert("RGBA"), stars).convert("RGB")
    return add_scanlines(img, alpha=24, step=4)


def add_card_shadow(base: Image.Image) -> Image.Image:
    """Hard pixel-step shadow behind the arcade monitor card."""
    img = base.copy().convert("RGBA")
    d = ImageDraw.Draw(img)
    off = 10
    d.rectangle(
        [TERM_X + off, CARD_TOP + off, TERM_X + TERM_W + off, CARD_BOTTOM + off],
        fill="#020604",
    )
    return img.convert("RGB")


def make_frame(base: Image.Image) -> Image.Image:
    frame = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    d = ImageDraw.Draw(frame)

    # Plain pixel wordmark in the top bar.
    brand_font = font(FONT_PIXEL_BOLD, 24)
    d.text((40, 42), "coterie.nvim", font=brand_font, fill=PHOSPHOR_PALE, anchor="ls")

    # Arcade monitor chrome strip.
    d.rectangle([TERM_X, CARD_TOP, TERM_X + TERM_W, TERM_Y], fill="#0a1710")
    for y in range(CARD_TOP + 3, TERM_Y, 4):
        d.line([(TERM_X + 2, y), (TERM_X + TERM_W - 2, y)], fill=(0, 0, 0, 44))
    d.rectangle([TERM_X + 12, CARD_TOP + 7, TERM_X + 46, CARD_TOP + 21], fill=PHOSPHOR)
    d.text((TERM_X + 29, CARD_TOP + 14), "P1", font=font(FONT_HUD, 8), fill=INK, anchor="mm")
    hud_font = font(FONT_PIXEL, 12)
    x = TERM_X + 58
    for seg, color in [("NVIM", PHOSPHOR_PALE), (" // ", PHOSPHOR_DIM), ("COTERIE.NVIM", PHOSPHOR_MID)]:
        d.text((x, CARD_TOP + 19), seg, font=hud_font, fill=color, anchor="ls")
        x += d.textlength(seg, font=hud_font)
    d.text((TERM_X + TERM_W - 14, CARD_TOP + 19), "CRT-80", font=hud_font, fill=PHOSPHOR_DIM, anchor="rs")

    # Monitor border and pixel-step accent.
    d.rectangle([TERM_X - 2, CARD_TOP - 2, TERM_X + TERM_W + 1, CARD_BOTTOM + 1], outline=BORDER, width=2)
    d.line([(TERM_X, TERM_Y - 1), (TERM_X + TERM_W, TERM_Y - 1)], fill=BORDER, width=1)
    for cx, cy in [(TERM_X - 2, CARD_TOP - 2), (TERM_X + TERM_W + 1, CARD_TOP - 2)]:
        d.rectangle([cx - 2, cy - 2, cx + 2, cy + 2], fill=PHOSPHOR)

    # Commentary panel.
    panel = [PANEL_X, PANEL_TOP, PANEL_X + PANEL_W, PANEL_BOTTOM]
    d.rectangle(panel, fill=PANEL_BG)
    for y in range(PANEL_TOP + 3, PANEL_BOTTOM, 4):
        d.line([(PANEL_X + 2, y), (PANEL_X + PANEL_W - 2, y)], fill=(0, 0, 0, 48))
    d.rectangle(panel, outline=BORDER, width=2)
    d.rectangle([PANEL_X + 5, PANEL_TOP + 5, PANEL_X + PANEL_W - 5, PANEL_BOTTOM - 5], outline=GRID_DIM, width=1)
    d.text((PANEL_X + 24, PANEL_TOP + 23), "> COMMENTARY", font=font(FONT_HUD, 10), fill=PHOSPHOR_MID, anchor="ls")

    # A little coterie of pixel agents on the right edge of the panel.
    sprite_x = PANEL_X + PANEL_W - 102
    for index, color in enumerate([PHOSPHOR_DIM, PHOSPHOR, PHOSPHOR_DIM]):
        draw_sprite(d, sprite_x + index * 26, PANEL_TOP + 46, SPRITES[index % len(SPRITES)], 2, color)
    return frame


def draw_scene_label(scene: dict) -> Image.Image:
    img = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    fnt = font(FONT_HUD, 10)
    right = TERM_X + TERM_W
    baseline = 42
    name = scene["name"].upper()
    segments = [
        (f"STAGE {scene['num']}", PHOSPHOR),
        (" // ", PHOSPHOR_DIM),
        (name, PHOSPHOR_PALE),
    ]
    widths = [d.textlength(text, font=fnt) for text, _ in segments]
    x = right - sum(widths)
    for (text, color), width in zip(segments, widths):
        d.text((x, baseline), text, font=fnt, fill=color, anchor="ls")
        x += width
    return img


def parse_rich(text: str) -> list[tuple[str, str]]:
    parts: list[tuple[str, str]] = []
    for index, chunk in enumerate(text.split("`")):
        if chunk:
            parts.append(("code" if index % 2 else "body", chunk))
    return parts


def rich_width(d: ImageDraw.ImageDraw, text: str, size: int = 36) -> float:
    body_font = font(FONT_BODY, size)
    code_font = font(FONT_PIXEL_BOLD, 20)
    send_font = font(FONT_PIXEL_BOLD, 22)
    total = 0.0
    for kind, chunk in parse_rich(text):
        if kind == "body":
            total += d.textlength(chunk, font=body_font)
        elif chunk == ":w":
            total += d.textlength(chunk, font=send_font) + 26
        else:
            total += d.textlength(chunk, font=code_font) + 20
    return total


def draw_rich_line(d: ImageDraw.ImageDraw, x: int, baseline: int, text: str, size: int = 36) -> None:
    body_font = font(FONT_BODY, size)
    code_font = font(FONT_PIXEL_BOLD, 20)
    send_font = font(FONT_PIXEL_BOLD, 22)
    cx = x
    for kind, chunk in parse_rich(text):
        if kind == "body":
            d.text((cx, baseline), chunk, font=body_font, fill=PHOSPHOR_PALE, anchor="ls")
            cx += d.textlength(chunk, font=body_font)
        elif chunk == ":w":
            # The send key gets the brightest, chunkiest keycap in the panel.
            w = d.textlength(chunk, font=send_font)
            d.rectangle([cx - 2, baseline - 28, cx + w + 16, baseline + 9], fill=PHOSPHOR_PALE)
            d.rectangle([cx - 5, baseline - 31, cx + w + 19, baseline + 12], outline=PHOSPHOR, width=2)
            d.text((cx + 7, baseline + 1), chunk, font=send_font, fill=INK, anchor="ls")
            cx += w + 26
        else:
            w = d.textlength(chunk, font=code_font)
            d.rectangle([cx, baseline - 25, cx + w + 12, baseline + 6], fill=PHOSPHOR)
            d.rectangle([cx - 3, baseline - 28, cx + w + 15, baseline + 9], outline=PHOSPHOR_DIM, width=1)
            d.text((cx + 6, baseline), chunk, font=code_font, fill=INK, anchor="ls")
            cx += w + 20


def make_caption(text: str) -> Image.Image:
    img = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    draw_rich_line(d, PANEL_X + 24, PANEL_TOP + 76, text, size=36)
    return img


def make_intro(base: Image.Image) -> Image.Image:
    img = base.copy().convert("RGBA")
    cx = W // 2

    # A row of little arcade agents: a coterie.
    sprite_patterns = [SPRITES[0], SPRITES[1], SPRITES[2], SPRITES[1], SPRITES[0]]
    sprite_colors = [PHOSPHOR_DIM, PHOSPHOR, PHOSPHOR_PALE, PHOSPHOR, PHOSPHOR_DIM]
    sprite_w = 32
    gap = 14
    total_w = len(sprite_patterns) * sprite_w + (len(sprite_patterns) - 1) * gap
    x0 = cx - total_w // 2
    d = ImageDraw.Draw(img)
    for index, (pattern, color) in enumerate(zip(sprite_patterns, sprite_colors)):
        draw_sprite(d, x0 + index * (sprite_w + gap), 268, pattern, 4, color)

    word_font = font(FONT_PIXEL_BOLD, 108)
    first, second = "coterie", ".nvim"
    total = d.textlength(first + second, font=word_font)
    x = cx - total / 2
    baseline = 452
    first_w = d.textlength(first, font=word_font)

    # Phosphor bloom behind the wordmark.
    bloom = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    bd = ImageDraw.Draw(bloom)
    bd.text((x, baseline), first + second, font=word_font, fill=hex_rgb(PHOSPHOR, 175), anchor="ls")
    bloom = bloom.filter(ImageFilter.GaussianBlur(14))
    img = Image.alpha_composite(img, bloom)
    d = ImageDraw.Draw(img)

    # Hard pixel offset, then crisp phosphor lettering.
    d.text((x + 7, baseline + 7), first + second, font=word_font, fill=PHOSPHOR_DARK, anchor="ls")
    d.text((x, baseline), first, font=word_font, fill=PHOSPHOR_PALE, anchor="ls")
    d.text((x + first_w, baseline), second, font=word_font, fill=PHOSPHOR, anchor="ls")

    d.text(
        (cx, 532),
        "Chat with a coding agent in a plain Neovim buffer.",
        font=font(FONT_BODY, 42),
        fill="#b9efc2",
        anchor="ms",
    )
    return img.convert("RGB")


# ---------------------------------------------------------------------------
# ffmpeg composition


def run(cmd: list[str]) -> None:
    print("+", " ".join(cmd[:8]), "..." if len(cmd) > 8 else "")
    subprocess.run(cmd, check=True, cwd=ROOT)


def probe_duration(path: Path) -> float:
    out = subprocess.check_output(
        [
            "ffprobe",
            "-v",
            "error",
            "-show_entries",
            "format=duration",
            "-of",
            "default=noprint_wrappers=1:nokey=1",
            str(path),
        ],
        text=True,
    )
    return float(out.strip())


def analyze_terminal(path: Path) -> tuple[float, dict[str, float]]:
    """Find real action timestamps in the VHS recording.

    VHS does not keep the tape clock exactly (typing and terminal redraws are
    captured at its own frame cadence), so the overlays follow what actually
    happened in the video: the winbar activity colour, the QUESTION / queue /
    EDIT badges, the inline diff colours, and the command line.
    """
    width, height = TERM_W, TERM_H
    probe = subprocess.check_output(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=r_frame_rate",
            "-of",
            "default=noprint_wrappers=1:nokey=1",
            str(path),
        ],
        text=True,
    ).strip()
    num, _, den = probe.partition("/")
    fps = float(num) / float(den or 1)
    proc = subprocess.Popen(
        ["ffmpeg", "-v", "error", "-i", str(path), "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
        stdout=subprocess.PIPE,
    )
    frames: list[dict] = []
    bg = np.array([29, 28, 45], dtype=int)
    while True:
        buf = proc.stdout.read(width * height * 3)
        if len(buf) < width * height * 3:
            break
        im = np.frombuffer(buf, dtype=np.uint8).reshape(height, width, 3)

        reg = im[6:18, 6:20].astype(int)
        sat = reg.max(axis=2) - reg.min(axis=2)
        ys, xs = np.where(sat > 35)
        if len(xs) == 0:
            act = "none"
        else:
            cols = reg[ys, xs]
            rg = float((cols[:, 0] - cols[:, 1]).mean())
            act = "busy" if rg > 15 else ("idle" if rg < -15 else "alert")

        top = im[0:24, 700:1200].astype(int)
        mask = np.abs(top - bg).sum(axis=2) > 50
        cols = top[mask]
        mauve = int(((cols[:, 2] > cols[:, 1] + 35) & (cols[:, 0] > cols[:, 1] + 30)).sum()) if len(cols) else 0

        tr = im[0:24, 1000:1200].astype(int)
        mask2 = np.abs(tr - bg).sum(axis=2) > 50
        cols2 = tr[mask2]
        tr_n = int(len(cols2))
        yellow = int(((cols2[:, 0] > cols2[:, 1] + 10) & (cols2[:, 1] > cols2[:, 2] + 15)).sum()) if len(cols2) else 0

        body = im[28:520, 0:500].astype(int)
        green = int(((body[:, :, 1] > body[:, :, 0] + 25) & (body[:, :, 1] > body[:, :, 2] + 25)).sum())

        cmd = im[568:590, 0:500].astype(int)
        cmd_mask = (np.abs(cmd - bg).sum(axis=2) > 45).astype(np.uint8)
        cmd_n = int(cmd_mask.sum())

        status = im[542:570, 0:1200].astype(int)
        status_bg = np.array([24, 23, 40], dtype=int)
        status_mask = (np.abs(status - status_bg).sum(axis=2) > 60).astype(np.uint8)
        status_sig = hashlib.md5(status_mask.tobytes()).hexdigest()

        frames.append(
            {
                "act": act,
                "question": mauve > 50,
                "queue": tr_n > 100 and mauve <= 50 and yellow <= 50,
                "edit": yellow > 100,
                "diff": green > 500,
                "cmd_n": cmd_n,
                "status_sig": status_sig,
            }
        )
    if proc.wait() != 0:
        raise RuntimeError("could not decode the VHS recording")
    if not frames:
        raise RuntimeError("the VHS recording has no frames")

    def first(pred, start: int = 0) -> int:
        for i in range(max(0, start), len(frames)):
            if pred(frames[i]):
                return i
        raise RuntimeError("could not locate a demo event in the VHS recording")

    open_i = first(lambda f: f["act"] == "idle")
    send_1_i = first(lambda f: f["act"] == "busy", open_i)
    diff_on_i = first(lambda f: f["diff"], send_1_i)
    diff_off_i = first(lambda f: not f["diff"], diff_on_i)
    tests_i = first(lambda f: f["act"] == "busy", diff_off_i)
    question_i = first(lambda f: f["question"], tests_i)
    answer_i = first(lambda f: not f["question"], question_i)
    queue_i = first(lambda f: f["queue"], answer_i)
    queue_idle_i = first(lambda f: not f["queue"] and f["act"] == "idle", queue_i)
    # The script jumps back to the draft (G) after the queued reply lands.
    queue_status_sig = frames[min(len(frames) - 1, queue_idle_i + 1)]["status_sig"]
    queue_done_i = first(
        lambda f: f["status_sig"] != queue_status_sig,
        queue_idle_i + int(0.4 * fps),
    )
    edit_i = first(lambda f: f["edit"], queue_done_i)
    rewind_sent_i = first(lambda f: f["act"] == "busy", edit_i)
    rewind_done_i = first(lambda f: f["act"] == "idle", rewind_sent_i)

    base_cmd_n = frames[min(len(frames) - 1, rewind_done_i + int(0.3 * fps))]["cmd_n"]
    model_cmd_i = first(
        lambda f: f["cmd_n"] > base_cmd_n + 150,
        rewind_done_i + int(0.4 * fps),
    )
    busy_after_model = [i for i in range(model_cmd_i, len(frames)) if frames[i]["act"] == "busy"]
    if not busy_after_model:
        raise RuntimeError("could not locate the final prompt in the VHS recording")
    summary_sent_i = busy_after_model[-1]

    events = {
        "open_done": open_i / fps,
        "send_1": send_1_i / fps,
        "diff_on": diff_on_i / fps,
        "diff_off": diff_off_i / fps,
        "tests_sent": tests_i / fps,
        "question": question_i / fps,
        "answer_sent": answer_i / fps,
        "queue_sent": queue_i / fps,
        "queue_done": queue_done_i / fps,
        "edit_start": edit_i / fps,
        "rewind_sent": rewind_sent_i / fps,
        "rewind_done": rewind_done_i / fps,
        "model_cmd_start": model_cmd_i / fps,
        "summary_sent": summary_sent_i / fps,
        "end": len(frames) / fps,
    }
    return len(frames) / fps, events


def compose_final(
    intro_png: Path,
    base_png: Path,
    terminal: Path,
    frame_png: Path,
    term_duration: float,
    scenes: list[dict],
    captions: list[dict],
    out_path: Path,
) -> None:
    """Build the final MP4 in one ffmpeg pass: overlays, intro xfade, fade-out."""
    inputs: list[str] = []
    filters: list[str] = []
    idx = 0

    def add_image_input(path: Path, seconds: float) -> int:
        nonlocal idx
        inputs.extend(["-loop", "1", "-framerate", "25", "-t", f"{seconds:.3f}", "-i", str(path)])
        i = idx
        idx += 1
        return i

    intro = add_image_input(intro_png, INTRO_SECONDS)
    bg = add_image_input(base_png, term_duration)
    inputs.extend(["-i", str(terminal)])
    term = idx
    idx += 1
    frame = add_image_input(frame_png, term_duration)

    filters.append(f"[{intro}:v]fps=25,format=yuv420p,settb=AVTB,setpts=PTS-STARTPTS[intro]")
    filters.append(f"[{bg}:v]format=rgba,trim=duration={term_duration:.3f},setpts=PTS-STARTPTS[bg]")
    filters.append(f"[{term}:v]fps=25,format=rgba,settb=AVTB,setpts=PTS-STARTPTS[term]")
    filters.append(f"[bg][term]overlay={TERM_X}:{TERM_Y}:shortest=1:format=auto[card]")
    filters.append(f"[card][{frame}:v]overlay=0:0:format=auto[withframe]")
    current = "withframe"

    overlays: list[tuple[int, float, float]] = []
    for scene in scenes:
        overlays.append((add_image_input(scene["png"], term_duration), scene["start"], scene["end"]))
    for caption in captions:
        overlays.append((add_image_input(caption["png"], term_duration), caption["start"], caption["end"]))

    for n, (i, start, end) in enumerate(overlays):
        start = max(0.0, start)
        end = min(term_duration, end)
        fade = min(0.18, max(0.0, (end - start) / 3))
        label = f"ov{n}"
        filters.append(
            f"[{i}:v]format=rgba,"
            f"fade=t=in:st={start:.3f}:d={fade:.3f}:alpha=1,"
            f"fade=t=out:st={max(start, end - fade):.3f}:d={fade:.3f}:alpha=1[{label}]"
        )
        next_label = f"mix{n}"
        filters.append(
            f"[{current}][{label}]overlay=0:0:format=auto:"
            f"enable='between(t,{start:.3f},{end:.3f})'[{next_label}]"
        )
        current = next_label

    offset = INTRO_SECONDS - XFADE
    total = INTRO_SECONDS + term_duration - XFADE
    fade_start = max(0.0, total - 0.8)
    filters.append(f"[{current}]format=yuv420p,settb=AVTB,setpts=PTS-STARTPTS[term_out]")
    filters.append(f"[intro][term_out]xfade=transition=fade:duration={XFADE}:offset={offset:.3f}[x1]")
    filters.append(f"[x1]fade=t=out:st={fade_start:.3f}:d=0.8:color=0x050a07[out]")

    script = WORK / "final.filter"
    script.write_text(";\n".join(filters), encoding="utf-8")
    run(
        [
            "ffmpeg",
            "-y",
            "-v",
            "error",
            *inputs,
            "-filter_complex_script",
            str(script),
            "-map",
            "[out]",
            "-t",
            f"{total:.3f}",
            "-r",
            "25",
            "-c:v",
            "libx264",
            "-preset",
            "veryfast",
            "-crf",
            "18",
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            "-an",
            str(out_path),
        ]
    )


def make_gif(mp4: Path, gif: Path, fps: int = 12, colors: int = 112) -> None:
    vf = (
        f"fps={fps},scale=1024:640:flags=lanczos,split[s0][s1];"
        f"[s0]palettegen=max_colors={colors}:stats_mode=diff:reserve_transparent=0[p];"
        "[s1][p]paletteuse=dither=bayer:bayer_scale=3:diff_mode=rectangle"
    )
    run(
        [
            "ffmpeg",
            "-y",
            "-v",
            "error",
            "-i",
            str(mp4),
            "-filter_complex",
            vf,
            "-loop",
            "0",
            str(gif),
        ]
    )


def recording_fingerprint(tape_lines: list[str]) -> str:
    digest = hashlib.sha256()
    digest.update("\n".join(tape_lines).encode("utf-8"))
    for path in (ROOT / "demo" / "demo_acp_agent.py", ROOT / "demo" / "init.lua"):
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser(description="Build the coterie.nvim README demo GIF and MP4.")
    parser.add_argument(
        "--fresh",
        action="store_true",
        help="re-record the VHS terminal even when a cached recording matches the current tape",
    )
    args = parser.parse_args()
    started = time.time()

    WORK.mkdir(parents=True, exist_ok=True)
    ASSETS.mkdir(exist_ok=True)

    times: dict[str, float] = {}
    tape = build_tape(times)
    tape_path = WORK / "coterie.tape"
    tape_path.write_text("\n".join(tape.lines) + "\n", encoding="utf-8")

    terminal = WORK / "terminal.mp4"
    cache_path = WORK / "terminal.cache.json"
    fingerprint = recording_fingerprint(tape.lines)
    final_mp4 = ASSETS / "coterie-demo.mp4"
    final_gif = ASSETS / "coterie-demo.gif"

    output_digest = hashlib.sha256(fingerprint.encode("utf-8"))
    output_digest.update((ROOT / "demo" / "build_demo.py").read_bytes())
    for png_font in sorted(FONT_DIR.glob("*.ttf")):
        output_digest.update(png_font.read_bytes())
    outputs_fp = output_digest.hexdigest()
    outputs_cache = WORK / "outputs.cache.json"
    if not args.fresh and final_mp4.exists() and final_gif.exists() and outputs_cache.exists():
        try:
            if json.loads(outputs_cache.read_text(encoding="utf-8")).get("fingerprint") == outputs_fp:
                print("Demo assets are up to date (pass --fresh to rebuild).")
                return 0
        except (OSError, ValueError):
            pass

    overlays = WORK / "overlays"
    if overlays.exists():
        shutil.rmtree(overlays)
    overlays.mkdir(parents=True)

    cached = False
    if not args.fresh and terminal.exists() and cache_path.exists():
        try:
            cached = json.loads(cache_path.read_text(encoding="utf-8")).get("fingerprint") == fingerprint
        except (OSError, ValueError):
            cached = False

    if cached:
        print("Reusing cached VHS recording (pass --fresh to re-record)")
    else:
        for name in ("state", "data", "cache"):
            scratch = WORK / name
            if scratch.exists():
                shutil.rmtree(scratch)
            scratch.mkdir()
        terminal.unlink(missing_ok=True)
        print(f"Recording terminal with VHS (tape clock {tape.t:.2f}s)...")
        run(["vhs", "-q", str(tape_path)])
        cache_path.write_text(json.dumps({"fingerprint": fingerprint}), encoding="utf-8")
    recorded_at = time.time()

    duration, events = analyze_terminal(terminal)
    print(f"VHS recording: {duration:.2f}s (tape clock {tape.t:.2f}s, cached={cached})")
    print("Detected events: " + ", ".join(f"{k}={v:.2f}s" for k, v in events.items()))

    base = make_background()
    base_png = overlays / "base.png"
    terminal_base = add_card_shadow(base)
    terminal_base.save(base_png)
    frame = make_frame(terminal_base)
    frame_png = overlays / "frame.png"
    frame.save(frame_png)

    # Caption/scene boundaries follow the detected action timestamps.
    scene_2_start = events["diff_off"] + 0.25
    scene_defs = [
        {"num": "01", "name": "Plain buffer", "start": 0.0, "end": scene_2_start},
        {"num": "02", "name": "Ask & queue", "start": scene_2_start, "end": events["queue_done"]},
        {"num": "03", "name": "Edit & rewind", "start": events["queue_done"], "end": events["model_cmd_start"]},
        {"num": "04", "name": "Swap agents", "start": events["model_cmd_start"], "end": duration},
    ]
    for scene in scene_defs:
        img = draw_scene_label(scene)
        path = overlays / f"scene_{scene['num']}.png"
        img.save(path)
        scene["png"] = path

    caption_defs = [
        {
            "name": "open",
            "start": 0.0,
            "end": events["open_done"] + 1.0,
            "text": "`:Acp forge` opens a plain buffer.",
        },
        {
            "name": "send",
            "start": events["open_done"] + 1.0,
            "end": events["send_1"] - 0.05,
            "text": "Type a prompt, then press `:w` to send.",
        },
        {
            "name": "reply",
            "start": events["send_1"] - 0.05,
            "end": events["diff_on"] - 0.05,
            "text": "Replies stream into the buffer with Markdown, code, and tool calls.",
        },
        {
            "name": "diffs",
            "start": events["diff_on"] - 0.05,
            "end": scene_2_start,
            "text": "Tool calls stay compact. Show edits inline with `:Acp diffs on`.",
        },
        {
            "name": "question",
            "start": scene_2_start,
            "end": events["answer_sent"] + 0.15,
            "text": "Questions appear in the transcript. Answer in place, then `:w`.",
        },
        {
            "name": "queue",
            "start": events["answer_sent"] + 0.15,
            "end": events["queue_done"],
            "text": "Keep working while it runs. `:w` queues a follow-up; it sends itself.",
        },
        {
            "name": "buffer",
            "start": events["queue_done"],
            "end": events["rewind_sent"],
            "text": "It's a real buffer: search, edit, yank, and quote with normal Vim keys.",
        },
        {
            "name": "rewind",
            "start": events["rewind_sent"],
            "end": events["model_cmd_start"],
            "text": "Edit an earlier message. Press `:w` to rewind and resend from there.",
        },
        {
            "name": "swap",
            "start": events["model_cmd_start"],
            "end": events["summary_sent"],
            "text": "Change model, effort, or harness mid-conversation. The thread stays put.",
        },
        {
            "name": "summary",
            "start": events["summary_sent"],
            "end": duration,
            "text": "Same conversation, new agent. Keep going.",
        },
    ]
    for caption in caption_defs:
        img = make_caption(caption["text"])
        path = overlays / f"caption_{caption['name']}.png"
        img.save(path)
        caption["png"] = path

    intro_png = overlays / "intro.png"
    make_intro(base).save(intro_png)
    prepared_at = time.time()

    compose_final(intro_png, base_png, terminal, frame_png, duration, scene_defs, caption_defs, final_mp4)
    composed_at = time.time()

    make_gif(final_mp4, final_gif)
    outputs_cache.write_text(json.dumps({"fingerprint": outputs_fp}), encoding="utf-8")
    finished_at = time.time()

    elapsed = finished_at - started
    print(f"Wrote {final_mp4.relative_to(ROOT)} ({final_mp4.stat().st_size / 1024 / 1024:.2f} MB)")
    print(f"Wrote {final_gif.relative_to(ROOT)} ({final_gif.stat().st_size / 1024 / 1024:.2f} MB)")
    print(f"Final duration: {probe_duration(final_mp4):.2f}s")
    print(
        "Stage times: "
        f"record={recorded_at - started:.1f}s, "
        f"analyze+overlays={prepared_at - recorded_at:.1f}s, "
        f"compose={composed_at - prepared_at:.1f}s, "
        f"gif={finished_at - composed_at:.1f}s, "
        f"total={elapsed:.1f}s"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
