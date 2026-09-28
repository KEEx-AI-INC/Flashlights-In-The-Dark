#!/usr/bin/env python3
"""Analyze complete, anonymous physical-capture trials; never substitute OSC ACKs."""

from __future__ import annotations

import argparse
import json
import math
from pathlib import Path
from typing import Any

PRESETS = {"section": (200.0, 40.0), "premiere": (100.0, 30.0)}
ENGINEERING_MINIMUM_TRIALS = 100
MODALITIES = ("light", "sound")
PHYSICAL_SOURCES = {"light": "video_or_photodiode", "sound": "microphone"}


class MeasurementError(ValueError):
    """The declared dataset cannot be analyzed without discarding bad records."""


def _object(value: Any, label: str) -> dict:
    if not isinstance(value, dict):
        raise MeasurementError(f"{label} must be an object")
    return value


def _text(value: Any, label: str) -> str:
    if not isinstance(value, str) or not value.strip() or value != value.strip():
        raise MeasurementError(f"{label} must be a nonempty, unpadded string")
    return value


def _integer(value: Any, label: str, minimum: int = 0) -> int:
    if type(value) is not int or value < minimum:
        raise MeasurementError(f"{label} must be an integer >= {minimum}")
    return value


def _timestamp(value: Any, label: str) -> float:
    if type(value) not in (int, float):
        raise MeasurementError(f"{label} must be a numeric timestamp in milliseconds")
    try:
        numeric = float(value)
    except (ValueError, OverflowError) as error:
        raise MeasurementError(f"{label} is outside the finite numeric range") from error
    if not math.isfinite(numeric) or numeric < 0:
        raise MeasurementError(f"{label} must be finite and nonnegative")
    return numeric


def _unique_list(value: Any, label: str, validator) -> list:
    if not isinstance(value, list) or not value:
        raise MeasurementError(f"{label} must be a nonempty list")
    checked = [validator(item, f"{label}[{index}]") for index, item in enumerate(value)]
    if len(set(checked)) != len(checked):
        raise MeasurementError(f"{label} contains duplicates")
    return checked


