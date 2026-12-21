#!/usr/bin/env python3
"""Record and compose the coterie.nvim README demo GIF.

The terminal part is recorded from a real Neovim TUI by VHS, driven by the
deterministic ACP agent in demo/demo_acp_agent.py. The title cards, scene
labels, and captions are composed around the recording with Pillow + ffmpeg.

Usage (from the repository root):
    python3 demo/build_demo.py

Requirements: Neovim, VHS, ffmpeg/ffprobe, Pillow, numpy, the Cantarell and
Iosevka fonts (resolved through fontconfig).

Outputs:
    assets/coterie-demo.gif
    assets/coterie-demo.mp4
"""

from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent.parent
WORK = Path(os.environ.get("COTERIE_DEMO_WORK", "/tmp/opencode/coterie-demo"))
ASSETS = ROOT / "assets"

W, H = 1280, 800
TERM_W, TERM_H = 1200, 590
TERM_X, TERM_Y = 40, 92
CARD_TOP, CARD_BOTTOM = 64, 682
PANEL_X, PANEL_W = 40, 1200
PANEL_TOP, PANEL_BOTTOM = 696, 784
INTRO_SECONDS = 4.0
OUTRO_SECONDS = 4.6
XFADE = 0.5

# Catppuccin Mocha
BASE = "#1e1e2e"
CRUST = "#11111b"
MANTLE = "#181825"
SURFACE0 = "#313244"
SURFACE1 = "#45475a"
SURFACE2 = "#585b70"
OVERLAY1 = "#7f849c"
SUBTEXT0 = "#a6adc8"
TEXT = "#cdd6f4"
BLUE = "#89b4fa"
GREEN = "#a6e3a1"
YELLOW = "#f9e2af"
RED = "#f38ba8"
MAUVE = "#cba6f7"

def resolve_font(query: str, fallback: str) -> str:
    try:
        path = subprocess.check_output(["fc-match", "-f", "%{file}", query], text=True).strip()
        if path and Path(path).is_file():
            return path
    except (OSError, subprocess.SubprocessError):
        pass
    return fallback


