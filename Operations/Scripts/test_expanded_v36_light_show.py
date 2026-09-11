#!/usr/bin/env python3
"""Musical boundary, deterministic replay and independent MIDI decode checks."""
from __future__ import annotations

import json
import math
import struct
import tempfile
import unittest
from fractions import Fraction as F
from pathlib import Path

import expanded_v36_light_show as lighting


def decode_midi(payload: bytes) -> tuple[int, list[list[tuple[int, bytes]]]]:
    """Small independent SMF reader; rejects malformed chunks/truncated events."""
    if payload[:4] != b"MThd":
        raise AssertionError("Missing MIDI header")
    length, format_number, count, division = struct.unpack(">IHHH", payload[4:14])
    if length != 6 or format_number != 1:
        raise AssertionError("Unexpected MIDI format")
    cursor, tracks = 14, []
    for _ in range(count):
        if payload[cursor:cursor + 4] != b"MTrk":
            raise AssertionError("Missing track chunk")
        size = int.from_bytes(payload[cursor + 4:cursor + 8], "big")
        track = payload[cursor + 8:cursor + 8 + size]
        cursor += 8 + size
        position, tick, events = 0, 0, []

        def read_variable() -> int:
            nonlocal position
            result = 0
            while True:
                byte = track[position]
                position += 1
                result = (result << 7) | (byte & 127)
                if byte < 128:
                    return result

        while position < len(track):
            tick += read_variable()
            status = track[position]
            position += 1
            if status == 0xFF:
                kind = track[position]
                position += 1
                size = read_variable()
                data = bytes((status, kind)) + track[position:position + size]
                position += size
            else:
                if status & 0xF0 not in (0x80, 0x90, 0xB0):
                    raise AssertionError("Unexpected MIDI message")
                data = bytes((status,)) + track[position:position + 2]
                position += 2
            events.append((tick, data))
        if position != len(track) or events[-1][1] != b"\xff\x2f":
            raise AssertionError("Invalid MIDI track termination")
        tracks.append(events)
    if cursor != len(payload):
        raise AssertionError("Trailing MIDI bytes")
    return division, tracks


