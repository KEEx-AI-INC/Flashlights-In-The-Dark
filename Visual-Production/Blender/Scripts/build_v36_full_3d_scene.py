#!/usr/bin/env python3
"""Build the second-round V36 59-singer cinematic Blender scene.

Run with Blender 5.2 or newer:

  blender --background --python build_v36_full_3d_scene.py -- \
    --animation-data /path/to/v36-3d-animation-data.json \
    --output /path/to/private/FlashlightsInTheDark_V36_Full3D.blend

The production scene deliberately contains no performer names or rendered text.
Singer appearance is device-based: every registered phone holder uses the
Light singer mesh (which includes the hanging phone), while non-phone positions
use the Shadow singer mesh. The distributed endpoint topology therefore creates
the requested intermingled stage pattern. Show-control chorus, lane, endpoint,
and route metadata remain unchanged.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
from pathlib import Path
import sys

import bpy
from mathutils import Vector


REPO_ROOT = Path(__file__).resolve().parents[3]
VISUAL_ROOT = REPO_ROOT / "Visual-Production"
ASSET_ROOT = VISUAL_ROOT / "Assets" / "3D" / "Meshy"
BLENDER_ROOT = VISUAL_ROOT / "Blender"
TOPOLOGY_PATH = REPO_ROOT / "Show-Control" / "Topology" / "FlashlightsInTheDark_v36_36PhoneTopology.json"
CAMERA_PLAN_PATH = BLENDER_ROOT / "V36-Full-3D-Demo" / "camera-plan.json"
REFERENCE_AUDIO_PATH = BLENDER_ROOT / "References" / "FlashlightsInTheDark_v36_NormalPrimer_48k_24bit.wav"
LIGHT_FBX = ASSET_ROOT / "LightChorus" / "Meshy_AI_The_Faceless_Reader_0901131452_texture_fbx" / "Meshy_AI_The_Faceless_Reader_0901131452_texture.fbx"
SHADOW_FBX = ASSET_ROOT / "ShadowChorus" / "Meshy_AI_The_Faceless_Reader_0901131722_texture_fbx" / "Meshy_AI_The_Faceless_Reader_0901131722_texture.fbx"
CONDUCTOR_FBX = ASSET_ROOT / "Conductor" / "Meshy_AI_Silent_Maestro_0901174242_texture_fbx" / "Meshy_AI_Silent_Maestro_0901174242_texture.fbx"
TECH_CONTROLLER_FBX = ASSET_ROOT / "TechController" / "Meshy_AI_The_Faceless_Operator_0901181923_texture_fbx" / "Meshy_AI_The_Faceless_Operator_0901181923_texture.fbx"
DEFAULT_OUTPUT = BLENDER_ROOT / "Scenes" / "Private" / "FlashlightsInTheDark_V36_Full3D_Round2_4K60HDR.blend"

FPS = 60
FRAME_START = 1
FRAME_END = 26412
DURATION_SECONDS = 440.2
PRODUCTION_STANDING_HEIGHT = 1.76
MESHY_REFERENCE_STANDING_HEIGHT = 1.6764
STAGE_WIDTH = 19.0
ROW_DEPTH_METERS = 1.35
CURVE_DEPTH_METERS = 1.35
RISER_HEIGHT_BY_TOPOLOGY_ROW = {4: 0.0, 3: 0.3048, 2: 0.6096, 1: 0.9144}
DEPTH_INDEX_BY_TOPOLOGY_ROW = {4: 0, 3: 1, 2: 2, 1: 3}
CONDUCTOR_POSITION = Vector((0.0, -5.2, 0.0))
SCENE_NAME = "V36_Full_3D_Round2"
MODELING_REVISION = "round2-device-based-mesh-mix"
VISUAL_MIX_SOURCE = "authoritative-v36-36-phone-endpoint-topology"


def parse_args() -> argparse.Namespace:
    argv = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else []
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--animation-data", type=Path, required=True)
    parser.add_argument("--topology", type=Path, default=TOPOLOGY_PATH)
    parser.add_argument("--camera-plan", type=Path, default=CAMERA_PLAN_PATH)
    parser.add_argument("--audio", type=Path, default=REFERENCE_AUDIO_PATH)
    parser.add_argument("--conductor-fbx", type=Path, default=CONDUCTOR_FBX)
    parser.add_argument("--tech-controller-fbx", type=Path, default=TECH_CONTROLLER_FBX)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--samples", type=int, default=128)
    parser.add_argument("--noise-threshold", type=float, default=0.005)
    parser.add_argument("--haze-density", type=float, default=0.0015)
    parser.add_argument("--preview-resolution-percent", type=int, default=100)
    return parser.parse_args(argv)


def load_json(path: Path) -> dict:
    return json.loads(path.resolve().read_text(encoding="utf-8"))


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def look_at(obj: bpy.types.Object, target: Vector) -> None:
    obj.rotation_euler = (target - obj.location).to_track_quat("-Z", "Y").to_euler()


def iter_action_fcurves(action):
    """Yield F-curves from legacy and Blender 5.2 layered Actions."""
    if hasattr(action, "fcurves"):
        yield from action.fcurves
        return
    for layer in action.layers:
        for strip in layer.strips:
            for channelbag in strip.channelbags:
                yield from channelbag.fcurves


def new_collection(scene: bpy.types.Scene, name: str, parent=None) -> bpy.types.Collection:
    collection = bpy.data.collections.new(name)
    (parent or scene.collection).children.link(collection)
    return collection


def move_to_collection(obj: bpy.types.Object, collection: bpy.types.Collection) -> None:
    for current in list(obj.users_collection):
        current.objects.unlink(obj)
    collection.objects.link(obj)


def create_cylinder_between(name, start, end, radius, material, collection, vertices=12):
    vector = end - start
    length = vector.length
    bpy.ops.mesh.primitive_cylinder_add(
        vertices=vertices,
        radius=radius,
        depth=length,
        location=(start + end) * 0.5,
    )
    cylinder = bpy.context.object
    cylinder.name = name
    cylinder.rotation_euler = vector.to_track_quat("Z", "Y").to_euler()
    move_to_collection(cylinder, collection)
    cylinder.data.materials.append(material)
    return cylinder


def make_principled_material(name: str, color, metallic=0.0, roughness=0.5):
    material = bpy.data.materials.new(name)
    material.use_nodes = True
    shader = material.node_tree.nodes.get("Principled BSDF")
    shader.inputs["Base Color"].default_value = (*color, 1.0)
    shader.inputs["Metallic"].default_value = metallic
    shader.inputs["Roughness"].default_value = roughness
    return material


def srgb_channel_to_linear(value: float) -> float:
    value = max(0.0, min(1.0, float(value)))
    if value <= 0.04045:
        return value / 12.92
    return ((value + 0.055) / 1.055) ** 2.4


def normalized_srgb_to_linear(color) -> tuple[float, float, float]:
    return tuple(srgb_channel_to_linear(value) for value in color[:3])


def bind_pbr_material(mesh: bpy.types.Object, fbx_path: Path, name: str):
    texture_root = fbx_path.parent
    texture_paths = {
        "base": texture_root / f"{fbx_path.stem}.png",
        "metallic": texture_root / f"{fbx_path.stem}_metallic.png",
        "normal": texture_root / f"{fbx_path.stem}_normal.png",
        "roughness": texture_root / f"{fbx_path.stem}_roughness.png",
    }
    missing = [str(path) for path in texture_paths.values() if not path.is_file()]
    if missing:
        raise RuntimeError(f"Missing PBR textures: {missing}")
    material = bpy.data.materials.new(name)
    material.use_nodes = True
    nodes = material.node_tree.nodes
    links = material.node_tree.links
    nodes.clear()
    output = nodes.new("ShaderNodeOutputMaterial")
    shader = nodes.new("ShaderNodeBsdfPrincipled")
    shader.inputs["Roughness"].default_value = 0.55
    links.new(shader.outputs["BSDF"], output.inputs["Surface"])

    def image_node(label, path, non_color=False):
        image = bpy.data.images.load(str(path), check_existing=True)
        image.colorspace_settings.name = "Non-Color" if non_color else "sRGB"
        node = nodes.new("ShaderNodeTexImage")
        node.label = label
        node.image = image
        return node

    base = image_node("Base Color", texture_paths["base"])
    metallic = image_node("Metallic", texture_paths["metallic"], True)
    roughness = image_node("Roughness", texture_paths["roughness"], True)
    normal = image_node("Normal", texture_paths["normal"], True)
    normal_map = nodes.new("ShaderNodeNormalMap")
    normal_map.inputs["Strength"].default_value = 0.65
    links.new(base.outputs["Color"], shader.inputs["Base Color"])
    links.new(metallic.outputs["Color"], shader.inputs["Metallic"])
    links.new(roughness.outputs["Color"], shader.inputs["Roughness"])
    links.new(normal.outputs["Color"], normal_map.inputs["Color"])
    links.new(normal_map.outputs["Normal"], shader.inputs["Normal"])
    mesh.data.materials.clear()
    mesh.data.materials.append(material)
    return material


def bounds(objects):
    points = [obj.matrix_world @ Vector(corner) for obj in objects if obj.type == "MESH" for corner in obj.bound_box]
    if not points:
        raise RuntimeError("Imported FBX did not contain a mesh")
    low = Vector(tuple(min(point[index] for point in points) for index in range(3)))
    high = Vector(tuple(max(point[index] for point in points) for index in range(3)))
    return low, high


def import_master(
    fbx_path: Path,
    name: str,
    masters: bpy.types.Collection,
    *,
    target_height: float | None = PRODUCTION_STANDING_HEIGHT,
    scale_factor: float | None = None,
) -> bpy.types.Object:
    before = set(bpy.data.objects)
    bpy.ops.wm.fbx_import(filepath=str(fbx_path))
    imported = list(set(bpy.data.objects) - before)
    meshes = [obj for obj in imported if obj.type == "MESH"]
    if not meshes:
        raise RuntimeError(f"No mesh in {fbx_path}")
    master = max(meshes, key=lambda obj: len(obj.data.polygons))
    for obj in imported:
        if obj is not master:
            bpy.data.objects.remove(obj, do_unlink=True)
    low, high = bounds([master])
    if scale_factor is not None:
        scale = scale_factor
    elif target_height is not None:
        scale = target_height / (high.z - low.z)
    else:
        scale = 1.0
    master.scale *= scale
    bpy.context.view_layer.objects.active = master
    master.select_set(True)
    bpy.ops.object.transform_apply(location=False, rotation=False, scale=True)
    master.select_set(False)
    low, _ = bounds([master])
    master.location.z -= low.z
    master.name = name
    bind_pbr_material(master, fbx_path, f"{name}_PBR")
    move_to_collection(master, masters)
    master.hide_viewport = True
    master.hide_render = True
    return master


def shell_depth(normalized_x: float) -> float:
    normalized = max(-0.999999, min(0.999999, (normalized_x - 0.5) / 0.445))
    source_curve = 0.60 - 0.43 * math.sqrt(1.0 - normalized * normalized)
    return (source_curve - 0.17) / 0.43 * CURVE_DEPTH_METERS


def seat_world(item: dict) -> Vector:
    row = int(item["row"])
    x = (float(item["normalized_x"]) - 0.5) * STAGE_WIDTH
    y = DEPTH_INDEX_BY_TOPOLOGY_ROW[row] * ROW_DEPTH_METERS + shell_depth(float(item["normalized_x"]))
    z = RISER_HEIGHT_BY_TOPOLOGY_ROW[row]
    return Vector((x, y, z))


def create_curved_riser(scene, collection, row, color_material):
    height = RISER_HEIGHT_BY_TOPOLOGY_ROW[row]
    if height <= 0:
        return None
    samples = 33
    half_width = STAGE_WIDTH * 0.47
    strip_half_depth = 0.48
    top_front = []
    top_back = []
    for index in range(samples):
        x = -half_width + 2 * half_width * index / (samples - 1)
        normalized_x = x / STAGE_WIDTH + 0.5
        center_y = DEPTH_INDEX_BY_TOPOLOGY_ROW[row] * ROW_DEPTH_METERS + shell_depth(normalized_x)
        top_front.append((x, center_y - strip_half_depth, height))
        top_back.append((x, center_y + strip_half_depth, height))
    vertices = top_front + top_back + [(x, y, 0.0) for x, y, _ in top_front] + [(x, y, 0.0) for x, y, _ in top_back]
    faces = []
    for index in range(samples - 1):
        faces.append((index, index + 1, samples + index + 1, samples + index))
        faces.append((2 * samples + index, 3 * samples + index, 3 * samples + index + 1, 2 * samples + index + 1))
        faces.append((index, 2 * samples + index, 2 * samples + index + 1, index + 1))
        faces.append((samples + index, samples + index + 1, 3 * samples + index + 1, 3 * samples + index))
    faces.extend(
        [
            (0, samples, 3 * samples, 2 * samples),
            (samples - 1, 2 * samples - 1, 4 * samples - 1, 3 * samples - 1),
        ]
    )
    mesh = bpy.data.meshes.new(f"Riser_R{row}_Mesh")
    mesh.from_pydata(vertices, [], faces)
    mesh.update()
    obj = bpy.data.objects.new(f"Riser_R{row}_{round(height / 0.0254)}in", mesh)
    collection.objects.link(obj)
    obj.data.materials.append(color_material)
    return obj


def create_environment(scene, environment_collection, haze_density):
    stage_material = make_principled_material("Stage_Black_Oak", (0.012, 0.016, 0.022), metallic=0.05, roughness=0.54)
    riser_material = make_principled_material("Riser_Black_Matte", (0.018, 0.021, 0.028), roughness=0.62)
    wall_material = make_principled_material("Hall_Charcoal", (0.007, 0.009, 0.014), roughness=0.78)

    bpy.ops.mesh.primitive_cube_add(location=(0, 2.7, -0.11), scale=(10.5, 5.6, 0.11))
    stage = bpy.context.object
    stage.name = "Concert_Stage"
    move_to_collection(stage, environment_collection)
    stage.data.materials.append(stage_material)
    # Continue the stage under the conductor. Round 1 ended the modeled deck
    # behind the conductor, which made the foreground figure appear to float in
    # black space from low house angles.
    bpy.ops.mesh.primitive_cube_add(location=(0, -4.65, -0.11), scale=(10.5, 1.75, 0.11))
    apron = bpy.context.object
    apron.name = "Downstage_Conductor_Apron"
    move_to_collection(apron, environment_collection)
    apron.data.materials.append(stage_material)
    bpy.ops.mesh.primitive_cube_add(location=(0, -6.42, -0.32), scale=(10.5, 0.12, 0.22))
    fascia = bpy.context.object
    fascia.name = "Downstage_Apron_Fascia"
    move_to_collection(fascia, environment_collection)
    fascia.data.materials.append(riser_material)
    for row in (1, 2, 3):
        create_curved_riser(scene, environment_collection, row, riser_material)

    bpy.ops.mesh.primitive_cube_add(location=(0, 7.9, 4.0), scale=(10.5, 0.15, 4.0))
    back_wall = bpy.context.object
    back_wall.name = "Acoustic_Shell_Back"
    move_to_collection(back_wall, environment_collection)
    back_wall.data.materials.append(wall_material)
    panel_materials = (
        make_principled_material("Shell_Panel_BlueBlack", (0.012, 0.018, 0.030), roughness=0.72),
        make_principled_material("Shell_Panel_WarmBlack", (0.024, 0.015, 0.012), roughness=0.72),
    )
    for index, x in enumerate((-8.4, -6.3, -4.2, -2.1, 0.0, 2.1, 4.2, 6.3, 8.4)):
        bpy.ops.mesh.primitive_cube_add(location=(x, 7.66, 3.75), scale=(0.76, 0.07, 2.85))
        panel = bpy.context.object
        panel.name = f"Acoustic_Shell_Panel_{index + 1:02d}"
        move_to_collection(panel, environment_collection)
        panel.data.materials.append(panel_materials[index % 2])
    for x in (-10.2, 10.2):
        bpy.ops.mesh.primitive_cube_add(location=(x, 2.6, 3.6), scale=(0.15, 5.4, 3.6))
        wall = bpy.context.object
        wall.name = f"Acoustic_Shell_Side_{'L' if x < 0 else 'R'}"
        move_to_collection(wall, environment_collection)
        wall.data.materials.append(wall_material)

    if haze_density > 0:
        bpy.ops.mesh.primitive_cube_add(location=(0, 2.5, 3.8), scale=(10.0, 6.0, 3.8))
        haze = bpy.context.object
        haze.name = "Stage_Haze_Volume"
        move_to_collection(haze, environment_collection)
        material = bpy.data.materials.new("Stage_Haze")
        material.use_nodes = True
        nodes = material.node_tree.nodes
        links = material.node_tree.links
        nodes.clear()
        output = nodes.new("ShaderNodeOutputMaterial")
        volume = nodes.new("ShaderNodeVolumePrincipled")
        volume.inputs["Density"].default_value = haze_density
        volume.inputs["Anisotropy"].default_value = 0.35
        links.new(volume.outputs["Volume"], output.inputs["Volume"])
        haze.data.materials.append(material)
        haze.display_type = "WIRE"


def create_house_lighting(scene, collection):
    lights = []
    specs = [
        ("House_Key_Left", (-7.5, -2.5, 8.0), (0.28, 0.36, 0.50), 550, 6.0, (2.5, 2.0, 1.3)),
        ("House_Key_Right", (7.5, -2.5, 8.0), (0.55, 0.32, 0.18), 500, 6.0, (-2.5, 2.0, 1.3)),
        ("Shell_Top", (0.0, 4.5, 9.0), (0.36, 0.39, 0.45), 650, 7.0, (0.0, 2.0, 1.3)),
        ("Rear_Rim_Stage_Right", (-7.2, 6.6, 6.6), (0.20, 0.30, 0.48), 350, 4.0, (-2.0, 1.5, 1.5)),
        ("Rear_Rim_Stage_Left", (7.2, 6.6, 6.6), (0.52, 0.30, 0.18), 380, 4.0, (2.0, 1.5, 1.5)),
    ]
    for name, location, color, energy, size, target in specs:
        data = bpy.data.lights.new(name, "AREA")
        data.energy = energy
        data.color = color
        data.shape = "DISK"
        data.size = size
        obj = bpy.data.objects.new(name, data)
        collection.objects.link(obj)
        obj.location = location
        look_at(obj, Vector(target))
        obj["base_energy"] = energy
        lights.append(obj)
    # Preserve readable silhouettes while the authored phones remain dark.
    fade_start = 1 + 426.961019608 * FPS
    fade_end = 1 + 430.473104 * FPS
    for obj in lights:
        obj.data.energy = obj["base_energy"] * 0.55
        obj.data.keyframe_insert("energy", frame=FRAME_START)
        obj.data.keyframe_insert("energy", frame=fade_start)
        obj.data.energy = 0.0
        obj.data.keyframe_insert("energy", frame=fade_end)
        obj.data.keyframe_insert("energy", frame=FRAME_END)
    return lights


def create_pa_speakers(scene, collection):
    """Create two understated PA cabinets behind the outer back-row singers."""

    cabinet_material = make_principled_material("PA_Cabinet_Black", (0.006, 0.007, 0.009), roughness=0.58)
    grille_material = make_principled_material("PA_Grille_Charcoal", (0.015, 0.017, 0.020), metallic=0.12, roughness=0.78)
    cone_material = make_principled_material("PA_Driver_Cone", (0.003, 0.004, 0.005), roughness=0.44)
    trim_material = make_principled_material("PA_Driver_Trim", (0.025, 0.027, 0.030), metallic=0.25, roughness=0.42)
    speakers = []
    for x, stage_side, yaw_degrees in ((-5.95, "stage_right", 8.0), (5.95, "stage_left", -8.0)):
        prefix = f"PA_{stage_side.title().replace('_', '')}"
        root = bpy.data.objects.new(f"{prefix}_Root", None)
        collection.objects.link(root)
        root.location = (x, 6.05, 0.0)
        root.rotation_euler.z = math.radians(yaw_degrees)
        bpy.ops.mesh.primitive_cube_add(location=(0, 0, 0.58), scale=(0.32, 0.24, 0.58))
        cabinet = bpy.context.object
        cabinet.name = f"{prefix}_Cabinet"
        move_to_collection(cabinet, collection)
        cabinet.parent = root
        cabinet.data.materials.append(cabinet_material)
        cabinet["stage_side"] = stage_side
        speakers.append(cabinet)

        bpy.ops.mesh.primitive_cube_add(location=(0, -0.247, 0.58), scale=(0.28, 0.015, 0.52))
        grille = bpy.context.object
        grille.name = f"{prefix}_Grille"
        move_to_collection(grille, collection)
        grille.parent = root
        grille.data.materials.append(grille_material)
        for driver_index, (z, radius) in enumerate(((0.38, 0.17), (0.82, 0.12)), start=1):
            bpy.ops.mesh.primitive_cylinder_add(
                vertices=48,
                radius=radius + 0.035,
                depth=0.030,
                location=(0, -0.270, z),
                rotation=(math.radians(90), 0, 0),
            )
            trim = bpy.context.object
            trim.name = f"{prefix}_Driver_{driver_index}_Trim"
            move_to_collection(trim, collection)
            trim.parent = root
            trim.data.materials.append(trim_material)
            bpy.ops.mesh.primitive_cylinder_add(
                vertices=48,
                radius=radius,
                depth=0.035,
                location=(0, -0.292, z),
                rotation=(math.radians(90), 0, 0),
            )
            cone = bpy.context.object
            cone.name = f"{prefix}_Driver_{driver_index}_Cone"
            move_to_collection(cone, collection)
            cone.parent = root
            cone.data.materials.append(cone_material)
    return speakers


def stable_variation(position_id: str) -> tuple[float, float]:
    digest = hashlib.sha256(position_id.encode("utf-8")).digest()
    height = 0.97 + digest[0] / 255.0 * 0.06
    yaw = math.radians(-1.8 + digest[1] / 255.0 * 3.6)
    return height, yaw


def visual_mesh_assignments(topology: dict) -> dict[str, str]:
    """Return the Round-2 device-based appearance assignment."""

    phone_positions = {item["homePositionId"] for item in topology["endpoints"]}
    assignments = {
        item["position_id"]: "light" if item["position_id"] in phone_positions else "shadow"
        for item in topology["seatGeometry"]
    }
    if len(assignments) != len(topology["seatGeometry"]):
        raise RuntimeError("Round-2 visual mesh assignment did not cover all seats")
    if any(assignments[item["homePositionId"]] != "light" for item in topology["endpoints"]):
        raise RuntimeError("Every registered phone holder must use the Light singer mesh")
    return assignments


def create_singers(scene, topology, shadow_master, light_master, singer_root):
    row_collections = {
        4: new_collection(scene, "R4_FRONT_STAGE_0IN", singer_root),
        3: new_collection(scene, "R3_SECOND_ROW_12IN", singer_root),
        2: new_collection(scene, "R2_THIRD_ROW_24IN", singer_root),
        1: new_collection(scene, "R1_BACK_ROW_36IN", singer_root),
    }
    endpoints = {item["homePositionId"]: item for item in topology["endpoints"]}
    routes = {item["homePositionId"]: item for item in topology["routes"]}
    visual_assignments = visual_mesh_assignments(topology)
    singers = {}
    for seat in topology["seatGeometry"]:
        position_id = seat["position_id"]
        row = int(seat["row"])
        visual_mesh = visual_assignments[position_id]
        source = shadow_master if visual_mesh == "shadow" else light_master
        singer = source.copy()
        singer.data = source.data
        singer.hide_viewport = False
        singer.hide_render = False
        singer.name = f"Singer_{position_id}_{visual_mesh.title()}"
        row_collections[row].objects.link(singer)
        singer.location = seat_world(seat)
        height_scale, yaw_variation = stable_variation(position_id)
        singer.scale = (height_scale,) * 3
        dx = CONDUCTOR_POSITION.x - singer.location.x
        dy = CONDUCTOR_POSITION.y - singer.location.y
        singer.rotation_euler.z = math.atan2(dx, -dy) + yaw_variation
        singer["position_id"] = position_id
        singer["logical_chorus"] = seat["chorus"]
        singer["visual_mesh"] = visual_mesh
        singer["visual_mix_source"] = VISUAL_MIX_SOURCE
        singer["lane_key"] = seat.get("lane_key") or ""
        singer["topology_row"] = row
        singer["physical_riser_inches"] = round(RISER_HEIGHT_BY_TOPOLOGY_ROW[row] / 0.0254)
        endpoint = endpoints.get(position_id)
        route = routes.get(position_id)
        singer["endpoint_role"] = endpoint["role"] if endpoint else "none"
        singer["route_id"] = route["routeId"] if route else ""
        singers[position_id] = singer
    return singers


def initial_phone_color(route):
    keys = route.get("phoneColorKeyframes", []) if route else []
    if keys:
        return normalized_srgb_to_linear(keys[0][1:4])
    return normalized_srgb_to_linear((1.0, 248.0 / 255.0, 214.0 / 255.0))


def add_brightness_driver(node_input, led, multiplier):
    driver = node_input.driver_add("default_value").driver
    variable = driver.variables.new()
    variable.name = "b"
    variable.type = "SINGLE_PROP"
    variable.targets[0].id = led
    variable.targets[0].data_path = '["brightness"]'
    driver.expression = f"max(0.0,b)*{float(multiplier)}"


def add_led_property_driver(owner, data_path, index, led, property_name, expression=None):
    driver = owner.driver_add(data_path, index).driver
    variable = driver.variables.new()
    variable.name = "v"
    variable.type = "SINGLE_PROP"
    variable.targets[0].id = led
    variable.targets[0].data_path = f'["{property_name}"]'
    driver.expression = expression or "v"


def create_emission_material(name, led, color):
    material = bpy.data.materials.new(name)
    material.use_nodes = True
    nodes = material.node_tree.nodes
    links = material.node_tree.links
    nodes.clear()
    output = nodes.new("ShaderNodeOutputMaterial")
    emission = nodes.new("ShaderNodeEmission")
    emission.inputs["Color"].default_value = (*color, 1.0)
    for index, property_name in enumerate(("color_r", "color_g", "color_b")):
        add_led_property_driver(emission.inputs["Color"], "default_value", index, led, property_name)
    add_brightness_driver(emission.inputs["Strength"], led, 28.0)
    links.new(emission.outputs["Emission"], output.inputs["Surface"])
    return material


def create_spark_material(name, led):
    material = bpy.data.materials.new(name)
    material.use_nodes = True
    nodes = material.node_tree.nodes
    links = material.node_tree.links
    nodes.clear()
    output = nodes.new("ShaderNodeOutputMaterial")
    emission = nodes.new("ShaderNodeEmission")
    for index, property_name in enumerate(("color_r", "color_g", "color_b")):
        add_led_property_driver(emission.inputs["Color"], "default_value", index, led, property_name)
    driver = emission.inputs["Strength"].driver_add("default_value").driver
    brightness = driver.variables.new()
    brightness.name = "b"
    brightness.type = "SINGLE_PROP"
    brightness.targets[0].id = led
    brightness.targets[0].data_path = '["brightness"]'
    sparkle = driver.variables.new()
    sparkle.name = "s"
    sparkle.type = "SINGLE_PROP"
    sparkle.targets[0].id = led
    sparkle.targets[0].data_path = '["sparkle"]'
    driver.expression = "max(0.0,b)*max(0.0,(s-0.5)/0.5)*165.0"
    links.new(emission.outputs["Emission"], output.inputs["Surface"])
    return material


def apply_brightness_keyframes(led, keyframes):
    led["brightness"] = 0.0
    if not keyframes:
        led.keyframe_insert(data_path='["brightness"]', frame=FRAME_START)
        led.keyframe_insert(data_path='["brightness"]', frame=FRAME_END)
    else:
        for frame, value in keyframes:
            led["brightness"] = float(value)
            led.keyframe_insert(data_path='["brightness"]', frame=float(frame))
    action = led.animation_data.action if led.animation_data else None
    if action:
        for curve in iter_action_fcurves(action):
            for point in curve.keyframe_points:
                point.interpolation = "LINEAR"
            curve.extrapolation = "CONSTANT"


def apply_phone_color_keyframes(led, keyframes):
    if not keyframes:
        return
    for frame, red, green, blue in keyframes:
        linear = normalized_srgb_to_linear((red, green, blue))
        for property_name, value in zip(("color_r", "color_g", "color_b"), linear):
            led[property_name] = value
            led.keyframe_insert(data_path=f'["{property_name}"]', frame=float(frame))
    action = led.animation_data.action if led.animation_data else None
    if action:
        for curve in iter_action_fcurves(action):
            for point in curve.keyframe_points:
                point.interpolation = "LINEAR"
            curve.extrapolation = "CONSTANT"


def apply_sparkle_keyframes(led, keyframes):
    led["sparkle"] = 0.0
    if not keyframes:
        led.keyframe_insert(data_path='["sparkle"]', frame=FRAME_START)
        led.keyframe_insert(data_path='["sparkle"]', frame=FRAME_END)
    else:
        for frame, value in keyframes:
            led["sparkle"] = float(value)
            led.keyframe_insert(data_path='["sparkle"]', frame=float(frame))
    action = led.animation_data.action if led.animation_data else None
    if action:
        for curve in iter_action_fcurves(action):
            for point in curve.keyframe_points:
                point.interpolation = "LINEAR"
            curve.extrapolation = "CONSTANT"


def create_phone_rig(scene, collection, singer, seat, endpoint, route_data):
    """Overlay the animated emitter on the phone baked into the Light mesh.

    The Light singer asset already includes the lanyard and phone body. Round 1
    added a second procedural body, screen, and lanyard, producing overlapping
    hardware. Round 2 retains only a small rounded emitter cap, its local light,
    and authored sparkles.
    """

    rotation = singer.rotation_euler.to_matrix()
    forward = rotation @ Vector((0.0, -1.0, 0.0))
    forward.z = 0.0
    forward.normalize()
    yaw = singer.rotation_euler.z
    lateral = rotation @ Vector((1.0, 0.0, 0.0))
    lateral.z = 0.0
    lateral.normalize()
    # Audited directly against the Light FBX: this is the top emitter edge of
    # its baked hanging phone in unscaled singer-local coordinates.
    led_position = singer.matrix_world @ Vector((-0.006, -0.337, 1.420))
    bpy.ops.mesh.primitive_cube_add(location=led_position, scale=(0.021, 0.006, 0.004), rotation=(0, 0, yaw))
    led = bpy.context.object
    led.name = f"PhoneLED_{seat['position_id']}"
    move_to_collection(led, collection)
    bevel = led.modifiers.new("Rounded_Emitter_Cap", "BEVEL")
    bevel.width = 0.003
    bevel.segments = 3
    led["position_id"] = seat["position_id"]
    led["endpoint_role"] = endpoint["role"]
    led["route_id"] = route_data["routeId"] if route_data else ""
    color = initial_phone_color(route_data or {})
    led["color_r"], led["color_g"], led["color_b"] = color
    led["sparkle"] = 0.0
    led.data.materials.append(create_emission_material(f"PhoneLED_{seat['position_id']}_Emission", led, color))

    light_data = bpy.data.lights.new(f"PhoneLight_{seat['position_id']}", "SPOT")
    light_data.spot_size = math.radians(56.0)
    light_data.spot_blend = 0.65
    light_data.shadow_soft_size = 0.045
    light_data.use_shadow = True
    light_data.color = color
    for index, property_name in enumerate(("color_r", "color_g", "color_b")):
        add_led_property_driver(light_data, "color", index, led, property_name)
    light = bpy.data.objects.new(f"PhoneLight_{seat['position_id']}", light_data)
    collection.objects.link(light)
    light.location = led_position
    look_at(light, led_position + forward * 4.5 + Vector((0.0, 0.0, -0.8)))
    driver = light_data.driver_add("energy").driver
    variable = driver.variables.new()
    variable.name = "b"
    variable.type = "SINGLE_PROP"
    variable.targets[0].id = led
    variable.targets[0].data_path = '["brightness"]'
    driver.expression = "max(0.0,b)*44.0"
    apply_brightness_keyframes(led, route_data.get("keyframes", []) if route_data else [])
    apply_phone_color_keyframes(led, route_data.get("phoneColorKeyframes", []) if route_data else [])
    apply_sparkle_keyframes(led, route_data.get("sparkleStrengthKeyframes", []) if route_data else [])

    spark_material = create_spark_material(f"PhoneSpark_{seat['position_id']}_Emission", led)
    digest = hashlib.sha256(f"spark:{seat['position_id']}".encode("utf-8")).digest()
    for spark_index, sign in enumerate((-1.0, 1.0), start=1):
        lateral_offset = sign * (0.010 + digest[spark_index] / 255.0 * 0.009)
        vertical_offset = 0.004 + digest[spark_index + 2] / 255.0 * 0.018
        bpy.ops.mesh.primitive_ico_sphere_add(
            subdivisions=1,
            radius=0.0035,
            location=led_position + lateral * lateral_offset + forward * 0.004 + Vector((0, 0, vertical_offset)),
        )
        spark = bpy.context.object
        spark.name = f"PhoneSpark_{seat['position_id']}_{spark_index}"
        move_to_collection(spark, collection)
        spark.data.materials.append(spark_material)
    return led, light


def create_phones(scene, topology, animation_data, singers, phone_collection):
    seats = {item["position_id"]: item for item in topology["seatGeometry"]}
    routes = {item["homePositionId"]: item for item in animation_data["routes"]}
    phone_rigs = {}
    for endpoint in topology["endpoints"]:
        position_id = endpoint["homePositionId"]
        phone_rigs[position_id] = create_phone_rig(
            scene,
            phone_collection,
            singers[position_id],
            seats[position_id],
            endpoint,
            routes.get(position_id),
        )
    return phone_rigs


def create_conductor_and_operator(scene, collection, lighting_collection, conductor_master, tech_master):
    """Place the supplied conductor and complete stage-right control station."""

    podium_material = make_principled_material("Conductor_Podium_Black", (0.010, 0.012, 0.016), metallic=0.16, roughness=0.42)
    podium_trim = make_principled_material("Conductor_Podium_Trim", (0.055, 0.040, 0.018), metallic=0.62, roughness=0.28)
    bpy.ops.mesh.primitive_cylinder_add(vertices=64, radius=0.62, depth=0.12, location=(*CONDUCTOR_POSITION.xy, 0.06))
    podium = bpy.context.object
    podium.name = "Conductor_Podium"
    move_to_collection(podium, collection)
    podium.data.materials.append(podium_material)
    bpy.ops.mesh.primitive_torus_add(
        major_radius=0.57,
        minor_radius=0.012,
        major_segments=64,
        minor_segments=12,
        location=(*CONDUCTOR_POSITION.xy, 0.125),
    )
    trim = bpy.context.object
    trim.name = "Conductor_Podium_Trim"
    move_to_collection(trim, collection)
    trim.data.materials.append(podium_trim)

    conductor = conductor_master.copy()
    conductor.data = conductor_master.data
    conductor.name = "Conductor_Mesh"
    conductor.hide_viewport = False
    conductor.hide_render = False
    collection.objects.link(conductor)
    conductor.location = CONDUCTOR_POSITION + Vector((0, 0, 0.12))
    conductor.rotation_euler.z = math.pi
    conductor["production_role"] = "conductor"

    tech = tech_master.copy()
    tech.data = tech_master.data
    tech.name = "Stage_Right_Tech_Control_Station"
    tech.hide_viewport = False
    tech.hide_render = False
    collection.objects.link(tech)
    tech.location = Vector((-9.15, 6.45, 0.0))
    tech.rotation_euler.z = 0.0
    tech["production_role"] = "technology_operator_and_control_station"
    tech["stage_side"] = "stage_right"
    tech["audience_view_side"] = "left"

    role_lights = []
    conductor_data = bpy.data.lights.new("Conductor_Soft_Key", "SPOT")
    conductor_data.energy = 260.0
    conductor_data.color = (1.0, 0.48, 0.20)
    conductor_data.spot_size = math.radians(38.0)
    conductor_data.spot_blend = 0.72
    conductor_data.shadow_soft_size = 0.38
    conductor_light = bpy.data.objects.new("Conductor_Soft_Key", conductor_data)
    lighting_collection.objects.link(conductor_light)
    conductor_light.location = Vector((-3.3, -7.6, 5.8))
    look_at(conductor_light, CONDUCTOR_POSITION + Vector((0, 0, 1.0)))
    role_lights.append(conductor_light)

    tech_data = bpy.data.lights.new("Tech_Station_Soft_Fill", "AREA")
    tech_data.energy = 85.0
    tech_data.color = (0.10, 0.30, 1.0)
    tech_data.shape = "DISK"
    tech_data.size = 1.5
    tech_light = bpy.data.objects.new("Tech_Station_Soft_Fill", tech_data)
    lighting_collection.objects.link(tech_light)
    tech_light.location = Vector((-8.7, 5.25, 3.2))
    look_at(tech_light, tech.location + Vector((0, 0, 0.75)))
    role_lights.append(tech_light)

    fade_start = 1 + 426.961019608 * FPS
    fade_end = 1 + 430.473104 * FPS
    for light in role_lights:
        base_energy = light.data.energy
        light.data.keyframe_insert("energy", frame=FRAME_START)
        light.data.keyframe_insert("energy", frame=fade_start)
        light.data.energy = 0.0
        light.data.keyframe_insert("energy", frame=fade_end)
        light.data.keyframe_insert("energy", frame=FRAME_END)
        light["base_energy"] = base_energy
    return conductor, tech, podium


def curve_value_at(route, frame):
    keys = route.get("keyframes", [])
    if not keys:
        return 0.0
    if frame <= keys[0][0]:
        return float(keys[0][1])
    if frame >= keys[-1][0]:
        return float(keys[-1][1])
    low = 0
    high = len(keys) - 1
    while high - low > 1:
        mid = (low + high) // 2
        if keys[mid][0] <= frame:
            low = mid
        else:
            high = mid
    f0, v0 = keys[low]
    f1, v1 = keys[high]
    ratio = (frame - f0) / (f1 - f0)
    return float(v0) + (float(v1) - float(v0)) * ratio


def camera_pose(shot_type, target_position=None):
    center = Vector((0, 2.0, 1.7))
    poses = {
        "hall_reveal": (Vector((0, -15.5, 5.2)), Vector((0, -11.5, 3.6)), center, 31),
        "conductor_full": (Vector((0, -11.0, 3.1)), Vector((0.4, -10.5, 3.2)), Vector((0, 2.2, 1.6)), 28),
        "conductor_profile": (
            Vector((-3.20, -5.90, 2.00)),
            Vector((-2.70, -5.70, 1.90)),
            Vector((0, -5.20, 1.15)),
            60,
        ),
        "stage_left_wide": (Vector((-8.8, -8.6, 3.6)), Vector((-7.2, -9.2, 3.2)), center, 24),
        "stage_right_wide": (Vector((8.8, -8.6, 3.6)), Vector((7.2, -9.2, 3.2)), center, 24),
        "tech_station_detail": (
            Vector((-9.75, 3.75, 2.35)),
            Vector((-9.65, 4.15, 2.15)),
            Vector((-9.15, 6.45, 1.10)),
            58,
        ),
        "tech_station_wide": (
            Vector((10.4, -9.2, 4.5)),
            Vector((8.8, -10.0, 4.1)),
            Vector((-1.8, 3.15, 1.55)),
            23,
        ),
        "crane_wide": (Vector((0, -1.0, 12.5)), Vector((1.4, -0.5, 11.7)), Vector((0, 2.4, 1.0)), 26),
        "crane_wide_hold": (Vector((0, -1.0, 12.5)), Vector((0, -1.0, 12.5)), Vector((0, 2.4, 1.0)), 26),
        "right_row_sweep": (Vector((10.0, -1.2, 3.1)), Vector((7.2, -4.2, 2.7)), Vector((2.6, 2.4, 1.4)), 48),
        "center_orbit_wide": (Vector((-5.6, -8.5, 3.8)), Vector((5.6, -8.5, 3.8)), center, 27),
        "rear_high_wide": (Vector((0, 6.85, 5.80)), Vector((-1.40, 6.65, 5.45)), Vector((0, -2.0, 1.15)), 28),
        "center_full_static": (Vector((1.10, -11.60, 4.20)), Vector((1.10, -11.60, 4.20)), Vector((0.20, 2.20, 1.70)), 28),
        "dual_field_wide": (Vector((0, -9.8, 4.7)), Vector((-1.3, -9.3, 4.4)), center, 26),
        "center_push_wide": (Vector((0, -13.0, 4.4)), Vector((0, -10.3, 3.8)), center, 26),
        "center_pullback_wide": (Vector((0, -10.3, 3.8)), Vector((0, -15.0, 5.7)), center, 27),
        "hall_pullback_black": (Vector((0, -15.0, 5.7)), Vector((0, -18.0, 6.5)), center, 32),
    }
    if shot_type == "active_phone_close" and target_position is not None:
        forward = CONDUCTOR_POSITION - target_position
        forward.z = 0
        forward.normalize()
        lateral = Vector((-forward.y, forward.x, 0))
        start = target_position + forward * 2.7 + lateral * 0.55 + Vector((0, 0, 1.75))
        end = target_position + forward * 2.2 - lateral * 0.25 + Vector((0, 0, 1.65))
        target = target_position + Vector((0, 0, 1.27))
        return start, end, target, 64
    return poses.get(shot_type, poses["center_full_static"])


def create_cameras(scene, camera_plan, animation_data, topology, camera_collection):
    routes = animation_data["routes"]
    seats = {item["position_id"]: item for item in topology["seatGeometry"]}
    shots = camera_plan["shots"]
    used_closeups = set()
    for index, shot in enumerate(shots):
        start_frame = max(FRAME_START, round(FRAME_START + float(shot["startSeconds"]) * FPS))
        end_seconds = float(shots[index + 1]["startSeconds"]) if index + 1 < len(shots) else DURATION_SECONDS
        end_frame = min(FRAME_END, round(FRAME_START + end_seconds * FPS) - 1)
        target_position = None
        if shot["type"] == "active_phone_close":
            midpoint = (start_frame + end_frame) // 2
            candidates = sorted(
                ((curve_value_at(route, midpoint), route["homePositionId"]) for route in routes),
                reverse=True,
            )
            chosen = next((position_id for value, position_id in candidates if value > 0.02 and position_id not in used_closeups), None)
            if chosen is None:
                chosen = next((position_id for value, position_id in candidates if value > 0.02), routes[0]["homePositionId"])
            used_closeups.add(chosen)
            target_position = seat_world(seats[chosen])
            shot["resolvedPositionId"] = chosen
        start, end, target, lens = camera_pose(shot["type"], target_position)
        start_target = target
        end_target = target
        start_lens = float(lens)
        end_lens = float(lens)
        camera_data = bpy.data.cameras.new(f"Camera_{index + 1:02d}_{shot['type']}")
        camera_data.lens = start_lens
        camera_data.sensor_width = 36
        if shot["type"] in {"active_phone_close", "conductor_profile"}:
            camera_data.dof.use_dof = True
            camera_data.dof.aperture_fstop = 2.8 if shot["type"] == "active_phone_close" else 4.0
            camera_data.dof.aperture_blades = 9
            camera_data.dof.focus_distance = (start - start_target).length
            camera_data.dof.keyframe_insert("focus_distance", frame=start_frame)
            camera_data.dof.focus_distance = (end - end_target).length
            camera_data.dof.keyframe_insert("focus_distance", frame=end_frame)
        camera_data.lens = start_lens
        camera_data.keyframe_insert("lens", frame=start_frame)
        camera_data.lens = end_lens
        camera_data.keyframe_insert("lens", frame=end_frame)
        camera = bpy.data.objects.new(camera_data.name, camera_data)
        camera_collection.objects.link(camera)
        camera.location = start
        look_at(camera, start_target)
        camera.keyframe_insert("location", frame=start_frame)
        camera.keyframe_insert("rotation_euler", frame=start_frame)
        camera.location = end
        look_at(camera, end_target)
        camera.keyframe_insert("location", frame=end_frame)
        camera.keyframe_insert("rotation_euler", frame=end_frame)
        if camera.animation_data and camera.animation_data.action:
            for curve in iter_action_fcurves(camera.animation_data.action):
                for point in curve.keyframe_points:
                    point.interpolation = "BEZIER"
        camera["shot_label"] = shot["label"]
        marker = scene.timeline_markers.new(f"SHOT_{index + 1:02d}_{shot['type']}", frame=start_frame)
        marker.camera = camera
        if index == 0:
            scene.camera = camera
    return shots


def configure_cycles(scene, samples, noise_threshold):
    scene.render.engine = "CYCLES"
    scene.cycles.device = "GPU"
    scene.cycles.samples = samples
    scene.cycles.use_adaptive_sampling = True
    scene.cycles.adaptive_threshold = noise_threshold
    scene.cycles.adaptive_min_samples = min(32, samples)
    scene.cycles.use_denoising = True
    scene.cycles.max_bounces = 8
    scene.cycles.diffuse_bounces = 3
    scene.cycles.glossy_bounces = 4
    scene.cycles.transmission_bounces = 4
    scene.cycles.volume_bounces = 2
    scene.cycles.transparent_max_bounces = 8
    scene.cycles.caustics_reflective = False
    scene.cycles.caustics_refractive = False
    if hasattr(scene.cycles, "use_light_tree"):
        scene.cycles.use_light_tree = True
    scene.render.use_persistent_data = True
    try:
        preferences = bpy.context.preferences.addons["cycles"].preferences
        preferences.compute_device_type = "METAL"
        preferences.refresh_devices()
        for device in preferences.devices:
            device.use = device.type != "CPU"
    except Exception as exc:
        print(f"WARNING: unable to force Metal GPU: {exc}")


def configure_compositor(scene):
    scene.use_nodes = True
    # Blender 5.2 moved the scene compositor to an assigned node group and
    # replaced CompositorNodeComposite with a standard group output. Keep the
    # legacy branch for older Blender releases so the production source remains
    # portable.
    if hasattr(scene, "compositing_node_group"):
        tree = bpy.data.node_groups.new("V36_HDR_Compositor", "CompositorNodeTree")
        scene.compositing_node_group = tree
    else:
        tree = scene.node_tree
    nodes = tree.nodes
    links = tree.links
    nodes.clear()
    render_layers = nodes.new("CompositorNodeRLayers")
    glare = nodes.new("CompositorNodeGlare")
    if hasattr(glare, "glare_type"):
        glare.glare_type = "FOG_GLOW"
        glare.quality = "HIGH"
        glare.threshold = 0.7
        glare.size = 7
    else:
        # Blender 5.2 exposes compositor settings as node inputs.
        glare.inputs["Type"].default_value = "Fog Glow"
        glare.inputs["Quality"].default_value = "High"
        glare.inputs["Threshold"].default_value = 0.7
        glare.inputs["Size"].default_value = 0.45
        streaks = nodes.new("CompositorNodeGlare")
        streaks.inputs["Type"].default_value = "Streaks"
        streaks.inputs["Quality"].default_value = "High"
        streaks.inputs["Threshold"].default_value = 4.0
        streaks.inputs["Strength"].default_value = 0.16
        streaks.inputs["Size"].default_value = 0.28
        streaks.inputs["Streaks"].default_value = 4
        streaks.inputs["Fade"].default_value = 0.88
    if hasattr(scene, "compositing_node_group"):
        tree.interface.new_socket(name="Image", in_out="OUTPUT", socket_type="NodeSocketColor")
        composite = nodes.new("NodeGroupOutput")
    else:
        composite = nodes.new("CompositorNodeComposite")
    links.new(render_layers.outputs["Image"], glare.inputs["Image"])
    if "streaks" in locals():
        links.new(glare.outputs["Image"], streaks.inputs["Image"])
        links.new(streaks.outputs["Image"], composite.inputs["Image"])
    else:
        links.new(glare.outputs["Image"], composite.inputs["Image"])


def configure_scene(scene, args, metadata):
    scene.name = SCENE_NAME
    scene.frame_start = FRAME_START
    scene.frame_end = FRAME_END
    scene.render.fps = FPS
    scene.render.fps_base = 1.0
    scene.render.resolution_x = 3840
    scene.render.resolution_y = 2160
    scene.render.resolution_percentage = args.preview_resolution_percent
    scene.render.image_settings.file_format = "OPEN_EXR"
    scene.render.image_settings.color_mode = "RGB"
    scene.render.image_settings.color_depth = "16"
    scene.render.image_settings.exr_codec = "ZIP"
    scene.render.film_transparent = False
    scene.render.use_motion_blur = True
    scene.render.motion_blur_shutter = 0.35
    scene.unit_settings.system = "METRIC"
    scene.sync_mode = "AUDIO_SYNC"
    if scene.world is None:
        scene.world = bpy.data.worlds.new("V36_Concert_Hall_World")
    scene.world.use_nodes = True
    background = scene.world.node_tree.nodes.get("Background")
    background.inputs["Color"].default_value = (0.0004, 0.0008, 0.002, 1.0)
    background.inputs["Strength"].default_value = 0.012
    scene.view_settings.look = "AgX - Medium High Contrast"
    configure_cycles(scene, args.samples, args.noise_threshold)
    # Thirty-six shadow-casting phone spots need roughly 5,100 Eevee shadow
    # pages at the bilateral reveal. The 512 MiB default exposes only 2,048
    # pages and silently drops shadows; Apex-01 has ample unified memory, so
    # reserve Blender's maximum 2 GiB pool (8,192 pages) for the production
    # lane. This is a quality correction, not a global resolution reduction.
    scene.eevee.shadow_pool_size = "2048"
    configure_compositor(scene)
    for key, value in metadata.items():
        scene[key] = value


def main():
    args = parse_args()
    required = [
        args.animation_data,
        args.topology,
        args.camera_plan,
        args.audio,
        LIGHT_FBX,
        SHADOW_FBX,
        args.conductor_fbx,
        args.tech_controller_fbx,
    ]
    missing = [str(path) for path in required if not path.resolve().is_file()]
    if missing:
        raise RuntimeError(f"Missing required inputs: {missing}")
    topology = load_json(args.topology)
    animation_data = load_json(args.animation_data)
    camera_plan = load_json(args.camera_plan)
    if animation_data.get("schemaVersion") != "v36-blender-brightness-keyframes-1":
        raise RuntimeError("Unexpected animation-data schema")
    if len(topology.get("seatGeometry", [])) != 59 or len(animation_data.get("routes", [])) != 30:
        raise RuntimeError("Expected 59 seats and 30 animation routes")

    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    configure_scene(
        scene,
        args,
        {
            "project": "Flashlights in the Dark V36 full 3D demo",
            "runtimeEligible": False,
            "referenceVideoSha256": "7e091abe6ce245522d2322828348165f301346f3a162454741adf57987c15e8d",
            "topologySha256": sha256(args.topology),
            "animationDataSha256": sha256(args.animation_data),
            "audioSha256": sha256(args.audio),
            "conductorAssetSha256": sha256(args.conductor_fbx),
            "techControllerAssetSha256": sha256(args.tech_controller_fbx),
            "privateRosterEmbedded": False,
            "visibleTextLabels": False,
            "modelingRevision": MODELING_REVISION,
            "visualMixSource": VISUAL_MIX_SOURCE,
            "visualMeshPolicy": "all 36 phone holders=light; all 23 non-phone seats=shadow",
            "eeveeShadowPoolSizeMiB": 2048,
            "riserMapping": "r4=0in,r3=12in,r2=24in,r1=36in",
        },
    )
    masters = new_collection(scene, "00_ASSET_MASTERS_NOT_RENDERED")
    environment = new_collection(scene, "10_CONCERT_HALL_AND_RISERS")
    singer_root = new_collection(scene, "20_FOUR_ROW_CHOIR")
    phones = new_collection(scene, "30_REGISTERED_PHONES")
    lighting = new_collection(scene, "40_LIGHTING_AND_HAZE")
    cameras = new_collection(scene, "50_CINEMATIC_CAMERAS")
    roles = new_collection(scene, "60_CONDUCTOR_AND_OPERATOR")
    pa_speakers = new_collection(scene, "65_PA_SPEAKERS")
    audio_collection = new_collection(scene, "70_REFERENCE_AUDIO")

    shadow_master = import_master(SHADOW_FBX, "MASTER_Shadow_Singer", masters)
    light_master = import_master(LIGHT_FBX, "MASTER_Light_Singer", masters)
    conductor_master = import_master(args.conductor_fbx, "MASTER_Conductor", masters)
    tech_master = import_master(
        args.tech_controller_fbx,
        "MASTER_Tech_Control_Station",
        masters,
        target_height=None,
        scale_factor=PRODUCTION_STANDING_HEIGHT / MESHY_REFERENCE_STANDING_HEIGHT,
    )
    # The FBX importer applies the source asset's 24 fps scene metadata. Restore
    # the production clock immediately after both imports so all authored frame
    # numbers retain the exact 60 fps show timing.
    scene.frame_start = FRAME_START
    scene.frame_end = FRAME_END
    scene.render.fps = FPS
    scene.render.fps_base = 1.0
    create_environment(scene, environment, args.haze_density)
    create_house_lighting(scene, lighting)
    singers = create_singers(scene, topology, shadow_master, light_master, singer_root)
    bpy.context.view_layer.update()
    phone_rigs = create_phones(scene, topology, animation_data, singers, phones)
    conductor, tech_station, podium = create_conductor_and_operator(
        scene,
        roles,
        lighting,
        conductor_master,
        tech_master,
    )
    physical_speakers = create_pa_speakers(scene, pa_speakers)
    resolved_shots = create_cameras(scene, camera_plan, animation_data, topology, cameras)

    sound = bpy.data.sounds.load(str(args.audio.resolve()))
    speaker_data = bpy.data.speakers.new("Approved_V36_Reference_Audio")
    speaker_data.sound = sound
    speaker = bpy.data.objects.new("Approved_V36_Reference_Audio", speaker_data)
    audio_collection.objects.link(speaker)
    speaker.hide_render = True

    args.output = args.output.resolve()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    bpy.context.window.scene = scene
    bpy.ops.wm.save_as_mainfile(filepath=str(args.output))
    report = {
        "blend": str(args.output),
        "blendSha256": sha256(args.output),
        "scene": scene.name,
        "frames": [FRAME_START, FRAME_END],
        "fps": FPS,
        "resolution": [scene.render.resolution_x, scene.render.resolution_y],
        "renderEngine": scene.render.engine,
        "cyclesSamples": scene.cycles.samples,
        "singers": len(singers),
        "logicalShadowSingers": sum(1 for item in topology["seatGeometry"] if item["chorus"] == "shadow"),
        "logicalLightSingers": sum(1 for item in topology["seatGeometry"] if item["chorus"] == "light"),
        "visualShadowMeshes": sum(1 for singer in singers.values() if singer["visual_mesh"] == "shadow"),
        "visualLightMeshes": sum(1 for singer in singers.values() if singer["visual_mesh"] == "light"),
        "phoneHoldersUsingLightMesh": sum(
            1 for singer in singers.values() if singer["endpoint_role"] != "none" and singer["visual_mesh"] == "light"
        ),
        "phoneRigs": len(phone_rigs),
        "physicalPASpeakers": len(physical_speakers),
        "conductorMesh": conductor.name,
        "techControlStationMesh": tech_station.name,
        "conductorPodium": podium.name,
        "routes": len(animation_data["routes"]),
        "cameraShots": len(resolved_shots),
        "privateNamesEmbedded": False,
        "visibleTextLabels": False,
    }
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
