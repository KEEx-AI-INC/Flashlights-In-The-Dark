#!/usr/bin/env python3
"""Render the 16 V36 score-system screenshots as a synchronized 4K video."""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from fractions import Fraction
from pathlib import Path

from PIL import Image

from render_v36_gold_lyric_key_video import DEFAULT_DURATION, DEFAULT_SCORE_ORIGIN
from render_v36_light_chorus_review_video import (
    DEFAULT_ACTIVITY_PATH,
    load_review_timeline,
    probe_video,
)


REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_IMAGE_DIR = Path(
    "/Users/JDNelson/Documents/ScoreSnippets_FlashlightsInTheDark_sep-3-2026"
)
DEFAULT_AUDIO_VIDEO = (
    REPO_ROOT
    / "Visual-Production/Demos/V36-Minimum-Viable-Draft-2026-09-01/"
    "FlashlightsInTheDark_v36_MinimumViableLightShowDraft_2026-09-01.mp4"
)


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


def ceil_fraction(value: Fraction) -> int:
    return (value.numerator + value.denominator - 1) // value.denominator


def system_start_ordinals(score_path: Path) -> tuple[int, ...]:
    root = ET.parse(score_path).getroot()
    first_part = root.find("part")
    if first_part is None:
        raise ValueError("MusicXML contains no score parts")
    starts: list[int] = []
    for ordinal, measure in enumerate(first_part.findall("measure"), start=1):
        print_element = measure.find("print")
        if ordinal == 1 or (
            print_element is not None
            and (
                print_element.get("new-system") == "yes"
                or print_element.get("new-page") == "yes"
            )
        ):
            starts.append(ordinal)
    return tuple(starts)


