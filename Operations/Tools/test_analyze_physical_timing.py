"""Synthetic software fixtures ONLY: none of these numbers are physical evidence."""

import copy
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from analyze_physical_timing import MeasurementError, analyze, load_json, nearest_rank_p95


def synthetic_fixture(count=100, slots=(1, 2)):
    """Every fixture is explicitly marked so a report can never claim acceptance."""
    ids = [f"synthetic-{index:03d}" for index in range(count)]
    return {
        "schemaVersion": 1,
        "evidenceType": "physical_capture",
        "triggerSource": "physical_button_marker",
        "timestampUnit": "ms",
        "timebaseId": "synthetic-clock-not-a-recording",
        "captureMethod": "SYNTHETIC UNIT TEST ONLY",
        "captureReference": "SYNTHETIC UNIT TEST ONLY - NO PHYSICAL RECORDING",
        "syntheticFixture": True,
        "expectedSlots": list(slots),
        "expectedTrialIds": ids,
        "trials": [{
            "trialId": trial_id,
            "timebaseId": "synthetic-clock-not-a-recording",
            "triggerAtMs": index * 1000,
            "duplicateOutputCount": 0,
            "postStopOutputCount": 0,
            "observations": [{
                "slot": slot,
                "modality": modality,
                "timebaseId": "synthetic-clock-not-a-recording",
                "source": "video_or_photodiode" if modality == "light" else "microphone",
                "onsetAtMs": index * 1000 + (80 if modality == "light" else 120) + phone_index * 20,
            } for phone_index, slot in enumerate(slots) for modality in ("light", "sound")],
        } for index, trial_id in enumerate(ids)],
    }


