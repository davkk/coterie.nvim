#!/usr/bin/env python3
"""Record and compose the coterie.nvim README demo GIF.

The terminal part is recorded from a real Neovim TUI by VHS, driven by the
deterministic ACP agent in demo/demo_acp_agent.py. The selected design is
composed around the recording with Pillow + ffmpeg: Cobalt Mono palette
(Jersey 15 + Share Tech Mono), Soft Zine surfaces, caption-top layout, and the
centered prompt intro.

Usage (from the repository root):
    python3 demo/build_demo.py

Requirements: Neovim, VHS, ffmpeg/ffprobe, Pillow, numpy. Fonts live in
demo/fonts/ (Jersey 15 and Share Tech Mono are SIL OFL; other fonts support
demo/design-explorer.html).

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
from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent.parent
WORK = Path(os.environ.get("COTERIE_DEMO_WORK", "/tmp/opencode/coterie-demo"))
ASSETS = ROOT / "assets"
FONT_DIR = ROOT / "demo" / "fonts"

W, H = 1280, 800
TERM_W, TERM_H = 1200, 590
TERM_X, TERM_Y = 40, 176
CAPTION_BOX = (40, 64, 1240, 162)
CAPTION_RADIUS = 12
INTRO_SECONDS = 3.8
XFADE = 0.5

# Chosen direction: Cobalt Mono palette, Soft Zine surface, Caption-top layout.
# The terminal itself stays on plain Neovim default colors (#14161b).
CANVAS = "#0c1422"
PANEL_BG = "#111c2e"
BORDER = "#263650"
BORDER_SOFT = "#1b2940"
TEXT = "#e7eefc"
MUTED = "#93a4c0"
ACCENT = "#7cc4ff"
ACCENT_PALE = "#d6ebff"
ACCENT_DEEP = "#4d9ee0"
ON_ACCENT = "#08111e"
ON_ACCENT_2 = "#08111e"
SHADOW = "#070b13"
DOT = "#262e3c"

FONT_DISPLAY = str(FONT_DIR / "Jersey15-Regular.ttf")
FONT_BODY = str(FONT_DIR / "ShareTechMono-Regular.ttf")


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

    def cmd(self, text: str, ms: int = 6, pre_enter: float = 0.0) -> None:
        self.type_text(text, ms)
        if pre_enter:
            self.sleep(pre_enter)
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
    # Plain Neovim colors on the same neutral dark background as the frame.
    theme = {
        "background": "#14161b",
        "foreground": "#e0e2ea",
        "cursor": "#7cc4ff",
        "selection": "#263650",
        "black": "#14161b",
        "red": "#ff7b7b",
        "green": "#9ad98a",
        "yellow": "#ffd28a",
        "blue": "#8ab4f8",
        "magenta": "#d8a0e8",
        "cyan": "#7fd6e0",
        "white": "#e0e2ea",
        "brightBlack": "#6b7280",
        "brightRed": "#ff9b9b",
        "brightGreen": "#b3f6c0",
        "brightYellow": "#ffe3b0",
        "brightBlue": "#a6dbff",
        "brightMagenta": "#e8bdf5",
        "brightCyan": "#a0e8ee",
        "brightWhite": "#ffffff",
    }
    tape.raw("Set Theme " + json.dumps(theme, separators=(",", ":")))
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
    tape.cmd(":Acp agent-a", 100)
    tape.sleep(1.8)
    tape.sleep(0.7)
    tape.mark("open_done", times)

    # Scene 1: plain buffer, send, streamed reply, inline diff.
    tape.press("i")
    tape.type_text("Add a retry helper to lua/http.lua and wire it into the client.", 40)
    tape.key("Escape")
    tape.sleep(0.5)
    tape.cmd(":w", 110, pre_enter=0.3)
    tape.mark("send_1", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(7.0)
    tape.sleep(1.2)
    tape.mark("reply_1", times)

    # Hover a tool call with K: open the floating preview, hold it, close it.
    tape.type_text("gg3j", 90)
    tape.sleep(0.8)
    tape.mark("hover_row", times)
    tape.type_text("K", 80)
    tape.sleep(0.4)
    tape.mark("hover_open", times)
    tape.sleep(4.2)
    tape.type_text("K", 80)
    tape.sleep(0.15)
    tape.type_text("K", 80)
    tape.sleep(1.0)
    tape.mark("hover_closed", times)

    tape.cmd(":Acp diffs on", 100)
    tape.sleep(1.4)
    tape.mark("diff_on", times)
    tape.sleep(4.5)
    tape.cmd(":Acp diffs off", 100)
    tape.sleep(1.5)
    tape.mark("diff_off", times)

    # Scene 2: inline question, answered in place, queued follow-up.
    tape.press("G")
    tape.press("i")
    tape.type_text("Add tests for the retry helper.", 40)
    tape.key("Escape")
    tape.sleep(0.4)
    tape.cmd(":w", 110, pre_enter=0.3)
    tape.mark("tests_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(2.4)
    tape.mark("question", times)
    tape.sleep(3.2)
    tape.press("i")
    tape.type_text("4", 40)
    tape.key("Escape")
    tape.sleep(0.4)
    tape.cmd(":w", 110, pre_enter=0.3)
    tape.mark("answer_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(1.6)

    tape.press("G")
    tape.press("i")
    tape.type_text("Also add a changelog entry.", 40)
    tape.key("Escape")
    tape.sleep(0.4)
    tape.cmd(":w", 110, pre_enter=0.3)
    tape.mark("queue_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(1.0)
    tape.sleep(2.8)
    tape.sleep(2.2)
    tape.sleep(0.6)
    tape.press("G")
    tape.sleep(2.8)
    tape.mark("queue_done", times)

    # Scene 3: search, edit an earlier message, rewind and resend.
    tape.type_text("?Also add", 50)
    tape.key("Enter")
    tape.sleep(2.4)
    tape.mark("search_done", times)
    tape.press("A")
    tape.sleep(0.45)
    tape.type_text(" Mention the retry default.", 36)
    tape.sleep(0.55)
    tape.key("Escape")
    tape.sleep(2.6)
    tape.mark("edit_done", times)
    tape.cmd(":w", 110, pre_enter=0.3)
    tape.mark("rewind_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(1.0)
    tape.sleep(3.4)
    tape.sleep(2.4)
    tape.mark("rewind_done", times)

    # Scene 4: model, effort, then a different harness with a handoff.
    tape.cmd(":Acp model pro", 100)
    tape.sleep(2.4)
    tape.cmd(":Acp effort high", 100)
    tape.sleep(2.4)
    tape.sleep(1.5)
    tape.mark("model_done", times)
    tape.cmd(":Acp harness agent-b", 100)
    tape.sleep(5.2)
    tape.mark("harness_done", times)
    # Open the folded handoff document, hold it, close it again.
    tape.type_text("/Handoff from", 50)
    tape.key("Enter")
    tape.sleep(1.6)
    tape.type_text("za", 50)
    tape.sleep(5.2)
    tape.type_text("za", 50)
    tape.sleep(1.4)
    tape.press("G")
    tape.press("i")
    tape.type_text("Summarize what changed.", 40)
    tape.key("Escape")
    tape.sleep(0.45)
    tape.cmd(":w", 110, pre_enter=0.3)
    tape.mark("summary_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(4.2)
    tape.press("G")
    tape.sleep(3.6)
    tape.mark("end", times)
    return tape


# ---------------------------------------------------------------------------
# Overlay rendering


def make_background(shadows: bool = False) -> Image.Image:
    """Cobalt canvas with the Soft Zine dot grid and optional card shadows."""
    img = Image.new("RGB", (W, H), CANVAS)
    d = ImageDraw.Draw(img)
    for y in range(10, H, 20):
        for x in range(10, W, 20):
            d.ellipse([x - 1, y - 1, x + 1, y + 1], fill=DOT)
    if shadows:
        layer = Image.new("RGBA", (W, H), (0, 0, 0, 0))
        ld = ImageDraw.Draw(layer)
        off = 8
        ld.rounded_rectangle(
            [CAPTION_BOX[0] + off, CAPTION_BOX[1] + off, CAPTION_BOX[2] + off, CAPTION_BOX[3] + off],
            radius=CAPTION_RADIUS,
            fill=SHADOW,
        )
        ld.rounded_rectangle(
            [TERM_X + off, TERM_Y + off, TERM_X + TERM_W - 1 + off, TERM_Y + TERM_H - 1 + off],
            radius=10,
            fill=SHADOW,
        )
        img = Image.alpha_composite(img.convert("RGBA"), layer).convert("RGB")
    return img


def rounded_mask(box: tuple[int, int, int, int], radius: int) -> Image.Image:
    mask = Image.new("L", (W, H), 0)
    ImageDraw.Draw(mask).rounded_rectangle(box, radius=radius, fill=255)
    return mask


def make_frame(base: Image.Image) -> Image.Image:
    frame = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    d = ImageDraw.Draw(frame)

    # Bold Cobalt wordmark in the top bar.
    brand_font = font(FONT_DISPLAY, 38)
    bbox = d.textbbox((0, 0), "coterie.nvim", font=brand_font, anchor="ls")
    baseline = round(32 - (bbox[1] + bbox[3]) / 2)
    x = 40
    d.text((x, baseline), "coterie", font=brand_font, fill=TEXT, anchor="ls")
    x += d.textlength("coterie", font=brand_font)
    d.text((x, baseline), ".nvim", font=brand_font, fill=ACCENT, anchor="ls")

    # Caption card: panel with a clipped 5px accent left border.
    d.rounded_rectangle(CAPTION_BOX, radius=CAPTION_RADIUS, fill=PANEL_BG)
    card_mask = rounded_mask(CAPTION_BOX, CAPTION_RADIUS)
    accent_layer = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    ImageDraw.Draw(accent_layer).rectangle(
        [CAPTION_BOX[0], CAPTION_BOX[1], CAPTION_BOX[0] + 4, CAPTION_BOX[3]],
        fill=ACCENT,
    )
    accent_layer.putalpha(ImageChops.multiply(accent_layer.getchannel("A"), card_mask))
    frame.alpha_composite(accent_layer)
    d = ImageDraw.Draw(frame)
    d.rounded_rectangle(CAPTION_BOX, radius=CAPTION_RADIUS, outline=BORDER, width=1)

    # Rounded monitor corners around the raw VHS terminal, then a 1px border.
    term_box = (TERM_X, TERM_Y, TERM_X + TERM_W - 1, TERM_Y + TERM_H - 1)
    border_box = (TERM_X - 1, TERM_Y - 1, TERM_X + TERM_W, TERM_Y + TERM_H)
    mask_term = rounded_mask(term_box, 10)
    mask_border = rounded_mask(border_box, 11)
    base_px = base.load()
    frame_px = frame.load()
    mt = mask_term.load()
    mb = mask_border.load()
    corners = [
        (border_box[0], border_box[1]),
        (border_box[2] - 12, border_box[1]),
        (border_box[0], border_box[3] - 12),
        (border_box[2] - 12, border_box[3] - 12),
    ]
    for cx, cy in corners:
        for y in range(cy, cy + 13):
            for x in range(cx, cx + 13):
                if not (0 <= x < W and 0 <= y < H):
                    continue
                inside_term = term_box[0] <= x <= term_box[2] and term_box[1] <= y <= term_box[3]
                if mb[x, y] == 0 or (inside_term and mt[x, y] == 0):
                    frame_px[x, y] = base_px[x, y] + (255,)
    d = ImageDraw.Draw(frame)
    d.rounded_rectangle(border_box, radius=11, outline=BORDER, width=1)
    return frame


def parse_rich(text: str) -> list[tuple[str, str]]:
    parts: list[tuple[str, str]] = []
    for index, chunk in enumerate(text.split("`")):
        if chunk:
            parts.append(("code" if index % 2 else "body", chunk))
    return parts


def rich_width(d: ImageDraw.ImageDraw, text: str, size: int = 27) -> float:
    body_font = font(FONT_BODY, size)
    key_font = font(FONT_BODY, 22)
    send_font = font(FONT_BODY, 25)
    total = 0.0
    for kind, chunk in parse_rich(text):
        if kind == "body":
            total += d.textlength(chunk, font=body_font)
        elif chunk == ":w":
            total += d.textlength(chunk, font=send_font) + 26
        else:
            total += d.textlength(chunk, font=key_font) + 20
    return total


def draw_rich_line(d: ImageDraw.ImageDraw, x: int, baseline: int, text: str, size: int = 27) -> None:
    body_font = font(FONT_BODY, size)
    key_font = font(FONT_BODY, 22)
    send_font = font(FONT_BODY, 25)
    cx = x
    for kind, chunk in parse_rich(text):
        if kind == "body":
            d.text((cx, baseline), chunk, font=body_font, fill=TEXT, anchor="ls")
            cx += d.textlength(chunk, font=body_font)
        elif chunk == ":w":
            # The send key gets the brightest, clearest keycap in the card.
            w = d.textlength(chunk, font=send_font)
            d.rounded_rectangle([cx - 2, baseline - 29, cx + w + 16, baseline + 13], radius=6, fill=ACCENT)
            d.rounded_rectangle([cx, baseline - 27, cx + w + 14, baseline + 11], radius=5, fill=ACCENT_PALE)
            d.text((cx + 7, baseline - 1), chunk, font=send_font, fill=ON_ACCENT_2, anchor="ls")
            cx += w + 26
        else:
            w = d.textlength(chunk, font=key_font)
            d.rounded_rectangle([cx, baseline - 24, cx + w + 12, baseline + 9], radius=6, fill=ACCENT)
            d.text((cx + 6, baseline), chunk, font=key_font, fill=ON_ACCENT, anchor="ls")
            cx += w + 20


def make_caption(text: str) -> Image.Image:
    img = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    body_font = font(FONT_BODY, 27)
    bbox = d.textbbox((0, 0), "Ag", font=body_font, anchor="ls")
    center = (CAPTION_BOX[1] + CAPTION_BOX[3]) // 2
    baseline = round(center - (bbox[1] + bbox[3]) / 2)
    draw_rich_line(d, CAPTION_BOX[0] + 5 + 24, baseline, text, size=27)
    return img


def make_intro(base: Image.Image) -> Image.Image:
    img = base.copy().convert("RGBA")
    font_size = 144
    word_font = font(FONT_DISPLAY, font_size)
    prompt = ">"
    first, second = "coterie", ".nvim"
    word = first + second
    d = ImageDraw.Draw(img)

    wb = d.textbbox((0, 0), word, font=word_font, anchor="ls")
    pb = d.textbbox((0, 0), prompt, font=word_font, anchor="ls")
    gap = round(font_size * 0.22)
    prompt_w = d.textlength(prompt, font=word_font)
    word_w = d.textlength(word, font=word_font)
    first_w = d.textlength(first, font=word_font)
    cursor_w = round(font_size * 0.34)
    cursor_h = round(font_size * 0.72)
    total = prompt_w + gap + word_w + gap + cursor_w
    x = (W - total) / 2
    word_x = x + prompt_w + gap
    cursor_x = word_x + word_w + gap

    glyph_center = H / 2
    word_baseline = round(glyph_center - (wb[1] + wb[3]) / 2)
    prompt_baseline = round(glyph_center - (pb[1] + pb[3]) / 2)
    cursor_top = round(glyph_center - cursor_h / 2)

    # Soft glow behind the block cursor.
    glow = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    gd = ImageDraw.Draw(glow)
    gd.rectangle(
        [cursor_x - 2, cursor_top - 2, cursor_x + cursor_w + 2, cursor_top + cursor_h + 2],
        fill=hex_rgb(ACCENT, 150),
    )
    glow = glow.filter(ImageFilter.GaussianBlur(14))
    img = Image.alpha_composite(img, glow)
    d = ImageDraw.Draw(img)

    # Soft Zine hard offset on the wordmark only.
    d.text((word_x + 8, word_baseline + 8), word, font=word_font, fill=SHADOW, anchor="ls")
    d.text((x, prompt_baseline), prompt, font=word_font, fill=ACCENT, anchor="ls")
    d.text((word_x, word_baseline), first, font=word_font, fill=TEXT, anchor="ls")
    d.text((word_x + first_w, word_baseline), second, font=word_font, fill=ACCENT, anchor="ls")
    d.rectangle([cursor_x, cursor_top, cursor_x + cursor_w - 1, cursor_top + cursor_h - 1], fill=ACCENT)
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
    EDIT badges, command-line typing bursts, and the status line.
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
    bg: np.ndarray | None = None
    status_bg: np.ndarray | None = None
    while True:
        buf = proc.stdout.read(width * height * 3)
        if len(buf) < width * height * 3:
            break
        im = np.frombuffer(buf, dtype=np.uint8).reshape(height, width, 3)
        if bg is None:
            # Derive the background colors from the recording itself so the
            # detector does not depend on a specific terminal palette.
            bg = np.median(im[80:500, 60:1140].reshape(-1, 3), axis=0).astype(int)
            status_bg = np.median(im[546:567, :].reshape(-1, 3), axis=0).astype(int)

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

        cmd = im[568:590, 0:500].astype(int)
        cmd_mask = (np.abs(cmd - bg).sum(axis=2) > 45).astype(np.uint8)
        cmd_n = int(cmd_mask.sum())

        status = im[542:570, 0:1200].astype(int)
        status_mask = (np.abs(status - status_bg).sum(axis=2) > 60).astype(np.uint8)
        status_sig = hashlib.md5(status_mask.tobytes()).hexdigest()

        frames.append(
            {
                "act": act,
                "question": mauve > 50,
                "queue": tr_n > 300 and mauve <= 50 and yellow <= 50,
                "edit": yellow > 100,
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

    def cmd_burst_end(start: int) -> int:
        """First frame after the next command-line typing burst."""
        plateau = max(2, int(0.5 * fps))
        i = max(1, start)
        while i < len(frames) - 1:
            if frames[i]["cmd_n"] > 200 and frames[i + 1]["cmd_n"] != frames[i]["cmd_n"]:
                changes = 0
                last_change = i
                j = i + 1
                while j < len(frames) and j - last_change <= plateau:
                    if frames[j]["cmd_n"] != frames[j - 1]["cmd_n"]:
                        changes += 1
                        last_change = j
                    j += 1
                if changes >= 2:
                    return last_change + 1
                i = j
            else:
                i += 1
        raise RuntimeError("could not locate a command-line burst in the VHS recording")

    def cmd_bursts(start: int) -> list[list[int]]:
        """Group command-line changes into typing bursts: [first, last, changes, min, max]."""
        plateau = max(2, int(0.75 * fps))
        groups: list[list[int]] = []
        cur: list[int] | None = None
        prev_n = frames[max(0, start - 1)]["cmd_n"]
        for i in range(max(1, start), len(frames)):
            n = frames[i]["cmd_n"]
            if n == prev_n:
                continue
            if cur is not None and i - cur[1] <= plateau:
                cur[1] = i
                cur[2] += 1
                cur[3] = min(cur[3], n)
                cur[4] = max(cur[4], n)
            else:
                if cur is not None:
                    groups.append(cur)
                cur = [i, i, 1, n, n]
            prev_n = n
        if cur is not None:
            groups.append(cur)
        return [g for g in groups if g[2] >= 2 and g[4] - g[3] > 150]

    if any(f["act"] == "none" for f in frames):
        none_i = first(lambda f: f["act"] == "none")
        open_i = first(lambda f: f["act"] == "idle", none_i)
    else:
        open_i = first(lambda f: f["act"] == "idle", first(lambda f: f["act"] == "busy"))
    send_1_i = first(lambda f: f["act"] == "busy", open_i)
    reply_1_i = first(lambda f: f["act"] == "idle", send_1_i)
    # `:Acp diffs on` and `:Acp diffs off` are the first two command-line bursts
    # after the first reply; timing them there avoids depending on theme colors.
    reply_bursts = cmd_bursts(reply_1_i)
    if not reply_bursts:
        raise RuntimeError("could not locate the diff command after the first reply")
    diff_on_cmd_start_i = reply_bursts[0][0]
    # Tape: close K preview, wait 1.0s, then type :Acp diffs on. Preview was open
    # for a 4.2s hold plus K,K close; shift back from the command typing start.
    hover_close_i = diff_on_cmd_start_i - int(1.0 * fps)
    hover_open_i = hover_close_i - int(4.43 * fps)
    diff_on_i = cmd_burst_end(reply_1_i)
    diff_off_i = cmd_burst_end(diff_on_i + 1)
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

    # After the rewind: `:Acp model`, `:Acp effort`, `:Acp harness`, the
    # `/Handoff` search, then the final `:w`. The first three bursts are the
    # model, effort, and harness commands.
    bursts = cmd_bursts(rewind_done_i + int(0.5 * fps))
    if len(bursts) < 3:
        raise RuntimeError(f"expected 3 command bursts after rewind, found {len(bursts)}")
    model_cmd_i = bursts[0][0]
    harness_cmd_i = bursts[2][0]
    busy_after_harness = [i for i in range(harness_cmd_i, len(frames)) if frames[i]["act"] == "busy"]
    if not busy_after_harness:
        raise RuntimeError("could not locate the final prompt in the VHS recording")
    summary_sent_i = busy_after_harness[-1]

    events = {
        "open_done": open_i / fps,
        "send_1": send_1_i / fps,
        "reply_1": reply_1_i / fps,
        "hover_open": hover_open_i / fps,
        "hover_close": hover_close_i / fps,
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
        "harness_cmd_start": harness_cmd_i / fps,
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
    filters.append(f"[x1]fade=t=out:st={fade_start:.3f}:d=0.8:color=0x0c1422[out]")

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
    terminal_base = make_background(shadows=True)
    base_png = overlays / "base.png"
    terminal_base.save(base_png)
    frame = make_frame(terminal_base)
    frame_png = overlays / "frame.png"
    frame.save(frame_png)

    # Caption boundaries follow the detected action timestamps.
    caption_2_start = events["diff_off"] + 0.25
    caption_defs = [
        {
            "name": "open",
            "start": 0.0,
            "end": events["open_done"] + 1.0,
            "text": "`:Acp agent-a` opens a chat in a plain buffer.",
        },
        {
            "name": "send",
            "start": events["open_done"] + 1.0,
            "end": events["send_1"] - 0.05,
            "text": "Type a prompt, then press `:w` to send.",
        },
        {
            "name": "scroll",
            "start": events["send_1"] - 0.05,
            "end": events["reply_1"] + 0.5,
            "text": "Keep the cursor at the end: auto-scroll only works from there.",
        },
        {
            "name": "reply",
            "start": events["reply_1"] + 0.5,
            "end": events["hover_open"] - 0.05,
            "text": "Replies stream in with Markdown, code, and tool calls.",
        },
        {
            "name": "hover",
            "start": events["hover_open"] - 0.05,
            "end": events["hover_close"],
            "text": "Tool calls stay compact. Press `K` on one to preview its diff.",
        },
        {
            "name": "diffs",
            "start": events["hover_close"],
            "end": caption_2_start,
            "text": "Show edits inline with `:Acp diffs on`.",
        },
        {
            "name": "question",
            "start": caption_2_start,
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
            "end": events["harness_cmd_start"],
            "text": "Change model or effort mid-thread. The thread stays put.",
        },
        {
            "name": "handoff",
            "start": events["harness_cmd_start"],
            "end": events["summary_sent"],
            "text": "On harness switch, the old agent writes a Markdown handoff. `za` opens it.",
        },
        {
            "name": "summary",
            "start": events["summary_sent"],
            "end": duration,
            "text": "The new harness gets the handoff as context. The thread continues.",
        },
    ]
    measure = ImageDraw.Draw(Image.new("RGBA", (1, 1)))
    max_caption_w = (CAPTION_BOX[2] - 24) - (CAPTION_BOX[0] + 5 + 24)  # inner width of the caption card
    for caption in caption_defs:
        width = rich_width(measure, caption["text"])
        if width > max_caption_w:
            raise RuntimeError(f"caption too wide ({width:.0f}px > {max_caption_w}px): {caption['text']}")
        img = make_caption(caption["text"])
        path = overlays / f"caption_{caption['name']}.png"
        img.save(path)
        caption["png"] = path

    intro_png = overlays / "intro.png"
    make_intro(base).save(intro_png)
    prepared_at = time.time()

    compose_final(intro_png, base_png, terminal, frame_png, duration, caption_defs, final_mp4)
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
