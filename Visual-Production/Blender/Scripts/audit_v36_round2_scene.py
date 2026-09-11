#!/usr/bin/env python3
"""Fail-closed, read-only audit for the V36 Round 2 production scene.

The normal invocation launches Blender in background mode and never saves the
opened scene:

  python3 Visual-Production/Blender/Scripts/audit_v36_round2_scene.py

It can also be run explicitly against another Round 2 build:

  python3 audit_v36_round2_scene.py --blend /path/to/round2.blend

The script prints one ``ROUND2_SCENE_AUDIT_JSON=...`` record and exits nonzero
when any part of the production contract differs from the authoritative V36
topology or the Round 2 staging/camera specification.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
from pathlib import Path
import subprocess
import sys
from typing import Any, Iterable

try:
    import bpy  # type: ignore
    from mathutils import Vector  # type: ignore
except ModuleNotFoundError:  # Host-Python wrapper mode.
    bpy = None
    Vector = None


SCRIPT_PATH = Path(__file__).resolve()
REPO_ROOT = SCRIPT_PATH.parents[3]
VISUAL_ROOT = REPO_ROOT / "Visual-Production"
BLENDER_ROOT = VISUAL_ROOT / "Blender"
ASSET_ROOT = VISUAL_ROOT / "Assets" / "3D" / "Meshy"

DEFAULT_BLEND = (
    BLENDER_ROOT
    / "Scenes"
    / "Private"
    / "FlashlightsInTheDark_V36_Full3D_Round2_4K60HDR.blend"
)
DEFAULT_TOPOLOGY = (
    REPO_ROOT
    / "Show-Control"
    / "Topology"
    / "FlashlightsInTheDark_v36_36PhoneTopology.json"
)
DEFAULT_CAMERA_PLAN = BLENDER_ROOT / "V36-Full-3D-Demo" / "camera-plan.json"
DEFAULT_PRIVATE_ROSTER = BLENDER_ROOT / "References" / "private-v36-roster59.json"
DEFAULT_CONDUCTOR_FBX = (
    ASSET_ROOT
    / "Conductor"
    / "Meshy_AI_Silent_Maestro_0901174242_texture_fbx"
    / "Meshy_AI_Silent_Maestro_0901174242_texture.fbx"
)
DEFAULT_TECH_FBX = (
    ASSET_ROOT
    / "TechController"
    / "Meshy_AI_The_Faceless_Operator_0901181923_texture_fbx"
    / "Meshy_AI_The_Faceless_Operator_0901181923_texture.fbx"
)

EXPECTED_SCENE_NAME = "V36_Full_3D_Round2"
EXPECTED_MODELING_REVISION = "round2-device-based-mesh-mix"
EXPECTED_VISUAL_MIX_SOURCE = "authoritative-v36-36-phone-endpoint-topology"
EXPECTED_FRAME_START = 1
EXPECTED_FRAME_END = 26_412
EXPECTED_FPS = 60
EXPECTED_RESOLUTION = (3840, 2160, 100)
EXPECTED_TECH_LOCATION = (-9.15, 6.45, 0.0)
POSITION_TOLERANCE = 1.0e-4
ANGLE_TOLERANCE = 1.0e-5


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def load_json(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def argv_after_separator() -> list[str]:
    return sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--blend", type=Path, default=DEFAULT_BLEND)
    parser.add_argument("--topology", type=Path, default=DEFAULT_TOPOLOGY)
    parser.add_argument("--camera-plan", type=Path, default=DEFAULT_CAMERA_PLAN)
    parser.add_argument("--private-roster", type=Path, default=DEFAULT_PRIVATE_ROSTER)
    parser.add_argument("--conductor-fbx", type=Path, default=DEFAULT_CONDUCTOR_FBX)
    parser.add_argument("--tech-controller-fbx", type=Path, default=DEFAULT_TECH_FBX)
    parser.add_argument("--blender", default="/opt/homebrew/bin/blender")
    parser.add_argument("--inside-blender", action="store_true", help=argparse.SUPPRESS)
    return parser.parse_args(argv_after_separator())


class Audit:
    def __init__(self) -> None:
        self.errors: list[str] = []
        self.checks = 0

    def require(self, condition: bool, message: str) -> None:
        self.checks += 1
        if not condition:
            self.errors.append(message)

    def equal(self, actual: Any, expected: Any, label: str) -> None:
        self.require(actual == expected, f"{label}: expected {expected!r}, got {actual!r}")

    def close(self, actual: float, expected: float, label: str, tolerance: float = POSITION_TOLERANCE) -> None:
        self.require(
            math.isclose(float(actual), float(expected), rel_tol=0.0, abs_tol=tolerance),
            f"{label}: expected {expected:.8f} +/- {tolerance:g}, got {float(actual):.8f}",
        )

    def vector_close(
        self,
        actual: Iterable[float],
        expected: Iterable[float],
        label: str,
        tolerance: float = POSITION_TOLERANCE,
    ) -> None:
        actual_values = tuple(float(value) for value in actual)
        expected_values = tuple(float(value) for value in expected)
        self.require(
            len(actual_values) == len(expected_values)
            and all(
                math.isclose(a, e, rel_tol=0.0, abs_tol=tolerance)
                for a, e in zip(actual_values, expected_values)
            ),
            f"{label}: expected {expected_values!r} +/- {tolerance:g}, got {actual_values!r}",
        )


def iter_action_fcurves(action: Any) -> Iterable[Any]:
    """Yield F-curves from legacy and Blender 5.2 layered Actions."""

    if action is None:
        return
    if hasattr(action, "fcurves"):
        yield from action.fcurves
        return
    for layer in action.layers:
        for strip in layer.strips:
            for channelbag in strip.channelbags:
                yield from channelbag.fcurves


def find_fcurve(id_block: Any, data_path: str, array_index: int | None = None) -> Any | None:
    animation_data = getattr(id_block, "animation_data", None)
    action = animation_data.action if animation_data else None
    for curve in iter_action_fcurves(action):
        if curve.data_path == data_path and (array_index is None or curve.array_index == array_index):
            return curve
    return None


def has_driver(id_block: Any, data_path: str, array_index: int | None = None) -> bool:
    """Return whether an ID block has a matching driver in Blender 4/5."""

    animation_data = getattr(id_block, "animation_data", None)
    drivers = getattr(animation_data, "drivers", ()) if animation_data else ()
    return any(
        curve.data_path == data_path
        and (array_index is None or curve.array_index == array_index)
        for curve in drivers
    )


def world_bounds(obj: Any) -> tuple[tuple[float, float, float], tuple[float, float, float]]:
    points = [obj.matrix_world @ Vector(corner) for corner in obj.bound_box]
    low = tuple(min(point[index] for point in points) for index in range(3))
    high = tuple(max(point[index] for point in points) for index in range(3))
    return low, high


def custom_property_keys(id_block: Any) -> set[str]:
    return {str(key) for key in id_block.keys() if key != "_RNA_UI"}


def collect_private_names(path: Path) -> set[str]:
    if not path.is_file():
        return set()
    payload = load_json(path)
    names: set[str] = set()

    def visit(value: Any) -> None:
        if isinstance(value, dict):
            for item in value.values():
                visit(item)
        elif isinstance(value, list):
            for item in value:
                visit(item)
        elif isinstance(value, str) and len(value.strip()) >= 3:
            names.add(value.strip())

    # Only performer/role values are names. Do not treat schema, hash, or the
    # privacy notice itself as a candidate label.
    visit(payload.get("rows", {}))
    visit(payload.get("roles", {}))
    return names


def expected_marker_frame(seconds: float) -> int:
    return max(EXPECTED_FRAME_START, round(EXPECTED_FRAME_START + seconds * EXPECTED_FPS))


def evaluate_camera(scene: Any, camera: Any, frame: int) -> tuple[tuple[float, float, float], float]:
    scene.frame_set(frame)
    bpy.context.view_layer.update()
    return tuple(float(value) for value in camera.location), float(camera.data.lens)


def audit_camera_endpoint(
    audit: Audit,
    scene: Any,
    camera: Any,
    frame: int,
    location: tuple[float, float, float],
    lens: float,
    label: str,
) -> None:
    actual_location, actual_lens = evaluate_camera(scene, camera, frame)
    audit.vector_close(actual_location, location, f"{label} location")
    audit.close(actual_lens, lens, f"{label} lens")


def audit_camera_target(
    audit: Audit,
    scene: Any,
    camera: Any,
    frame: int,
    target: tuple[float, float, float],
    label: str,
) -> None:
    scene.frame_set(frame)
    bpy.context.view_layer.update()
    forward = camera.matrix_world.to_quaternion() @ Vector((0.0, 0.0, -1.0))
    expected = Vector(target) - camera.matrix_world.translation
    audit.require(expected.length > 0.0, f"{label}: target coincides with camera")
    if expected.length > 0.0:
        expected.normalize()
        audit.require(
            forward.normalized().dot(expected) >= 0.999999,
            f"{label}: camera does not point at {target!r}",
        )


def audit_loaded_scene(args: argparse.Namespace) -> dict[str, Any]:
    audit = Audit()
    blend = args.blend.expanduser().resolve()
    topology_path = args.topology.expanduser().resolve()
    camera_plan_path = args.camera_plan.expanduser().resolve()
    conductor_fbx = args.conductor_fbx.expanduser().resolve()
    tech_fbx = args.tech_controller_fbx.expanduser().resolve()

    for path, label in (
        (blend, "Round 2 blend"),
        (topology_path, "topology"),
        (camera_plan_path, "camera plan"),
        (conductor_fbx, "conductor FBX"),
        (tech_fbx, "tech-controller FBX"),
    ):
        audit.require(path.is_file(), f"Missing {label}: {path}")
    if audit.errors:
        return {"status": "FAIL", "checks": audit.checks, "errors": audit.errors}

    topology = load_json(topology_path)
    camera_plan = load_json(camera_plan_path)
    scene = bpy.context.scene
    original_frame = scene.frame_current

    loaded_path = Path(bpy.data.filepath).resolve() if bpy.data.filepath else None
    audit.equal(loaded_path, blend, "loaded blend path")
    audit.equal(scene.name, EXPECTED_SCENE_NAME, "scene name")
    audit.equal(scene.frame_start, EXPECTED_FRAME_START, "frame start")
    audit.equal(scene.frame_end, EXPECTED_FRAME_END, "frame end")
    audit.equal(scene.render.fps, EXPECTED_FPS, "fps numerator")
    audit.close(scene.render.fps_base, 1.0, "fps base")
    audit.equal(
        (scene.render.resolution_x, scene.render.resolution_y, scene.render.resolution_percentage),
        EXPECTED_RESOLUTION,
        "production resolution",
    )
    audit.equal(scene.get("modelingRevision"), EXPECTED_MODELING_REVISION, "modeling revision")
    audit.equal(scene.get("visualMixSource"), EXPECTED_VISUAL_MIX_SOURCE, "visual mix source")
    audit.equal(bool(scene.get("privateRosterEmbedded", True)), False, "private roster embedded flag")
    audit.equal(bool(scene.get("visibleTextLabels", True)), False, "visible text labels flag")
    audit.equal(scene.get("topologySha256"), sha256(topology_path), "topology SHA-256")
    audit.equal(scene.get("conductorAssetSha256"), sha256(conductor_fbx), "conductor asset SHA-256")
    audit.equal(scene.get("techControllerAssetSha256"), sha256(tech_fbx), "tech asset SHA-256")

    seats = topology.get("seatGeometry", [])
    endpoints = topology.get("endpoints", [])
    routes = topology.get("routes", [])
    seat_by_id = {item["position_id"]: item for item in seats}
    endpoint_by_position = {item["homePositionId"]: item for item in endpoints}
    route_by_position = {item["homePositionId"]: item for item in routes}
    all_position_ids = set(seat_by_id)
    endpoint_ids = set(endpoint_by_position)
    primary_ids = {
        position_id
        for position_id, endpoint in endpoint_by_position.items()
        if endpoint["role"] == "primary"
    }
    reserve_ids = {
        position_id
        for position_id, endpoint in endpoint_by_position.items()
        if endpoint["role"] == "reserve"
    }
    non_phone_ids = all_position_ids - endpoint_ids
    audit.equal(len(seats), 59, "topology seat count")
    audit.equal(len(endpoint_ids), 36, "registered endpoint count")
    audit.equal(len(primary_ids), 30, "primary endpoint count")
    audit.equal(len(reserve_ids), 6, "reserve endpoint count")
    audit.equal(set(route_by_position), primary_ids, "routed positions")
    audit.equal(
        sum(1 for seat in seats if seat["chorus"] == "shadow"),
        28,
        "logical Shadow topology count",
    )
    audit.equal(
        sum(1 for seat in seats if seat["chorus"] == "light"),
        31,
        "logical Light topology count",
    )

    singers = [obj for obj in bpy.data.objects if obj.name.startswith("Singer_")]
    singer_by_position: dict[str, Any] = {}
    for singer in singers:
        position_id = str(singer.get("position_id", ""))
        audit.require(position_id not in singer_by_position, f"Duplicate singer position_id: {position_id!r}")
        singer_by_position[position_id] = singer
    audit.equal(len(singers), 59, "rendered singer count")
    audit.equal(set(singer_by_position), all_position_ids, "rendered singer position IDs")

    light_master = bpy.data.objects.get("MASTER_Light_Singer")
    shadow_master = bpy.data.objects.get("MASTER_Shadow_Singer")
    audit.require(light_master is not None, "Missing MASTER_Light_Singer")
    audit.require(shadow_master is not None, "Missing MASTER_Shadow_Singer")
    light_visual_ids: set[str] = set()
    shadow_visual_ids: set[str] = set()
    logical_counts = {"shadow": 0, "light": 0}
    for position_id, singer in singer_by_position.items():
        seat = seat_by_id.get(position_id)
        if seat is None:
            continue
        logical_chorus = singer.get("logical_chorus")
        visual_mesh = singer.get("visual_mesh")
        audit.equal(logical_chorus, seat["chorus"], f"{position_id} logical chorus")
        if logical_chorus in logical_counts:
            logical_counts[logical_chorus] += 1
        else:
            audit.require(False, f"{position_id} has invalid logical chorus {logical_chorus!r}")
        expected_visual = "light" if position_id in endpoint_ids else "shadow"
        audit.equal(visual_mesh, expected_visual, f"{position_id} visual mesh property")
        audit.equal(
            singer.get("endpoint_role"),
            endpoint_by_position[position_id]["role"] if position_id in endpoint_ids else "none",
            f"{position_id} endpoint role",
        )
        expected_route_id = route_by_position[position_id]["routeId"] if position_id in primary_ids else ""
        audit.equal(singer.get("route_id"), expected_route_id, f"{position_id} singer route ID")
        if visual_mesh == "light":
            light_visual_ids.add(position_id)
            if light_master is not None:
                audit.require(singer.data is light_master.data, f"{position_id} does not instance Light master data")
        elif visual_mesh == "shadow":
            shadow_visual_ids.add(position_id)
            if shadow_master is not None:
                audit.require(singer.data is shadow_master.data, f"{position_id} does not instance Shadow master data")
    audit.equal(logical_counts, {"shadow": 28, "light": 31}, "logical singer counts")
    audit.equal(light_visual_ids, endpoint_ids, "Light visual position IDs")
    audit.equal(shadow_visual_ids, non_phone_ids, "Shadow visual position IDs")

    emitters = [obj for obj in bpy.data.objects if obj.name.startswith("PhoneLED_")]
    phone_lights = [
        obj for obj in bpy.data.objects if obj.name.startswith("PhoneLight_") and obj.type == "LIGHT"
    ]
    sparks = [obj for obj in bpy.data.objects if obj.name.startswith("PhoneSpark_")]
    emitter_by_position = {obj.name.removeprefix("PhoneLED_"): obj for obj in emitters}
    light_by_position = {obj.name.removeprefix("PhoneLight_"): obj for obj in phone_lights}
    spark_ids: dict[str, set[int]] = {}
    for spark in sparks:
        stem = spark.name.removeprefix("PhoneSpark_")
        try:
            position_id, index_text = stem.rsplit("_", 1)
            spark_ids.setdefault(position_id, set()).add(int(index_text))
        except (ValueError, TypeError):
            audit.require(False, f"Malformed phone spark name: {spark.name}")
    audit.equal(len(emitters), 36, "emitter cap count")
    audit.equal(set(emitter_by_position), endpoint_ids, "emitter cap position IDs")
    audit.equal(len(phone_lights), 36, "PhoneLight object count")
    audit.equal(set(light_by_position), endpoint_ids, "PhoneLight position IDs")
    audit.equal(len(sparks), 72, "spark object count")
    audit.equal(set(spark_ids), endpoint_ids, "spark position IDs")
    for position_id in endpoint_ids:
        audit.equal(spark_ids.get(position_id), {1, 2}, f"{position_id} spark indices")

    forbidden_phone_objects = [
        obj.name
        for obj in bpy.data.objects
        if obj.name.startswith(("PhoneScreen_", "PhoneLanyard_"))
        or (
            obj.name.startswith("Phone_r")
            and not obj.name.startswith(("PhoneLED_", "PhoneLight_", "PhoneSpark_"))
        )
    ]
    audit.equal(forbidden_phone_objects, [], "procedural phone body/screen/lanyard objects")

    routed_animated_primary_ids: set[str] = set()
    nonzero_primary_ids: set[str] = set()
    dark_reserve_ids: set[str] = set()
    for position_id, led in emitter_by_position.items():
        endpoint = endpoint_by_position[position_id]
        expected_route_id = route_by_position[position_id]["routeId"] if position_id in primary_ids else ""
        audit.equal(led.get("position_id"), position_id, f"{position_id} emitter position property")
        audit.equal(led.get("endpoint_role"), endpoint["role"], f"{position_id} emitter role")
        audit.equal(led.get("route_id"), expected_route_id, f"{position_id} emitter route ID")
        audit.require(
            any(modifier.name == "Rounded_Emitter_Cap" for modifier in led.modifiers),
            f"{position_id} emitter lacks Rounded_Emitter_Cap bevel",
        )
        brightness_curve = find_fcurve(led, '["brightness"]')
        audit.require(brightness_curve is not None, f"{position_id} lacks brightness F-curve")
        values = (
            [float(point.co[1]) for point in brightness_curve.keyframe_points]
            if brightness_curve is not None
            else []
        )
        if position_id in primary_ids:
            # Three legitimate primary routes are authored as constant-dark in
            # V36. They still must carry their route identity and a complete
            # start/end brightness F-curve; nonzero output is not a primary-role
            # invariant.
            if expected_route_id and brightness_curve is not None and len(values) >= 2:
                routed_animated_primary_ids.add(position_id)
                if max(values) > 0.0:
                    nonzero_primary_ids.add(position_id)
        else:
            if expected_route_id == "" and values and all(abs(value) <= 1.0e-9 for value in values):
                dark_reserve_ids.add(position_id)
        light = light_by_position.get(position_id)
        if light is not None:
            audit.equal(light.data.type, "SPOT", f"{position_id} phone light type")
            audit.equal(bool(light.data.use_shadow), True, f"{position_id} phone light shadows")
            audit.require(has_driver(light.data, "energy"), f"{position_id} PhoneLight energy lacks driver")
    audit.equal(routed_animated_primary_ids, primary_ids, "routed animated primary phone IDs")
    audit.equal(dark_reserve_ids, reserve_ids, "dark reserve phone IDs")

    font_objects = [obj.name for obj in bpy.data.objects if obj.type == "FONT"]
    audit.equal(font_objects, [], "FONT objects")
    banned_property_fragments = ("private_performer", "private_role", "performer_name", "person_name")
    leaked_property_keys: list[str] = []
    for id_block in [scene, *bpy.data.objects]:
        for key in custom_property_keys(id_block):
            if any(fragment in key.casefold() for fragment in banned_property_fragments):
                leaked_property_keys.append(f"{id_block.name}:{key}")
    audit.equal(leaked_property_keys, [], "private/name custom properties")

    private_names = collect_private_names(args.private_roster.expanduser().resolve())
    if private_names:
        searchable_names = [obj.name.casefold() for obj in bpy.data.objects]
        rendered_name_hits = sorted(
            name
            for name in private_names
            if len(name) >= 3 and any(name.casefold() in candidate for candidate in searchable_names)
        )
        audit.equal(rendered_name_hits, [], "private names in object labels")

    conductor = bpy.data.objects.get("Conductor_Mesh")
    conductor_master = bpy.data.objects.get("MASTER_Conductor")
    tech = bpy.data.objects.get("Stage_Right_Tech_Control_Station")
    tech_master = bpy.data.objects.get("MASTER_Tech_Control_Station")
    audit.require(conductor is not None and conductor.type == "MESH", "Missing supplied Conductor_Mesh")
    audit.require(conductor_master is not None, "Missing MASTER_Conductor")
    audit.require(tech is not None and tech.type == "MESH", "Missing complete tech-control station")
    audit.require(tech_master is not None, "Missing MASTER_Tech_Control_Station")
    if conductor is not None:
        audit.equal(conductor.get("production_role"), "conductor", "conductor production role")
        audit.vector_close(conductor.location, (0.0, -5.2, 0.12), "conductor location")
        audit.close(conductor.rotation_euler.z, math.pi, "conductor Z rotation", ANGLE_TOLERANCE)
        audit.require(len(conductor.data.vertices) > 1_000_000, "Conductor mesh is not the supplied high-detail asset")
        if conductor_master is not None:
            audit.require(conductor.data is conductor_master.data, "Conductor does not instance supplied master data")
    if tech is not None:
        audit.equal(
            tech.get("production_role"),
            "technology_operator_and_control_station",
            "tech production role",
        )
        audit.equal(tech.get("stage_side"), "stage_right", "tech stage side")
        audit.equal(tech.get("audience_view_side"), "left", "tech audience side")
        audit.vector_close(tech.location, EXPECTED_TECH_LOCATION, "tech station location")
        audit.close(tech.rotation_euler.z, 0.0, "tech station Z rotation", ANGLE_TOLERANCE)
        audit.require(len(tech.data.vertices) > 1_000_000, "Tech station is not the supplied complete asset")
        if tech_master is not None:
            audit.require(tech.data is tech_master.data, "Tech station does not instance supplied master data")
        bpy.context.view_layer.update()
        tech_low, tech_high = world_bounds(tech)
        audit.require(tech_low[0] > -10.05, f"Tech station crosses stage-right shell wall: x min {tech_low[0]:.4f}")
        audit.require(tech_high[0] < 10.05, f"Tech station crosses stage-left shell wall: x max {tech_high[0]:.4f}")
        audit.require(tech_high[1] < 7.75, f"Tech station crosses back shell: y max {tech_high[1]:.4f}")
        audit.require(tech_low[1] > 5.0, f"Tech station is not fully behind chorus: y min {tech_low[1]:.4f}")
    else:
        tech_low = tech_high = None

    forbidden_v1_prefixes = (
        "Conductor_Cylinder",
        "Conductor_Sphere",
        "Technology_Operator_",
    )
    v1_primitives = [
        obj.name for obj in bpy.data.objects if obj.name.startswith(forbidden_v1_prefixes)
    ]
    audit.equal(v1_primitives, [], "Round 1 conductor/operator primitives")
    audit.require(bpy.data.objects.get("Conductor_Podium") is not None, "Missing conductor podium")
    audit.require(bpy.data.objects.get("Downstage_Conductor_Apron") is not None, "Missing conductor apron")

    pa_specs = {
        "PA_StageRight_Root": ((-5.95, 6.05, 0.0), math.radians(8.0), "PA_StageRight_Cabinet"),
        "PA_StageLeft_Root": ((5.95, 6.05, 0.0), math.radians(-8.0), "PA_StageLeft_Cabinet"),
    }
    pa_cabinets: list[str] = []
    for root_name, (location, yaw, cabinet_name) in pa_specs.items():
        root = bpy.data.objects.get(root_name)
        cabinet = bpy.data.objects.get(cabinet_name)
        audit.require(root is not None, f"Missing {root_name}")
        audit.require(cabinet is not None and cabinet.type == "MESH", f"Missing {cabinet_name}")
        if root is not None:
            audit.vector_close(root.location, location, f"{root_name} location")
            audit.close(root.rotation_euler.z, yaw, f"{root_name} yaw", ANGLE_TOLERANCE)
        if cabinet is not None:
            pa_cabinets.append(cabinet.name)
            audit.require(cabinet.parent is root, f"{cabinet_name} is not parented to its PA root")
            audit.vector_close(cabinet.location, (0.0, 0.0, 0.58), f"{cabinet_name} local location")
            audit.vector_close(cabinet.dimensions, (0.64, 0.48, 1.16), f"{cabinet_name} dimensions")
    audit.equal(sorted(pa_cabinets), ["PA_StageLeft_Cabinet", "PA_StageRight_Cabinet"], "PA cabinets")

    shots = camera_plan.get("shots", [])
    markers = sorted(scene.timeline_markers, key=lambda marker: marker.frame)
    audit.equal(camera_plan.get("schemaVersion"), "v36-3d-camera-plan-2", "camera-plan schema")
    audit.equal(camera_plan.get("framesPerSecond"), EXPECTED_FPS, "camera-plan fps")
    audit.close(camera_plan.get("durationSeconds", 0.0), 440.2, "camera-plan duration")
    audit.equal(len(shots), 30, "camera-plan shot count")
    audit.equal(len(markers), len(shots), "camera marker count")
    marker_cameras: list[Any] = []
    for index, shot in enumerate(shots):
        if index >= len(markers):
            break
        marker = markers[index]
        expected_frame = expected_marker_frame(float(shot["startSeconds"]))
        expected_marker_name = f"SHOT_{index + 1:02d}_{shot['type']}"
        expected_camera_name = f"Camera_{index + 1:02d}_{shot['type']}"
        audit.equal(marker.frame, expected_frame, f"shot {index + 1} marker frame")
        audit.equal(marker.name, expected_marker_name, f"shot {index + 1} marker name")
        audit.require(marker.camera is not None, f"{expected_marker_name} has no bound camera")
        if marker.camera is not None:
            marker_cameras.append(marker.camera)
            audit.equal(marker.camera.name, expected_camera_name, f"shot {index + 1} camera name")
            audit.equal(marker.camera.type, "CAMERA", f"shot {index + 1} bound object type")
    audit.equal(len({camera.name for camera in marker_cameras}), 30, "unique marker-bound cameras")
    if markers and markers[0].camera is not None:
        audit.require(scene.camera is markers[0].camera, "Scene camera is not the first shot camera")

    camera_by_name = {camera.name: camera for camera in marker_cameras}
    tech_camera = camera_by_name.get("Camera_03_tech_station_detail")
    audit.require(tech_camera is not None, "Missing corrected tech-station detail camera")
    if tech_camera is not None:
        audit_camera_endpoint(
            audit,
            scene,
            tech_camera,
            1704,
            (-9.75, 3.75, 2.35),
            58.0,
            "tech detail start",
        )
        audit_camera_target(
            audit,
            scene,
            tech_camera,
            1704,
            (-9.15, 6.45, 1.10),
            "tech detail start target",
        )
        audit_camera_endpoint(
            audit,
            scene,
            tech_camera,
            2100,
            (-9.65, 4.15, 2.15),
            58.0,
            "tech detail end",
        )
        audit_camera_target(
            audit,
            scene,
            tech_camera,
            2100,
            (-9.15, 6.45, 1.10),
            "tech detail end target",
        )

    context_camera = camera_by_name.get("Camera_04_stage_left_wide")
    audit.require(context_camera is not None, "Missing hard-cut stage-left context camera")
    if context_camera is not None:
        audit_camera_endpoint(
            audit,
            scene,
            context_camera,
            2101,
            (-8.80, -8.60, 3.60),
            24.0,
            "stage-left context start",
        )
        audit_camera_endpoint(
            audit,
            scene,
            context_camera,
            2832,
            (-7.20, -9.20, 3.20),
            24.0,
            "stage-left context end",
        )

    for camera_name, start_frame, end_frame in (
        ("Camera_11_rear_high_wide", 10619, 12018),
        ("Camera_22_rear_high_wide", 22619, 23418),
    ):
        camera = camera_by_name.get(camera_name)
        audit.require(camera is not None, f"Missing corrected rear camera {camera_name}")
        if camera is not None:
            audit_camera_endpoint(
                audit,
                scene,
                camera,
                start_frame,
                (0.0, 6.85, 5.80),
                28.0,
                f"{camera_name} start",
            )
            audit_camera_endpoint(
                audit,
                scene,
                camera,
                end_frame,
                (-1.40, 6.65, 5.45),
                28.0,
                f"{camera_name} end",
            )
            audit.require(
                max(evaluate_camera(scene, camera, start_frame)[0][1], evaluate_camera(scene, camera, end_frame)[0][1])
                < 7.75,
                f"{camera_name} remains behind the opaque back shell",
            )

    m104_camera = camera_by_name.get("Camera_18_center_full_static")
    audit.require(m104_camera is not None, "Missing corrected m104 full-group camera")
    if m104_camera is not None:
        audit_camera_endpoint(
            audit,
            scene,
            m104_camera,
            17969,
            (1.10, -11.60, 4.20),
            28.0,
            "m104 full-group camera",
        )

    conductor_camera = camera_by_name.get("Camera_28_conductor_profile")
    audit.require(conductor_camera is not None, "Missing conductor-profile camera")
    if conductor_camera is not None:
        audit_camera_endpoint(
            audit,
            scene,
            conductor_camera,
            25219,
            (-3.20, -5.90, 2.00),
            60.0,
            "conductor profile start",
        )
        audit_camera_endpoint(
            audit,
            scene,
            conductor_camera,
            25618,
            (-2.70, -5.70, 1.90),
            60.0,
            "conductor profile end",
        )
        audit.equal(bool(conductor_camera.data.dof.use_dof), True, "conductor profile DOF")
        audit.close(conductor_camera.data.dof.aperture_fstop, 4.0, "conductor profile f-stop")

    scene.frame_set(original_frame)
    bpy.context.view_layer.update()

    report = {
        "status": "PASS" if not audit.errors else "FAIL",
        "blend": str(blend),
        "blendSha256": sha256(blend),
        "scene": scene.name,
        "checks": audit.checks,
        "errors": audit.errors,
        "summary": {
            "singers": len(singers),
            "logicalShadow": logical_counts["shadow"],
            "logicalLight": logical_counts["light"],
            "visualLight": len(light_visual_ids),
            "visualShadow": len(shadow_visual_ids),
            "routedAnimatedPrimaryPhones": len(routed_animated_primary_ids),
            "nonzeroPrimaryPhones": len(nonzero_primary_ids),
            "darkReservePhones": len(dark_reserve_ids),
            "emitterCaps": len(emitters),
            "phoneLights": len(phone_lights),
            "sparks": len(sparks),
            "paCabinets": len(pa_cabinets),
            "cameraMarkers": len(markers),
            "techBounds": {"low": tech_low, "high": tech_high} if tech_low is not None else None,
        },
    }
    return report


def run_host(args: argparse.Namespace) -> int:
    blend = args.blend.expanduser().resolve()
    required = [
        blend,
        args.topology.expanduser().resolve(),
        args.camera_plan.expanduser().resolve(),
        args.conductor_fbx.expanduser().resolve(),
        args.tech_controller_fbx.expanduser().resolve(),
    ]
    missing = [str(path) for path in required if not path.is_file()]
    if missing:
        print(json.dumps({"status": "FAIL", "errors": [f"Missing required file: {path}" for path in missing]}, indent=2))
        return 1
    command = [
        args.blender,
        "--background",
        str(blend),
        "--python",
        str(SCRIPT_PATH),
        "--",
        "--inside-blender",
        "--blend",
        str(blend),
        "--topology",
        str(args.topology.expanduser().resolve()),
        "--camera-plan",
        str(args.camera_plan.expanduser().resolve()),
        "--private-roster",
        str(args.private_roster.expanduser().resolve()),
        "--conductor-fbx",
        str(args.conductor_fbx.expanduser().resolve()),
        "--tech-controller-fbx",
        str(args.tech_controller_fbx.expanduser().resolve()),
        "--blender",
        args.blender,
    ]
    completed = subprocess.run(command, check=False)
    return int(completed.returncode)


def main() -> int:
    args = parse_args()
    if bpy is None:
        return run_host(args)
    if not args.inside_blender:
        raise RuntimeError("Inside Blender, pass --inside-blender after the -- argument")
    report = audit_loaded_scene(args)
    print("ROUND2_SCENE_AUDIT_JSON=" + json.dumps(report, sort_keys=True))
    print(json.dumps(report, indent=2, sort_keys=True))
    if report["status"] != "PASS":
        raise RuntimeError(f"Round 2 scene audit failed with {len(report['errors'])} discrepancy(s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