def nearest_rank_p95(values: list[float]) -> float:
    """95th percentile, rank ceil(95*N/100), calculated without float rank error."""
    if not values:
        raise MeasurementError("A percentile requires observations")
    ordered = sorted(_timestamp(value, "percentile observation") for value in values)
    return ordered[(95 * len(ordered) + 99) // 100 - 1]


def analyze(document: dict, preset: str = "section", min_trials: int = 100) -> dict:
    doc = _object(document, "root")
    if preset not in PRESETS:
        raise MeasurementError("preset must be section or premiere")
    _integer(min_trials, "minTrials", 1)
    if doc.get("schemaVersion") != 1 or type(doc.get("schemaVersion")) is not int:
        raise MeasurementError("schemaVersion must be integer 1")
    if doc.get("evidenceType") != "physical_capture":
        raise MeasurementError("Physical capture is required; network ACKs and simulations are not onset evidence")
    if doc.get("triggerSource") != "physical_button_marker":
        raise MeasurementError("triggerSource must be physical_button_marker on the capture clock")
    if doc.get("timestampUnit") != "ms":
        raise MeasurementError("timestampUnit must be ms")
    timebase = _text(doc.get("timebaseId"), "timebaseId")
    _text(doc.get("captureMethod"), "captureMethod")
    _text(doc.get("captureReference"), "captureReference")
    synthetic = doc.get("syntheticFixture", False)
    if type(synthetic) is not bool:
        raise MeasurementError("syntheticFixture must be boolean when supplied")
    slots = _unique_list(doc.get("expectedSlots"), "expectedSlots", lambda v, label: _integer(v, label, 1))
    trial_ids = _unique_list(doc.get("expectedTrialIds"), "expectedTrialIds", _text)
    trials = doc.get("trials")
    if not isinstance(trials, list):
        raise MeasurementError("trials must be a list")
    expected_pairs = {(slot, modality) for slot in slots for modality in MODALITIES}
    seen_trials: set[str] = set()
    seen_triggers: set[float] = set()
    rows = []
    all_latencies = {modality: [] for modality in MODALITIES}
    spreads = {modality: [] for modality in MODALITIES}
    duplicate_total = post_stop_total = 0
    for index, raw_trial in enumerate(trials):
        trial = _object(raw_trial, f"trials[{index}]")
        trial_id = _text(trial.get("trialId"), f"trials[{index}].trialId")
        if trial_id not in trial_ids or trial_id in seen_trials:
            raise MeasurementError(f"Unexpected or duplicate trialId: {trial_id}")
        seen_trials.add(trial_id)
        if trial.get("timebaseId") != timebase:
            raise MeasurementError(f"Trial {trial_id} has a mixed or missing timebaseId")
        trigger = _timestamp(trial.get("triggerAtMs"), f"{trial_id}.triggerAtMs")
        if trigger in seen_triggers:
            raise MeasurementError(f"Trial {trial_id} repeats a physical trigger timestamp; check duplicate capture records")
        seen_triggers.add(trigger)
        duplicate_total += _integer(trial.get("duplicateOutputCount"), f"{trial_id}.duplicateOutputCount")
        post_stop_total += _integer(trial.get("postStopOutputCount"), f"{trial_id}.postStopOutputCount")
        observations = trial.get("observations")
        if not isinstance(observations, list):
            raise MeasurementError(f"{trial_id}.observations must be a list")
        seen_pairs: set[tuple[int, str]] = set()
        trial_latencies = {modality: [] for modality in MODALITIES}
        onsets = {modality: [] for modality in MODALITIES}
        for observation_index, raw in enumerate(observations):
            label = f"{trial_id}.observations[{observation_index}]"
            observation = _object(raw, label)
            slot = _integer(observation.get("slot"), f"{label}.slot", 1)
            modality = observation.get("modality")
            if modality not in MODALITIES:
                raise MeasurementError(f"{label}.modality must be light or sound")
            pair = (slot, modality)
            if pair not in expected_pairs or pair in seen_pairs:
                raise MeasurementError(f"Unexpected or duplicate slot/modality observation: {trial_id}/{slot}/{modality}")
            seen_pairs.add(pair)
            if observation.get("timebaseId") != timebase:
                raise MeasurementError(f"{label} has a mixed or missing timebaseId")
            if observation.get("source") != PHYSICAL_SOURCES[modality]:
                raise MeasurementError(f"{label}.source must be {PHYSICAL_SOURCES[modality]}, not a network/software timestamp")
            onset = _timestamp(observation.get("onsetAtMs"), f"{label}.onsetAtMs")
            if onset < trigger:
                raise MeasurementError(f"{label} precedes its physical button trigger; check capture alignment")
            latency = onset - trigger
            trial_latencies[modality].append(latency)
            all_latencies[modality].append(latency)
            onsets[modality].append(onset)
        if seen_pairs != expected_pairs:
            missing = sorted(expected_pairs - seen_pairs)
            raise MeasurementError(f"Trial {trial_id} is incomplete: missing slot/modality observations {missing}")
        row = {"trialId": trial_id}
        for modality in MODALITIES:
            spread = max(onsets[modality]) - min(onsets[modality])
            spreads[modality].append(spread)
            row[modality] = {"phoneSpreadMs": spread, "p95LatencyMs": nearest_rank_p95(trial_latencies[modality]),
                             "maxLatencyMs": max(trial_latencies[modality])}
        rows.append(row)
    if seen_trials != set(trial_ids):
        raise MeasurementError(f"Dataset is incomplete: missing trials {sorted(set(trial_ids) - seen_trials)}")
    latency_limit, spread_limit = PRESETS[preset]
    metrics = {}
    for modality in MODALITIES:
        latencies = all_latencies[modality]
        metrics[modality] = {"observationCount": len(latencies),
            "p95ButtonToOnsetMs": nearest_rank_p95(latencies), "maxButtonToOnsetMs": max(latencies),
            "p95PhoneSpreadMs": nearest_rank_p95(spreads[modality]), "maxPhoneSpreadMs": max(spreads[modality]),
            "onsetsAboveLatencyThreshold": sum(value > latency_limit for value in latencies),
            "trialsAboveSpreadThreshold": sum(value > spread_limit for value in spreads[modality])}
    timing_pass = all(result["p95ButtonToOnsetMs"] <= latency_limit and result["p95PhoneSpreadMs"] <= spread_limit
                      for result in metrics.values())
    outputs_pass = duplicate_total == 0 and post_stop_total == 0
    enough_trials = len(rows) >= max(min_trials, ENGINEERING_MINIMUM_TRIALS)
    enough_phones = len(slots) >= 2
    candidate_pass = timing_pass and outputs_pass and enough_trials and enough_phones
    outcome = ("SYNTHETIC_FIXTURE_ONLY" if synthetic else "FAIL" if not timing_pass or not outputs_pass
               else "INSUFFICIENT_SAMPLE" if not enough_trials or not enough_phones else "PASS_FOR_CAPTURED_COHORT")
    return {"validDataset": True, "outcome": outcome, "acceptancePassed": candidate_pass and not synthetic,
        "syntheticFixture": synthetic, "preset": preset, "scope": "Only the declared captured phone cohort; not concert certification",
        "capture": {"reference": doc["captureReference"], "method": doc["captureMethod"],
                    "timebaseId": timebase, "timestampUnit": "ms", "expectedSlots": slots},
        "thresholdsMs": {"p95ButtonToOnset": latency_limit, "p95PhoneSpread": spread_limit},
        "percentileMethod": "Nearest rank: sorted value at ceil(0.95*N); every declared observation is included",
        "sampling": {"completeTrials": len(rows), "expectedSlotCount": len(slots), "requestedMinimumTrials": min_trials,
            "standardMinimumTrials": ENGINEERING_MINIMUM_TRIALS, "sampleSufficient": enough_trials,
            "multiplePhonesObserved": enough_phones,
            "note": "100 complete trials is an engineering sampling convention, not a statistical confidence claim or composer approval"},
        "timingThresholdsPassed": timing_pass, "zeroDuplicateAndPostStopOutputs": outputs_pass,
        "duplicateOutputCount": duplicate_total, "postStopOutputCount": post_stop_total,
        "metrics": metrics, "perTrial": rows,
        "cautions": ["Capture provenance is declared by the input; this tool cannot authenticate recordings or alignment",
            "Maximum latency/spread and outlier counts are diagnostics; the agreed timing gates compare p95",
            "Missing, censored, unmatched, or inconsistent records invalidate the dataset instead of being dropped",
            "Software receipt/ACK times and simulations cannot establish physical onset timing"]}


def load_json(text: str) -> dict:
    def unique_object(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise MeasurementError(f"Duplicate JSON object key: {key}")
            result[key] = value
        return result

    def nonfinite(token):
        raise MeasurementError(f"Nonfinite JSON number: {token}")

    try:
        return json.loads(text, object_pairs_hook=unique_object, parse_constant=nonfinite)
    except json.JSONDecodeError as error:
        raise MeasurementError(f"Invalid JSON: {error.msg}") from error
    except ValueError as error:
        raise MeasurementError(str(error)) from error


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture_json", type=Path)
    parser.add_argument("--preset", choices=PRESETS, default="section")
    parser.add_argument("--min-trials", type=int, default=ENGINEERING_MINIMUM_TRIALS,
                        help="Exploration sample target; lowering it never waives the standard 100-trial acceptance minimum")
    args = parser.parse_args()
    try:
        report = analyze(load_json(args.capture_json.read_text(encoding="utf-8")), args.preset, args.min_trials)
    except (MeasurementError, OSError, UnicodeError) as error:
        print(json.dumps({"validDataset": False, "outcome": "INVALID_DATA", "error": str(error)}, indent=2))
        return 2
    print(json.dumps(report, indent=2, allow_nan=False))
    return 0 if report["acceptancePassed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
