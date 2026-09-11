#!/usr/bin/env python3
"""Extract exact-frame, SDR inspection stills from the delivered HDR review.

Never edits the movie. The inverse PQ transform recovers the 100-nit reference
linear image, followed by the approved Blender review Mobius SDR transform.
"""
from pathlib import Path
import hashlib
import importlib.util
import json
import shlex
import subprocess

from PIL import Image, ImageDraw, ImageFont


OUT = Path(__file__).resolve().parent
REPO = OUT.parents[3]
MOVIE = OUT.parent / "FlashlightsInTheDark_v36_Expanded_720p10_HDR10_2026-09-09.mp4"
STATES = OUT.parent / "expanded_v36_light_show_states.json"
SCRIPT = REPO / "Operations/Scripts/expanded_v36_blender_review.py"
REMOTE_JOB = Path("/Users/JDNelson/KEEx-AI-INC/Flashlights-In-The-Dark/Visual-Production/Blender/Renders/V36-Expanded-Review-2026-09-09-720p10-HDR-r1")
REMOTE_MOVIE = REMOTE_JOB / MOVIE.name
REMOTE_OUT = REMOTE_JOB / "final-video-qa-independent"
SSH = ["ssh", "-o", "RemoteCommand=none", "-o", "RequestTTY=no", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "apex-01"]
SAMPLES = [
    (6.3, "Opening: audience-left crest"),
    (8.0, "Opening: central travel"),
    (10.0, "Opening: diminishing embers"),
    (11.8, "Opening: final eligible ember bin"),
    (11.9, "M2: rounded blackout start"),
    (216.1, "M79: pre-interlude buildup"),
    (219.5, "M80: sustained vocal light"),
    (220.3, "M80 b2: electronic release"),
    (232.0, "Interlude: answering waves"),
    (243.7, "M86-88: dense climax"),
    (249.0, "M89: dissipation underway"),
    (253.0, "M90: residual points"),
    (255.2, "M91: rounded blackout start"),
    (275.2, "Before M97: blackout retained"),
    (276.3, "M97: tender Bass entrance"),
    (279.6, "M98: widening tender return"),
    (298.6, "M104: dark routing handoff"),
    (299.5, "M104: shared attack"),
    (420.0, "Late chandelier"),
    (441.8, "Final held image / complete tail"),
]


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def main():
    if MOVIE.stat().st_size != 27489495:
        raise ValueError("Movie transfer incomplete or unexpected source version")
    source_sha = digest(MOVIE)
    spec = importlib.util.spec_from_file_location("review", SCRIPT)
    review = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(review)
    states = json.loads(STATES.read_text())
    times = [round(t * 10) for t, _ in SAMPLES]
    selection = "+".join(f"eq(n,{n})" for n in times)
    inverse_pq = (
        "zscale=pin=bt2020:tin=smpte2084:min=bt2020nc:rin=limited:"
        "p=bt709:t=linear:m=gbr:r=full:npl=100,format=gbrpf32le,"
    )
    tone_map = inverse_pq + review.sdr_filter()
    first = OUT / "still_01.png"
    if first.exists():
        raise FileExistsError("QA stills already exist; preserve the previous extraction")
    remote_sha = subprocess.run(SSH + [shlex.join(["shasum", "-a", "256", str(REMOTE_MOVIE)])], check=True, capture_output=True, text=True).stdout.split()[0]
    if remote_sha != source_sha:
        raise ValueError("Remote finished movie differs from the local delivery")
    subprocess.run(SSH + [shlex.join(["mkdir", "-p", str(REMOTE_OUT)])], check=True)
    command = [
        "/opt/homebrew/bin/ffmpeg", "-v", "error", "-xerror", "-n", "-i", str(MOVIE),
        "-map", "0:v:0", "-vf", f"select='{selection}',{tone_map}",
        "-fps_mode", "vfr", "-frames:v", str(len(SAMPLES)), str(REMOTE_OUT / "still_%02d.png"),
    ]
    command[command.index("-i") + 1] = str(REMOTE_MOVIE)
    subprocess.run(SSH + [shlex.join(command)], check=True)
    subprocess.run(["scp", "-q", "-o", "RemoteCommand=none", "-o", "RequestTTY=no", "apex-01:" + str(REMOTE_OUT / "still_*.png"), str(OUT)], check=True)
    probe = json.loads(subprocess.run([
        "/opt/homebrew/bin/ffprobe", "-v", "error", "-show_streams", "-show_format",
        "-of", "json", str(MOVIE),
    ], check=True, capture_output=True, text=True).stdout)
    frames = []
    for i, (seconds, label) in enumerate(SAMPLES, 1):
        n = round(seconds * 10)
        path = OUT / f"still_{i:02d}.png"
        with Image.open(path) as im:
            if im.size != (1280, 720):
                raise ValueError("Unexpected extracted frame dimensions")
            brightness = [v["brightness"][n] for v in states["phones"]]
            frames.append({
                "index": i, "label": label, "seconds": seconds,
                "videoFrameZeroBased": n, "sourceAnimationFrame": 1 + 6 * n,
                "path": str(path), "sha256": digest(path),
                "controlBrightnessSum": sum(brightness),
                "controlActivePhoneCount": sum(v > 0 for v in brightness),
            })
    font_path = "/System/Library/Fonts/Supplemental/Arial.ttf"
    font = ImageFont.truetype(font_path, 14)
    title = ImageFont.truetype(font_path, 22)
    sheet = Image.new("RGB", (1280, 1244), (21, 23, 26))
    draw = ImageDraw.Draw(sheet)
    draw.text((16, 10), "Flashlights in the Dark - final HDR movie inspection", font=title, fill="white")
    draw.text((16, 39), "Exact 10 fps frames | SDR Mobius preview | Fixed audience-wide camera | No audio audition", font=font, fill=(185, 193, 203))
    for j, frame in enumerate(frames):
        x, y = (j % 4) * 320, 72 + (j // 4) * 234
        with Image.open(frame["path"]) as im:
            sheet.paste(im.resize((320, 180), Image.Resampling.LANCZOS), (x, y))
        draw.text((x + 8, y + 186), f'{frame["seconds"]:.1f}s | {frame["label"]}', font=font, fill="white")
        draw.text((x + 8, y + 208), f'{frame["controlActivePhoneCount"]} active phones | frame {frame["videoFrameZeroBased"]}', font=font, fill=(169, 180, 195))
    sheet_path = OUT / "final_video_contact_sheet.jpg"
    sheet.save(sheet_path, quality=94, subsampling=0)
    evidence = {
        "kind": "Final HDR video exact-frame visual inspection",
        "source": str(MOVIE), "sourceSha256": source_sha,
        "sourceBytes": MOVIE.stat().st_size,
        "stateSource": str(STATES), "stateSha256": digest(STATES),
        "extraction": "Select exact zero-based frame n at t=n/10 from actual finished MP4; no seek rounding",
        "extractionHost": "Apex-01 over Tailscale; source hash matched local finished movie before extraction",
        "sdrFilter": tone_map,
        "limits": ["SDR inspection is tone mapped and is not an HDR display calibration.", "Stills do not establish motion quality or audio audition."],
        "probe": probe, "frames": frames,
        "contactSheet": str(sheet_path), "contactSheetSha256": digest(sheet_path),
    }
    (OUT / "final_video_stills.json").write_text(json.dumps(evidence, indent=2) + "\n")
    print(json.dumps({"sourceSha256": source_sha, "stills": len(frames), "contactSheet": str(sheet_path)}))


if __name__ == "__main__":
    main()
