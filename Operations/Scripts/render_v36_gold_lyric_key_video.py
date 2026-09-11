#!/usr/bin/env python3
"""Render a 4K black-background, gold-text V36 lyric key track.

The output is a silent editorial overlay for Final Cut Pro. Shadow Chorus text
is collapsed to one lower-left line and Light Chorus text to one lower-right
line. Both slots are sampled from the canonical V36 score clock on the same
video frame. This is a review/editorial artifact, never a runtime cue source.
"""

from __future__ import annotations

import argparse
import ast
import hashlib
import json
import math
import re
import shutil
import subprocess
import tempfile
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

from render_v36_light_chorus_review_video import (
    DEFAULT_ACTIVITY_PATH,
    load_review_timeline,
    probe_video,
)


REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_SOURCE_VIDEO = (
    REPO_ROOT
    / "Visual-Production/Demos/V36-Minimum-Viable-Draft-2026-09-01/"
    "FlashlightsInTheDark_v36_MinimumViableLightShowDraft_2026-09-01.mp4"
)
DEFAULT_TEXT_TIMELINE = (
    REPO_ROOT.parent
    / "Communiti/components/ToolsForArtists/FlashlightsTextTimelinePage.jsx"
)
DEFAULT_SCORE_ORIGIN = Fraction(20313, 2125)
DEFAULT_DURATION = Fraction(2201, 5)  # 440.2 seconds; accepted full video.
PUBLIC_TIMELINE_SCALE = Fraction("1.052039381153306")
GRID_DIVERGENCE_QUARTER = Fraction(423)
POST_DIVERGENCE_CORRECTION = Fraction(5, 6)
GOLD = (212, 175, 55)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def fraction_text(value: Fraction) -> str:
    if value.denominator == 1:
        return str(value.numerator)
    return f"{value.numerator}/{value.denominator}"


def font(size: int) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    candidates = (
        Path("/System/Library/Fonts/NewYork.ttf"),
        Path("/System/Library/Fonts/Supplemental/Times New Roman.ttf"),
        Path("/System/Library/Fonts/Helvetica.ttc"),
        Path("/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf"),
    )
    for candidate in candidates:
        if not candidate.exists():
            continue
        try:
            return ImageFont.truetype(str(candidate), size=size)
        except OSError:
            continue
    return ImageFont.load_default()


@dataclass(frozen=True)
class FullLineCue:
    module: str
    section: str
    normalized_seconds: Fraction
    audio_seconds: Fraction
    section_end_audio_seconds: Fraction
    measure: str
    text: str


class PairedLyricResolver:
    def __init__(self, timeline: object, text_timeline_path: Path) -> None:
        self.timeline = timeline
        self.text_timeline_path = text_timeline_path.resolve()
        self.text_timeline_sha256 = sha256(self.text_timeline_path)
        self.cues = self._load_full_line_cues()
        self.by_module = {
            module: tuple(cue for cue in self.cues if cue.module == module)
            for module in ("shadow", "light")
        }

    def _audio_time(self, normalized_seconds: Fraction) -> Fraction:
        relative = normalized_seconds / PUBLIC_TIMELINE_SCALE
        divergence = (
            self.timeline.score_clock.seconds_from_score_origin(
                GRID_DIVERGENCE_QUARTER
            )
            * PUBLIC_TIMELINE_SCALE
        )
        correction = (
            POST_DIVERGENCE_CORRECTION
            if normalized_seconds >= divergence
            else Fraction(0)
        )
        return self.timeline.score_origin_seconds + relative - correction

    def _load_full_line_cues(self) -> tuple[FullLineCue, ...]:
        source = self.text_timeline_path.read_text(encoding="utf-8")
        start_marker = "export const timelineSections = ["
        start = source.find(start_marker)
        end = source.find("\n];", start)
        if start < 0 or end < 0:
            raise ValueError("Could not isolate the published score-text timeline")
        section_source = source[start:end]
        cue_pattern = re.compile(
            r"cue\(\s*([0-9.]+)\s*,\s*('(?:\\.|[^'])*'|\"(?:\\.|[^\"])*\")"
            r"\s*,\s*('(?:\\.|[^'])*'|\"(?:\\.|[^\"])*\")\s*\)"
        )
        section = ""
        module = ""
        section_end: Fraction | None = None
        pending: list[tuple[str, str, Fraction, str, str]] = []
        sections: dict[str, Fraction] = {}
        for line in section_source.splitlines():
            section_match = re.search(r"^\s*id:\s*'([^']+)'", line)
            if section_match:
                section = section_match.group(1)
                module = ""
                section_end = None
                continue
            end_match = re.search(r"^\s*end:\s*([0-9.]+)", line)
            if end_match and section:
                section_end = Fraction(end_match.group(1))
                sections[section] = section_end
                continue
            module_match = re.search(r"^\s*(shadow|light):\s*\{", line)
            if module_match:
                module = module_match.group(1)
                continue
            cue_match = cue_pattern.search(line)
            if cue_match and section and module:
                normalized = Fraction(cue_match.group(1))
                measure = ast.literal_eval(cue_match.group(2))
                text = ast.literal_eval(cue_match.group(3))
                pending.append((module, section, normalized, measure, text))
        if len(pending) != 88:
            raise ValueError(f"Expected 88 published score-text cues, found {len(pending)}")
        cues = tuple(
            FullLineCue(
                module=module,
                section=section,
                normalized_seconds=normalized,
                audio_seconds=self._audio_time(normalized),
                section_end_audio_seconds=self._audio_time(sections[section]),
                measure=measure,
                text=text,
            )
            for module, section, normalized, measure, text in pending
        )
        if any(cue.audio_seconds >= cue.section_end_audio_seconds for cue in cues):
            raise ValueError("A full-line cue falls outside its source section")
        return cues

    @staticmethod
    def _active(cues: tuple[FullLineCue, ...], elapsed: Fraction) -> str:
        active = [
            cue
            for cue in cues
            if cue.audio_seconds <= elapsed < cue.section_end_audio_seconds
        ]
        if not active:
            return ""
        return max(active, key=lambda cue: cue.audio_seconds).text

    def pair_at(self, elapsed: Fraction) -> tuple[str, str]:
        return (
            self._active(self.by_module["shadow"], elapsed),
            self._active(self.by_module["light"], elapsed),
        )


