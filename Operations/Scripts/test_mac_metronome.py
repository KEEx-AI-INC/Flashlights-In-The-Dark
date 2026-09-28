import unittest
from prepare_mac_metronome import render_clicks


class MetronomeTests(unittest.TestCase):
    def test_clicks_at_authored_positions_and_silence_elsewhere(self):
        beats = [dict(seconds=0.15, beat=1), dict(seconds=0.73, beat=2), dict(seconds=1.125, beat=1)]
        rate = 24000
        samples = render_clicks(beats, 2, rate)
        self.assertEqual(len(samples), 2 * rate)
        active = set()
        for beat in beats:
            start = round(beat['seconds'] * rate)
            active.update(range(start, start + 600))
            self.assertGreater(max(abs(x) for x in samples[start:start+600]), 1000)
        self.assertTrue(all(value == 0 for i, value in enumerate(samples) if i not in active))
        self.assertLess(max(abs(value) for value in samples), 32767)
        self.assertNotEqual(samples[3600:4200], samples[17520:18120])


if __name__ == '__main__':
    unittest.main()
