"""Build the Flashlights in the Dark Meshy singer starter file in Blender 5.x."""

from pathlib import Path
import math
import bpy
from mathutils import Vector


REPO_ROOT = Path(__file__).resolve().parents[3]
VISUAL_ROOT = REPO_ROOT / "Visual-Production"
ASSET_ROOT = VISUAL_ROOT / "Assets" / "3D" / "Meshy"
SCENE_ROOT = VISUAL_ROOT / "Blender" / "Scenes"
RENDER_ROOT = VISUAL_ROOT / "Blender" / "Renders"
LIGHT_FBX = ASSET_ROOT / "LightChorus" / "Meshy_AI_The_Faceless_Reader_0901131452_texture_fbx" / "Meshy_AI_The_Faceless_Reader_0901131452_texture.fbx"
SHADOW_FBX = ASSET_ROOT / "ShadowChorus" / "Meshy_AI_The_Faceless_Reader_0901131722_texture_fbx" / "Meshy_AI_The_Faceless_Reader_0901131722_texture.fbx"
BLEND_FILE = SCENE_ROOT / "FlashlightsInTheDark_MeshySingerDemo.blend"


def look_at(obj, target):
    obj.rotation_euler = (Vector(target) - obj.location).to_track_quat("-Z", "Y").to_euler()


def link_collection(scene, name):
    collection = bpy.data.collections.new(name)
    scene.collection.children.link(collection)
    return collection


def move_to_collection(objects, collection):
    for obj in objects:
        for parent in list(obj.users_collection):
            parent.objects.unlink(obj)
        collection.objects.link(obj)


def configure_scene(scene, is_preview=False):
    scene.unit_settings.system = "METRIC"
    scene.render.engine = "BLENDER_EEVEE"
    scene.render.resolution_x = 1280 if is_preview else 1920
    scene.render.resolution_y = 720 if is_preview else 1080
    scene.render.resolution_percentage = 100
    scene.render.image_settings.file_format = "PNG"
    scene.render.film_transparent = False
    scene.render.fps = 24
    if scene.world is None:
        scene.world = bpy.data.worlds.new(f"{scene.name}_World")
    scene.world.color = (0.001, 0.002, 0.006)
    scene["project"] = "Flashlights in the Dark"
    scene["asset_root"] = str(ASSET_ROOT)
    scene["light_chorus_fbx"] = str(LIGHT_FBX)
    scene["shadow_chorus_fbx"] = str(SHADOW_FBX)
    scene["rights_status"] = "Pending Meshy license and public-use review"


def add_camera_and_lights(scene, collection, camera_location=(0, -9.5, 2.2)):
    bpy.context.window.scene = scene
    bpy.ops.object.camera_add(location=camera_location)
    camera = bpy.context.object
    camera.name = "Render_Camera"
    camera.data.lens = 50
    camera.data.sensor_width = 36
    look_at(camera, (0, 0, 1.45))
    move_to_collection([camera], collection)
    scene.camera = camera

    lights = [
        ("Key_Light", (4.0, -4.0, 5.5), (0.75, 0.85, 1.0), 1100, 4.0),
        ("Warm_Fill", (-4.5, -2.0, 3.5), (1.0, 0.35, 0.15), 550, 3.0),
        ("Rim_Light", (0.0, 3.5, 5.0), (0.22, 0.38, 1.0), 900, 3.0),
    ]
    for name, location, color, energy, size in lights:
        bpy.ops.object.light_add(type="AREA", location=location)
        light = bpy.context.object
        light.name = name
        light.data.energy = energy
        light.data.shape = "DISK"
        light.data.size = size
        light.data.color = color
        look_at(light, (0, 0, 1.2))
        move_to_collection([light], collection)


def create_blank_scene():
    scene = bpy.data.scenes.new("00_Blank_Stage")
    configure_scene(scene)
    link_collection(scene, "00_REFERENCE_NOT_RENDERED")
    link_collection(scene, "10_SHADOW_CHORUS")
    link_collection(scene, "20_LIGHT_CHORUS")
    link_collection(scene, "30_STAGE")
    lighting = link_collection(scene, "40_LIGHTING")
    link_collection(scene, "90_RENDER_HELPERS")
    add_camera_and_lights(scene, lighting)
    return scene


def import_fbx(path):
    if not path.exists():
        raise RuntimeError(f"Missing FBX: {path}")
    before = set(bpy.data.objects)
    if hasattr(bpy.ops.wm, "fbx_import"):
        bpy.ops.wm.fbx_import(filepath=str(path))
    else:
        bpy.ops.import_scene.fbx(filepath=str(path), use_image_search=True)
    return list(set(bpy.data.objects) - before)