def fit_font(draw: ImageDraw.ImageDraw, text: str, max_width: int, maximum: int, minimum: int):
    for size in range(maximum, minimum - 1, -2):
        candidate = font(size)
        box = draw.textbbox((0, 0), text, font=candidate)
        if box[2] - box[0] <= max_width:
            return candidate
    return font(minimum)


def draw_state(
    pair: tuple[str, str], width: int, height: int, output: Path
) -> None:
    image = Image.new("RGB", (width, height), (0, 0, 0))
    draw = ImageDraw.Draw(image)
    scale = min(width / 3840.0, height / 2160.0)
    margin_x = round(width * 0.05)
    baseline_y = round(height * 0.90)
    gutter = round(width * 0.035)
    half_width = width // 2 - margin_x - gutter
    maximum = max(24, round(88 * scale))
    minimum = max(16, round(40 * scale))
    shadow, light = pair
    if shadow:
        shadow_font = fit_font(draw, shadow, half_width, maximum, minimum)
        draw.text(
            (margin_x, baseline_y),
            shadow,
            font=shadow_font,
            fill=GOLD,
            anchor="ls",
        )
    if light:
        light_font = fit_font(draw, light, half_width, maximum, minimum)
        draw.text(
            (width - margin_x, baseline_y),
            light,
            font=light_font,
            fill=GOLD,
            anchor="rs",
        )
    image.save(output, "PNG", optimize=True)


def frame_runs(
    resolver: PairedLyricResolver, fps: int
) -> list[tuple[int, int, tuple[str, str]]]:
    frame_count = math.ceil(float(resolver.timeline.output_duration_seconds) * fps)
    runs: list[tuple[int, int, tuple[str, str]]] = []
    run_start = 0
    previous = resolver.pair_at(Fraction(0))
    for frame_index in range(1, frame_count):
        value = resolver.pair_at(Fraction(frame_index, fps))
        if value == previous:
            continue
        runs.append((run_start, frame_index, previous))
        run_start = frame_index
        previous = value
    runs.append((run_start, frame_count, previous))
    return runs


