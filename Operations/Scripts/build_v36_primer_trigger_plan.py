#!/usr/bin/env python3
"""Build an unapproved, score-timed primer attack plan for V36 audition.

This is source analysis, never a runtime recipe. The clean electronics export,
tone choices, polyphony, and musical acceptance remain separate decisions.
"""
from __future__ import annotations

import hashlib
import json
from fractions import Fraction
from pathlib import Path

from expanded_v36_light_show import load_clock

ROOT = Path(__file__).resolve().parents[2]
ACTIVITY = ROOT / "Engraving/Score-Study/FlashlightsInTheDark_v36_LightChorusNoteActivity.json"
TIMELINE = ROOT / "Show-Control/Playback/V36/musical_playback.json"
BANK = ROOT / "Software/Singer-Client/assets/primer_banks.json"
TIMING = ROOT / "Show-Control/Audio-Trigger-Plans/V36-primer-timing.json"
ALIGNMENT = ROOT / "Show-Control/Audio-Trigger-Plans/V36-primer-bank-alignment.json"
OUTPUT = ROOT / "Show-Control/Audio-Trigger-Plans/V36-primer-attacks-candidate.json"


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build() -> dict:
    activity = json.loads(ACTIVITY.read_text())
    timeline = json.loads(TIMELINE.read_text())
    bank = json.loads(BANK.read_text())
    alignment = json.loads(ALIGNMENT.read_text())["samples"]
    for name, row in alignment.items():
        normal = name.replace("_dry", "")
        prefix = "available-sounds/primerTones/"
        if bank["assets"].get(prefix + name) != row["drySha256"] or bank["assets"].get(prefix + normal) != row["normalSha256"]:
            raise ValueError("Primer onset calibration is stale: " + name)
    clock, _ = load_clock(activity, Fraction(str(timeline["scoreOriginSeconds"])))
    sections = timeline["sections"]
    offset = int(bank["midiToSampleOffset"])
    assets = bank["assets"]
    timing = json.loads(TIMING.read_text())
    advance = Fraction(str(timing["advanceQuarterNotes"]))
    advance_ms = Fraction(str(timing.get("advanceMilliseconds", 0)))
    if advance < 0:
        raise ValueError("Primer advance must be nonnegative")
    attacks = []
    missing = set()
    for group in activity["groups"]:
        for note in group["noteEvents"]:
            quarter = clock.quarter(note["start"]) - advance
            elapsed = clock.elapsed(quarter) if quarter >= 0 else quarter * 60 / clock.tempos[0][1]
            at = max(0.0, float(clock.origin + elapsed - advance_ms / 1000))
            section = max((s for s in sections if s["startSeconds"] <= at),
                          key=lambda s: s["startSeconds"], default=None)
            if section is None:
                raise ValueError(f"Note before first section: {note['id']}")
            sample = f"available-sounds/primerTones/Short{note['midi'] - offset}.mp3"
            dry = sample.removesuffix(".mp3") + "_dry.mp3"
            for candidate in (sample, dry):
                if candidate not in assets or not (ROOT / "Software/Singer-Client" / candidate).is_file():
                    missing.add(candidate)
            attacks.append({
                "sourceNoteId": note["id"], "lane": group["key"],
                "midi": note["midi"], "sectionId": section["id"],
                "atMs": round((at - section["startSeconds"]) * 1000, 3),
                "normalSample": sample, "drySample": dry,
                "dryOffsetMs": alignment[Path(dry).name]["dryOffsetMs"],
                "normalOffsetMs": alignment[Path(dry).name].get("normalOffsetMs", 0),
            })
    attacks.sort(key=lambda a: (a["sectionId"], a["atMs"], a["lane"], a["sourceNoteId"]))
    return {
        "schemaVersion": "v36-primer-attacks-candidate-1",
        "runtimeReady": False,
        "sourceHashes": {"activity": sha256(ACTIVITY), "timeline": sha256(TIMELINE), "bank": sha256(BANK), "timing": sha256(TIMING), "bankAlignment": sha256(ALIGNMENT)},
        "advanceQuarterNotes": float(advance),
        "advanceMilliseconds": float(advance_ms),
        "attackCount": len(attacks),
        "missingSamples": sorted(missing),
        "readinessBlockers": [
            "Clean electronics source export and routing not approved",
            "Normal versus Dry tone choice and overlapping four-second attacks not auditioned",
            "Score-timed attack schedule is not implemented in the phone runtime",
            *(["Score pitches exceed the bundled tone bank"] if missing else []),
        ],
        "attacks": attacks,
    }


if __name__ == "__main__":
    payload = build()
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT.write_text(json.dumps(payload, sort_keys=True, separators=(",", ":")) + "\n")
    print(f"{payload['attackCount']} candidate attacks; {len(payload['missingSamples'])} missing sample variants")