FONT_CANTARELL = resolve_font(
    "Cantarell:style=Regular", "/usr/share/fonts/abattis-cantarell-fonts/Cantarell-Regular.otf"
)
FONT_CANTARELL_BOLD = resolve_font(
    "Cantarell:bold", "/usr/share/fonts/abattis-cantarell-fonts/Cantarell-Bold.otf"
)
FONT_CANTARELL_XBOLD = resolve_font(
    "Cantarell:extrabold", "/usr/share/fonts/abattis-cantarell-fonts/Cantarell-ExtraBold.otf"
)
FONT_IOSEVKA = resolve_font("Iosevka:style=Regular", "/home/davkk/.local/share/fonts/Iosevka/Iosevka-Regular.ttf")
FONT_IOSEVKA_BOLD = resolve_font("Iosevka:bold", "/home/davkk/.local/share/fonts/Iosevka/Iosevka-Bold.ttf")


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
    tape.sleep(0.5)
    tape.cmd(":Acp forge", 8)
    tape.sleep(1.1)
    tape.sleep(0.35)
    tape.mark("open_done", times)

    # Scene 1: plain buffer, send, streamed reply, inline diff.
    tape.press("i")
    tape.type_text("Add a retry helper to lua/http.lua and wire it into the client.", 15)
    tape.key("Escape")
    tape.sleep(0.25)
    tape.cmd(":w", 20)
    tape.mark("send_1", times)
    tape.sleep(5.0)
    tape.sleep(0.8)
    tape.mark("reply_1", times)

    tape.cmd(":Acp diffs on", 8)
    tape.sleep(1.0)
    tape.mark("diff_on", times)
    tape.sleep(2.5)
    tape.cmd(":Acp diffs off", 8)
    tape.sleep(0.9)
    tape.mark("diff_off", times)

    # Scene 2: inline question, answered in place, queued follow-up.
    tape.press("G")
    tape.press("i")
    tape.type_text("Add tests for the retry helper.", 15)
    tape.key("Escape")
    tape.sleep(0.2)
    tape.cmd(":w", 20)
    tape.mark("tests_sent", times)
    tape.sleep(1.6)
    tape.mark("question", times)
    tape.sleep(1.7)
    tape.press("i")
    tape.type_text("4", 30)
    tape.key("Escape")
    tape.sleep(0.2)
    tape.cmd(":w", 20)
    tape.mark("answer_sent", times)
    tape.sleep(0.9)

    tape.press("G")
    tape.press("i")
    tape.type_text("Also add a changelog entry.", 15)
    tape.key("Escape")
    tape.sleep(0.2)
    tape.cmd(":w", 20)
    tape.mark("queue_sent", times)
    tape.sleep(0.8)
    tape.sleep(2.4)
    tape.sleep(1.2)
    tape.sleep(2.2)
    tape.press("G")
    tape.sleep(1.7)
    tape.mark("queue_done", times)

    # Scene 3: search, edit an earlier message, rewind and resend.
    tape.type_text("?Also add", 18)
    tape.key("Enter")
    tape.sleep(1.3)
    tape.mark("search_done", times)
    tape.press("A")
    tape.sleep(0.25)
    tape.type_text(" Mention the retry default.", 15)
    tape.sleep(0.3)
    tape.key("Escape")
    tape.sleep(1.5)
    tape.mark("edit_done", times)
    tape.cmd(":w", 20)
    tape.mark("rewind_sent", times)
    tape.sleep(0.7)
    tape.sleep(2.5)
    tape.sleep(1.4)
    tape.mark("rewind_done", times)

    # Scene 4: model, effort, then a different harness; same thread.
    tape.cmd(":Acp model forge-pro", 6)
    tape.sleep(1.25)
    tape.cmd(":Acp effort high", 6)
    tape.sleep(1.25)
    tape.sleep(0.9)
    tape.mark("model_done", times)
    tape.cmd(":Acp harness atlas", 6)
    tape.sleep(2.0)
    tape.sleep(1.5)
    tape.mark("harness_done", times)
    tape.press("G")
    tape.press("i")
    tape.type_text("Summarize what changed.", 15)
    tape.key("Escape")
    tape.sleep(0.25)
    tape.cmd(":w", 20)
    tape.mark("summary_sent", times)
    tape.sleep(2.5)
    tape.press("G")
    tape.sleep(2.6)
    tape.mark("end", times)
    return tape


# ---------------------------------------------------------------------------
# Overlay rendering


def make_background() -> Image.Image:
    img = Image.new("RGB", (W, H), CRUST)
    draw = ImageDraw.Draw(img)
    top = (16, 16, 26)
    bottom = (24, 24, 37)
    for y in range(H):
        f = y / (H - 1)
        color = tuple(int(top[i] + (bottom[i] - top[i]) * f) for i in range(3))
        draw.line([(0, y), (W, y)], fill=color)

    def glow(cx: int, cy: int, rx: int, ry: int, color: str, alpha: int) -> None:
        layer = Image.new("RGBA", (W, H), (0, 0, 0, 0))
        d = ImageDraw.Draw(layer)
        d.ellipse([cx - rx, cy - ry, cx + rx, cy + ry], fill=hex_rgb(color, alpha))
        layer = layer.filter(ImageFilter.GaussianBlur(130))
        img.paste(Image.alpha_composite(img.convert("RGBA"), layer).convert("RGB"))

    glow(-80, -140, 460, 330, BLUE, 46)
    glow(1180, 730, 430, 300, MAUVE, 34)
    glow(1050, 20, 300, 180, GREEN, 14)

    # A very faint dot grid gives the empty space some texture.
    dots = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    dd = ImageDraw.Draw(dots)
    for y in range(20, H, 32):
        for x in range(20, W, 32):
            dd.point((x, y), fill=(205, 214, 244, 14))
    img = Image.alpha_composite(img.convert("RGBA"), dots).convert("RGB")
    return img


