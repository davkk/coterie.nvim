#!/usr/bin/env python3
"""Fast raw-frames -> GIF encoder for the coterie demo pipeline.

Self-contained encoding layer only: it accepts finished rgb24 frames
(1280x720 at 15 fps by default, matching build_demo.py's GIF stage) and
writes a crisp looping GIF. Tape recording, story timing, zooms, callouts
and brand cards stay in the caller; this module only turns frames into a
GIF as fast as possible.

Usage as a library (spool mode, the default and fastest)::

    from gif_encode import GifEncoder

    with GifEncoder("demo/assets/coterie-demo.gif") as enc:
        for frame in composed_frames:      # bytes, 1280*720*3 each
            enc.write_frame(frame)
    stats = enc.stats                      # timings + output size

Or one-shot from an existing raw file / mp4::

    encode_raw_file("frames.rgb", "out.gif")
    encode_mp4_file("composed.mp4", "out.gif")

Or from the command line::

    python3 demo/gif_encode.py frames.rgb -o out.gif

Why spool + two-pass is the default (measured on a 50 s, 1280x720, 15 fps
synthetic rgb24 clip, 750 frames / 2.07 GB, this machine; absolute times
vary under load, the ordering does not):

    strategy                                  seconds   GIF size
    spool two-pass (palettegen+paletteuse)     2.10 s    0.80 MiB
    spool + copy raw to tmpfs first            2.68 s    0.80 MiB
    pipe single-pass (split filtergraph)       7.89 s    0.80 MiB
    x264 veryfast crf18 + two-pass gif         8.51 s    2.41 MiB
    x264 veryfast crf18 + single-pass gif     12.12 s    2.41 MiB

The single-pass pipe graph makes palettegen wait for every frame before
paletteuse can emit anything, so ffmpeg buffers the whole second branch
in RAM (~2.9 GiB RSS here) and Python pays to push 2 GB through a pipe.
Spooling frames to a file on tmpfs lets ffmpeg read them itself in a
palettegen pass (0.79 s) and a paletteuse pass (1.31 s) with no frame
buffering. An x264 intermediate is both slower and worse: yuv420p chroma
subsampling plus quantization noise around 1 px text strokes triples the
GIF size (2.41 MiB vs 0.80 MiB) and softens the very edges the demo cares
about, so it is kept only as an optional mode for previews/compatibility.

Palette caching: pass ``palette_path=`` (and ``reuse_palette=True``) to
keep the palette PNG between builds. A cache hit skips the palettegen
pass (~0.8 s on the clip above); paletteuse still runs. Only reuse a
cached palette when the frame content/colors are materially unchanged.

Concurrency: each GifEncoder instance owns its temp dir, so two encodes
(one per demo) can run in parallel threads/processes safely; ffmpeg
releases the GIL, so threads are enough.
"""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path

DEFAULT_WIDTH = 1280
DEFAULT_HEIGHT = 720
DEFAULT_FPS = 15
DEFAULT_COLORS = 128
DEFAULT_DITHER = "bayer:bayer_scale=3:diff_mode=rectangle"
DEFAULT_STATS_MODE = "diff"

MODE_SPOOL = "spool"
MODE_STREAM = "stream"
MODE_X264 = "x264"
MODES = (MODE_SPOOL, MODE_STREAM, MODE_X264)


