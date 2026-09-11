#!/usr/bin/env python3
"""Generate one deterministic V36 review state grid and exactly six MIDI tracks.

No runtime assets or existing creative sessions are changed. Every downstream
preview must consume the serialized phone grid, not reevaluate the effects.
"""
from __future__ import annotations

import argparse
import bisect
import hashlib
import json
import math
import struct
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_SOURCE = ROOT / "Show-Control/Choreography/FlashlightsInTheDark_v36_ExpandedLightShow_2026-09-09.json"
DEFAULT_ACTIVITY = ROOT / "Engraving/Score-Study/FlashlightsInTheDark_v36_LightChorusNoteActivity.json"
DEFAULT_SHADOW = ROOT / "Engraving/Score-Study/FlashlightsInTheDark_v36_ShadowChorusNoteActivity.json"
DEFAULT_TOPOLOGY = ROOT / "Show-Control/Topology/FlashlightsInTheDark_v36_36PhoneTopology.json"
STATE_SCHEMA = "v36-expanded-light-show-states-1"
PPQ = 9600
F = Fraction


def sha256(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def read_json(path: Path) -> dict:
    with path.open(encoding="utf-8") as stream:
        return json.load(stream)


def clamp(value: float) -> float:
    return min(1.0, max(0.0, value))


def smooth(value: float) -> float:
    value = clamp(value)
    return value * value * (3.0 - 2.0 * value)


def unit(seed: int, key: str) -> float:
    return int.from_bytes(hashlib.sha256(f"{seed}:{key}".encode()).digest()[:8], "big") / (2**64 - 1)


def overlap(a: F, b: F, x: F, y: F) -> bool:
    return a < y and b > x


@dataclass(frozen=True)
class Clock:
    measures: tuple[dict, ...]
    tempos: tuple[tuple[F, F], ...]
    origin: F
    span: F

    def quarter(self, coordinate: dict) -> F:
        number = int(coordinate["measure"])
        if number == len(self.measures) + 1:
            return self.span
        measure = self.measures[number - 1]
        if int(measure["measure"]) != number:
            raise ValueError("Non-contiguous V36 measure grid")
        local = F(str(coordinate["quarterInMeasure"])) if "quarterInMeasure" in coordinate else (F(str(coordinate.get("beat", 1))) - 1) * F(4, int(measure["beatType"]))
        if not 0 <= local <= F(measure["durationQuarter"]):
            raise ValueError(f"Coordinate lies outside measure: {coordinate}")
        return F(measure["startQuarter"]) + local

    def elapsed(self, quarter: F) -> F:
        if not 0 <= quarter <= self.span:
            raise ValueError("Score quarter outside V36")
        seconds = F(0)
        for i, (start, bpm) in enumerate(self.tempos):
            stop = self.tempos[i + 1][0] if i + 1 < len(self.tempos) else self.span
            if quarter <= start:
                break
            seconds += (min(quarter, stop) - start) * 60 / bpm
        return seconds

    def seconds(self, coordinate: dict) -> F:
        return self.origin + self.elapsed(self.quarter(coordinate))

    def score_quarter(self, seconds: F) -> F:
        elapsed = seconds - self.origin
        if elapsed <= 0:
            return elapsed * self.tempos[0][1] / 60
        for i, (start, bpm) in enumerate(self.tempos):
            stop = self.tempos[i + 1][0] if i + 1 < len(self.tempos) else self.span
            duration = (stop - start) * 60 / bpm
            if elapsed <= duration:
                return start + elapsed * bpm / 60
            elapsed -= duration
        return self.span + elapsed * self.tempos[-1][1] / 60

    def midi_tick(self, seconds: F) -> int:
        # The original initial tempo extends through preroll. No invented tempo
        # bridge changes its length merely to force score M1 onto a MIDI barline.
        midi_quarter = self.origin * self.tempos[0][1] / 60 + self.score_quarter(seconds)
        return round(midi_quarter * PPQ)


def load_clock(activity: dict, origin: F) -> tuple[Clock, Path]:
    source = Path(activity["source"]["path"])
    source = source if source.is_absolute() else ROOT / source
    if sha256(source) != activity["source"]["sha256"]:
        raise ValueError("Canonical score hash differs from the note-activity source")
    measures = tuple(activity["scoreGrid"]["measures"])
    if len(measures) != 141:
        raise ValueError("Expected the 141-measure V36 grid")
    span = F(activity["source"]["scoreSpanQuarter"])
    part = ET.parse(source).getroot().find("part")
    if part is None:
        raise ValueError("Canonical score contains no parts")
    divisions, events = F(1), []
    for measure, grid in zip(part.findall("measure"), measures, strict=True):
        cursor = F(0)
        for element in measure:
            if element.tag == "attributes" and element.find("divisions") is not None:
                divisions = F(element.findtext("divisions"))
            elif element.tag == "backup":
                cursor -= F(element.findtext("duration")) / divisions
            elif element.tag == "forward":
                cursor += F(element.findtext("duration")) / divisions
            elif element.tag == "note" and element.find("chord") is None:
                cursor += F(element.findtext("duration", "0")) / divisions
            elif element.tag == "direction":
                for sound in element.findall("sound"):
                    if "tempo" in sound.attrib:
                        quarter = F(grid["startQuarter"]) + cursor + F(element.findtext("offset", "0")) / divisions
                        events.append((quarter, F(sound.attrib["tempo"])))
    events = sorted(set(events))
    if not events or events[0][0] != 0 or any(bpm <= 0 for _, bpm in events):
        raise ValueError("Incomplete score tempo map")
    if len({q for q, _ in events}) != len(events):
        raise ValueError("Conflicting score tempo events")
    return Clock(measures, tuple(events), origin, span), source


class NoteGates:
    def __init__(self, payload: dict, clock: Clock):
        self.intervals = {
            group["key"]: tuple((clock.origin + clock.elapsed(F(item["start"]["cumulativeQuarter"])), clock.origin + clock.elapsed(F(item["end"]["cumulativeQuarter"]))) for item in group["activityIntervals"] if item["state"] == "on")
            for group in payload["groups"]
        }
        self.starts = {key: tuple(x for x, _ in intervals) for key, intervals in self.intervals.items()}

    def contains(self, lane: str, start: F, end: F) -> bool:
        index = bisect.bisect_right(self.starts[lane], start) - 1
        return index >= 0 and self.intervals[lane][index][0] <= start and end <= self.intervals[lane][index][1]


class StringsFeatures:
    def __init__(self, path: Path | None):
        self.path = path
        self.payload = read_json(path) if path else {}
        if path and not (self.payload.get("verified") is True or self.payload.get("alignment", {}).get("verified") is True):
            raise ValueError("Liquid Strings feature alignment must explicitly be verified")
        self.features = self.payload.get("features", [])
        self.times = [float(item["timeSec"]) for item in self.features]
        if any(b <= a for a, b in zip(self.times, self.times[1:])):
            raise ValueError("Liquid Strings feature times must increase strictly")
        for item in self.features:
            if not all(math.isfinite(float(v)) for k, v in item.items() if isinstance(v, (int, float))):
                raise ValueError("Non-finite Liquid Strings feature")
        if path and not self.features:
            raise ValueError("Verified Liquid Strings file contains no features")

    def sample(self, seconds: float) -> tuple[float, float, float, float]:
        if not self.times or seconds < self.times[0] or seconds > self.times[-1]:
            return 0.0, 0.0, 0.0, 0.0
        index = min(len(self.times) - 1, bisect.bisect_right(self.times, seconds) - 1)
        row = self.features[index]
        energy = clamp(float(row.get("energyNorm", 0)))
        accumulation = clamp(float(row.get("accumulationNorm", 0)))
        onset = clamp(float(row.get("onsetNorm", float(row.get("onsetsPerSecond", 0)) / 8)))
        rise = clamp(float(row.get("riseNorm", 0)))
        return energy, accumulation, onset, rise


class Show:
    def __init__(self, source: dict, activity: dict, shadow: dict, topology: dict, clock: Clock, strings: StringsFeatures):
        if source.get("schemaVersion") != "v36-expanded-light-choreography-1" or source.get("runtimeEligible") is not False:
            raise ValueError("Expected non-runtime V36 choreography authoring source")
        if source.get("sampleRateHz") != 10:
            raise ValueError("This review contract requires 10 Hz sample-and-hold")
        self.source, self.clock, self.strings, self.fps = source, clock, strings, 10
        self.seed = int(source["seed"])
        self.light = NoteGates(activity, clock)
        self.shadow = NoteGates(shadow, clock)
        self.lanes = tuple(source["inspectionLaneOrder"])
        if set(self.lanes) != set(self.light.intervals) or len(self.lanes) != 6:
            raise ValueError("Expected exactly the canonical six Light inspection lanes")
        self.blackouts = tuple((x["id"], clock.seconds(x["start"]), clock.seconds(x["end"])) for x in source["blackouts"])
        opening = source["opening"]
        self.open_end = clock.seconds(opening["anchor"])
        self.open_start = self.open_end - F(opening["durationSeconds"])
        if self.open_start < 0:
            raise ValueError("Playback preroll is too short for the approved six-second opening")
        self.sweep_duration = float(opening["sweepSeconds"])
        self.ember_duration = float(opening["emberDecaySeconds"])
        electronic = source["electronicException"]
        self.interlude_start = clock.seconds(electronic["start"])
        self.interlude_end = clock.seconds(electronic["end"])
        self.phase_start = clock.seconds({"measure": 104, "quarterInMeasure": "0"})
        self.phase_attack = clock.seconds({"measure": 104, "quarterInMeasure": "1"})
        self.score_end = clock.origin + clock.elapsed(clock.span)
        self.sections = [dict(item, startSeconds=float(clock.seconds({"measure": item["startMeasure"]})), endSeconds=float(clock.seconds({"measure": item["endMeasure"]}))) for item in source["sections"]]
        self.strings_windows = [dict(item, startSeconds=float(clock.seconds(item["start"])), endSeconds=float(clock.seconds(item["end"]))) for item in source.get("stringsWindows", [])]
        self.accents = [float(clock.seconds(x)) for x in source["sharedInterludeAccents"]]
        self.accent_duration = float(source["sharedAccentDurationSeconds"])
        self.seats = {x["position_id"]: x for x in topology["seatGeometry"]}
        routes = {x["homePositionId"]: x for x in topology["routes"]}
        endpoints = topology["endpoints"]
        if len(endpoints) != 36 or len(routes) != 30 or sum(x["role"] == "reserve" for x in endpoints) != 6:
            raise ValueError("Expected 30 primary phones and six dark reserves")
        if len({x["homePositionId"] for x in endpoints}) != 36:
            raise ValueError("Duplicate phone position")
        self.phones = []
        for endpoint in endpoints:
            position = endpoint["homePositionId"]
            seat = self.seats[position]
            lane = source["shadowInspectionMapping"].get(seat["lane_key"], seat["lane_key"])
            route = routes.get(position)
            if endpoint["role"] == "primary" and route is None:
                raise ValueError("Primary phone lacks a musical route")
            self.phones.append(dict(endpointId=endpoint["endpointId"], routeId=route["routeId"] if route else None, homePositionId=position, role=endpoint["role"], side=endpoint["side"], reviewLaneKey=lane, route=route, seat=seat, phase=unit(self.seed, position) * math.tau))
        primary_seats = [x["seat"] for x in self.phones if x["role"] == "primary"]
        self.x_min = min(x["normalized_x"] for x in primary_seats)
        self.x_span = max(x["normalized_x"] for x in primary_seats) - self.x_min

    def section_at(self, seconds: float) -> dict | None:
        return next((x for x in self.sections if x["startSeconds"] <= seconds < x["endSeconds"]), None)

    def strings_at(self, seconds: float) -> tuple[float, float, float, float]:
        """Source features modulate only the composer's selected scored windows."""
        gain = 0.0
        for window in self.strings_windows:
            if window["startSeconds"] <= seconds < window["endSeconds"]:
                attack = smooth((seconds - window["startSeconds"]) / float(window["attackSeconds"]))
                release = smooth((window["endSeconds"] - seconds) / float(window["releaseSeconds"]))
                gain = max(gain, float(window["weight"]) * min(attack, release))
        return tuple(value * gain for value in self.strings.sample(seconds))

    def lane_gesture(self, lane_key: str, quarter: float, phase: float) -> float:
        """Six different envelope shapes, with small point-level spatial offsets."""
        gesture = self.source["laneGestures"][lane_key]["id"]
        if gesture == "crest-sparks":
            position = (quarter / 2.0 + phase * 0.012) % 1.0
            return math.exp(-((position - 0.20) / 0.13) ** 2)
        if gesture == "echo-bells":
            position = (quarter / 4.0 + phase * 0.012) % 1.0
            return max(0.70 * math.exp(-((position - 0.38) / 0.12) ** 2), 0.50 * math.exp(-((position - 0.72) / 0.16) ** 2))
        if gesture == "silk-ribbons":
            return 0.30 + 0.70 * (0.5 + 0.5 * math.sin(math.tau * quarter / 7 + phase * 0.08))
        if gesture == "broken-reflections":
            position = (quarter + phase * 0.025) % 1.0
            return 0.95 if 0.08 <= position < 0.28 else 0.50 if 0.48 <= position < 0.60 else 0.04
        if gesture == "long-arcs":
            position = (quarter / 6.0 + phase * 0.01) % 1.0
            return smooth(position / 0.70) if position < 0.70 else 1.0 - smooth((position - 0.70) / 0.30)
        if gesture == "ember-pulses":
            return 0.12 + 0.68 * (0.5 + 0.5 * math.cos(math.tau * quarter / 3.0 + phase * 0.08)) ** 2
        raise ValueError(f"Unknown lane gesture: {gesture}")

    def timing_adjustments(self) -> list[dict]:
        def record(identifier: str, a: F, b: F, inward: bool) -> dict:
            first = math.ceil(a * self.fps) if inward else math.floor(a * self.fps)
            last = math.floor(b * self.fps) if inward else math.ceil(b * self.fps)
            actual_a, actual_b = F(first, self.fps), F(last, self.fps)
            return dict(id=identifier, policy="exception eligibility rounded inward" if inward else "darkness rounded outward", authoredStartSeconds=float(a), authoredEndSeconds=float(b), heldGridStartSeconds=float(actual_a), heldGridEndSeconds=float(actual_b), startAdjustmentMilliseconds=float((actual_a - a) * 1000), endAdjustmentMilliseconds=float((actual_b - b) * 1000))
        return [record(key, a, b, False) for key, a, b in self.blackouts] + [record("opening-sweep", self.open_start, self.open_end, True), record("electronic-interlude", self.interlude_start, self.interlude_end, True)]

    def exception_at(self, start: F, end: F) -> str | None:
        if self.open_start <= start and end <= self.open_end:
            return "opening"
        if self.interlude_start <= start and end <= self.interlude_end:
            return "electronic"
        return None

    def assigned_lane(self, phone: dict, start: F, end: F) -> str | None:
        if phone["role"] == "reserve":
            return None
        if self.exception_at(start, end):
            return phone["reviewLaneKey"]
        phase = "beforeM104" if end <= self.phase_start else "fromM104" if start >= self.phase_attack else None
        if phase is None:
            return None
        details = phone["route"]["phases"][phase]
        if not details["artisticallyEligible"]:
            return None
        lane = details["laneKey"]
        return self.source["shadowInspectionMapping"].get(lane, lane)

    def eligible(self, phone: dict, start: F, end: F) -> bool:
        if phone["role"] == "reserve" or any(overlap(start, end, a, b) for _, a, b in self.blackouts):
            return False
        if self.exception_at(start, end):
            return True
        if start < self.clock.origin or end > self.score_end:
            return False
        phase = "beforeM104" if end <= self.phase_start else "fromM104" if start >= self.phase_attack else None
        if phase is None:
            return False
        details = phone["route"]["phases"][phase]
        if not details["artisticallyEligible"]:
            return False
        gates = self.shadow if phone["side"] == "left" else self.light
        return gates.contains(details["laneKey"], start, end)

    def value(self, phone: dict, frame: int) -> tuple[float, float]:
        start, end = F(frame, self.fps), F(frame + 1, self.fps)
        if not self.eligible(phone, start, end):
            return 0.0, 0.0
        t = float(start)
        x = (phone["seat"]["normalized_x"] - self.x_min) / self.x_span
        row = int(phone["seat"]["row"]) - 1
        lane = self.lanes.index(phone["reviewLaneKey"])
        phase = phone["phase"]
        if self.exception_at(start, end) == "opening":
            elapsed = t - float(self.open_start)
            pass_time = x * self.sweep_duration
            age = elapsed - pass_time
            head = 0.83 * math.exp(-((age - 0.15) / 0.38) ** 2)
            ember = 0.24 * math.exp(-max(0.0, age) / 1.6) if age >= 0 else 0.0
            fade = 1.0 - smooth((elapsed - self.sweep_duration) / self.ember_duration)
            result = clamp((head + ember * (0.82 + 0.18 * math.sin(8 * elapsed + phase))) * fade)
            return round(result if result >= 0.018 else 0.0, 5), 0.0
        section = self.section_at(t)
        if section is None:
            return 0.0, 0.0
        progress = clamp((t - section["startSeconds"]) / (section["endSeconds"] - section["startSeconds"]))
        mode = section["mode"]
        energy, accumulation, onset, rise = self.strings_at(t)
        q = float(self.clock.score_quarter(start))
        lane_phase = lane * 0.63
        slow = 0.5 + 0.5 * math.sin(0.72 * t - 2.4 * x + lane_phase)
        # Feature changes shape amplitude/texture, never jump an oscillator's
        # phase by multiplying a changing rate by the absolute playback time.
        rate = float(section["flutterHz"]) + 0.12 * math.sin(lane_phase)
        flutter = 0.5 + 0.5 * math.sin(math.tau * rate * (t - section["startSeconds"]) + lane_phase + phase * 0.22)
        independent = 0.5 + 0.5 * math.sin(math.tau * 0.43 * t + phase)
        field = 0.42 * slow + 0.38 * flutter**1.8 + 0.20 * independent
        if mode == "robot":
            segment = (q * 2 + lane * 0.12 + row * 0.04) % 1.0
            mechanical = 0.88 if segment < 0.45 else 0.06
            field = mechanical * (0.38 + 0.62 * smooth(progress))
        elif mode == "rocket":
            ramp = (q * 0.5 - x * 0.55 + lane * 0.11) % 1.0
            field = 0.66 * ramp**2 + 0.34 * flutter
        elif mode == "clock":
            pulse = (q + lane * 0.09 + row * 0.035) % 1.0
            field = (0.70 if pulse < 0.28 else 0.10) + 0.20 * independent
        elif mode == "flow":
            field = 0.68 * slow + 0.20 * independent + 0.12 * flutter
        elif mode == "gather":
            field *= 0.55 + 0.45 * smooth(progress)
        elif mode == "breath":
            field = 0.80 * slow + 0.20 * independent
        elif mode == "return":
            field = (0.74 * slow + 0.26 * independent) * (0.30 + 0.70 * smooth(progress))
        elif mode == "shared":
            breath = 0.5 + 0.5 * math.cos(math.tau * (t - float(self.phase_attack)) / (25 / 3))
            field = 0.91 * breath + 0.09 * independent
        elif mode == "retreat":
            field *= 1.0 - 0.62 * smooth(progress)
        elif mode == "aleatoric":
            field = 0.62 * independent + 0.28 * slow + 0.10 * flutter
        elif mode == "chandelier":
            swell = max(0.0, 1.0 - abs(q - 521.0) / 7.0)
            diminish = 1.0 - 0.88 * smooth((q - 523) / 8)
            field = (0.52 * independent + 0.30 * slow + 0.18 * flutter**5) * (0.65 + 0.35 * swell) * diminish
        if mode.startswith("interlude"):
            elapsed = t - float(self.interlude_start)
            wave_phase = (elapsed / 4.3) % 2.0
            center = wave_phase if wave_phase <= 1 else 2 - wave_phase
            wave = math.exp(-((x - center + 0.045 * (row - 1.5)) / 0.18) ** 2)
            answer = math.exp(-((x - (1 - center) - 0.04 * math.sin(phase)) / 0.23) ** 2)
            if mode == "interlude-waves":
                field = 0.78 * wave + 0.18 * answer + 0.10 * flutter**2
            elif mode == "interlude-responses":
                field = 0.45 * wave + (0.26 + 0.14 * accumulation) * answer + (0.31 + 0.14 * onset) * flutter**2 * independent
            elif mode == "interlude-fragments":
                shard = max(0.0, (flutter - 0.32) / 0.68)
                field = 0.22 * wave + 0.20 * answer + 0.79 * shard * (0.55 + 0.45 * independent)
            else:
                drain = (1 - smooth(progress)) ** 1.4
                sparse = 1.0 if independent > 0.16 + 0.78 * progress else 0.0
                field = (0.25 * wave + 0.65 * flutter**3) * sparse * drain
        gesture = self.lane_gesture(phone["reviewLaneKey"], q, phase)
        if mode == "shared":
            field = 0.94 * field + 0.06 * gesture
        elif mode == "interlude-drain":
            field *= 0.60 + 0.40 * gesture
        elif mode.startswith("interlude"):
            field = 0.82 * field + 0.18 * gesture
        elif mode == "chandelier":
            field *= 0.72 + 0.28 * gesture
        else:
            field = 0.62 * field + 0.38 * gesture
        depth = float(section["depth"])
        value = float(section["floor"]) + depth * field
        value *= 0.90 + 0.10 * energy + 0.16 * accumulation + 0.04 * rise
        spark = max(0.0, (flutter * independent - 0.79) / 0.21) * float(section["sparkle"])
        if mode == "chandelier":
            value *= 1.0 - 0.75 * smooth((q - 527) / 8)
            spark *= 1.0 - smooth((q - 523) / 12)
        if self.exception_at(start, end) == "electronic" and any(a <= t and t + 0.1 <= a + self.accent_duration + 1e-8 for a in self.accents):
            value = max(value, 0.94)
        value = clamp(value + spark)
        if value < 0.025:
            return 0.0, 0.0
        return round(value, 5), round(clamp(spark), 5)

    def render(self, duration: F) -> dict:
        if duration < self.score_end:
            raise ValueError("Review audio ends before the V36 score")
        count = math.ceil(duration * self.fps)
        phones = []
        for phone in self.phones:
            values = [self.value(phone, n) for n in range(count)]
            phones.append({**{k: phone[k] for k in ("endpointId", "routeId", "homePositionId", "role", "side", "reviewLaneKey")}, "brightness": [x[0] for x in values], "sparkle": [x[1] for x in values]})
        lanes = []
        for lane in self.lanes:
            means, peaks, members = [], [], []
            for n in range(count):
                assigned = [i for i, phone in enumerate(self.phones) if self.assigned_lane(phone, F(n, 10), F(n + 1, 10)) == lane]
                values = [phones[i]["brightness"][n] for i in assigned]
                means.append(round(sum(values) / len(values), 5) if values else 0.0)
                peaks.append(max(values, default=0.0))
                members.append(len(values))
            lanes.append(dict(key=lane, label=self.source["inspectionLaneLabels"][lane], brightnessMean=means, brightnessMaximum=peaks, noteActive=[x > 0 for x in peaks], memberCount=members))
        metrics = self.section_metrics(phones, count)
        influence = self.strings_evidence(count)
        validation = self.validate(phones, count)
        validation["climaxHasGreatestAggregateActivity"] = max(metrics["sections"], key=lambda x: x["meanAbsolutePhoneChangePerFrame"])["id"] == "interlude-fragments"
        validation["interludeDissipates"] = metrics["dissipation"]["secondHalf"]["meanLitPhoneCount"] < metrics["dissipation"]["firstHalf"]["meanLitPhoneCount"] and metrics["dissipation"]["secondHalf"]["meanTotalBrightness"] < metrics["dissipation"]["firstHalf"]["meanTotalBrightness"]
        if not validation["climaxHasGreatestAggregateActivity"] or not validation["interludeDissipates"]:
            raise ValueError("Section activity or dissipation no longer follows the approved arc")
        return dict(schemaVersion=STATE_SCHEMA, runtimeEligible=False, fps=10, tickMilliseconds=100, frameCount=count, durationSeconds=float(duration), scoreOriginSeconds=float(self.clock.origin), scoreEndSeconds=float(self.score_end), timingPolicy="sample n is held over [n/10,(n+1)/10); positive values require complete-bin eligibility; intersecting blackout bins are zero", timingAdjustments=self.timing_adjustments(), palette=self.source["palette"], phones=phones, inspectionLanes=lanes, laneGestures=self.source["laneGestures"], sections=self.sections, sectionMetrics=metrics, blackouts=[dict(id=key, startSeconds=float(a), endSeconds=float(b)) for key, a, b in self.blackouts], opening=dict(startSeconds=float(self.open_start), endSeconds=float(self.open_end)), electronicException=dict(startSeconds=float(self.interlude_start), endSeconds=float(self.interlude_end)), stringsWindows=self.strings_windows, stringsEvidence=influence, textProvenance=self.source.get("textSnapshot"), selectedTextImages=self.source.get("selectedTextImages", []), sources={}, stringsInfluenceApplied=bool(self.strings.path) and any(x["nonzeroFeatureSampleCount"] for x in influence), validation=validation)

    def strings_evidence(self, count: int) -> list[dict]:
        evidence = []
        for window in self.strings_windows:
            first = max(0, math.ceil(window["startSeconds"] * self.fps))
            last = min(count, math.floor(window["endSeconds"] * self.fps))
            samples = [self.strings_at(n / self.fps) for n in range(first, last)]
            evidence.append(dict(id=window["id"], nonzeroFeatureSampleCount=sum(any(x > 0 for x in row) for row in samples), peakWeightedEnergy=round(max((row[0] for row in samples), default=0), 6), peakWeightedAccumulation=round(max((row[1] for row in samples), default=0), 6), peakWeightedOnsetDensity=round(max((row[2] for row in samples), default=0), 6)))
        return evidence

    def section_metrics(self, phones: list[dict], count: int) -> dict:
        primary = [x for x in phones if x["role"] == "primary"]

        def statistics(start_seconds: float, end_seconds: float) -> dict:
            first = max(0, math.ceil(start_seconds * self.fps))
            last = min(count, math.floor(end_seconds * self.fps))
            if first >= last:
                raise ValueError("A metric section contains no complete 100 ms frames")
            cells = [phone["brightness"][n] for phone in primary for n in range(first, last)]
            changes = [abs(phone["brightness"][n] - phone["brightness"][n - 1]) for phone in primary for n in range(first + 1, last)]
            return dict(sampleCount=last - first, meanAbsolutePhoneChangePerFrame=round(sum(changes) / (last - first), 6), changesOverPoint15PerSecond=round(sum(x > 0.15 for x in changes) * self.fps / (last - first), 6), meanLitPhoneCount=round(sum(x > 0 for x in cells) / (last - first), 6), meanTotalBrightness=round(sum(cells) / (last - first), 6), maximumPhoneBrightness=max(cells))

        sections = [dict(id=section["id"], label=section["label"], **statistics(section["startSeconds"], section["endSeconds"])) for section in self.sections]
        drain = next(x for x in self.sections if x["id"] == "interlude-drain")
        middle = (drain["startSeconds"] + drain["endSeconds"]) / 2
        return dict(definition="Aggregate absolute brightness changes across 30 primary phones per held frame; a relative activity measure, not a claim of audience or physical-phone acceptance.", sections=sections, dissipation=dict(firstHalf=statistics(drain["startSeconds"], middle), secondHalf=statistics(middle, drain["endSeconds"])))

    def validate(self, phones: list[dict], count: int) -> dict:
        for original, rendered in zip(self.phones, phones, strict=True):
            for n, value in enumerate(rendered["brightness"]):
                if not 0 <= value <= 1 or not math.isfinite(value):
                    raise ValueError("Invalid serialized brightness")
                if value and not self.eligible(original, F(n, 10), F(n + 1, 10)):
                    raise ValueError("Serialized brightness violates a full-bin gate")
                if value == 0 and rendered["sparkle"][n] != 0:
                    raise ValueError("A dark phone emits sparkle")
        return dict(phoneCount=len(phones), primaryCount=30, reserveCount=6, samplesPerPhone=count, rangeChecked=True, allFullBinGatesChecked=True, reservesDark=True, hardBlackoutsChecked=True, noRuntimeAssetsGenerated=True)


def vlq(number: int) -> bytes:
    if number < 0:
        raise ValueError("Negative MIDI delta")
    result = [number & 0x7F]
    while number >> 7:
        number >>= 7
        result.insert(0, 0x80 | (number & 0x7F))
    return bytes(result)


def meta(kind: int, payload: bytes) -> bytes:
    return bytes((0xFF, kind)) + vlq(len(payload)) + payload


def midi_bytes(manifest: dict, clock: Clock) -> bytes:
    tracks = []
    for channel, lane in enumerate(manifest["inspectionLanes"]):
        events: list[tuple[int, int, bytes]] = [(0, 0, meta(3, lane["label"].encode())), (0, 0, meta(4, b"Lighting inspection; CC11 = mean phone brightness"))]
        shadow_name = {"soprano_l1": "Shadow Soprano", "alto_l1": "Shadow Alto", "bass_l": "Shadow Baritone"}.get(lane["key"])
        if shadow_name:
            for coordinate, label in [({"measure": 104}, f"M104 dark handoff; this overview also represents {shadow_name}"), ({"measure": 104, "quarterInMeasure": "1"}, f"{shadow_name} note-gated phone routes join this overview")]:
                events.append((clock.midi_tick(clock.seconds(coordinate)), 0, meta(6, label.encode())))
        if channel == 0:
            events.append((0, 0, meta(1, b"Absolute playback timing. Score M markers identify canonical V36 measures; preroll shifts MIDI bar numbering. Review only.")))
            for q, bpm in clock.tempos:
                seconds = F(0) if q == 0 else clock.origin + clock.elapsed(q)
                events.append((clock.midi_tick(seconds), 0, meta(0x51, round(F(60000000) / bpm).to_bytes(3, "big"))))
            previous_meter = None
            for measure in clock.measures:
                seconds = clock.seconds({"measure": measure["measure"]})
                tick = clock.midi_tick(seconds)
                meter = (int(measure["beats"]), int(measure["beatType"]))
                if meter != previous_meter:
                    events.append((0 if previous_meter is None else tick, 0, meta(0x58, bytes((meter[0], round(math.log2(meter[1])), 24, 8)))))
                    previous_meter = meter
                events.append((tick, 0, meta(6, f"Score M{measure['measure']}".encode())))
            for section in manifest["sections"]:
                events.append((clock.midi_tick(F(str(section["startSeconds"]))), 0, meta(6, section["label"].encode())))
            for label, seconds in [("Opening sweep", manifest["opening"]["startSeconds"])] + [("BLACKOUT: " + x["id"], x["startSeconds"]) for x in manifest["blackouts"]]:
                events.append((clock.midi_tick(F(str(seconds))), 0, meta(6, label.encode())))
        previous_active, previous_cc = False, None
        for n in range(manifest["frameCount"] + 1):
            active = lane["noteActive"][n] if n < manifest["frameCount"] else False
            cc = round(127 * lane["brightnessMean"][n]) if n < manifest["frameCount"] else 0
            tick = clock.midi_tick(F(n, manifest["fps"]))
            if previous_active and not active:
                events.append((tick, 1, bytes((0x80 + channel, 60, 0))))
            if cc != previous_cc:
                events.append((tick, 2, bytes((0xB0 + channel, 11, cc))))
            if active and not previous_active:
                events.append((tick, 3, bytes((0x90 + channel, 60, 100))))
            previous_active, previous_cc = active, cc
        events.sort(key=lambda event: (event[0], event[1]))
        data, previous_tick = bytearray(), 0
        for tick, _, payload in events:
            data.extend(vlq(tick - previous_tick) + payload)
            previous_tick = tick
        data.extend(b"\x00\xff\x2f\x00")
        tracks.append(b"MTrk" + struct.pack(">I", len(data)) + data)
    return b"MThd" + struct.pack(">IHHH", 6, 1, 6, PPQ) + b"".join(tracks)


def cue_map(manifest: dict, source: dict) -> dict:
    return dict(schemaVersion="v36-expanded-light-show-cue-map-1", runtimeEligible=False, scoreOriginSeconds=manifest["scoreOriginSeconds"], opening=manifest["opening"], blackouts=manifest["blackouts"], electronicException=manifest["electronicException"], timingAdjustments=manifest["timingAdjustments"], laneGestures=manifest["laneGestures"], sections=manifest["sections"], sectionMetrics=manifest["sectionMetrics"], stringsWindows=manifest["stringsWindows"], stringsEvidence=manifest["stringsEvidence"], stringsInfluenceApplied=manifest["stringsInfluenceApplied"], textProvenance=manifest["textProvenance"], selectedTextImages=manifest["selectedTextImages"], inspection=dict(lanes=source["inspectionLaneLabels"], shadowMapping=source["shadowInspectionMapping"], controller=11, note=60, barOffsetExplanation="MIDI tempo extends through the real preroll. MIDI bar numbers differ from score numbers; Score M markers are authoritative.", aggregation=source["midiPolicy"]["aggregation"]))


def cue_markdown(cues: dict) -> str:
    lines = ["# Flashlights in the Dark — Expanded V36 light-show review", "", "Review only. One 10 Hz held phone-state grid drives the stage preview and six-track MIDI inspection.", "", f"Score M1 begins at playback {cues['scoreOriginSeconds']:.9f} seconds.", "", "| Passage | Playback seconds | Character |", "| --- | --- | --- |"]
    for section in cues["sections"]:
        lines.append(f"| M{section['startMeasure']}–{section['endMeasure']-1} | {section['startSeconds']:.3f}–{section['endSeconds']:.3f} | {section['label']} |")
    lines += ["", "Hard blackouts override every effect, including any glow tail. Every positive held bin fits completely inside its approved note interval or the opening/electronic exception. Six reserves remain dark.", "", "Six MIDI tracks: Sop L1, Sop L2, Alto L1, Alto L2, Ten L1, Bass L2. C4 bars mark any actual light activity; CC11 shows mean brightness across the currently assigned primary phones. Shadow Soprano, Alto and Baritone are included in Sop L1, Alto L1 and Bass L2 respectively.", "", cues["inspection"]["barOffsetExplanation"], "", "Strings influence: " + ("verified supplied Liquid Strings features are applied." if cues["stringsInfluenceApplied"] else "not applied; no verified Liquid Strings features were supplied."), ""]
    lines += ["## Six gesture families", ""]
    for lane, gesture in cues["laneGestures"].items():
        lines.append(f"- {cues['inspection']['lanes'][lane]}: {gesture['description']}")
    lines += ["", "## Current text imagery", "", "These are authored thematic associations with the September 4 text snapshot, not substituted lyrics or new score timing claims.", ""]
    for image in cues["selectedTextImages"]:
        lines.append(f"- “{image['phrase']}” — {image['interpretation']}")
    provenance = cues["textProvenance"]
    lines += ["", f"Text source: {provenance['path']}; SHA-256 {provenance['sha256']}.", "", "## Conservative 100 ms boundaries", "", "| Boundary | Authored seconds | Held-grid seconds |", "| --- | --- | --- |"]
    for item in cues["timingAdjustments"]:
        lines.append(f"| {item['id']} | {item['authoredStartSeconds']:.6f}–{item['authoredEndSeconds']:.6f} | {item['heldGridStartSeconds']:.1f}–{item['heldGridEndSeconds']:.1f} |")
    lines += ["", "## Section activity check", "", cues["sectionMetrics"]["definition"], "", "| Section | Aggregate change/frame | Mean lit phones |", "| --- | ---: | ---: |"]
    for item in cues["sectionMetrics"]["sections"]:
        lines.append(f"| {item['label']} | {item['meanAbsolutePhoneChangePerFrame']:.3f} | {item['meanLitPhoneCount']:.2f} |")
    lines.append("")
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=DEFAULT_SOURCE)
    parser.add_argument("--activity", type=Path, default=DEFAULT_ACTIVITY)
    parser.add_argument("--shadow-activity", type=Path, default=DEFAULT_SHADOW)
    parser.add_argument("--topology", type=Path, default=DEFAULT_TOPOLOGY)
    parser.add_argument("--strings-features", type=Path)
    parser.add_argument("--audio", type=Path)
    parser.add_argument("--alignment-audit", type=Path, help="Verified score-to-current-bounce alignment evidence")
    parser.add_argument("--score-comparison", type=Path, help="Fresh Finale source comparison evidence, retained with provenance")
    parser.add_argument("--score-origin", required=True, help="Verified playback seconds at score M1, decimal or fraction")
    parser.add_argument("--duration", required=True, help="Verified audio duration, decimal or fraction")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    paths = {"states": args.output / "expanded_v36_light_show_states.json", "midi": args.output / "expanded_v36_six_lane_inspection.mid", "cueJson": args.output / "expanded_v36_cue_map.json", "cueMarkdown": args.output / "expanded_v36_cue_map.md"}
    if any(path.exists() for path in paths.values()):
        raise FileExistsError("Refusing to overwrite a prior expanded light-show review")
    source, activity = read_json(args.source), read_json(args.activity)
    text_path = ROOT / source["textSnapshot"]["path"]
    if sha256(text_path) != source["textSnapshot"]["sha256"]:
        raise ValueError("September 4 text snapshot hash changed; review the authored image associations")
    actual_texts = read_json(text_path)["texts"]
    if any(item["phrase"] not in actual_texts for item in source["selectedTextImages"]):
        raise ValueError("A selected text image does not occur in the verified current-text snapshot")
    clock, score_path = load_clock(activity, F(args.score_origin))
    show = Show(source, activity, read_json(args.shadow_activity), read_json(args.topology), clock, StringsFeatures(args.strings_features))
    audio_hash = sha256(args.audio) if args.audio else None
    if args.strings_features and audio_hash and show.strings.payload.get("alignment", {}).get("targetBounceSha256") != audio_hash:
        raise ValueError("Liquid Strings alignment targets a different review bounce")
    if args.alignment_audit:
        audit = read_json(args.alignment_audit)
        if audit.get("verified") is not True:
            raise ValueError("Score-to-audio alignment audit is not verified")
        if abs(F(str(audit["currentScoreOriginSec"])) - F(args.score_origin)) > F(1, 1000000000):
            raise ValueError("Requested score origin differs from the verified audio binding")
        if audio_hash and audit["currentAudio"]["sha256"] != audio_hash:
            raise ValueError("Score-to-audio alignment targets a different review bounce")
        if abs(F(str(audit["currentAudio"]["durationSec"])) - F(args.duration)) > F(1, 1000000):
            raise ValueError("Requested duration differs from the verified review bounce")
    manifest = show.render(F(args.duration))
    inputs = dict(choreography=args.source, lightActivity=args.activity, shadowActivity=args.shadow_activity, topology=args.topology, canonicalScore=score_path, currentTextSnapshot=text_path)
    if args.strings_features:
        inputs["stringsFeatures"] = args.strings_features
        manifest["stringsAlignment"] = show.strings.payload.get("alignment", {})
    if args.audio:
        inputs["reviewAudio"] = args.audio
    if args.alignment_audit:
        inputs["scoreAudioAlignment"] = args.alignment_audit
        manifest["scoreAudioAlignmentUncertaintySeconds"] = audit["uncertaintySec"]
    if args.score_comparison:
        inputs["freshScoreComparison"] = args.score_comparison
    manifest["sources"] = {key: dict(path=str(path.resolve()), sha256=sha256(path)) for key, path in inputs.items()}
    manifest["midiTiming"] = dict(ppq=PPQ, prerollQuarterOffset=str(clock.origin * clock.tempos[0][1] / 60), authoritativeMeasureLabels="Score M…", tempoBridgeInvented=False)
    cues = cue_map(manifest, source)
    args.output.mkdir(parents=True, exist_ok=True)
    paths["states"].write_text(json.dumps(manifest, separators=(",", ":"), ensure_ascii=False) + "\n", encoding="utf-8")
    paths["midi"].write_bytes(midi_bytes(manifest, clock))
    paths["cueJson"].write_text(json.dumps(cues, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    paths["cueMarkdown"].write_text(cue_markdown(cues), encoding="utf-8")
    print(json.dumps(dict(outputs={key: dict(path=str(path.resolve()), sha256=sha256(path)) for key, path in paths.items()}, validation=manifest["validation"], stringsInfluenceApplied=manifest["stringsInfluenceApplied"]), indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
