#!/usr/bin/env python3
"""Resumable native-4K60 HDR10 production lane for the V36 3D demo.

The lane is deliberately transactional:

* Blender renders one bounded, renderer-profile-bound OpenEXR chunk at a time.
* Every EXR is structurally checked and hash-bound before encoding.
* Each HEVC segment is written through hidden sentinel/partial files, fully
  decoded, packet-timing checked, and atomically promoted.
* EXRs are removed only after the promoted segment and atomic state record
  both pass verification.
* Final assembly stream-copies the verified HEVC segments and the reference
  MP4's AAC packets. It never silently overwrites a different final output.
* State provenance binds the blend, reference media, this implementation,
  tool versions, renderer-profile settings, and HDR contract.

``eevee-raytrace`` is the measured production profile. ``cycles-archival``
retains the higher-cost path-traced lane for a future archival master.

Run ``self-test`` and ``plan`` before production. Use ``--dry-run`` with any
expensive command to print commands without creating or changing files.
"""

from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
from datetime import UTC, datetime
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any, Iterable, Sequence


SCRIPT_PATH = Path(__file__).resolve()
REPO_ROOT = SCRIPT_PATH.parents[3]
BLENDER_ROOT = REPO_ROOT / "Visual-Production" / "Blender"

WIDTH = 3840
HEIGHT = 2160
FPS = 60
FRAME_START = 1
FRAME_END = 26_412
FRAME_COUNT = FRAME_END - FRAME_START + 1
CHUNK_SIZE = 120
TIMESCALE = 48_000
FRAME_TICKS = TIMESCALE // FPS
TOTAL_TICKS = FRAME_COUNT * FRAME_TICKS
EXPECTED_DURATION_SECONDS = FRAME_COUNT / FPS
RAW_HALF_FLOAT_RGB_FRAME_BYTES = WIDTH * HEIGHT * 3 * 2
EXR_TRANSACTION_HEADROOM = 1.10
EXR_MAGIC = b"\x76\x2f\x31\x01"
STATE_SCHEMA_VERSION = 1
HDR_PEAK_LINEAR = 8.5  # 1.0 scene-linear is authored as 100 nits.
MASTER_MAX_NITS = 1000
MASTER_MIN_NITS = 0.0001
MAX_CLL_NITS = 1000
MAX_FALL_NITS = 400
DEFAULT_FINAL_NAME = "FlashlightsInTheDark_v36_3D_4K60_HDR10.mp4"
DEFAULT_PROXY_NAME = "FlashlightsInTheDark_v36_3D_1080p60_SDR_Review.mp4"
DEFAULT_BENCHMARK_FRAME = 17_969
DEFAULT_BENCHMARK_STRIP_FRAMES = 12
PROFILE_EEVEE_RAYTRACE = "eevee-raytrace"
PROFILE_CYCLES_ARCHIVAL = "cycles-archival"
RENDER_PROFILES = (PROFILE_EEVEE_RAYTRACE, PROFILE_CYCLES_ARCHIVAL)
DEFAULT_RENDER_PROFILE = PROFILE_EEVEE_RAYTRACE
DEFAULT_EEVEE_TAA_SAMPLES = 8
# Measured 2026-09-01 on the M3 Ultra: 6.078 s/frame for the 12-frame TAA8
# native-4K strip. The 7.5 s gate retains ~23% host-load headroom.
DEFAULT_EEVEE_GATE_SECONDS_PER_FRAME = 7.5
DEFAULT_CYCLES_GATE_SECONDS_PER_FRAME = 60.0
EEVEE_RAYTRACE_RESOLUTION_SCALE = "1"
EEVEE_SCREEN_TRACE_QUALITY = 1.0
EEVEE_TRACE_MAX_ROUGHNESS = 0.5
EEVEE_FAST_GI_RESOLUTION = "1"
EEVEE_FAST_GI_QUALITY = 1.0
EEVEE_FAST_GI_RAY_COUNT = 8
EEVEE_FAST_GI_STEP_COUNT = 16
EEVEE_FAST_GI_DISTANCE = 0.0


def utc_now() -> str:
    return datetime.now(UTC).isoformat()


@dataclass(frozen=True)
class RenderChunk:
    number: int
    start: int
    end: int

    @property
    def frame_count(self) -> int:
        return self.end - self.start + 1


@dataclass(frozen=True)
class PipelineConfig:
    blend: Path
    reference_mp4: Path
    output_root: Path
    scene_name: str | None
    blender: str
    ffmpeg: str
    ffprobe: str
    rsync: str
    ssh: str
    render_profile: str
    eevee_taa_samples: int
    cycles_samples: int
    adaptive_min_samples: int
    adaptive_threshold: float
    use_cycles_cpu: bool
    input_primaries: str
    exr_codec: str
    x265_preset: str
    x265_crf: int
    minimum_free_gib: float
    maximum_master_gib: float
    keep_exr: bool
    nomad_host: str
    nomad_path: Path
    remote_reserve_gib: float

    @property
    def segments_root(self) -> Path:
        return self.output_root / "segments"

    @property
    def exr_root(self) -> Path:
        return self.output_root / "exr"

    @property
    def logs_root(self) -> Path:
        return self.output_root / "logs"

    @property
    def assembly_root(self) -> Path:
        return self.output_root / "assembly"

    @property
    def audit_root(self) -> Path:
        return self.output_root / "audit"

    @property
    def benchmark_root(self) -> Path:
        return self.output_root / "benchmark"

    @property
    def state_path(self) -> Path:
        return self.output_root / "state.json"

    @property
    def preflight_path(self) -> Path:
        return self.output_root / "preflight.json"

    @property
    def final_path(self) -> Path:
        return self.output_root / DEFAULT_FINAL_NAME

    @property
    def proxy_path(self) -> Path:
        return self.output_root / DEFAULT_PROXY_NAME

    @property
    def final_validation_path(self) -> Path:
        return self.audit_root / "final-validation.json"

    @property
    def proxy_validation_path(self) -> Path:
        return self.audit_root / "proxy-validation.json"

    @property
    def delivery_report_path(self) -> Path:
        return self.audit_root / "nomad-delivery.json"


class Runner:
    def __init__(self, *, dry_run: bool = False) -> None:
        self.dry_run = dry_run

    def run(
        self,
        command: Sequence[str],
        *,
        capture: bool = False,
        check: bool = True,
    ) -> subprocess.CompletedProcess[str]:
        printable = shlex.join(str(item) for item in command)
        print(("DRY_RUN " if self.dry_run else "RUN ") + printable, flush=True)
        if self.dry_run:
            return subprocess.CompletedProcess(command, 0, "", "")
        return subprocess.run(
            [str(item) for item in command],
            check=check,
            text=True,
            stdout=subprocess.PIPE if capture else None,
            stderr=subprocess.PIPE if capture else None,
        )


def render_chunks() -> list[RenderChunk]:
    result: list[RenderChunk] = []
    number = 1
    for start in range(FRAME_START, FRAME_END + 1, CHUNK_SIZE):
        result.append(RenderChunk(number, start, min(FRAME_END, start + CHUNK_SIZE - 1)))
        number += 1
    if len(result) != 221 or result[-1].frame_count != 12:
        raise AssertionError("V36 contract must be 220x120 frames plus one 12-frame tail")
    return result


def select_chunks(first: int | None, last: int | None) -> list[RenderChunk]:
    chunks = render_chunks()
    first_number = first or 1
    last_number = last or len(chunks)
    selected = [chunk for chunk in chunks if first_number <= chunk.number <= last_number]
    if not selected:
        raise ValueError(f"No chunks selected from {first_number} through {last_number}")
    return selected


def sha256_file(path: Path, block_size: int = 4 * 1024 * 1024) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while block := handle.read(block_size):
            digest.update(block)
    return digest.hexdigest()


def content_hash(payload: Any) -> str:
    encoded = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def atomic_write_json(path: Path, payload: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    data = json.dumps(payload, indent=2, sort_keys=True) + "\n"
    with temporary.open("w", encoding="utf-8") as handle:
        handle.write(data)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temporary, path)


def atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    with temporary.open("w", encoding="utf-8") as handle:
        handle.write(text)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temporary, path)


def ensure_lane_path(root: Path, target: Path) -> None:
    resolved_root = root.resolve(strict=False)
    resolved_target = target.resolve(strict=False)
    if resolved_target == resolved_root or not resolved_target.is_relative_to(resolved_root):
        raise RuntimeError(f"Refusing generated-output cleanup outside lane: {target}")


def safe_rmtree(root: Path, target: Path) -> None:
    ensure_lane_path(root, target)
    if target.exists():
        shutil.rmtree(target)


def safe_unlink(root: Path, target: Path) -> None:
    ensure_lane_path(root, target)
    target.unlink(missing_ok=True)


def existing_ancestor(path: Path) -> Path:
    candidate = path.resolve(strict=False)
    while not candidate.exists():
        if candidate.parent == candidate:
            raise FileNotFoundError(f"No existing ancestor for {path}")
        candidate = candidate.parent
    return candidate


def available_bytes(path: Path) -> int:
    return shutil.disk_usage(existing_ancestor(path)).free


def require_free_space(config: PipelineConfig, additional_bytes: int, purpose: str) -> None:
    floor = int(config.minimum_free_gib * 1024**3)
    free = available_bytes(config.output_root)
    required = floor + additional_bytes
    if free < required:
        raise RuntimeError(
            f"Insufficient space for {purpose}: {free / 1024**3:.2f} GiB free; "
            f"requires {required / 1024**3:.2f} GiB including the configured floor"
        )


def require_file(path: Path, label: str) -> None:
    if not path.is_file():
        raise FileNotFoundError(f"Missing {label}: {path}")


def require_tool(command: str, label: str) -> str:
    resolved = shutil.which(command) if "/" not in command else command
    if not resolved or not Path(resolved).is_file():
        raise FileNotFoundError(f"Missing {label}: {command}")
    return str(Path(resolved).resolve())