@dataclass
class GifOptions:
    """Encoding options shared by every entry point."""

    width: int = DEFAULT_WIDTH  # incoming frame size
    height: int = DEFAULT_HEIGHT
    fps: int = DEFAULT_FPS
    out_width: int | None = None  # None means "same as width"
    out_height: int | None = None  # None means "same as height"
    colors: int = DEFAULT_COLORS
    dither: str = DEFAULT_DITHER
    stats_mode: str = DEFAULT_STATS_MODE
    mode: str = MODE_SPOOL
    palette_path: Path | None = None  # explicit palette PNG (cache)
    reuse_palette: bool = False  # skip palettegen when palette_path exists
    keep_raw: bool = False  # keep the spooled .rgb next to the GIF
    keep_mp4: bool = False  # x264 mode: keep the intermediate .mp4
    x264_preset: str = "veryfast"
    x264_crf: int = 18
    work_dir: Path | None = None  # spool dir parent (prefer tmpfs)

    @property
    def frame_bytes(self) -> int:
        return self.width * self.height * 3

    @property
    def target_width(self) -> int:
        return self.out_width if self.out_width is not None else self.width

    @property
    def target_height(self) -> int:
        return self.out_height if self.out_height is not None else self.height

    def needs_scale(self) -> bool:
        return (self.target_width, self.target_height) != (self.width, self.height)

    def scale_prefix(self) -> str:
        if not self.needs_scale():
            return ""
        return f"scale={self.target_width}:{self.target_height}:flags=lanczos,"


@dataclass
class EncodeStats:
    gif_path: Path
    size_bytes: int
    frames: int
    seconds_total: float
    seconds_palette: float = 0.0
    seconds_paletteuse: float = 0.0
    seconds_x264: float = 0.0
    mode: str = MODE_SPOOL
    colors: int = DEFAULT_COLORS
    width: int = DEFAULT_WIDTH
    height: int = DEFAULT_HEIGHT
    palette_path: Path | None = None
    mp4_path: Path | None = None
    raw_path: Path | None = None

    @property
    def mib(self) -> float:
        return self.size_bytes / 1024 / 1024


def palette_cache_name(options: GifOptions) -> str:
    """Deterministic palette filename for a given encoding shape."""
    return (
        f"palette_{options.target_width}x{options.target_height}"
        f"_{options.colors}_{options.stats_mode}.png"
    )


def _run(cmd: list[str]) -> float:
    started = time.perf_counter()
    proc = subprocess.run(
        cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, check=False
    )
    if proc.returncode != 0:
        tail = proc.stderr.decode("utf-8", "replace")[-2000:]
        raise RuntimeError(f"command failed ({proc.returncode}): {' '.join(cmd[:6])} ...\n{tail}")
    return time.perf_counter() - started


def _palette_filter(options: GifOptions) -> str:
    return (
        f"{options.scale_prefix()}palettegen=max_colors={options.colors}"
        f":stats_mode={options.stats_mode}:reserve_transparent=0"
    )


def _paletteuse_filter(options: GifOptions, scaled: bool = True) -> str:
    prefix = options.scale_prefix() if scaled else ""
    if prefix:
        return f"[0:v]{prefix.rstrip(',')}[scaled];[scaled][1:v]paletteuse=dither={options.dither}"
    return f"[0:v][1:v]paletteuse=dither={options.dither}"


def _single_pass_filter(options: GifOptions) -> str:
    scale = options.scale_prefix().rstrip(",")
    head = f"[0:v]{scale},split[s0][s1]" if scale else "[0:v]split[s0][s1]"
    return (
        f"{head};[s0]palettegen=max_colors={options.colors}"
        f":stats_mode={options.stats_mode}:reserve_transparent=0[p];"
        f"[s1][p]paletteuse=dither={options.dither}"
    )


def _raw_input_args(options: GifOptions, source: str) -> list[str]:
    return [
        "-f", "rawvideo", "-pix_fmt", "rgb24",
        "-s", f"{options.width}x{options.height}",
        "-r", str(options.fps), "-i", source,
    ]


def _make_palette_from_raw(raw: Path, palette: Path, options: GifOptions) -> float:
    palette.parent.mkdir(parents=True, exist_ok=True)
    return _run(
        ["ffmpeg", "-y", "-v", "error", *_raw_input_args(options, str(raw)),
         "-vf", _palette_filter(options), str(palette)]
    )


def _make_palette_from_mp4(mp4: Path, palette: Path, options: GifOptions) -> float:
    palette.parent.mkdir(parents=True, exist_ok=True)
    return _run(
        ["ffmpeg", "-y", "-v", "error", "-i", str(mp4),
         "-vf", _palette_filter(options), str(palette)]
    )


