#!/usr/bin/env python3
"""Export the committed V36 public light design as Blender keyframe data.

This is a privacy-safe, review-only bridge.  It samples the same public MVP
timeline, anonymous route topology, strict note gates, and deterministic
decorative engine used by ``render_v36_mvp_public_video.py``.  It does not
produce or install a concert-runtime manifest.

Frame 1 samples playback time 0 exactly.  At 60 fps the final frame, 26412,
samples 440.183333... seconds; 440.2 seconds is the exact media duration but is
not itself a 60 fps frame boundary.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import tempfile
import types
from array import array
from fractions import Fraction
from pathlib import Path
from typing import Any, Sequence


REPO_ROOT = Path(__file__).resolve().parents[3]
OPERATIONS_SCRIPTS = REPO_ROOT / "Operations/Scripts"
if str(OPERATIONS_SCRIPTS) not in sys.path:
    sys.path.insert(0, str(OPERATIONS_SCRIPTS))

# The committed renderer modules import Pillow for pixel drawing.  Blender's
# bundled Python and some authoring Python installations do not ship Pillow,
# and this data-only exporter never calls those drawing functions.  Lightweight
# type stubs let us import and reuse the renderer's data/timing classes without
# adding a binary image-library dependency to the Blender handoff.
try:
    import PIL as _pillow  # noqa: F401
except ModuleNotFoundError:
    pil_module = types.ModuleType("PIL")
    pil_module.__path__ = []  # type: ignore[attr-defined]
    for module_name, type_names in {
        "Image": ("Image",),
        "ImageDraw": ("ImageDraw",),
        "ImageFont": ("FreeTypeFont", "ImageFont"),
    }.items():
        child = types.ModuleType(f"PIL.{module_name}")
        for type_name in type_names:
            setattr(child, type_name, object)
        setattr(pil_module, module_name, child)
        sys.modules[f"PIL.{module_name}"] = child
    sys.modules["PIL"] = pil_module

# The decorative-manifest builder imports NumPy for audio analysis, while the
# already-authored DecorativeEngine used here does not.  Keep the exporter
# runnable in Blender without loading that unrelated optional dependency.
try:
    import numpy as _numpy  # noqa: F401
except ModuleNotFoundError:
    sys.modules["numpy"] = types.ModuleType("numpy")

# Import the committed public renderer rather than maintaining a second copy of
# its phase, strict-gate, lane-remapping, or decorative-brightness behavior.
from render_v36_light_chorus_review_video import load_review_timeline  # noqa: E402
from render_v36_mvp_public_video import (  # noqa: E402
    DecorativeEngine,
    PublicMVPStageRenderer,
    ShadowActivity,
)


SCHEMA_VERSION = "v36-blender-brightness-keyframes-1"
FPS = 60
FRAME_START = 1
MAX_ALLOWED_ERROR = 0.01
# Less than one half of an 8-bit sRGB code value.  A consumer that rounds the
# reconstructed normalized channel back to 0..255 therefore recovers the exact
# integer color returned by DecorativeEngine.point_color at every sampled frame.
MAX_COLOR_ERROR = 0.499 / 255.0
SPARKLE_INSTANCE_THRESHOLD = 0.5

LIGHT_ACTIVITY = (
    REPO_ROOT
    / "Engraving/Score-Study/FlashlightsInTheDark_v36_LightChorusNoteActivity.json"
)
SHADOW_ACTIVITY = (
    REPO_ROOT
    / "Engraving/Score-Study/FlashlightsInTheDark_v36_ShadowChorusNoteActivity.json"
)
TOPOLOGY = (
    REPO_ROOT
    / "Show-Control/Topology/FlashlightsInTheDark_v36_36PhoneTopology.json"
)
DECORATIVE_TEXTURE = (
    REPO_ROOT
    / "Visual-Production/Demos/V36-Minimum-Viable-Draft-2026-09-01/Manifests"
    / "FlashlightsInTheDark_v36_DecorativeTexture_Authoring_2026-08-30.json"
)
MVP_MANIFEST = (
    REPO_ROOT
    / "Visual-Production/Demos/V36-Minimum-Viable-Draft-2026-09-01/Manifests"
    / "FlashlightsInTheDark_v36_MinimumViableLightShowDraft_2026-09-01.json"
)
PUBLIC_RENDERER = OPERATIONS_SCRIPTS / "render_v36_mvp_public_video.py"
DEFAULT_OUTPUT = (
    REPO_ROOT
    / "Visual-Production/Blender/Data"
    / "FlashlightsInTheDark_v36_60fps_BrightnessKeyframes.json"
)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def repo_path(path: Path) -> str:
    return str(path.resolve().relative_to(REPO_ROOT))


def fraction_text(value: Fraction) -> str:
    if value.denominator == 1:
        return str(value.numerator)
    return f"{value.numerator}/{value.denominator}"


def fraction_payload(value: Fraction, places: int = 12) -> dict[str, str]:
    return {
        "fraction": fraction_text(value),
        "decimal": f"{float(value):.{places}f}",
    }


def load_json(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def canonical_json_sha256(value: Any) -> str:
    encoded = json.dumps(
        value,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=True,
    ).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def vertical_rdp_indices(
    values: Sequence[float], start: int, end: int, tolerance: float
) -> set[int]:
    """Return linearly interpolated keys with vertical error <= tolerance."""

    if end <= start:
        return {start}
    keep = {start, end}
    stack = [(start, end)]
    while stack:
        left, right = stack.pop()
        if right - left <= 1:
            continue
        left_value = values[left]
        slope = (values[right] - left_value) / (right - left)
        split = -1
        maximum = -1.0
        for index in range(left + 1, right):
            predicted = left_value + slope * (index - left)
            error = abs(values[index] - predicted)
            if error > maximum:
                maximum = error
                split = index
        if maximum > tolerance:
            keep.add(split)
            stack.append((left, split))
            stack.append((split, right))
    return keep


def simplify_indices(values: Sequence[float], tolerance: float) -> list[int]:
    """Simplify independently within exact zero and nonzero runs.

    Keeping both samples around every zero/nonzero change prevents a linear
    Blender curve from moving a gate boundary to a different integer frame.
    """

    if not values:
        return []
    keep: set[int] = {0, len(values) - 1}
    run_start = 0
    run_is_zero = values[0] == 0.0
    for index in range(1, len(values) + 1):
        next_is_zero = values[index] == 0.0 if index < len(values) else None
        if index < len(values) and next_is_zero == run_is_zero:
            continue
        run_end = index - 1
        if run_is_zero:
            keep.add(run_start)
            keep.add(run_end)
        else:
            keep.update(vertical_rdp_indices(values, run_start, run_end, tolerance))
        if index < len(values):
            # Both sides of the transition are explicit keys.
            keep.add(run_end)
            keep.add(index)
            run_start = index
            run_is_zero = bool(next_is_zero)
    return sorted(keep)


def transition_indices(values: Sequence[float]) -> list[tuple[int, int]]:
    return [
        (index - 1, index)
        for index in range(1, len(values))
        if (values[index - 1] == 0.0) != (values[index] == 0.0)
    ]


def validate_keyframes(
    values: Sequence[float], indices: Sequence[int], tolerance: float
) -> tuple[float, int]:
    if not values or not indices:
        raise ValueError("Brightness samples and keyframes must be nonempty")
    if indices[0] != 0 or indices[-1] != len(values) - 1:
        raise ValueError("Keyframes must cover the first and last frame")
    if any(left >= right for left, right in zip(indices, indices[1:])):
        raise ValueError("Keyframe frames must be strictly increasing")

    index_set = set(indices)
    transitions = transition_indices(values)
    for left, right in transitions:
        if left not in index_set or right not in index_set:
            raise ValueError("A zero/nonzero transition was not retained exactly")

    maximum_error = 0.0
    segment = 0
    for index, expected in enumerate(values):
        while segment + 1 < len(indices) - 1 and index > indices[segment + 1]:
            segment += 1
        left = indices[segment]
        right = indices[min(segment + 1, len(indices) - 1)]
        if right == left:
            reconstructed = values[left]
        else:
            amount = (index - left) / (right - left)
            reconstructed = values[left] + (values[right] - values[left]) * amount
        error = abs(expected - reconstructed)
        maximum_error = max(maximum_error, error)
        if error > tolerance + 1e-12:
            raise ValueError(
                f"Reconstruction error {error:.12f} exceeds {tolerance:.12f}"
            )
        if (expected == 0.0) != (reconstructed == 0.0):
            raise ValueError(
                f"Zero/nonzero state changed at sample index {index}"
            )
    return maximum_error, len(transitions)


def threshold_transition_indices(
    values: Sequence[float], threshold: float
) -> list[tuple[int, int]]:
    return [
        (index - 1, index)
        for index in range(1, len(values))
        if (values[index - 1] > threshold) != (values[index] > threshold)
    ]


def vector_rdp_indices(
    channels: Sequence[Sequence[float]],
    start: int,
    end: int,
    tolerance: float,
) -> set[int]:
    """Return keys whose linear RGB reconstruction stays within tolerance."""

    if end <= start:
        return {start}
    keep = {start, end}
    stack = [(start, end)]
    while stack:
        left, right = stack.pop()
        if right - left <= 1:
            continue
        split = -1
        maximum = -1.0
        spans = [channel[right] - channel[left] for channel in channels]
        for index in range(left + 1, right):
            amount = (index - left) / (right - left)
            error = max(
                abs(channel[index] - (channel[left] + span * amount))
                for channel, span in zip(channels, spans)
            )
            if error > maximum:
                maximum = error
                split = index
        if maximum > tolerance:
            keep.add(split)
            stack.append((left, split))
            stack.append((split, right))
    return keep


def simplify_vector_indices(
    channels: Sequence[Sequence[float]],
    tolerance: float,
    required_indices: set[int],
) -> list[int]:
    if not channels or not channels[0]:
        return []
    length = len(channels[0])
    if any(len(channel) != length for channel in channels):
        raise ValueError("Vector channels must have equal lengths")
    required = sorted({0, length - 1, *required_indices})
    keep = set(required)
    for left, right in zip(required, required[1:]):
        keep.update(vector_rdp_indices(channels, left, right, tolerance))
    return sorted(keep)


def simplify_scalar_indices(
    values: Sequence[float],
    tolerance: float,
    required_indices: set[int],
    thresholds: Sequence[float] = (),
) -> list[int]:
    if not values:
        return []
    required = {0, len(values) - 1, *required_indices}
    for left, right in transition_indices(values):
        required.update((left, right))
    for threshold in thresholds:
        for left, right in threshold_transition_indices(values, threshold):
            required.update((left, right))
    ordered = sorted(required)
    keep = set(ordered)
    for left, right in zip(ordered, ordered[1:]):
        if values[left] == 0.0 and all(
            values[index] == 0.0 for index in range(left + 1, right + 1)
        ):
            continue
        keep.update(vertical_rdp_indices(values, left, right, tolerance))
    return sorted(keep)


def validate_vector_keyframes(
    channels: Sequence[Sequence[float]],
    indices: Sequence[int],
    tolerance: float,
    required_indices: set[int],
) -> float:
    if not channels or not channels[0] or not indices:
        raise ValueError("Color samples and keyframes must be nonempty")
    length = len(channels[0])
    if indices[0] != 0 or indices[-1] != length - 1:
        raise ValueError("Color keys must cover the first and last frame")
    if any(index not in set(indices) for index in required_indices):
        raise ValueError("An authored color boundary was not retained")
    maximum_error = 0.0
    segment = 0
    for index in range(length):
        while segment + 1 < len(indices) - 1 and index > indices[segment + 1]:
            segment += 1
        left = indices[segment]
        right = indices[min(segment + 1, len(indices) - 1)]
        amount = 0.0 if right == left else (index - left) / (right - left)
        for channel in channels:
            reconstructed = channel[left] + (channel[right] - channel[left]) * amount
            error = abs(channel[index] - reconstructed)
            maximum_error = max(maximum_error, error)
            if error > tolerance + 1e-12:
                raise ValueError(
                    f"Color reconstruction error {error:.12f} exceeds "
                    f"{tolerance:.12f}"
                )
            if round(reconstructed * 255) != round(channel[index] * 255):
                raise ValueError(
                    f"Reconstructed color changes the authored 8-bit sRGB "
                    f"value at sample index {index}"
                )
    return maximum_error


def validate_scalar_keyframes(
    values: Sequence[float],
    indices: Sequence[int],
    tolerance: float,
    required_indices: set[int],
    thresholds: Sequence[float] = (),
) -> tuple[float, int]:
    maximum_error, transitions = validate_keyframes(values, indices, tolerance)
    index_set = set(indices)
    if any(index not in index_set for index in required_indices):
        raise ValueError("An authored scalar-channel boundary was not retained")
    segment = 0
    for index, expected in enumerate(values):
        while segment + 1 < len(indices) - 1 and index > indices[segment + 1]:
            segment += 1
        left = indices[segment]
        right = indices[min(segment + 1, len(indices) - 1)]
        amount = 0.0 if right == left else (index - left) / (right - left)
        reconstructed = values[left] + (values[right] - values[left]) * amount
        for threshold in thresholds:
            if (expected > threshold) != (reconstructed > threshold):
                raise ValueError(
                    f"Threshold {threshold} state changed at sample index {index}"
                )
    return maximum_error, transitions


def first_sample_at_or_after(seconds: Fraction, fps: int = FPS) -> int:
    scaled = seconds * fps
    return (scaled.numerator + scaled.denominator - 1) // scaled.denominator


def boundary_sample_indices(
    seconds: Fraction, frame_count: int
) -> set[int]:
    right = first_sample_at_or_after(seconds)
    return {
        index for index in (right - 1, right) if 0 <= index < frame_count
    }


def checked_source_payloads() -> tuple[dict[str, Any], dict[str, Any]]:
    topology = load_json(TOPOLOGY)
    texture = load_json(DECORATIVE_TEXTURE)
    manifest = load_json(MVP_MANIFEST)
    if topology.get("schemaVersion") != "v36-36-phone-topology-1":
        raise ValueError("Unexpected V36 topology schema")
    if texture.get("schemaVersion") != "v36-decorative-light-texture-1":
        raise ValueError("Unexpected V36 decorative texture schema")
    if manifest.get("schemaVersion") != "v36-light-show-mvp-review-1":
        raise ValueError("Unexpected V36 MVP manifest schema")
    if any(
        bool(payload.get("runtimeEligible"))
        for payload in (topology, texture, manifest)
    ):
        raise ValueError("A review-only source unexpectedly claims runtime eligibility")
    if topology["source"].get("performerNamesEncoded") is not False:
        raise ValueError("Topology does not assert the anonymous privacy boundary")

    expected_hashes = manifest["sources"]
    actual_hashes = {
        "scoreMusicXmlSha256": sha256(
            REPO_ROOT / topology["source"]["scorePath"]
        ),
        "lightActivitySha256": sha256(LIGHT_ACTIVITY),
        "shadowActivitySha256": sha256(SHADOW_ACTIVITY),
        "topologySha256": sha256(TOPOLOGY),
        "decorativeTextureSha256": sha256(DECORATIVE_TEXTURE),
        "rendererSha256": sha256(PUBLIC_RENDERER),
    }
    for key, actual in actual_hashes.items():
        if expected_hashes.get(key) != actual:
            raise ValueError(f"Committed MVP checksum mismatch for {key}")
    if texture["sources"]["noteActivity"]["sha256"] != actual_hashes[
        "lightActivitySha256"
    ]:
        raise ValueError("Decorative texture and Light activity checksums disagree")
    if topology["source"]["lightActivitySha256"] != actual_hashes[
        "lightActivitySha256"
    ]:
        raise ValueError("Topology and Light activity checksums disagree")
    return texture, manifest


def build_headless_public_renderer(timeline: object) -> PublicMVPStageRenderer:
    """Construct the public renderer's data engine without allocating pixels."""

    renderer = object.__new__(PublicMVPStageRenderer)
    renderer.timeline = timeline
    renderer.topology_path = TOPOLOGY.resolve()
    renderer.topology_sha256 = sha256(TOPOLOGY)
    renderer.topology = load_json(TOPOLOGY)
    renderer.shadow_activity = ShadowActivity(SHADOW_ACTIVITY)
    renderer.phase_boundary_seconds = Fraction(
        str(renderer.topology["phaseBoundary"]["audioSeconds"])
    )
    renderer.first_shared_attack_seconds = Fraction(
        str(renderer.topology["phaseBoundary"]["firstSharedAttackAudioSeconds"])
    )
    renderer.endpoints_by_position = {
        item["homePositionId"]: item for item in renderer.topology["endpoints"]
    }
    renderer.routes_by_position = {
        item["homePositionId"]: item for item in renderer.topology["routes"]
    }
    renderer.engine = DecorativeEngine(DECORATIVE_TEXTURE, timeline)
    return renderer


