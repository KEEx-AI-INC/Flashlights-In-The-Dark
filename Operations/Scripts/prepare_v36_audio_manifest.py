#!/usr/bin/env python3
"""Inventory candidate six-lane section exports without granting musical approval.

Place candidate files under Singer-Client/available-sounds/v36-rehearsal/<lane>/
cue-XX.mp3. This does not cut source audio at arbitrary score boundaries: Jon must
audition anticipations and decay tails before their placement is final.
"""
import argparse
import json
from pathlib import Path

import build_v36_rehearsal_package as package


def prepare():
    states = package.read(package.ROOT / package.STATES)
    show = package.build(states, package.verify_sources(states, package.ROOT))
    assets, missing = {}, []
    for key in show["requiredAudioAssets"]:
        path = package.ROOT / "Software/Singer-Client" / key
        if not path.is_file():
            missing.append(key)
            continue
        assets[key] = {"sha256": package.digest(path), "durationMs": round(package.decoded_duration(path), 3)}
    result = {"schemaVersion": "v36-rehearsal-audio-1", "sectionBoundaryHash": show["sectionBoundaryHash"], "lanes": list(package.LANES), "sourceExports": [], "commonTimingOriginVerified": False, "audioRouting": {str(e["slot"]): e["audioLane"] for e in show["endpoints"] if e["role"] == "primary"}, "routingNote": "PROPOSAL ONLY: review light-inspection lane is not evidence of an approved sound assignment.", "assets": assets, "missingAssets": missing, "auditionNotes": "Record reversed attacks, primers before entrances, overlapping tails, M104 and final decay here."}
    for flag in ("approvedForPerformance", "transitionsApproved", "mockupChoirExcluded", "practicePianoExcluded", "clickExcluded", "audioRoutingApproved"):
        result[flag] = False
    result["acceptanceRevision"] = ""
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="A NEW candidate manifest path; existing decisions are never overwritten.")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("Output exists. Choose a new revision to preserve prior approvals.")
    result = prepare()
    package.write(args.output, result)
    print(json.dumps({"path": str(args.output), "verifiedAssets": len(result["assets"]), "missingAssets": len(result["missingAssets"]), "approved": False}))
