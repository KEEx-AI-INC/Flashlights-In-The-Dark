#!/usr/bin/env python3
"""Generate aligned, channel-isolated local phone assets from the approved source."""
import hashlib
import json
import subprocess
from pathlib import Path
from normalize_mac_audition_audio import measure
ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / 'DAW-Production/Exports/DemonCore-2026-09-28'
DEST = ROOT / 'Software/Singer-Client/available-sounds/demon-core'


def main():
    record = json.loads((SOURCE/'source.json').read_text())
    source = SOURCE / record['deliveryFile']
    assert hashlib.sha256(source.read_bytes()).hexdigest() == record['deliverySHA256']
    DEST.mkdir(parents=True, exist_ok=True)
    before = measure(source)
    gain = -1 - float(before['input_tp'])
    assets = {}
    for route, pan in [('stereo',''),('left',',pan=mono|c0=c0'),('right',',pan=mono|c0=c1')]:
        target = DEST / f'{route}.wav'
        subprocess.run(['ffmpeg','-v','error','-nostdin','-y','-i',str(source),'-af',f'volume={gain:.4f}dB{pan}','-c:a','pcm_s16le',str(target)],check=True)
        after = measure(target)
        if float(after['input_tp']) > -.9: raise ValueError('Peak exceeds normalization ceiling')
        assets[route] = dict(file=f'available-sounds/demon-core/{target.name}',sha256=hashlib.sha256(target.read_bytes()).hexdigest(),truePeakDBTP=float(after['input_tp']))
    manifest = dict(version=1,sourceSHA256=record['deliverySHA256'],durationSeconds=record['deliveryDurationSeconds'],assets=assets,
      normalization='One common stereo normalization before channel split; no per-route trim',runtimeReady=False)
    (DEST/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
    print('Prepared Left / Stereo / Right files; native transport integration pending.')


if __name__=='__main__': main()