def latent_color_replica(route: dict[str, Any], elapsed: Fraction, boundary: Fraction) -> int:
    """Choose the authored phase replica even while its phone is dark.

    Color has no visible effect at zero brightness.  Retaining a deterministic
    latent color nevertheless gives a 3D consumer a ready shader color on the
    first emitting frame.  Routes with no eligible phase use replica zero.
    """

    preferred = "beforeM104" if elapsed < boundary else "fromM104"
    alternate = "fromM104" if preferred == "beforeM104" else "beforeM104"
    for phase_name in (preferred, alternate):
        replica = route["phases"][phase_name].get("laneReplica")
        if replica is not None:
            return int(replica)
    return 0


def build_payload(*, simplify: bool, tolerance: float) -> dict[str, Any]:
    if not 0.0 <= tolerance <= MAX_ALLOWED_ERROR:
        raise ValueError(
            f"Simplification error must be within 0..{MAX_ALLOWED_ERROR}"
        )
    texture, manifest = checked_source_payloads()

    duration = Fraction(str(manifest["render"]["durationSeconds"]))
    if duration != Fraction(2201, 5):
        raise ValueError(f"Expected the accepted 440.2-second MVP, found {duration}")
    frame_count_exact = duration * FPS
    if frame_count_exact.denominator != 1:
        raise ValueError("Accepted duration does not contain an integral 60 fps frame count")
    frame_count = int(frame_count_exact)
    frame_end = FRAME_START + frame_count - 1

    clock = texture["clock"]
    score_origin = Fraction(clock["scoreOriginSeconds"])
    score_end = Fraction(clock["scoreEndSeconds"])
    sections = texture["specialSections"]
    glitter_section = sections["glitterApproachTo104"]
    unified_section = sections["measure104UnifiedGlow"]
    ending_section = sections["endingGlimmer"]
    glitter_start = Fraction(glitter_section["startSeconds"])
    glitter_end = Fraction(glitter_section["endSeconds"])
    m104_boundary = Fraction(unified_section["startSeconds"])
    first_post_handoff_attack = Fraction(
        unified_section["firstSharedAttackSeconds"]
    )
    unified_end = Fraction(unified_section["endSeconds"])
    ending_start = Fraction(ending_section["seedStartSeconds"])
    chandelier_start = Fraction(ending_section["chandelierDirectionSeconds"])
    ending_swell_start = Fraction(ending_section["swellStartSeconds"])
    ending_swell_peak = Fraction(ending_section["swellPeakSeconds"])
    ending_diminish = Fraction(ending_section["diminishToPppSeconds"])
    ending_tail = Fraction(ending_section["tailFadeEndSeconds"])
    dark_window = first_post_handoff_attack - m104_boundary
    if dark_window != Fraction(5, 6):
        raise ValueError(f"Expected exact 5/6-second m104 handoff, found {dark_window}")
    if "quadratic" not in str(glitter_section.get("curve", "")).lower():
        raise ValueError("The authored m96 glitter section lost its quadratic policy")

    timeline = load_review_timeline(
        LIGHT_ACTIVITY,
        score_origin_seconds=score_origin,
        output_duration_seconds=duration,
    )
    renderer = build_headless_public_renderer(timeline)
    topology = renderer.topology
    routes = list(topology["routes"])
    if len(routes) != 30 or len({item["routeId"] for item in routes}) != 30:
        raise ValueError("Expected exactly 30 unique anonymous musical routes")
    if any(item.get("strictNoteGateRequired") is not True for item in routes):
        raise ValueError("Every exported route must require strict note gating")

    topology_boundary = renderer.phase_boundary_seconds
    topology_attack = renderer.first_shared_attack_seconds
    if abs(m104_boundary - topology_boundary) > Fraction(1, 10**9):
        raise ValueError("Topology and exact decorative m104 boundary disagree")
    if abs(first_post_handoff_attack - topology_attack) > Fraction(1, 10**9):
        raise ValueError("Topology and exact decorative first attack disagree")

    authored_boundaries = {
        "glitterStart": glitter_start,
        "glitterEnd": glitter_end,
        "m104Start": m104_boundary,
        "m104FirstAttack": first_post_handoff_attack,
        "m104UnifiedEnd": unified_end,
        "endingStart": ending_start,
        "chandelierStart": chandelier_start,
        "endingSwellStart": ending_swell_start,
        "endingSwellPeak": ending_swell_peak,
        "endingDiminish": ending_diminish,
        "scoreEnd": score_end,
        "endingTail": ending_tail,
    }
    common_channel_boundaries: set[int] = set()
    for boundary in authored_boundaries.values():
        common_channel_boundaries.update(
            boundary_sample_indices(boundary, frame_count)
        )

    # Validate the authored global approach curve independently of stochastic
    # per-route sparkle hits.  The exported hits remain note-gated below.
    glitter_quartile_strengths = []
    glitter_span = glitter_end - glitter_start
    for numerator in (1, 2, 3):
        seconds = glitter_start + glitter_span * Fraction(numerator, 4)
        glitter_quartile_strengths.append(
            renderer.engine.glitter_strength(float(seconds))
        )
    if not (
        0.0
        < glitter_quartile_strengths[0]
        < glitter_quartile_strengths[1]
        < glitter_quartile_strengths[2]
        < 1.0
    ):
        raise ValueError("Authored m96 glitter approach is not strictly increasing")
    if not (
        glitter_quartile_strengths[1] - glitter_quartile_strengths[0]
        < glitter_quartile_strengths[2] - glitter_quartile_strengths[1]
    ):
        raise ValueError("Authored m96 middle-quartile glitter growth is not accelerating")

    samples_by_route: dict[str, array[float]] = {
        str(route["routeId"]): array("d") for route in routes
    }
    color_samples_by_route: dict[str, tuple[array[float], array[float], array[float]]] = {
        str(route["routeId"]): (array("d"), array("d"), array("d"))
        for route in routes
    }
    sparkle_samples_by_route: dict[str, array[float]] = {
        str(route["routeId"]): array("d") for route in routes
    }
    gate_violations = 0
    sparkle_gate_violations = 0
    phase_sampling_mismatches = 0
    all_dark_sample_count = 0
    all_dark_first_frame: int | None = None
    all_dark_last_frame: int | None = None
    unified_warm_color_samples = 0
    pre_m104_sparkle_samples = 0
    ending_sparkle_samples = 0
    sparkle_outside_authored_sections = 0

    glitter_first_index = first_sample_at_or_after(glitter_start)
    glitter_end_index = first_sample_at_or_after(glitter_end)
    previous_glitter_approach = -1.0
    for sample_index in range(glitter_first_index, glitter_end_index):
        approach = renderer.engine.glitter_strength(sample_index / FPS)
        if approach + 1e-12 < previous_glitter_approach:
            raise ValueError("The sampled m96 glitter approach is not monotonic")
        previous_glitter_approach = approach

    for sample_index in range(frame_count):
        elapsed = Fraction(sample_index, FPS)
        seconds = float(elapsed)
        # This reproduces the public renderer's conversion inside _draw_ensemble.
        renderer_elapsed = Fraction(str(seconds))
        light_states = timeline.lane_states_at_audio_time(elapsed)
        quarter = timeline.quarter_at_audio_time(renderer_elapsed)
        phase_key = renderer._phase_key(renderer_elapsed)
        exact_phase_key = (
            "beforeM104"
            if elapsed < m104_boundary
            else None
            if elapsed < first_post_handoff_attack
            else "fromM104"
        )
        if phase_key != exact_phase_key:
            phase_sampling_mismatches += 1

        frame_values: list[float] = []
        for route in routes:
            route_id = str(route["routeId"])
            sounding, lane_key, replica = renderer._route_state(
                route, phase_key, light_states, quarter
            )
            if sounding:
                assert lane_key is not None and replica is not None
                value = renderer.engine.brightness(
                    renderer._texture_lane(lane_key), replica, True, seconds
                )
            else:
                value = 0.0
            if not 0.0 <= value <= 1.0:
                raise ValueError(
                    f"Brightness outside 0..1 for {route['routeId']} at frame "
                    f"{sample_index + FRAME_START}"
                )
            if value > 0.0 and not sounding:
                gate_violations += 1
            samples_by_route[route_id].append(value)

            color_replica = latent_color_replica(route, elapsed, m104_boundary)
            color_255 = renderer.engine.point_color(value, seconds, color_replica)
            if any(not 0 <= component <= 255 for component in color_255):
                raise ValueError(
                    f"Phone color outside 8-bit sRGB for {route_id} at frame "
                    f"{sample_index + FRAME_START}"
                )
            color_channels = color_samples_by_route[route_id]
            for channel, component in zip(color_channels, color_255):
                channel.append(component / 255.0)

            sparkle = 0.0
            if sounding:
                assert lane_key is not None and replica is not None
                texture_lane = renderer._texture_lane(lane_key)
                raw_sparkle = max(
                    renderer.engine.sparkle_strength(
                        texture_lane, replica, seconds
                    ),
                    renderer.engine.ending_sparkle(
                        texture_lane, replica, seconds
                    ),
                )
                # The public renderer only considers a sparkle ray when the
                # authored phone brightness is above one half.  Bake that
                # visibility gate into this standalone instancing channel.
                if value > SPARKLE_INSTANCE_THRESHOLD:
                    sparkle = raw_sparkle
            if not 0.0 <= sparkle <= 1.0:
                raise ValueError(
                    f"Sparkle outside 0..1 for {route_id} at frame "
                    f"{sample_index + FRAME_START}"
                )
            if sparkle > 0.0 and not sounding:
                sparkle_gate_violations += 1
            if sparkle > 0.0:
                if glitter_start <= elapsed < glitter_end:
                    pre_m104_sparkle_samples += 1
                elif ending_start <= elapsed < ending_tail:
                    ending_sparkle_samples += 1
                else:
                    sparkle_outside_authored_sections += 1
            sparkle_samples_by_route[route_id].append(sparkle)

            if m104_boundary <= elapsed < unified_end:
                red, green, blue = color_255
                if not (
                    red == 255
                    and 173 <= green <= 238
                    and 72 <= blue <= 174
                ):
                    raise ValueError(
                        f"Non-warm unified m104 color {color_255} for {route_id}"
                    )
                unified_warm_color_samples += 1
            if ending_start <= elapsed < score_end:
                red, green, blue = color_255
                if not (
                    225 <= red <= 255
                    and 195 <= green <= 255
                    and 125 <= blue <= 240
                ):
                    raise ValueError(
                        f"Ending pearl-gold color {color_255} outside authored palette"
                    )
            frame_values.append(value)

        if m104_boundary <= elapsed < first_post_handoff_attack:
            if any(value != 0.0 for value in frame_values):
                raise ValueError("Nonzero route brightness inside exact m104 dark window")
            frame = sample_index + FRAME_START
            all_dark_sample_count += 1
            all_dark_first_frame = frame if all_dark_first_frame is None else all_dark_first_frame
            all_dark_last_frame = frame

    if phase_sampling_mismatches:
        raise ValueError(
            f"Exact and committed-renderer phases differ on {phase_sampling_mismatches} frames"
        )
    if gate_violations:
        raise ValueError(f"Observed {gate_violations} strict note-gate violations")
    if sparkle_gate_violations:
        raise ValueError(
            f"Observed {sparkle_gate_violations} sparkle note-gate violations"
        )
    if sparkle_outside_authored_sections:
        raise ValueError(
            "Observed sparkle samples outside the m96 approach and ending glimmer"
        )
    if pre_m104_sparkle_samples <= 0:
        raise ValueError("The exported m96 glitter approach contains no sparkle hits")
    if ending_sparkle_samples <= 0:
        raise ValueError("The exported ending glimmer contains no sparkle hits")
    if unified_warm_color_samples <= 0:
        raise ValueError("The exported m104 section contains no warm color samples")
    if all_dark_sample_count != 50:
        raise ValueError(
            f"Expected 50 exact 60 fps samples in the m104 dark window, found "
            f"{all_dark_sample_count}"
        )

    seats = {str(item["position_id"]): item for item in topology["seatGeometry"]}
    endpoint_roles = {
        str(item["endpointId"]): str(item["role"])
        for item in topology["endpoints"]
    }
    route_payloads: list[dict[str, Any]] = []
    total_keyframes = 0
    maximum_observed_error = 0.0
    total_transitions = 0
    simplified_route_count = 0
    fallback_route_count = 0
    color_tolerance = min(tolerance, MAX_COLOR_ERROR)
    total_color_keyframes = 0
    maximum_color_error = 0.0
    color_fallback_route_count = 0
    color_simplified_route_count = 0
    total_sparkle_keyframes = 0
    maximum_sparkle_error = 0.0
    sparkle_fallback_route_count = 0
    sparkle_simplified_route_count = 0
    sparkle_threshold_transitions = 0

    for route in routes:
        route_id = str(route["routeId"])
        values = samples_by_route[route_id]
        mode = "all-frames-requested"
        if simplify:
            indices = simplify_indices(values, tolerance)
            mode = "adaptive-linear"
            try:
                error, transitions = validate_keyframes(values, indices, tolerance)
            except ValueError:
                indices = list(range(frame_count))
                mode = "all-frames-fallback"
                fallback_route_count += 1
                error, transitions = validate_keyframes(values, indices, tolerance)
        else:
            indices = list(range(frame_count))
            error, transitions = validate_keyframes(values, indices, tolerance)
        if len(indices) < frame_count:
            simplified_route_count += 1
        maximum_observed_error = max(maximum_observed_error, error)
        total_transitions += transitions
        total_keyframes += len(indices)

        color_channels = color_samples_by_route[route_id]
        color_required = set(common_channel_boundaries)
        for left, right in transition_indices(values):
            color_required.update((left, right))
        color_mode = "all-frames-requested"
        if simplify:
            color_indices = simplify_vector_indices(
                color_channels, color_tolerance, color_required
            )
            color_mode = "adaptive-linear-rgb"
            try:
                color_error = validate_vector_keyframes(
                    color_channels,
                    color_indices,
                    color_tolerance,
                    color_required,
                )
            except ValueError:
                color_indices = list(range(frame_count))
                color_mode = "all-frames-fallback"
                color_fallback_route_count += 1
                color_error = validate_vector_keyframes(
                    color_channels,
                    color_indices,
                    color_tolerance,
                    color_required,
                )
        else:
            color_indices = list(range(frame_count))
            color_error = validate_vector_keyframes(
                color_channels,
                color_indices,
                color_tolerance,
                color_required,
            )
        if len(color_indices) < frame_count:
            color_simplified_route_count += 1
        total_color_keyframes += len(color_indices)
        maximum_color_error = max(maximum_color_error, color_error)
        color_keyframes = [
            [
                index + FRAME_START,
                color_channels[0][index],
                color_channels[1][index],
                color_channels[2][index],
            ]
            for index in color_indices
        ]

        sparkle_values = sparkle_samples_by_route[route_id]
        sparkle_required = set(common_channel_boundaries)
        route_threshold_transitions = threshold_transition_indices(
            sparkle_values, SPARKLE_INSTANCE_THRESHOLD
        )
        sparkle_threshold_transitions += len(route_threshold_transitions)
        for left, right in route_threshold_transitions:
            sparkle_required.update((left, right))
        sparkle_mode = "all-frames-requested"
        if simplify:
            sparkle_indices = simplify_scalar_indices(
                sparkle_values,
                tolerance,
                sparkle_required,
                thresholds=(SPARKLE_INSTANCE_THRESHOLD,),
            )
            sparkle_mode = "adaptive-linear-threshold-safe"
            try:
                sparkle_error, sparkle_transitions = validate_scalar_keyframes(
                    sparkle_values,
                    sparkle_indices,
                    tolerance,
                    sparkle_required,
                    thresholds=(SPARKLE_INSTANCE_THRESHOLD,),
                )
            except ValueError:
                sparkle_indices = list(range(frame_count))
                sparkle_mode = "all-frames-fallback"
                sparkle_fallback_route_count += 1
                sparkle_error, sparkle_transitions = validate_scalar_keyframes(
                    sparkle_values,
                    sparkle_indices,
                    tolerance,
                    sparkle_required,
                    thresholds=(SPARKLE_INSTANCE_THRESHOLD,),
                )
        else:
            sparkle_indices = list(range(frame_count))
            sparkle_error, sparkle_transitions = validate_scalar_keyframes(
                sparkle_values,
                sparkle_indices,
                tolerance,
                sparkle_required,
                thresholds=(SPARKLE_INSTANCE_THRESHOLD,),
            )
        if len(sparkle_indices) < frame_count:
            sparkle_simplified_route_count += 1
        total_sparkle_keyframes += len(sparkle_indices)
        maximum_sparkle_error = max(maximum_sparkle_error, sparkle_error)
        sparkle_keyframes = [
            [index + FRAME_START, sparkle_values[index]]
            for index in sparkle_indices
        ]

        seat = seats[str(route["homePositionId"])]
        phases = {
            phase_name: {
                "artisticallyEligible": bool(phase["artisticallyEligible"]),
                "laneKey": phase["laneKey"],
                "laneReplica": phase["laneReplica"],
            }
            for phase_name, phase in route["phases"].items()
        }
        route_payloads.append(
            {
                "routeId": route_id,
                "homePositionId": str(route["homePositionId"]),
                "defaultEndpointId": str(route["defaultEndpointId"]),
                "endpointRole": endpoint_roles[str(route["defaultEndpointId"])],
                "side": str(route["side"]),
                "row": int(seat["row"]),
                "column": int(seat["column"]),
                "normalizedX": float(seat["normalized_x"]),
                "normalizedY": float(seat["normalized_y"]),
                "chorus": str(seat["chorus"]),
                "strictNoteGateRequired": True,
                "laneKey": {
                    phase_name: phase["laneKey"]
                    for phase_name, phase in phases.items()
                },
                "laneReplica": {
                    phase_name: phase["laneReplica"]
                    for phase_name, phase in phases.items()
                },
                "phases": phases,
                "keyframeInterpolation": "LINEAR",
                "keyframes": [
                    [index + FRAME_START, values[index]] for index in indices
                ],
                "phoneColorKeyframes": color_keyframes,
                "sparkleStrengthKeyframes": sparkle_keyframes,
                "channelChecksums": {
                    "brightnessKeyframesSha256": canonical_json_sha256(
                        [[index + FRAME_START, values[index]] for index in indices]
                    ),
                    "phoneColorKeyframesSha256": canonical_json_sha256(
                        color_keyframes
                    ),
                    "sparkleStrengthKeyframesSha256": canonical_json_sha256(
                        sparkle_keyframes
                    ),
                },
                "simplification": {
                    "mode": mode,
                    "sourceFrameCount": frame_count,
                    "emittedKeyframeCount": len(indices),
                    "maximumReconstructionError": error,
                    "zeroNonzeroTransitionCount": transitions,
                    "zeroNonzeroTransitionsExact": True,
                },
                "phoneColorSimplification": {
                    "mode": color_mode,
                    "sourceFrameCount": frame_count,
                    "emittedKeyframeCount": len(color_indices),
                    "maximumPerChannelReconstructionError": color_error,
                    "maximumAllowedPerChannelError": color_tolerance,
                    "authoredSectionBoundariesExact": True,
                },
                "sparkleStrengthSimplification": {
                    "mode": sparkle_mode,
                    "sourceFrameCount": frame_count,
                    "emittedKeyframeCount": len(sparkle_indices),
                    "maximumReconstructionError": sparkle_error,
                    "maximumAllowedError": tolerance,
                    "zeroNonzeroTransitionCount": sparkle_transitions,
                    "instanceThresholdTransitionCount": len(
                        route_threshold_transitions
                    ),
                    "zeroAndInstanceThresholdTransitionsExact": True,
                    "authoredSectionBoundariesExact": True,
                },
            }
        )

    source_paths = {
        "publicRenderer": PUBLIC_RENDERER,
        "lightActivity": LIGHT_ACTIVITY,
        "shadowActivity": SHADOW_ACTIVITY,
        "topology": TOPOLOGY,
        "decorativeTexture": DECORATIVE_TEXTURE,
        "mvpManifest": MVP_MANIFEST,
    }
    source_payload = {
        key: {"path": repo_path(path), "sha256": sha256(path)}
        for key, path in source_paths.items()
    }
    channel_checksums = {
        "algorithm": "sha256-canonical-json-utf8",
        "brightnessKeyframesSha256": canonical_json_sha256(
            [
                {
                    "routeId": route["routeId"],
                    "keyframes": route["keyframes"],
                }
                for route in route_payloads
            ]
        ),
        "phoneColorKeyframesSha256": canonical_json_sha256(
            [
                {
                    "routeId": route["routeId"],
                    "phoneColorKeyframes": route["phoneColorKeyframes"],
                }
                for route in route_payloads
            ]
        ),
        "sparkleStrengthKeyframesSha256": canonical_json_sha256(
            [
                {
                    "routeId": route["routeId"],
                    "sparkleStrengthKeyframes": route[
                        "sparkleStrengthKeyframes"
                    ],
                }
                for route in route_payloads
            ]
        ),
    }
    original_keyframe_count = frame_count * len(routes)
    payload: dict[str, Any] = {
        "schemaVersion": SCHEMA_VERSION,
        "artifactType": "privacy-safe-v36-blender-animation-authoring-data",
        "runtimeEligible": False,
        "privacySafe": True,
        "fps": FPS,
        "frameStart": FRAME_START,
        "frameEnd": frame_end,
        "durationSeconds": fraction_text(duration),
        "frameTimeRule": "seconds=(frame-frameStart)/fps",
        "keyframeInterpolation": "LINEAR",
        "consumerFields": {
            "routes[].keyframes": {
                "tuple": "[frame,brightness]",
                "range": "brightness in 0..1",
                "interpolation": "LINEAR",
                "semantics": (
                    "Existing strictly note-gated phone emission brightness; "
                    "retained unchanged for schema compatibility."
                ),
            },
            "routes[].phoneColorKeyframes": {
                "tuple": "[frame,red,green,blue]",
                "range": "each color channel in 0..1",
                "colorSpace": "sRGB IEC 61966-2-1 encoded RGB",
                "source": (
                    "DecorativeEngine.point_color(authoredBrightness,seconds,"
                    "phaseReplica), normalized from integer 0..255 by division "
                    "by 255."
                ),
                "interpolation": "LINEAR",
                "maximumPerChannelReconstructionError": color_tolerance,
                "exactAuthoredSrgbRecovery": (
                    "round(reconstructedChannel*255) reproduces the exact "
                    "DecorativeEngine.point_color integer at every 60 fps frame."
                ),
                "latentWhenBrightnessIsZero": True,
                "consumerConversion": (
                    "Convert normalized sRGB to scene-linear exactly once before "
                    "assigning a Blender shader color input."
                ),
                "phaseReplicaPolicy": (
                    "Use the current phase lane replica, then the other authored "
                    "phase replica, then zero only for a route that is never "
                    "artistically eligible."
                ),
            },
            "routes[].sparkleStrengthKeyframes": {
                "tuple": "[frame,strength]",
                "range": "strength in 0..1",
                "source": (
                    "Strictly route/note-gated maximum of DecorativeEngine."
                    "sparkle_strength and ending_sparkle, clipped to zero unless "
                    "authored brightness exceeds 0.5 as in the public renderer."
                ),
                "interpolation": "LINEAR",
                "maximumReconstructionError": tolerance,
                "instanceRule": (
                    "Instantiate the public-renderer-equivalent 3D spark when "
                    "strength > 0.5; both sides of every 0.5 crossing are exact."
                ),
                "strictNoteGated": True,
            },
        },
        "timing": {
            "scoreOriginSeconds": fraction_payload(score_origin),
            "scoreEndSeconds": fraction_payload(score_end),
            "measure104BoundarySeconds": {
                **fraction_payload(m104_boundary),
                "topologyDecimal": str(topology["phaseBoundary"]["audioSeconds"]),
            },
            "firstPostHandoffAttackSeconds": {
                **fraction_payload(first_post_handoff_attack),
                "topologyDecimal": str(
                    topology["phaseBoundary"]["firstSharedAttackAudioSeconds"]
                ),
            },
            "globalDarkWindowSeconds": fraction_payload(dark_window),
            "authoredVisualSections": {
                name: fraction_payload(seconds)
                for name, seconds in authored_boundaries.items()
            },
            "boundarySamplingRule": (
                "Evaluate exact source time at every 60 fps sample; the committed "
                "renderer topology decimals select the same phase on all samples."
            ),
        },
        "sources": source_payload,
        "channelChecksums": channel_checksums,
        "routes": route_payloads,
        "analysis": {
            "summary": (
                "Thirty anonymous routes sampled for the full 440.2-second MVP; "
                "strict V36 note gates and the exact 50-frame m104 dark handoff pass."
            ),
            "routeCount": len(routes),
            "frameSamplesPerRoute": frame_count,
            "sampledValueCount": original_keyframe_count,
            "originalKeyframeCount": original_keyframe_count,
            "emittedKeyframeCount": total_keyframes,
            "compressionRatio": total_keyframes / original_keyframe_count,
            "routesUsingSimplification": simplified_route_count,
            "routesUsingAllFrames": len(routes) - simplified_route_count,
            "routesFallingBackToAllFrames": fallback_route_count,
            "zeroNonzeroTransitionCount": total_transitions,
            "maximumReconstructionError": maximum_observed_error,
            "maximumAllowedError": tolerance,
            "phoneColorEmittedKeyframeCount": total_color_keyframes,
            "phoneColorCompressionRatio": (
                total_color_keyframes / original_keyframe_count
            ),
            "phoneColorRoutesUsingSimplification": color_simplified_route_count,
            "phoneColorRoutesFallingBackToAllFrames": color_fallback_route_count,
            "maximumPhoneColorPerChannelReconstructionError": maximum_color_error,
            "maximumAllowedPhoneColorPerChannelError": color_tolerance,
            "sparkleStrengthEmittedKeyframeCount": total_sparkle_keyframes,
            "sparkleStrengthCompressionRatio": (
                total_sparkle_keyframes / original_keyframe_count
            ),
            "sparkleRoutesUsingSimplification": sparkle_simplified_route_count,
            "sparkleRoutesFallingBackToAllFrames": sparkle_fallback_route_count,
            "maximumSparkleReconstructionError": maximum_sparkle_error,
            "sparkleInstanceThresholdTransitionCount": (
                sparkle_threshold_transitions
            ),
            "m104AllDarkFrameRange": [all_dark_first_frame, all_dark_last_frame],
            "m104AllDarkFrameCount": all_dark_sample_count,
            "eligibleRouteCounts": topology["counts"]["eligibleBeforeM104"]
            | {
                "postM104Left": topology["counts"]["eligibleFromM104"]["left"],
                "postM104Right": topology["counts"]["eligibleFromM104"]["right"],
            },
        },
        "validation": {
            "status": "pass",
            "strictNoteGateViolations": gate_violations,
            "phaseSamplingMismatches": phase_sampling_mismatches,
            "allBrightnessWithinZeroAndOne": True,
            "allRoutesCoverFrameRange": True,
            "zeroNonzeroTransitionsExact": True,
            "maximumErrorAtOrBelowOneHundredth": (
                maximum_observed_error <= MAX_ALLOWED_ERROR + 1e-12
            ),
            "phoneColorPerChannelErrorBelowHalfSrgbCodeValue": (
                maximum_color_error <= MAX_COLOR_ERROR + 1e-12
            ),
            "sparkleStrengthErrorAtOrBelowOneHundredth": (
                maximum_sparkle_error <= MAX_ALLOWED_ERROR + 1e-12
            ),
            "sparkleStrictNoteGateViolations": sparkle_gate_violations,
            "sparkleOutsideAuthoredSections": sparkle_outside_authored_sections,
            "sectionChecks": {
                "m96QuadraticGlitterGrowth": {
                    "status": "pass",
                    "manifestCurve": str(glitter_section["curve"]),
                    "startSeconds": fraction_payload(glitter_start),
                    "endSeconds": fraction_payload(glitter_end),
                    "quartileStrengths": glitter_quartile_strengths,
                    "allSampledFramesMonotonic": True,
                    "exportedNonzeroSparkleSampleCount": (
                        pre_m104_sparkle_samples
                    ),
                },
                "m104UnifiedWarmColor": {
                    "status": "pass",
                    "paletteSrgb255Bounds": {
                        "red": [255, 255],
                        "green": [173, 238],
                        "blue": [72, 174],
                    },
                    "validatedRouteFrameSampleCount": unified_warm_color_samples,
                },
                "endingColorAndGlimmer": {
                    "status": "pass",
                    "paletteSrgb255Endpoints": [
                        [225, 195, 125],
                        [255, 255, 240],
                        [255, 222, 138],
                    ],
                    "exportedNonzeroSparkleSampleCount": ending_sparkle_samples,
                    "startSeconds": fraction_payload(ending_start),
                    "tailEndSeconds": fraction_payload(ending_tail),
                },
            },
            "channelChecksumsVerified": True,
            "performerNamesEncoded": False,
        },
    }
    validate_payload(payload)
    return payload


