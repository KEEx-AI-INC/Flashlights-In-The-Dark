import hashlib
import json
import unittest

from fractions import Fraction
from build_v36_primer_trigger_plan import ALIGNMENT, ACTIVITY, TIMELINE, BANK, OUTPUT, ROOT, build, load_clock


class PrimerTriggerPlanTests(unittest.TestCase):
    def test_terminal_peaks_match_written_note_target(self):
        alignment = json.loads(ALIGNMENT.read_text())["samples"]
        self.assertEqual(len(alignment), 47)
        for name, row in alignment.items():
            self.assertLessEqual(abs(row["dryPeakMs"] - row["normalPeakMs"]), 2, name)
            self.assertEqual(row["dryPeakMs"] + row["dryOffsetMs"], row["normalPeakMs"] + row["normalOffsetMs"], name)
        for attack in build()["attacks"]:
            name = attack["drySample"].split("/")[-1]
            self.assertEqual(attack["dryOffsetMs"], alignment[name]["dryOffsetMs"])

    def test_peak_targets_follow_score_tempo_map_without_empirical_advance(self):
        activity = json.loads(ACTIVITY.read_text())
        timeline = json.loads(TIMELINE.read_text())
        clock, _ = load_clock(activity, Fraction(str(timeline["scoreOriginSeconds"])))
        self.assertEqual([(float(q), float(b)) for q,b in clock.tempos], [(0,102),(116,72)])
        notes = {n["id"]: n for g in activity["groups"] for n in g["noteEvents"]}
        sections = {s["id"]: s["startSeconds"] for s in timeline["sections"]}
        plan = build()
        self.assertEqual(plan["advanceQuarterNotes"], 0)
        self.assertEqual(plan["advanceMilliseconds"], 0)
        calibration = json.loads(ALIGNMENT.read_text())["samples"]
        for attack in plan["attacks"]:
            expected = float(clock.seconds(notes[attack["sourceNoteId"]]["start"]))
            target = sections[attack["sectionId"]] + attack["atMs"]/1000
            row = calibration[attack["drySample"].split("/")[-1]]
            for bank in ("normal", "dry"):
                audible = target + (attack[bank+"OffsetMs"] + row[bank+"PeakMs"])/1000
                self.assertAlmostEqual(audible, expected, places=5)
        for beat in timeline["beats"]:
            if "quarter" in beat:
                self.assertAlmostEqual(beat["seconds"], float(clock.origin+clock.elapsed(Fraction(str(beat["quarter"])))),places=5)

    def test_every_score_attack_has_a_bundled_normal_and_dry_tone(self):
        plan = build()
        self.assertFalse(plan["runtimeReady"])
        self.assertEqual(plan["attackCount"], 1035)
        self.assertEqual(plan["missingSamples"], [])
        self.assertEqual(sum(a["midi"] == 37 for a in plan["attacks"]), 2)
        self.assertEqual({a["lane"] for a in plan["attacks"]},
                         {"soprano_l1", "soprano_l2", "alto_l1", "alto_l2", "tenor_l", "bass_l"})
        bank = json.loads(BANK.read_text())
        self.assertEqual(bank["lowestMidiNote"], 37)
        self.assertEqual(len(bank["assets"]), 94)
        for key, expected in bank["assets"].items():
            actual = hashlib.sha256((ROOT / "Software/Singer-Client" / key).read_bytes()).hexdigest()
            self.assertEqual(actual, expected, key)
        self.assertEqual(json.loads(OUTPUT.read_text()), plan)


if __name__ == "__main__":
    unittest.main()
