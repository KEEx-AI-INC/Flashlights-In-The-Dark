#!/usr/bin/env python3
"""Geometry-only diagnostic frames; never saves or edits the original scene."""
import argparse
import json
from pathlib import Path
import sys

import bpy
from mathutils import Vector

sys.path.insert(0, str(Path(__file__).resolve().parent))
from expanded_v36_blender_review import configure_scene, CAMERA, SCENE


args = argparse.ArgumentParser()
args.add_argument("--output", required=True)
argv = sys.argv[sys.argv.index("--") + 1:]
output = Path(args.parse_args(argv).output)
output.mkdir(parents=True, exist_ok=True)
s = bpy.data.scenes[SCENE]
phones = [{"homePositionId": o["position_id"], "routeId": o.get("route_id") or None,
           "role": o["endpoint_role"], "brightness": [0.0], "sparkle": [0.0]}
          for o in s.objects if o.name.startswith("PhoneLED_")]
p = {"phones": phones, "frameCount": 1}
s, leds = configure_scene(p)
chosen = min((o for o in leds.values() if o["position_id"].startswith("r4") and o.get("route_id")), key=lambda o: abs(o.location.x))
phone_light = bpy.data.objects["PhoneLight_" + chosen["position_id"]]
normal = phone_light.rotation_euler.to_matrix() @ Vector((0, 0, -1))
origin = chosen.location.copy()
cam_data = bpy.data.cameras.new("Review_PhoneCamera_Diagnostic")
cam = bpy.data.objects.new(cam_data.name, cam_data)
s.collection.objects.link(cam)
cam.location = origin + normal * 0.95 + Vector((0, 0, 0.06))
cam.rotation_euler = (origin + Vector((0, 0, 0.015)) - cam.location).to_track_quat("-Z", "Y").to_euler()
cam_data.lens = 70
cam_data.clip_start = 0.02
cam_data.dof.use_dof = False
fill_data = bpy.data.lights.new("Review_Geometry_Inspection_Fill", "AREA")
fill = bpy.data.objects.new(fill_data.name, fill_data)
s.collection.objects.link(fill)
fill.location = origin + normal * 0.8 + Vector((-0.25, 0, 0.4))
fill.rotation_euler = (origin - fill.location).to_track_quat("-Z", "Y").to_euler()
fill_data.energy = 1.2
fill_data.size = 0.7
fill_data.volume_factor = 0.0
records = []
for label, close, neutral, value in (
    ("phone_camera_neutral", True, True, 0.0),
    ("phone_camera_emitting", True, True, 0.6),
    ("audience_single_phone", False, False, 0.8),
    ("audience_blackout", False, False, 0.0),
):
    s.frame_set(1)
    fill.hide_render = not neutral
    chosen["brightness"] = value
    chosen.update_tag()
    bpy.context.view_layer.update()
    s.camera = cam if close else bpy.data.objects[CAMERA]
    s.render.filepath = str(output / f"{label}.exr")
    bpy.ops.render.render(write_still=True)
    records.append({"label": label, "positionId": chosen["position_id"],
                    "emitterWorld": list(chosen.location), "spotWorld": list(phone_light.location),
                    "brightness": value, "diagnosticFill": neutral})
(output / "anchor-audit.json").write_text(json.dumps(records, indent=2) + "\n")
print("ANCHOR_QA " + json.dumps(records))
