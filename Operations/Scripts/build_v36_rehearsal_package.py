#!/usr/bin/env python3
"""Generate the V36 rehearsal package; missing or unauditioned audio fails closed.

The reviewed 100-ms states are held exactly (never linearly interpolated). A
separate audio manifest binds approved, tail-preserving six-lane section exports.
This generator does not repurpose a vocal mockup or silently splice old V26 audio.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
REVIEW = Path("Visual-Production/Demos/V36-Expanded-Light-Show-2026-09-09-r1")
STATES = REVIEW / "expanded_v36_light_show_states.json"
OUTPUT = Path("Show-Control/Event-Recipes/V36-Rehearsal-2026-09-11")
PROFILE_ID = "v36_rehearsal"
CAPABILITY = "release-v36-rehearsal-1"
LANES = ("soprano_l1", "soprano_l2", "alto_l1", "alto_l2", "tenor_l", "bass_l")
RUNTIME_COPIES = (
    Path("Software/Singer-Client/assets"),
    Path("Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Resources"),
)


def canonical(payload: object) -> bytes:
    return json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()


def digest(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def read(path: Path) -> dict:
    return json.loads(path.read_text())


def write(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(canonical(payload) + b"\n")


def verify_sources(states: dict, root: Path) -> dict:
    """Keep local source paths out of distributed metadata; verify recorded bytes."""
    sources = {}
    for name, item in states["sources"].items():
        path = Path(item["path"])
        if path.is_absolute():
            try:
                relative = path.relative_to(ROOT)
            except ValueError:
                # Review audio is excluded from the performance package. Its
                # identity is evidence only, never an audio asset to ship.
                if name != "reviewAudio":
                    raise ValueError(f"Unexpected external source: {name}")
                sources[name] = {"sha256": item["sha256"], "use": "review-only-excluded-from-playback"}
                continue
        else:
            relative = path
        if digest(root / relative) != item["sha256"]:
            raise ValueError(f"Source hash mismatch: {relative}")
        sources[name] = {"path": relative.as_posix(), "sha256": item["sha256"]}
    fresh = REVIEW / "Source-Audit/FlashlightsInTheDark_v36_FreshFinale_2026-09-09.musicxml"
    expected = "de177ffe777cb7cc158396b412e0463b200ce68e85db0b2d96ca445bef5704ec"
    if digest(root / fresh) != expected:
        raise ValueError("Fresh September 9 score changed; rerun semantic source audit")
    sources["freshScore"] = {"path": fresh.as_posix(), "sha256": expected}
    return sources


def sections(states: dict) -> list[dict]:
    starts = [{"key": "opening", "label": "Opening, pickup and first silence", "measure": 1, "startSeconds": 0.0}]
    starts += [{"key": s["id"], "label": s["label"], "measure": s["startMeasure"], "startSeconds": s["startSeconds"]} for s in states["sections"]]
    silence = next(x for x in states["blackouts"] if x["id"] == "after-interlude")
    starts += [{"key": "after-interlude", "label": "Silence after the interlude", "measure": 91, "startSeconds": silence["startSeconds"]},
               {"key": "final-tail", "label": "Final sound tail / lights dark", "measure": 141, "startSeconds": states["scoreEndSeconds"]}]
    starts.sort(key=lambda x: x["startSeconds"])
    for i, section in enumerate(starts):
        section["id"] = i + 1
        section["endSeconds"] = starts[i + 1]["startSeconds"] if i + 1 < len(starts) else states["durationSeconds"]
        if section["endSeconds"] <= section["startSeconds"]:
            raise ValueError("Nonpositive or duplicated cue boundary")
        section["durationMs"] = round((section["endSeconds"] - section["startSeconds"]) * 1000, 3)
        section["transition"] = "await-next-GO; audio-tail-policy-requires-audition"
    return starts


def held_keyframes(values: list[float], start: float, end: float, tick: float) -> list[dict]:
    """Crop a held signal, including fractional-bin section boundaries."""
    if not values or tick <= 0 or end <= start or start < 0:
        raise ValueError("Invalid light timeline or crop")
    if any(not math.isfinite(v) or v < 0 or v > 1 for v in values):
        raise ValueError("Nonfinite/out-of-range light output")
    first = min(len(values) - 1, max(0, math.floor(start / tick + 1e-8)))
    frames = [{"atMs": 0.0, "level": float(values[first]), "interpolation": "step"}]
    for index in range(first + 1, min(len(values), math.ceil(end / tick))):
        t = index * tick
        if t >= end - 1e-9:
            break
        value = float(values[index])
        if value != frames[-1]["level"]:
            frames.append({"atMs": round((t - start) * 1000, 3), "level": value, "interpolation": "step"})
    frames.append({"atMs": round((end - start) * 1000, 3), "level": 0.0, "interpolation": "step"})
    return frames


def decoded_duration(path: Path) -> float:
    """A matching hash is not evidence that a recording can actually play."""
    probe = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "stream=codec_type:format=duration", "-of", "json", str(path)], check=True, capture_output=True, text=True)
    data = json.loads(probe.stdout)
    if not any(s.get("codec_type") == "audio" for s in data.get("streams", [])):
        raise ValueError("No audio stream")
    duration = float(data["format"]["duration"]) * 1000
    if not math.isfinite(duration) or duration <= 0:
        raise ValueError("Invalid decoded duration")
    subprocess.run(["ffmpeg", "-v", "error", "-xerror", "-i", str(path), "-f", "null", "-"], check=True, capture_output=True)
    return duration


def build(states: dict, source_hashes: dict, audio: dict | None = None, root: Path = ROOT) -> dict:
    if states.get("schemaVersion") != "v36-expanded-light-show-states-1" or states.get("fps") != 10:
        raise ValueError("Expected the verified September 9 10-Hz V36 state grid")
    phones = states["phones"]
    if len(phones) != 36 or sum(p["role"] == "primary" for p in phones) != 30 or sum(p["role"] == "reserve" for p in phones) != 6:
        raise ValueError("Expected 30 primaries and six reserves")
    slots = [int(p["endpointId"].split("-")[-1]) for p in phones]
    if sorted(slots) != list(range(1, 37)):
        raise ValueError("Endpoints must map uniquely to all 36 anonymous slots")
    for p in phones:
        if len(p["brightness"]) != states["frameCount"]:
            raise ValueError("Incomplete phone timeline")
        if p["role"] == "reserve" and any(p["brightness"]):
            raise ValueError("Reserve must be dark until explicitly assigned")
    cues = sections(states)
    boundary_hash = hashlib.sha256(canonical(cues)).hexdigest()
    assets, hashes, problems = [], {}, []
    if audio is None:
        problems.append("Current clean electronics and six primer section exports have not been bound")
    else:
        source_hashes = dict(source_hashes)
        source_hashes["audioAcceptanceManifest"] = {"sha256": hashlib.sha256(canonical(audio)).hexdigest(), "use": "audio-source-routing-and-transition-acceptance"}
        if not isinstance(audio.get("acceptanceRevision"), str) or not audio["acceptanceRevision"].strip():
            problems.append("Audio acceptance revision is missing")
        exports = audio.get("sourceExports", [])
        roles = {"electronics", *LANES}
        if not isinstance(exports, list) or len(exports) != 7 or {e.get("role") for e in exports if isinstance(e, dict)} != roles or any(not isinstance(e, dict) or not re.fullmatch(r"[0-9a-f]{64}", e.get("sha256", "")) for e in exports):
            problems.append("Seven clean source export hashes (electronics plus six primer lanes) required")
        else:
            source_hashes["cleanAudioExports"] = {e["role"]: e["sha256"] for e in exports}
        for flag in ("approvedForPerformance", "transitionsApproved", "mockupChoirExcluded", "practicePianoExcluded", "clickExcluded", "audioRoutingApproved", "commonTimingOriginVerified"):
            if audio.get(flag) is not True:
                problems.append(f"Audio acceptance missing: {flag}")
        if len(audio.get("lanes", [])) != 6 or set(audio.get("lanes", [])) != set(LANES):
            raise ValueError("Exactly six distinct Light Chorus primer lanes required")
        if audio.get("sectionBoundaryHash") != boundary_hash:
            problems.append("Audio section boundaries do not match this cue table")
        routing = audio.get("audioRouting", {})
        primary_slots = {str(slot) for slot, p in zip(slots, phones) if p["role"] == "primary"}
        if set(routing) != primary_slots or set(routing.values()) != set(LANES):
            problems.append("Explicit six-lane audio assignments for all 30 primaries required")
    endpoints = [{"slot": slot, "endpointId": p["endpointId"], "role": p["role"],
                  "lightRouteId": p.get("routeId"), "audioLane": p["reviewLaneKey"] if p["role"] == "primary" else None}
                 for slot, p in zip(slots, phones)]
    if audio:
        for endpoint in endpoints:
            if endpoint["role"] == "primary":
                endpoint["audioLane"] = audio.get("audioRouting", {}).get(str(endpoint["slot"]), endpoint["audioLane"])
    events = []
    for section in cues:
        electronics, lighting = {}, {}
        for lane in LANES:
            asset = f"available-sounds/v36-rehearsal/{lane}/cue-{section['id']:02d}.mp3"
            assets.append(asset)
            record = (audio or {}).get("assets", {}).get(asset)
            if record:
                expected = record.get("sha256", "")
                file = root / "Software/Singer-Client" / asset
                if not file.is_file() or digest(file) != expected:
                    problems.append(f"Missing or changed audio: {asset}")
                elif not math.isfinite(float(record.get("durationMs", 0))) or float(record.get("durationMs", 0)) <= 0:
                    problems.append(f"Invalid audio duration: {asset}")
                else:
                    try:
                        actual_duration = decoded_duration(file)
                        if abs(actual_duration - float(record["durationMs"])) > 50:
                            raise ValueError("Declared duration differs by more than 50 ms")
                        hashes[asset] = expected
                    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
                        problems.append(f"Audio decode validation failed: {asset} ({type(error).__name__})")
            elif audio:
                problems.append(f"Unspecified section audio: {asset}")
        for endpoint, p in zip(endpoints, phones):
            key = f"slot_{endpoint['slot']}"
            frames = held_keyframes(p["brightness"], section["startSeconds"], section["endSeconds"], 0.1)
            lighting[key] = {"label": p["endpointId"], "summary": section["label"], "motion": "v36-held-grid", "peakLevel": max(f["level"] for f in frames), "durationMs": section["durationMs"], "keyframes": frames}
            if endpoint["role"] == "primary":
                asset = f"available-sounds/v36-rehearsal/{endpoint['audioLane']}/cue-{section['id']:02d}.mp3"
                record = (audio or {}).get("assets", {}).get(asset, {})
                electronics[key] = {"sample": asset, "channelMode": "mono_sum", "durationMs": record.get("durationMs", section["durationMs"]), "timingRule": "live-section-start-natural-rate", "fadeInMs": 0.0, "fadeOutMs": 0.0}
        events.append({"id": section["id"], "measure": section["measure"], "measureToken": str(section["measure"]), "scoreMeasureOrdinal": section["measure"], "position": "preroll" if section["id"] == 1 else "section-anchor", "scoreLabel": section["label"], "sectionKey": section["key"], "sourceStartMs": round(section["startSeconds"] * 1000, 3), "sourceEndMs": round(section["endSeconds"] * 1000, 3), "transition": section["transition"], "primer": {}, "electronics": {}, "electronicsByPart": electronics, "lighting": {"summary": section["label"], "scoreDynamics": "V36 authored", "designTags": ["v36", "fixed-rate-section", "note-gated"], "durationMs": section["durationMs"], "parts": lighting}})
    payload = {"schemaVersion": "v36-rehearsal-package-1", "releaseCapability": CAPABILITY,
               "profileId": PROFILE_ID, "profileLabel": "V36 Rehearsal", "protocolVersion": 2,
               "scoreMusicXml": source_hashes["freshScore"]["path"], "sourceHashes": source_hashes,
               "runtimeReady": not problems and len(hashes) == len(assets), "readinessBlockers": sorted(set(problems)),
               "requiredAudioAssets": assets, "audioAssetHashes": hashes, "endpoints": endpoints,
               "sections": cues, "sectionBoundaryHash": boundary_hash, "eventCount": len(events), "events": events,
               "timingMode": "operator-section-cues-fixed-rate-audio", "scoreMeasureCount": 141,
               "scoreOriginSeconds": states["scoreOriginSeconds"], "durationSeconds": states["durationSeconds"],
               "v3TransportImplemented": False, "automaticReserveTakeoverImplemented": False}
    stage_path = root / "Show-Control/Topology/FlashlightsInTheDark_StageGroups.json"
    if stage_path.is_file():
        stage_groups = read(stage_path)
        seat_ids = [seat for group in stage_groups["groups"] for seat in group["seats"]]
        if len(seat_ids) != 59 or len(set(seat_ids)) != 59:
            raise ValueError("Stage groups must cover every seat exactly once")
        payload["seatStageGroups"] = stage_groups
        payload["sourceHashes"]["seatStageGroups"] = {"path": str(stage_path.relative_to(root)), "sha256": digest(stage_path)}
    payload["showHash"] = hashlib.sha256(canonical(payload)).hexdigest()
    return payload


def profiles(payload: dict) -> dict:
    def item(id: str, label: str, score: str, count: int) -> dict:
        return {"id": id, "label": label, "shortLabel": label, "runtimeReady": False, "triggerCount": count, "scoreMusicXml": score, "triggerPositionSource": "", "notes": "Inactive historical reference; not the V36 performance."}
    active = item(PROFILE_ID, "V36 Rehearsal", payload["scoreMusicXml"], payload["eventCount"])
    active.update(runtimeReady=payload["runtimeReady"], triggerPositionSource=f"{OUTPUT}/cue_table.json", lightShowManifest=f"{OUTPUT}/event_recipes.json", notes="Complete section map; " + ("audio source/transition acceptance recorded; physical acceptance still required" if payload["runtimeReady"] else "; ".join(payload["readinessBlockers"])))
    return {"activeProfileId": PROFILE_ID, "profiles": [active, item("full_version", "Legacy V26", "Engraving/Scores/FlashlightsInTheDark_v26_NewerScoreWithFewerParts.musicxml", 12), item("tour_cut", "Legacy tour cut", "Engraving/Scores/FlashlightsInTheDark_v32_TourCut.musicxml", 7)]}


def generate(root: Path = ROOT, audio_manifest: Path | None = None, check: bool = False) -> dict:
    states = read(root / STATES)
    sources = verify_sources(states, root)
    sources["reviewStates"] = {"path": STATES.as_posix(), "sha256": digest(root / STATES)}
    payload = build(states, sources, read(audio_manifest) if audio_manifest else None, root)
    generated = {OUTPUT / "event_recipes.json": payload, OUTPUT / "cue_table.json": {"showHash": payload["showHash"], "sections": payload["sections"]}, Path("Show-Control/Show-Profiles/show_profiles.json"): profiles(payload)}
    for directory in RUNTIME_COPIES:
        generated[directory / "event_recipes.json"] = payload
        generated[directory / "show_profiles.json"] = profiles(payload)
    for path, content in generated.items():
        if check:
            if not (root / path).is_file() or (root / path).read_bytes() != canonical(content) + b"\n":
                raise ValueError(f"Generated asset drift: {path}")
        else:
            write(root / path, content)
    table = "# V36 rehearsal cue table\n\nGenerated from the September 9 review. Transitions require audition; times below are reference playback positions, not a click requirement.\n\n| Cue | Score | Label | Start (s) | End (s) |\n| --- | --- | --- | ---: | ---: |\n"
    for cue in payload["sections"]:
        table += f"| {cue['id']} | M{cue['measure']} | {cue['label']} | {cue['startSeconds']:.3f} | {cue['endSeconds']:.3f} |\n"
    if check:
        if (root / OUTPUT / "cue_table.md").read_text() != table:
            raise ValueError("Generated cue-table Markdown drift")
    else:
        (root / OUTPUT / "cue_table.md").write_text(table)
    return payload


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--audio-manifest", type=Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    result = generate(audio_manifest=args.audio_manifest, check=args.check)
    print(json.dumps({"showHash": result["showHash"], "events": result["eventCount"], "runtimeReady": result["runtimeReady"], "readinessBlockers": result["readinessBlockers"]}))