def rounded_mask(size: tuple[int, int], box: tuple[int, int, int, int], radius: int) -> Image.Image:
    mask = Image.new("L", size, 0)
    ImageDraw.Draw(mask).rounded_rectangle(box, radius=radius, fill=255)
    return mask


def add_card_shadow(base: Image.Image) -> Image.Image:
    """Put the terminal card's shadow behind the terminal, not over it."""
    img = base.convert("RGBA")
    shadow = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle(
        [TERM_X + 2, CARD_TOP + 10, TERM_X + TERM_W + 2, CARD_BOTTOM + 10],
        radius=12,
        fill=(0, 0, 0, 150),
    )
    shadow = shadow.filter(ImageFilter.GaussianBlur(18))
    img.alpha_composite(shadow)
    return img.convert("RGB")


def make_frame(base: Image.Image) -> Image.Image:
    frame = Image.new("RGBA", (W, H), (0, 0, 0, 0))

    # Chrome bar with rounded top corners only.
    chrome = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    cd = ImageDraw.Draw(chrome)
    cd.rounded_rectangle([TERM_X, CARD_TOP, TERM_X + TERM_W, CARD_TOP + 48], radius=10, fill=MANTLE)
    chrome = chrome.crop((0, 0, W, CARD_TOP + 28))
    chrome_full = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    chrome_full.paste(chrome, (0, 0))
    frame.alpha_composite(chrome_full)

    d = ImageDraw.Draw(frame)
    d.line([(TERM_X, TERM_Y - 1), (TERM_X + TERM_W, TERM_Y - 1)], fill=SURFACE0, width=1)
    for i, color in enumerate([RED, YELLOW, GREEN]):
        cx = TERM_X + 18 + i * 18
        cy = CARD_TOP + 14
        d.ellipse([cx - 5, cy - 5, cx + 5, cy + 5], fill=color)

    title_font = font(FONT_IOSEVKA, 12)
    d.text((TERM_X + 74, CARD_TOP + 9), "nvim", font=title_font, fill=OVERLAY1)
    d.text((TERM_X + 106, CARD_TOP + 9), "/", font=title_font, fill=SURFACE2)
    d.text((TERM_X + 120, CARD_TOP + 9), "coterie.nvim", font=title_font, fill=SUBTEXT0)

    # Plain brand text in the header.
    brand_font = font(FONT_CANTARELL_BOLD, 24)
    d.text((40, 41), "coterie.nvim", font=brand_font, fill=TEXT, anchor="ls")

    # Round the terminal card's bottom corners and draw its border.
    mask = rounded_mask((W, H), (TERM_X, CARD_TOP, TERM_X + TERM_W, CARD_BOTTOM), 10)
    base_px = base.load()
    frame_px = frame.load()
    for y in range(CARD_BOTTOM - 11, CARD_BOTTOM + 1):
        for x in list(range(TERM_X - 2, TERM_X + 14)) + list(range(TERM_X + TERM_W - 14, TERM_X + TERM_W + 3)):
            if 0 <= x < W and mask.getpixel((x, y)) == 0:
                r, g, b = base_px[x, y]
                frame_px[x, y] = (r, g, b, 255)
    d = ImageDraw.Draw(frame)
    d.rounded_rectangle(
        [TERM_X - 1, CARD_TOP - 1, TERM_X + TERM_W, CARD_BOTTOM],
        radius=11,
        outline=SURFACE0,
        width=1,
    )

    # Commentary subtitle panel below the terminal card.
    d.rounded_rectangle(
        [PANEL_X, PANEL_TOP, PANEL_X + PANEL_W, PANEL_BOTTOM],
        radius=12,
        fill=MANTLE,
        outline=SURFACE0,
        width=1,
    )
    return frame


