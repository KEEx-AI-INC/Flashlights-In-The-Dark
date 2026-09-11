#!/usr/bin/env python3
"""Isolated Round 2 launcher for the V36 native-4K60 HDR10 pipeline.

This launcher preserves the frozen V1 pipeline source byte-for-byte while
selecting distinct Round 2 scene, state, output, and Nomad-delivery defaults.
Its own SHA-256 is added to render provenance alongside the core pipeline SHA,
so edits to either implementation fail closed against existing Round 2 state.
The Round 2 Eevee contract also reserves Blender's supported 2 GB maximum
virtual-shadow pool so all phone-light shadows fit without silent eviction.

All core commands remain available. For example::

    python3 render_v36_round2_3d_hdr_pipeline.py self-test
    python3 render_v36_round2_3d_hdr_pipeline.py plan
    python3 render_v36_round2_3d_hdr_pipeline.py benchmark \
        --profile eevee-raytrace --eevee-taa-samples 8
    python3 render_v36_round2_3d_hdr_pipeline.py run \
        --deliver-after-run --profile eevee-raytrace --eevee-taa-samples 8

Explicit ``--blend``, ``--scene-name``, ``--output-root``, and
``--nomad-path`` options can override the Round 2 defaults, but validation
refuses every V1 target and any output root that overlaps the V1 render tree.
"""

from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys
from typing import Any, Sequence

import render_v36_3d_hdr_pipeline as core


SCRIPT_PATH = Path(__file__).resolve()
LANE_ID = "round2"

ROUND2_BLEND = (
    core.BLENDER_ROOT
    / "Scenes"
    / "Private"
    / "FlashlightsInTheDark_V36_Full3D_Round2_4K60HDR.blend"
)
ROUND2_SCENE_NAME = "V36_Full_3D_Round2"
ROUND2_OUTPUT_ROOT = core.BLENDER_ROOT / "Renders" / "V36-3D-Round2-4K60-HDR"
ROUND2_FINAL_NAME = "FlashlightsInTheDark_v36_3D_Round2_4K60_HDR10.mp4"
ROUND2_PROXY_NAME = (
    "FlashlightsInTheDark_v36_3D_Round2_1080p60_SDR_Review.mp4"
)
ROUND2_NOMAD_PATH = Path("/Users/JDNelson") / ROUND2_FINAL_NAME
ROUND2_EEVEE_SHADOW_POOL_SIZE_MB = 2048

V1_BLEND = (
    core.BLENDER_ROOT
    / "Scenes"
    / "Private"
    / "FlashlightsInTheDark_V36_Full3D_4K60HDR.blend"
)
V1_SCENE_NAME = "V36_Full_3D_Production"
V1_OUTPUT_ROOT = core.BLENDER_ROOT / "Renders" / "V36-3D-4K60-HDR"
V1_NOMAD_PATH = Path("/Users/JDNelson") / core.DEFAULT_FINAL_NAME

_CORE_PROVENANCE = core.provenance
_CORE_CONFIG_FROM_ARGS = core.config_from_args
_CORE_RENDERER_SETUP = core.blender_renderer_setup
_CORE_SETTINGS_CONTRACT = core.settings_contract


def paths_overlap(first: Path, second: Path) -> bool:
    first_resolved = first.resolve(strict=False)
    second_resolved = second.resolve(strict=False)
    return (
        first_resolved == second_resolved
        or first_resolved.is_relative_to(second_resolved)
        or second_resolved.is_relative_to(first_resolved)
    )


