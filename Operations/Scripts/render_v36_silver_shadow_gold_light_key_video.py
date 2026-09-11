#!/usr/bin/env python3
"""Render the V36 paired lyric key with silver Shadow and gold Light text.

This is a silent, frame-accurate editorial overlay for Final Cut Pro. Shadow
Chorus is a single lower-left line; Light Chorus is a single lower-right line.
Both slots use the same timing and are sampled together on every video frame.
"""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import tempfile
from dataclasses import replace
from fractions import Fraction
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

import render_v36_gold_lyric_key_video as base


FONT_PATH = Path("/Library/Fonts/SourceSansPro-Semibold.otf")
SHADOW_SILVER = (192, 192, 192)
LIGHT_GOLD = (212, 175, 55)
DEFAULT_CURRENT_TEXT_CUES = (
    base.REPO_ROOT
    / "Visual-Production/Source-Text/"
    "FlashlightsInTheDark_TwinPoem_CurrentText_2026-09-04.json"
)


class CurrentTextResolver(base.PairedLyricResolver):
    def __init__(
        self,
        timeline: object,
        base_timing_path: Path,
        current_text_cues_path: Path,
    ) -> None:
        super().__init__(timeline, base_timing_path)
        self.current_text_cues_path = current_text_cues_path.resolve()
        self.current_text_cues_sha256 = base.sha256(self.current_text_cues_path)
        revision = json.loads(self.current_text_cues_path.read_text(encoding="utf-8"))
        if revision.get("schemaVersion") != "v36-current-twin-poem-text-cues-1":
            raise ValueError("Unsupported current-text cue schema")
        texts = revision.get("texts")
        if not isinstance(texts, list) or not all(isinstance(text, str) for text in texts):
            raise ValueError("Current-text cues must be a list of strings")
        if revision.get("cueCount") != len(texts) or len(texts) != len(self.cues):
            raise ValueError(
                f"Current-text cue count {len(texts)} does not match timing cue count {len(self.cues)}"
            )
        if revision.get("baseTimingSourceSha256") != self.text_timeline_sha256:
            raise ValueError("Current-text cue map targets a different timing source")
        screenshot_path = Path(revision["sourceScreenshot"])
        if not screenshot_path.exists():
            raise FileNotFoundError(screenshot_path)
        if base.sha256(screenshot_path) != revision.get("sourceScreenshotSha256"):
            raise ValueError("Current-text source screenshot hash has changed")
        self.revision = revision
        self.cues = tuple(
            replace(cue, text=text) for cue, text in zip(self.cues, texts, strict=True)
        )
        self.by_module = {
            module: tuple(cue for cue in self.cues if cue.module == module)
            for module in ("shadow", "light")
        }


def font(size: int) -> ImageFont.FreeTypeFont:
    if not FONT_PATH.exists():
        raise FileNotFoundError(f"Required font is not installed: {FONT_PATH}")
    return ImageFont.truetype(str(FONT_PATH), size=size)


def fit_font(
    draw: ImageDraw.ImageDraw,
    text: str,
    max_width: int,
    maximum: int,
    minimum: int,
) -> ImageFont.FreeTypeFont:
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
    maximum = max(24, round(104 * scale))
    minimum = max(16, round(44 * scale))
    shadow, light = pair
    if shadow:
        shadow_font = fit_font(draw, shadow, half_width, maximum, minimum)
        draw.text(
            (margin_x, baseline_y),
            shadow,
            font=shadow_font,
            fill=SHADOW_SILVER,
            anchor="ls",
        )
    if light:
        light_font = fit_font(draw, light, half_width, maximum, minimum)
        draw.text(
            (width - margin_x, baseline_y),
            light,
            font=light_font,
            fill=LIGHT_GOLD,
            anchor="rs",
        )
    image.save(output, "PNG", optimize=True)


