import json
import struct
import unittest
import xml.etree.ElementTree as ET
from fractions import Fraction as F

from build_v36_playback_timeline import ROOT, OUTPUT, score_notes, reduction_midi
from expanded_v36_light_show import load_clock


class MusicalPlaybackTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.payload = json.loads((OUTPUT / 'musical_playback.json').read_text())
        activity = json.loads((ROOT / 'Engraving/Score-Study/FlashlightsInTheDark_v36_LightChorusNoteActivity.json').read_text())
        cls.clock, cls.source = load_clock(activity, F(str(cls.payload['scoreOriginSeconds'])))
        cls.notes, cls.excluded = score_notes(cls.source, cls.clock)

    def test_all_six_parts_and_every_pitched_segment(self):
        source_count = sum(1 for n in ET.parse(self.source).getroot().iter('note') if n.find('pitch') is not None and F(n.findtext('duration', '0')) > 0)
        self.assertEqual(source_count, sum(n['sourceSegments'] for n in self.notes))
        self.assertEqual({n['part'] for n in self.notes}, {f'P{i}' for i in range(1, 7)})
        self.assertFalse(self.excluded)

    def test_complete_musical_grid_and_boundaries(self):
        beats = self.payload['beats']
        self.assertEqual({b['measure'] for b in beats}, set(range(1, 142)))
        self.assertTrue(all(a['seconds'] < b['seconds'] for a, b in zip(beats, beats[1:])))
        for b in beats:
            self.assertAlmostEqual(b['seconds'], float(self.clock.seconds({'measure': b['measure'], 'beat': b['beat']})), places=8)

    def test_light_roll_is_exact_held_grid_not_quantized(self):
        states = json.loads((ROOT / 'Visual-Production/Demos/V36-Expanded-Light-Show-2026-09-09-r1/expanded_v36_light_show_states.json').read_text())
        for source, lane in zip(states['inspectionLanes'], self.payload['lanes'], strict=True):
            self.assertEqual(source['key'], lane['key'])
            i = 0
            for frame, expected in enumerate(source['brightnessMean']):
                time = frame / states['fps'] + 1e-7
                spans = lane['spans']
                while i < len(spans) and spans[i]['endSeconds'] <= time:
                    i += 1
                actual = spans[i]['level'] if i < len(spans) and spans[i]['startSeconds'] <= time < spans[i]['endSeconds'] else 0
                self.assertAlmostEqual(expected, actual)

    def test_midi_note_lifetimes_and_complete_file(self):
        data = reduction_midi(self.notes, self.clock)
        self.assertEqual(data, (OUTPUT / 'Flashlights_V36_GrandStaff_Reduction.mid').read_bytes())
        self.assertEqual(struct.unpack('>IHHH', data[4:14]), (6, 1, 3, 9600))
        pos, onsets = 14, 0
        for track in range(3):
            self.assertEqual(data[pos:pos + 4], b'MTrk')
            length = int.from_bytes(data[pos + 4:pos + 8], 'big')
            stream = data[pos + 8:pos + 8 + length]
            pos += length + 8
            i, tick, active = 0, 0, {}
            def vlq():
                nonlocal i
                value = 0
                while True:
                    byte = stream[i]; i += 1
                    value = value * 128 + (byte & 127)
                    if byte < 128:
                        return value
            while i < len(stream):
                tick += vlq()
                status = stream[i]; i += 1
                if status == 255:
                    i += 1
                    size = vlq(); i += size
                else:
                    pitch, velocity = stream[i:i + 2]; i += 2
                    key = (status & 15, pitch)
                    if status & 240 == 144:
                        self.assertNotIn(key, active)
                        active[key] = tick
                        onsets += 1
                    else:
                        self.assertIn(key, active)
                        self.assertGreater(tick, active.pop(key))
            self.assertFalse(active)
        self.assertEqual(pos, len(data))
        self.assertGreater(onsets, 1000)

    def test_preview_not_production_approval(self):
        self.assertFalse(self.payload['runtimeEligible'])
        runtime = ROOT / 'Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Resources/musical_playback.json'
        self.assertEqual(runtime.read_bytes(), (OUTPUT / 'musical_playback.json').read_bytes())


if __name__ == '__main__':
    unittest.main()
