#!/usr/bin/env python3
"""Record and compose the coterie.nvim README demo GIF.

The terminal part is recorded from a real Neovim TUI by VHS, driven by the
deterministic ACP agent in demo/demo_acp_agent.py. The final GIF is composed in
plain black-and-white terminal style with smooth camera moves and short
annotations anchored to the feature they describe, using Source Code Pro.

Usage (from the repository root):
    python3 demo/build_demo.py

Requirements: Neovim, VHS, ffmpeg/ffprobe, Pillow, numpy. Fonts live in
demo/fonts/ (Source Code Pro is SIL OFL).

Builds are cached automatically: the VHS terminal recording is reused when the
tape and demo agent have not changed, and unchanged outputs return immediately.
Pass --fresh to force a full re-record and re-encode.

Outputs:
    demo/assets/coterie-demo.gif
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import shlex
import shutil
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent
WORK = Path(os.environ.get("COTERIE_DEMO_WORK", "/tmp/opencode/coterie-demo"))
ASSETS = ROOT / "demo" / "assets"
PROJECT = WORK / "project"
FONT_DIR = ROOT / "demo" / "fonts"

FONT_MONO = str(FONT_DIR / "SourceCodePro-Regular.otf")

# Final 16:9 canvas: the terminal fills the frame, with short annotations
# anchored to the feature they describe instead of a separate caption bar.
W, H = 1280, 720
VIEW_W, VIEW_H = 1280, 720

# Record a 16:9 terminal larger than the output so camera zooms stay crisp.
TERM_W, TERM_H = 1600, 900
OUT_FPS = 30

INTRO_SECONDS = 2.6
INTRO_XFADE = 0.4
OUTRO_SECONDS = 2.2
OUTRO_XFADE = 0.4
T_TERM = INTRO_SECONDS - INTRO_XFADE

GIF_FPS = 12
GIF_COLORS = 16

BLACK = "#000000"
WHITE = "#f2f2f2"
TEXT = "#e8e8e8"
GRAY = "#9a9a9a"
DIM = "#555555"
LINE = "#2a2a2a"

_FONTS: dict[int, ImageFont.FreeTypeFont] = {}


def font(size: int) -> ImageFont.FreeTypeFont:
    face = _FONTS.get(size)
    if face is None:
        face = ImageFont.truetype(FONT_MONO, size)
        _FONTS[size] = face
    return face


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


def prepare_project() -> None:
    """Small fixture workspace so :C reply quotes a real file."""
    files = {
        "lua/http.lua": (
            "local M = {}\n\n"
            "-- Send one HTTP request with the configured retry policy.\n"
            "local function request(opts)\n"
            "  return do_request(opts)\n"
            "end\n\n"
            "function M.get(url, opts)\n"
            "  return request(vim.tbl_extend(\"force\", opts or {}, { url = url }))\n"
            "end\n\n"
            "return M\n"
        ),
        "tests/http_spec.lua": (
            'describe("request", function()\n'
            '  it("retries transient errors", function()\n'
            "    assert.equals(3, run_with_retry())\n"
            "  end)\n"
            "end)\n"
        ),
        "CHANGELOG.md": "## Unreleased\n\n",
    }
    PROJECT.mkdir(parents=True, exist_ok=True)
    for rel, content in files.items():
        path = PROJECT / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")


def build_tape(times: dict[str, float]) -> Tape:
    tape = Tape()
    state = WORK / "state"
    data = WORK / "data"
    cache = WORK / "cache"
    tape.raw(f'Output "{WORK / "terminal.mp4"}"')
    tape.raw('Set Shell "bash"')
    tape.raw("Set FontSize 24")
    tape.raw('Set FontFamily "Source Code Pro"')
    tape.raw(f"Set Width {TERM_W}")
    tape.raw(f"Set Height {TERM_H}")
    tape.raw("Set Padding 0")
    theme = {
        "background": "#000000",
        "foreground": "#f2f2f2",
        "cursor": "#ffffff",
        "selection": "#303030",
        "black": "#000000",
        "red": "#d0d0d0",
        "green": "#d0d0d0",
        "yellow": "#d6d6d6",
        "blue": "#c8c8c8",
        "magenta": "#d0d0d0",
        "cyan": "#c0c0c0",
        "white": "#f2f2f2",
        "brightBlack": "#6a6a6a",
        "brightRed": "#ffffff",
        "brightGreen": "#f0f0f0",
        "brightYellow": "#ffffff",
        "brightBlue": "#e0e0e0",
        "brightMagenta": "#f0f0f0",
        "brightCyan": "#e8e8e8",
        "brightWhite": "#ffffff",
    }
    tape.raw("Set Theme " + json.dumps(theme, separators=(",", ":")))
    tape.raw("Set Framerate 30")
    tape.raw("Set TypingSpeed 10ms")
    tape.raw("Set CursorBlink false")
    tape.raw("")
    tape.raw("Hide")
    init = ROOT / "demo" / "init.lua"
    launch = (
        f"cd {shlex.quote(str(PROJECT))} && "
        f"env XDG_STATE_HOME={shlex.quote(str(state))} "
        f"XDG_DATA_HOME={shlex.quote(str(data))} "
        f"XDG_CACHE_HOME={shlex.quote(str(cache))} "
        f"nvim -u {shlex.quote(str(init))}"
    )
    tape.raw(f'Type@0ms "{launch}"')
    tape.raw("Enter")
    tape.raw("Sleep 1400ms")
    tape.raw("Show")

    # Recording clock starts here.
    tape.t = 0.0
    tape.sleep(0.5)
    tape.cmd(":Coterie agent-a", 55)
    tape.sleep(1.5)
    tape.mark("open_done", times)
    tape.sleep(0.2)

    # Scene 1: send a prompt, stream the reply, preview a tool diff.
    tape.press("i")
    tape.type_text("Add a retry helper to lua/http.lua and wire it into the client.", 20)
    tape.key("Escape")
    tape.sleep(0.35)
    tape.cmd(":w", 65, pre_enter=0.25)
    tape.mark("send_1", times)
    tape.sleep(0.1)
    tape.press("G")
    tape.sleep(4.8)
    tape.mark("reply_1", times)
    tape.sleep(0.25)

    tape.type_text("gg3j", 55)
    tape.sleep(0.35)
    tape.mark("hover_row", times)
    tape.type_text("K", 45)
    tape.sleep(0.35)
    tape.mark("hover_open", times)
    tape.sleep(2.8)
    tape.type_text("K", 45)
    tape.sleep(0.1)
    tape.type_text("K", 45)
    tape.sleep(0.45)
    tape.mark("hover_close", times)

    tape.cmd(":Coterie diffs on", 55)
    tape.sleep(0.75)
    tape.mark("diff_on", times)
    tape.sleep(2.5)
    tape.cmd(":Coterie diffs off", 55)
    tape.sleep(0.65)
    tape.mark("diff_off", times)

    # Scene 2: inline question, answering in place, and queueing while busy.
    tape.press("G")
    tape.press("i")
    tape.type_text("Add tests for the retry helper.", 20)
    tape.key("Escape")
    tape.sleep(0.3)
    tape.cmd(":w", 65, pre_enter=0.25)
    tape.mark("tests_sent", times)
    tape.sleep(0.1)
    tape.press("G")
    tape.sleep(1.4)
    tape.mark("question", times)
    tape.sleep(2.0)
    tape.press("i")
    tape.type_text("4", 35)
    tape.key("Escape")
    tape.sleep(0.3)
    tape.cmd(":w", 65, pre_enter=0.25)
    tape.mark("answer_sent", times)
    tape.sleep(0.1)
    tape.press("G")
    tape.sleep(0.8)
    tape.press("G")
    tape.press("i")
    tape.type_text("Also add a changelog entry.", 20)
    tape.key("Escape")
    tape.sleep(0.3)
    tape.cmd(":w", 65, pre_enter=0.25)
    tape.mark("queue_sent", times)
    tape.sleep(0.1)
    tape.press("G")
    tape.sleep(0.9)
    tape.sleep(1.8)
    tape.sleep(2.7)
    tape.mark("queue_done", times)

    # Scene 3: edit an earlier message and rewind the thread.
    tape.type_text("?Also add", 28)
    tape.key("Enter")
    tape.sleep(1.1)
    tape.mark("search_done", times)
    tape.press("A")
    tape.sleep(0.2)
    tape.type_text(" Mention the retry default.", 16)
    tape.sleep(0.3)
    tape.key("Escape")
    tape.sleep(0.9)
    tape.mark("edit_done", times)
    tape.cmd(":w", 65, pre_enter=0.25)
    tape.mark("rewind_sent", times)
    tape.sleep(0.1)
    tape.press("G")
    tape.sleep(0.9)
    tape.sleep(2.2)
    tape.mark("rewind_done", times)

    # Scene 4: model, effort, then a different harness with a handoff.
    tape.cmd(":Coterie model pro", 50)
    tape.sleep(1.2)
    tape.cmd(":Coterie effort high", 50)
    tape.sleep(1.2)
    tape.mark("model_done", times)
    tape.cmd(":Coterie harness agent-b", 50)
    tape.sleep(3.1)
    tape.mark("harness_done", times)
    tape.type_text("/Handoff from", 28)
    tape.key("Enter")
    tape.sleep(0.65)
    tape.type_text("za", 28)
    tape.sleep(2.8)
    tape.type_text("za", 28)
    tape.sleep(0.65)
    tape.press("G")
    tape.press("i")
    tape.type_text("Summarize what changed.", 20)
    tape.key("Escape")
    tape.sleep(0.3)
    tape.cmd(":w", 65, pre_enter=0.25)
    tape.mark("summary_sent", times)
    tape.sleep(0.1)
    tape.press("G")
    tape.sleep(2.0)
    tape.mark("summary_done", times)

    # Scene 5: quote a selection from another buffer with :C reply.
    tape.cmd(":split lua/http.lua", 45)
    tape.sleep(0.7)
    tape.mark("split_open", times)
    tape.type_text("/local function request", 22)
    tape.key("Enter")
    tape.sleep(0.35)
    tape.type_text("V2j", 22)
    tape.sleep(0.3)
    tape.mark("select_done", times)
    tape.cmd(":C reply", 45)
    tape.sleep(0.55)
    tape.mark("reply_done", times)
    # :C reply returns to the chat draft in insert mode.
    tape.type_text("Document this helper.", 20)
    tape.key("Escape")
    tape.sleep(0.3)
    tape.cmd(":w", 65, pre_enter=0.25)
    tape.mark("reply_sent", times)
    tape.sleep(0.1)
    tape.press("G")
    tape.sleep(1.7)
    tape.mark("reply_reply_done", times)
    tape.cmd(":only", 45)
    tape.sleep(0.55)

    # Scene 6: background workers via Code Mode, then open a worker transcript.
    tape.press("G")
    tape.press("i")
    tape.type_text("Launch two workers in parallel.", 20)
    tape.key("Escape")
    tape.sleep(0.3)
    tape.cmd(":w", 65, pre_enter=0.25)
    tape.mark("workers_sent", times)
    tape.sleep(0.1)
    tape.press("G")
    tape.sleep(3.4)
    tape.mark("workers_done", times)
    tape.type_text("/acp://", 28)
    tape.key("Enter")
    tape.sleep(0.45)
    tape.type_text("gf", 28)
    tape.sleep(0.9)
    tape.mark("worker_open", times)
    tape.sleep(2.2)
    tape.cmd(":b#", 45)
    tape.sleep(0.7)
    tape.press("G")
    tape.sleep(0.8)
    tape.mark("end", times)
    tape.sleep(0.7)
    return tape


# ---------------------------------------------------------------------------
# Spatial annotations and monochrome overlays


def parse_rich(text: str) -> list[tuple[str, str]]:
    parts: list[tuple[str, str]] = []
    for index, chunk in enumerate(text.split("`")):
        if chunk:
            parts.append(("code" if index % 2 else "body", chunk))
    return parts


def rich_width(d: ImageDraw.ImageDraw, text: str, size: int) -> float:
    body = font(size)
    code = font(size - 3)
    total = 0.0
    for kind, chunk in parse_rich(text):
        if kind == "body":
            total += d.textlength(chunk, font=body)
        else:
            total += d.textlength(chunk, font=code) + 18
    return total


def draw_rich(
    d: ImageDraw.ImageDraw,
    x: float,
    y: float,
    text: str,
    size: int,
    fill: str | tuple[int, int, int, int] = TEXT,
    chip_fill: str | tuple[int, int, int, int] = WHITE,
    chip_text: str | tuple[int, int, int, int] = BLACK,
) -> None:
    body = font(size)
    code = font(size - 3)
    cx = x
    for kind, chunk in parse_rich(text):
        if kind == "body":
            d.text((cx, y), chunk, font=body, fill=fill, anchor="lm")
            cx += d.textlength(chunk, font=body)
        else:
            w = d.textlength(chunk, font=code)
            d.rectangle([cx, y - size * 0.58, cx + w + 16, y + size * 0.58], fill=chip_fill)
            d.text((cx + 8, y - 1), chunk, font=code, fill=chip_text, anchor="lm")
            cx += w + 18


def render_intro(t: float) -> Image.Image:
    img = Image.new("RGB", (W, H), BLACK)
    d = ImageDraw.Draw(img)
    title = "coterie.nvim"
    title_font = font(112)
    typed = max(0, min(len(title), int((t - 0.2) / 0.05)))
    shown = title[:typed]
    prompt = "> "
    total_w = d.textlength(prompt + title, font=title_font)
    x = (W - total_w) / 2
    y = H / 2 - 22
    d.text((x, y), prompt + shown, font=title_font, fill=WHITE, anchor="lm")
    if int(t * 2.4) % 2 == 0 or typed < len(title):
        cursor_x = x + d.textlength(prompt + shown, font=title_font) + 6
        d.rectangle([cursor_x, y - 50, cursor_x + 40, y + 50], fill=WHITE)
    if t > 1.05:
        alpha = min(1.0, (t - 1.05) / 0.4)
        gray = int(154 * alpha)
        d.text(
            (W / 2, y + 112),
            "chat with a coding agent in a plain Neovim buffer",
            font=font(28),
            fill=(gray, gray, gray),
            anchor="mm",
        )
    return img


def render_outro(t: float) -> Image.Image:
    img = Image.new("RGB", (W, H), BLACK)
    d = ImageDraw.Draw(img)
    title = ":Coterie"
    title_font = font(106)
    typed = max(0, min(len(title), int((t - 0.12) / 0.06)))
    shown = title[:typed]
    prompt = "$ "
    total_w = d.textlength(prompt + title, font=title_font)
    x = (W - total_w) / 2
    y = H / 2 - 16
    d.text((x, y), prompt + shown, font=title_font, fill=WHITE, anchor="lm")
    if int(t * 2.4) % 2 == 0 or typed < len(title):
        cursor_x = x + d.textlength(prompt + shown, font=title_font) + 6
        d.rectangle([cursor_x, y - 48, cursor_x + 40, y + 48], fill=WHITE)
    if t > 0.7:
        alpha = min(1.0, (t - 0.7) / 0.4)
        gray = int(154 * alpha)
        d.text(
            (W / 2, y + 112),
            "plain buffer. real Neovim. background agents.",
            font=font(28),
            fill=(gray, gray, gray),
            anchor="mm",
        )
    return img


# ---------------------------------------------------------------------------
# Camera


@dataclass
class CameraKey:
    t: float
    zoom: float
    cx: float = TERM_W / 2
    cy: float = TERM_H / 2


def ease(u: float) -> float:
    u = max(0.0, min(1.0, u))
    return u * u * (3 - 2 * u)


def camera_at(t: float, keys: list[CameraKey]) -> tuple[float, float, float]:
    if not keys:
        return 1.0, TERM_W / 2, TERM_H / 2
    if t <= keys[0].t:
        return keys[0].zoom, keys[0].cx, keys[0].cy
    for a, b in zip(keys, keys[1:]):
        if t <= b.t:
            span = max(1e-6, b.t - a.t)
            u = ease((t - a.t) / span)
            zoom = a.zoom + (b.zoom - a.zoom) * u
            cx = a.cx + (b.cx - a.cx) * u
            cy = a.cy + (b.cy - a.cy) * u
            return zoom, cx, cy
    last = keys[-1]
    return last.zoom, last.cx, last.cy


def camera_keys(ev: dict[str, float]) -> list[CameraKey]:
    c = (TERM_W / 2, TERM_H / 2)

    def top_left(t: float, zoom: float) -> CameraKey:
        crop_w = TERM_W / zoom
        crop_h = crop_w * 9 / 16
        return CameraKey(t, zoom, crop_w / 2, crop_h / 2)

    def bottom_left(t: float, zoom: float) -> CameraKey:
        crop_w = TERM_W / zoom
        crop_h = crop_w * 9 / 16
        return CameraKey(t, zoom, crop_w / 2, TERM_H - crop_h / 2)

    def preview(t: float, zoom: float) -> CameraKey:
        # Tool call on the left and the floating diff preview on the right.
        crop_w = TERM_W / zoom
        crop_h = crop_w * 9 / 16
        return CameraKey(t, zoom, crop_w / 2, 110 + crop_h / 2)

    full = CameraKey
    return [
        full(0.0, 1.0, *c),
        full(ev["hover_open"] - 0.5, 1.0, *c),
        preview(ev["hover_open"] - 0.15, 1.25),
        preview(ev["hover_close"] - 0.55, 1.25),
        full(ev["hover_close"] - 0.1, 1.0, *c),
        full(ev["diff_on"] - 0.65, 1.0, *c),
        bottom_left(ev["diff_on"] - 0.25, 1.2),
        bottom_left(ev["diff_off"] - 2.0, 1.2),
        full(ev["diff_off"] - 1.55, 1.0, *c),
        full(ev["question"] - 0.35, 1.0, *c),
        bottom_left(ev["question"] - 0.05, 1.2),
        bottom_left(ev["answer_sent"] + 0.15, 1.2),
        full(ev["answer_sent"] + 0.55, 1.0, *c),
        full(ev["search_done"] - 0.85, 1.0, *c),
        bottom_left(ev["search_done"] - 0.45, 1.24),
        bottom_left(ev["rewind_done"] - 0.5, 1.24),
        full(ev["rewind_done"] - 0.05, 1.0, *c),
        full(ev["model_done"] - 0.5, 1.0, *c),
        top_left(ev["model_done"] - 0.1, 1.35),
        top_left(ev["harness_done"] - 0.05, 1.35),
        full(ev["harness_done"] + 0.35, 1.0, *c),
        full(ev["harness_done"] + 1.45, 1.0, *c),
        bottom_left(ev["harness_done"] + 1.85, 1.15),
        bottom_left(ev["summary_done"] - 0.35, 1.15),
        full(ev["summary_done"] - 0.05, 1.0, *c),
        full(ev["worker_open"] - 1.0, 1.0, *c),
        top_left(ev["worker_open"] - 0.68, 1.25),
        top_left(ev["worker_open"] + 2.15, 1.25),
        full(ev["worker_open"] + 2.4, 1.0, *c),
    ]


def camera_crop(zoom: float, cx: float, cy: float) -> tuple[float, float, float, float]:
    crop_w = TERM_W / zoom
    crop_h = crop_w * 9 / 16
    cx = max(crop_w / 2, min(TERM_W - crop_w / 2, cx))
    cy = max(crop_h / 2, min(TERM_H - crop_h / 2, cy))
    return cx - crop_w / 2, cy - crop_h / 2, crop_w, crop_h


def draw_terminal_frame(src: Image.Image, t: float, keys: list[CameraKey]) -> Image.Image:
    zoom, cx, cy = camera_at(t, keys)
    left, top, crop_w, _ = camera_crop(zoom, cx, cy)
    box = (
        int(round(left)),
        int(round(top)),
        int(round(left + crop_w)),
        int(round(top + crop_w * 9 / 16)),
    )
    return src.crop(box).resize((VIEW_W, VIEW_H), Image.Resampling.BICUBIC)


# ---------------------------------------------------------------------------
# Timeline and encoding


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


def probe_fps(path: Path) -> float:
    out = subprocess.check_output(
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
    )
    num, _, den = out.strip().partition("/")
    return float(num) / float(den or 1)


def run(cmd: list[str], env: dict[str, str] | None = None) -> None:
    print("+", " ".join(cmd[:8]), "..." if len(cmd) > 8 else "")
    subprocess.run(cmd, check=True, cwd=ROOT, env=env)


@dataclass
class Annotation:
    start: float
    end: float
    text: str
    pos: tuple[float, float]
    target: tuple[float, float]


def annotation_defs(ev: dict[str, float]) -> list[Annotation]:
    return [
        Annotation(
            0.55,
            ev["open_done"] + 0.15,
            "`:Coterie agent-a` opens a chat",
            (700, 854),
            (290, 882),
        ),
        Annotation(
            ev["open_done"] + 0.45,
            ev["send_1"] - 0.05,
            "type here · `:w` sends",
            (1030, 88),
            (980, 58),
        ),
        Annotation(
            ev["send_1"] + 0.55,
            ev["hover_open"] - 0.65,
            "tool calls and Markdown stream inline",
            (900, 248),
            (650, 150),
        ),
        Annotation(
            ev["hover_open"] - 0.22,
            ev["hover_close"] - 0.55,
            "`K` previews the edit",
            (400, 640),
            (705, 585),
        ),
        Annotation(
            ev["diff_on"] - 0.35,
            ev["diff_off"] - 1.75,
            "`:Coterie diffs on` · inline diff",
            (780, 285),
            (585, 310),
        ),
        Annotation(
            ev["question"] - 0.18,
            ev["answer_sent"] + 0.15,
            "answer inline · `:w`",
            (880, 655),
            (700, 720),
        ),
        Annotation(
            ev["answer_sent"] + 0.45,
            ev["queue_sent"] + 0.05,
            "`:w` queues the next turn",
            (880, 760),
            (470, 808),
        ),
        Annotation(
            ev["queue_sent"] + 0.2,
            ev["queue_done"] - 0.15,
            "queued while busy",
            (1200, 86),
            (1515, 28),
        ),
        Annotation(
            ev["search_done"] - 0.15,
            ev["rewind_sent"] + 0.12,
            "edit earlier message · `:w` rewinds",
            (860, 680),
            (835, 630),
        ),
        Annotation(
            ev["model_done"] - 0.7,
            ev["harness_done"] - 0.12,
            "model · effort mid-thread",
            (720, 92),
            (345, 28),
        ),
        Annotation(
            ev["harness_done"] + 0.15,
            ev["harness_done"] + 1.4,
            "switch harness · Markdown handoff",
            (820, 88),
            (146, 28),
        ),
        Annotation(
            ev["harness_done"] + 1.9,
            ev["harness_done"] + 3.8,
            "Markdown handoff",
            (960, 640),
            (650, 720),
        ),
        Annotation(
            ev["summary_sent"] + 0.55,
            ev["summary_done"] + 0.35,
            "context carried over",
            (960, 580),
            (680, 655),
        ),
        Annotation(
            ev["select_done"] - 0.35,
            ev["reply_done"] - 0.45,
            "`:C reply` quotes selection",
            (700, 112),
            (432, 128),
        ),
        Annotation(
            ev["reply_done"] - 0.32,
            ev["reply_sent"] + 0.1,
            "quoted draft · `:w` sends",
            (900, 650),
            (830, 655),
        ),
        Annotation(
            ev["workers_sent"] + 1.15,
            ev["workers_sent"] + 2.35,
            "2 agents in background",
            (1200, 86),
            (1500, 28),
        ),
        Annotation(
            ev["workers_sent"] + 2.45,
            ev["worker_open"] - 0.72,
            "`gf` opens a live transcript",
            (1120, 600),
            (1130, 505),
        ),
        Annotation(
            ev["worker_open"] - 0.35,
            ev["worker_open"] + 2.05,
            "live worker transcript",
            (860, 68),
            (792, 28),
        ),
    ]


def draw_annotations(
    view: Image.Image,
    term_t: float,
    keys: list[CameraKey],
    annotations: list[Annotation],
) -> Image.Image:
    active: list[tuple[Annotation, float]] = []
    for ann in annotations:
        if ann.start <= term_t < ann.end:
            opacity = min(1.0, (term_t - ann.start) / 0.22, (ann.end - term_t) / 0.22)
            if opacity > 0:
                active.append((ann, opacity))
    if not active:
        return view

    zoom, cx, cy = camera_at(term_t, keys)
    left, top, crop_w, _ = camera_crop(zoom, cx, cy)
    scale = VIEW_W / crop_w
    overlay = Image.new("RGBA", (VIEW_W, VIEW_H), (0, 0, 0, 0))
    d = ImageDraw.Draw(overlay)
    size = 22
    box_h = 38
    white = (242, 242, 242)
    muted = (160, 160, 160)
    for ann, opacity in active:
        alpha = int(255 * opacity)
        tx = (ann.target[0] - left) * scale
        ty = (ann.target[1] - top) * scale
        text_w = rich_width(d, ann.text, size)
        box_w = text_w + 24
        x = (ann.pos[0] - left) * scale
        y = (ann.pos[1] - top) * scale
        x = min(max(8.0, x), VIEW_W - box_w - 8.0)
        y = min(max(8.0, y), VIEW_H - box_h - 8.0)
        x0, y0, x1, y1 = x, y, x + box_w, y + box_h
        ax = min(max(tx, x0), x1)
        ay = min(max(ty, y0), y1)
        d.line([(ax, ay), (tx, ty)], fill=(*muted, alpha), width=2)
        r = 5
        d.ellipse([tx - r - 1, ty - r - 1, tx + r + 1, ty + r + 1], fill=(0, 0, 0, alpha))
        d.ellipse([tx - r, ty - r, tx + r, ty + r], outline=(*white, alpha), width=2)
        d.rectangle([x0, y0, x1, y1], fill=(0, 0, 0, min(235, alpha)), outline=(110, 110, 110, alpha), width=1)
        d.rectangle([x0, y0, x0 + 4, y1], fill=(*white, alpha))
        draw_rich(
            d,
            x + 14,
            y + box_h / 2,
            ann.text,
            size,
            fill=(*white, alpha),
            chip_fill=(*white, alpha),
            chip_text=(0, 0, 0, alpha),
        )
    return Image.alpha_composite(view.convert("RGBA"), overlay).convert("RGB")


def render_final_gif(terminal: Path, final_gif: Path, times: dict[str, float]) -> None:
    tape_clock = max(times.values()) + 0.7
    duration = probe_duration(terminal)
    term_fps = probe_fps(terminal)
    scale = duration / tape_clock if tape_clock > 0 else 1.0
    ev = {k: v * scale for k, v in times.items()}
    print(
        f"Timeline: tape={tape_clock:.2f}s, video={duration:.2f}s, "
        f"fps={term_fps:g}, scale={scale:.4f}"
    )
    print("Events: " + ", ".join(f"{k}={v:.2f}s" for k, v in ev.items()))

    annotations = annotation_defs(ev)
    keys = camera_keys(ev)

    term_end = T_TERM + duration
    t_outro = term_end - OUTRO_XFADE
    total = t_outro + OUTRO_SECONDS
    total_frames = int(round(total * OUT_FPS))
    print(f"Rendering {total_frames} frames ({total:.2f}s)")

    work_mp4 = WORK / "coterie-demo.mp4"
    decoder = subprocess.Popen(
        ["ffmpeg", "-v", "error", "-i", str(terminal), "-vf", "hue=s=0", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
        stdout=subprocess.PIPE,
    )
    encoder = subprocess.Popen(
        [
            "ffmpeg",
            "-y",
            "-v",
            "error",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb24",
            "-s",
            f"{W}x{H}",
            "-r",
            str(OUT_FPS),
            "-i",
            "-",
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
            str(work_mp4),
        ],
        stdin=subprocess.PIPE,
    )

    frame_bytes = TERM_W * TERM_H * 3
    term_index = -1
    current_term: np.ndarray | None = None
    decoder_eof = False

    def read_term_frame() -> np.ndarray | None:
        buf = decoder.stdout.read(frame_bytes)
        if len(buf) < frame_bytes:
            return None
        return np.frombuffer(buf, dtype=np.uint8).reshape(TERM_H, TERM_W, 3)

    try:
        for n in range(total_frames):
            t = n / OUT_FPS
            term_t = t - T_TERM
            use_term = T_TERM <= t < term_end
            need_index = int(math.floor(term_t * term_fps)) if use_term else None
            if need_index is not None and need_index != term_index and not decoder_eof:
                if need_index < term_index:
                    need_index = term_index
                while term_index < need_index:
                    next_term = read_term_frame()
                    if next_term is None:
                        decoder_eof = True
                        break
                    current_term = next_term
                    term_index += 1
            term_img: Image.Image | None = None
            if use_term and current_term is not None:
                src = Image.fromarray(current_term, "RGB")
                view = draw_terminal_frame(src, term_t, keys)
                term_img = draw_annotations(view, term_t, keys, annotations)

            if t < T_TERM:
                frame = render_intro(t)
            elif t < INTRO_SECONDS:
                assert term_img is not None
                u = (t - T_TERM) / INTRO_XFADE
                alpha = ease(u)
                frame = Image.blend(render_intro(t), term_img, alpha)
            elif t < t_outro:
                assert term_img is not None
                frame = term_img
            elif t < term_end:
                assert term_img is not None
                outro_t = t - t_outro
                u = (t - t_outro) / OUTRO_XFADE
                frame = Image.blend(term_img, render_outro(outro_t), ease(u))
            else:
                frame = render_outro(t - t_outro)
            encoder.stdin.write(frame.tobytes())
    finally:
        if encoder.stdin:
            try:
                encoder.stdin.close()
            except BrokenPipeError:
                pass
        encoder.wait()
        if decoder.stdout:
            decoder.stdout.close()
        if decoder.poll() is None:
            decoder.terminate()
            try:
                decoder.wait(timeout=2)
            except subprocess.TimeoutExpired:
                decoder.kill()
                decoder.wait()
    if encoder.returncode != 0:
        raise RuntimeError("ffmpeg encode failed")

    make_gif(work_mp4, final_gif)


def make_gif(mp4: Path, gif: Path) -> None:
    vf = (
        f"fps={GIF_FPS},scale=1024:576:flags=lanczos,format=gray,format=rgb24,split[s0][s1];"
        f"[s0]palettegen=max_colors={GIF_COLORS}:stats_mode=diff:reserve_transparent=0[p];"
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
    for path in (
        ROOT / "demo" / "demo_acp_agent.py",
        ROOT / "demo" / "init.lua",
        Path(FONT_MONO),
    ):
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser(description="Build the coterie.nvim README demo GIF.")
    parser.add_argument(
        "--fresh",
        action="store_true",
        help="re-record the VHS terminal even when a cached recording matches the current tape",
    )
    args = parser.parse_args()
    started = time.time()

    WORK.mkdir(parents=True, exist_ok=True)
    ASSETS.mkdir(exist_ok=True)
    prepare_project()

    times: dict[str, float] = {}
    tape = build_tape(times)
    tape_path = WORK / "coterie.tape"
    tape_path.write_text("\n".join(tape.lines) + "\n", encoding="utf-8")

    terminal = WORK / "terminal.mp4"
    cache_path = WORK / "terminal.cache.json"
    fingerprint = recording_fingerprint(tape.lines)
    final_gif = ASSETS / "coterie-demo.gif"

    output_digest = hashlib.sha256(fingerprint.encode("utf-8"))
    output_digest.update((ROOT / "demo" / "build_demo.py").read_bytes())
    outputs_fp = output_digest.hexdigest()
    outputs_cache = WORK / "outputs.cache.json"
    if not args.fresh and final_gif.exists() and outputs_cache.exists():
        try:
            if json.loads(outputs_cache.read_text(encoding="utf-8")).get("fingerprint") == outputs_fp:
                print("Demo assets are up to date (pass --fresh to rebuild).")
                return 0
        except (OSError, ValueError):
            pass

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
        fonts_conf = WORK / "fonts.conf"
        fonts_conf.write_text(
            '<?xml version="1.0"?>\n'
            '<!DOCTYPE fontconfig SYSTEM "fonts.dtd">\n'
            "<fontconfig>\n"
            f"  <dir>{FONT_DIR}</dir>\n"
            '  <include ignore_missing="yes">/etc/fonts/fonts.conf</include>\n'
            "</fontconfig>\n",
            encoding="utf-8",
        )
        vhs_env = os.environ.copy()
        vhs_env["FONTCONFIG_FILE"] = str(fonts_conf)
        run(["vhs", "-q", str(tape_path)], env=vhs_env)
        cache_path.write_text(json.dumps({"fingerprint": fingerprint}), encoding="utf-8")
    recorded_at = time.time()
    print(f"Recorded/analysis stage: {recorded_at - started:.1f}s")

    render_final_gif(terminal, final_gif, times)
    composed_at = time.time()
    outputs_cache.write_text(json.dumps({"fingerprint": outputs_fp}), encoding="utf-8")
    elapsed = composed_at - started
    print(f"Wrote {final_gif.relative_to(ROOT)} ({final_gif.stat().st_size / 1024 / 1024:.2f} MB)")
    print(f"Final duration: {probe_duration(WORK / 'coterie-demo.mp4'):.2f}s")
    print(f"Total time: {elapsed:.1f}s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