def prepare_system_image(source: Path, output: Path, width: int, height: int) -> dict[str, object]:
    with Image.open(source) as opened:
        image = opened.convert("RGB")
        original_size = image.size
        scale = min(width / image.width, height / image.height)
        rendered_size = (
            max(1, round(image.width * scale)),
            max(1, round(image.height * scale)),
        )
        image = image.resize(rendered_size, Image.Resampling.LANCZOS)
        canvas = Image.new("RGB", (width, height), (255, 255, 255))
        offset = ((width - image.width) // 2, (height - image.height) // 2)
        canvas.paste(image, offset)
        canvas.save(output, "PNG", optimize=True)
    return {
        "sourceWidth": original_size[0],
        "sourceHeight": original_size[1],
        "renderedWidth": image.width,
        "renderedHeight": image.height,
        "offsetX": offset[0],
        "offsetY": offset[1],
    }


def audio_packet_sha256(path: Path) -> str:
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        raise RuntimeError("ffmpeg is required")
    digest = hashlib.sha256()
    process = subprocess.Popen(
        [
            ffmpeg,
            "-v",
            "error",
            "-i",
            str(path),
            "-map",
            "0:a:0",
            "-c:a",
            "copy",
            "-f",
            "adts",
            "-",
        ],
        stdout=subprocess.PIPE,
    )
    assert process.stdout is not None
    for chunk in iter(lambda: process.stdout.read(1024 * 1024), b""):
        digest.update(chunk)
    if process.wait() != 0:
        raise RuntimeError(f"Could not hash audio packets in {path}")
    return digest.hexdigest()


def render_video(
    *,
    image_dir: Path,
    audio_video: Path,
    output: Path,
    width: int,
    height: int,
    fps: int,
    crf: int,
    preset: str,
    timeline: object,
) -> dict[str, object]:
    if output.exists():
        raise FileExistsError(f"Refusing to overwrite existing video: {output}")
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        raise RuntimeError("ffmpeg is required")
    sources = tuple(sorted(image_dir.glob("*.png")))
    starts = system_start_ordinals(timeline.score_path)
    if len(sources) != 16 or len(starts) != 16:
        raise ValueError(
            f"Expected 16 screenshots and 16 engraved systems; found {len(sources)} and {len(starts)}"
        )
    frame_count = math.ceil(float(timeline.output_duration_seconds) * fps)
    start_frames = [0]
    start_seconds = [Fraction(0)]
    for ordinal in starts[1:]:
        measure = timeline.measures[ordinal - 1]
        seconds = timeline.score_origin_seconds + timeline.score_clock.seconds_from_score_origin(
            measure.start_quarter
        )
        start_seconds.append(seconds)
        start_frames.append(ceil_fraction(seconds * fps))
    if any(first >= second for first, second in zip(start_frames, start_frames[1:])):
        raise ValueError("System start frames must be strictly increasing")

    output.parent.mkdir(parents=True, exist_ok=True)
    system_metadata: list[dict[str, object]] = []
    with tempfile.TemporaryDirectory(prefix="v36-score-systems-") as temp_name:
        temp_dir = Path(temp_name)
        for index, (source, ordinal, seconds, start_frame) in enumerate(
            zip(sources, starts, start_seconds, start_frames), start=1
        ):
            prepared = temp_dir / f"system-{index:02d}.png"
            geometry = prepare_system_image(source, prepared, width, height)
            end_frame = start_frames[index] if index < len(start_frames) else frame_count
            for frame_index in range(start_frame, end_frame):
                (temp_dir / f"frame-{frame_index:06d}.png").symlink_to(prepared.name)
            system_metadata.append(
                {
                    "system": index,
                    "source": str(source.resolve()),
                    "sourceSha256": sha256(source),
                    "startMeasure": timeline.measures[ordinal - 1].token,
                    "startSeconds": f"{float(seconds):.12f}",
                    "startFrame": start_frame,
                    "endFrameExclusive": end_frame,
                    "geometry": geometry,
                }
            )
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
            "-i",
            str(audio_video),
            "-map",
            "0:v:0",
            "-map",
            "1:a:0",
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
            "-c:a",
            "copy",
            "-movflags",
            "+faststart",
            "-color_primaries",
            "bt709",
            "-color_trc",
            "bt709",
            "-colorspace",
            "bt709",
            "-metadata",
            "title=Flashlights in the Dark - V36 Score Systems",
            str(output),
        ]
        subprocess.run(command, check=True)
    return {
        "path": str(output.resolve()),
        "sha256": sha256(output),
        "frameCount": frame_count,
        "systems": system_metadata,
        "probe": probe_video(output),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image-dir", type=Path, default=DEFAULT_IMAGE_DIR)
    parser.add_argument("--audio-video", type=Path, default=DEFAULT_AUDIO_VIDEO)
    parser.add_argument("--activity", type=Path, default=DEFAULT_ACTIVITY_PATH)
    parser.add_argument("--score-origin-seconds", type=Fraction, default=DEFAULT_SCORE_ORIGIN)
    parser.add_argument("--duration-seconds", type=Fraction, default=DEFAULT_DURATION)
    parser.add_argument("--width", type=int, default=3840)
    parser.add_argument("--height", type=int, default=2160)
    parser.add_argument("--fps", type=int, default=30)
    parser.add_argument("--crf", type=int, default=10)
    parser.add_argument("--preset", default="slow")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--manifest-output", type=Path)
    args = parser.parse_args()

    if not args.image_dir.is_dir():
        raise FileNotFoundError(args.image_dir)
    if not args.audio_video.exists():
        raise FileNotFoundError(args.audio_video)
    if args.width % 2 or args.height % 2 or args.width < 320 or args.height < 180:
        raise ValueError("Dimensions must be even and at least 320x180")
    if args.fps <= 0 or args.fps > 120:
        raise ValueError("FPS must be between 1 and 120")
    source_probe = probe_video(args.audio_video)
    source_duration = Fraction(str(source_probe["format"]["duration"]))
    if abs(source_duration - args.duration_seconds) > Fraction(1, args.fps):
        raise ValueError("Accepted source video duration disagrees with requested duration")

    timeline = load_review_timeline(
        args.activity,
        score_origin_seconds=args.score_origin_seconds,
        output_duration_seconds=args.duration_seconds,
    )
    result: dict[str, object] = {
        "schemaVersion": "v36-score-system-video-1",
        "artifactType": "full-duration-score-system-video",
        "runtimeEligible": False,
        "background": "solid white RGB 255,255,255",
        "timing": {
            "scoreOriginSeconds": fraction_text(args.score_origin_seconds),
            "durationSeconds": fraction_text(args.duration_seconds),
            "fps": args.fps,
            "systemChangePolicy": "first 30 fps frame at or after engraved system start",
        },
        "sources": {
            "imageDirectory": str(args.image_dir.resolve()),
            "score": str(timeline.score_path.resolve()),
            "scoreSha256": timeline.score_sha256,
            "activity": str(timeline.activity_path.resolve()),
            "activitySha256": timeline.activity_sha256,
            "audioVideo": str(args.audio_video.resolve()),
            "audioVideoSha256": sha256(args.audio_video),
            "audioPacketSha256": audio_packet_sha256(args.audio_video),
        },
    }
    result["video"] = render_video(
        image_dir=args.image_dir,
        audio_video=args.audio_video,
        output=args.output,
        width=args.width,
        height=args.height,
        fps=args.fps,
        crf=args.crf,
        preset=args.preset,
        timeline=timeline,
    )
    result["validation"] = {
        "outputAudioPacketSha256": audio_packet_sha256(args.output),
        "audioCopiedWithoutReencoding": False,
    }
    result["validation"]["audioCopiedWithoutReencoding"] = (
        result["validation"]["outputAudioPacketSha256"]
        == result["sources"]["audioPacketSha256"]
    )
    if not result["validation"]["audioCopiedWithoutReencoding"]:
        raise ValueError("Output audio packet stream differs from accepted source")
    if args.manifest_output:
        if args.manifest_output.exists():
            raise FileExistsError(f"Refusing to overwrite manifest: {args.manifest_output}")
        args.manifest_output.parent.mkdir(parents=True, exist_ok=True)
        args.manifest_output.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