def validate_round2_config(config: core.PipelineConfig) -> core.PipelineConfig:
    if config.blend == V1_BLEND.resolve(strict=False):
        raise ValueError("Round 2 refuses the V1 Blender scene file")
    if config.scene_name == V1_SCENE_NAME:
        raise ValueError("Round 2 refuses the V1 Blender scene name")
    if paths_overlap(config.output_root, V1_OUTPUT_ROOT):
        raise ValueError("Round 2 output root must be disjoint from the V1 render root")
    if config.nomad_path == V1_NOMAD_PATH:
        raise ValueError("Round 2 refuses the V1 Nomad destination")
    if (
        not config.nomad_path.is_absolute()
        or config.nomad_path.suffix.lower() != ".mp4"
    ):
        raise ValueError("Round 2 Nomad destination must be an absolute .mp4 path")
    if config.final_path.name != ROUND2_FINAL_NAME:
        raise ValueError("Round 2 HDR master name is not isolated from V1")
    if config.proxy_path.name != ROUND2_PROXY_NAME:
        raise ValueError("Round 2 SDR proxy name is not isolated from V1")
    return config


def round2_config_from_args(args: Any) -> core.PipelineConfig:
    return validate_round2_config(_CORE_CONFIG_FROM_ARGS(args))


def round2_settings_contract(config: core.PipelineConfig) -> dict[str, Any]:
    contract = _CORE_SETTINGS_CONTRACT(config)
    if config.render_profile == core.PROFILE_EEVEE_RAYTRACE:
        contract["eevee"]["shadow_pool"] = {
            "size_mb": ROUND2_EEVEE_SHADOW_POOL_SIZE_MB,
            "rna_value": str(ROUND2_EEVEE_SHADOW_POOL_SIZE_MB),
            "resolution_scale": 1.0,
            "quality_policy": "maximum supported pool; preserve full shadow resolution",
        }
    return contract


def round2_renderer_setup(config: core.PipelineConfig) -> str:
    setup = _CORE_RENDERER_SETUP(config)
    if config.render_profile != core.PROFILE_EEVEE_RAYTRACE:
        return setup
    needle = "e = s.eevee\n"
    if setup.count(needle) != 1:
        raise RuntimeError("Round 2 could not locate the Eevee setup insertion point")
    shadow_pool_value = str(ROUND2_EEVEE_SHADOW_POOL_SIZE_MB)
    shadow_setup = (
        "shadow_pool_prop = e.bl_rna.properties['shadow_pool_size']\n"
        f"required_shadow_pool = {shadow_pool_value!r}\n"
        "supported_shadow_pools = {item.identifier for item in shadow_pool_prop.enum_items}\n"
        "if required_shadow_pool not in supported_shadow_pools:\n"
        "    raise RuntimeError(f'Required Eevee shadow pool is unavailable: {required_shadow_pool} MB; supported={sorted(supported_shadow_pools)}')\n"
        "e.shadow_pool_size = required_shadow_pool\n"
        "if e.shadow_pool_size != required_shadow_pool:\n"
        "    raise RuntimeError(f'Eevee shadow pool assignment did not stick: {e.shadow_pool_size} != {required_shadow_pool}')\n"
        "if e.shadow_resolution_scale != 1.0:\n"
        "    raise RuntimeError(f'Round 2 requires full shadow resolution, got {e.shadow_resolution_scale}')\n"
        "print(f'EEVEE_SHADOW_POOL_MB={e.shadow_pool_size}:RESOLUTION_SCALE={e.shadow_resolution_scale}', flush=True)\n"
    )
    return setup.replace(needle, needle + shadow_setup, 1)


def production_lane_contract(config: core.PipelineConfig) -> dict[str, Any]:
    return {
        "id": LANE_ID,
        "launcher": {
            "path": str(SCRIPT_PATH),
            "sha256": core.sha256_file(SCRIPT_PATH),
        },
        "output_root": str(config.output_root),
        "master_name": ROUND2_FINAL_NAME,
        "proxy_name": ROUND2_PROXY_NAME,
        "eevee_shadow_pool_size_mb": ROUND2_EEVEE_SHADOW_POOL_SIZE_MB,
    }


def round2_provenance(config: core.PipelineConfig) -> dict[str, Any]:
    proof = _CORE_PROVENANCE(config)
    proof["production_lane"] = production_lane_contract(config)
    return proof