class ExpandedV36Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = lighting.read_json(lighting.DEFAULT_SOURCE)
        cls.activity = lighting.read_json(lighting.DEFAULT_ACTIVITY)
        cls.shadow = lighting.read_json(lighting.DEFAULT_SHADOW)
        cls.topology = lighting.read_json(lighting.DEFAULT_TOPOLOGY)
        cls.clock, _ = lighting.load_clock(cls.activity, F(20313, 2125))
        cls.show = lighting.Show(cls.source, cls.activity, cls.shadow, cls.topology, cls.clock, lighting.StringsFeatures(None))
        cls.manifest = cls.show.render(F("441.844458"))

    def test_score_clock_uses_v36_and_verified_preroll(self):
        self.assertEqual(self.clock.tempos, ((F(0), F(102)), (F(116), F(72))))
        self.assertEqual(self.clock.seconds({"measure": 2}), F("11.912"))
        self.assertEqual(self.clock.quarter({"measure": 80, "beat": "2"}), F(287))
        self.assertEqual(self.clock.quarter({"measure": 104, "quarterInMeasure": "1"}), F(382))
        self.assertEqual(self.clock.score_quarter(F("11.912")), F(4))

    def test_all_blackout_intersections_are_zero_including_partial_bins(self):
        for window in self.manifest["blackouts"]:
            source_window = next(x for x in self.show.blackouts if x[0] == window["id"])
            _, start, end = source_window
            frames = range(math.floor(start * 10), math.ceil(end * 10))
            self.assertNotEqual(start * 10, int(start * 10), "Boundary check needs a partial first bin")
            for phone in self.manifest["phones"]:
                self.assertTrue(all(phone["brightness"][n] == 0 and phone["sparkle"][n] == 0 for n in frames), (window["id"], phone["homePositionId"]))

    def test_no_vocal_light_extends_beyond_any_note_release(self):
        for original, phone in zip(self.show.phones, self.manifest["phones"], strict=True):
            for n, value in enumerate(phone["brightness"]):
                if not value or self.show.exception_at(F(n, 10), F(n + 1, 10)):
                    continue
                phase = "beforeM104" if F(n, 10) < self.show.phase_start else "fromM104"
                route = original["route"]["phases"][phase]
                groups = self.shadow["groups"] if phone["side"] == "left" else self.activity["groups"]
                group = next(x for x in groups if x["key"] == route["laneKey"])
                q_start = self.clock.score_quarter(F(n, 10))
                q_end = self.clock.score_quarter(F(n + 1, 10))
                self.assertTrue(any(F(x["start"]["cumulativeQuarter"]) <= q_start and q_end <= F(x["end"]["cumulativeQuarter"]) for x in group["activityIntervals"] if x["state"] == "on"), (phone["homePositionId"], n))

    def test_opening_crosses_stage_once_and_reserves_never_light(self):
        first, last = math.ceil(self.show.open_start * 10), math.floor(self.show.open_end * 10)
        peaks = []
        for original, phone in zip(self.show.phones, self.manifest["phones"], strict=True):
            if phone["role"] == "reserve":
                self.assertTrue(all(x == 0 for x in phone["brightness"]))
                continue
            values = phone["brightness"][first:last]
            peak = max(range(len(values)), key=values.__getitem__)
            self.assertGreater(values[peak], 0.5)
            peaks.append((original["seat"]["normalized_x"], peak))
        for x, peak in peaks:
            for other_x, other_peak in peaks:
                if other_x > x + 0.10:
                    self.assertGreater(other_peak, peak)
        self.assertEqual(len(peaks), 30)

    def test_m80_sustain_release_and_interlude_exception_are_distinct(self):
        before = self.clock.seconds({"measure": 80})
        release = self.clock.seconds({"measure": 80, "beat": "2"})
        left = next(x for x in self.show.phones if x["side"] == "left" and x["role"] == "primary")
        right = next(x for x in self.show.phones if x["side"] == "right" and x["role"] == "primary")
        self.assertFalse(self.show.eligible(left, before, release))
        self.assertTrue(self.show.eligible(right, before, release))
        self.assertTrue(self.show.eligible(left, release, release + F(1, 10)))
        self.assertFalse(self.show.eligible(left, release - F(1, 20), release + F(1, 20)))
        climax = range(math.ceil(self.clock.seconds({"measure": 86}) * 10), math.floor(self.clock.seconds({"measure": 89}) * 10))
        self.assertTrue(all(any(phone["brightness"][n] > 0 for n in climax) for phone in self.manifest["phones"] if phone["role"] == "primary"))

    def test_tender_return_and_ending_respects_resting_lanes(self):
        m97 = self.clock.seconds({"measure": 97})
        bass_entry = self.clock.seconds({"measure": 97, "beat": "2"})
        for phone in self.manifest["phones"]:
            self.assertTrue(all(phone["brightness"][n] == 0 for n in range(math.ceil(m97 * 10), math.ceil(bass_entry * 10))))
        ending = math.ceil(self.clock.seconds({"measure": 133}) * 10)
        for phone in self.manifest["phones"]:
            if phone["side"] == "right" and phone["reviewLaneKey"] in ("soprano_l2", "alto_l2"):
                self.assertTrue(all(x == 0 for x in phone["brightness"][ending:]))
        shadow = [x for x in self.manifest["phones"] if x["side"] == "left" and x["role"] == "primary"]
        self.assertTrue(any(any(x > 0 for x in phone["brightness"][ending:]) for phone in shadow))

    def test_replay_is_identical_and_full_stage_climax_is_most_active(self):
        selected = [0, 60, 118, 2200, 2390, 2450, 2750, 3000, 4200, 4418]
        for original, phone in zip(self.show.phones, self.manifest["phones"], strict=True):
            for n in selected:
                self.assertEqual(self.show.value(original, n), (phone["brightness"][n], phone["sparkle"][n]))

        def activity(start_measure, end_measure):
            first = math.ceil(self.clock.seconds({"measure": start_measure}) * 10)
            last = math.floor(self.clock.seconds({"measure": end_measure}) * 10)
            return sum(abs(phone["brightness"][n] - phone["brightness"][n - 1]) for phone in self.manifest["phones"] for n in range(first + 1, last)) / (last - first)

        self.assertGreater(activity(86, 89), activity(7, 14))
        self.assertGreater(activity(86, 89), activity(71, 80))
        self.assertGreater(activity(86, 89), activity(104, 111))
        self.assertGreater(activity(86, 89), activity(133, 142))

    def test_verified_strings_features_change_only_eligible_values(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "strings.json"
            path.write_text(json.dumps({"alignment": {"verified": True}, "features": [{"timeSec": 0, "energyNorm": 1, "accumulationNorm": 1, "onsetNorm": 1}, {"timeSec": 500, "energyNorm": 1, "accumulationNorm": 1, "onsetNorm": 1}]}))
            show = lighting.Show(self.source, self.activity, self.shadow, self.topology, self.clock, lighting.StringsFeatures(path))
            right = next(x for x in show.phones if x["side"] == "right" and x["role"] == "primary")
            differences = [show.value(right, n) != self.show.value(right, n) for n in range(1800, 2200)]
            self.assertTrue(any(differences))
            self.assertEqual(show.value(right, 120), (0.0, 0.0))
            self.assertTrue(all(show.value(right, n) == self.show.value(right, n) for n in range(2250, 2260)), "Unselected interlude must not react to Strings features")
            path.write_text(json.dumps({"features": [{"timeSec": 0}]}))
            with self.assertRaisesRegex(ValueError, "verified"):
                lighting.StringsFeatures(path)

    def test_named_lane_gestures_and_robot_rocket_are_distinct(self):
        traces = {key: tuple(round(self.show.lane_gesture(key, q / 8, 0), 5) for q in range(96)) for key in self.show.lanes}
        self.assertEqual(len(set(traces.values())), 6)
        self.assertEqual(self.show.section_at(float(self.clock.seconds({"measure": 14})))["mode"], "robot")
        self.assertEqual(self.show.section_at(float(self.clock.seconds({"measure": 15})))["mode"], "rocket")
        for row in self.manifest["timingAdjustments"]:
            if row["policy"].startswith("darkness"):
                self.assertLessEqual(row["heldGridStartSeconds"], row["authoredStartSeconds"])
                self.assertGreaterEqual(row["heldGridEndSeconds"], row["authoredEndSeconds"])
            else:
                self.assertGreaterEqual(row["heldGridStartSeconds"], row["authoredStartSeconds"])
                self.assertLessEqual(row["heldGridEndSeconds"], row["authoredEndSeconds"])

    def test_six_track_midi_decodes_to_absolute_phone_grid(self):
        division, tracks = decode_midi(lighting.midi_bytes(self.manifest, self.clock))
        self.assertEqual(len(tracks), 6)
        tempo_events = [(tick, int.from_bytes(data[2:], "big")) for tick, data in tracks[0] if data[:2] == b"\xff\x51"]

        def seconds_at(tick):
            seconds, cursor, tempo = F(0), 0, 500000
            for at, value in tempo_events:
                if at > tick:
                    break
                seconds += F((at - cursor) * tempo, division * 1000000)
                cursor, tempo = at, value
            return seconds + F((tick - cursor) * tempo, division * 1000000)

        for channel, (events, lane) in enumerate(zip(tracks, self.manifest["inspectionLanes"], strict=True)):
            names = [data[2:].decode() for _, data in events if data[:2] == b"\xff\x03"]
            self.assertEqual(names, [lane["label"]])
            shadow_name = {"soprano_l1": "Shadow Soprano", "alto_l1": "Shadow Alto", "bass_l": "Shadow Baritone"}.get(lane["key"])
            if shadow_name:
                self.assertTrue(any(shadow_name.encode() in data for _, data in events if data[:2] == b"\xff\x06"))
            active, previous_cc = False, None
            expected_notes, expected_cc = [], []
            for n in range(self.manifest["frameCount"] + 1):
                current = lane["noteActive"][n] if n < self.manifest["frameCount"] else False
                cc = round(127 * lane["brightnessMean"][n]) if n < self.manifest["frameCount"] else 0
                if current != active:
                    expected_notes.append((n / 10, current))
                if cc != previous_cc:
                    expected_cc.append((n / 10, cc))
                active, previous_cc = current, cc
            decoded_notes = [(float(seconds_at(tick)), data[0] & 0xF0 == 0x90) for tick, data in events if data[0] & 0xF0 in (0x80, 0x90)]
            decoded_cc = [(float(seconds_at(tick)), data[2]) for tick, data in events if data[0] == 0xB0 + channel and data[1] == 11]
            self.assertEqual(len(decoded_notes), len(expected_notes))
            self.assertEqual(len(decoded_cc), len(expected_cc))
            for actual, expected in zip(decoded_notes + decoded_cc, expected_notes + expected_cc, strict=True):
                self.assertLess(abs(actual[0] - expected[0]), 0.0005)
                self.assertEqual(actual[1], expected[1])


if __name__ == "__main__":
    unittest.main()