def render_video(
    resolver: base.PairedLyricResolver,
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
    runs = base.frame_runs(resolver, fps)
    with tempfile.TemporaryDirectory(prefix="v36-silver-gold-lyric-key-") as temp_name:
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
        "sha256": base.sha256(output),
        "frameCount": frame_count,
        "pairedStateCount": len(runs),
        "probe": base.probe_video(output),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--activity", type=Path, default=base.DEFAULT_ACTIVITY_PATH)
    parser.add_argument("--source-video", type=Path, default=base.DEFAULT_SOURCE_VIDEO)
    parser.add_argument("--text-timeline", type=Path, default=base.DEFAULT_TEXT_TIMELINE)
    parser.add_argument(
        "--current-text-cues", type=Path, default=DEFAULT_CURRENT_TEXT_CUES
    )
    parser.add_argument("--score-origin-seconds", type=Fraction, default=base.DEFAULT_SCORE_ORIGIN)
    parser.add_argument("--duration-seconds", type=Fraction, default=base.DEFAULT_DURATION)
    parser.add_argument("--width", type=int, default=3840)
    parser.add_argument("--height", type=int, default=2160)
    parser.add_argument("--fps", type=int, default=30)
    parser.add_argument("--crf", type=int, default=10)
    parser.add_argument("--preset", default="slow")
    parser.add_argument("--preview-output", type=Path)
    parser.add_argument("--preview-seconds", type=Fraction, default=Fraction(300))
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
    if not args.current_text_cues.exists():
        raise FileNotFoundError(args.current_text_cues)
    source_probe = base.probe_video(args.source_video)
    source_duration = Fraction(str(source_probe["format"]["duration"]))
    if abs(source_duration - args.duration_seconds) > Fraction(1, args.fps):
        raise ValueError(
            f"Source duration {source_duration} disagrees with requested duration {args.duration_seconds}"
        )

    timeline = base.load_review_timeline(
        args.activity,
        score_origin_seconds=args.score_origin_seconds,
        output_duration_seconds=args.duration_seconds,
    )
    resolver = CurrentTextResolver(
        timeline, args.text_timeline, args.current_text_cues
    )
    result: dict[str, object] = {
        "schemaVersion": "v36-two-color-lyric-key-video-1",
        "artifactType": "silent-editorial-lyric-key-track",
        "runtimeEligible": False,
        "background": "solid black RGB 0,0,0",
        "font": {
            "name": "Source Sans Pro Semibold",
            "path": str(FONT_PATH),
            "sha256": base.sha256(FONT_PATH),
        },
        "textColor": {
            "shadow": {"name": "silver", "rgb": list(SHADOW_SILVER)},
            "light": {"name": "gold", "rgb": list(LIGHT_GOLD)},
        },
        "layout": {
            "shadow": "single line, lower left",
            "light": "single line, lower right",
            "pairSampling": "both chorus slots sampled on every frame",
        },
        "text": {
            "version": resolver.revision["designation"],
            "cueCount": len(resolver.cues),
            "source": str(resolver.current_text_cues_path),
            "sourceSha256": resolver.current_text_cues_sha256,
            "sourceScreenshot": resolver.revision["sourceScreenshot"],
            "sourceScreenshotSha256": resolver.revision["sourceScreenshotSha256"],
            "baseTimingSource": str(resolver.text_timeline_path),
            "baseTimingSourceSha256": resolver.text_timeline_sha256,
            "policy": resolver.revision["mappingPolicy"],
        },
        "timing": {
            "scoreOriginSeconds": base.fraction_text(args.score_origin_seconds),
            "durationSeconds": base.fraction_text(args.duration_seconds),
            "fps": args.fps,
            "sourceVideo": str(args.source_video.resolve()),
            "sourceVideoSha256": base.sha256(args.source_video),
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
            "seconds": base.fraction_text(args.preview_seconds),
            "pair": {"shadow": pair[0], "light": pair[1]},
            "sha256": base.sha256(args.preview_output),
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
        args.manifest_output.write_text(
            json.dumps(result, indent=2) + "\n", encoding="utf-8"
        )
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