def activate_round2_contract() -> None:
    core.DEFAULT_FINAL_NAME = ROUND2_FINAL_NAME
    core.DEFAULT_PROXY_NAME = ROUND2_PROXY_NAME
    core.config_from_args = round2_config_from_args
    core.provenance = round2_provenance
    core.blender_renderer_setup = round2_renderer_setup
    core.settings_contract = round2_settings_contract


def with_round2_defaults(argv: Sequence[str]) -> list[str]:
    if not argv or argv[0] in ("-h", "--help"):
        return list(argv)
    return [
        argv[0],
        "--blend",
        str(ROUND2_BLEND),
        "--scene-name",
        ROUND2_SCENE_NAME,
        "--output-root",
        str(ROUND2_OUTPUT_ROOT),
        "--nomad-path",
        str(ROUND2_NOMAD_PATH),
        *argv[1:],
    ]


def self_test() -> dict[str, Any]:
    core.self_test()
    activate_round2_contract()
    parser = core.build_parser()
    config = round2_config_from_args(
        parser.parse_args(with_round2_defaults(["plan"]))
    )
    assert config.blend == ROUND2_BLEND.resolve(strict=False)
    assert config.scene_name == ROUND2_SCENE_NAME
    assert config.output_root == ROUND2_OUTPUT_ROOT.resolve(strict=False)
    assert config.final_path == config.output_root / ROUND2_FINAL_NAME
    assert config.proxy_path == config.output_root / ROUND2_PROXY_NAME
    assert config.nomad_path == ROUND2_NOMAD_PATH
    lane_contract = production_lane_contract(config)
    assert core.provenance is round2_provenance
    assert lane_contract["id"] == LANE_ID
    assert lane_contract["launcher"]["sha256"] == core.sha256_file(SCRIPT_PATH)
    assert (
        lane_contract["eevee_shadow_pool_size_mb"]
        == ROUND2_EEVEE_SHADOW_POOL_SIZE_MB
    )
    renderer_setup = round2_renderer_setup(config)
    assert "e.shadow_pool_size = required_shadow_pool" in renderer_setup
    assert "EEVEE_SHADOW_POOL_MB=" in renderer_setup
    assert round2_settings_contract(config)["eevee"]["shadow_pool"] == {
        "size_mb": ROUND2_EEVEE_SHADOW_POOL_SIZE_MB,
        "rna_value": str(ROUND2_EEVEE_SHADOW_POOL_SIZE_MB),
        "resolution_scale": 1.0,
        "quality_policy": "maximum supported pool; preserve full shadow resolution",
    }

    rejected_v1_targets = 0
    for override in (
        ["--blend", str(V1_BLEND)],
        ["--scene-name", V1_SCENE_NAME],
        ["--output-root", str(V1_OUTPUT_ROOT)],
        ["--output-root", str(V1_OUTPUT_ROOT / "nested")],
        ["--nomad-path", str(V1_NOMAD_PATH)],
        ["--nomad-path", "relative-round2.mp4"],
    ):
        try:
            round2_config_from_args(
                parser.parse_args(with_round2_defaults(["plan", *override]))
            )
        except ValueError:
            rejected_v1_targets += 1
        else:
            raise AssertionError(
                f"Round 2 isolation guard accepted V1 target: {override}"
            )

    report = {
        "status": "pass",
        "lane": LANE_ID,
        "tests": [
            "frozen V1 core pipeline self-test",
            "Round 2 scene/output/delivery defaults",
            "distinct Round 2 master and proxy names",
            f"{rejected_v1_targets} V1-target isolation guards",
            "core-plus-launcher provenance binding",
            "2 GB Eevee shadow-pool RNA support and assignment guard",
            "full-resolution shadow-quality guard",
        ],
    }
    print(json.dumps(report, indent=2, sort_keys=True))
    return report


def main(argv: Sequence[str] | None = None) -> int:
    requested = list(sys.argv[1:] if argv is None else argv)
    if requested and requested[0] == "self-test":
        self_test()
        return 0
    activate_round2_contract()
    return core.main(with_round2_defaults(requested))


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as error:
        print(f"ERROR: {error}", file=sys.stderr, flush=True)
        raise SystemExit(1)
