#!/usr/bin/env python3
"""Snapshot identities; never promote historical or unbound acceptance evidence."""
import argparse
import hashlib
import json
import re
import subprocess
from datetime import datetime, timezone
from pathlib import Path

from build_v36_rehearsal_package import canonical, RUNTIME_COPIES

ROOT = Path(__file__).resolve().parents[2]
OUTPUT = ROOT / "Documentation/Project-Management/RELEASE_MANIFEST_2026-09-11.json"
DOMAINS = ("Software", "Operations/Scripts", "Operations/Tools",
           "Show-Control/Event-Recipes/V36-Rehearsal-2026-09-11",
           "Show-Control/Show-Profiles")


def git(*args):
    return subprocess.check_output(["git", "-C", str(ROOT), *args], text=True).strip()


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def verified_package(root=ROOT):
    recipe = root / "Show-Control/Event-Recipes/V36-Rehearsal-2026-09-11/event_recipes.json"
    raw = recipe.read_bytes()
    package = json.loads(raw)
    unsigned = dict(package)
    declared = unsigned.pop("showHash")
    if hashlib.sha256(canonical(unsigned)).hexdigest() != declared or raw != canonical(package) + b"\n":
        raise ValueError("Canonical package identity/encoding changed; regenerate before recording")
    for directory in RUNTIME_COPIES:
        if (root / directory / "event_recipes.json").read_bytes() != raw:
            raise ValueError(f"Runtime recipe drift: {directory}")
        if (root / directory / "show_profiles.json").read_bytes() != (root / "Show-Control/Show-Profiles/show_profiles.json").read_bytes():
            raise ValueError(f"Runtime profile drift: {directory}")
    return recipe, package


def mac_version():
    project = ROOT / "Software/Conductor-MacOS/FlashlightsInTheDark.xcodeproj/project.pbxproj"
    objects = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(project)]))["objects"]
    versions = set()
    for target in objects.values():
        if target.get("productType") != "com.apple.product-type.application":
            continue
        for key in objects[target["buildConfigurationList"]]["buildConfigurations"]:
            settings = objects[key]["buildSettings"]
            versions.add((str(settings["MARKETING_VERSION"]), str(settings["CURRENT_PROJECT_VERSION"])))
    if len(versions) != 1:
        raise ValueError("macOS app configurations disagree on release version")
    name, build = versions.pop()
    return f"{name}+{build}"


def bound_evidence(entries, source_hash, show_hash):
    """Absent tested identity is unknown, never silently attached to today's source."""
    result = []
    for entry in entries:
        item = dict(entry)
        item["appliesToCurrentInputs"] = (
            item.get("sourceInputHash") == source_hash and
            item.get("showHash") == show_hash
        )
        if not item["appliesToCurrentInputs"]:
            item["identityStatus"] = "historical-or-unbound"
        else:
            item["identityStatus"] = "matched"
        result.append(item)
    return result


def snapshot():
    recipe, package = verified_package()
    paths = git("ls-files", "--cached", "--others", "--exclude-standard", "--", *DOMAINS).splitlines()
    suffixes = {".swift", ".kt", ".dart", ".py", ".sh", ".yaml", ".json", ".lock",
                ".resolved", ".pbxproj", ".xcscheme", ".gradle", ".kts", ".xml",
                ".plist", ".entitlements", ".xcconfig", ".xcprivacy", ".h", ".m",
                ".mm", ".properties"}
    inputs = {p: sha(ROOT / p) for p in sorted(set(paths))
              if (ROOT / p).is_file() and
              (Path(p).name == "Podfile" or Path(p).suffix in suffixes)}
    source_hash = hashlib.sha256(canonical(inputs)).hexdigest()
    version = re.search(r"^version:\s*(\S+)", (ROOT / "Software/Singer-Client/pubspec.yaml").read_text(), re.M).group(1)
    mac = mac_version()
    if mac != version:
        raise ValueError(f"App versions are not matched: singer {version}, Mac {mac}")
    old = json.loads(OUTPUT.read_text()) if OUTPUT.exists() else {}
    evidence = lambda key: bound_evidence(old.get(key, []), source_hash, package["showHash"])
    return {
        "schemaVersion": "flashlights-release-record-2",
        "recordedAtUtc": datetime.now(timezone.utc).isoformat(),
        "releaseStatus": "development-not-distributed",
        "source": {"baseRevision": git("rev-parse", "HEAD"),
                   "worktreeDirty": bool(git("status", "--porcelain", "--", *DOMAINS)),
                   "inputHash": source_hash, "inputFileHashes": inputs},
        "apps": {"ios": version, "android": version, "macOS": mac},
        "protocolVersion": 2, "releaseCapability": package["releaseCapability"],
        "show": {"profile": package["profileId"], "identityHash": package["showHash"],
                 "fileSha256": sha(recipe), "runtimeReady": package["runtimeReady"],
                 "sectionCount": package["eventCount"], "audioAssetHashes": package["audioAssetHashes"]},
        "automatedTestEvidence": evidence("automatedTestEvidence"),
        "buildEvidence": evidence("buildEvidence"),
        "installationEvidence": evidence("installationEvidence") if isinstance(old.get("installationEvidence"), list) else [],
        "physicalAcceptanceEvidence": evidence("physicalAcceptanceEvidence"),
        "pendingGates": ["Ordinary iOS tester installation", "Ordinary Android tester installation",
                         "Physical button-to-light and button-to-sound timing", "Across-phone onset spread",
                         "Zero duplicate attacks/output after stop", "Three full ensemble traversals",
                         "45-minute operation", "Venue listening and musical acceptance"],
        "knownLimitations": package["readinessBlockers"] + [
            "Section boundaries/audio assignments need Jon's audition",
            "No distributed candidate or ordinary-tester installation verified",
            "Fixed-rate sections; no v3 beat transport or automatic reserve takeover",
            "Router model/firmware and exact concert date unconfirmed"],
        "evidencePolicy": "Every result must name tested sourceInputHash/showHash; build/install/physical records also name artifact SHA256. Changed identities retain historical records, never new acceptance.",
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--write", action="store_true", help="Refresh identities; keep historical evidence explicitly historical")
    args = parser.parse_args()
    record = snapshot()
    if args.write:
        OUTPUT.write_text(json.dumps(record, indent=2) + "\n")
    print(json.dumps({"path": str(OUTPUT), "sourceInputHash": record["source"]["inputHash"],
                      "showHash": record["show"]["identityHash"], "runtimeReady": record["show"]["runtimeReady"]}))