def draw_scene_label(scene: dict) -> Image.Image:
    img = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    num_font = font(FONT_IOSEVKA_BOLD, 14)
    name_font = font(FONT_CANTARELL_BOLD, 17)
    right = TERM_X + TERM_W
    baseline = 41
    name = scene["name"]
    num = scene["num"]
    name_w = d.textlength(name, font=name_font)
    d.text((right, baseline), name, font=name_font, fill=TEXT, anchor="rs")
    sep = "  ·  "
    sep_font = font(FONT_CANTARELL_BOLD, 17)
    sep_w = d.textlength(sep, font=sep_font)
    d.text((right - name_w - sep_w, baseline), sep, font=sep_font, fill=SURFACE2, anchor="rs")
    d.text((right - name_w - sep_w, baseline), num, font=num_font, fill=BLUE, anchor="rs")
    return img


def parse_rich(text: str) -> list[tuple[str, str]]:
    parts: list[tuple[str, str]] = []
    for index, chunk in enumerate(text.split("`")):
        if chunk:
            parts.append(("code" if index % 2 else "body", chunk))
    return parts


def draw_rich_line(d: ImageDraw.ImageDraw, x: int, baseline: int, text: str, size: int = 18) -> None:
    body_font = font(FONT_CANTARELL, size)
    code_font = font(FONT_IOSEVKA, size - 2)
    body_color = hex_rgb(TEXT)
    code_color = hex_rgb(BLUE)
    pill = hex_rgb(SURFACE0)
    cx = x
    for kind, chunk in parse_rich(text):
        if kind == "body":
            d.text((cx, baseline), chunk, font=body_font, fill=body_color, anchor="ls")
            cx += d.textlength(chunk, font=body_font)
        else:
            w = d.textlength(chunk, font=code_font)
            d.rounded_rectangle([cx - 5, baseline - size + 1, cx + w + 5, baseline + 6], radius=5, fill=pill)
            d.text((cx, baseline), chunk, font=code_font, fill=code_color, anchor="ls")
            cx += w + 12


def make_caption(text: str) -> Image.Image:
    img = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    center_y = (PANEL_TOP + PANEL_BOTTOM) // 2
    d.rounded_rectangle([PANEL_X + 26, center_y - 22, PANEL_X + 31, center_y + 22], radius=2, fill=BLUE)
    draw_rich_line(d, PANEL_X + 48, center_y + 9, text, size=24)
    return img


def draw_wordmark_centered(d: ImageDraw.ImageDraw, center_x: int, baseline: int, size: int) -> None:
    fnt = font(FONT_CANTARELL_XBOLD, size)
    first, second = "coterie", ".nvim"
    total = d.textlength(first + second, font=fnt)
    x = center_x - total / 2
    d.text((x, baseline), first, font=fnt, fill=TEXT, anchor="ls")
    w = d.textlength(first, font=fnt)
    d.text((x + w, baseline), second, font=fnt, fill=BLUE, anchor="ls")


def make_intro(base: Image.Image) -> Image.Image:
    img = base.copy().convert("RGBA")
    d = ImageDraw.Draw(img)
    cx = W // 2
    d.rounded_rectangle([cx - 24, 322, cx + 24, 326], radius=2, fill=GREEN)
    draw_wordmark_centered(d, cx, 428, 104)
    d.text(
        (cx, 490),
        "Chat with a coding agent in a plain Neovim buffer.",
        font=font(FONT_CANTARELL, 31),
        fill=SUBTEXT0,
        anchor="ms",
    )
    return img.convert("RGB")


