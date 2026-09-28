#!/usr/bin/env python3
"""Measure a repeatable attack landmark; preserve Normal as the listening reference.

Landmark: first 30 ms sustained above 10% of peak 10 ms RMS (-20 dB).
This aligns measured attacks, not a claim of identical perceived envelopes.
"""
import hashlib, json, subprocess
from pathlib import Path
import numpy as np
ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / 'Show-Control/Audio-Trigger-Plans/V36-primer-bank-alignment.json'
def onset(path):
    data = subprocess.check_output(['ffmpeg','-v','error','-i',str(path),'-f','f32le','-ac','1','-ar','48000','-'])
    a = np.frombuffer(data,dtype='<f4')
    rms = np.sqrt(np.mean(a[:len(a)//480*480].reshape(-1,480)**2,axis=1))
    above = rms >= rms.max()*.1
    for i in range(len(above)-2):
        if all(above[i:i+3]): return i*10
    raise ValueError(f'No sustained attack: {path.name}')
def main():
    if OUT.exists() and "files" in json.loads(OUT.read_text()):
        raise RuntimeError("Use align_primer_sample_attacks.py; common-onset playback derivatives are active.")
    base=ROOT/'Software/Singer-Client/available-sounds/primerTones'
    samples={}
    for n in range(1,48):
        normal=base/f'Short{n}.mp3';dry=base/f'Short{n}_dry.mp3'
        a,b=onset(normal),onset(dry)
        samples[dry.name]={'normalOnsetMs':a,'dryOnsetMs':b,'dryOffsetMs':a-b,
          'normalSha256':hashlib.sha256(normal.read_bytes()).hexdigest(),'drySha256':hashlib.sha256(dry.read_bytes()).hexdigest()}
    OUT.write_text(json.dumps({'reference':'Normal','method':'first 30 ms sustained above 10% of peak 10 ms RMS','samples':samples},indent=2)+'\n')
    print('Measured',len(samples),'pairs; Dry offsets',min(x['dryOffsetMs'] for x in samples.values()),max(x['dryOffsetMs'] for x in samples.values()),'ms')
if __name__=='__main__':main()
