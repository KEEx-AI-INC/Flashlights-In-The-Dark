#!/usr/bin/env python3
"""Render both score-timed primer banks on the shared local Mac timeline."""
import json
import math
import subprocess
from pathlib import Path
import numpy as np
from pathlib import Path
from build_v36_primer_trigger_plan import build, ROOT, TIMELINE, ALIGNMENT
from align_primer_sample_attacks import terminal_peak
from prepare_mac_audition_audio import DEST, digest
from normalize_mac_audition_audio import normalize


def render(bank_name):
    plan = build()
    if plan['missingSamples']:
        raise ValueError('Missing primer samples')
    timeline = json.loads(TIMELINE.read_text())
    sections = {row['id']: row['startSeconds'] for row in timeline['sections']}
    rate = 48000
    duration = max(timeline['durationSeconds'], max(sections[a['sectionId']] + a['atMs']/1000 + 4 for a in plan['attacks']))
    mix = np.zeros((math.ceil(duration*rate), 2), dtype=np.float32)
    bank = json.loads((ROOT / 'Software/Singer-Client/assets/primer_banks.json').read_text())
    cache = {}
    monitor_peaks = {}
    calibration = json.loads(ALIGNMENT.read_text())["files"]
    for attack in plan['attacks']:
        name = attack['drySample' if bank_name == 'Dry' else 'normalSample']
        if name not in cache:
            source = ROOT / 'Software/Singer-Client' / name
            if digest(source) != bank['assets'][name]:
                raise ValueError(f'Primer hash mismatch: {name}')
            pcm = subprocess.check_output(['ffmpeg','-v','error','-i',str(source),'-f','f32le','-ac','1','-ar',str(rate),'-'])
            cache[name] = np.frombuffer(pcm, dtype='<f4')
            row = calibration[Path(name).name]
            monitor_peaks[name] = terminal_peak(np.repeat(cache[name][:,None],2,axis=1), row['sourceDryCutoffMs'], row['paddingMs'], normal=bank_name == 'Normal')
        sample = cache[name]
        # Downmix/panning changes the measured envelope; calibrate the actual
        # mono monitor contribution rather than reusing the stereo phone peak.
        offset_ms = -monitor_peaks[name]
        start = round(max(0, sections[attack['sectionId']] + (attack['atMs']+offset_ms)/1000)*rate)
        # Match the controller's audience perspective: sopranos left, altos
        # right, tenor/bass center with equal-power stereo placement.
        lane = attack['lane']
        pan = -1 if lane.startswith('soprano') else 1 if lane.startswith('alto') else 0
        gains = np.array([math.cos((pan+1)*math.pi/4), math.sin((pan+1)*math.pi/4)])
        mix[start:start+len(sample)] += sample[:,None] * gains
    # Preserve all attack overlaps, then normalize the whole stereo render.
    mix *= .8 / max(float(np.max(np.abs(mix))), 1e-12)
    track_id = 'primers' if bank_name == 'Dry' else 'primers_normal'
    target = DEST / f'primer-monitor-{bank_name.lower()}.m4a'
    subprocess.run(['ffmpeg','-v','error','-nostdin','-y','-f','f32le','-ar',str(rate),'-ac','2','-i','pipe:0','-c:a','alac',str(target)],input=mix.astype('<f4').tobytes(),check=True)
    track = normalize(dict(id=track_id,kind='primers',part='',label=f'Score primers · {bank_name} stereo',file=target.name,sha256=digest(target),offsetSeconds=0))
    manifest_path = DEST / 'manifest.json'
    manifest = json.loads(manifest_path.read_text())
    manifest['tracks'] = [t for t in manifest['tracks'] if t['id'] != track_id] + [track]
    temporary = DEST / 'manifest.primer-pending.json'
    temporary.write_text(json.dumps(manifest,indent=2)+'\n')
    temporary.chmod(0o600)
    temporary.replace(manifest_path)
    report = dict(monitorTerminalPeakMs=monitor_peaks, peakTarget='written Light Chorus note onset', attackCount=len(plan['attacks']),durationSeconds=duration,bank=bank_name,sourceHashes=plan['sourceHashes'],phoneEligible=False,pan='audience: soprano left, alto right, tenor/bass center',file=track['file'],sha256=track['sha256'])
    (DEST / f'primer-monitor-{bank_name.lower()}-report.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report,indent=2))


def main():
    render('Dry')
    render('Normal')


if __name__ == '__main__':
    import sys
    for bank_name in (sys.argv[1:] or ["Dry", "Normal"]):
        if bank_name not in ("Dry", "Normal"): raise ValueError("Expected Dry or Normal")
        render(bank_name)
