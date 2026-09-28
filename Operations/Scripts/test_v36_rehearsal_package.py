#!/usr/bin/env python3
"""Independent checks of the generated rehearsal boundary and fail-closed gates."""
import copy
import hashlib
import math
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import build_v36_rehearsal_package as package


class PackageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.states = package.read(package.ROOT / package.STATES)
        cls.sources = package.verify_sources(cls.states, package.ROOT)
        cls.payload = package.build(cls.states, cls.sources)

    def test_complete_contiguous_coverage(self):
        cues = self.payload["sections"]
        self.assertEqual(len(cues), 23)
        self.assertEqual(cues[0]["startSeconds"], 0)
        self.assertEqual(cues[-1]["endSeconds"], self.states["durationSeconds"])
        self.assertEqual(cues[-1]["key"], "final-tail")
        for left, right in zip(cues, cues[1:]):
            self.assertEqual(left["endSeconds"], right["startSeconds"])
        self.assertEqual(self.payload["scoreMeasureCount"], 141)

    def test_unapproved_audio_cannot_arm(self):
        self.assertFalse(self.payload["runtimeReady"])
        self.assertEqual(len(self.payload["requiredAudioAssets"]), 138)
        self.assertTrue(self.payload["readinessBlockers"])
        self.assertTrue(all(not p["runtimeReady"] for p in package.profiles(self.payload)["profiles"]))

    def test_show_hash_covers_every_runtime_field(self):
        content = copy.deepcopy(self.payload)
        actual = content.pop("showHash")
        self.assertEqual(actual, hashlib.sha256(package.canonical(content)).hexdigest())
        content["events"][0] = dict(content["events"][0], measure=99)
        self.assertNotEqual(actual, hashlib.sha256(package.canonical(content)).hexdigest())

    def test_reserved_slots_and_sound_independent_of_darkness(self):
        reserves = {e["slot"] for e in self.payload["endpoints"] if e["role"] == "reserve"}
        self.assertEqual(reserves, {2, 6, 15, 19, 27, 31})
        for event in self.payload["events"]:
            self.assertEqual(len(event["electronicsByPart"]), 30)
            self.assertEqual(len(event["lighting"]["parts"]), 36)
            for slot in reserves:
                self.assertNotIn(f"slot_{slot}", event["electronicsByPart"])
                self.assertTrue(all(f["level"] == 0 for f in event["lighting"]["parts"][f"slot_{slot}"]["keyframes"]))
        dark = next(e for e in self.payload["events"] if e["sectionKey"] == "after-interlude")
        self.assertTrue(dark["electronicsByPart"], "Silence in light must not remove required audio")

    def test_every_held_frame_reconstructs_the_review(self):
        for cue, event in zip(self.payload["sections"], self.payload["events"]):
            for phone in self.states["phones"]:
                slot = int(phone["endpointId"].split("-")[-1])
                frames = event["lighting"]["parts"][f"slot_{slot}"]["keyframes"]
                cursor = 0
                for index in range(math.ceil(cue["startSeconds"] * 10), min(self.states["frameCount"], math.floor(cue["endSeconds"] * 10))):
                    at = index * 100 - cue["startSeconds"] * 1000
                    while cursor + 1 < len(frames) and frames[cursor + 1]["atMs"] <= at + 0.001:
                        cursor += 1
                    self.assertEqual(frames[cursor]["level"], phone["brightness"][index], (cue["id"], slot, index))
                self.assertEqual(frames[-1]["level"], 0)

    def test_blackouts_include_partial_bins(self):
        for window in self.states["blackouts"]:
            for phone in self.states["phones"]:
                for index in range(math.floor(window["startSeconds"] * 10), math.ceil(window["endSeconds"] * 10)):
                    self.assertEqual(phone["brightness"][index], 0, (window["id"], phone["endpointId"], index))

    def test_fractional_crop_uses_hold_not_interpolation(self):
        frames = package.held_keyframes([0, 1, 0.5, 0], 0.15, 0.29, 0.1)
        self.assertEqual(frames, [{"atMs": 0.0, "level": 1.0, "interpolation": "step"}, {"atMs": 50.0, "level": 0.5, "interpolation": "step"}, {"atMs": 140.0, "level": 0.0, "interpolation": "step"}])

    def test_bad_light_or_topology_rejected(self):
        for values in ([], [math.nan], [1.01], [-0.1]):
            with self.assertRaises(ValueError):
                package.held_keyframes(values, 0, 1, 0.1)
        bad = copy.deepcopy(self.states)
        bad["phones"][0]["endpointId"] = bad["phones"][1]["endpointId"]
        with self.assertRaises(ValueError):
            package.build(bad, self.sources)

    def test_tampered_source_rejected(self):
        bad = copy.deepcopy(self.states)
        bad["sources"]["choreography"]["sha256"] = "0" * 64
        with self.assertRaisesRegex(ValueError, "hash mismatch"):
            package.verify_sources(bad, package.ROOT)

    def test_empty_audio_with_correct_hash_is_not_ready(self):
        audio = {flag: True for flag in ("approvedForPerformance", "transitionsApproved", "mockupChoirExcluded", "practicePianoExcluded", "clickExcluded", "audioRoutingApproved")}
        audio.update(lanes=list(package.LANES), sectionBoundaryHash=self.payload["sectionBoundaryHash"], audioRouting={str(e["slot"]): e["audioLane"] for e in self.payload["endpoints"] if e["role"] == "primary"}, assets={})
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for asset in self.payload["requiredAudioAssets"]:
                path = root / "Software/Singer-Client" / asset
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"")
                audio["assets"][asset] = {"sha256": package.digest(path), "durationMs": 1000}
            with patch.object(package, "decoded_duration", side_effect=ValueError("No audio")):
                result = package.build(self.states, self.sources, audio, root)
            self.assertFalse(result["runtimeReady"])
            self.assertFalse(result["audioAssetHashes"])
            self.assertTrue(any("decode" in problem for problem in result["readinessBlockers"]))


if __name__ == "__main__":
    unittest.main()