def capture(command: Sequence[str]) -> str:
    completed = subprocess.run(
        [str(item) for item in command],
        check=True,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    return completed.stdout + completed.stderr


def tool_version(command: str, arguments: Sequence[str]) -> str:
    output = capture([command, *arguments])
    return next((line.strip() for line in output.splitlines() if line.strip()), "unknown")


def probe_json(ffprobe: str, command: Sequence[str]) -> dict[str, Any]:
    output = capture([ffprobe, "-v", "error", *command, "-of", "json"])
    return json.loads(output)


def settings_contract(config: PipelineConfig) -> dict[str, Any]:
    return {
        "scene_name": config.scene_name,
        "render_profile": config.render_profile,
        "resolution": [WIDTH, HEIGHT],
        "fps": FPS,
        "frames": {"start": FRAME_START, "end": FRAME_END, "count": FRAME_COUNT},
        "chunks": {"size": CHUNK_SIZE, "count": len(render_chunks()), "tail": 12},
        "timing": {
            "timescale": TIMESCALE,
            "frame_ticks": FRAME_TICKS,
            "total_ticks": TOTAL_TICKS,
            "duration_seconds": EXPECTED_DURATION_SECONDS,
        },
        "cycles": {
            "profile_role": "archival",
            "active": config.render_profile == PROFILE_CYCLES_ARCHIVAL,
            "device": "METAL",
            "use_cpu_with_gpu": config.use_cycles_cpu,
            "samples": config.cycles_samples,
            "adaptive_min_samples": config.adaptive_min_samples,
            "adaptive_threshold": config.adaptive_threshold,
            "denoiser": "OPENIMAGEDENOISE",
            "max_bounces": 8,
            "diffuse_bounces": 3,
            "glossy_bounces": 4,
            "transmission_bounces": 4,
            "volume_bounces": 2,
            "transparent_bounces": 8,
            "light_tree": True,
            "persistent_data": True,
        },
        "eevee": {
            "profile_role": "production",
            "active": config.render_profile == PROFILE_EEVEE_RAYTRACE,
            "engine": "BLENDER_EEVEE",
            "gpu_backend": "METAL",
            "taa_render_samples": config.eevee_taa_samples,
            "screen_ray_tracing": {
                "enabled": True,
                "method": "SCREEN",
                "resolution_scale": EEVEE_RAYTRACE_RESOLUTION_SCALE,
                "screen_trace_quality": EEVEE_SCREEN_TRACE_QUALITY,
                "trace_max_roughness": EEVEE_TRACE_MAX_ROUGHNESS,
                "denoise": True,
                "denoise_spatial": True,
                "denoise_temporal": True,
                "denoise_bilateral": True,
            },
            "fast_gi": {
                "enabled": True,
                "method": "GLOBAL_ILLUMINATION",
                "resolution": EEVEE_FAST_GI_RESOLUTION,
                "quality": EEVEE_FAST_GI_QUALITY,
                "ray_count": EEVEE_FAST_GI_RAY_COUNT,
                "step_count": EEVEE_FAST_GI_STEP_COUNT,
                "distance": EEVEE_FAST_GI_DISTANCE,
            },
            "global_shadows": True,
            "per_light_shadow_flags": "preserve scene authoring",
            "motion_blur": True,
            "camera_depth_of_field": "preserve scene authoring",
        },
        "exr": {
            "format": "OPEN_EXR",
            "color_mode": "RGB",
            "color_depth": "16",
            "codec": config.exr_codec,
        },
        "hdr": {
            "input_primaries": config.input_primaries,
            "working_transfer": "linear",
            "linear_one_nits": 100,
            "authored_peak_linear": HDR_PEAK_LINEAR,
            "output_primaries": "bt2020",
            "output_transfer": "smpte2084",
            "output_matrix": "bt2020nc",
            "output_range": "limited",
            "pixel_format": "yuv420p10le",
            "mastering_nits": [MASTER_MIN_NITS, MASTER_MAX_NITS],
            "max_cll_nits": MAX_CLL_NITS,
            "max_fall_nits": MAX_FALL_NITS,
        },
        "encoding": {
            "codec": "libx265",
            "profile": "main10",
            "level": "5.2",
            "preset": config.x265_preset,
            "crf": config.x265_crf,
            "tag": "hvc1",
            "closed_gop_frames": CHUNK_SIZE,
            "bframes": 0,
        },
        "audio": {
            "source": "reference MP4 audio stream 0",
            "mode": "AAC packet stream-copy",
            "sample_rate": 48_000,
        },
    }


def hdr_conversion_filter(config: PipelineConfig) -> str:
    return (
        "format=gbrpf32le,"
        f"geq=r='clip(r(X,Y),0,{HDR_PEAK_LINEAR})':"
        f"g='clip(g(X,Y),0,{HDR_PEAK_LINEAR})':"
        f"b='clip(b(X,Y),0,{HDR_PEAK_LINEAR})',"
        f"zscale=pin={config.input_primaries}:tin=linear:min=gbr:rin=full:"
        "p=bt2020:t=smpte2084:m=bt2020nc:r=limited:npl=100:d=error_diffusion,"
        "format=yuv420p10le,"
        "setparams=range=limited:color_primaries=bt2020:"
        "color_trc=smpte2084:colorspace=bt2020nc"
    )


def proxy_filter() -> str:
    return (
        "zscale=pin=bt2020:tin=smpte2084:min=bt2020nc:rin=limited:"
        "p=bt709:t=linear:m=gbr:r=full:npl=100,"
        "format=gbrpf32le,"
        "tonemap=tonemap=mobius:param=0.3:desat=0.2,"
        "zscale=pin=bt709:tin=linear:min=gbr:rin=full:"
        "p=bt709:t=bt709:m=bt709:r=limited:d=error_diffusion,"
        "scale=1920:1080:flags=lanczos,format=yuv420p,"
        "setparams=range=limited:color_primaries=bt709:"
        "color_trc=bt709:colorspace=bt709"
    )


def benchmark_still_filter(config: PipelineConfig) -> str:
    """Make a reviewable 4K SDR PNG from a scene-linear benchmark EXR."""

    return (
        "format=gbrpf32le,"
        f"geq=r='clip(r(X,Y),0,{HDR_PEAK_LINEAR})':"
        f"g='clip(g(X,Y),0,{HDR_PEAK_LINEAR})':"
        f"b='clip(b(X,Y),0,{HDR_PEAK_LINEAR})',"
        f"zscale=pin={config.input_primaries}:tin=linear:min=gbr:rin=full:"
        "p=bt709:t=linear:m=gbr:r=full:npl=100,"
        "tonemap=tonemap=mobius:param=0.3:desat=0.2,"
        "zscale=pin=bt709:tin=linear:min=gbr:rin=full:"
        "p=bt709:t=bt709:m=bt709:r=full:d=error_diffusion,"
        "format=rgb24"
    )


def x265_parameters() -> str:
    values = {
        "fps": FPS,
        "bframes": 0,
        "open-gop": 0,
        "scenecut": 0,
        "keyint": CHUNK_SIZE,
        "min-keyint": CHUNK_SIZE,
        "repeat-headers": 1,
        "hdr10": 1,
        "hdr10-opt": 1,
        "level-idc": "5.2",
        "high-tier": 1,
        "vbv-maxrate": 120_000,
        "vbv-bufsize": 240_000,
        "colorprim": "bt2020",
        "transfer": "smpte2084",
        "colormatrix": "bt2020nc",
        "range": "limited",
        "master-display": (
            "G(8500,39850)B(6550,2300)R(35400,14600)"
            "WP(15635,16450)L(10000000,1)"
        ),
        "max-cll": f"{MAX_CLL_NITS},{MAX_FALL_NITS}",
    }
    return ":".join(f"{key}={value}" for key, value in values.items())


def blender_renderer_setup(config: PipelineConfig) -> str:
    if config.render_profile == PROFILE_CYCLES_ARCHIVAL:
        return (
            "s.render.engine = 'CYCLES'\n"
            "s.cycles.device = 'GPU'\n"
            f"s.cycles.samples = {config.cycles_samples}\n"
            "s.cycles.use_adaptive_sampling = True\n"
            f"s.cycles.adaptive_min_samples = {config.adaptive_min_samples}\n"
            f"s.cycles.adaptive_threshold = {config.adaptive_threshold!r}\n"
            "s.cycles.use_denoising = True\n"
            "if hasattr(s.cycles, 'denoiser'):\n"
            "    s.cycles.denoiser = 'OPENIMAGEDENOISE'\n"
            "if hasattr(s.cycles, 'use_light_tree'):\n"
            "    s.cycles.use_light_tree = True\n"
            "if hasattr(s.cycles, 'use_animated_seed'):\n"
            "    s.cycles.use_animated_seed = False\n"
            "s.cycles.max_bounces = 8\n"
            "s.cycles.diffuse_bounces = 3\n"
            "s.cycles.glossy_bounces = 4\n"
            "s.cycles.transmission_bounces = 4\n"
            "s.cycles.volume_bounces = 2\n"
            "s.cycles.transparent_max_bounces = 8\n"
            "if hasattr(s.cycles, 'use_caustics'):\n"
            "    s.cycles.use_caustics = False\n"
            "if hasattr(s.cycles, 'use_reflective_caustics'):\n"
            "    s.cycles.use_reflective_caustics = False\n"
            "if hasattr(s.cycles, 'use_refractive_caustics'):\n"
            "    s.cycles.use_refractive_caustics = False\n"
            "prefs = bpy.context.preferences.addons['cycles'].preferences\n"
            "prefs.compute_device_type = 'METAL'\n"
            "prefs.get_devices()\n"
            "metal = [d for d in prefs.devices if d.type == 'METAL']\n"
            "if not metal:\n"
            "    raise RuntimeError('No Metal Cycles GPU is available')\n"
            f"use_cpu = {config.use_cycles_cpu!r}\n"
            "for device in prefs.devices:\n"
            "    device.use = device.type == 'METAL' or (use_cpu and device.type == 'CPU')\n"
            "print('CYCLES_DEVICES=' + ','.join(f'{d.name}:{d.type}:{int(d.use)}' for d in prefs.devices), flush=True)\n"
            f"print('RENDER_PROFILE={PROFILE_CYCLES_ARCHIVAL}', flush=True)\n"
        )
    if config.render_profile == PROFILE_EEVEE_RAYTRACE:
        return (
            "s.render.engine = 'BLENDER_EEVEE'\n"
            "if bpy.context.preferences.system.gpu_backend != 'METAL':\n"
            "    raise RuntimeError('Eevee production requires Blender Metal backend')\n"
            "e = s.eevee\n"
            f"e.taa_render_samples = {config.eevee_taa_samples}\n"
            "e.use_raytracing = True\n"
            "e.ray_tracing_method = 'SCREEN'\n"
            "rt = e.ray_tracing_options\n"
            f"rt.resolution_scale = {EEVEE_RAYTRACE_RESOLUTION_SCALE!r}\n"
            f"rt.screen_trace_quality = {EEVEE_SCREEN_TRACE_QUALITY!r}\n"
            f"rt.trace_max_roughness = {EEVEE_TRACE_MAX_ROUGHNESS!r}\n"
            "rt.use_denoise = True\n"
            "rt.denoise_spatial = True\n"
            "rt.denoise_temporal = True\n"
            "rt.denoise_bilateral = True\n"
            "e.use_fast_gi = True\n"
            "e.fast_gi_method = 'GLOBAL_ILLUMINATION'\n"
            f"e.fast_gi_resolution = {EEVEE_FAST_GI_RESOLUTION!r}\n"
            f"e.fast_gi_quality = {EEVEE_FAST_GI_QUALITY!r}\n"
            f"e.fast_gi_ray_count = {EEVEE_FAST_GI_RAY_COUNT}\n"
            f"e.fast_gi_step_count = {EEVEE_FAST_GI_STEP_COUNT}\n"
            f"e.fast_gi_distance = {EEVEE_FAST_GI_DISTANCE!r}\n"
            "e.use_shadows = True\n"
            "s.render.use_motion_blur = True\n"
            "dof_count = sum(1 for o in s.objects if o.type == 'CAMERA' and o.data.dof.use_dof)\n"
            "print('EEVEE_BACKEND=' + bpy.context.preferences.system.gpu_backend, flush=True)\n"
            "print(f'EEVEE_CONFIG=TAA{e.taa_render_samples}:SCREEN:FULL:QUALITY{rt.screen_trace_quality}:FAST_GI_{e.fast_gi_method}:DOF_CAMERAS_{dof_count}:MOTION_BLUR_{int(s.render.use_motion_blur)}', flush=True)\n"
            f"print('RENDER_PROFILE={PROFILE_EEVEE_RAYTRACE}', flush=True)\n"
        )
    raise ValueError(f"Unsupported render profile: {config.render_profile}")


def blender_expression(config: PipelineConfig, chunk: RenderChunk, output: Path) -> str:
    scene_selection = (
        f"s = bpy.data.scenes[{config.scene_name!r}]\n"
        "bpy.context.window.scene = s\n"
        if config.scene_name
        else "s = bpy.context.scene\n"
    )
    code = (
        "import bpy\n"
        f"{scene_selection}"
        f"{blender_renderer_setup(config)}"
        "s.render.use_persistent_data = True\n"
        f"s.render.resolution_x = {WIDTH}\n"
        f"s.render.resolution_y = {HEIGHT}\n"
        "s.render.resolution_percentage = 100\n"
        f"s.render.fps = {FPS}\n"
        "s.render.fps_base = 1.0\n"
        f"s.frame_start = {chunk.start}\n"
        f"s.frame_end = {chunk.end}\n"
        "s.render.image_settings.file_format = 'OPEN_EXR'\n"
        "s.render.image_settings.color_mode = 'RGB'\n"
        "s.render.image_settings.color_depth = '16'\n"
        f"s.render.image_settings.exr_codec = {config.exr_codec!r}\n"
        "s.render.use_file_extension = True\n"
        f"s.render.filepath = {str(output / 'frame_')!r}\n"
        "print(f'RENDER_CONTRACT={s.name}:{s.frame_start}-{s.frame_end}:{s.render.resolution_x}x{s.render.resolution_y}', flush=True)\n"
        "bpy.ops.render.render(animation=True)\n"
    )
    return f"exec({code!r})"


def blender_render_command(config: PipelineConfig, chunk: RenderChunk, output: Path) -> list[str]:
    return [
        config.blender,
        "--background",
        str(config.blend),
        "--python-exit-code",
        "1",
        "--python-expr",
        blender_expression(config, chunk, output),
    ]


def blender_preflight_command(config: PipelineConfig) -> list[str]:
    expression = blender_expression(
        config,
        RenderChunk(0, FRAME_START, FRAME_START),
        config.output_root / ".preflight-no-render",
    ).replace(
        "bpy.ops.render.render(animation=True)\\n",
        "print('BLENDER_RENDERER_CONFIGURATION_OK', flush=True)\\n",
    )
    return [
        config.blender,
        "--background",
        str(config.blend),
        "--python-exit-code",
        "1",
        "--python-expr",
        expression,
    ]


def encode_sentinel_command(
    config: PipelineConfig, chunk: RenderChunk, frames: Path, output: Path
) -> list[str]:
    timing = (
        "tpad=stop_mode=clone:stop=1,"
        f"settb=expr=1/{TIMESCALE},"
        f"setpts=if(eq(N\\,{chunk.frame_count})\\,{chunk.frame_count * FRAME_TICKS}\\,N*{FRAME_TICKS})"
    )
    return [
        config.ffmpeg,
        "-hide_banner",
        "-y",
        "-framerate",
        str(FPS),
        "-start_number",
        str(chunk.start),
        "-i",
        str(frames / "frame_%04d.exr"),
        "-map",
        "0:v:0",
        "-an",
        "-vf",
        f"{hdr_conversion_filter(config)},{timing}",
        "-frames:v",
        str(chunk.frame_count + 1),
        "-fps_mode",
        "passthrough",
        "-c:v",
        "libx265",
        "-preset",
        config.x265_preset,
        "-crf",
        str(config.x265_crf),
        "-profile:v",
        "main10",
        "-level:v",
        "5.2",
        "-pix_fmt",
        "yuv420p10le",
        "-x265-params",
        x265_parameters(),
        "-color_primaries",
        "bt2020",
        "-color_trc",
        "smpte2084",
        "-colorspace",
        "bt2020nc",
        "-color_range",
        "tv",
        "-video_track_timescale",
        str(TIMESCALE),
        "-tag:v",
        "hvc1",
        "-movflags",
        "+faststart",
        "-f",
        "mp4",
        str(output),
    ]


def trim_sentinel_command(
    config: PipelineConfig, chunk: RenderChunk, sentinel: Path, output: Path
) -> list[str]:
    return [
        config.ffmpeg,
        "-hide_banner",
        "-y",
        "-i",
        str(sentinel),
        "-map",
        "0:v:0",
        "-an",
        "-c:v",
        "copy",
        "-t",
        f"{chunk.frame_count / FPS:.12f}",
        "-video_track_timescale",
        str(TIMESCALE),
        "-tag:v",
        "hvc1",
        "-f",
        "mp4",
        str(output),
    ]


def final_mux_command(config: PipelineConfig, manifest: Path, output: Path) -> list[str]:
    return [
        config.ffmpeg,
        "-hide_banner",
        "-y",
        "-f",
        "concat",
        "-safe",
        "0",
        "-i",
        str(manifest),
        "-i",
        str(config.reference_mp4),
        "-map",
        "0:v:0",
        "-map",
        "1:a:0",
        "-c:v",
        "copy",
        "-tag:v",
        "hvc1",
        "-video_track_timescale",
        str(TIMESCALE),
        "-c:a",
        "copy",
        "-map_metadata",
        "-1",
        "-movflags",
        "+faststart",
        "-f",
        "mp4",
        str(output),
    ]


def proxy_command(config: PipelineConfig, source: Path, output: Path) -> list[str]:
    return [
        config.ffmpeg,
        "-hide_banner",
        "-y",
        "-i",
        str(source),
        "-map",
        "0:v:0",
        "-map",
        "0:a:0?",
        "-vf",
        proxy_filter(),
        "-frames:v",
        str(FRAME_COUNT),
        "-fps_mode",
        "passthrough",
        "-c:v",
        "libx264",
        "-preset",
        "medium",
        "-crf",
        "16",
        "-pix_fmt",
        "yuv420p",
        "-color_primaries",
        "bt709",
        "-color_trc",
        "bt709",
        "-colorspace",
        "bt709",
        "-color_range",
        "tv",
        "-c:a",
        "copy",
        "-movflags",
        "+faststart",
        "-f",
        "mp4",
        str(output),
    ]


def benchmark_still_command(
    config: PipelineConfig, source: Path, output: Path
) -> list[str]:
    return [
        config.ffmpeg,
        "-hide_banner",
        "-y",
        "-i",
        str(source),
        "-map",
        "0:v:0",
        "-vf",
        benchmark_still_filter(config),
        "-frames:v",
        "1",
        "-update",
        "1",
        "-c:v",
        "png",
        "-pix_fmt",
        "rgb24",
        str(output),
    ]


def decode_command(config: PipelineConfig, path: Path, *, video_only: bool) -> list[str]:
    command = [config.ffmpeg, "-v", "error", "-i", str(path)]
    command += ["-map", "0:v:0"] if video_only else ["-map", "0"]
    return [*command, "-f", "null", "-"]


def discover_exrs(directory: Path) -> dict[int, Path]:
    pattern = re.compile(r"^frame_(\d+)\.exr$")
    result: dict[int, Path] = {}
    for path in directory.glob("frame_*.exr"):
        match = pattern.match(path.name)
        if match:
            frame = int(match.group(1))
            if frame in result:
                raise RuntimeError(f"Duplicate EXR frame number {frame} in {directory}")
            result[frame] = path
    return result


def verify_exr_chunk(config: PipelineConfig, chunk: RenderChunk, directory: Path) -> dict[str, Any]:
    files = discover_exrs(directory)
    expected = set(range(chunk.start, chunk.end + 1))
    if set(files) != expected:
        missing = sorted(expected - set(files))
        extra = sorted(set(files) - expected)
        raise RuntimeError(
            f"EXR chunk {chunk.number:04d} mismatch; missing={missing[:8]}, extra={extra[:8]}"
        )
    manifest_items: list[dict[str, Any]] = []
    total_bytes = 0
    for frame in sorted(files):
        path = files[frame]
        size = path.stat().st_size
        if size < 4096:
            raise RuntimeError(f"Implausibly small EXR: {path} ({size} bytes)")
        with path.open("rb") as handle:
            if handle.read(4) != EXR_MAGIC:
                raise RuntimeError(f"Invalid OpenEXR magic: {path}")
        total_bytes += size
        manifest_items.append(
            {"frame": frame, "bytes": size, "sha256": sha256_file(path)}
        )

    probe = probe_json(
        config.ffprobe,
        [
            "-f",
            "image2",
            "-framerate",
            str(FPS),
            "-start_number",
            str(chunk.start),
            "-i",
            str(directory / "frame_%04d.exr"),
            "-count_frames",
            "-show_entries",
            "stream=codec_name,width,height,pix_fmt,nb_read_frames",
        ],
    )
    streams = probe.get("streams", [])
    if len(streams) != 1:
        raise RuntimeError(f"Expected one EXR sequence stream for chunk {chunk.number:04d}")
    stream = streams[0]
    observed = {
        "codec_name": stream.get("codec_name"),
        "width": int(stream.get("width", 0)),
        "height": int(stream.get("height", 0)),
        "frames": int(stream.get("nb_read_frames", 0)),
        "pixel_format": stream.get("pix_fmt"),
    }
    if observed["codec_name"] != "exr":
        raise RuntimeError(f"Chunk {chunk.number:04d} is not decoded as OpenEXR")
    if observed["width"] != WIDTH or observed["height"] != HEIGHT:
        raise RuntimeError(f"Chunk {chunk.number:04d} has wrong EXR dimensions: {observed}")
    if observed["frames"] != chunk.frame_count:
        raise RuntimeError(f"Chunk {chunk.number:04d} EXR probe count is wrong: {observed}")
    return {
        "status": "pass",
        "chunk": asdict(chunk),
        "total_bytes": total_bytes,
        "manifest_sha256": content_hash(manifest_items),
        "probe": observed,
    }


def verify_benchmark_still(config: PipelineConfig, path: Path) -> dict[str, Any]:
    require_file(path, "benchmark SDR still")
    payload = probe_json(
        config.ffprobe,
        [
            "-select_streams",
            "v:0",
            "-show_streams",
            "-show_entries",
            "stream=codec_name,pix_fmt,width,height",
            str(path),
        ],
    )
    streams = payload.get("streams", [])
    if len(streams) != 1:
        raise RuntimeError(f"Expected one image stream in benchmark still: {path}")
    stream = streams[0]
    observed = {
        "codec_name": stream.get("codec_name"),
        "pixel_format": stream.get("pix_fmt"),
        "width": int(stream.get("width", 0)),
        "height": int(stream.get("height", 0)),
    }
    if observed["codec_name"] != "png":
        raise RuntimeError(f"Benchmark still is not PNG: {path}")
    if observed["width"] != WIDTH or observed["height"] != HEIGHT:
        raise RuntimeError(f"Benchmark still has wrong dimensions: {observed}")
    return {
        "status": "pass",
        "path": str(path),
        "bytes": path.stat().st_size,
        "sha256": sha256_file(path),
        "probe": observed,
    }


def trace_hdr_metadata(config: PipelineConfig, path: Path) -> dict[str, Any]:
    """Read the first access unit's HDR SEI when ffprobe omits short-clip side data."""

    completed = subprocess.run(
        [
            config.ffmpeg,
            "-v",
            "verbose",
            "-i",
            str(path),
            "-map",
            "0:v:0",
            "-c",
            "copy",
            "-bsf:v",
            "trace_headers",
            "-frames:v",
            "1",
            "-f",
            "null",
            "-",
        ],
        check=True,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    trace = completed.stdout + completed.stderr
    expected = {
        "display_primaries_x[0]": 8500,
        "display_primaries_y[0]": 39850,
        "display_primaries_x[1]": 6550,
        "display_primaries_y[1]": 2300,
        "display_primaries_x[2]": 35400,
        "display_primaries_y[2]": 14600,
        "white_point_x": 15635,
        "white_point_y": 16450,
        "max_display_mastering_luminance": 10000000,
        "min_display_mastering_luminance": 1,
        "max_content_light_level": MAX_CLL_NITS,
        "max_pic_average_light_level": MAX_FALL_NITS,
    }
    if "Mastering Display Colour Volume" not in trace:
        raise RuntimeError(f"Missing mastering-display SEI: {path}")
    if "Content Light Level Information" not in trace:
        raise RuntimeError(f"Missing content-light SEI: {path}")
    for field, value in expected.items():
        pattern = rf"{re.escape(field)}[^\n]*=\s*{value}(?:\s|$)"
        if not re.search(pattern, trace):
            raise RuntimeError(f"Missing or wrong HDR SEI field {field}={value}: {path}")
    return {
        "source": "ffmpeg trace_headers",
        "mastering_display": {
            "primaries": [[8500, 39850], [6550, 2300], [35400, 14600]],
            "white_point": [15635, 16450],
            "maximum_luminance": 10000000,
            "minimum_luminance": 1,
        },
        "content_light": {
            "max_content": MAX_CLL_NITS,
            "max_average": MAX_FALL_NITS,
        },
        "trace_sha256": hashlib.sha256(trace.encode("utf-8")).hexdigest(),
    }


def require_hdr_side_data(
    config: PipelineConfig, stream: dict[str, Any], path: Path
) -> dict[str, Any]:
    side_data = stream.get("side_data_list", [])
    mastering = next(
        (item for item in side_data if item.get("side_data_type") == "Mastering display metadata"),
        None,
    )
    content_light = next(
        (item for item in side_data if item.get("side_data_type") == "Content light level metadata"),
        None,
    )
    if not mastering or not content_light:
        return trace_hdr_metadata(config, path)
    if int(content_light.get("max_content", -1)) != MAX_CLL_NITS:
        raise RuntimeError(f"Wrong MaxCLL metadata: {path}")
    if int(content_light.get("max_average", -1)) != MAX_FALL_NITS:
        raise RuntimeError(f"Wrong MaxFALL metadata: {path}")
    if mastering.get("max_luminance") != "10000000/10000":
        raise RuntimeError(f"Wrong 1000-nit mastering maximum: {path}")
    if mastering.get("min_luminance") != "1/10000":
        raise RuntimeError(f"Wrong 0.0001-nit mastering minimum: {path}")
    expected_mastering = {
        "red_x": "35400/50000",
        "red_y": "14600/50000",
        "green_x": "8500/50000",
        "green_y": "39850/50000",
        "blue_x": "6550/50000",
        "blue_y": "2300/50000",
        "white_point_x": "15635/50000",
        "white_point_y": "16450/50000",
    }
    for field, expected in expected_mastering.items():
        if mastering.get(field) != expected:
            raise RuntimeError(
                f"Wrong mastering-display field {field}: {mastering.get(field)!r}: {path}"
            )
    return {"source": "ffprobe stream side data", "entries": side_data}


def verify_hdr_video(
    config: PipelineConfig,
    path: Path,
    expected_frames: int,
    *,
    full_decode: bool,
) -> dict[str, Any]:
    require_file(path, "HDR video")
    payload = probe_json(
        config.ffprobe,
        [
            "-select_streams",
            "v:0",
            "-count_packets",
            "-show_streams",
            "-show_packets",
            str(path),
        ],
    )
    streams = payload.get("streams", [])
    packets = payload.get("packets", [])
    if len(streams) != 1:
        raise RuntimeError(f"Expected exactly one selected video stream: {path}")
    stream = streams[0]
    required = {
        "codec_name": "hevc",
        "profile": "Main 10",
        "codec_tag_string": "hvc1",
        "pix_fmt": "yuv420p10le",
        "width": WIDTH,
        "height": HEIGHT,
        "color_range": "tv",
        "color_space": "bt2020nc",
        "color_transfer": "smpte2084",
        "color_primaries": "bt2020",
    }
    for key, value in required.items():
        observed = stream.get(key)
        if isinstance(value, int):
            observed = int(observed or 0)
        if observed != value:
            raise RuntimeError(f"HDR video has wrong {key}: {observed!r} != {value!r}: {path}")
    if int(stream.get("level", 0)) != 156:
        raise RuntimeError(f"HDR video is not HEVC level 5.2: {path}")
    if stream.get("time_base") != f"1/{TIMESCALE}":
        raise RuntimeError(f"HDR video has wrong time base {stream.get('time_base')}: {path}")
    if stream.get("r_frame_rate") != f"{FPS}/1":
        raise RuntimeError(f"HDR video is not native {FPS} fps: {path}")
    hdr_metadata = require_hdr_side_data(config, stream, path)
    if len(packets) != expected_frames:
        raise RuntimeError(f"Wrong video packet count {len(packets)} != {expected_frames}: {path}")
    for index, packet in enumerate(packets):
        pts = int(packet.get("pts", -1))
        dts = int(packet.get("dts", -1))
        duration = int(packet.get("duration", -1))
        expected_pts = index * FRAME_TICKS
        if pts != expected_pts or dts != expected_pts or duration != FRAME_TICKS:
            raise RuntimeError(
                f"Non-contiguous packet {index} in {path}: "
                f"pts={pts}, dts={dts}, duration={duration}; "
                f"expected {expected_pts}/{FRAME_TICKS}"
            )
    if full_decode:
        subprocess.run(decode_command(config, path, video_only=True), check=True)
    return {
        "status": "pass",
        "path": str(path),
        "bytes": path.stat().st_size,
        "sha256": sha256_file(path),
        "packet_count": len(packets),
        "total_ticks": expected_frames * FRAME_TICKS,
        "duration_seconds": expected_frames / FPS,
        "full_decode": full_decode,
        "stream": {key: stream.get(key) for key in required},
        "hdr_metadata": hdr_metadata,
    }


def audio_packet_manifest(config: PipelineConfig, path: Path) -> dict[str, Any]:
    payload = probe_json(
        config.ffprobe,
        [
            "-select_streams",
            "a:0",
            "-show_streams",
            "-show_packets",
            "-show_data_hash",
            "sha256",
            "-show_entries",
            "stream=codec_name,profile,sample_rate,channels,time_base,start_pts,duration_ts,duration:"
            "packet=size,data_hash",
            str(path),
        ],
    )
    streams = payload.get("streams", [])
    packets = payload.get("packets", [])
    if len(streams) != 1:
        raise RuntimeError(f"Expected exactly one selected audio stream: {path}")
    stream = streams[0]
    if stream.get("codec_name") != "aac" or int(stream.get("sample_rate", 0)) != 48_000:
        raise RuntimeError(f"Reference/final audio must be 48 kHz AAC: {path}")
    if int(stream.get("channels", 0)) != 2:
        raise RuntimeError(f"Reference/final audio must be stereo: {path}")
    entries: list[str] = []
    for packet in packets:
        packet_hash = packet.get("data_hash")
        if not packet_hash:
            raise RuntimeError(f"ffprobe did not provide an AAC packet hash: {path}")
        entries.append(f"{int(packet.get('size', 0))}:{packet_hash}")
    return {
        "codec": stream.get("codec_name"),
        "profile": stream.get("profile"),
        "sample_rate": int(stream.get("sample_rate", 0)),
        "channels": int(stream.get("channels", 0)),
        "time_base": stream.get("time_base"),
        "start_pts": int(stream.get("start_pts", 0)),
        "duration_ts": int(stream.get("duration_ts", 0)),
        "duration_seconds": float(stream.get("duration", 0.0)),
        "packet_count": len(entries),
        "packet_payload_manifest_sha256": hashlib.sha256(
            ("\n".join(entries) + "\n").encode("utf-8")
        ).hexdigest(),
    }


def verify_final(config: PipelineConfig, path: Path, *, full_decode: bool) -> dict[str, Any]:
    video = verify_hdr_video(config, path, FRAME_COUNT, full_decode=False)
    streams_payload = probe_json(config.ffprobe, ["-show_streams", str(path)])
    streams = streams_payload.get("streams", [])
    if len(streams) != 2 or {stream.get("codec_type") for stream in streams} != {"video", "audio"}:
        raise RuntimeError(f"Final master must contain exactly one video and one audio stream: {path}")
    source_audio = audio_packet_manifest(config, config.reference_mp4)
    final_audio = audio_packet_manifest(config, path)
    if final_audio["packet_count"] != source_audio["packet_count"]:
        raise RuntimeError("Final AAC packet count differs from the reference MP4")
    if (
        final_audio["packet_payload_manifest_sha256"]
        != source_audio["packet_payload_manifest_sha256"]
    ):
        raise RuntimeError("Final AAC packet payloads differ from the reference MP4")
    if full_decode:
        subprocess.run(decode_command(config, path, video_only=False), check=True)
    return {
        "status": "pass",
        "path": str(path),
        "bytes": path.stat().st_size,
        "sha256": sha256_file(path),
        "video": video,
        "audio": final_audio,
        "source_audio": source_audio,
        "audio_packet_payload_copy_verified": True,
        "full_decode": full_decode,
    }


def verify_proxy(config: PipelineConfig, path: Path, *, full_decode: bool) -> dict[str, Any]:
    payload = probe_json(
        config.ffprobe,
        ["-select_streams", "v:0", "-count_packets", "-show_streams", str(path)],
    )
    streams = payload.get("streams", [])
    if len(streams) != 1:
        raise RuntimeError(f"Expected one proxy video stream: {path}")
    stream = streams[0]
    required = {
        "codec_name": "h264",
        "pix_fmt": "yuv420p",
        "width": 1920,
        "height": 1080,
        "color_range": "tv",
        "color_space": "bt709",
        "color_transfer": "bt709",
        "color_primaries": "bt709",
    }
    for key, value in required.items():
        observed = stream.get(key)
        if isinstance(value, int):
            observed = int(observed or 0)
        if observed != value:
            raise RuntimeError(f"Proxy has wrong {key}: {observed!r} != {value!r}")
    packets = int(stream.get("nb_read_packets", 0))
    if packets != FRAME_COUNT:
        raise RuntimeError(f"Proxy packet count is {packets}, expected {FRAME_COUNT}")
    if stream.get("r_frame_rate") != f"{FPS}/1":
        raise RuntimeError(f"Proxy is not native {FPS} fps")
    if full_decode:
        subprocess.run(decode_command(config, path, video_only=False), check=True)
    return {
        "status": "pass",
        "path": str(path),
        "bytes": path.stat().st_size,
        "sha256": sha256_file(path),
        "video_packets": packets,
        "full_decode": full_decode,
        "stream": {key: stream.get(key) for key in required},
    }


def provenance(config: PipelineConfig) -> dict[str, Any]:
    require_file(config.blend, "Blender scene")
    require_file(config.reference_mp4, "reference MP4")
    tools = {
        "blender": {
            "path": str(Path(config.blender).resolve(strict=False)),
            "version": tool_version(config.blender, ["--version"]),
        },
        "ffmpeg": {
            "path": str(Path(config.ffmpeg).resolve(strict=False)),
            "version": tool_version(config.ffmpeg, ["-version"]),
        },
        "ffprobe": {
            "path": str(Path(config.ffprobe).resolve(strict=False)),
            "version": tool_version(config.ffprobe, ["-version"]),
        },
        "python": sys.version,
    }
    return {
        "blend": {
            "path": str(config.blend.resolve()),
            "bytes": config.blend.stat().st_size,
            "sha256": sha256_file(config.blend),
        },
        "reference_mp4": {
            "path": str(config.reference_mp4.resolve()),
            "bytes": config.reference_mp4.stat().st_size,
            "sha256": sha256_file(config.reference_mp4),
            "audio": audio_packet_manifest(config, config.reference_mp4),
        },
        "implementation": {
            "path": str(SCRIPT_PATH),
            "sha256": sha256_file(SCRIPT_PATH),
        },
        "tools": tools,
        "contract": settings_contract(config),
    }


def load_state(config: PipelineConfig, proof: dict[str, Any]) -> dict[str, Any]:
    proof_hash = content_hash(proof)
    if config.state_path.is_file():
        state = json.loads(config.state_path.read_text(encoding="utf-8"))
        if state.get("schema_version") != STATE_SCHEMA_VERSION:
            raise RuntimeError(f"Unsupported state schema: {config.state_path}")
        if state.get("provenance_sha256") != proof_hash or state.get("provenance") != proof:
            raise RuntimeError(
                "Existing state belongs to different inputs/settings. Use a new output root; "
                "the pipeline will not mix stale segments."
            )
        state.setdefault("chunks", {})
        state.setdefault("inflight_exr", {})
        return state
    return {
        "schema_version": STATE_SCHEMA_VERSION,
        "created_at": utc_now(),
        "updated_at": utc_now(),
        "provenance": proof,
        "provenance_sha256": proof_hash,
        "chunks": {},
        "inflight_exr": {},
    }


def write_state(config: PipelineConfig, state: dict[str, Any]) -> None:
    state["updated_at"] = utc_now()
    atomic_write_json(config.state_path, state)


def preflight(config: PipelineConfig, runner: Runner) -> dict[str, Any]:
    if runner.dry_run:
        report = {"status": "dry-run", "contract": settings_contract(config)}
        print(json.dumps(report, indent=2, sort_keys=True))
        return report
    require_file(config.blend, "Blender scene")
    require_file(config.reference_mp4, "reference MP4")
    require_tool(config.blender, "Blender")
    require_tool(config.ffmpeg, "FFmpeg")
    require_tool(config.ffprobe, "FFprobe")
    encoders = capture([config.ffmpeg, "-hide_banner", "-encoders"])
    filters = capture([config.ffmpeg, "-hide_banner", "-filters"])
    for encoder in ("libx265", "libx264"):
        if encoder not in encoders:
            raise RuntimeError(f"FFmpeg encoder is required: {encoder}")
    for filter_name in ("zscale", "tonemap", "geq", "tpad", "setparams"):
        if filter_name not in filters:
            raise RuntimeError(f"FFmpeg filter is required: {filter_name}")
    blender_probe = capture(blender_preflight_command(config))
    if "BLENDER_RENDERER_CONFIGURATION_OK" not in blender_probe:
        raise RuntimeError("Blender renderer preflight did not reach its success marker")
    if config.render_profile == PROFILE_CYCLES_ARCHIVAL:
        device_line = next(
            (
                line
                for line in blender_probe.splitlines()
                if line.startswith("CYCLES_DEVICES=")
            ),
            None,
        )
        if not device_line or ":METAL:1" not in device_line:
            raise RuntimeError("Blender preflight did not enable a Metal Cycles GPU")
    else:
        device_line = next(
            (
                line
                for line in blender_probe.splitlines()
                if line.startswith("EEVEE_BACKEND=")
            ),
            None,
        )
        eevee_line = next(
            (
                line
                for line in blender_probe.splitlines()
                if line.startswith("EEVEE_CONFIG=")
            ),
            None,
        )
        if device_line != "EEVEE_BACKEND=METAL":
            raise RuntimeError("Blender preflight did not select the Metal Eevee backend")
        if (
            not eevee_line
            or f"TAA{config.eevee_taa_samples}:SCREEN:FULL:QUALITY1.0" not in eevee_line
            or "FAST_GI_GLOBAL_ILLUMINATION" not in eevee_line
            or "MOTION_BLUR_1" not in eevee_line
        ):
            raise RuntimeError(f"Blender Eevee ray-trace configuration is incomplete: {eevee_line}")
    audio = audio_packet_manifest(config, config.reference_mp4)
    transaction_bytes = math.ceil(
        RAW_HALF_FLOAT_RGB_FRAME_BYTES * (CHUNK_SIZE + 1) * EXR_TRANSACTION_HEADROOM
    )
    require_free_space(config, transaction_bytes, "largest EXR transaction")
    proof = provenance(config)
    report = {
        "status": "pass",
        "checked_at": utc_now(),
        "contract": settings_contract(config),
        "input": {
            "blend": proof["blend"],
            "reference_mp4": proof["reference_mp4"],
            "reference_audio": audio,
        },
        "tools": proof["tools"],
        "blender_device_probe": device_line,
        "blender_profile_probe": next(
            (
                line
                for line in blender_probe.splitlines()
                if line.startswith("RENDER_PROFILE=")
            ),
            None,
        ),
        "storage": {
            "free_bytes": available_bytes(config.output_root),
            "minimum_free_floor_bytes": int(config.minimum_free_gib * 1024**3),
            "estimated_maximum_exr_transaction_bytes": transaction_bytes,
            "maximum_master_bytes": int(config.maximum_master_gib * 1024**3),
            "full_uncompressed_exr_sequence_bytes": RAW_HALF_FLOAT_RGB_FRAME_BYTES
            * FRAME_COUNT,
        },
        "provenance_sha256": content_hash(proof),
    }
    atomic_write_json(config.preflight_path, report)
    return report


def segment_path(config: PipelineConfig, chunk: RenderChunk) -> Path:
    return config.segments_root / f"segment_{chunk.number:04d}.mp4"


def frame_path(config: PipelineConfig, chunk: RenderChunk) -> Path:
    return config.exr_root / f"chunk_{chunk.number:04d}"


def render_segments(
    config: PipelineConfig,
    runner: Runner,
    *,
    first: int | None,
    last: int | None,
) -> dict[str, Any]:
    selected = select_chunks(first, last)
    if runner.dry_run:
        for chunk in selected:
            frames = frame_path(config, chunk)
            sentinel = config.segments_root / f".segment_{chunk.number:04d}.sentinel-codex.mp4"
            partial = config.segments_root / f".segment_{chunk.number:04d}.partial-codex.mp4"
            runner.run(blender_render_command(config, chunk, frames))
            runner.run(encode_sentinel_command(config, chunk, frames, sentinel))
            runner.run(trim_sentinel_command(config, chunk, sentinel, partial))
        return {"status": "dry-run", "chunks": [chunk.number for chunk in selected]}

    config.output_root.mkdir(parents=True, exist_ok=True)
    config.segments_root.mkdir(parents=True, exist_ok=True)
    config.exr_root.mkdir(parents=True, exist_ok=True)
    config.logs_root.mkdir(parents=True, exist_ok=True)
    proof = provenance(config)
    benchmark_gate: dict[str, Any] | None = None
    if first is None and last is None:
        benchmark_gate = require_benchmark_gate(
            config, expected_provenance_sha256=content_hash(proof)
        )
        print(
            f"BENCHMARK_GATE=PASS:{benchmark_gate['approval_id']}",
            flush=True,
        )
    state = load_state(config, proof)
    write_state(config, state)
    proof_hash = state["provenance_sha256"]
    completed: list[int] = []
    skipped: list[int] = []

    for chunk in selected:
        canonical = segment_path(config, chunk)
        frames = frame_path(config, chunk)
        record = state["chunks"].get(str(chunk.number))
        if canonical.is_file():
            if not record:
                raise RuntimeError(
                    f"Refusing unprovenanced segment adoption: {canonical}. "
                    "Use a new output root or restore its matching state.json."
                )
            verified = verify_hdr_video(
                config, canonical, chunk.frame_count, full_decode=True
            )
            if record.get("provenance_sha256") != proof_hash:
                raise RuntimeError(f"Stale provenance for segment {canonical}")
            if record.get("sha256") != verified["sha256"]:
                raise RuntimeError(f"Segment hash differs from state: {canonical}")
            inflight_removed = (
                state["inflight_exr"].pop(str(chunk.number), None) is not None
            )
            exr_deleted = frames.exists() and not config.keep_exr
            if exr_deleted:
                safe_rmtree(config.output_root, frames)
                state["chunks"][str(chunk.number)]["exr_deleted_after_verification"] = True
            if inflight_removed or exr_deleted:
                write_state(config, state)
            skipped.append(chunk.number)
            print(f"SKIP_VERIFIED_CHUNK={chunk.number:04d}", flush=True)
            continue
        if record:
            print(f"RERENDER_MISSING_RECORDED_SEGMENT={chunk.number:04d}", flush=True)

        exr_report: dict[str, Any] | None = None
        inflight = state["inflight_exr"].get(str(chunk.number))
        if frames.exists():
            if not inflight or inflight.get("provenance_sha256") != proof_hash:
                print(
                    f"RENDER_REPLACE_UNPROVENANCED_EXR_CHUNK={chunk.number:04d}",
                    flush=True,
                )
                safe_rmtree(config.output_root, frames)
                state["inflight_exr"].pop(str(chunk.number), None)
                write_state(config, state)
            else:
                try:
                    exr_report = verify_exr_chunk(config, chunk, frames)
                    if exr_report["manifest_sha256"] != inflight.get(
                        "manifest_sha256"
                    ):
                        raise RuntimeError("EXR manifest hash differs from inflight state")
                    print(f"REUSE_VERIFIED_EXR_CHUNK={chunk.number:04d}", flush=True)
                except Exception as error:
                    print(
                        f"RENDER_REPLACE_INCOMPLETE_EXR_CHUNK={chunk.number:04d} reason={error}",
                        flush=True,
                    )
                    safe_rmtree(config.output_root, frames)
                    state["inflight_exr"].pop(str(chunk.number), None)
                    write_state(config, state)
                    exr_report = None
        if exr_report is None:
            transaction_bytes = math.ceil(
                RAW_HALF_FLOAT_RGB_FRAME_BYTES
                * (chunk.frame_count + 1)
                * EXR_TRANSACTION_HEADROOM
            )
            require_free_space(config, transaction_bytes, f"chunk {chunk.number:04d}")
            frames.mkdir(parents=True, exist_ok=True)
            runner.run(blender_render_command(config, chunk, frames))
            exr_report = verify_exr_chunk(config, chunk, frames)
            state["inflight_exr"][str(chunk.number)] = {
                "start": chunk.start,
                "end": chunk.end,
                "frame_count": chunk.frame_count,
                "manifest_sha256": exr_report["manifest_sha256"],
                "total_bytes": exr_report["total_bytes"],
                "provenance_sha256": proof_hash,
                "completed_at": utc_now(),
            }
            write_state(config, state)

        sentinel = config.segments_root / f".segment_{chunk.number:04d}.sentinel-codex.mp4"
        partial = config.segments_root / f".segment_{chunk.number:04d}.partial-codex.mp4"
        safe_unlink(config.output_root, sentinel)
        safe_unlink(config.output_root, partial)
        runner.run(encode_sentinel_command(config, chunk, frames, sentinel))
        verify_hdr_video(config, sentinel, chunk.frame_count + 1, full_decode=True)
        runner.run(trim_sentinel_command(config, chunk, sentinel, partial))
        partial_report = verify_hdr_video(
            config, partial, chunk.frame_count, full_decode=True
        )
        if canonical.exists():
            raise RuntimeError(f"Refusing to overwrite concurrent segment: {canonical}")
        os.replace(partial, canonical)
        canonical_report = verify_hdr_video(
            config, canonical, chunk.frame_count, full_decode=False
        )
        if canonical_report["sha256"] != partial_report["sha256"]:
            raise RuntimeError(f"Segment changed during atomic promotion: {canonical}")
        safe_unlink(config.output_root, sentinel)

        state["chunks"][str(chunk.number)] = {
            "start": chunk.start,
            "end": chunk.end,
            "frame_count": chunk.frame_count,
            "path": str(canonical),
            "bytes": canonical_report["bytes"],
            "sha256": canonical_report["sha256"],
            "provenance_sha256": proof_hash,
            "exr_manifest_sha256": exr_report["manifest_sha256"],
            "exr_total_bytes": exr_report["total_bytes"],
            "exr_deleted_after_verification": False,
            "completed_at": utc_now(),
        }
        state["inflight_exr"].pop(str(chunk.number), None)
        write_state(config, state)
        if not config.keep_exr:
            safe_rmtree(config.output_root, frames)
            state["chunks"][str(chunk.number)]["exr_deleted_after_verification"] = True
            write_state(config, state)
        completed.append(chunk.number)

    return {
        "status": "pass",
        "completed_chunks": completed,
        "skipped_chunks": skipped,
        "benchmark_gate": benchmark_gate,
        "state": str(config.state_path),
    }


def validated_segments(
    config: PipelineConfig, state: dict[str, Any]
) -> list[Path]:
    expected = render_chunks()
    records = state.get("chunks", {})
    if set(records) != {str(chunk.number) for chunk in expected}:
        missing = sorted(
            chunk.number for chunk in expected if str(chunk.number) not in records
        )
        raise RuntimeError(f"State does not cover all 221 chunks; missing {missing[:12]}")
    result: list[Path] = []
    for chunk in expected:
        path = segment_path(config, chunk)
        record = records[str(chunk.number)]
        report = verify_hdr_video(config, path, chunk.frame_count, full_decode=True)
        if record.get("provenance_sha256") != state["provenance_sha256"]:
            raise RuntimeError(f"Segment has stale provenance: {path}")
        if record.get("sha256") != report["sha256"]:
            raise RuntimeError(f"Segment has stale hash: {path}")
        result.append(path)
    return result


def concat_manifest_text(paths: Iterable[Path]) -> str:
    lines = ["ffconcat version 1.0"]
    for path in paths:
        escaped = str(path.resolve()).replace("'", "'\\''")
        lines.append(f"file '{escaped}'")
    return "\n".join(lines) + "\n"


def finalize(config: PipelineConfig, runner: Runner) -> dict[str, Any]:
    manifest = config.assembly_root / "segments.ffconcat"
    partial = config.final_path.with_name(f".{config.final_path.stem}.partial-codex.mp4")
    if runner.dry_run:
        runner.run(final_mux_command(config, manifest, partial))
        return {"status": "dry-run", "output": str(config.final_path)}
    proof = provenance(config)
    state = load_state(config, proof)
    segments = validated_segments(config, state)
    config.assembly_root.mkdir(parents=True, exist_ok=True)
    config.audit_root.mkdir(parents=True, exist_ok=True)
    atomic_write_text(manifest, concat_manifest_text(segments))
    require_free_space(
        config,
        int(config.maximum_master_gib * 2 * 1024**3),
        "final segment concatenation and atomic master promotion",
    )

    if config.final_path.is_file():
        report = verify_final(config, config.final_path, full_decode=True)
        recorded = state.get("final")
        if recorded and recorded.get("sha256") != report["sha256"]:
            raise RuntimeError("Existing final master differs from state")
        state["final"] = report
        write_state(config, state)
        atomic_write_json(config.final_validation_path, report)
        return report

    safe_unlink(config.output_root, partial)
    runner.run(final_mux_command(config, manifest, partial))
    partial_report = verify_final(config, partial, full_decode=True)
    if config.final_path.exists():
        raise RuntimeError(f"Refusing to overwrite concurrent final master: {config.final_path}")
    os.replace(partial, config.final_path)
    if sha256_file(config.final_path) != partial_report["sha256"]:
        raise RuntimeError("Final master changed during atomic promotion")
    report = dict(partial_report)
    report["path"] = str(config.final_path)
    report["video"] = dict(report["video"])
    report["video"]["path"] = str(config.final_path)
    report["promoted_atomically"] = True
    state["final"] = report
    write_state(config, state)
    atomic_write_json(config.final_validation_path, report)
    return report


def make_proxy(config: PipelineConfig, runner: Runner) -> dict[str, Any]:
    partial = config.proxy_path.with_name(f".{config.proxy_path.stem}.partial-codex.mp4")
    if runner.dry_run:
        runner.run(proxy_command(config, config.final_path, partial))
        return {"status": "dry-run", "proxy": str(config.proxy_path)}
    require_file(config.final_path, "final HDR master")
    verify_final(config, config.final_path, full_decode=False)
    if config.proxy_path.is_file():
        report = verify_proxy(config, config.proxy_path, full_decode=True)
        atomic_write_json(config.proxy_validation_path, report)
        return report
    safe_unlink(config.output_root, partial)
    runner.run(proxy_command(config, config.final_path, partial))
    partial_report = verify_proxy(config, partial, full_decode=True)
    os.replace(partial, config.proxy_path)
    if sha256_file(config.proxy_path) != partial_report["sha256"]:
        raise RuntimeError("Proxy changed during atomic promotion")
    report = dict(partial_report)
    report["path"] = str(config.proxy_path)
    report["promoted_atomically"] = True
    atomic_write_json(config.proxy_validation_path, report)
    return report


def default_benchmark_gate(config: PipelineConfig) -> float:
    if config.render_profile == PROFILE_EEVEE_RAYTRACE:
        return DEFAULT_EEVEE_GATE_SECONDS_PER_FRAME
    return DEFAULT_CYCLES_GATE_SECONDS_PER_FRAME


def benchmark_spec(
    *,
    still_frame: int,
    strip_start: int,
    strip_frames: int,
    maximum_seconds_per_frame: float,
) -> dict[str, Any]:
    strip_end = strip_start + strip_frames - 1
    if not FRAME_START <= still_frame <= FRAME_END:
        raise ValueError(f"Benchmark still frame must be in {FRAME_START}..{FRAME_END}")
    if strip_frames < 2:
        raise ValueError("Benchmark strip must contain at least two frames")
    if not FRAME_START <= strip_start <= strip_end <= FRAME_END:
        raise ValueError(
            f"Benchmark strip {strip_start}..{strip_end} is outside "
            f"{FRAME_START}..{FRAME_END}"
        )
    if maximum_seconds_per_frame <= 0:
        raise ValueError("Benchmark maximum seconds per frame must be positive")
    return {
        "still_frame": still_frame,
        "strip_start": strip_start,
        "strip_end": strip_end,
        "strip_frames": strip_frames,
        "maximum_seconds_per_frame": maximum_seconds_per_frame,
        "resolution": [WIDTH, HEIGHT],
        "fps": FPS,
        "render_profile": None,
        "renderer_samples": None,
        "purpose": (
            "native-4K production-contract render feasibility and visual review; "
            "default frame 17969 is the m104 shared attack/bilateral reveal"
        ),
    }


def benchmark_projection(
    *,
    still_seconds: float,
    strip_seconds: float,
    strip_frames: int,
    same_start_frame: bool,
) -> dict[str, Any]:
    strip_wall_seconds_per_frame = strip_seconds / strip_frames
    cold_start_seconds: float | None = None
    incremental_seconds_per_frame: float | None = None
    chunk_model_seconds: float | None = None
    if same_start_frame and strip_frames > 1 and strip_seconds > still_seconds:
        incremental_seconds_per_frame = (strip_seconds - still_seconds) / (
            strip_frames - 1
        )
        cold_start_seconds = max(0.0, still_seconds - incremental_seconds_per_frame)
        chunk_model_seconds = (
            incremental_seconds_per_frame * FRAME_COUNT
            + cold_start_seconds * len(render_chunks())
        )
    conservative_seconds = strip_wall_seconds_per_frame * FRAME_COUNT
    contingency_seconds = conservative_seconds * 1.15 + 3600.0
    return {
        "method": (
            "strip wall time includes Blender startup, scene load, BVH work, and rendering; "
            "the conservative projection multiplies that amortized wall time by all frames"
        ),
        "strip_wall_seconds_per_frame": strip_wall_seconds_per_frame,
        "cold_start_seconds": cold_start_seconds,
        "incremental_seconds_per_frame": incremental_seconds_per_frame,
        "chunk_model_seconds": chunk_model_seconds,
        "chunk_model_days": chunk_model_seconds / 86_400 if chunk_model_seconds else None,
        "conservative_full_render_seconds": conservative_seconds,
        "conservative_full_render_days": conservative_seconds / 86_400,
        "contingency_15_percent_plus_1h_seconds": contingency_seconds,
        "contingency_15_percent_plus_1h_days": contingency_seconds / 86_400,
    }


def validate_benchmark_report(
    config: PipelineConfig,
    report: dict[str, Any],
    *,
    expected_provenance_sha256: str,
    require_gate_pass: bool,
) -> dict[str, Any]:
    if report.get("status") != "pass":
        raise RuntimeError("Benchmark report itself did not pass")
    if report.get("provenance_sha256") != expected_provenance_sha256:
        raise RuntimeError("Benchmark report belongs to different production provenance")
    lane = Path(report.get("lane", "")).resolve(strict=False)
    ensure_lane_path(config.benchmark_root, lane)
    spec = report.get("spec", {})
    still_chunk = RenderChunk(0, int(spec["still_frame"]), int(spec["still_frame"]))
    strip_chunk = RenderChunk(
        0,
        int(spec["strip_start"]),
        int(spec["strip_end"]),
    )
    still_exr = verify_exr_chunk(config, still_chunk, lane / "still-exr")
    strip_exr = verify_exr_chunk(config, strip_chunk, lane / "strip-exr")
    preview_path = Path(report["outputs"]["sdr_still"]["path"])
    hdr_strip_path = Path(report["outputs"]["hdr_strip"]["path"])
    ensure_lane_path(lane, preview_path)
    ensure_lane_path(lane, hdr_strip_path)
    preview = verify_benchmark_still(config, preview_path)
    hdr_strip = verify_hdr_video(
        config,
        hdr_strip_path,
        strip_chunk.frame_count,
        full_decode=True,
    )
    expected_outputs = report["outputs"]
    comparisons = (
        ("still EXR", still_exr["manifest_sha256"], expected_outputs["still_exr"]["manifest_sha256"]),
        ("strip EXR", strip_exr["manifest_sha256"], expected_outputs["strip_exr"]["manifest_sha256"]),
        ("SDR still", preview["sha256"], expected_outputs["sdr_still"]["sha256"]),
        ("HDR strip", hdr_strip["sha256"], expected_outputs["hdr_strip"]["sha256"]),
    )
    for label, observed, expected in comparisons:
        if observed != expected:
            raise RuntimeError(f"Benchmark {label} hash differs from its report")
    gate = report.get("production_gate", {})
    if require_gate_pass and gate.get("status") != "pass":
        raise RuntimeError(
            "Native-4K benchmark exceeded its feasibility threshold; inspect the report "
            "and revise settings before a full render"
        )
    return {
        "status": "pass",
        "approval_id": report.get("approval_id"),
        "lane": str(lane),
        "production_gate": gate,
    }


def require_benchmark_gate(
    config: PipelineConfig, *, expected_provenance_sha256: str
) -> dict[str, Any]:
    candidates = sorted(
        config.benchmark_root.glob("*/report.json"),
        key=lambda path: path.stat().st_mtime,
        reverse=True,
    )
    failures: list[str] = []
    for report_path in candidates:
        try:
            report = json.loads(report_path.read_text(encoding="utf-8"))
            return validate_benchmark_report(
                config,
                report,
                expected_provenance_sha256=expected_provenance_sha256,
                require_gate_pass=True,
            )
        except (KeyError, OSError, RuntimeError, TypeError, ValueError) as error:
            failures.append(f"{report_path}: {error}")
    detail = f" Latest rejection: {failures[0]}" if failures else ""
    raise RuntimeError(
        "Full 26,412-frame launch requires a current passing native-4K benchmark. "
        f"Run this script's benchmark command first.{detail}"
    )


def benchmark(
    config: PipelineConfig,
    runner: Runner,
    *,
    still_frame: int,
    strip_start: int,
    strip_frames: int,
    maximum_seconds_per_frame: float,
) -> dict[str, Any]:
    spec = benchmark_spec(
        still_frame=still_frame,
        strip_start=strip_start,
        strip_frames=strip_frames,
        maximum_seconds_per_frame=maximum_seconds_per_frame,
    )
    spec["render_profile"] = config.render_profile
    spec["renderer_samples"] = (
        config.eevee_taa_samples
        if config.render_profile == PROFILE_EEVEE_RAYTRACE
        else config.cycles_samples
    )
    still_chunk = RenderChunk(0, still_frame, still_frame)
    strip_chunk = RenderChunk(0, strip_start, int(spec["strip_end"]))

    if runner.dry_run:
        lane = config.benchmark_root / "dry-run"
        still_dir = lane / "still-exr"
        strip_dir = lane / "strip-exr"
        sentinel = lane / ".benchmark-strip.sentinel-codex.mp4"
        partial = lane / ".benchmark-strip.partial-codex.mp4"
        runner.run(blender_render_command(config, still_chunk, still_dir))
        runner.run(
            benchmark_still_command(
                config,
                still_dir / f"frame_{still_frame:04d}.exr",
                lane / "benchmark-still-4k-sdr.png",
            )
        )
        runner.run(blender_render_command(config, strip_chunk, strip_dir))
        runner.run(encode_sentinel_command(config, strip_chunk, strip_dir, sentinel))
        runner.run(trim_sentinel_command(config, strip_chunk, sentinel, partial))
        return {"status": "dry-run", "spec": spec, "lane": str(lane)}

    preflight(config, runner)
    proof = provenance(config)
    proof_hash = content_hash(proof)
    lane_id = content_hash({"provenance_sha256": proof_hash, "spec": spec})[:16]
    lane = config.benchmark_root / lane_id
    still_dir = lane / "still-exr"
    strip_dir = lane / "strip-exr"
    preview = lane / "benchmark-still-4k-sdr.png"
    hdr_strip = lane / "benchmark-strip-4k60-hdr10.mp4"
    checkpoint_path = lane / "checkpoint.json"
    report_path = lane / "report.json"
    lane.mkdir(parents=True, exist_ok=True)

    if report_path.is_file():
        existing_report = json.loads(report_path.read_text(encoding="utf-8"))
        validate_benchmark_report(
            config,
            existing_report,
            expected_provenance_sha256=proof_hash,
            require_gate_pass=False,
        )
        existing_report = dict(existing_report)
        existing_report["reused_verified_report"] = True
        return existing_report

    checkpoint: dict[str, Any]
    if checkpoint_path.is_file():
        checkpoint = json.loads(checkpoint_path.read_text(encoding="utf-8"))
        if (
            checkpoint.get("provenance_sha256") != proof_hash
            or checkpoint.get("spec") != spec
        ):
            raise RuntimeError("Benchmark checkpoint belongs to different inputs/settings")
    else:
        checkpoint = {
            "schema_version": 1,
            "created_at": utc_now(),
            "updated_at": utc_now(),
            "provenance_sha256": proof_hash,
            "spec": spec,
            "phases": {},
        }
        atomic_write_json(checkpoint_path, checkpoint)

    transaction_bytes = math.ceil(
        RAW_HALF_FLOAT_RGB_FRAME_BYTES
        * (strip_frames + 1)
        * EXR_TRANSACTION_HEADROOM
    )
    require_free_space(config, transaction_bytes, "native-4K benchmark")

    def timed_render(
        phase: str, chunk: RenderChunk, directory: Path
    ) -> tuple[float, dict[str, Any]]:
        record = checkpoint["phases"].get(phase)
        if record:
            verification = verify_exr_chunk(config, chunk, directory)
            if verification["manifest_sha256"] != record.get("manifest_sha256"):
                raise RuntimeError(f"Benchmark {phase} EXRs differ from checkpoint")
            return float(record["elapsed_seconds"]), verification
        if directory.exists():
            safe_rmtree(lane, directory)
        directory.mkdir(parents=True)
        started = time.perf_counter()
        runner.run(blender_render_command(config, chunk, directory))
        elapsed = time.perf_counter() - started
        verification = verify_exr_chunk(config, chunk, directory)
        checkpoint["phases"][phase] = {
            "elapsed_seconds": elapsed,
            "manifest_sha256": verification["manifest_sha256"],
            "total_bytes": verification["total_bytes"],
            "completed_at": utc_now(),
        }
        checkpoint["updated_at"] = utc_now()
        atomic_write_json(checkpoint_path, checkpoint)
        return elapsed, verification

    still_seconds, still_exr_report = timed_render("still_render", still_chunk, still_dir)
    preview_record = checkpoint["phases"].get("still_preview")
    if preview_record:
        preview_report = verify_benchmark_still(config, preview)
        if preview_report["sha256"] != preview_record.get("sha256"):
            raise RuntimeError("Benchmark SDR still differs from checkpoint")
    elif preview.exists():
        preview_report = verify_benchmark_still(config, preview)
        checkpoint["phases"]["still_preview"] = {
            "sha256": preview_report["sha256"],
            "bytes": preview_report["bytes"],
            "adopted_after_interrupted_checkpoint": True,
            "completed_at": utc_now(),
        }
        checkpoint["updated_at"] = utc_now()
        atomic_write_json(checkpoint_path, checkpoint)
    else:
        preview_partial = lane / ".benchmark-still.partial-codex.png"
        safe_unlink(lane, preview_partial)
        runner.run(
            benchmark_still_command(
                config,
                still_dir / f"frame_{still_frame:04d}.exr",
                preview_partial,
            )
        )
        preview_report = verify_benchmark_still(config, preview_partial)
        if preview.exists():
            raise RuntimeError(f"Refusing to overwrite benchmark still: {preview}")
        os.replace(preview_partial, preview)
        preview_report = verify_benchmark_still(config, preview)
        checkpoint["phases"]["still_preview"] = {
            "sha256": preview_report["sha256"],
            "bytes": preview_report["bytes"],
            "completed_at": utc_now(),
        }
        checkpoint["updated_at"] = utc_now()
        atomic_write_json(checkpoint_path, checkpoint)

    strip_seconds, strip_exr_report = timed_render("strip_render", strip_chunk, strip_dir)
    encode_record = checkpoint["phases"].get("strip_encode")
    if encode_record:
        hdr_strip_report = verify_hdr_video(
            config, hdr_strip, strip_frames, full_decode=True
        )
        if hdr_strip_report["sha256"] != encode_record.get("sha256"):
            raise RuntimeError("Benchmark HDR strip differs from checkpoint")
        recorded_encode_seconds = encode_record.get("elapsed_seconds")
        encode_seconds = (
            float(recorded_encode_seconds)
            if recorded_encode_seconds is not None
            else 0.0
        )
    elif hdr_strip.exists():
        hdr_strip_report = verify_hdr_video(
            config, hdr_strip, strip_frames, full_decode=True
        )
        encode_seconds = 0.0
        checkpoint["phases"]["strip_encode"] = {
            "elapsed_seconds": None,
            "sha256": hdr_strip_report["sha256"],
            "bytes": hdr_strip_report["bytes"],
            "adopted_after_interrupted_checkpoint": True,
            "completed_at": utc_now(),
        }
        checkpoint["updated_at"] = utc_now()
        atomic_write_json(checkpoint_path, checkpoint)
    else:
        sentinel = lane / ".benchmark-strip.sentinel-codex.mp4"
        partial = lane / ".benchmark-strip.partial-codex.mp4"
        safe_unlink(lane, sentinel)
        safe_unlink(lane, partial)
        started = time.perf_counter()
        runner.run(encode_sentinel_command(config, strip_chunk, strip_dir, sentinel))
        verify_hdr_video(config, sentinel, strip_frames + 1, full_decode=True)
        runner.run(trim_sentinel_command(config, strip_chunk, sentinel, partial))
        partial_report = verify_hdr_video(
            config, partial, strip_frames, full_decode=True
        )
        encode_seconds = time.perf_counter() - started
        os.replace(partial, hdr_strip)
        hdr_strip_report = verify_hdr_video(
            config, hdr_strip, strip_frames, full_decode=True
        )
        if hdr_strip_report["sha256"] != partial_report["sha256"]:
            raise RuntimeError("Benchmark HDR strip changed during atomic promotion")
        safe_unlink(lane, sentinel)
        checkpoint["phases"]["strip_encode"] = {
            "elapsed_seconds": encode_seconds,
            "sha256": hdr_strip_report["sha256"],
            "bytes": hdr_strip_report["bytes"],
            "completed_at": utc_now(),
        }
        checkpoint["updated_at"] = utc_now()
        atomic_write_json(checkpoint_path, checkpoint)

    projection = benchmark_projection(
        still_seconds=still_seconds,
        strip_seconds=strip_seconds,
        strip_frames=strip_frames,
        same_start_frame=still_frame == strip_start,
    )
    gate_pass = (
        projection["strip_wall_seconds_per_frame"] <= maximum_seconds_per_frame
    )
    approval_id = content_hash(
        {
            "lane_id": lane_id,
            "still_sha256": preview_report["sha256"],
            "strip_sha256": hdr_strip_report["sha256"],
            "strip_wall_seconds_per_frame": projection[
                "strip_wall_seconds_per_frame"
            ],
        }
    )[:16]
    report = {
        "status": "pass",
        "completed_at": utc_now(),
        "approval_id": approval_id,
        "lane": str(lane),
        "provenance_sha256": proof_hash,
        "spec": spec,
        "timing": {
            "still_render_wall_seconds": still_seconds,
            "strip_render_wall_seconds": strip_seconds,
            "strip_encode_and_verify_wall_seconds": encode_seconds,
            "timings_include_blender_startup_scene_load_and_bvh": True,
        },
        "projection": projection,
        "production_gate": {
            "status": "pass" if gate_pass else "fail",
            "measured_seconds_per_frame": projection[
                "strip_wall_seconds_per_frame"
            ],
            "maximum_seconds_per_frame": maximum_seconds_per_frame,
            "manual_visual_review_required": True,
            "instruction": (
                "Review both the SDR still and HDR10 strip before launching all chunks."
            ),
        },
        "outputs": {
            "still_exr": {
                **still_exr_report,
                "directory": str(still_dir),
            },
            "strip_exr": {
                **strip_exr_report,
                "directory": str(strip_dir),
            },
            "sdr_still": preview_report,
            "hdr_strip": hdr_strip_report,
        },
    }
    atomic_write_json(report_path, report)
    print(f"BENCHMARK_REPORT={report_path}", flush=True)
    print(f"BENCHMARK_APPROVAL_ID={approval_id}", flush=True)
    return report


def remote_identity(
    config: PipelineConfig, runner: Runner, remote_path: Path
) -> tuple[int, str] | None:
    quoted = shlex.quote(str(remote_path))
    command = (
        f"if [ -f {quoted} ]; then "
        f"stat -f '%z' {quoted}; shasum -a 256 {quoted} | awk '{{print $1}}'; "
        "else echo MISSING; fi"
    )
    completed = runner.run(
        [config.ssh, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", config.nomad_host, command],
        capture=True,
    )
    if runner.dry_run:
        return None
    lines = [line.strip() for line in completed.stdout.splitlines() if line.strip()]
    if lines == ["MISSING"]:
        return None
    if len(lines) != 2:
        raise RuntimeError(f"Unexpected remote identity response: {lines}")
    return int(lines[0]), lines[1]


def deliver(config: PipelineConfig, runner: Runner) -> dict[str, Any]:
    source = config.final_path
    partial = config.nomad_path.with_name(f".{config.nomad_path.name}.partial-codex")
    local_size = source.stat().st_size if source.is_file() else 0
    local_sha = sha256_file(source) if source.is_file() else "DRY_RUN_SHA256"
    if not runner.dry_run:
        verify_final(config, source, full_decode=False)
        existing = remote_identity(config, runner, config.nomad_path)
        if existing:
            if existing == (local_size, local_sha):
                report = {
                    "status": "pass",
                    "already_delivered": True,
                    "source": str(source),
                    "destination": f"{config.nomad_host}:{config.nomad_path}",
                    "bytes": local_size,
                    "sha256": local_sha,
                }
                atomic_write_json(config.delivery_report_path, report)
                return report
            raise RuntimeError("Nomad destination exists with different size/hash; refusing overwrite")

        remote_parent = shlex.quote(str(config.nomad_path.parent))
        free_result = runner.run(
            [
                config.ssh,
                "-o",
                "BatchMode=yes",
                "-o",
                "ConnectTimeout=10",
                config.nomad_host,
                f"df -Pk {remote_parent} | tail -1 | awk '{{print $4}}'",
            ],
            capture=True,
        )
        free_kib = int(free_result.stdout.strip())
        required_kib = math.ceil(
            (local_size + config.remote_reserve_gib * 1024**3) / 1024
        )
        if free_kib < required_kib:
            raise RuntimeError(
                f"Nomad has {free_kib / 1024**2:.2f} GiB free; "
                f"requires {required_kib / 1024**2:.2f} GiB"
            )

    runner.run(
        [
            config.rsync,
            "-a",
            "--partial",
            str(source),
            f"{config.nomad_host}:{partial}",
        ]
    )
    if runner.dry_run:
        runner.run(
            [config.ssh, config.nomad_host, f"mv {shlex.quote(str(partial))} {shlex.quote(str(config.nomad_path))}"]
        )
        return {"status": "dry-run", "destination": f"{config.nomad_host}:{config.nomad_path}"}
    uploaded = remote_identity(config, runner, partial)
    if uploaded != (local_size, local_sha):
        raise RuntimeError("Nomad partial failed size/SHA-256 verification")
    source_q = shlex.quote(str(partial))
    destination_q = shlex.quote(str(config.nomad_path))
    runner.run(
        [
            config.ssh,
            "-o",
            "BatchMode=yes",
            config.nomad_host,
            f"set -e; test ! -e {destination_q}; mv {source_q} {destination_q}",
        ]
    )
    delivered = remote_identity(config, runner, config.nomad_path)
    if delivered != (local_size, local_sha):
        raise RuntimeError("Nomad final failed atomic-delivery verification")
    report = {
        "status": "pass",
        "already_delivered": False,
        "source": str(source),
        "destination": f"{config.nomad_host}:{config.nomad_path}",
        "bytes": local_size,
        "sha256": local_sha,
        "atomic_rename_verified": True,
        "verified_at": utc_now(),
    }
    atomic_write_json(config.delivery_report_path, report)
    return report


def plan(config: PipelineConfig) -> dict[str, Any]:
    chunks = render_chunks()
    raw_full = RAW_HALF_FLOAT_RGB_FRAME_BYTES * FRAME_COUNT
    maximum_transaction = math.ceil(
        RAW_HALF_FLOAT_RGB_FRAME_BYTES
        * (CHUNK_SIZE + 1)
        * EXR_TRANSACTION_HEADROOM
    )
    payload = {
        "status": "ready-to-preflight",
        "contract": settings_contract(config),
        "inputs": {
            "blend": str(config.blend),
            "reference_mp4": str(config.reference_mp4),
        },
        "outputs": {
            "root": str(config.output_root),
            "master": str(config.final_path),
            "proxy": str(config.proxy_path),
            "nomad": f"{config.nomad_host}:{config.nomad_path}",
        },
        "storage": {
            "raw_half_float_rgb_frame_bytes": RAW_HALF_FLOAT_RGB_FRAME_BYTES,
            "full_uncompressed_exr_sequence_bytes": raw_full,
            "estimated_maximum_transaction_bytes": maximum_transaction,
            "minimum_free_floor_bytes": int(config.minimum_free_gib * 1024**3),
            "maximum_master_bytes": int(config.maximum_master_gib * 1024**3),
        },
        "chunk_summary": {
            "count": len(chunks),
            "first": asdict(chunks[0]),
            "last": asdict(chunks[-1]),
        },
        "hdr_filter": hdr_conversion_filter(config),
        "proxy_filter": proxy_filter(),
        "benchmark_still_filter": benchmark_still_filter(config),
        "x265_params": x265_parameters(),
        "production_sequence": [
            "preflight",
            "benchmark and manual review of the still/HDR strip",
            "render-segments",
            "finalize",
            "verify",
            "proxy",
            "deliver (optional)",
        ],
    }
    print(json.dumps(payload, indent=2, sort_keys=True))
    return payload


def self_test() -> dict[str, Any]:
    chunks = render_chunks()
    assert len(chunks) == 221
    assert chunks[0] == RenderChunk(1, 1, 120)
    assert chunks[-1] == RenderChunk(221, 26_401, 26_412)
    assert FRAME_TICKS == 800
    assert TOTAL_TICKS == 21_129_600
    assert EXPECTED_DURATION_SECONDS == 440.2
    assert "smpte2084" in x265_parameters()
    assert "max-cll=1000,400" in x265_parameters()
    benchmark_test_spec = benchmark_spec(
        still_frame=DEFAULT_BENCHMARK_FRAME,
        strip_start=DEFAULT_BENCHMARK_FRAME,
        strip_frames=DEFAULT_BENCHMARK_STRIP_FRAMES,
        maximum_seconds_per_frame=60.0,
    )
    assert benchmark_test_spec["strip_end"] == 17_980
    projection = benchmark_projection(
        still_seconds=12.0,
        strip_seconds=45.0,
        strip_frames=12,
        same_start_frame=True,
    )
    assert projection["strip_wall_seconds_per_frame"] == 3.75
    assert projection["incremental_seconds_per_frame"] == 3.0
    eevee_config = config_from_args(
        build_parser().parse_args(
            ["plan", "--profile", PROFILE_EEVEE_RAYTRACE, "--eevee-taa-samples", "8"]
        )
    )
    eevee_setup = blender_renderer_setup(eevee_config)
    assert "s.render.engine = 'BLENDER_EEVEE'" in eevee_setup
    assert "e.taa_render_samples = 8" in eevee_setup
    assert "rt.resolution_scale = '1'" in eevee_setup
    assert "rt.screen_trace_quality = 1.0" in eevee_setup
    assert "e.fast_gi_method = 'GLOBAL_ILLUMINATION'" in eevee_setup
    assert settings_contract(eevee_config)["eevee"]["active"] is True
    cycles_config = config_from_args(
        build_parser().parse_args(["plan", "--profile", PROFILE_CYCLES_ARCHIVAL])
    )
    assert "s.render.engine = 'CYCLES'" in blender_renderer_setup(cycles_config)
    assert settings_contract(cycles_config)["cycles"]["active"] is True
    with tempfile.TemporaryDirectory(prefix="flashlights-hdr-self-test-") as temporary:
        root = Path(temporary)
        json_path = root / "state.json"
        atomic_write_json(json_path, {"ok": True, "chunks": len(chunks)})
        assert json.loads(json_path.read_text(encoding="utf-8"))["ok"] is True
        nested = root / "lane" / "chunk"
        nested.mkdir(parents=True)
        (nested / "scratch").write_bytes(b"test")
        safe_rmtree(root / "lane", nested)
        assert not nested.exists()
        try:
            safe_rmtree(root / "lane", root)
        except RuntimeError:
            pass
        else:
            raise AssertionError("Lane-bound cleanup guard did not fail closed")
    report = {
        "status": "pass",
        "tests": [
            "fixed 4K60 frame/timing contract",
            "221-chunk partition",
            "HDR10 x265 metadata contract",
            "native-4K still/strip benchmark bounds and projection",
            "Eevee ray-trace TAA8/Fast GI production profile",
            "Cycles archival profile",
            "atomic JSON write",
            "lane-bound cleanup guard",
        ],
    }
    print(json.dumps(report, indent=2, sort_keys=True))
    return report


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  %(prog)s self-test
  %(prog)s plan --profile eevee-raytrace
  %(prog)s preflight --profile eevee-raytrace
  %(prog)s benchmark --profile eevee-raytrace --eevee-taa-samples 8
  %(prog)s render-segments --first-chunk 1 --last-chunk 1 --dry-run
  caffeinate -dimsu -- %(prog)s render-segments --profile eevee-raytrace
  %(prog)s benchmark --profile cycles-archival --output-root /path/to/archival-lane
  %(prog)s finalize
  %(prog)s verify
  %(prog)s proxy
  %(prog)s deliver
  %(prog)s run --deliver-after-run

The production blend is intentionally an overridable input. State refuses to
mix segments if the blend, reference MP4, script, tools, or render contract
changes. Use a new --output-root for a revised production contract.
""",
    )
    parser.add_argument(
        "command",
        choices=(
            "self-test",
            "plan",
            "preflight",
            "benchmark",
            "render-segments",
            "finalize",
            "verify",
            "proxy",
            "deliver",
            "run",
        ),
    )
    parser.add_argument(
        "--blend",
        type=Path,
        default=BLENDER_ROOT
        / "Scenes"
        / "Private"
        / "FlashlightsInTheDark_V36_Full3D_4K60HDR.blend",
    )
    parser.add_argument(
        "--reference-mp4",
        type=Path,
        default=BLENDER_ROOT
        / "References"
        / "FlashlightsInTheDark_v36_Roster59_30Primary6Reserve_M104Redistribution_NormalPrimer_WithLyrics_2026-08-31.mp4",
    )
    parser.add_argument(
        "--output-root",
        type=Path,
        default=BLENDER_ROOT / "Renders" / "V36-3D-4K60-HDR",
    )
    parser.add_argument(
        "--scene-name",
        default="V36_Full_3D_Production",
        help="Blender scene name (default: V36_Full_3D_Production)",
    )
    parser.add_argument("--blender", default="/opt/homebrew/bin/blender")
    parser.add_argument("--ffmpeg", default="/opt/homebrew/bin/ffmpeg")
    parser.add_argument("--ffprobe", default="/opt/homebrew/bin/ffprobe")
    parser.add_argument("--rsync", default="rsync")
    parser.add_argument("--ssh", default="ssh")
    parser.add_argument(
        "--profile",
        choices=RENDER_PROFILES,
        default=os.environ.get("FLASHLIGHTS_RENDER_PROFILE", DEFAULT_RENDER_PROFILE),
        help=(
            "Renderer profile; can also be set with FLASHLIGHTS_RENDER_PROFILE "
            f"(default: {DEFAULT_RENDER_PROFILE})"
        ),
    )
    parser.add_argument(
        "--eevee-taa-samples",
        type=int,
        choices=(4, 8),
        default=int(
            os.environ.get(
                "FLASHLIGHTS_EEVEE_TAA_SAMPLES", str(DEFAULT_EEVEE_TAA_SAMPLES)
            )
        ),
        help=(
            "Eevee production render samples; TAA4 or TAA8. Can also be set with "
            "FLASHLIGHTS_EEVEE_TAA_SAMPLES"
        ),
    )
    parser.add_argument("--cycles-samples", type=int, default=128)
    parser.add_argument("--adaptive-min-samples", type=int, default=32)
    parser.add_argument("--adaptive-threshold", type=float, default=0.005)
    parser.add_argument(
        "--cycles-use-cpu",
        action="store_true",
        help="Enable the CPU alongside Metal; benchmark before using this",
    )
    parser.add_argument(
        "--input-primaries",
        choices=("bt709", "bt2020"),
        default="bt709",
        help="Linear OpenEXR working primaries; default Blender is bt709",
    )
    parser.add_argument("--exr-codec", choices=("ZIP", "PIZ"), default="ZIP")
    parser.add_argument("--x265-preset", default="veryfast")
    parser.add_argument("--x265-crf", type=int, default=12)
    parser.add_argument("--minimum-free-gib", type=float, default=100.0)
    parser.add_argument("--maximum-master-gib", type=float, default=20.0)
    parser.add_argument("--keep-exr", action="store_true")
    parser.add_argument("--first-chunk", type=int)
    parser.add_argument("--last-chunk", type=int)
    parser.add_argument(
        "--benchmark-still-frame",
        type=int,
        default=DEFAULT_BENCHMARK_FRAME,
        help="Representative native-4K still frame (default: m104 bilateral reveal)",
    )
    parser.add_argument(
        "--benchmark-strip-start",
        type=int,
        default=DEFAULT_BENCHMARK_FRAME,
        help="First frame of the native-4K timing strip",
    )
    parser.add_argument(
        "--benchmark-strip-frames",
        type=int,
        default=DEFAULT_BENCHMARK_STRIP_FRAMES,
        help="Native-4K timing strip length; minimum two frames",
    )
    parser.add_argument(
        "--benchmark-max-seconds-per-frame",
        type=float,
        help=(
            "Feasibility gate for measured strip wall seconds/frame; profile-specific "
            "default when omitted"
        ),
    )
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--nomad-host", default="JDNelson@100.66.9.83")
    parser.add_argument(
        "--nomad-path",
        type=Path,
        default=Path("/Users/JDNelson") / DEFAULT_FINAL_NAME,
    )
    parser.add_argument("--remote-reserve-gib", type=float, default=4.0)
    parser.add_argument(
        "--deliver-after-run",
        action="store_true",
        help="After run passes all local stages, atomically deliver to Nomad",
    )
    return parser


def config_from_args(args: argparse.Namespace) -> PipelineConfig:
    if args.cycles_samples <= 0 or args.adaptive_min_samples <= 0:
        raise ValueError("Cycles sample counts must be positive")
    if args.eevee_taa_samples not in (4, 8):
        raise ValueError("Eevee production samples must be TAA4 or TAA8")
    if not (0.0 < args.adaptive_threshold <= 1.0):
        raise ValueError("Adaptive threshold must be in (0, 1]")
    if args.minimum_free_gib < 0 or args.maximum_master_gib <= 0:
        raise ValueError("Storage limits are invalid")
    return PipelineConfig(
        blend=args.blend.expanduser().resolve(strict=False),
        reference_mp4=args.reference_mp4.expanduser().resolve(strict=False),
        output_root=args.output_root.expanduser().resolve(strict=False),
        scene_name=args.scene_name,
        blender=args.blender,
        ffmpeg=args.ffmpeg,
        ffprobe=args.ffprobe,
        rsync=args.rsync,
        ssh=args.ssh,
        render_profile=args.profile,
        eevee_taa_samples=args.eevee_taa_samples,
        cycles_samples=args.cycles_samples,
        adaptive_min_samples=args.adaptive_min_samples,
        adaptive_threshold=args.adaptive_threshold,
        use_cycles_cpu=args.cycles_use_cpu,
        input_primaries=args.input_primaries,
        exr_codec=args.exr_codec,
        x265_preset=args.x265_preset,
        x265_crf=args.x265_crf,
        minimum_free_gib=args.minimum_free_gib,
        maximum_master_gib=args.maximum_master_gib,
        keep_exr=args.keep_exr,
        nomad_host=args.nomad_host,
        nomad_path=args.nomad_path,
        remote_reserve_gib=args.remote_reserve_gib,
    )


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.command == "self-test":
        self_test()
        return 0
    config = config_from_args(args)
    runner = Runner(dry_run=args.dry_run)
    if args.command == "plan":
        plan(config)
    elif args.command == "preflight":
        print(json.dumps(preflight(config, runner), indent=2, sort_keys=True))
    elif args.command == "benchmark":
        print(
            json.dumps(
                benchmark(
                    config,
                    runner,
                    still_frame=args.benchmark_still_frame,
                    strip_start=args.benchmark_strip_start,
                    strip_frames=args.benchmark_strip_frames,
                    maximum_seconds_per_frame=(
                        args.benchmark_max_seconds_per_frame
                        if args.benchmark_max_seconds_per_frame is not None
                        else default_benchmark_gate(config)
                    ),
                ),
                indent=2,
                sort_keys=True,
            )
        )
    elif args.command == "render-segments":
        print(
            json.dumps(
                render_segments(
                    config,
                    runner,
                    first=args.first_chunk,
                    last=args.last_chunk,
                ),
                indent=2,
                sort_keys=True,
            )
        )
    elif args.command == "finalize":
        print(json.dumps(finalize(config, runner), indent=2, sort_keys=True))
    elif args.command == "verify":
        if runner.dry_run:
            runner.run(decode_command(config, config.final_path, video_only=False))
        else:
            report = verify_final(config, config.final_path, full_decode=True)
            atomic_write_json(config.final_validation_path, report)
            print(json.dumps(report, indent=2, sort_keys=True))
    elif args.command == "proxy":
        print(json.dumps(make_proxy(config, runner), indent=2, sort_keys=True))
    elif args.command == "deliver":
        print(json.dumps(deliver(config, runner), indent=2, sort_keys=True))
    elif args.command == "run":
        preflight(config, runner)
        render_segments(
            config,
            runner,
            first=args.first_chunk,
            last=args.last_chunk,
        )
        if args.first_chunk or args.last_chunk:
            raise RuntimeError("A bounded run stops after rendering; finalize requires all chunks")
        finalize(config, runner)
        make_proxy(config, runner)
        if args.deliver_after_run:
            deliver(config, runner)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as error:
        print(f"ERROR: {error}", file=sys.stderr, flush=True)
        raise SystemExit(1)