def _gif_from_raw(raw: Path, palette: Path, out: Path, options: GifOptions) -> float:
    return _run(
        ["ffmpeg", "-y", "-v", "error", *_raw_input_args(options, str(raw)),
         "-i", str(palette), "-filter_complex", _paletteuse_filter(options),
         "-loop", "0", str(out)]
    )


def _gif_from_mp4(mp4: Path, palette: Path, out: Path, options: GifOptions) -> float:
    return _run(
        ["ffmpeg", "-y", "-v", "error", "-i", str(mp4), "-i", str(palette),
         "-filter_complex", _paletteuse_filter(options), "-loop", "0", str(out)]
    )


def _x264_from_raw(raw: Path, mp4: Path, options: GifOptions) -> float:
    return _run(
        ["ffmpeg", "-y", "-v", "error", *_raw_input_args(options, str(raw)),
         "-c:v", "libx264", "-preset", options.x264_preset, "-crf", str(options.x264_crf),
         "-pix_fmt", "yuv420p", "-movflags", "+faststart", "-an", str(mp4)]
    )


def _finish_gif_from_raw(
    raw: Path, out: Path, options: GifOptions, frames: int, started: float
) -> EncodeStats:
    tmp_out = out.with_name(out.name + ".tmp.gif")
    palette = options.palette_path
    own_palette = palette is None
    if own_palette:
        palette = raw.parent / "palette.png"
    seconds_palette = 0.0
    if not (options.reuse_palette and palette is not None and palette.exists()):
        seconds_palette = _make_palette_from_raw(raw, palette, options)
    seconds_use = _gif_from_raw(raw, palette, tmp_out, options)
    tmp_out.replace(out)
    return EncodeStats(
        gif_path=out, size_bytes=out.stat().st_size, frames=frames,
        seconds_total=time.perf_counter() - started,
        seconds_palette=seconds_palette, seconds_paletteuse=seconds_use,
        mode=options.mode, colors=options.colors,
        width=options.target_width, height=options.target_height,
        palette_path=palette if not own_palette else None,
    )


def _finish_gif_from_mp4(
    mp4: Path, out: Path, options: GifOptions, frames: int, started: float,
    seconds_x264: float = 0.0, raw_path: Path | None = None,
) -> EncodeStats:
    tmp_out = out.with_name(out.name + ".tmp.gif")
    palette = options.palette_path
    own_palette = palette is None
    if own_palette:
        palette = mp4.parent / "palette.png"
    seconds_palette = 0.0
    if not (options.reuse_palette and palette is not None and palette.exists()):
        seconds_palette = _make_palette_from_mp4(mp4, palette, options)
    seconds_use = _gif_from_mp4(mp4, palette, tmp_out, options)
    tmp_out.replace(out)
    return EncodeStats(
        gif_path=out, size_bytes=out.stat().st_size, frames=frames,
        seconds_total=time.perf_counter() - started,
        seconds_palette=seconds_palette, seconds_paletteuse=seconds_use,
        seconds_x264=seconds_x264, mode=options.mode, colors=options.colors,
        width=options.target_width, height=options.target_height,
        palette_path=palette if not own_palette else None,
        mp4_path=mp4 if options.keep_mp4 else None, raw_path=raw_path,
    )


