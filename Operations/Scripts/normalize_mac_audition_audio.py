#!/usr/bin/env python3
"""Peak-normalize local audition derivatives; preserve sources and mix dynamics."""
import concurrent.futures
import json
import math
import subprocess
from prepare_mac_audition_audio import DEST, digest


def measure(path):
    result = subprocess.run(['ffmpeg', '-nostdin', '-hide_banner', '-i', str(path),
        '-af', 'loudnorm=print_format=json', '-f', 'null', '-'],
        capture_output=True, text=True, check=True)
    return json.JSONDecoder().raw_decode(result.stderr[result.stderr.rfind('{'):])[0]


def normalize(track):
    source = DEST / track['file']
    if digest(source) != track['sha256']:
        raise ValueError(f"Hash mismatch: {track['id']}")
    if track.get('normalization', {}).get('targetTruePeakDBTP') == -1:
        return track
    before = measure(source)
    peak = float(before['input_tp'])
    if not math.isfinite(peak):
        raise ValueError(f"No finite peak: {track['id']}")
    target = DEST / f"normalized-v1-{track['id']}.m4a"
    temporary = target.with_suffix('.pending.m4a')
    # A single constant normalization gain: no compression, limiter or auto-mix.
    subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-y', '-i', str(source),
        '-map', '0:a:0', '-vn', '-af', f'volume={-1-peak:.4f}dB',
        '-c:a', 'alac', str(temporary)], check=True)
    after = measure(temporary)
    if abs(float(after['input_tp']) + 1) > .06:
        raise ValueError(f"Normalized peak outside tolerance: {track['id']}")
    temporary.chmod(0o600)
    temporary.replace(target)
    print(f"{track['id']}: {peak:.2f} -> {after['input_tp']} dBTP", flush=True)
    return dict(track, file=target.name, sha256=digest(target), normalization=dict(
        method='constant true-peak normalization; no dynamics processing',
        targetTruePeakDBTP=-1, originalFile=source.name, originalSHA256=track['sha256'],
        before=before, after=after))


def main():
    path = DEST / 'manifest.json'
    original = path.read_bytes()
    manifest = json.loads(original)
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        manifest['tracks'] = list(pool.map(normalize, manifest['tracks']))
    backup = DEST / 'manifest.before-normalization.json'
    if not backup.exists():
        backup.write_bytes(original)
        backup.chmod(0o600)
    temporary = DEST / 'manifest.pending.json'
    temporary.write_text(json.dumps(manifest, indent=2)+'\n')
    temporary.chmod(0o600)
    temporary.replace(path)
    print('Validated and activated all normalized audition tracks.')


if __name__ == '__main__':
    main()
