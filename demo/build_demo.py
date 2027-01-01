#!/usr/bin/env python3
"""Record and compose the coterie.nvim README demo GIF.

The terminal part is recorded from a real Neovim TUI by VHS, driven by the
deterministic ACP agent in demo/demo_acp_agent.py, using Neovim's default
colorscheme (demo/init.lua).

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
import random
import shlex
import shutil
import subprocess
import time
from pathlib import Path

import numpy as np
from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
BASE_WORK = Path(os.environ.get("COTERIE_DEMO_WORK", "/tmp/opencode/coterie-demo"))
WORK = BASE_WORK
ASSETS = ROOT / "demo" / "assets"
PROJECT = WORK / "project"
FONT_DIR = ROOT / "demo" / "fonts"

FONT_MONO = str(FONT_DIR / "SourceCodePro-Regular.otf")

W, H = 1280, 720
VIEW_W, VIEW_H = 1280, 720
TERM_W, TERM_H = 1280, 720
OUT_FPS = 30

GIF_FPS = 15
GIF_COLORS = 128

# Neovim default colorscheme (dark): Normal bg/fg, float bg, statusline bg.
BG = "#14161b"
FG = "#e0e2ea"
MUTED = "#9b9ea4"
LINE = "#4f5258"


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
        self.type_text(":", 30)
        self.sleep(0.06)
        self.key("Escape")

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

    def read_scroll(self, lines: int, dwell: float) -> None:
        self.type_text(f"{lines}k", 45)
        self.sleep(dwell)
        self.press("G")
        self.sleep(0.5)

    def mark(self, name: str, times: dict[str, float]) -> None:
        times[name] = self.t


def prepare_project() -> None:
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


def tape_header(tape: Tape) -> None:
    state = WORK / "state"
    data = WORK / "data"
    cache = WORK / "cache"
    tape.raw(f'Output "{WORK / "terminal.mp4"}"')
    tape.raw('Set Shell "bash"')
    tape.raw("Set FontSize 24")
    tape.raw('Set FontFamily "Source Code Pro"')
    tape.raw(f"Set Width {TERM_W}")
    tape.raw(f"Set Height {TERM_H}")
    tape.raw("Set Padding 48")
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

    tape.t = 0.0


def build_tape(times: dict[str, float]) -> Tape:
    tape = Tape()
    tape_header(tape)
    tape.sleep(0.9)
    tape.human(":Coterie agent-a", 37)
    tape.sleep(0.25)
    tape.enter_clear()
    tape.sleep(2.0)
    tape.mark("open_done", times)

    tape.sleep(0.6)
    tape.press("i")
    tape.human("Add a retry helper to lua/http.lua and wire it into the client.", 31)
    tape.key("Escape")
    tape.sleep(0.5)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("send_1", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(3.1)
    tape.mark("reply_1", times)
    tape.read_scroll(4, 1.2)
    tape.sleep(0.6)

    tape.type_text("gg3j", 50)
    tape.sleep(0.8)
    tape.type_text("K", 45)
    tape.sleep(0.35)
    tape.mark("hover_open", times)
    tape.sleep(2.5)
    # First K focuses the preview, second K (in the preview) closes it and
    # returns focus to the chat.
    tape.type_text("K", 45)
    tape.sleep(0.35)
    tape.type_text("K", 45)
    tape.sleep(0.5)
    tape.mark("hover_close", times)

    tape.press("G")
    tape.sleep(0.5)
    tape.press("i")
    tape.sleep(0.8)
    tape.human("Add tests for the retry helper.", 31)
    tape.key("Escape")
    tape.sleep(0.5)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("tests_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(1.2)
    tape.mark("question", times)
    tape.sleep(2.0)
    tape.press("i")
    tape.type_text(" 4", 40)
    tape.key("Escape")
    tape.sleep(0.55)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("answer_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(0.7)
    tape.press("i")
    tape.sleep(0.6)
    tape.human("Also add a changelog entry.", 31)
    tape.key("Escape")
    tape.sleep(0.4)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("queue_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(6.0)
    tape.mark("queue_done", times)
    tape.sleep(0.6)

    tape.sleep(0.4)
    tape.type_text("[[", 40)
    tape.sleep(1.0)
    tape.mark("jump_done", times)
    tape.press("A")
    tape.sleep(0.3)
    tape.human(" Mention the retry default.", 34)
    tape.sleep(0.7)
    tape.key("Escape")
    tape.sleep(1.1)
    tape.mark("edit_done", times)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("rewind_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(2.0)
    tape.mark("rewind_done", times)
    tape.sleep(0.6)

    tape.sleep(0.7)
    tape.human(":Coterie model pro high", 37)
    tape.sleep(0.25)
    tape.enter_clear()
    tape.sleep(2.4)
    tape.mark("model_done", times)
    tape.human(":Coterie harness agent-b", 37)
    tape.sleep(0.25)
    tape.enter_clear()
    tape.sleep(3.4)
    tape.mark("harness_done", times)
    tape.type_text("/Handoff", 26)
    tape.enter_clear()
    tape.sleep(0.7)
    # The handoff block is one line inline; K previews the document.
    tape.type_text("K", 45)
    tape.sleep(0.35)
    tape.sleep(2.6)
    tape.type_text("K", 45)
    tape.sleep(0.35)
    tape.type_text("K", 45)
    tape.sleep(0.6)
    tape.cmd(":nohlsearch", 50)
    tape.press("G")
    tape.press("i")
    tape.sleep(0.7)
    tape.human("Summarize what changed.", 31)
    tape.key("Escape")
    tape.sleep(0.45)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("summary_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(1.9)
    tape.mark("summary_done", times)
    tape.sleep(0.6)

    tape.human(":split lua/http.lua", 37)
    tape.sleep(0.25)
    tape.enter_clear()
    tape.sleep(0.9)
    tape.mark("split_open", times)
    tape.type_text("/local function request", 22)
    tape.enter_clear()
    tape.sleep(0.5)
    tape.type_text("V2j", 22)
    tape.sleep(0.7)
    tape.mark("select_done", times)
    tape.human(":C reply", 37)
    tape.sleep(0.25)
    tape.key("Enter")
    tape.sleep(1.3)
    tape.mark("reply_done", times)
    tape.key("Escape")
    tape.cmd(":nohlsearch", 50)
    tape.sleep(0.2)
    tape.press("i")
    tape.sleep(0.15)
    tape.human("Document this helper.", 31)
    tape.key("Escape")
    tape.sleep(0.5)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("reply_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(2.0)
    tape.mark("reply_reply_done", times)
    tape.sleep(0.5)
    tape.cmd(":only", 50)
    tape.sleep(0.7)

    tape.press("G")
    tape.press("i")
    tape.sleep(1.0)
    tape.human("Launch two workers in parallel.", 31)
    tape.key("Escape")
    tape.sleep(0.45)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("workers_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(4.4)
    tape.mark("workers_done", times)
    tape.read_scroll(3, 1.0)
    tape.sleep(0.4)
    tape.type_text("/acp://", 26)
    tape.enter_clear()
    tape.sleep(0.7)
    tape.type_text("gf", 30)
    tape.sleep(1.1)
    tape.mark("worker_open", times)
    tape.sleep(2.5)
    tape.cmd(":b#", 50)
    tape.sleep(1.0)
    tape.cmd(":nohlsearch", 50)
    tape.press("G")
    tape.sleep(1.3)
    tape.mark("workers_end", times)

    tape.human(":Coterie inbox", 37)
    tape.sleep(0.25)
    tape.enter_clear()
    tape.sleep(1.7)
    tape.mark("inbox_open", times)
    tape.sleep(0.9)
    tape.type_text("gg", 40)
    tape.sleep(0.5)
    tape.type_text("yy", 40)
    tape.sleep(0.4)
    tape.type_text("p", 40)
    tape.sleep(0.8)
    tape.mark("fork_pasted", times)
    tape.press("A")
    tape.human(" (copy)", 40)
    tape.key("Escape")
    tape.sleep(0.8)
    tape.mark("fork_edited", times)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("fork_written", times)
    tape.sleep(6.2)
    tape.mark("fork_done", times)
    tape.sleep(0.9)
    tape.human(":wincmd j", 37)
    tape.sleep(0.25)
    tape.enter_clear()
    tape.sleep(1.1)
    tape.human(":Coterie settle", 37)
    tape.sleep(0.25)
    tape.enter_clear()
    tape.sleep(1.9)
    tape.mark("settle_done", times)
    tape.sleep(0.7)
    tape.type_text("/settled", 26)
    tape.enter_clear()
    tape.sleep(0.6)
    tape.type_text("zo", 30)
    tape.sleep(2.4)
    tape.cmd(":nohlsearch", 50)
    tape.press("j")
    tape.sleep(1.1)
    tape.mark("end", times)
    tape.sleep(1.0)
    return tape


def build_tape_inbox(times: dict[str, float]) -> Tape:
    tape = Tape()
    tape_header(tape)
    tape.sleep(0.9)
    tape.human(":Coterie agent-a", 37)
    tape.sleep(0.25)
    tape.enter_clear()
    tape.sleep(2.0)
    tape.mark("open_done", times)
    tape.sleep(0.6)
    tape.press("i")
    tape.human("Add a retry helper to lua/http.lua and wire it into the client.", 31)
    tape.key("Escape")
    tape.sleep(0.5)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(3.4)
    tape.mark("reply_done", times)
    tape.read_scroll(3, 1.0)
    tape.human(":Coterie inbox", 37)
    tape.sleep(0.25)
    tape.enter_clear()
    tape.sleep(2.0)
    tape.mark("inbox_open", times)
    tape.sleep(1.0)
    tape.type_text("gg", 40)
    tape.sleep(0.6)
    tape.type_text("K", 45)
    tape.sleep(0.35)
    tape.sleep(2.6)
    tape.type_text("K", 45)
    tape.sleep(0.35)
    tape.type_text("K", 45)
    tape.sleep(0.6)
    tape.type_text("yy", 40)
    tape.sleep(0.4)
    tape.type_text("p", 40)
    tape.sleep(0.8)
    tape.press("A")
    tape.human(" (copy)", 40)
    tape.key("Escape")
    tape.sleep(0.8)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("fork_written", times)
    tape.sleep(6.2)
    tape.mark("fork_done", times)
    tape.press("G")
    tape.sleep(0.4)
    tape.press("o")
    tape.sleep(0.3)
    tape.human("Fix the flaky retry test", 31)
    tape.key("Escape")
    tape.sleep(0.8)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("draft_written", times)
    tape.sleep(4.6)
    tape.mark("draft_created", times)
    tape.type_text("/Retry helper$", 26)
    tape.enter_clear()
    tape.sleep(0.6)
    tape.type_text("dd", 40)
    tape.sleep(0.4)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("settle_written", times)
    tape.sleep(2.2)
    tape.mark("settle_done", times)
    tape.type_text("/settled", 26)
    tape.enter_clear()
    tape.sleep(0.6)
    tape.type_text("zo", 30)
    tape.sleep(2.4)
    tape.cmd(":nohlsearch", 50)
    tape.type_text("/(copy)", 26)
    tape.enter_clear()
    tape.sleep(0.6)
    tape.cmd(":nohlsearch", 50)
    tape.key("Enter")
    tape.sleep(1.2)
    tape.mark("fork_opened", times)
    tape.press("G")
    tape.press("i")
    tape.sleep(0.7)
    tape.human("Summarize what changed.", 31)
    tape.key("Escape")
    tape.sleep(0.45)
    tape.cmd(":w", 60, pre_enter=0.25)
    tape.mark("summary_sent", times)
    tape.sleep(0.15)
    tape.press("G")
    tape.sleep(2.4)
    tape.mark("summary_done", times)
    tape.human(":Coterie inbox", 37)
    tape.sleep(0.25)
    tape.enter_clear()
    tape.sleep(2.2)
    tape.mark("end", times)
    tape.sleep(1.0)
    return tape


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


def render_final_gif(terminal: Path, final_gif: Path, times: dict[str, float]) -> None:
    tape_clock = max(times.values()) + 0.8
    duration = probe_duration(terminal)
    term_fps = probe_fps(terminal)
    scale = duration / tape_clock if tape_clock > 0 else 1.0
    ev = {k: v * scale for k, v in times.items()}
    print(
        f"Timeline: tape={tape_clock:.2f}s, video={duration:.2f}s, "
        f"fps={term_fps:g}, scale={scale:.4f}"
    )
    print("Events: " + ", ".join(f"{k}={v:.2f}s" for k, v in ev.items()))

    total = duration
    total_frames = int(round(total * OUT_FPS))
    print(f"Rendering {total_frames} frames ({total:.2f}s)")

    work_mp4 = terminal.parent / "composed.mp4"
    decoder = subprocess.Popen(
        ["ffmpeg", "-v", "error", "-i", str(terminal), "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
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
            need_index = int(math.floor(t * term_fps))
            if need_index != term_index and not decoder_eof:
                if need_index < term_index:
                    need_index = term_index
                while term_index < need_index:
                    next_term = read_term_frame()
                    if next_term is None:
                        decoder_eof = True
                        break
                    current_term = next_term
                    term_index += 1
            assert current_term is not None
            src = Image.fromarray(current_term, "RGB")
            if src.size != (VIEW_W, VIEW_H):
                src = src.resize((VIEW_W, VIEW_H), Image.Resampling.BICUBIC)
            encoder.stdin.write(src.tobytes())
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
        f"fps={GIF_FPS},scale={W}:{H}:flags=lanczos,split[s0][s1];"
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


def build_one(name: str, builder, outfile: str, fresh: bool, started: float) -> None:
    global WORK, PROJECT
    WORK = BASE_WORK / name
    PROJECT = WORK / "project"
    WORK.mkdir(parents=True, exist_ok=True)
    ASSETS.mkdir(exist_ok=True)
    prepare_project()

    times: dict[str, float] = {}
    tape = builder(times)
    tape_path = WORK / "coterie.tape"
    tape_path.write_text("\n".join(tape.lines) + "\n", encoding="utf-8")

    terminal = WORK / "terminal.mp4"
    cache_path = WORK / "terminal.cache.json"
    fingerprint = recording_fingerprint(tape.lines)
    final_gif = ASSETS / outfile

    output_digest = hashlib.sha256(fingerprint.encode("utf-8"))
    output_digest.update((ROOT / "demo" / "build_demo.py").read_bytes())
    outputs_fp = output_digest.hexdigest()
    outputs_cache = WORK / "outputs.cache.json"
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
            scratch = WORK / scratch_name
            if scratch.exists():
                shutil.rmtree(scratch)
            scratch.mkdir()
        terminal.unlink(missing_ok=True)
        print(f"[{name}] Recording terminal with VHS (tape clock {tape.t:.2f}s)...")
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
    print(f"[{name}] Recorded/analysis stage: {time.time() - demo_started:.1f}s")

    render_final_gif(terminal, final_gif, times)
    outputs_cache.write_text(json.dumps({"fingerprint": outputs_fp}), encoding="utf-8")
    print(f"[{name}] Wrote {final_gif.relative_to(ROOT)} ({final_gif.stat().st_size / 1024 / 1024:.2f} MB)")
    print(f"[{name}] Final duration: {probe_duration(WORK / 'composed.mp4'):.2f}s")


def main() -> int:
    parser = argparse.ArgumentParser(description="Build the coterie.nvim README demo GIFs.")
    parser.add_argument(
        "--fresh",
        action="store_true",
        help="re-record the VHS terminal even when a cached recording matches the current tape",
    )
    args = parser.parse_args()
    started = time.time()
    for name, builder, outfile in (
        ("coterie-demo", build_tape, "coterie-demo.gif"),
        ("coterie-inbox-demo", build_tape_inbox, "coterie-inbox.gif"),
    ):
        build_one(name, builder, outfile, args.fresh, started)
    print(f"Total time: {time.time() - started:.1f}s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