def validate_payload(payload: dict[str, Any]) -> None:
    if payload.get("schemaVersion") != SCHEMA_VERSION:
        raise ValueError("Unexpected output schema")
    if payload.get("fps") != FPS:
        raise ValueError("Output must remain at 60 fps")
    if payload.get("frameStart") != FRAME_START or payload.get("frameEnd") != 26412:
        raise ValueError("Output frame range must remain 1..26412")
    routes = payload.get("routes", [])
    if len(routes) != 30 or len({item["routeId"] for item in routes}) != 30:
        raise ValueError("Output must contain 30 unique routes")
    forbidden_keys = {"displayName", "performerName", "performerNames"}

    def walk(value: Any) -> None:
        if isinstance(value, dict):
            overlap = forbidden_keys.intersection(value)
            if overlap:
                raise ValueError(f"Private-name field(s) found: {sorted(overlap)}")
            for child in value.values():
                walk(child)
        elif isinstance(value, list):
            for child in value:
                walk(child)

    walk(payload)
    for route in routes:
        keyframes = route["keyframes"]
        if keyframes[0][0] != FRAME_START or keyframes[-1][0] != 26412:
            raise ValueError(f"Route {route['routeId']} does not cover the frame range")
        if any(
            left[0] >= right[0] for left, right in zip(keyframes, keyframes[1:])
        ):
            raise ValueError(f"Route {route['routeId']} keyframes are not ordered")
        if any(not 0.0 <= item[1] <= 1.0 for item in keyframes):
            raise ValueError(f"Route {route['routeId']} has invalid brightness")
        color_keyframes = route.get("phoneColorKeyframes", [])
        if (
            not color_keyframes
            or color_keyframes[0][0] != FRAME_START
            or color_keyframes[-1][0] != 26412
        ):
            raise ValueError(
                f"Route {route['routeId']} color does not cover the frame range"
            )
        if any(len(item) != 4 for item in color_keyframes):
            raise ValueError(f"Route {route['routeId']} has malformed RGB keys")
        if any(
            left[0] >= right[0]
            for left, right in zip(color_keyframes, color_keyframes[1:])
        ):
            raise ValueError(f"Route {route['routeId']} color keys are not ordered")
        if any(
            not all(0.0 <= component <= 1.0 for component in item[1:])
            for item in color_keyframes
        ):
            raise ValueError(f"Route {route['routeId']} has invalid RGB values")
        sparkle_keyframes = route.get("sparkleStrengthKeyframes", [])
        if (
            not sparkle_keyframes
            or sparkle_keyframes[0][0] != FRAME_START
            or sparkle_keyframes[-1][0] != 26412
        ):
            raise ValueError(
                f"Route {route['routeId']} sparkle does not cover the frame range"
            )
        if any(
            left[0] >= right[0]
            for left, right in zip(sparkle_keyframes, sparkle_keyframes[1:])
        ):
            raise ValueError(
                f"Route {route['routeId']} sparkle keys are not ordered"
            )
        if any(not 0.0 <= item[1] <= 1.0 for item in sparkle_keyframes):
            raise ValueError(
                f"Route {route['routeId']} has invalid sparkle strength"
            )
        route_checksums = route.get("channelChecksums", {})
        expected_route_checksums = {
            "brightnessKeyframesSha256": canonical_json_sha256(keyframes),
            "phoneColorKeyframesSha256": canonical_json_sha256(color_keyframes),
            "sparkleStrengthKeyframesSha256": canonical_json_sha256(
                sparkle_keyframes
            ),
        }
        if route_checksums != expected_route_checksums:
            raise ValueError(f"Route {route['routeId']} channel checksum mismatch")

    expected_global_checksums = {
        "algorithm": "sha256-canonical-json-utf8",
        "brightnessKeyframesSha256": canonical_json_sha256(
            [
                {"routeId": route["routeId"], "keyframes": route["keyframes"]}
                for route in routes
            ]
        ),
        "phoneColorKeyframesSha256": canonical_json_sha256(
            [
                {
                    "routeId": route["routeId"],
                    "phoneColorKeyframes": route["phoneColorKeyframes"],
                }
                for route in routes
            ]
        ),
        "sparkleStrengthKeyframesSha256": canonical_json_sha256(
            [
                {
                    "routeId": route["routeId"],
                    "sparkleStrengthKeyframes": route[
                        "sparkleStrengthKeyframes"
                    ],
                }
                for route in routes
            ]
        ),
    }
    if payload.get("channelChecksums") != expected_global_checksums:
        raise ValueError("Top-level channel checksums do not match channel data")