def encode_raw_file(
    raw_path: str | Path, gif_path: str | Path, options: GifOptions | None = None
) -> EncodeStats:
    """Encode an existing rgb24 raw file. Two-pass unless mode says otherwise."""
    options = options or GifOptions()
    raw = Path(raw_path)
    out = Path(gif_path)
    out.parent.mkdir(parents=True, exist_ok=True)
    size = raw.stat().st_size
    if size % options.frame_bytes:
        raise ValueError(
            f"{raw} size {size} is not a multiple of frame size "
            f"{options.width}x{options.height}x3={options.frame_bytes}"
        )
    frames = size // options.frame_bytes
    started = time.perf_counter()
    if options.mode == MODE_STREAM:
        tmp_out = out.with_name(out.name + ".tmp.gif")
        proc = subprocess.Popen(
            ["ffmpeg", "-y", "-v", "error", *_raw_input_args(options, "-"),
             "-filter_complex", _single_pass_filter(options), "-loop", "0", str(tmp_out)],
            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
            bufsize=8 * 1024 * 1024,
        )
        try:
            with raw.open("rb", buffering=8 * 1024 * 1024) as fh:
                shutil.copyfileobj(fh, proc.stdin, length=8 * 1024 * 1024)
            proc.stdin.close()
        except BrokenPipeError:
            pass
        err = proc.stderr.read() if proc.stderr else b""
        proc.wait()
        if proc.returncode != 0:
            raise RuntimeError(f"ffmpeg stream encode failed:\n{err.decode('utf-8', 'replace')[-2000:]}")
        tmp_out.replace(out)
        return EncodeStats(
            gif_path=out, size_bytes=out.stat().st_size, frames=frames,
            seconds_total=time.perf_counter() - started, mode=options.mode,
            colors=options.colors, width=options.target_width,
            height=options.target_height,
        )
    if options.mode == MODE_X264:
        mp4 = raw.parent / (raw.stem + ".mp4")
        seconds_x264 = _x264_from_raw(raw, mp4, options)
        stats = _finish_gif_from_mp4(mp4, out, options, frames, started, seconds_x264)
        if not options.keep_mp4:
            mp4.unlink(missing_ok=True)
        return stats
    return _finish_gif_from_raw(raw, out, options, frames, started)


def encode_mp4_file(
    mp4_path: str | Path, gif_path: str | Path, options: GifOptions | None = None
) -> EncodeStats:
    """Encode an existing mp4 (e.g. a composited intermediate) to GIF."""
    options = options or GifOptions()
    mp4 = Path(mp4_path)
    out = Path(gif_path)
    out.parent.mkdir(parents=True, exist_ok=True)
    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
         "stream=width,height,nb_frames", "-of", "default=noprint_wrappers=1", str(mp4)],
        capture_output=True, text=True, check=True,
    )
    info = dict(
        line.split("=", 1) for line in probe.stdout.strip().splitlines() if "=" in line
    )
    frames = int(info["nb_frames"]) if info.get("nb_frames", "").isdigit() else 0
    if info.get("width", "").isdigit() and info.get("height", "").isdigit():
        # Trust the container over caller guesses when it disagrees.
        options.width, options.height = int(info["width"]), int(info["height"])
        options.out_width = options.out_width or options.width
        options.out_height = options.out_height or options.height
    return _finish_gif_from_mp4(mp4, out, options, frames, time.perf_counter())


def _frame_bytes(frame) -> bytes:
    if isinstance(frame, (bytes, bytearray, memoryview)):
        return bytes(frame)
    tobytes = getattr(frame, "tobytes", None)
    if callable(tobytes):
        return tobytes()
    return bytes(frame)