def make_outro(base: Image.Image) -> Image.Image:
    img = base.copy().convert("RGBA")
    d = ImageDraw.Draw(img)
    cx = W // 2
    draw_wordmark_centered(d, cx, 412, 100)
    cmd_font = font(FONT_IOSEVKA_BOLD, 28)
    cmd = ":Acp"
    cmd_w = int(d.textlength(cmd, font=cmd_font))
    pill_w = cmd_w + 44
    d.rounded_rectangle([cx - pill_w // 2, 458, cx + pill_w // 2, 512], radius=14, fill=SURFACE0)
    d.text((cx, 486), cmd, font=cmd_font, fill=GREEN, anchor="mm")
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


def compose_terminal(
    terminal: Path,
    duration: float,
    base_png: Path,
    frame_png: Path,
    scenes: list[dict],
    captions: list[dict],
    out_path: Path,
) -> None:
    inputs: list[str] = []
    filters: list[str] = []
    idx = 0

    def add_image_input(path: Path) -> int:
        nonlocal idx
        inputs.extend(["-loop", "1", "-framerate", "30", "-t", f"{duration:.3f}", "-i", str(path)])
        i = idx
        idx += 1
        return i

    bg = add_image_input(base_png)
    inputs.extend(["-i", str(terminal)])
    term = idx
    idx += 1
    frame = add_image_input(frame_png)

    filters.append(f"[{bg}:v]format=rgba,trim=duration={duration:.3f},setpts=PTS-STARTPTS[bg]")
    filters.append(f"[{term}:v]fps=30,format=rgba,setpts=PTS-STARTPTS[term]")
    filters.append(f"[bg][term]overlay={TERM_X}:{TERM_Y}:shortest=1:format=auto[card]")
    filters.append(f"[card][{frame}:v]overlay=0:0:format=auto[withframe]")
    current = "withframe"

    overlays: list[tuple[int, float, float, str]] = []
    for scene in scenes:
        i = add_image_input(scene["png"])
        overlays.append((i, scene["start"], scene["end"], scene["name"]))
    for caption in captions:
        i = add_image_input(caption["png"])
        overlays.append((i, caption["start"], caption["end"], caption["name"]))

    for n, (i, start, end, _name) in enumerate(overlays):
        start = max(0.0, start)
        end = min(duration, end)
        fade_in = min(0.18, max(0.0, (end - start) / 3))
        fade_out = min(0.18, max(0.0, (end - start) / 3))
        label = f"ov{n}"
        filters.append(
            f"[{i}:v]format=rgba,"
            f"fade=t=in:st={start:.3f}:d={fade_in:.3f}:alpha=1,"
            f"fade=t=out:st={max(start, end - fade_out):.3f}:d={fade_out:.3f}:alpha=1[{label}]"
        )
        next_label = f"mix{n}"
        filters.append(
            f"[{current}][{label}]overlay=0:0:format=auto:"
            f"enable='between(t,{start:.3f},{end:.3f})'[{next_label}]"
        )
        current = next_label

    filters.append(f"[{current}]format=yuv420p[out]")
    script = WORK / "terminal.filter"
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
            f"{duration:.3f}",
            "-r",
            "30",
            "-c:v",
            "libx264",
            "-preset",
            "medium",
            "-crf",
            "16",
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            "-an",
            str(out_path),
        ]
    )


def make_still_video(image: Path, seconds: float, out_path: Path) -> None:
    run(
        [
            "ffmpeg",
            "-y",
            "-v",
            "error",
            "-loop",
            "1",
            "-framerate",
            "30",
            "-t",
            f"{seconds:.3f}",
            "-i",
            str(image),
            "-r",
            "30",
            "-c:v",
            "libx264",
            "-preset",
            "medium",
            "-crf",
            "16",
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            "-an",
            str(out_path),
        ]
    )


