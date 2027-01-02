#!/usr/bin/env python3
"""Record and compose the coterie.nvim README demo GIF.

The terminal part is recorded from a real Neovim TUI by VHS, driven by the
deterministic ACP agent in demo/demo_acp_agent.py, using Neovim's default
colorscheme (demo/init.lua). Frames are composed with a small camera and
instruction layer: zooms, ASCII callouts, key chips, and brand cards built
from the asterism mark. Finished frames are spooled to disk and encoded with
the fast two-pass GIF helper in demo/gif_encode.py.

Usage (from the repository root):
    python3 demo/build_demo.py

Requirements: Neovim, VHS, ffmpeg/ffprobe, Pillow. Fonts live in demo/fonts/
(Source Code Pro is SIL OFL). The glyph font for the asterism mark comes from
the system (Noto Sans Mono, DejaVu Sans, or a similar fallback).

Builds are cached automatically: the VHS terminal recording is reused when the
tape and demo agent have not changed, and unchanged outputs return immediately.
Pass --fresh to force a full re-record and re-encode.

Output:
    demo/assets/coterie-demo.gif
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import random
import shlex
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gif_encode import GifEncoder, GifOptions

ROOT = Path(__file__).resolve().parent.parent
BASE_WORK = Path(os.environ.get("COTERIE_DEMO_WORK", "/tmp/opencode/coterie-demo"))
ASSETS = ROOT / "demo" / "assets"
FONT_DIR = ROOT / "demo" / "fonts"

FONT_MONO = str(FONT_DIR / "SourceCodePro-Regular.otf")
# System fallbacks that carry a real U+2042 ASTERISM glyph, not a tofu box.
ASTERISM_FONTS = (
    "/usr/share/fonts/google-noto/NotoSansMono-Regular.ttf",
    "/usr/share/fonts/google-noto/NotoSans-Regular.ttf",
    "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf",
    "/usr/share/fonts/adwaita-mono-fonts/AdwaitaMono-Regular.ttf",
    "/usr/share/fonts/gdouros-symbola/Symbola.ttf",
)

# Final 16:9 canvas. Record at 1440x810: 1.125x headroom keeps zooms crisp
# while VHS can still capture every frame without falling behind real time.
W, H = 1280, 720
TERM_W, TERM_H = 1440, 810
REF_W, REF_H = 1600, 900
SRC_SCALE = TERM_W / REF_W
GIF_FPS = 15
GIF_COLORS = 16

# Neovim default colorscheme (dark) and overlay palette.
BG = "#14161b"
FG = "#e0e2ea"
MUTED = "#9b9ea4"
LINE = "#4f5258"
INK = "#0f1115"
PAPER = "#f0f1f4"
PAPER_DIM = "#b8bcc2"
ACCENT = "#8cf8f7"
CHIP_BG = "#1b2430"

INTRO_HOLD = 0.40
INTRO_FADE = 0.14
END_FADE = 0.16
END_HOLD = 1.30
SAFE = 56

_FONTS: dict[tuple[str, int], ImageFont.FreeTypeFont] = {}
_ASTERISM_FONT: str | None = None
_CALLOUTS: dict[str, Image.Image] = {}
_BRANDS: dict[tuple[str, str], Image.Image] = {}


def _asterism_font() -> str:
    global _ASTERISM_FONT
    if _ASTERISM_FONT is None:
        for path in ASTERISM_FONTS:
            if Path(path).exists():
                _ASTERISM_FONT = path
                break
        else:
            _ASTERISM_FONT = FONT_MONO
    return _ASTERISM_FONT


def font(size: int, asterism: bool = False) -> ImageFont.FreeTypeFont:
    path = _asterism_font() if asterism else FONT_MONO
    key = (path, size)
    face = _FONTS.get(key)
    if face is None:
        face = ImageFont.truetype(path, size)
        _FONTS[key] = face
    return face


class Tape:
    def __init__(self) -> None:
        self.lines: list[str] = []
        self.t = 0.0
        self.rng = random.Random(7)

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

    def enter_clear(self) -> None:
        self.key("Enter")
        self.key("Ctrl+L")

    def cmd(self, text: str, ms: int = 6, pre_enter: float = 0.0) -> None:
        self.type_text(text, ms)
        if pre_enter:
            self.sleep(pre_enter)
        self.enter_clear()

    def human(self, text: str, base_ms: int = 38) -> None:
        words = text.split(" ")
        for i, word in enumerate(words):
            piece = word + (" " if i < len(words) - 1 else "")
            if not piece:
                continue
            ms = max(12, int(base_ms * self.rng.uniform(0.55, 1.3)))
            self.type_text(piece, ms)
            if i < len(words) - 1:
                pause = self.rng.uniform(0.03, 0.15)
                if self.rng.random() < 0.3:
                    pause += self.rng.uniform(0.08, 0.22)
                self.sleep(pause)

    def mark(self, name: str, times: dict[str, float]) -> None:
        times[name] = self.t


def prepare_project(project: Path) -> None:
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
    project.mkdir(parents=True, exist_ok=True)
    for rel, content in files.items():
        path = project / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")


def tape_header(tape: Tape, work: Path) -> None:
    state = work / "state"
    data = work / "data"
    cache = work / "cache"
    tape.raw(f'Output "{work / "terminal.mp4"}"')
    tape.raw('Set Shell "bash"')
    tape.raw("Set FontSize 27")
    tape.raw('Set FontFamily "Source Code Pro"')
    tape.raw(f"Set Width {TERM_W}")
    tape.raw(f"Set Height {TERM_H}")
    tape.raw("Set Padding 54")
    theme = {
        "background": BG,
        "foreground": FG,
        "cursor": FG,
        "selection": LINE,
        "black": BG,
        "red": "#e06c75",
        "green": "#b3f6c0",
        "yellow": "#e8d5a3",
        "blue": "#8cf8f7",
        "magenta": "#e0a3f8",
        "cyan": "#8cf8f7",
        "white": FG,
        "brightBlack": MUTED,
        "brightRed": "#f08a93",
        "brightGreen": "#c8ffd4",
        "brightYellow": "#fff3c4",
        "brightBlue": "#a8ffff",
        "brightMagenta": "#f8c8ff",
        "brightCyan": "#a8ffff",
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
        f"cd {shlex.quote(str(work / 'project'))} && "
        f"env XDG_STATE_HOME={shlex.quote(str(state))} "
        f"XDG_DATA_HOME={shlex.quote(str(data))} "
        f"XDG_CACHE_HOME={shlex.quote(str(cache))} "
        f"nvim -u {shlex.quote(str(init))}"
    )
    tape.raw(f'Type@0ms "{launch}"')
    tape.raw("Enter")
    tape.raw("Sleep 1400ms")
    tape.raw("Show")
    tape.t = 0.0


def build_tape(times: dict[str, float], work: Path) -> Tape:
    """One tour of coterie.nvim: inbox, buffer chat, rewind, quote, workers, settle."""
    tape = Tape()
    tape_header(tape, work)
    tape.sleep(0.2)
    tape.human(":Coterie inbox", 28)
    tape.sleep(0.1)
    tape.enter_clear()
    tape.sleep(0.9)
    tape.mark("inbox_open", times)
    tape.sleep(0.35)

    # Two thread drafts in one write: the inbox is the entry point.
    tape.press("i")
    tape.human("h:agent-a Fix 429 retry bug", 24)
    tape.key("Enter")
    tape.human("h:agent-b Add retry tests", 24)
    tape.key("Escape")
    tape.sleep(0.4)
    tape.mark("drafts_typed", times)
    tape.cmd(":w", 50, pre_enter=0.18)
    tape.mark("threads_create", times)
    tape.sleep(1.8)
    tape.mark("threads_ready", times)
    tape.sleep(1.2)

    # Thread A: a normal Neovim buffer conversation.
    tape.type_text("/Fix 429", 24)
    tape.sleep(0.15)
    tape.enter_clear()
    tape.sleep(0.35)
    tape.mark("search_a", times)
    tape.sleep(0.5)
    tape.key("Ctrl+L")
    tape.key("Enter")
    tape.sleep(0.9)
    tape.mark("open_a", times)
    tape.sleep(1.0)
    tape.press("G")
    tape.press("i")
    tape.sleep(0.2)
    tape.human("Add a retry helper to lua/http.lua.", 22)
    tape.key("Escape")
    tape.sleep(0.2)
    tape.mark("a_typed", times)
    tape.sleep(0.35)
    tape.cmd(":w", 48, pre_enter=0.15)
    tape.mark("a_sent", times)
    tape.sleep(0.12)
    tape.press("G")
    tape.sleep(1.7)
    tape.mark("a_reply", times)
    tape.sleep(1.4)

    # Edit the earlier message and write to rewind the conversation.
    tape.type_text("[[", 45)
    tape.sleep(0.4)
    tape.mark("jump", times)
    tape.press("A")
    tape.sleep(0.15)
    tape.human(" Default to 4 attempts.", 24)
    tape.sleep(0.5)
    tape.key("Escape")
    tape.sleep(0.45)
    tape.mark("edit_done", times)
    tape.cmd(":w", 48, pre_enter=0.15)
    tape.mark("rewind_sent", times)
    tape.sleep(0.12)
    tape.press("G")
    tape.sleep(2.0)
    tape.mark("rewind_done", times)
    tape.sleep(1.2)

    # Quote real code from a split into the chat draft.
    tape.human(":split lua/http.lua", 22)
    tape.sleep(0.1)
    tape.enter_clear()
    tape.sleep(0.5)
    tape.mark("split_open", times)
    tape.type_text("/local function request", 17)
    tape.enter_clear()
    tape.sleep(0.25)
    tape.type_text("V2j", 22)
    tape.sleep(0.7)
    tape.mark("select_done", times)
    tape.human(":C reply", 26)
    tape.sleep(0.1)
    tape.key("Enter")
    tape.sleep(0.65)
    tape.mark("reply_done", times)
    tape.sleep(1.4)
    tape.key("Escape")
    tape.key("Ctrl+L")
    tape.sleep(0.1)
    tape.press("i")
    tape.sleep(0.1)
    tape.human("Document this helper.", 23)
    tape.key("Escape")
    tape.sleep(0.4)
    tape.sleep(0.45)
    tape.mark("doc_typed", times)
    tape.cmd(":w", 48, pre_enter=0.15)
    tape.mark("doc_sent", times)
    tape.sleep(0.12)
    tape.press("G")
    tape.sleep(0.95)
    tape.mark("doc_reply", times)
    tape.sleep(1.0)
    tape.cmd(":only", 42)
    tape.sleep(0.6)

    # Launch background workers and peek at one with gf.
    tape.press("G")
    tape.press("i")
    tape.sleep(0.2)
    tape.human("Launch two workers.", 24)
    tape.key("Escape")
    tape.sleep(0.25)
    tape.mark("workers_typed", times)
    tape.cmd(":w", 48, pre_enter=0.15)
    tape.mark("workers_sent", times)
    tape.sleep(0.12)
    tape.press("G")
    tape.sleep(2.5)
    tape.mark("workers_reply", times)
    tape.sleep(0.8)
    tape.type_text("/acp://", 24)
    tape.enter_clear()
    tape.sleep(0.45)
    tape.mark("links_ready", times)
    tape.sleep(1.5)
    tape.type_text("gf", 30)
    tape.sleep(0.95)
    tape.mark("worker_open", times)
    tape.sleep(2.2)
    tape.cmd(":b#", 45)
    tape.sleep(0.6)
    tape.mark("back_thread", times)

    # Back to the inbox: statuses at a glance, then thread B.
    tape.human(":Coterie inbox", 28)
    tape.sleep(0.1)
    tape.enter_clear()
    tape.sleep(1.0)
    tape.mark("inbox_mid", times)
    tape.sleep(1.5)
    tape.type_text("/Add retry tests", 24)
    tape.enter_clear()
    tape.sleep(0.35)
    tape.mark("search_b", times)
    tape.sleep(0.4)
    tape.key("Ctrl+L")
    tape.key("Enter")
    tape.sleep(0.9)
    tape.mark("open_b", times)
    tape.sleep(0.4)
    tape.press("G")
    tape.press("i")
    tape.sleep(0.2)
    tape.human("Add tests for the retry helper.", 23)
    tape.key("Escape")
    tape.sleep(0.2)
    tape.mark("b_typed", times)
    tape.cmd(":w", 48, pre_enter=0.15)
    tape.mark("b_sent", times)
    tape.sleep(0.12)
    tape.press("G")
    tape.sleep(0.9)
    tape.mark("question", times)
    tape.sleep(1.8)

    # Answer the inline question in place.
    tape.type_text("/Answer", 24)
    tape.enter_clear()
    tape.sleep(0.3)
    tape.key("Ctrl+L")
    tape.sleep(0.15)
    tape.press("A")
    tape.type_text(" 4", 40)
    tape.sleep(0.85)
    tape.key("Escape")
    tape.sleep(0.35)
    tape.mark("answer_typed", times)
    tape.cmd(":w", 48, pre_enter=0.15)
    tape.mark("answer_sent", times)
    tape.sleep(0.2)

    # Watch inbox statuses flip while the tests run.
    tape.human(":Coterie inbox", 28)
    tape.sleep(0.1)
    tape.enter_clear()
    tape.sleep(0.8)
    tape.mark("inbox_working", times)
    tape.sleep(1.45)
    tape.mark("inbox_done", times)
    tape.sleep(1.5)

    # Settle the finished thread and reveal the settled fold.
    tape.type_text("/Add retry tests", 24)
    tape.enter_clear()
    tape.sleep(0.3)
    tape.key("Ctrl+L")
    tape.sleep(0.3)
    tape.type_text("dd", 35)
    tape.sleep(0.5)
    tape.mark("settle_delete", times)
    tape.cmd(":w", 48, pre_enter=0.15)
    tape.mark("settled", times)
    tape.sleep(1.2)
    tape.type_text("/settled", 24)
    tape.enter_clear()
    tape.sleep(0.3)
    tape.key("Ctrl+L")
    tape.sleep(0.45)
    tape.type_text("zo", 32)
    tape.sleep(0.9)
    tape.mark("settled_open", times)
    tape.sleep(1.8)
    tape.mark("end", times)
    tape.sleep(0.8)
    return tape


# ---------------------------------------------------------------------------
# Camera, callouts, highlights, brand cards


OK = "#a8cc8c"

# Source-space crops in the reference 1600x900 layout. Keeping crops in
# pixels makes callout placement and framing predictable.
FOCUS = (1.14, 0.0, 52.0)       # full UI, slight push-in
QUESTION = (1.16, 20.0, 100.0)  # inline question block, without the winbar
WIDE = (1.0, 0.0, 0.0)          # whole terminal, for full-width tool lines

CARD_FADE = 0.18


@dataclass
class CameraKey:
    t: float
    zoom: float
    fx: float = 0.5
    fy: float = 0.5


@dataclass
class Callout:
    start: float
    end: float
    text: str
    sx: float
    sy: float
    accent: str = ACCENT


@dataclass
class Highlight:
    start: float
    end: float
    rect: tuple[float, float, float, float]  # normalized in the terminal source
    accent: str = ACCENT


def smooth(u: float) -> float:
    u = max(0.0, min(1.0, u))
    return u * u * (3 - 2 * u)


def src_rect(x0: float, y0: float, x1: float, y1: float) -> tuple[float, float, float, float]:
    return (x0 / REF_W, y0 / REF_H, x1 / REF_W, y1 / REF_H)


def crop_target(crop: tuple[float, float, float]) -> tuple[float, float, float]:
    zoom, ref_left, ref_top = crop
    left = ref_left * SRC_SCALE
    top = ref_top * SRC_SCALE
    cw = TERM_W / zoom
    ch = TERM_H / zoom
    fx = (left + cw / 2) / TERM_W
    fy = (top + ch / 2) / TERM_H
    return zoom, fx, fy


class CameraPlan:
    """Discrete camera moves with holds, expressed as crop targets."""

    def __init__(self, start_crop: tuple[float, float, float] = WIDE) -> None:
        self.target = crop_target(start_crop)
        self.keys = [CameraKey(0.0, *self.target)]
        self.last_t = 0.0

    def move(self, arrive: float, crop: tuple[float, float, float], dur: float = 0.42) -> None:
        zoom, fx, fy = crop_target(crop)
        end = max(arrive, self.last_t + dur)
        start = end - dur
        if start < self.last_t:
            start = self.last_t
            end = start + dur
        if start > self.last_t + 0.001:
            self.keys.append(CameraKey(start, *self.target))
        self.keys.append(CameraKey(end, zoom, fx, fy))
        self.target = (zoom, fx, fy)
        self.last_t = end


def camera_at(t: float, keys: list[CameraKey]) -> tuple[float, float, float]:
    if not keys:
        return 1.0, 0.5, 0.5
    if t <= keys[0].t:
        return keys[0].zoom, keys[0].fx, keys[0].fy
    for a, b in zip(keys, keys[1:]):
        if t <= b.t:
            span = max(1e-6, b.t - a.t)
            u = smooth((t - a.t) / span)
            return (
                a.zoom + (b.zoom - a.zoom) * u,
                a.fx + (b.fx - a.fx) * u,
                a.fy + (b.fy - a.fy) * u,
            )
    last = keys[-1]
    return last.zoom, last.fx, last.fy


def camera_keys_for(ev: dict[str, float]) -> list[CameraKey]:
    plan = CameraPlan(FOCUS)
    # Pull back for full-width worker links, zoom the inline question, then
    # return to the inbox for status and settle.
    plan.move(ev["workers_sent"] + 0.02, WIDE)
    plan.move(ev["inbox_mid"] - 0.15, FOCUS)
    plan.move(ev["question"] - 0.05, QUESTION, 0.42)
    plan.move(ev["answer_sent"] + 0.70, FOCUS)
    return plan.keys


def callouts_for(ev: dict[str, float]) -> list[Callout]:
    return [
        Callout(
            ev["inbox_open"] + 0.35,
            ev["threads_ready"] + 0.55,
            "one line per thread · `:w` starts it",
            98,
            260,
        ),
        Callout(
            ev["search_a"] - 0.55,
            ev["open_a"] + 1.0,
            "`Enter` opens the thread buffer",
            98,
            260,
        ),
        Callout(
            ev["open_a"] + 1.05,
            ev["a_sent"] + 0.25,
            "ask in the buffer · `:w` sends",
            98,
            260,
        ),
        Callout(
            ev["a_sent"] + 0.38,
            ev["a_reply"] + 1.25,
            "tools fold · reply streams in",
            610,
            560,
        ),
        Callout(
            ev["jump"] - 0.52,
            ev["edit_done"] + 0.35,
            "`[[` jumps back · edit the message",
            610,
            600,
        ),
        Callout(
            ev["edit_done"] + 0.35,
            ev["rewind_done"] + 1.15,
            "`:w` rewinds · the agent continues",
            610,
            600,
        ),
        Callout(
            ev["rewind_done"] + 1.25,
            ev["reply_done"] + 0.55,
            "select code in the split · `:C reply` quotes it",
            690,
            600,
        ),
        Callout(
            ev["reply_done"] + 0.60,
            ev["doc_sent"] + 0.05,
            "quoted path and lines in the draft",
            690,
            600,
        ),
        Callout(
            ev["workers_sent"] + 0.25,
            ev["links_ready"] - 0.55,
            "agent launches workers in parallel",
            60,
            690,
        ),
        Callout(
            ev["links_ready"] - 0.35,
            ev["worker_open"] - 0.30,
            "`gf` opens a worker buffer",
            60,
            690,
        ),
        Callout(
            ev["worker_open"] - 0.20,
            ev["worker_open"] + 2.30,
            "workers are buffers too",
            60,
            480,
        ),
        Callout(
            ev["inbox_mid"] - 0.05,
            ev["search_b"] + 0.30,
            "every thread at a glance",
            98,
            330,
        ),
        Callout(
            ev["question"] - 0.05,
            ev["answer_sent"] + 0.35,
            "the question is text · answer in place",
            100,
            560,
        ),
        Callout(
            ev["inbox_working"] + 0.15,
            ev["inbox_done"] + 1.60,
            "status flips as the tests finish",
            98,
            330,
        ),
        Callout(
            ev["settle_delete"] - 1.3,
            ev["settled"] + 1.1,
            "`dd` then `:w` settles the thread",
            98,
            330,
        ),
        Callout(
            ev["settled_open"] - 0.75,
            ev["end"] + 3.0,
            "done · tucked under settled",
            98,
            390,
            OK,
        ),
    ]


def highlights_for(ev: dict[str, float]) -> list[Highlight]:
    return [
        Highlight(
            ev["threads_ready"] + 0.15,
            ev["search_a"] - 0.25,
            src_rect(50, 100, 1020, 190),
        ),
        Highlight(
            ev["jump"] + 0.05,
            ev["rewind_sent"] + 0.1,
            src_rect(50, 104, 1160, 142),
        ),
        Highlight(
            ev["select_done"] - 0.65,
            ev["reply_done"] + 0.1,
            src_rect(50, 180, 600, 300),
        ),
        Highlight(
            ev["question"] - 0.1,
            ev["answer_sent"] + 0.35,
            src_rect(50, 180, 950, 460),
        ),
        Highlight(
            ev["inbox_working"] + 0.15,
            ev["inbox_done"] + 0.95,
            src_rect(50, 100, 1020, 265),
        ),
        Highlight(
            ev["settled_open"] - 0.8,
            ev["end"] + 3.0,
            src_rect(80, 240, 980, 345),
            OK,
        ),
    ]


def parse_rich(text: str) -> list[tuple[str, str]]:
    return [(kind, chunk) for kind, chunk in (
        ("code" if i % 2 else "body", chunk) for i, chunk in enumerate(text.split("`"))
    ) if chunk]


def callout_image(text: str, accent: str = ACCENT) -> Image.Image:
    key = text
    if accent != ACCENT:
        key = text + "\0" + accent
    cached = _CALLOUTS.get(key)
    if cached is not None:
        return cached
    probe = ImageDraw.Draw(Image.new("RGBA", (1, 1)))
    body = font(24)
    code = font(21)
    parts = parse_rich(text)
    gap = 7
    widths = []
    for kind, chunk in parts:
        f = code if kind == "code" else body
        w = probe.textlength(chunk, font=f)
        if kind == "code":
            w += 18
        widths.append(w)
    text_w = int(math.ceil(sum(widths) + gap * max(0, len(parts) - 1)))
    card_h = 50
    pad_x = 18
    width = text_w + pad_x * 2 + 8
    img = Image.new("RGBA", (width, card_h), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.rounded_rectangle(
        [0, 0, width - 1, card_h - 1],
        radius=9,
        fill=(15, 17, 21, 246),
        outline=(59, 63, 71, 255),
        width=1,
    )
    d.rectangle([0, 10, 4, card_h - 11], fill=accent)
    x = pad_x + 8
    cy = card_h // 2
    for kind, chunk in parts:
        f = code if kind == "code" else body
        if kind == "code":
            cw = probe.textlength(chunk, font=f) + 18
            d.rounded_rectangle(
                [x - 2, cy - 15, x + cw - 8, cy + 15],
                radius=5,
                fill=CHIP_BG,
                outline=accent,
                width=1,
            )
            d.text((x + 7, cy - 1), chunk, font=f, fill=accent, anchor="lm")
            x += cw + gap
        else:
            d.text((x, cy - 1), chunk, font=f, fill=PAPER, anchor="lm")
            x += probe.textlength(chunk, font=f) + gap
    _CALLOUTS[key] = img
    return img


def brand_card(tagline: str, cta: str = "") -> Image.Image:
    key = (tagline, cta)
    cached = _BRANDS.get(key)
    if cached is not None:
        return cached
    img = Image.new("RGB", (W, H), INK)
    d = ImageDraw.Draw(img)
    if _asterism_font() != FONT_MONO:
        d.text((W / 2, 228), "⁂", font=font(116, asterism=True), fill=PAPER, anchor="mm")
    else:
        tiny = font(64)
        for dx, dy in ((0, -42), (-48, 38), (48, 38)):
            d.text((W / 2 + dx, 228 + dy), "*", font=tiny, fill=PAPER, anchor="mm")
    d.text((W / 2, 340), "coterie.nvim", font=font(56), fill=PAPER, anchor="mm")
    d.rounded_rectangle([W / 2 - 36, 390, W / 2 + 36, 393], radius=2, fill=ACCENT)
    d.text((W / 2, 438), tagline, font=font(24), fill=PAPER_DIM, anchor="mm")
    if cta:
        f = font(22)
        text_w = d.textlength(cta, font=f)
        cx = W / 2 - (text_w + 28) / 2
        cy = 508
        d.rounded_rectangle([cx, cy - 20, cx + text_w + 28, cy + 20], radius=7, fill=CHIP_BG, outline=ACCENT, width=1)
        d.text((cx + 14, cy - 1), cta, font=f, fill=ACCENT, anchor="lm")
    _BRANDS[key] = img
    return img


def terminal_view(src: Image.Image, t: float, keys: list[CameraKey]) -> tuple[Image.Image, tuple[float, float, float, float]]:
    zoom, fx, fy = camera_at(t, keys)
    zoom = max(1.0, zoom)
    cw = TERM_W / zoom
    ch = TERM_H / zoom
    left = min(max(fx * TERM_W - cw / 2, 0.0), TERM_W - cw)
    top = min(max(fy * TERM_H - ch / 2, 0.0), TERM_H - ch)
    box = (int(round(left)), int(round(top)), int(round(left + cw)), int(round(top + ch)))
    view = src.crop(box).resize((W, H), Image.Resampling.LANCZOS)
    return view, (left, top, cw, ch)


def overlay_state(
    t: float,
    callouts: list[Callout],
    highlights: list[Highlight],
) -> tuple[tuple[object, ...], ...]:
    state: list[tuple[object, ...]] = []
    for c in callouts:
        if c.start <= t < c.end:
            opacity = min(1.0, (t - c.start) / CARD_FADE, (c.end - t) / CARD_FADE)
            if opacity > 0.01:
                state.append(("c", c.text, c.sx, c.sy, c.accent, round(opacity, 2)))
    for hl in highlights:
        if hl.start <= t < hl.end:
            state.append(("h", hl.rect, hl.accent))
    return tuple(state)


def apply_overlays(
    view: Image.Image,
    t: float,
    bounds: tuple[float, float, float, float],
    callouts: list[Callout],
    highlights: list[Highlight],
) -> Image.Image:
    left, top, cw, ch = bounds
    for hl in highlights:
        if hl.start <= t < hl.end:
            sx0 = (hl.rect[0] * TERM_W - left) / cw * W
            sy0 = (hl.rect[1] * TERM_H - top) / ch * H
            sx1 = (hl.rect[2] * TERM_W - left) / cw * W
            sy1 = (hl.rect[3] * TERM_H - top) / ch * H
            bx0 = max(0, min(W, int(round(sx0))))
            by0 = max(0, min(H, int(round(sy0))))
            bx1 = max(0, min(W, int(round(sx1))))
            by1 = max(0, min(H, int(round(sy1))))
            if bx1 - bx0 > 4 and by1 - by0 > 4:
                ImageDraw.Draw(view).rounded_rectangle(
                    [bx0 + 2, by0 + 2, bx1 - 2, by1 - 2],
                    radius=10,
                    outline=hl.accent,
                    width=3,
                )
    active = [c for c in callouts if c.start <= t < c.end]
    if not active:
        return view
    for c in active:
        opacity = min(1.0, (t - c.start) / CARD_FADE, (c.end - t) / CARD_FADE)
        if opacity <= 0.01:
            continue
        card = callout_image(c.text, c.accent)
        x = (c.sx * SRC_SCALE - left) / cw * W
        y = (c.sy * SRC_SCALE - top) / ch * H
        x = max(SAFE, min(W - SAFE - card.width, int(round(x))))
        y = max(SAFE, min(H - SAFE - card.height, int(round(y))))
        if opacity >= 0.999:
            region = view.crop((x, y, x + card.width, y + card.height))
            out = Image.alpha_composite(region.convert("RGBA"), card)
            view.paste(out.convert("RGB"), (x, y))
        else:
            mask = card.getchannel("A").point(lambda a: int(a * opacity))
            view.paste(card.convert("RGB"), (x, y), mask)
    return view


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


def run(cmd: list[str], env: dict[str, str] | None = None) -> None:
    print("+", " ".join(cmd[:8]), "..." if len(cmd) > 8 else "")
    subprocess.run(cmd, check=True, cwd=ROOT, env=env)


def render_final_gif(
    terminal: Path,
    final_gif: Path,
    times: dict[str, float],
    demo_name: str,
    tape_clock: float,
) -> float:
    started = time.time()
    duration = probe_duration(terminal)
    scale = duration / tape_clock if tape_clock > 0 else 1.0
    ev = {k: v * scale for k, v in times.items() if not k.startswith("_")}
    print(
        f"[{demo_name}] Timeline: tape={tape_clock:.2f}s, video={duration:.2f}s, "
        f"scale={scale:.4f}, fps={GIF_FPS}"
    )
    print(
        f"[{demo_name}] Events: "
        + ", ".join(f"{k}={v:.2f}s" for k, v in ev.items())
    )

    keys = camera_keys_for(ev)
    callouts = callouts_for(ev)
    highlights = highlights_for(ev)
    card = brand_card("your agent workspace, in a buffer", ":Coterie inbox")

    term_end = INTRO_HOLD + duration
    total = term_end + END_FADE + END_HOLD
    total_frames = int(round(total * GIF_FPS))
    print(f"[{demo_name}] Rendering {total_frames} frames ({total:.2f}s)")

    decoder = subprocess.Popen(
        [
            "ffmpeg",
            "-v",
            "error",
            "-i",
            str(terminal),
            "-vf",
            f"fps={GIF_FPS}",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb24",
            "-",
        ],
        stdout=subprocess.PIPE,
    )
    options = GifOptions(
        width=W,
        height=H,
        fps=GIF_FPS,
        colors=GIF_COLORS,
        dither="none",
        stats_mode="diff",
        mode="spool",
        work_dir=terminal.parent,
    )

    src_bytes = TERM_W * TERM_H * 3
    last_src: bytes | None = None
    last_view: Image.Image | None = None
    last_state: tuple[object, ...] | None = None
    decoder_eof = False

    def read_src() -> bytes | None:
        nonlocal decoder_eof
        if decoder_eof:
            return None
        buf = decoder.stdout.read(src_bytes)
        if len(buf) < src_bytes:
            decoder_eof = True
            return None
        return buf

    try:
        with GifEncoder(final_gif, options) as encoder:
            for n in range(total_frames):
                t = n / GIF_FPS
                if t < INTRO_HOLD:
                    frame = card
                elif t < term_end:
                    term_t = t - INTRO_HOLD
                    buf = read_src()
                    prev_src = last_src
                    if buf is not None:
                        last_src = buf
                    zoom, fx, fy = camera_at(term_t, keys)
                    zoom = max(1.0, zoom)
                    cw = TERM_W / zoom
                    ch = TERM_H / zoom
                    left = min(max(fx * TERM_W - cw / 2, 0.0), TERM_W - cw)
                    top = min(max(fy * TERM_H - ch / 2, 0.0), TERM_H - ch)
                    state = (
                        round(left, 3),
                        round(top, 3),
                        round(cw, 3),
                        round(ch, 3),
                        overlay_state(term_t, callouts, highlights),
                    )
                    same_src = buf is None or buf == prev_src
                    if last_src is not None and same_src and state == last_state and last_view is not None:
                        view = last_view
                    elif last_src is not None:
                        src = Image.frombytes("RGB", (TERM_W, TERM_H), last_src)
                        view, bounds = terminal_view(src, term_t, keys)
                        view = apply_overlays(view, term_t, bounds, callouts, highlights)
                        last_view = view
                        last_state = state
                    else:
                        view = Image.new("RGB", (W, H), INK)
                    if t < INTRO_HOLD + INTRO_FADE:
                        u = smooth((t - INTRO_HOLD) / INTRO_FADE)
                        frame = Image.blend(card, view, u)
                    else:
                        frame = view
                else:
                    u = (t - term_end) / END_FADE
                    end_base = last_view if last_view is not None else card
                    if u >= 1:
                        frame = card
                    else:
                        frame = Image.blend(end_base, card, smooth(u))
                encoder.write_frame(frame)
    finally:
        if decoder.stdout:
            decoder.stdout.close()
        if decoder.poll() is None:
            decoder.terminate()
            try:
                decoder.wait(timeout=2)
            except subprocess.TimeoutExpired:
                decoder.kill()
                decoder.wait()
    stats = encoder.stats
    extra = f", encode {stats.seconds_total:.1f}s" if stats else ""
    print(f"[{demo_name}] Rendered GIF in {time.time() - started:.1f}s{extra}")
    return total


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


def build_one(name: str, builder, outfile: str, fresh: bool) -> None:
    work = BASE_WORK / name
    project = work / "project"
    work.mkdir(parents=True, exist_ok=True)
    ASSETS.mkdir(exist_ok=True)
    prepare_project(project)

    times: dict[str, float] = {}
    tape = builder(times, work)
    tape_path = work / "coterie.tape"
    tape_path.write_text("\n".join(tape.lines) + "\n", encoding="utf-8")

    terminal = work / "terminal.mp4"
    cache_path = work / "terminal.cache.json"
    fingerprint = recording_fingerprint(tape.lines)
    final_gif = ASSETS / outfile

    output_digest = hashlib.sha256(fingerprint.encode("utf-8"))
    output_digest.update((ROOT / "demo" / "build_demo.py").read_bytes())
    output_digest.update((ROOT / "demo" / "gif_encode.py").read_bytes())
    outputs_fp = output_digest.hexdigest()
    outputs_cache = work / "outputs.cache.json"
    if not fresh and final_gif.exists() and outputs_cache.exists():
        try:
            if json.loads(outputs_cache.read_text(encoding="utf-8")).get("fingerprint") == outputs_fp:
                print(f"[{name}] Demo assets are up to date (pass --fresh to rebuild).")
                return
        except (OSError, ValueError):
            pass

    cached = False
    if not fresh and terminal.exists() and cache_path.exists():
        try:
            cached = json.loads(cache_path.read_text(encoding="utf-8")).get("fingerprint") == fingerprint
        except (OSError, ValueError):
            cached = False

    demo_started = time.time()
    if cached:
        print(f"[{name}] Reusing cached VHS recording (pass --fresh to re-record)")
    else:
        for scratch_name in ("state", "data", "cache"):
            scratch = work / scratch_name
            if scratch.exists():
                shutil.rmtree(scratch)
            scratch.mkdir()
        terminal.unlink(missing_ok=True)
        print(f"[{name}] Recording terminal with VHS (tape clock {tape.t:.2f}s)...")
        fonts_conf = work / "fonts.conf"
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
    print(f"[{name}] Recorded/analysis stage: {time.time() - demo_started:.1f}s")

    total = render_final_gif(terminal, final_gif, times, name, tape.t)
    outputs_cache.write_text(json.dumps({"fingerprint": outputs_fp}), encoding="utf-8")
    print(f"[{name}] Wrote {final_gif.relative_to(ROOT)} ({final_gif.stat().st_size / 1024 / 1024:.2f} MB)")
    print(f"[{name}] Final duration: {total:.1f}s")


def main() -> int:
    parser = argparse.ArgumentParser(description="Build the coterie.nvim README demo GIF.")
    parser.add_argument(
        "--fresh",
        action="store_true",
        help="re-record the VHS terminal even when a cached recording matches the current tape",
    )
    args = parser.parse_args()
    started = time.time()
    build_one("coterie-demo", build_tape, "coterie-demo.gif", args.fresh)
    print(f"Total time: {time.time() - started:.1f}s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