class GifEncoder:
    """Streaming collector: spool finished frames, encode on finish().

    In spool/x264 modes frames land in a temp raw file as they arrive and
    ffmpeg encodes from that file at finish. In stream mode a single-pass
    ffmpeg reads frames live from a pipe (simpler, slower, hungrier).
    """

    def __init__(self, out_path: str | Path, options: GifOptions | None = None):
        self.out = Path(out_path)
        self.options = options or GifOptions()
        if self.options.mode not in MODES:
            raise ValueError(f"unknown mode {self.options.mode!r}; expected one of {MODES}")
        self.frames = 0
        self.stats: EncodeStats | None = None
        self._started = time.perf_counter()
        self._finished = False
        self._tmpdir: Path | None = None
        self._raw_path: Path | None = None
        self._raw_fh = None
        self._proc: subprocess.Popen | None = None
        self._tmp_out: Path | None = None

    def __enter__(self) -> "GifEncoder":
        self.out.parent.mkdir(parents=True, exist_ok=True)
        if self.options.mode == MODE_STREAM:
            self._tmp_out = self.out.with_name(self.out.name + ".tmp.gif")
            self._proc = subprocess.Popen(
                ["ffmpeg", "-y", "-v", "error", *_raw_input_args(self.options, "-"),
                 "-filter_complex", _single_pass_filter(self.options),
                 "-loop", "0", str(self._tmp_out)],
                stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE, bufsize=8 * 1024 * 1024,
            )
        else:
            self._tmpdir = Path(
                tempfile.mkdtemp(prefix="gif_encode_", dir=str(self.options.work_dir) if self.options.work_dir else None)
            )
            self._raw_path = self._tmpdir / "frames.rgb"
            self._raw_fh = self._raw_path.open("wb", buffering=8 * 1024 * 1024)
        return self

    def __exit__(self, exc_type, exc, tb) -> bool:
        if exc_type is None:
            if not self._finished:
                self.finish()
        else:
            self.abort()
        return False

    def write_frame(self, frame) -> None:
        if self._finished:
            raise RuntimeError("write_frame() after finish()")
        data = _frame_bytes(frame)
        expected = self.options.frame_bytes
        if len(data) != expected:
            raise ValueError(
                f"frame has {len(data)} bytes, expected {expected} "
                f"({self.options.width}x{self.options.height} rgb24)"
            )
        if self._proc is not None:
            assert self._proc.stdin is not None
            try:
                self._proc.stdin.write(data)
            except BrokenPipeError as exc:
                raise RuntimeError("ffmpeg encoder closed its stdin early") from exc
        else:
            if self._raw_fh is None:
                raise RuntimeError("call __enter__ or use GifEncoder as a context manager")
            self._raw_fh.write(data)
        self.frames += 1

    def write_frames(self, frames) -> None:
        for frame in frames:
            self.write_frame(frame)

    def finish(self) -> EncodeStats:
        if self._finished:
            assert self.stats is not None
            return self.stats
        if self.frames == 0:
            raise ValueError("no frames written")
        raw_path: Path | None = None
        try:
            if self._proc is not None:
                assert self._proc.stdin is not None
                self._proc.stdin.close()
                err = self._proc.stderr.read() if self._proc.stderr else b""
                self._proc.wait()
                if self._proc.returncode != 0:
                    raise RuntimeError(
                        f"ffmpeg stream encode failed:\n{err.decode('utf-8', 'replace')[-2000:]}"
                    )
                assert self._tmp_out is not None
                self._tmp_out.replace(self.out)
                self.stats = EncodeStats(
                    gif_path=self.out, size_bytes=self.out.stat().st_size,
                    frames=self.frames, seconds_total=time.perf_counter() - self._started,
                    mode=self.options.mode, colors=self.options.colors,
                    width=self.options.target_width, height=self.options.target_height,
                )
            else:
                assert self._raw_fh is not None and self._raw_path is not None
                self._raw_fh.close()
                self._raw_fh = None
                if self.options.mode == MODE_X264:
                    mp4 = self._raw_path.parent / "composed.mp4"
                    seconds_x264 = _x264_from_raw(self._raw_path, mp4, self.options)
                    self.stats = _finish_gif_from_mp4(
                        mp4, self.out, self.options, self.frames, self._started, seconds_x264
                    )
                    if self.options.keep_mp4:
                        kept = self.out.with_name(self.out.stem + ".mp4")
                        shutil.copyfile(mp4, kept)
                        self.stats.mp4_path = kept
                else:
                    self.stats = _finish_gif_from_raw(
                        self._raw_path, self.out, self.options, self.frames, self._started
                    )
                if self.options.keep_raw:
                    raw_path = self.out.with_name(self.out.stem + ".rgb")
                    shutil.copyfile(self._raw_path, raw_path)
                    self.stats.raw_path = raw_path
            self._finished = True
            return self.stats
        finally:
            self._cleanup()

    def abort(self) -> None:
        if self._proc is not None and self._proc.poll() is None:
            self._proc.terminate()
            try:
                self._proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self._proc.kill()
                self._proc.wait()
        if self._tmp_out is not None:
            self._tmp_out.unlink(missing_ok=True)
        self._cleanup()
        self._finished = True

    def _cleanup(self) -> None:
        if self._raw_fh is not None:
            try:
                self._raw_fh.close()
            except Exception:
                pass
            self._raw_fh = None
        if self._tmpdir is not None:
            shutil.rmtree(self._tmpdir, ignore_errors=True)
            self._tmpdir = None