def concat_with_xfade(intro: Path, terminal: Path, outro: Path, term_duration: float, out_path: Path) -> None:
    offset1 = INTRO_SECONDS - XFADE
    offset2 = INTRO_SECONDS + term_duration - 2 * XFADE
    script = (
        "[0:v]fps=30,format=yuv420p,settb=AVTB[v0];"
        "[1:v]fps=30,format=yuv420p,settb=AVTB[v1];"
        "[2:v]fps=30,format=yuv420p,settb=AVTB[v2];"
        f"[v0][v1]xfade=transition=fade:duration={XFADE}:offset={offset1:.3f}[x1];"
        f"[x1][v2]xfade=transition=fade:duration={XFADE}:offset={offset2:.3f}[out]"
    )
    filter_path = WORK / "concat.filter"
    filter_path.write_text(script, encoding="utf-8")
    run(
        [
            "ffmpeg",
            "-y",
            "-v",
            "error",
            "-i",
            str(intro),
            "-i",
            str(terminal),
            "-i",
            str(outro),
            "-filter_complex_script",
            str(filter_path),
            "-map",
            "[out]",
            "-c:v",
            "libx264",
            "-preset",
            "slow",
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


def main() -> int:
    if WORK.exists():
        shutil.rmtree(WORK)
    (WORK / "overlays").mkdir(parents=True)
    for name in ("state", "data", "cache"):
        (WORK / name).mkdir(parents=True)
    ASSETS.mkdir(exist_ok=True)

    times: dict[str, float] = {}
    tape = build_tape(times)
    tape_path = WORK / "coterie.tape"
    tape_path.write_text("\n".join(tape.lines) + "\n", encoding="utf-8")
    print(f"Tape duration (estimated): {tape.t:.2f}s")

    run(["vhs", str(tape_path)])
    terminal = WORK / "terminal.mp4"
    duration, events = analyze_terminal(terminal)
    print(f"VHS recording: {duration:.2f}s (tape clock {tape.t:.2f}s)")
    print("Detected events: " + ", ".join(f"{k}={v:.2f}s" for k, v in events.items()))

    base = make_background()
    base_png = WORK / "overlays" / "base.png"
    terminal_base = add_card_shadow(base)
    terminal_base.save(base_png)
    frame = make_frame(terminal_base)
    frame_png = WORK / "overlays" / "frame.png"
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
        path = WORK / "overlays" / f"scene_{scene['num']}.png"
        img.save(path)
        scene["png"] = path

    caption_defs = [
        {
            "name": "open",
            "start": 0.0,
            "end": events["send_1"] - 0.05,
            "text": "`:Acp forge` opens a plain buffer. Type a prompt and press `:w` to send.",
        },
        {
            "name": "reply",
            "start": events["send_1"] - 0.05,
            "end": events["diff_on"] - 0.05,
            "text": "Replies stream into the buffer — Markdown, code, and tool calls render in place.",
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
            "text": "Agent questions appear in the transcript. No popup — answer in place, then `:w`.",
        },
        {
            "name": "queue",
            "start": events["answer_sent"] + 0.15,
            "end": events["queue_done"],
            "text": "Keep working while the agent runs. Follow-ups queue with `:w` and send themselves.",
        },
        {
            "name": "buffer",
            "start": events["queue_done"],
            "end": events["rewind_sent"],
            "text": "It's a real buffer: search, edit, yank, quote — with normal Vim keys.",
        },
        {
            "name": "rewind",
            "start": events["rewind_sent"],
            "end": events["model_cmd_start"],
            "text": "Edit an earlier message. `:w` rewinds the thread and resends from there.",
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
        path = WORK / "overlays" / f"caption_{caption['name']}.png"
        img.save(path)
        caption["png"] = path

    intro_png = WORK / "overlays" / "intro.png"
    outro_png = WORK / "overlays" / "outro.png"
    make_intro(base).save(intro_png)
    make_outro(base).save(outro_png)

    terminal_composed = WORK / "terminal_composed.mp4"
    compose_terminal(terminal, duration, base_png, frame_png, scene_defs, caption_defs, terminal_composed)

    intro_mp4 = WORK / "intro.mp4"
    outro_mp4 = WORK / "outro.mp4"
    make_still_video(intro_png, INTRO_SECONDS, intro_mp4)
    make_still_video(outro_png, OUTRO_SECONDS, outro_mp4)

    final_mp4 = ASSETS / "coterie-demo.mp4"
    concat_with_xfade(intro_mp4, terminal_composed, outro_mp4, duration, final_mp4)

    final_gif = ASSETS / "coterie-demo.gif"
    make_gif(final_mp4, final_gif)

    print(f"Wrote {final_mp4.relative_to(ROOT)} ({final_mp4.stat().st_size / 1024 / 1024:.2f} MB)")
    print(f"Wrote {final_gif.relative_to(ROOT)} ({final_gif.stat().st_size / 1024 / 1024:.2f} MB)")
    print(f"Final duration: {probe_duration(final_mp4):.2f}s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