def bind_pbr_materials(objects, fbx_path, material_name):
    """Bind the supplied Meshy PBR maps; the FBX's model.fbm reference is stale."""
    texture_root = fbx_path.parent
    base_path = texture_root / f"{fbx_path.stem}.png"
    metallic_path = texture_root / f"{fbx_path.stem}_metallic.png"
    normal_path = texture_root / f"{fbx_path.stem}_normal.png"
    roughness_path = texture_root / f"{fbx_path.stem}_roughness.png"
    for texture_path in (base_path, metallic_path, normal_path, roughness_path):
        if not texture_path.exists():
            raise RuntimeError(f"Missing PBR texture: {texture_path}")

    material = bpy.data.materials.new(material_name)
    material.use_nodes = True
    nodes = material.node_tree.nodes
    links = material.node_tree.links
    nodes.clear()
    output = nodes.new("ShaderNodeOutputMaterial")
    shader = nodes.new("ShaderNodeBsdfPrincipled")
    links.new(shader.outputs["BSDF"], output.inputs["Surface"])

    def image_node(label, path, non_color=False):
        image = bpy.data.images.load(str(path), check_existing=True)
        image.colorspace_settings.name = "Non-Color" if non_color else "sRGB"
        node = nodes.new("ShaderNodeTexImage")
        node.label = label
        node.image = image
        return node

    base = image_node("Base Color", base_path)
    metallic = image_node("Metallic", metallic_path, non_color=True)
    roughness = image_node("Roughness", roughness_path, non_color=True)
    normal = image_node("Normal", normal_path, non_color=True)
    normal_map = nodes.new("ShaderNodeNormalMap")
    links.new(base.outputs["Color"], shader.inputs["Base Color"])
    links.new(metallic.outputs["Color"], shader.inputs["Metallic"])
    links.new(roughness.outputs["Color"], shader.inputs["Roughness"])
    links.new(normal.outputs["Color"], normal_map.inputs["Color"])
    links.new(normal_map.outputs["Normal"], shader.inputs["Normal"])
    for obj in objects:
        if obj.type == "MESH":
            obj.data.materials.clear()
            obj.data.materials.append(material)


def object_bounds(objects):
    points = []
    for obj in objects:
        if obj.type == "MESH":
            points.extend(obj.matrix_world @ Vector(corner) for corner in obj.bound_box)
    if not points:
        raise RuntimeError("The FBX import did not create any mesh objects.")
    return Vector((min(point.x for point in points), min(point.y for point in points), min(point.z for point in points))), Vector((max(point.x for point in points), max(point.y for point in points), max(point.z for point in points)))


def normalize_and_place(objects, target_x, label):
    low, high = object_bounds(objects)
    height = high.z - low.z
    if height <= 0:
        raise RuntimeError(f"Unable to determine height for {label}.")
    scale = 1.76 / height
    roots = [obj for obj in objects if obj.parent is None]
    for obj in roots:
        obj.scale *= scale
    bpy.context.view_layer.update()
    low, high = object_bounds(objects)
    for obj in roots:
        obj.location += Vector((target_x - (low.x + high.x) / 2, 0, -low.z))
    bpy.context.view_layer.update()


def create_demo_scene():
    scene = bpy.data.scenes.new("10_Meshy_Singer_Demo")
    configure_scene(scene, is_preview=True)
    shadow_collection = link_collection(scene, "10_SHADOW_CHORUS")
    light_collection = link_collection(scene, "20_LIGHT_CHORUS")
    stage_collection = link_collection(scene, "30_STAGE")
    lighting_collection = link_collection(scene, "40_LIGHTING")
    add_camera_and_lights(scene, lighting_collection)
    bpy.context.window.scene = scene

    bpy.ops.mesh.primitive_plane_add(size=14, location=(0, 0, 0))
    floor = bpy.context.object
    floor.name = "Demo_Floor"
    floor_material = bpy.data.materials.new("Demo_Floor_Material")
    floor_material.diffuse_color = (0.005, 0.008, 0.016, 1.0)
    floor.data.materials.append(floor_material)
    move_to_collection([floor], stage_collection)

    shadow_objects = import_fbx(SHADOW_FBX)
    move_to_collection(shadow_objects, shadow_collection)
    bind_pbr_materials(shadow_objects, SHADOW_FBX, "ShadowChorus_PBR")
    normalize_and_place(shadow_objects, -1.35, "Shadow Chorus")

    light_objects = import_fbx(LIGHT_FBX)
    move_to_collection(light_objects, light_collection)
    bind_pbr_materials(light_objects, LIGHT_FBX, "LightChorus_PBR")
    normalize_and_place(light_objects, 1.35, "Light Chorus")

    scene.render.filepath = str(RENDER_ROOT / "meshy_singer_demo_preview_")
    return scene


def main():
    startup_scene = bpy.context.scene
    for datablocks in (bpy.data.objects, bpy.data.collections, bpy.data.materials, bpy.data.cameras, bpy.data.lights):
        for block in list(datablocks):
            datablocks.remove(block)
    blank_scene = create_blank_scene()
    demo_scene = create_demo_scene()
    bpy.data.scenes.remove(startup_scene)
    for material in list(bpy.data.materials):
        if material.users == 0:
            bpy.data.materials.remove(material)
    for image in list(bpy.data.images):
        if image.users == 0:
            bpy.data.images.remove(image)
    bpy.context.window.scene = demo_scene
    SCENE_ROOT.mkdir(parents=True, exist_ok=True)
    RENDER_ROOT.mkdir(parents=True, exist_ok=True)
    bpy.ops.wm.save_as_mainfile(filepath=str(BLEND_FILE))
    print(f"Created {BLEND_FILE}")
    print(f"Blank scene: {blank_scene.name}")
    print(f"Demo scene: {demo_scene.name}")


if __name__ == "__main__":
    main()
