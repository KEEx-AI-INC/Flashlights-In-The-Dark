#!/usr/bin/env python3
"""Render the exact V36 notated beat grid for local Mac audition only."""
import array
import hashlib
import json
import math
import sys
import wave
from pathlib import Path
from prepare_mac_audition_audio import DEST, ROOT


def render_clicks(beats, duration, rate=24000):
    samples = array.array('h', [0]) * math.ceil(duration * rate)
    for beat in beats:
        start = round(beat['seconds'] * rate)
        frequency = 1700 if beat['beat'] == 1 else 1100
        for i in range(round(0.025 * rate)):
            if start + i >= len(samples):
                break
            envelope = math.exp(-i / (rate * 0.004)) * min(1, i / (rate * 0.001))
            samples[start + i] += round(12000 * envelope * math.sin(2 * math.pi * frequency * i / rate))
    if sys.byteorder != 'little':
        samples.byteswap()
    return samples


def main():
    source = ROOT / 'Show-Control/Playback/V36/musical_playback.json'
    data = json.loads(source.read_text())
    samples = render_clicks(data['beats'], data['durationSeconds'])
    target = DEST / 'metronome.wav'
    with wave.open(str(target), 'wb') as out:
        out.setparams((1, 2, 24000, 0, 'NONE', 'not compressed'))
        out.writeframes(samples.tobytes())
    target.chmod(0o600)
    manifest_path = DEST / 'manifest.json'
    manifest = json.loads(manifest_path.read_text())
    manifest['tracks'] = [t for t in manifest['tracks'] if t['id'] != 'metronome']
    manifest['tracks'].append(dict(id='metronome', kind='metronome', part='', label='V36 notated beats · accented measure starts', file=target.name,
                                   offsetSeconds=0, sha256=hashlib.sha256(target.read_bytes()).hexdigest(),
                                   sourceSHA256=hashlib.sha256(source.read_bytes()).hexdigest()))
    manifest_path.write_text(json.dumps(manifest, indent=2)+'\n')
    print(f'Rendered {len(data["beats"])} clicks; no preroll or final-decay clicks; {target}')


if __name__ == '__main__':
    main()
