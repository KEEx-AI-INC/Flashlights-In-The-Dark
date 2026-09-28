#!/usr/bin/env python3
"""Install local-only review audio, never phone-package audio or approvals."""
import hashlib
import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEST = Path.home() / 'Library/Containers/KEEx.AI.FlashlightsInTheDark/Data/Library/Application Support/FlashlightsMacAudition'
MASTER = ROOT / 'DAW-Production/Logic-Working/Flashlights-in-the-Dark_V36_Production-Design_Working-Master_2026-09-21_r1.logicx/Media/Audio Files'
REVIEW = ROOT / 'Visual-Production/Demos/V36-Expanded-Light-Show-2026-09-09-r1'


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def main():
    DEST.mkdir(parents=True, exist_ok=True, mode=0o700)
    alignment = json.loads((REVIEW / 'Source-Audit/Final-Alignment/audio_alignment.json').read_text())
    strings = json.loads((REVIEW / 'Source-Audit/strings_features.json').read_text())['alignment']
    reference = alignment['currentAudio']
    items = [dict(id='reference', kind='reference', part='', label='September 9 full reference mix',
                  source=Path(reference['path']), expected=reference['sha256'], offsetSeconds=0.0),
             dict(id='strings', kind='strings', part='', label='Liquid Strings isolated render',
                  source=Path(strings['sourceAudio']['path']), expected=strings['sourceAudioSha256'], offsetSeconds=strings['audioOffsetSec'])]
    vocal_sources = [('soprano_shadow','SopranoShadow_1.wav'), ('alto_shadow','AltoShadow_1.wav'),
                     ('baritone_shadow','BaritoneShadow_1.wav'), ('soprano_l1','SopranoLight1.wav'),
                     ('soprano_l2','SopranoLight2.wav'), ('alto_l1','AltoLight1.wav'),
                     ('alto_l2','AltoLight2.wav'), ('tenor_l','TenorLight.wav'), ('bass_l','BassLight.wav')]
    # Native Logic region placement observed in the September 7 working master:
    # bar 4, beat 3, division 3, tick 91; 102 BPM, 960 ticks/quarter.
    placement = (12 + 2 + 0.5 + 91 / 960) * 60 / 102
    for part, filename in vocal_sources:
        items.append(dict(id=part, kind='vocal', part=part, label=part.replace('_',' '), source=MASTER / filename, offsetSeconds=placement))
    records = []
    for item in items:
        source = item.pop('source')
        source_hash = digest(source)
        if item.pop('expected', source_hash) != source_hash:
            raise ValueError(f'Audio source hash mismatch: {source.name}')
        target = DEST / f"{item['id']}.m4a"
        # Deterministic derivatives may be rebuilt; the original is never changed.
        subprocess.run(['ffmpeg','-v','error','-nostdin','-y','-i',str(source),'-map','0:a:0','-vn','-c:a','aac','-b:a','256k','-ar','48000',str(target)],check=True)
        subprocess.run(['ffmpeg','-v','error','-xerror','-i',str(target),'-f','null','-'],check=True)
        target.chmod(0o600)
        records.append(dict(item, file=target.name, sha256=digest(target), sourceSHA256=source_hash))
        print('Prepared', item['id'], flush=True)
    manifest = dict(version=1, phoneEligible=False, tracks=records,
                    vocalPlacementEvidence='Logic bar 4 beat 3 division 3 tick 91, 102 BPM; individual vocal alignment still needs listening acceptance',
                    limitations='Full reference contains vocals, strings and historical primers. Layered audition excludes the full reference to prevent doubling; clean electronics and new short primers remain pending.')
    path = DEST / 'manifest.json'
    path.write_text(json.dumps(manifest,indent=2)+'\n')
    path.chmod(0o600)
    print(path)
    from prepare_mac_metronome import main as prepare_metronome
    prepare_metronome()
    from normalize_mac_audition_audio import main as normalize_audio
    normalize_audio()
    from render_mac_primer_monitor import main as render_primers
    render_primers()


if __name__ == '__main__':
    main()
