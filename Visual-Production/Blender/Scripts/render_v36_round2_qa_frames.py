#!/usr/bin/env python3
"""Render fast, production-shaped SDR QA stills from the Round 2 scene.

Invoke through Blender after opening the Round 2 blend::

    blender --background /path/to/round2.blend --python this_script.py -- \
      --output-dir /path/to/qa --frames 1,1704,2000,2832

The script does not save the blend. It selects the same Eevee ray-tracing
features used by the HDR pipeline, but renders compact PNGs so staging and
camera defects can be reviewed before starting the multi-day master.
"""

from __future__ import annotations

import argparse
from pathlib import Path
import sys
import time

import bpy


SCENE_NAME = "V36_Full_3D_Round2"
DEFAULT_FRAMES = (
    1,
    1704,
    2000,
    2832,
    4591,
    11000,
    12600,
    17680,
    17940,
    17969,
    21800,
    23900,
    25619,
    25829,
    26412,
)


def parse_args() -> argparse.Namespace:
    argv = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else []
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output-dir", type=Path, required=True)
    parser.add_argument(
        "--frames",
        default=",".join(str(frame) for frame in DEFAULT_FRAMES),
        help="Comma-separated production frame numbers",
    )
    parser.add_argument("--width", type=int, default=960)
    parser.add_argument("--height", type=int, default=540)
    parser.add_argument("--taa-samples", type=int, default=8)
    parser.add_argument(
        "--shadow-pool-size",
        choices=("16", "32", "64", "128", "256", "512", "1024", "1536", "2048"),
        help="Temporary Eevee shadow-pool override; the blend is never saved",
    )
    return parser.parse_args(argv)


def configure_eevee(scene: bpy.types.Scene, samples: int, shadow_pool_size: str | None) -> None:
    scene.render.engine = "BLENDER_EEVEE"
    if bpy.context.preferences.system.gpu_backend != "METAL":
        raise RuntimeError("Round 2 QA requires Blender's Metal backend")
    eevee = scene.eevee
    if shadow_pool_size is not None:
        eevee.shadow_pool_size = shadow_pool_size
    eevee.taa_render_samples = samples
    eevee.use_raytracing = True
    eevee.ray_tracing_method = "SCREEN"
    raytrace = eevee.ray_tracing_options
    raytrace.resolution_scale = "1"
    raytrace.screen_trace_quality = 1.0
    raytrace.trace_max_roughness = 0.5
    raytrace.use_denoise = True
    raytrace.denoise_spatial = True
    raytrace.denoise_temporal = True
    raytrace.denoise_bilateral = True
    eevee.use_fast_gi = True
    eevee.fast_gi_method = "GLOBAL_ILLUMINATION"
    eevee.fast_gi_resolution = "1"
    eevee.fast_gi_quality = 1.0
    eevee.fast_gi_ray_count = 8
    eevee.fast_gi_step_count = 16
    eevee.fast_gi_distance = 0.0
    eevee.use_shadows = True


def main() -> None:
    args = parse_args()
    frames = tuple(int(value.strip()) for value in args.frames.split(",") if value.strip())
    if not frames:
        raise RuntimeError("At least one QA frame is required")
    if any(frame < 1 or frame > 26412 for frame in frames):
        raise RuntimeError(f"QA frame outside 1..26412: {frames}")
    if len(set(frames)) != len(frames):
        raise RuntimeError("QA frames must be unique")
    scene = bpy.data.scenes.get(SCENE_NAME)
    if scene is None:
        raise RuntimeError(f"Missing scene: {SCENE_NAME}")
    bpy.context.window.scene = scene
    configure_eevee(scene, args.taa_samples, args.shadow_pool_size)
    scene.render.resolution_x = args.width
    scene.render.resolution_y = args.height
    scene.render.resolution_percentage = 100
    scene.render.image_settings.file_format = "PNG"
    scene.render.image_settings.color_mode = "RGB"
    scene.render.image_settings.color_depth = "8"
    scene.render.film_transparent = False
    # Camera motion can obscure framing defects in a single inspection frame.
    # The production pipeline restores motion blur for the final animation.
    scene.render.use_motion_blur = False
    args.output_dir.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    for frame in frames:
        frame_started = time.monotonic()
        scene.frame_set(frame)
        output = (args.output_dir / f"round2_frame_{frame:05d}.png").resolve()
        scene.render.filepath = str(output)
        bpy.ops.render.render(write_still=True)
        if not output.is_file() or output.stat().st_size <= 0:
            raise RuntimeError(f"QA render was not written: {output}")
        print(
            f"ROUND2_QA_FRAME={frame}:{output}:{output.stat().st_size}:"
            f"{time.monotonic() - frame_started:.3f}s",
            flush=True,
        )
    print(
        f"ROUND2_QA_COMPLETE={len(frames)}:{time.monotonic() - started:.3f}s",
        flush=True,
    )


if __name__ == "__main__":
    main()