class PhysicalTimingTests(unittest.TestCase):
    def assert_invalid(self, document):
        with self.assertRaises(MeasurementError):
            analyze(document)

    def test_nearest_rank_not_interpolation(self):
        self.assertEqual(nearest_rank_p95(list(range(1, 21))), 19)
        self.assertEqual(nearest_rank_p95(list(range(1, 101))), 95)
        self.assertEqual(nearest_rank_p95([7]), 7)
        for values in ([], [float("nan")], [float("inf")], [True], [-1]):
            with self.subTest(values=values), self.assertRaises(MeasurementError):
                nearest_rank_p95(values)

    def test_balanced_complete_cohort_and_modalities(self):
        result = analyze(synthetic_fixture())
        self.assertTrue(result["timingThresholdsPassed"])
        self.assertTrue(result["sampling"]["sampleSufficient"])
        self.assertEqual(result["metrics"]["light"]["observationCount"], 200)
        self.assertEqual(result["metrics"]["light"]["p95ButtonToOnsetMs"], 100)
        self.assertEqual(result["metrics"]["sound"]["p95ButtonToOnsetMs"], 140)
        self.assertEqual(result["metrics"]["light"]["p95PhoneSpreadMs"], 20)
        self.assertEqual(result["capture"]["expectedSlots"], [1, 2])
        self.assertIn("SYNTHETIC", result["capture"]["reference"])
        self.assertEqual(len(result["perTrial"]), 100)
        self.assertEqual(result["outcome"], "SYNTHETIC_FIXTURE_ONLY")
        self.assertFalse(result["acceptancePassed"])

    def test_spread_is_within_each_trial_not_between_trials_or_modalities(self):
        doc = synthetic_fixture()
        for index, trial in enumerate(doc["trials"]):
            for observation in trial["observations"]:
                observation["onsetAtMs"] += index % 2 * 30
        result = analyze(doc)
        for modality in ("light", "sound"):
            self.assertEqual(result["metrics"][modality]["maxPhoneSpreadMs"], 20)
        self.assertEqual(result["perTrial"][1]["sound"]["p95LatencyMs"], 170)

    def test_p95_not_max_is_timing_gate(self):
        doc = synthetic_fixture()
        # Five extreme trial spreads remain visible; rank 95 still selects the normal spread.
        for trial in doc["trials"][-5:]:
            trial["observations"][2]["onsetAtMs"] += 500
        result = analyze(doc)
        self.assertTrue(result["timingThresholdsPassed"])
        self.assertEqual(result["metrics"]["light"]["p95PhoneSpreadMs"], 20)
        self.assertEqual(result["metrics"]["light"]["maxPhoneSpreadMs"], 520)
        self.assertEqual(result["metrics"]["light"]["trialsAboveSpreadThreshold"], 5)
        self.assertEqual(result["metrics"]["light"]["onsetsAboveLatencyThreshold"], 5)
        doc["trials"][-6]["observations"][2]["onsetAtMs"] += 500
        self.assertFalse(analyze(doc)["timingThresholdsPassed"])

    def test_preset_boundaries_are_inclusive_and_separate(self):
        for preset, latency, spread in (("section", 200, 40), ("premiere", 100, 30)):
            doc = synthetic_fixture()
            for trial in doc["trials"]:
                for observation in trial["observations"]:
                    observation["onsetAtMs"] = trial["triggerAtMs"] + latency - (spread if observation["slot"] == 1 else 0)
            self.assertTrue(analyze(doc, preset)["timingThresholdsPassed"])
            doc["trials"] = copy.deepcopy(doc["trials"])
            for trial in doc["trials"]:
                trial["observations"][3]["onsetAtMs"] += 0.25
            self.assertFalse(analyze(doc, preset)["timingThresholdsPassed"])
        self.assertTrue(analyze(synthetic_fixture(), "section")["timingThresholdsPassed"])
        self.assertFalse(analyze(synthetic_fixture(), "premiere")["timingThresholdsPassed"])

    def test_duplicate_and_post_stop_outputs_are_strict_zero_gates(self):
        for field in ("duplicateOutputCount", "postStopOutputCount"):
            doc = synthetic_fixture()
            doc["trials"][0][field] = 1
            result = analyze(doc)
            self.assertFalse(result["zeroDuplicateAndPostStopOutputs"])
            self.assertEqual(result[field], 1)

    def test_lower_exploration_target_does_not_waive_100_trial_minimum(self):
        result = analyze(synthetic_fixture(99), min_trials=2)
        self.assertFalse(result["sampling"]["sampleSufficient"])
        self.assertEqual(result["sampling"]["standardMinimumTrials"], 100)
        self.assertFalse(result["acceptancePassed"])
        self.assertFalse(analyze(synthetic_fixture(), min_trials=101)["sampling"]["sampleSufficient"])

    def test_one_phone_has_metrics_but_no_ensemble_acceptance(self):
        result = analyze(synthetic_fixture(slots=(1,)))
        self.assertEqual(result["metrics"]["light"]["p95PhoneSpreadMs"], 0)
        self.assertFalse(result["sampling"]["multiplePhonesObserved"])
        self.assertFalse(result["acceptancePassed"])

    def test_missing_duplicate_and_unexpected_trials_rejected(self):
        for operation in ("missing", "duplicate", "unexpected", "same_trigger"):
            with self.subTest(operation=operation):
                doc = synthetic_fixture(2)
                if operation == "missing":
                    doc["trials"].pop()
                elif operation == "duplicate":
                    doc["trials"].append(copy.deepcopy(doc["trials"][0]))
                elif operation == "unexpected":
                    doc["trials"][1]["trialId"] = "undeclared"
                else:
                    doc["trials"][1]["triggerAtMs"] = doc["trials"][0]["triggerAtMs"]
                self.assert_invalid(doc)

    def test_missing_duplicate_unexpected_observations_rejected(self):
        for operation in ("missing", "duplicate", "unexpected_slot", "unexpected_modality"):
            with self.subTest(operation=operation):
                doc = synthetic_fixture(1)
                observations = doc["trials"][0]["observations"]
                if operation == "missing":
                    observations.pop()
                elif operation == "duplicate":
                    observations.append(copy.deepcopy(observations[0]))
                elif operation == "unexpected_slot":
                    observations[0]["slot"] = 3
                else:
                    observations[0]["modality"] = "ack"
                self.assert_invalid(doc)

    def test_duplicate_and_empty_expectations_rejected(self):
        for field, values in (("expectedSlots", [1, 1]), ("expectedTrialIds", ["same", "same"]),
                              ("expectedSlots", []), ("expectedTrialIds", [])):
            doc = synthetic_fixture(1)
            doc[field] = values
            self.assert_invalid(doc)

    def test_nonfinite_negative_wrong_type_and_pretrigger_times_rejected(self):
        for invalid in (float("nan"), float("inf"), -1, True, "120", None, 10 ** 400):
            for field in ("triggerAtMs", "onsetAtMs"):
                with self.subTest(value=str(invalid), field=field):
                    doc = synthetic_fixture(1)
                    target = doc["trials"][0] if field == "triggerAtMs" else doc["trials"][0]["observations"][0]
                    target[field] = invalid
                    self.assert_invalid(doc)
        doc = synthetic_fixture(1)
        doc["trials"][0]["triggerAtMs"] = 81
        self.assert_invalid(doc)

    def test_timebase_mismatch_or_omission_rejected(self):
        for level in ("trial", "observation"):
            for invalid in ("another-clock", None):
                doc = synthetic_fixture(1)
                target = doc["trials"][0] if level == "trial" else doc["trials"][0]["observations"][0]
                target["timebaseId"] = invalid
                self.assert_invalid(doc)

    def test_physical_provenance_is_mandatory(self):
        for field in ("evidenceType", "triggerSource", "captureMethod", "captureReference", "timestampUnit"):
            doc = synthetic_fixture(1)
            del doc[field]
            self.assert_invalid(doc)
        for evidence in ("osc_ack", "simulator", "software_dispatch"):
            doc = synthetic_fixture(1)
            doc["evidenceType"] = evidence
            self.assert_invalid(doc)
        for source in ("osc_ack", "software_callback", "microphone"):
            doc = synthetic_fixture(1)
            doc["trials"][0]["observations"][0]["source"] = source
            self.assert_invalid(doc)

    def test_counters_cannot_be_omitted_or_noninteger(self):
        for field in ("duplicateOutputCount", "postStopOutputCount"):
            for value in (None, -1, True, 0.0, "0"):
                doc = synthetic_fixture(1)
                doc["trials"][0][field] = value
                self.assert_invalid(doc)

    def test_malformed_shape_and_options_rejected(self):
        for value in (None, [], "data"):
            self.assert_invalid(value)
        for field, value in (("schemaVersion", True), ("syntheticFixture", "false"),
                             ("expectedSlots", [True]), ("expectedTrialIds", [1]),
                             ("trials", {})):
            doc = synthetic_fixture(1)
            doc[field] = value
            self.assert_invalid(doc)
        for target in (0, -1, True, 1.5):
            with self.assertRaises(MeasurementError):
                analyze(synthetic_fixture(1), min_trials=target)
        with self.assertRaises(MeasurementError):
            analyze(synthetic_fixture(1), preset="unapproved")

    def test_strict_json_rejects_duplicate_keys_nonfinite_tokens_and_bad_json(self):
        for raw in ('{"a":1,"a":2}', '{"nested":{"a":1,"a":2}}',
                    '{"a":NaN}', '{"a":Infinity}', '{"a":-Infinity}', '{invalid}'):
            with self.subTest(raw=raw), self.assertRaises(MeasurementError):
                load_json(raw)
        doc = synthetic_fixture(1)
        raw = json.dumps(doc).replace('"onsetAtMs": 80', '"onsetAtMs": 1e999')
        self.assert_invalid(load_json(raw))

    def test_order_does_not_change_metrics_and_no_observations_are_dropped(self):
        doc = synthetic_fixture()
        expected = analyze(doc)["metrics"]
        doc["trials"].reverse()
        for trial in doc["trials"]:
            trial["observations"].reverse()
        self.assertEqual(analyze(doc)["metrics"], expected)
        doc["trials"][-1]["observations"][-1]["onsetAtMs"] = None
        self.assert_invalid(doc)

    def test_cli_synthetic_reports_never_exit_success_and_invalid_inputs_exit_two(self):
        script = Path(__file__).with_name("analyze_physical_timing.py")
        with tempfile.TemporaryDirectory(prefix="synthetic-timing-test-") as temporary:
            path = Path(temporary) / "synthetic-fixture-not-evidence.json"
            path.write_text(json.dumps(synthetic_fixture()), encoding="utf-8")
            run = subprocess.run([sys.executable, str(script), str(path)], capture_output=True, text=True, check=False)
            self.assertEqual(run.returncode, 1, run.stderr)
            self.assertEqual(json.loads(run.stdout)["outcome"], "SYNTHETIC_FIXTURE_ONLY")
            path.write_text('{"duplicate":1,"duplicate":2}', encoding="utf-8")
            run = subprocess.run([sys.executable, str(script), str(path)], capture_output=True, text=True, check=False)
            self.assertEqual(run.returncode, 2, run.stderr)
            self.assertFalse(json.loads(run.stdout)["validDataset"])


if __name__ == "__main__":
    unittest.main()