def encode_frames(
    frames, gif_path: str | Path, options: GifOptions | None = None
) -> EncodeStats:
    """One-shot helper: consume an iterable of rgb24 frames into a GIF."""
    with GifEncoder(gif_path, options) as enc:
        enc.write_frames(frames)
    assert enc.stats is not None
    return enc.stats


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Encode raw rgb24 frames (or stdin with '-') to a GIF.")
    parser.add_argument("raw", help="rawvideo rgb24 file, or '-' for stdin")
    parser.add_argument("-o", "--out", required=True, help="output GIF path")
    parser.add_argument("--width", type=int, default=DEFAULT_WIDTH)
    parser.add_argument("--height", type=int, default=DEFAULT_HEIGHT)
    parser.add_argument("--fps", type=int, default=DEFAULT_FPS)
    parser.add_argument("--out-width", type=int, default=None, help="scale output to this width (default: --width)")
    parser.add_argument("--out-height", type=int, default=None, help="scale output to this height (default: --height)")
    parser.add_argument("--colors", type=int, default=DEFAULT_COLORS)
    parser.add_argument("--dither", default=DEFAULT_DITHER)
    parser.add_argument("--stats-mode", default=DEFAULT_STATS_MODE)
    parser.add_argument("--mode", choices=MODES, default=MODE_SPOOL)
    parser.add_argument("--palette", default=None, help="palette PNG cache path")
    parser.add_argument("--reuse-palette", action="store_true", help="reuse --palette when it exists")
    parser.add_argument("--keep-raw", action="store_true")
    parser.add_argument("--keep-mp4", action="store_true")
    parser.add_argument("--work-dir", default=None, help="spool directory parent (prefer tmpfs, e.g. /tmp/opencode)")
    args = parser.parse_args(argv)

    options = GifOptions(
        width=args.width, height=args.height, fps=args.fps,
        out_width=args.out_width, out_height=args.out_height,
        colors=args.colors, dither=args.dither, stats_mode=args.stats_mode,
        mode=args.mode,
        palette_path=Path(args.palette) if args.palette else None,
        reuse_palette=args.reuse_palette, keep_raw=args.keep_raw,
        keep_mp4=args.keep_mp4,
        work_dir=Path(args.work_dir) if args.work_dir else None,
    )

    if args.raw == "-":
        def stdin_frames():
            buf = sys.stdin.buffer
            while True:
                chunk = buf.read(options.frame_bytes)
                if not chunk:
                    return
                if len(chunk) != options.frame_bytes:
                    raise ValueError(f"short frame from stdin: {len(chunk)} bytes")
                yield chunk

        stats = encode_frames(stdin_frames(), args.out, options)
    else:
        stats = encode_raw_file(args.raw, args.out, options)

    print(f"mode={stats.mode} frames={stats.frames} colors={stats.colors} "
          f"{stats.width}x{stats.height} size={stats.mib:.2f} MiB "
          f"total={stats.seconds_total:.2f}s palette={stats.seconds_palette:.2f}s "
          f"paletteuse={stats.seconds_paletteuse:.2f}s x264={stats.seconds_x264:.2f}s")
    print(f"wrote {stats.gif_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