def write_payload(path: Path, payload: dict[str, Any], overwrite: bool) -> None:
    path = path.resolve()
    if path.exists() and not overwrite:
        raise FileExistsError(f"Refusing to overwrite existing output: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    serialized = json.dumps(payload, separators=(",", ":"), ensure_ascii=True) + "\n"
    with tempfile.NamedTemporaryFile(
        mode="w",
        encoding="utf-8",
        dir=path.parent,
        prefix=f".{path.name}.",
        suffix=".tmp",
        delete=False,
    ) as handle:
        temporary = Path(handle.name)
        handle.write(serialized)
        handle.flush()
        os.fsync(handle.fileno())
    try:
        os.replace(temporary, path)
    except Exception:
        temporary.unlink(missing_ok=True)
        raise


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument(
        "--max-error",
        type=float,
        default=MAX_ALLOWED_ERROR,
        help="Maximum per-frame linear reconstruction error (must be <= 0.01)",
    )
    parser.add_argument(
        "--no-simplify",
        action="store_true",
        help="Emit all 26,412 frames for every route",
    )
    parser.add_argument(
        "--overwrite",
        action="store_true",
        help="Replace an existing output file atomically",
    )
    cli_arguments = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else None
    args = parser.parse_args(cli_arguments)

    payload = build_payload(
        simplify=not args.no_simplify,
        tolerance=args.max_error,
    )
    write_payload(args.output, payload, args.overwrite)
    result = {
        "output": str(args.output.resolve()),
        "sha256": sha256(args.output.resolve()),
        "schemaVersion": payload["schemaVersion"],
        "fps": payload["fps"],
        "frameStart": payload["frameStart"],
        "frameEnd": payload["frameEnd"],
        "routeCount": payload["analysis"]["routeCount"],
        "emittedKeyframeCount": payload["analysis"]["emittedKeyframeCount"],
        "maximumReconstructionError": payload["analysis"][
            "maximumReconstructionError"
        ],
        "phoneColorKeyframeCount": payload["analysis"][
            "phoneColorEmittedKeyframeCount"
        ],
        "maximumPhoneColorPerChannelError": payload["analysis"][
            "maximumPhoneColorPerChannelReconstructionError"
        ],
        "sparkleStrengthKeyframeCount": payload["analysis"][
            "sparkleStrengthEmittedKeyframeCount"
        ],
        "maximumSparkleStrengthError": payload["analysis"][
            "maximumSparkleReconstructionError"
        ],
        "channelChecksums": payload["channelChecksums"],
        "validation": payload["validation"]["status"],
    }
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
