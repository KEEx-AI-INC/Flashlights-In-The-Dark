#!/usr/bin/env python3
"""Create padded playback derivatives; originals and their complete tails survive.

Terminal-peak proxy: maximum 10 ms RMS at a 1 ms hop in the pre-cutoff
window identified from paired Dry energy loss; Normal includes 80 ms of
immediate release but excludes later reverb peaks. MP3 outputs are decoded and
remeasured, never assumed to preserve padding exactly.
"""
import hashlib,json,shutil,subprocess,tempfile
from pathlib import Path
import numpy as np
ROOT=Path(__file__).resolve().parents[2]
PHONE=ROOT/'Software/Singer-Client/available-sounds/primerTones'
MAC=ROOT/'Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Audio/primerTones'
SOURCE=ROOT/'DAW-Production/Exports/primer-alignment-originals-2026-09-28'
BANK=ROOT/'Software/Singer-Client/assets/primer_banks.json'
OUT=ROOT/'Show-Control/Audio-Trigger-Plans/V36-primer-bank-alignment.json'
def digest(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def pcm(p):return np.frombuffer(subprocess.check_output(['ffmpeg','-v','error','-i',str(p),'-f','f32le','-ac','2','-ar','48000','-']),dtype='<f4').reshape(-1,2)
def envelope(a):
    power=np.mean(a.astype(np.float64)**2,axis=1)
    sums=np.concatenate(([0],np.cumsum(power)))
    return np.sqrt(np.maximum(0,(sums[480:]-sums[:-480])/480))[::48]
def dry_cutoff(a):
    rms=envelope(a)
    # Strongest 50 ms energy decrease, restricted to the original note body.
    values=[rms[i-50:i].mean()-rms[i:i+50].mean() for i in range(500,2400)]
    return int(np.argmax(values))+500

def terminal_peak(a, cutoff_ms, padding_ms=0, normal=False):
    rms=envelope(a)
    # Normal reverb masks cutoff. Use the paired Dry cutoff to exclude later
    # reflected peaks, while retaining its immediate pre-release energy peak.
    low=max(0,cutoff_ms+padding_ms-120)
    high=min(len(rms),cutoff_ms+padding_ms+(80 if normal else 0)+1)
    return int(np.argmax(rms[low:high]))+low

def main():
    SOURCE.mkdir(parents=True,exist_ok=True)
    bank=json.loads(BANK.read_text()); originals={}
    for n in range(1,48):
        for suffix in ('','_dry'):
            name=f'Short{n}{suffix}.mp3';src=SOURCE/name
            if not src.exists():shutil.copy2(PHONE/name,src)
            originals[name]=pcm(src)
    cutoffs={n:dry_cutoff(originals[f'Short{n}_dry.mp3']) for n in range(1,48)}
    def cutoff(name): return cutoffs[int(name.split('_')[0].split('.')[0].replace('Short',''))]
    onsets={name:terminal_peak(a,cutoff(name),normal='_dry' not in name) for name,a in originals.items()}
    common=max(onsets.values())+20
    records={}; output={}
    with tempfile.TemporaryDirectory(prefix='flock-aligned-primers-') as tmp:
        for name,a in originals.items():
            pad=common-onsets[name];dest=Path(tmp)/name
            base_pad = pad
            tried = set()
            best_error = 10000
            for attempt in range(64):
                if pad in tried:
                    pad = next(p for delta in range(1,65) for p in (base_pad-delta,base_pad+delta) if p>=0 and p not in tried)
                tried.add(pad)
                padded=np.concatenate((np.zeros((pad*48,2),dtype=np.float32),a))
                subprocess.run(['ffmpeg','-v','error','-y','-f','f32le','-ar','48000','-ac','2','-i','pipe:0','-c:a','libmp3lame','-b:a','320k',str(dest)],input=padded.astype('<f4').tobytes(),check=True)
                decoded=pcm(dest);measured=terminal_peak(decoded,cutoff(name),pad,normal='_dry' not in name)
                best_error = min(best_error, abs(measured-common))
                if abs(measured-common)<=1:break
                pad+=common-measured
                if pad<0:raise ValueError('Refusing to trim original')
            if abs(measured-common)>1:raise ValueError(f'Alignment did not converge: {name}; target {common}, measured {measured}, best error {best_error}')
            output[name]=dest.read_bytes()
            records[name]={'sourceSha256':digest(SOURCE/name),'sourcePeakMs':onsets[name], 'sourceDryCutoffMs':cutoff(name), 'paddingMs':pad,'measuredPeakMs':measured,'sha256':digest(dest),'durationSeconds':len(decoded)/48000}
        # Publish only after the complete candidate bank passed the decoded check.
        for name,data in output.items():
            (PHONE/name).write_bytes(data);(MAC/name).write_bytes(data)
            bank['assets'][f'available-sounds/primerTones/{name}']=records[name]['sha256']
    samples={}
    for n in range(1,48):
        normal=records[f'Short{n}.mp3'];dry=records[f'Short{n}_dry.mp3']
        # Both terminal peaks target the written note onset, with no extra anticipation.
        offset=-common
        samples[f'Short{n}_dry.mp3']={'normalPeakMs':normal['measuredPeakMs'],'dryPeakMs':dry['measuredPeakMs'],'normalOffsetMs':-normal['measuredPeakMs'],'dryOffsetMs':-dry['measuredPeakMs'],'normalSha256':normal['sha256'],'drySha256':dry['sha256']}
    bank['schemaVersion']=1;bank['durationSeconds']=None;bank['attackLandmarkMs']=common
    bank['maximumDurationSeconds']=max(r['durationSeconds'] for r in records.values())
    BANK.write_text(json.dumps(bank,sort_keys=True,separators=(',',':'))+'\n')
    OUT.write_text(json.dumps({'reference':'Terminal peak on written Light Chorus note onset','method':__doc__,'commonPeakMs':common,'resolutionMs':1,'toleranceMs':1,'samples':samples,'files':records},indent=2)+'\n')
    print('PASS: all 94 decoded playback samples have landmark at',common,'ms +/- 1 ms; originals retained; maximum duration',bank['maximumDurationSeconds'])
if __name__=='__main__':main()
