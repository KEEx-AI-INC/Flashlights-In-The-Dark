#!/usr/bin/env python3
"""Isolated, resumable 720p10 HDR review of the expanded V36 light states.

The original Round 2 scene is opened but never saved. Its 60 fps source clock
is retained; review tick n evaluates source frame 1 + 6*n. Phone animation is
detached in memory and the complete endpoint state is assigned once per tick.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import json
import math
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import time


SCHEMA = "v36-expanded-light-show-states-1"
FPS = 10
WIDTH, HEIGHT = 1280, 720
CHUNK = 100
CAMERA = "Camera_18_center_full_static"
SCENE = "V36_Full_3D_Round2"
PHONE_ANCHOR = (-0.008316290565, -0.308907717466, 1.305876255035)
PHONE_NORMAL = (-0.002303268295, -0.985604286194, -0.169052869081)
BLENDER = "/Applications/Blender.app/Contents/MacOS/Blender"
FFMPEG = "/opt/homebrew/bin/ffmpeg"
FFPROBE = "/opt/homebrew/bin/ffprobe"
SOURCE_BLEND = "/Users/JDNelson/KEEx-AI-INC/Flashlights-In-The-Dark/Visual-Production/Blender/Scenes/Private/FlashlightsInTheDark_V36_Full3D_Round2_4K60HDR.blend"
FINAL_NAME = "FlashlightsInTheDark_v36_Expanded_720p10_HDR10_2026-09-09.mp4"
SETTINGS = {
    "resolution": [WIDTH, HEIGHT], "fps": FPS, "sourceFps": 60,
    "sourceFrameFormula": "1 + 6*tick", "camera": CAMERA,
    "engine": "BLENDER_EEVEE", "taaSamples": 8, "shadowPoolMB": 2048,
    "rayTracing": "SCREEN", "motionBlur": False, "temporalDenoise": False,
    "houseBaseMultiplier": 0.15, "practicalMultiplier": 0.10,
    "phoneWattsAtFull": 66.0, "phoneSpotDegrees": 68.0,
    "phoneSpotBlend": 0.72, "phoneShadowRadius": 0.045,
    "hazeDensity": 0.002, "hazeAnisotropy": 0.35,
    "volumeSteps": 64, "volumeShadowSteps": 16, "volumeTile": "8",
    "fogGlowStrength": 0.15, "fogGlowThreshold": 1.0,
    "streakStrength": 0.0, "linearOneNits": 100,
    "linearClip": 8.5, "hdrMaxNits": 1000,
    "maxCLL": 1000, "maxFALL": 400,
    "phoneCameraSurfaceLocal": list(PHONE_ANCHOR),
    "phoneCameraNormalLocal": list(PHONE_NORMAL),
    "phoneAnchorProvenance": "Light mesh UV(0.13625,0.82875), camera flash texture feature, polygon1493218",
    "phoneEmitterDimensions": [0.008, 0.002, 0.008],
}


def sha(path):
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        for data in iter(lambda: f.read(4 * 1024 * 1024), b""):
            h.update(data)
    return h.hexdigest()


def load(path):
    return json.loads(Path(path).read_text())


def write_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".partial")
    tmp.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")
    os.replace(tmp, path)


def run(command, *, capture=False, log=None):
    print("RUN " + shlex.join(map(str, command)), flush=True)
    if log is not None:
        with Path(log).open("a") as f:
            return subprocess.run(list(map(str, command)), check=True,
                                  stdout=f, stderr=subprocess.STDOUT)
    return subprocess.run(list(map(str, command)), check=True, text=True,
                          stdout=subprocess.PIPE if capture else None,
                          stderr=subprocess.PIPE if capture else None)


def read_states(path):
    p = load(path)
    if p.get("schemaVersion") != SCHEMA or p.get("runtimeEligible") is not False:
        raise ValueError("Expected expanded V36 review-only state manifest")
    if p.get("fps") != FPS or p.get("tickMilliseconds") != 100:
        raise ValueError("States must share the 100 ms clock")
    count = p["frameCount"]
    if count != math.ceil(float(p["durationSeconds"]) * FPS):
        raise ValueError("Frame count does not fully cover the supplied audio")
    phones = p["phones"]
    if len(phones) != 36 or len({v["homePositionId"] for v in phones}) != 36:
        raise ValueError("Expected 36 uniquely placed endpoints")
    if sum(v["role"] == "reserve" for v in phones) != 6:
        raise ValueError("Expected six reserves")
    for phone in phones:
        for name in ("brightness", "sparkle"):
            values = phone.get(name, [0.0] * count)
            if len(values) != count or any(not math.isfinite(v) or not 0 <= v <= 1 for v in values):
                raise ValueError(f"Invalid {name} states for {phone['homePositionId']}")
        if phone["role"] == "reserve" and any(phone["brightness"]):
            raise ValueError("Reserve endpoint lights unexpectedly")
        if any(b == 0 and z != 0 for b, z in zip(phone["brightness"], phone.get("sparkle", [0.0] * count))):
            raise ValueError("Sparkle escapes the complete zero-brightness gate")
    return p


def action_curves(action):
    if not action:
        return []
    if hasattr(action, "fcurves"):
        return list(action.fcurves)
    return [c for layer in action.layers for strip in layer.strips
            for channelbag in strip.channelbags for c in channelbag.fcurves]


def scale_energy_animation(obj, factor):
    obj.data.energy *= factor
    action = obj.data.animation_data.action if obj.data.animation_data else None
    for curve in action_curves(action):
        if curve.data_path == "energy":
            for point in curve.keyframe_points:
                point.co.y *= factor
                point.handle_left.y *= factor
                point.handle_right.y *= factor
    obj.data.volume_factor = 0.1


def configure_scene(p):
    import bpy
    from mathutils import Vector
    s = bpy.data.scenes[SCENE]
    bpy.context.window.scene = s
    if s.render.fps != 60 or s.render.fps_base != 1:
        raise ValueError("Source scene must retain its verified 60 fps clock")
    camera = bpy.data.objects[CAMERA]
    for marker in s.timeline_markers:
        marker.camera = None
    s.camera = camera
    s.render.engine = "BLENDER_EEVEE"
    if bpy.context.preferences.system.gpu_backend != "METAL":
        raise ValueError("Expected Eevee Metal on Apex")
    e = s.eevee
    e.taa_render_samples = 8
    e.use_raytracing = True
    e.ray_tracing_method = "SCREEN"
    rt = e.ray_tracing_options
    rt.resolution_scale = "1"
    rt.screen_trace_quality = 1.0
    rt.trace_max_roughness = 0.5
    rt.use_denoise = True
    rt.denoise_spatial = True
    rt.denoise_temporal = False
    rt.denoise_bilateral = True
    e.use_fast_gi = True
    e.fast_gi_method = "GLOBAL_ILLUMINATION"
    e.fast_gi_resolution = "1"
    e.fast_gi_quality = 1.0
    e.fast_gi_ray_count = 8
    e.fast_gi_step_count = 16
    e.fast_gi_distance = 0.0
    e.use_shadows = True
    e.shadow_pool_size = "2048"
    e.shadow_resolution_scale = 1.0
    e.use_volumetric_shadows = True
    e.volumetric_samples = 64
    e.volumetric_shadow_samples = 16
    e.volumetric_tile_size = "8"
    s.render.use_motion_blur = False
    s.render.use_persistent_data = True
    s.render.resolution_x, s.render.resolution_y = WIDTH, HEIGHT
    s.render.resolution_percentage = 100
    s.render.image_settings.file_format = "OPEN_EXR"
    s.render.image_settings.color_mode = "RGB"
    s.render.image_settings.color_depth = "16"
    s.render.image_settings.exr_codec = "ZIP"
    s.render.use_file_extension = True
    s.render.film_transparent = False
    s.render.use_sequencer = False

    phone_objects = {o["position_id"]: o for o in s.objects if o.name.startswith("PhoneLED_")}
    if set(phone_objects) != {v["homePositionId"] for v in p["phones"]}:
        raise ValueError("State endpoints and original modeled phones differ")
    expected_paths = {'["brightness"]', '["color_r"]', '["color_g"]', '["color_b"]', '["sparkle"]'}
    warm = (1.0, 248 / 255, 214 / 255)
    warm_linear = [v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4 for v in warm]
    for phone in p["phones"]:
        obj = phone_objects[phone["homePositionId"]]
        if (obj.get("route_id") or None) != phone.get("routeId"):
            raise ValueError(f"Route mismatch for {obj.name}")
        ad = obj.animation_data
        if ad and (len(ad.drivers) or len(ad.nla_tracks)):
            raise ValueError(f"Unexpected phone driver/NLA layer: {obj.name}")
        if ad and any(c.data_path not in expected_paths for c in action_curves(ad.action)):
            raise ValueError(f"Unexpected phone animation property: {obj.name}")
        obj.animation_data_clear()
        obj["brightness"], obj["sparkle"] = 0.0, 0.0
        for key, value in zip(("color_r", "color_g", "color_b"), warm_linear):
            obj[key] = value
        light = bpy.data.objects["PhoneLight_" + phone["homePositionId"]]
        singer = next(o for o in s.objects if o.name.startswith("Singer_") and o.get("position_id") == phone["homePositionId"])
        normal = (singer.matrix_world.to_3x3().inverted().transposed() @ Vector(PHONE_NORMAL)).normalized()
        origin = singer.matrix_world @ Vector(PHONE_ANCHOR) + normal * 0.004
        obj.location = origin
        obj.rotation_euler = normal.to_track_quat("-Y", "Z").to_euler()
        # primitive_cube_add baked the old dimensions into mesh coordinates.
        # Scale from those dimensions rather than treating this as a unit cube.
        obj.scale = (0.008 / 0.042, 0.002 / 0.012, 1.0)
        obj["review_anchor"] = "modeled-phone-camera-flash"
        obj["review_anchor_uv"] = [0.13625, 0.82875]
        for modifier in obj.modifiers:
            if modifier.type == "BEVEL":
                modifier.width = 0.001
        light.location = origin + normal * 0.0015
        light.rotation_euler = normal.to_track_quat("-Z", "Y").to_euler()
        right = (singer.matrix_world.to_3x3() @ Vector((1, 0, 0))).normalized()
        up = right.cross(normal).normalized()
        for spark_index, sign in ((1, -1), (2, 1)):
            spark = bpy.data.objects[f"PhoneSpark_{phone['homePositionId']}_{spark_index}"]
            spark.location = origin + normal * 0.001 + right * sign * 0.005 + up * 0.004
            spark.scale = (0.4, 0.4, 0.4)
        light.data.spot_size = math.radians(68)
        light.data.spot_blend = 0.72
        light.data.shadow_soft_size = 0.045
        light.data.use_shadow = True
        light.data.volume_factor = 1.0
        energy = [c for c in light.data.animation_data.drivers if c.data_path == "energy"]
        if len(energy) != 1 or energy[0].driver.variables[0].targets[0].id != obj:
            raise ValueError(f"Unexpected phone energy binding: {light.name}")
        energy[0].driver.expression = "max(0.0,b)*66.0"

    house = ("House_Key_Left", "House_Key_Right", "Shell_Top",
             "Rear_Rim_Stage_Right", "Rear_Rim_Stage_Left")
    for name in house:
        scale_energy_animation(bpy.data.objects[name], 0.15 / 0.55)
    for name in ("Conductor_Soft_Key", "Tech_Station_Soft_Fill"):
        scale_energy_animation(bpy.data.objects[name], 0.10)
    for node in bpy.data.materials["Stage_Haze"].node_tree.nodes:
        if node.bl_idname == "ShaderNodeVolumePrincipled":
            node.inputs["Density"].default_value = 0.002
            node.inputs["Anisotropy"].default_value = 0.35
    for node in s.compositing_node_group.nodes:
        if node.bl_idname == "CompositorNodeGlare":
            kind = node.inputs["Type"].default_value
            if kind == "Fog Glow":
                node.inputs["Strength"].default_value = 0.15
                node.inputs["Threshold"].default_value = 1.0
            elif kind == "Streaks":
                node.inputs["Strength"].default_value = 0.0
    return s, phone_objects


def inside_blender(args):
    import bpy
    p = read_states(args.states)
    s, objects = configure_scene(p)
    if args.save_scene:
        target = Path(args.save_scene).resolve()
        if target.exists() or target == Path(bpy.data.filepath).resolve():
            raise FileExistsError("Review scene must be a new, separate file")
        for phone in p["phones"]:
            obj = objects[phone["homePositionId"]]
            for key in ("brightness", "sparkle"):
                last = None
                for n, value in enumerate(phone.get(key, [0.0] * p["frameCount"])):
                    if value != last:
                        obj[key] = value
                        obj.keyframe_insert(data_path=f'["{key}"]', frame=1 + 6 * n)
                        last = value
            for curve in action_curves(obj.animation_data.action):
                for point in curve.keyframe_points:
                    point.interpolation = "CONSTANT"
        s.frame_start, s.frame_end = 1, 6 * p["frameCount"]
        s["review_only_not_runtime"] = True
        s["review_video_fps"] = FPS
        s["phone_update_interval_seconds"] = 0.1
        s["review_states_sha256"] = sha(args.states)
        s["review_audio_path"] = str(args.audio)
        s["review_source_frame_formula"] = "1 + 6*tick (source scene 60 fps)"
        # Make the review copy self-contained, including the exact new bounce.
        # The production video still muxes the original WAV directly.
        for image in bpy.data.images:
            if image.users and image.source == "FILE" and not image.packed_file:
                image.pack()
        s.sequence_editor_clear()
        sequence = s.sequence_editor_create()
        audio_strip = sequence.strips.new_sound("Review_Exact_New_Bounce", str(args.audio),
                                               channel=1, frame_start=1)
        audio_strip.sound.pack()
        s.frame_set(1)
        s.camera = bpy.data.objects[CAMERA]
        target.parent.mkdir(parents=True, exist_ok=True)
        bpy.ops.wm.save_as_mainfile(filepath=str(target), check_existing=True)
        print("REVIEW_SCENE " + str(target), flush=True)
        return
    output = Path(args.frames)
    output.mkdir(parents=True, exist_ok=True)
    ticks = [int(v) for v in args.ticks.split(",")]
    if any(n < 0 or n >= p["frameCount"] for n in ticks):
        raise ValueError("Review tick outside state coverage")
    records = []
    for n in ticks:
        frame = output / f"tick_{n:06d}.exr"
        if frame.exists():
            raise FileExistsError(f"Refusing to overwrite existing EXR: {frame}")
        s.frame_set(1 + 6 * n)
        for phone in p["phones"]:
            obj = objects[phone["homePositionId"]]
            obj["brightness"] = phone["brightness"][n]
            obj["sparkle"] = phone.get("sparkle", [0.0] * p["frameCount"])[n]
            obj.update_tag()
        bpy.context.view_layer.update()
        s.camera = bpy.data.objects[CAMERA]
        for phone in p["phones"]:
            light = bpy.data.objects["PhoneLight_" + phone["homePositionId"]]
            expected = phone["brightness"][n] * 66.0
            if not math.isclose(light.data.energy, expected, abs_tol=2e-4):
                raise ValueError(f"Driver mismatch at tick {n}, {light.name}: {light.data.energy} != {expected}")
        started = time.monotonic()
        partial = frame.with_name(frame.stem + ".partial.exr")
        if partial.exists():
            quarantine(partial)
        s.render.filepath = str(partial)
        bpy.ops.render.render(write_still=True)
        os.replace(partial, frame)
        record = {"tick": n, "seconds": n / FPS, "sourceFrame": 1 + 6 * n,
                  "renderSeconds": time.monotonic() - started, "bytes": frame.stat().st_size,
                  "phoneBrightnessSum": sum(v["brightness"][n] for v in p["phones"])}
        records.append(record)
        print("REVIEW_FRAME " + json.dumps(record), flush=True)
    write_json(output / "render-times.json", records)


def hdr_filter():
    return ("format=gbrpf32le,geq=r='clip(r(X,Y),0,8.5)':g='clip(g(X,Y),0,8.5)':b='clip(b(X,Y),0,8.5)',"
            "zscale=pin=bt709:tin=linear:min=gbr:rin=full:p=bt2020:t=smpte2084:m=bt2020nc:r=limited:npl=100:d=error_diffusion,"
            "format=yuv420p10le,setparams=range=limited:color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc")


def sdr_filter():
    return ("format=gbrpf32le,zscale=pin=bt709:tin=linear:min=gbr:rin=full:p=bt709:t=linear:m=gbr:r=full:npl=100,"
            "tonemap=tonemap=mobius:param=0.3:desat=0.2,zscale=pin=bt709:tin=linear:min=gbr:rin=full:p=bt709:t=bt709:m=gbr:r=full,format=rgb24")


def probe(path):
    return json.loads(run([FFPROBE, "-v", "error", "-show_streams", "-show_format", "-of", "json", path], capture=True).stdout)


def validate_video(path, expected_frames, *, audio=False):
    p = probe(path)
    v = next(s for s in p["streams"] if s["codec_type"] == "video")
    required = {"codec_name": "hevc", "profile": "Main 10", "width": WIDTH, "height": HEIGHT,
                "pix_fmt": "yuv420p10le", "color_primaries": "bt2020",
                "color_transfer": "smpte2084", "color_space": "bt2020nc", "r_frame_rate": "10/1"}
    for key, expected in required.items():
        if v.get(key) != expected:
            raise ValueError(f"Wrong video {key}: {v.get(key)!r} != {expected!r}")
    if int(v["nb_frames"]) != expected_frames or abs(float(v["duration"]) - expected_frames / FPS) > 0.0001:
        raise ValueError("Video frame count or duration mismatch")
    if audio and not any(s["codec_type"] == "audio" and s.get("sample_rate") == "48000" and s.get("channels") == 2 for s in p["streams"]):
        raise ValueError("Missing stereo 48 kHz audio")
    first = json.loads(run([FFPROBE, "-v", "error", "-select_streams", "v:0",
                           "-read_intervals", "%+#1", "-show_frames", "-of", "json", path],
                          capture=True).stdout)
    metadata = [side for frame in first.get("frames", []) for side in frame.get("side_data_list", [])]
    mastering = next((v for v in metadata if v["side_data_type"] == "Mastering display metadata"), None)
    content = next((v for v in metadata if v["side_data_type"] == "Content light level metadata"), None)
    if mastering is None or content is None:
        raise ValueError("Missing HDR10 mastering or content-light metadata")
    if content.get("max_content") != 1000 or content.get("max_average") != 400:
        raise ValueError("Unexpected HDR10 content-light metadata")
    run([FFMPEG, "-v", "error", "-xerror", "-i", path, "-f", "null", "-"], capture=True)
    return {"status": "pass", "sha256": sha(path), "fullDecode": True,
            "hdrMetadata": metadata, "probe": p}


def encode_segment(frames, start, count, target):
    params = ("hdr10=1:hdr10-opt=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:"
              "master-display=G(8500,39850)B(6550,2300)R(35400,14600)WP(15635,16450)L(10000000,1):"
              "max-cll=1000,400:keyint=100:min-keyint=100:scenecut=0:open-gop=0:bframes=0")
    run([FFMPEG, "-v", "warning", "-n", "-framerate", str(FPS), "-start_number", str(start),
         "-i", str(frames / "tick_%06d.exr"), "-frames:v", str(count), "-an", "-vf", hdr_filter(),
         "-c:v", "libx265", "-preset", "veryfast", "-crf", "14", "-profile:v", "main10",
         "-pix_fmt", "yuv420p10le", "-x265-params", params, "-tag:v", "hvc1",
         "-video_track_timescale", "48000", "-movflags", "+faststart", "-f", "mp4", target])


def render_ticks(args, ticks, frames, log):
    run([args.blender, "--background", "--disable-autoexec", args.blend, "--python-exit-code", "1",
         "--python", str(Path(__file__).resolve()), "--", "inside", "--states", args.states,
         "--frames", str(frames), "--ticks", ",".join(map(str, ticks))], log=log)


def quarantine(path):
    """Retain incomplete owned outputs for inspection instead of deleting them."""
    path = Path(path)
    target = path.with_name(path.name + f".interrupted-{time.time_ns()}")
    os.replace(path, target)
    print("QUARANTINED " + str(target), flush=True)
    return target


def usable_frame(path):
    path = Path(path)
    if not path.exists():
        return False
    try:
        info = probe(path)
        stream = next(v for v in info["streams"] if v["codec_type"] == "video")
        if stream.get("width") != WIDTH or stream.get("height") != HEIGHT or stream.get("codec_name") != "exr":
            raise ValueError("EXR dimensions or codec disagree")
        run([FFMPEG, "-v", "error", "-xerror", "-i", path, "-frames:v", "1", "-f", "null", "-"], capture=True)
        return True
    except (subprocess.CalledProcessError, ValueError, StopIteration):
        quarantine(path)
        return False


def save_review_scene(args):
    p, job, signature = initialize(args)
    target = job / "FlashlightsInTheDark_v36_Expanded_10Hz_Review.blend"
    receipt = target.with_suffix(".json")
    if target.exists():
        if receipt.exists() and load(receipt).get("sha256") == sha(target):
            return
        quarantine(target)
    run([args.blender, "--background", "--disable-autoexec", args.blend, "--python-exit-code", "1",
         "--python", str(Path(__file__).resolve()), "--", "inside", "--states", args.states,
         "--audio", args.audio, "--save-scene", target], log=job / "save-scene.log")
    run([args.blender, "--background", "--disable-autoexec", target, "--python-exit-code", "1",
         "--python", str(Path(__file__).resolve()), "--", "verify-scene", "--states", args.states,
         "--job", job], log=job / "verify-scene.log")
    if sha(args.blend) != signature["blendSha256"]:
        raise ValueError("Original scene changed while saving review copy")
    write_json(receipt, {"contractId": signature["id"], "sha256": sha(target),
                         "originalSceneUnchanged": True, "phoneKeyInterpolation": "CONSTANT",
                         "phoneUpdateHz": FPS, "sourceSceneFps": 60,
                         "frameEnd": 6 * p["frameCount"], "runtimeEligible": False})


def verify_saved_scene(args):
    import bpy
    p = read_states(args.states)
    s = bpy.data.scenes[SCENE]
    if s.camera.name != CAMERA or any(m.camera for m in s.timeline_markers):
        raise ValueError("Saved review camera is not fixed")
    if s.render.fps != 60 or s.frame_end != 6 * p["frameCount"]:
        raise ValueError("Saved source-frame timing changed")
    count = 0
    for phone in p["phones"]:
        obj = bpy.data.objects["PhoneLED_" + phone["homePositionId"]]
        if obj.get("review_anchor") != "modeled-phone-camera-flash":
            raise ValueError("Missing saved phone camera origin")
        curves = {c.data_path: c for c in action_curves(obj.animation_data.action)}
        for key in ("brightness", "sparkle"):
            curve = curves[f'["{key}"]']
            if any(k.interpolation != "CONSTANT" for k in curve.keyframe_points):
                raise ValueError("Saved phone states are not sample-and-hold")
            for n, expected in enumerate(phone.get(key, [0.0] * p["frameCount"])):
                if any(not math.isclose(curve.evaluate(1 + 6 * n + offset), expected, abs_tol=1e-6)
                       for offset in (0, 5)):
                    raise ValueError(f"Saved state mismatch at {obj.name}, {key}, tick {n}")
                count += 2
    sound = next((v.sound for v in s.sequence_editor.strips if v.name == "Review_Exact_New_Bounce"), None)
    if sound is None or not sound.packed_file:
        raise ValueError("Saved scene does not contain the supplied bounce")
    write_json(Path(args.job) / "saved-scene-validation.json",
               {"status": "pass", "sampleAndHoldChecks": count,
                "phoneCameraOrigins": len(p["phones"]), "fixedCamera": CAMERA,
                "packedNewAudio": True, "originalClockFps": 60,
                "path": bpy.data.filepath, "runtimeEligible": False})
    print("REVIEW_SCENE_VALIDATED " + str(count), flush=True)


def initialize(args):
    p = read_states(args.states)
    job = Path(args.job).resolve()
    if job.name in ("", "Renders") or len(job.parts) < 6:
        raise ValueError("Use a dedicated, deeply scoped review job directory")
    if Path(args.blend).resolve().is_relative_to(job):
        raise ValueError("Original Blender scene must remain outside generated output")
    source_audio = probe(args.audio)
    stream = next(v for v in source_audio["streams"] if v["codec_type"] == "audio")
    if stream.get("sample_rate") != "48000" or stream.get("channels") != 2:
        raise ValueError("Expected supplied stereo 48 kHz bounce")
    if abs(float(stream["duration"]) - p["durationSeconds"]) > 1 / 48000 + 1e-6:
        raise ValueError("Audio duration and state clock disagree")
    signature = {"scriptSha256": sha(__file__), "blendSha256": sha(args.blend),
                 "statesSha256": sha(args.states), "audioSha256": sha(args.audio),
                 "settings": SETTINGS, "frameCount": p["frameCount"], "durationSeconds": p["durationSeconds"]}
    signature["id"] = hashlib.sha256(json.dumps(signature, sort_keys=True).encode()).hexdigest()
    contract = job / "contract.json"
    if contract.exists() and load(contract) != signature:
        raise ValueError("Job provenance changed; create a new isolated output directory")
    job.mkdir(parents=True, exist_ok=True)
    if not contract.exists():
        write_json(contract, signature)
    return p, job, signature


def qa(args):
    p, job, signature = initialize(args)
    folder = job / "qa"
    folder.mkdir(exist_ok=True)
    if args.ticks:
        ticks = sorted(set(map(int, args.ticks.split(","))))
    else:
        sums = [sum(v["brightness"][n] for v in p["phones"]) for n in range(p["frameCount"])]
        active = [sum(v["brightness"][n] > 0.05 for v in p["phones"]) for n in range(p["frameCount"])]
        dark = next((n for n in range(150, len(sums)) if sums[n] == 0), 0)
        sparse = next((n for n, count in enumerate(active) if count == 1 and sums[n] > 0.4), max(range(len(sums)), key=sums.__getitem__))
        dense = max(range(len(sums)), key=sums.__getitem__)
        ticks = sorted({dark, sparse, dense, min(dense + 1, len(sums) - 1)})
    still_ticks = list(ticks)
    if args.strip_start is not None:
        if args.strip_count < 1 or args.strip_count > 100:
            raise ValueError("QA strip must contain 1 to 100 consecutive review ticks")
        strip_ticks = list(range(args.strip_start, args.strip_start + args.strip_count))
        if min(strip_ticks) < 0 or max(strip_ticks) >= p["frameCount"]:
            raise ValueError("QA strip outside state coverage")
        ticks = sorted(set(ticks + strip_ticks))
    frames = folder / "exr"
    missing = [n for n in ticks if not (frames / f"tick_{n:06d}.exr").exists()]
    if missing:
        render_ticks(args, missing, frames, folder / "blender.log")
    results = []
    for n in still_ticks:
        png = folder / f"tick_{n:06d}_SDR.png"
        exr = frames / f"tick_{n:06d}.exr"
        if not png.exists():
            run([FFMPEG, "-v", "error", "-n", "-i", exr, "-vf", sdr_filter(), "-frames:v", "1", png])
        results.append({"tick": n, "timeSeconds": n / FPS, "png": str(png),
                        "exr": str(exr), "brightnessSum": sum(v["brightness"][n] for v in p["phones"])})
    strip = None
    if args.strip_start is not None:
        clip = folder / f"strip_{args.strip_start:06d}_{args.strip_count:03d}_HDR10.mp4"
        if not clip.exists():
            encode_segment(frames, args.strip_start, args.strip_count, clip)
        strip = validate_video(clip, args.strip_count)
        strip.update({"path": str(clip), "startTick": args.strip_start,
                      "endTickExclusive": args.strip_start + args.strip_count})
        write_json(clip.with_suffix(".json"), strip)
    write_json(folder / "index.json", {"contractId": signature["id"], "frames": results, "strip": strip})
    print(json.dumps({"qa": results}, indent=2))


def production(args):
    p, job, signature = initialize(args)
    if not args.qa_accepted:
        raise ValueError("Full render requires --qa-accepted after visual review")
    for directory in ("segments", "frames", "logs", "audit"):
        (job / directory).mkdir(exist_ok=True)
    lock = job / "render.lock"
    if lock.exists():
        pid = int(lock.read_text())
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            quarantine(lock)
        else:
            raise RuntimeError(f"Job process {pid} still owns the render lock")
    fd = os.open(lock, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.write(fd, str(os.getpid()).encode())
    os.close(fd)
    def chunk(start):
            if shutil.disk_usage(job).free < 20 * 1024 ** 3:
                raise RuntimeError("Render pauses below the 20 GiB free-space reserve")
            stop = min(start + CHUNK, p["frameCount"])
            label = f"{start // CHUNK:04d}"
            target = job / "segments" / f"chunk_{label}.mp4"
            receipt = target.with_suffix(".json")
            if receipt.exists():
                proof = load(receipt)
                if proof["contractId"] != signature["id"] or proof["sha256"] != sha(target):
                    raise ValueError("Completed segment provenance mismatch")
                return stop - start
            if target.exists():
                quarantine(target)
            frames = job / "frames" / f"chunk_{label}"
            missing = [n for n in range(start, stop) if not usable_frame(frames / f"tick_{n:06d}.exr")]
            if missing:
                render_ticks(args, missing, frames, job / "logs" / f"chunk_{label}.log")
            partial = target.with_name(target.name + ".partial.mp4")
            if partial.exists():
                quarantine(partial)
            encode_segment(frames, start, stop - start, partial)
            proof = validate_video(partial, stop - start)
            os.replace(partial, target)
            proof.update({"contractId": signature["id"], "startTick": start, "endTickExclusive": stop})
            write_json(receipt, proof)
            for n in range(start, stop):
                (frames / f"tick_{n:06d}.exr").unlink()
            return stop - start
    try:
        completed = 0
        with ThreadPoolExecutor(max_workers=args.workers) as workers:
            futures = [workers.submit(chunk, start) for start in range(0, p["frameCount"], CHUNK)]
            try:
                for future in as_completed(futures):
                    completed += future.result()
                    write_json(job / "progress.json", {"completedFrames": completed, "frameCount": p["frameCount"],
                                                         "completedAtUnix": time.time(), "workers": args.workers,
                                                         "contractId": signature["id"]})
                    print(f"PROGRESS {completed}/{p['frameCount']}", flush=True)
            except BaseException:
                for future in futures:
                    future.cancel()
                raise
        finalize(args)
    finally:
        lock.unlink()


def finalize(args):
    p, job, signature = initialize(args)
    final = job / FINAL_NAME
    receipt_path = job / "audit" / "final-validation.json"
    if sha(args.blend) != signature["blendSha256"]:
        raise ValueError("Original scene changed during review render")

    def final_proof(path):
        proof = validate_video(path, p["frameCount"], audio=True)
        audio = next(s for s in proof["probe"]["streams"] if s["codec_type"] == "audio")
        if abs(float(audio["duration"]) - p["durationSeconds"]) > 0.001:
            raise ValueError("Final audio duration no longer retains the complete bounce")
        proof.update({"contractId": signature["id"], "audioSourceSha256": signature["audioSha256"],
                      "originalSceneUnchanged": True, "runtimeEligible": False})
        return proof

    if final.exists():
        if receipt_path.exists():
            proof = load(receipt_path)
            if proof["sha256"] != sha(final) or proof["contractId"] != signature["id"]:
                raise ValueError("Existing final output does not match receipt")
            print(json.dumps({"final": str(final), "alreadyComplete": True}))
            return
        # A process can exit after atomic promotion but before its receipt.
        # Revalidate the owned completed video; never discard a valid result.
        try:
            proof = final_proof(final)
        except (subprocess.CalledProcessError, ValueError, KeyError, StopIteration):
            quarantine(final)
        else:
            proof["recoveredUnreceiptedFinal"] = True
            write_json(receipt_path, proof)
            print(json.dumps({"final": str(final), "recoveredReceipt": True}))
            return
    segments = []
    for start in range(0, p["frameCount"], CHUNK):
        segment = job / "segments" / f"chunk_{start // CHUNK:04d}.mp4"
        receipt = load(segment.with_suffix(".json"))
        if receipt["contractId"] != signature["id"] or receipt["sha256"] != sha(segment):
            raise ValueError("Assembly segment provenance mismatch")
        segments.append(segment)
    concat = job / "segments.ffconcat"
    concat.write_text("ffconcat version 1.0\n" + "".join("file '" + str(v).replace("'", "'\\''") + "'\n" for v in segments))
    partial = final.with_name(final.stem + ".partial.mp4")
    if partial.exists():
        quarantine(partial)
    run([FFMPEG, "-v", "warning", "-n", "-f", "concat", "-safe", "0", "-i", concat,
         "-i", args.audio, "-map", "0:v:0", "-map", "1:a:0", "-c:v", "copy",
         "-c:a", "aac", "-b:a", "320k", "-ar", "48000", "-movflags", "+faststart",
         "-video_track_timescale", "48000", "-tag:v", "hvc1", partial])
    proof = final_proof(partial)
    os.replace(partial, final)
    write_json(receipt_path, proof)
    print(json.dumps({"final": str(final), "sha256": proof["sha256"]}))


def parser():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("mode", choices=("inside", "qa", "run", "finalize", "inspect", "scene", "verify-scene"))
    p.add_argument("--states", required=True)
    p.add_argument("--audio")
    p.add_argument("--job")
    p.add_argument("--blend", default=SOURCE_BLEND)
    p.add_argument("--blender", default=BLENDER)
    p.add_argument("--frames")
    p.add_argument("--save-scene")
    p.add_argument("--ticks")
    p.add_argument("--strip-start", type=int)
    p.add_argument("--strip-count", type=int, default=20)
    p.add_argument("--qa-accepted", action="store_true")
    p.add_argument("--workers", type=int, choices=(1, 2), default=1)
    return p


def main():
    argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else sys.argv[1:]
    args = parser().parse_args(argv)
    if args.mode == "inside":
        inside_blender(args)
    elif args.mode == "verify-scene":
        verify_saved_scene(args)
    elif args.mode == "inspect":
        p = read_states(args.states)
        print(json.dumps({"settings": SETTINGS, "frameCount": p["frameCount"],
                          "durationSeconds": p["durationSeconds"]}, indent=2))
    else:
        if not args.audio or not args.job:
            raise ValueError("Host operations require --audio and --job")
        {"qa": qa, "run": production, "finalize": finalize, "scene": save_review_scene}[args.mode](args)


if __name__ == "__main__":
    main()