def render_video(
    resolver: PairedLyricResolver,
    output: Path,
    *,
    width: int,
    height: int,
    fps: int,
    crf: int,
    preset: str,
) -> dict[str, object]:
    if output.exists():
        raise FileExistsError(f"Refusing to overwrite existing video: {output}")
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        raise RuntimeError("ffmpeg is required")
    output.parent.mkdir(parents=True, exist_ok=True)
    runs = frame_runs(resolver, fps)
    with tempfile.TemporaryDirectory(prefix="v36-gold-lyric-key-") as temp_name:
        temp_dir = Path(temp_name)
        for index, (start, end, pair) in enumerate(runs):
            frame_path = temp_dir / f"state-{index:04d}.png"
            draw_state(pair, width, height, frame_path)
            for frame_index in range(start, end):
                (temp_dir / f"frame-{frame_index:06d}.png").symlink_to(
                    frame_path.name
                )
        frame_count = runs[-1][1]
        command = [
            ffmpeg,
            "-v",
            "error",
            "-framerate",
            str(fps),
            "-start_number",
            "0",
            "-i",
            str(temp_dir / "frame-%06d.png"),
            "-an",
            "-frames:v",
            str(frame_count),
            "-c:v",
            "libx264",
            "-preset",
            preset,
            "-crf",
            str(crf),
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            "-color_primaries",
            "bt709",
            "-color_trc",
            "bt709",
            "-colorspace",
            "bt709",
            str(output),
        ]
        subprocess.run(command, check=True)
    return {
        "path": str(output.resolve()),
        "sha256": sha256(output),
        "frameCount": frame_count,
        "pairedStateCount": len(runs),
        "probe": probe_video(output),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--activity", type=Path, default=DEFAULT_ACTIVITY_PATH)
    parser.add_argument("--source-video", type=Path, default=DEFAULT_SOURCE_VIDEO)
    parser.add_argument("--text-timeline", type=Path, default=DEFAULT_TEXT_TIMELINE)
    parser.add_argument("--score-origin-seconds", type=Fraction, default=DEFAULT_SCORE_ORIGIN)
    parser.add_argument("--duration-seconds", type=Fraction, default=DEFAULT_DURATION)
    parser.add_argument("--width", type=int, default=3840)
    parser.add_argument("--height", type=int, default=2160)
    parser.add_argument("--fps", type=int, default=30)
    parser.add_argument("--crf", type=int, default=10)
    parser.add_argument("--preset", default="slow")
    parser.add_argument("--preview-output", type=Path)
    parser.add_argument("--preview-seconds", type=Fraction, default=Fraction(299))
    parser.add_argument("--output", type=Path)
    parser.add_argument("--manifest-output", type=Path)
    args = parser.parse_args()

    if args.width % 2 or args.height % 2 or args.width < 320 or args.height < 180:
        raise ValueError("Dimensions must be even and at least 320x180")
    if args.fps <= 0 or args.fps > 120:
        raise ValueError("FPS must be between 1 and 120")
    if not args.source_video.exists():
        raise FileNotFoundError(args.source_video)
    if not args.text_timeline.exists():
        raise FileNotFoundError(args.text_timeline)
    source_probe = probe_video(args.source_video)
    source_duration = Fraction(str(source_probe["format"]["duration"]))
    if abs(source_duration - args.duration_seconds) > Fraction(1, args.fps):
        raise ValueError(
            f"Source video duration {source_duration} disagrees with requested duration {args.duration_seconds}"
        )

    timeline = load_review_timeline(
        args.activity,
        score_origin_seconds=args.score_origin_seconds,
        output_duration_seconds=args.duration_seconds,
    )
    resolver = PairedLyricResolver(timeline, args.text_timeline)
    result: dict[str, object] = {
        "schemaVersion": "v36-gold-lyric-key-video-1",
        "artifactType": "silent-editorial-lyric-key-track",
        "runtimeEligible": False,
        "background": "solid black RGB 0,0,0",
        "textColor": {"name": "gold", "rgb": list(GOLD)},
        "layout": {
            "shadow": "single line, lower left",
            "light": "single line, lower right",
            "pairSampling": "both chorus slots sampled on every frame",
        },
        "text": {
            "version": "spring-2026 current-score baseline",
            "cueCount": len(resolver.cues),
            "source": str(resolver.text_timeline_path),
            "sourceSha256": resolver.text_timeline_sha256,
            "policy": "whole published cue line held until the next cue or section boundary",
        },
        "timing": {
            "scoreOriginSeconds": fraction_text(args.score_origin_seconds),
            "durationSeconds": fraction_text(args.duration_seconds),
            "fps": args.fps,
            "sourceVideo": str(args.source_video.resolve()),
            "sourceVideoSha256": sha256(args.source_video),
        },
        "sources": {
            "score": str(timeline.score_path.resolve()),
            "scoreSha256": timeline.score_sha256,
            "activity": str(timeline.activity_path.resolve()),
            "activitySha256": timeline.activity_sha256,
        },
    }
    if args.preview_output:
        if args.preview_output.exists():
            raise FileExistsError(f"Refusing to overwrite preview: {args.preview_output}")
        args.preview_output.parent.mkdir(parents=True, exist_ok=True)
        pair = resolver.pair_at(args.preview_seconds)
        draw_state(pair, args.width, args.height, args.preview_output)
        result["preview"] = {
            "path": str(args.preview_output.resolve()),
            "seconds": fraction_text(args.preview_seconds),
            "pair": {"shadow": pair[0], "light": pair[1]},
            "sha256": sha256(args.preview_output),
        }
    if args.output:
        result["video"] = render_video(
            resolver,
            args.output,
            width=args.width,
            height=args.height,
            fps=args.fps,
            crf=args.crf,
            preset=args.preset,
        )
    if not args.preview_output and not args.output:
        raise ValueError("Supply --preview-output and/or --output")
    if args.manifest_output:
        if args.manifest_output.exists():
            raise FileExistsError(f"Refusing to overwrite manifest: {args.manifest_output}")
        args.manifest_output.parent.mkdir(parents=True, exist_ok=True)
        args.manifest_output.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
