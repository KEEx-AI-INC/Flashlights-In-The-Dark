#!/usr/bin/env python3
"""Reproducible source evidence for the expanded V36 review, never runtime data.

Audio comparisons are numerical landmark evidence, not a claim of listening.
All outputs are explicit, non-overwriting review-directory artifacts.
"""
from __future__ import annotations

import argparse
import bisect
from collections import Counter, defaultdict, deque
from fractions import Fraction
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import xml.etree.ElementTree as ET

import numpy as np
from scipy import signal


ROOT = Path(__file__).resolve().parents[2]
DEFAULT_OUTPUT = ROOT / 'Visual-Production/Demos/V36-Expanded-Light-Show-2026-09-09-r1/Source-Audit'
OLD_SCORE = ROOT / 'Engraving/Scores/FlashlightsInTheDark_v36_FinaleExport_2026-08-29.musicxml'
OLD_VIDEO = ROOT / 'Visual-Production/Demos/V36-Minimum-Viable-Draft-2026-09-01/FlashlightsInTheDark_v36_MinimumViableLightShowDraft_2026-09-01.mp4'
NEW_AUDIO = Path('/Users/JDNelson/Documents/FlashlightsInTheDark-MockupFall2026_PrimerTones_Cantamus_VocalAux_2026-09-09_r2_01.wav')
OLD_ORIGIN = 9.559058823529


def digest(path):
    result = hashlib.sha256()
    with Path(path).open('rb') as source:
        for chunk in iter(lambda: source.read(2**20), b''):
            result.update(chunk)
    return result.hexdigest()


def metadata(path):
    probe = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-show_format', '-show_streams', '-of', 'json', str(path)]))
    tags=probe['format'].get('tags',{})
    return {'path': str(Path(path).resolve()), 'sha256': digest(path), 'durationSec': float(probe['format']['duration']),'originMetadata':{key:tags[key] for key in ('time_reference','encoded_by','date','creation_time') if key in tags}, 'streams': [{key: stream.get(key) for key in ('codec_name', 'sample_rate', 'channels', 'duration', 'start_time') if key in stream} for stream in probe['streams'] if stream.get('codec_type') == 'audio']}


def decode(path, rate=12000):
    raw = subprocess.check_output(['ffmpeg', '-v', 'error', '-i', str(path), '-map', '0:a:0', '-ac', '1', '-ar', str(rate), '-f', 'f32le', '-'])
    return np.frombuffer(raw, dtype='<f4').astype(np.float64)


def normalized_correlation(template, candidates):
    """Pearson correlation of one vector against every same-size valid window."""
    template = template - template.mean()
    size = len(template)
    numerator = signal.correlate(candidates, template, mode='valid', method='fft')
    cumulative = np.r_[0, np.cumsum(candidates)]
    cumulative_square = np.r_[0, np.cumsum(candidates * candidates)]
    sums = cumulative[size:] - cumulative[:-size]
    variance = cumulative_square[size:] - cumulative_square[:-size] - sums * sums / size
    denominator = np.sqrt(np.maximum(variance, 0) * np.dot(template, template))
    return np.divide(numerator, denominator, out=np.zeros_like(numerator), where=denominator > 1e-12)


def spectral_features(audio, rate=12000, hop=120):
    frequency, times, spectrum = signal.stft(audio, rate, nperseg=512, noverlap=512-hop, boundary='zeros')
    bands = np.geomspace(75, 5000, 33)
    selections = [(frequency >= left) & (frequency < right) for left, right in zip(bands[:-1], bands[1:])]
    energy = np.stack([np.sqrt(np.mean(np.abs(spectrum[mask])**2, axis=0)) for mask in selections if np.any(mask)])
    log_energy = np.log1p(energy * 10000)
    # Whiten each frequency band over time to reduce changes in mix balance.
    mean = log_energy.mean(axis=1, keepdims=True)
    scale = np.maximum(log_energy.std(axis=1, keepdims=True), 0.15)
    return times, (log_energy - mean) / scale


def align_audio(old_path, new_path, output, max_lag=8):
    rate = 12000
    old_meta, new_meta = metadata(old_path), metadata(new_path)
    old, new = decode(old_path, rate), decode(new_path, rate)
    old_times, old_spectrum = spectral_features(old, rate)
    new_times, new_spectrum = spectral_features(new, rate)
    checkpoints = [18, 42, 75, 110, 145, 180, 215, 245, 275, 305, 335, 365, 395, 422]
    records = []
    for center in checkpoints:
        start, end = center-6, center+6
        search_start = max(0, start-max_lag)
        search_end = min(len(new)/rate, end+max_lag)
        template = old[round(start*rate):round(end*rate)]
        candidates = new[round(search_start*rate):round(search_end*rate)]
        correlation = normalized_correlation(template, candidates)
        index = int(np.argmax(np.abs(correlation)))
        wave_lag = search_start+index/rate-start
        old_indices = (old_times >= start) & (old_times < end)
        new_first = int(round(search_start*100))
        new_last = int(round(search_end*100))
        spec_template = old_spectrum[:, old_indices]
        spec_candidate = new_spectrum[:, new_first:new_last]
        band_correlations = np.stack([normalized_correlation(a, b) for a, b in zip(spec_template, spec_candidate)])
        spectrum_correlation = np.mean(band_correlations, axis=0)
        spec_index = int(np.argmax(spectrum_correlation))
        spec_lag = new_first/100+spec_index/100-start
        exclusion = np.abs(np.arange(len(spectrum_correlation))-spec_index) > 25
        runner_up = float(np.max(spectrum_correlation[exclusion])) if np.any(exclusion) else None
        onset_template = np.mean(np.maximum(np.diff(spec_template,axis=1),0),axis=0)
        onset_candidate = np.mean(np.maximum(np.diff(spec_candidate,axis=1),0),axis=0)
        onset_correlation = normalized_correlation(onset_template,onset_candidate)
        onset_index = int(np.argmax(onset_correlation))
        onset_lag = new_first/100+onset_index/100-start
        records.append({'referenceWindowStartSec': start, 'referenceWindowEndSec': end, 'waveformLagSec': round(wave_lag, 6), 'waveformCorrelation': round(float(correlation[index]), 6), 'spectralLagSec': round(spec_lag, 6), 'spectralCorrelation': round(float(spectrum_correlation[spec_index]), 6), 'spectralMarginBeyond250ms': round(float(spectrum_correlation[spec_index])-runner_up, 6), 'onsetLagSec':round(onset_lag,6),'onsetCorrelation':round(float(onset_correlation[onset_index]),6),'agreementSec': round(abs(wave_lag-spec_lag), 6)})
    strong = [item for item in records if item['spectralCorrelation'] >= 0.2 and item['spectralMarginBeyond250ms'] >= 0.05]
    lags = np.array([item['spectralLagSec'] for item in strong])
    centers = np.array([(item['referenceWindowStartSec']+item['referenceWindowEndSec'])/2 for item in strong])
    wave_confirmations = [item for item in strong if abs(item['waveformCorrelation']) >=0.18 and item['agreementSec']<=0.035]
    accepted = len(strong) >= 8 and len(wave_confirmations)>=4 and (centers.max()-centers.min()) >= 350 and np.ptp(lags) <= 0.06 if len(strong) else False
    offset = float(np.median(lags)) if len(strong) else None
    slope = float(np.polyfit(centers, lags, 1)[0]) if len(strong)>1 else None
    uncertainty = max(0.05,float(np.max(np.abs(lags-offset)))+0.01) if accepted else None
    # Mixed instruments and changed processing limit sub-frame offset precision.
    # Retain the documented clock when zero is inside the measured uncertainty.
    applied_offset = 0.0 if accepted and abs(offset)<=uncertainty else offset
    result = {'schemaVersion': 1, 'kind': 'numerical-multi-landmark-audio-alignment', 'referenceAudio': old_meta, 'currentAudio': new_meta, 'verified': bool(accepted), 'verificationResolutionSec':0.1,'referenceScoreOriginSec': OLD_ORIGIN, 'offsetSec': applied_offset,'measuredMedianLagSec':offset, 'currentScoreOriginSec': OLD_ORIGIN+applied_offset if accepted else None, 'landmarkSpreadSec': float(np.ptp(lags)) if len(lags) else None, 'fittedDriftSecPerSecond': slope, 'strongCheckpointCount': len(strong),'waveformConfirmations':len(wave_confirmations), 'uncertaintySec': uncertainty, 'acceptanceRule': 'Changed mix: at least eight unique spectral landmarks (mean r>=0.2, peak margin>=0.05 outside250ms), spanning350sec, all lags within60ms; at least four corroborating waveform peaks withabs r>=0.18 within35ms. This verifies100ms review resolution, not sample accuracy.', 'limits': ['This verifies common recorded material between the accepted previous review and the new bounce, not individual vocal performance timing.', 'The prior score-to-audio binding remains a provenance dependency; fresh notation semantic comparison is recorded separately.', 'Zero offset is retained when inside the measured50ms-or-greater uncertainty; broad decay tails are not treated as landmarks.', 'No listening claim is made by waveform/spectral analysis.'], 'checkpoints': records}
    save(output/'audio_alignment.json', result)
    print(json.dumps(result, indent=2))
    return result


def save(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    rendered = json.dumps(value, indent=2)+'\n'
    if path.exists():
        if path.read_text()==rendered:
            return
        raise FileExistsError(f'Review output already exists: {path}')
    path.write_text(rendered)


def score_inventory(path):
    import build_v36_light_chorus_note_activity as source
    import render_v36_light_chorus_review_video as timeline
    tree = ET.parse(path).getroot()
    parts = {part.attrib['id']: part for part in tree.findall('part')}
    measures = source._build_measure_map(parts['P1'])
    inventory = {}
    for part_id, part in parts.items():
        measure_map = source._build_measure_map(part)
        notes, stats = source._extract_part_notes(part, measure_map)
        signature = [(n.measure_number, n.voice, str(n.local_start), str(n.duration), n.pitch, n.midi, n.tie_start, n.tie_stop, n.cue) for n in notes]
        inventory[part_id] = {'noteheads': len(notes), 'measures': len(measure_map), 'measureGrid': [(m.number, str(m.start), str(m.duration), m.beats, m.beat_type) for m in measure_map], 'notes': signature, 'stats': stats}
    tempo_measures = tuple(timeline.Measure(m.ordinal,m.token,m.number,m.start,m.duration,m.beats,m.beat_type) for m in measures)
    tempo = timeline._load_tempo_map(path, tempo_measures)
    words = []
    for part_id, part in parts.items():
        for measure in part.findall('measure'):
            for direction in measure.findall('direction'):
                for element in direction.findall('.//words'):
                    words.append({'partId': part_id, 'measure': measure.attrib.get('number'), 'words': ''.join(element.itertext())})
    return {'path': str(Path(path).resolve()), 'sha256': digest(path), 'partNames': source._part_names(tree), 'tempoMap': [{'quarter':str(event.start_quarter), 'quarterBpm':str(event.quarter_bpm)} for event in tempo], 'parts': inventory, 'directions': words}


def compare_scores(fresh, old, output):
    previous, current = score_inventory(old), score_inventory(fresh)
    differences = {}
    for part_id in sorted(set(previous['parts']) | set(current['parts'])):
        before, after = previous['parts'].get(part_id, {}), current['parts'].get(part_id, {})
        before_notes, after_notes = Counter(before.get('notes', [])), Counter(after.get('notes', []))
        differences[part_id] = {'beforeNoteheads':before.get('noteheads'), 'freshNoteheads':after.get('noteheads'), 'gridEqual':before.get('measureGrid') == after.get('measureGrid'), 'notesEqual':before_notes == after_notes, 'removedNotes': list((before_notes-after_notes).elements()), 'addedNotes':list((after_notes-before_notes).elements())}
    verified = previous['tempoMap']==current['tempoMap'] and all(d['gridEqual'] and d['notesEqual'] for d in differences.values())
    result = {'schemaVersion':1, 'kind':'fresh-Finale-export-semantic-comparison', 'verified':verified, 'reference':{k:v for k,v in previous.items() if k!='parts'}, 'fresh':{k:v for k,v in current.items() if k!='parts'}, 'tempoEqual':previous['tempoMap']==current['tempoMap'], 'differences':differences, 'limits':['Notation note/rest timing, voices, pitches, cue flags, ties, meter and tempo are compared; visual engraving and lyric changes are not treated as timing changes.']}
    save(output/'fresh_score_comparison.json', result)
    print(json.dumps(result, indent=2))
    return result


def read_midi(path, default_bpm=102):
    """Keep exported MIDI's tempo clock; offsets must be separately evidenced."""
    import mido
    midi = mido.MidiFile(path)
    tempo = mido.bpm2tempo(default_bpm)
    seconds, tick = 0.0, 0
    held = defaultdict(deque)
    notes, tempos, names, instruments, meters, offsets, unmatched = [], [], [], [], [], [], []
    for message in mido.merge_tracks(midi.tracks):
        seconds += mido.tick2second(message.time,midi.ticks_per_beat,tempo)
        tick += message.time
        if message.type=='set_tempo':
            tempo = message.tempo
            tempos.append({'tick':tick,'timeSec':seconds,'microsecondsPerQuarter':tempo,'quarterBpm':mido.tempo2bpm(tempo)})
        elif message.type=='track_name':
            names.append(message.name)
        elif message.type=='instrument_name':
            instruments.append(message.name)
        elif message.type=='time_signature':
            meters.append({'tick':tick,'numerator':message.numerator,'denominator':message.denominator})
        elif message.type=='smpte_offset':
            offsets.append({'tick':tick,'hours':message.hours,'minutes':message.minutes,'seconds':message.seconds,'frames':message.frames,'subFrames':message.sub_frames,'frameRate':message.frame_rate,'absoluteTimeSec':message.hours*3600+message.minutes*60+message.seconds+(message.frames+message.sub_frames/100)/message.frame_rate})
        elif message.type=='note_on' and message.velocity>0:
            held[(message.channel,message.note)].append((seconds,tick,message.velocity))
        elif message.type=='note_off' or (message.type=='note_on' and message.velocity==0):
            key = (message.channel,message.note)
            if not held[key]:
                unmatched.append({'kind':'unmatched-off','tick':tick,'channel':message.channel,'pitch':message.note})
                continue
            start,start_tick,velocity=held[key].popleft()
            notes.append({'startSec':start,'endSec':seconds,'startTick':start_tick,'endTick':tick,'pitch':message.note,'velocity':velocity,'channel':message.channel})
    for (channel,pitch),starts in held.items():
        unmatched.extend({'kind':'unmatched-on','startSec':start,'tick':start_tick,'channel':channel,'pitch':pitch} for start,start_tick,velocity in starts)
    if unmatched:
        raise ValueError(f'MIDI note pairing incomplete: {unmatched[:10]}')
    if not notes:
        raise ValueError('MIDI has no paired notes')
    notes.sort(key=lambda n:(n['startSec'],n['pitch'],n['endSec']))
    return {'path':str(Path(path).resolve()),'sha256':digest(path),'type':midi.type,'ticksPerBeat':midi.ticks_per_beat,'trackNames':names,'instrumentNames':instruments,'smpteOffsets':offsets,'meterMap':meters,'tempoMap':tempos,'fallbackBpmOnlyWhenNoTempo':default_bpm,'durationSec':seconds,'noteCount':len(notes),'firstNoteSec':notes[0]['startSec'],'lastNoteEndSec':max(n['endSec'] for n in notes),'notes':notes}


def percentile_normalize(values, percentile=95):
    nonzero = np.asarray(values)[np.asarray(values)>0]
    normalizer = float(np.percentile(nonzero,percentile)) if len(nonzero) else 1.0
    return np.clip(np.asarray(values)/max(normalizer,1e-12),0,1),normalizer


def verify_strings_placement(midi_path,audio_path,bounce_path,output):
    midi=read_midi(midi_path)
    isolated,bounce=metadata(audio_path),metadata(bounce_path)
    def bwf_origin(meta):
        reference=meta['originMetadata'].get('time_reference')
        if reference is None:
            raise ValueError(f"Missing BWF origin in {meta['path']}")
        return float(reference)/int(meta['streams'][0]['sample_rate'])
    offsets=[item for item in midi['smpteOffsets'] if item['tick']==0]
    if len(offsets)!=1:
        raise ValueError('MIDI must contain one tick-zero SMPTE origin')
    bounce_origin=bwf_origin(bounce)
    midi_offset=offsets[0]['absoluteTimeSec']-bounce_origin
    audio_offset=bwf_origin(isolated)-bounce_origin
    audio=decode(audio_path,12000)
    blocks=audio[:len(audio)//120*120].reshape(-1,120)
    block_rms=np.sqrt(np.mean(blocks*blocks,axis=1))
    threshold=max(1e-6,float(np.max(block_rms))*1e-4)
    nonzero=np.flatnonzero(block_rms>threshold)
    if not len(nonzero):
        raise ValueError('Isolated audio is silent')
    audio_first=float(nonzero[0])/100+audio_offset
    midi_first=midi['firstNoteSec']+midi_offset
    first_difference=audio_first-midi_first
    verified=-0.1<=first_difference<=0.5
    result={'schemaVersion':1,'verified':verified,'sourceMidiSha256':midi['sha256'],'sourceAudioSha256':isolated['sha256'],'targetBounceSha256':bounce['sha256'],'midiOffsetSec':midi_offset,'audioOffsetSec':audio_offset,'method':'Matched exported MIDI SMPTE tick-zero origin and isolated/current-bounce Broadcast-Wave time_reference; corroborated isolated first audible10msRMS onset against first exported note. Root separately verified Logic region start1,end185,tempo102.','uncertaintySec':max(0.01,abs(first_difference)),'midiSmpteOriginSec':offsets[0]['absoluteTimeSec'],'isolatedBwfOriginSec':bwf_origin(isolated),'bounceBwfOriginSec':bounce_origin,'firstMidiNoteBounceSec':midi_first,'firstAudioAboveThresholdBounceSec':audio_first,'onsetThresholdRms':threshold,'firstOnsetDifferenceSec':first_difference,'sourceMidi':{key:value for key,value in midi.items() if key!='notes'},'sourceAudio':isolated,'targetBounce':bounce,'limits':['MIDI tempo is the constant102 BPM Logic project clock, distinct from the V36 score meter/tempo map.','Audio onset lag includes the instrument attack and processing; BWF/SMPTE metadata establishes file placement.','Exported MIDI contains287 paired audible notes;308events observed in Logic may include muted notes, whose total has not been independently counted.']}
    save(output/'liquid_strings_placement.json',result)
    print(json.dumps(result,indent=2))
    return result


def strings_features(midi_path,audio_path,placement_path,output,duration=441.844458):
    """Extract descriptive strings features on the shared review sample grid.

    Placement evidence must establish both file origins against the bounce;
    MIDI's bar numbers by themselves are deliberately insufficient.
    """
    midi=read_midi(midi_path)
    audio_meta=metadata(audio_path)
    placement=json.loads(placement_path.read_text())
    if not placement.get('verified'):
        raise ValueError('Strings placement evidence is not verified')
    for key in ('midiOffsetSec','audioOffsetSec','method','uncertaintySec'):
        if key not in placement:
            raise ValueError(f'Missing placement evidence key: {key}')
    midi_offset,audio_offset=placement['midiOffsetSec'],placement['audioOffsetSec']
    if placement.get('sourceMidiSha256')!=midi['sha256'] or placement.get('sourceAudioSha256')!=audio_meta['sha256']:
        raise ValueError('Placement evidence checksum does not match actual files')
    notes=[dict(note,startSec=note['startSec']+midi_offset,endSec=note['endSec']+midi_offset) for note in midi['notes']]
    times=np.arange(int(np.ceil(duration*10)))/10
    counts=np.zeros(len(times))
    register=np.zeros(len(times))
    onsets=np.zeros(len(times))
    pitches=np.array([note['pitch'] for note in notes])
    starts=np.array([note['startSec'] for note in notes])
    ends=np.array([note['endSec'] for note in notes])
    for index,time in enumerate(times):
        active=(starts < time+0.1) & (ends > time)
        counts[index]=np.count_nonzero(active)
        register[index]=np.ptp(pitches[active]) if np.any(active) else 0
        onsets[index]=np.count_nonzero((starts>=time-0.5)&(starts<time+0.5))
    audio=decode(audio_path,12000)
    rms=np.zeros(len(times))
    for index,time in enumerate(times):
        begin,end=round((time-audio_offset)*12000),round((time+0.1-audio_offset)*12000)
        if end>0 and begin<len(audio):
            chunk=audio[max(0,begin):min(len(audio),end)]
            rms[index]=np.sqrt(np.mean(chunk*chunk)) if len(chunk) else 0
    # One second sustained energy; attack activity is represented separately.
    smooth_energy=np.sqrt(np.convolve(rms*rms,np.ones(10)/10,mode='same'))
    energy_norm,energy_scale=percentile_normalize(smooth_energy)
    note_norm,note_scale=percentile_normalize(counts)
    register_norm,register_scale=percentile_normalize(register)
    onset_norm,onset_scale=percentile_normalize(onsets)
    accumulation=0.35*note_norm+0.2*register_norm+0.25*onset_norm+0.2*energy_norm
    accumulation=np.convolve(accumulation,np.ones(10)/10,mode='same')
    growth=np.maximum(0,accumulation-np.r_[np.zeros(20),accumulation[:-20]])
    rise_norm,rise_scale=percentile_normalize(growth)
    # Reject isolated peaks: selected spans must sustain texture for >=1sec.
    peaks,_=signal.find_peaks(accumulation,height=0.5,prominence=0.12,distance=40)
    accumulations=[]
    for peak in peaks:
        threshold=max(0.3,float(accumulation[peak])*0.7)
        first,last=int(peak),int(peak)
        while first>0 and accumulation[first-1]>=threshold:
            first-=1
        while last+1<len(times) and accumulation[last+1]>=threshold:
            last+=1
        if last-first<10:
            continue
        accumulations.append({'startSec':float(times[first]),'endSec':round(float(times[last])+0.1,1),'peakSec':float(times[peak]),'peakAccumulationNorm':round(float(accumulation[peak]),6),'maxActiveNotes':int(np.max(counts[first:last+1])),'maxRegisterSemitones':int(np.max(register[first:last+1])),'peakOnsetsPerSecond':int(np.max(onsets[first:last+1])),'evidence':'Paired MIDI activity/register/attack density and isolated post-instrument audio energy, temporally aligned by attached evidence.'})
    features=[{'timeSec':round(float(time),1),'activeNotes':int(counts[index]),'registerSemitones':int(register[index]),'onsetsPerSecond':int(onsets[index]),'rms':round(float(rms[index]),8),'energyNorm':round(float(energy_norm[index]),6),'onsetNorm':round(float(onset_norm[index]),6),'riseNorm':round(float(rise_norm[index]),6),'accumulationNorm':round(float(accumulation[index]),6)} for index,time in enumerate(times)]
    result={'schemaVersion':1,'kind':'Liquid Strings descriptive composition features','verified':True,'runtimeEligible':False,'sourceMidi':{key:value for key,value in midi.items() if key!='notes'},'sourceAudio':audio_meta,'timeReference':'bounce seconds','alignment':placement,'sampleStepSec':0.1,'durationSec':duration,'normalization':{'percentile':95,'activeNotesScale':note_scale,'registerSemitonesScale':register_scale,'onsetsPerSecondScale':onset_scale,'rmsScale':energy_scale,'riseScale':rise_scale},'accumulationFormula':'1sec smoothed weighted sum:0.35 MIDI active notes+0.20 register span+0.25 onset density+0.20 isolated audio energy; each normalized by nonzero95th percentile.','accumulations':accumulations,'features':features,'limits':['Features describe electronic activity; lighting remains composed and subject to blackout and note-gating rules.','Audio energy is numerical measurement; this artifact does not assert human audition.']}
    save(output/'strings_features.json',result)
    save(output/'liquid_strings_midi_inventory_verified.json',midi)
    print(json.dumps({key:value for key,value in result.items() if key!='features'},indent=2))
    return result


def independent_score_gates(score_path,origin):
    """Read MusicXML cursors directly; do not use the lighting generator gates."""
    tree=ET.parse(score_path).getroot()
    parts=tree.findall('part')
    grids,raw,tempos={},defaultdict(list),[]
    mapping={('P1','1'):'soprano_s',('P2','1'):'alto_s',('P3','1'):'baritone_s',('P3','2'):'baritone_s',('P4','1'):'soprano_l1',('P4','3'):'soprano_l1',('P4','2'):'soprano_l2',('P5','1'):'alto_l1',('P5','2'):'alto_l2',('P6','1'):'tenor_l',('P6','2'):'bass_l'}
    noteheads=0
    for part in parts:
        part_id=part.attrib['id']
        cumulative,divisions=Fraction(0),Fraction(1)
        beats,beat_type=4,4
        grid=[]
        for measure in part.findall('measure'):
            meter=measure.find('./attributes/time')
            if meter is not None:
                beats=sum(int(x) for x in meter.findtext('beats').split('+'))
                beat_type=int(meter.findtext('beat-type'))
            span=Fraction(4*beats,beat_type)
            grid.append({'measure':int(measure.attrib['number']),'start':cumulative,'duration':span,'beats':beats,'beatType':beat_type})
            cursor,previous=Fraction(0),Fraction(0)
            for item in measure:
                if item.tag=='attributes' and item.find('divisions') is not None:
                    divisions=Fraction(item.findtext('divisions'))
                elif item.tag=='backup':
                    cursor-=Fraction(item.findtext('duration'))/divisions
                elif item.tag=='forward':
                    cursor+=Fraction(item.findtext('duration'))/divisions
                elif item.tag=='note':
                    if item.find('grace') is not None:
                        continue
                    duration=Fraction(item.findtext('duration','0'))/divisions
                    if item.find('chord') is None:
                        previous=cursor
                        cursor+=duration
                    onset=previous
                    if item.find('pitch') is not None and duration>0:
                        voice=item.findtext('voice','1')
                        if (part_id,voice) not in mapping:
                            raise ValueError(f'Unmapped fresh-score pitched voice:{part_id}v{voice}')
                        raw[mapping[(part_id,voice)]].append((cumulative+onset,cumulative+onset+duration))
                        noteheads+=1
                elif item.tag in ('direction','sound') and part_id=='P1':
                    sounds=[item] if item.tag=='sound' else item.findall('sound')
                    for sound in sounds:
                        if 'tempo' in sound.attrib:
                            offset=Fraction(item.findtext('offset','0'))/divisions if item.tag=='direction' else 0
                            tempos.append((cumulative+cursor+offset,Fraction(sound.attrib['tempo'])))
            cumulative+=span
        grids[part_id]=grid
    grid=grids['P1']
    if len(grid)!=141 or any(other!=grid for other in grids.values()):
        raise ValueError('Fresh-score part measure grids differ')
    tempos=sorted(set(tempos))
    if tempos!=[(Fraction(0),Fraction(102)),(Fraction(116),Fraction(72))]:
        raise ValueError(f'Unexpected fresh-score tempo map:{tempos}')
    def elapsed(quarter):
        result=Fraction(0)
        for index,(start,bpm) in enumerate(tempos):
            if quarter<=start:
                break
            stop=tempos[index+1][0] if index+1<len(tempos) else quarter
            result+=(min(quarter,stop)-start)*60/bpm
        return result
    def coordinate(measure,beat=1,quarter_in_measure=None):
        m=grid[measure-1]
        local=Fraction(quarter_in_measure) if quarter_in_measure is not None else (Fraction(beat)-1)*4/m['beatType']
        return origin+elapsed(m['start']+local)
    gates={}
    for lane,intervals in raw.items():
        merged=[]
        for a,b in sorted(intervals):
            if merged and a<=merged[-1][1]:
                merged[-1]=(merged[-1][0],max(b,merged[-1][1]))
            else:
                merged.append((a,b))
        gates[lane]=[(origin+elapsed(a),origin+elapsed(b)) for a,b in merged]
    return gates,grid,tempos,coordinate,elapsed,noteheads


def independent_acceptance(states_path,midi_path,fresh_score,topology_path,output):
    """Exhaustively compare serialized phones and SMF to independent source math."""
    import mido
    states=json.loads(states_path.read_text())
    topology=json.loads(topology_path.read_text())
    origin=Fraction(str(states['scoreOriginSeconds']))
    if origin!=Fraction(str(OLD_ORIGIN)):
        raise ValueError('States do not use the verified score origin')
    gates,grid,tempos,coordinate,elapsed,noteheads=independent_score_gates(fresh_score,origin)
    failures=[]
    def require(value,message):
        if not value:
            failures.append(message)
    duration=Fraction('441.844458')
    require(states['fps']==10 and states['frameCount']==4419,'10Hz/4419frame contract')
    require(Fraction(str(states['durationSeconds']))==duration,'Exact audio duration')
    expected_blackouts=[('opening-silence',coordinate(2),coordinate(7)),('middle-silence',coordinate(21,3),coordinate(25,3)),('after-interlude',coordinate(91),coordinate(97)),('m104-route-handoff',coordinate(104),coordinate(104,quarter_in_measure=1))]
    exceptions=[('opening',coordinate(2)-6,coordinate(2)),('electronic',coordinate(80,2),coordinate(91))]
    shadow_map={'soprano_s':'soprano_l1','alto_s':'alto_l1','baritone_s':'bass_l'}
    lane_keys=['soprano_l1','soprano_l2','alto_l1','alto_l2','tenor_l','bass_l']
    lane_labels=['Sop L1','Sop L2','Alto L1','Alto L2','Ten L1','Bass L2']
    endpoints={x['endpointId']:x for x in topology['endpoints']}
    seats={x['position_id']:x for x in topology['seatGeometry']}
    routes={x['homePositionId']:x for x in topology['routes']}
    phones=states['phones']
    require(len(phones)==36 and len({p['endpointId'] for p in phones})==36,'36 unique serialized phones')
    require(set(p['endpointId'] for p in phones)==set(endpoints),'Serialized endpoint set equals topology')
    count=states['frameCount']
    expected_means={lane:np.zeros(count) for lane in lane_keys}
    expected_active={lane:np.zeros(count,dtype=bool) for lane in lane_keys}
    expected_members={lane:np.zeros(count,dtype=int) for lane in lane_keys}
    gate_starts={lane:[a for a,b in intervals] for lane,intervals in gates.items()}
    gate_positive_count=0
    blackout_bins=set()
    for n in range(count):
        start,end=Fraction(n,10),Fraction(n+1,10)
        blackout=any(start<b and end>a for _,a,b in expected_blackouts)
        exception=next((key for key,a,b in exceptions if a<=start and end<=b),None)
        if blackout:
            blackout_bins.add(n)
        for phone in phones:
            endpoint=endpoints[phone['endpointId']]
            require(phone['homePositionId']==endpoint['homePositionId'],f"Phonehome:{phone['endpointId']}")
            require(len(phone['brightness'])==count and len(phone['sparkle'])==count,f"Samplecount:{phone['endpointId']}")
            value=float(phone['brightness'][n]); sparkle=float(phone['sparkle'][n])
            require(np.isfinite(value) and 0<=value<=1 and np.isfinite(sparkle) and 0<=sparkle<=1,f'Brightness/sparklerange:{phone["endpointId"]}@{n}')
            require(value>0 or sparkle==0,f'Sparklewhilephonezero:{phone["endpointId"]}@{n}')
            lane=None; eligible=False
            if endpoint['role']=='reserve':
                require(value==0 and sparkle==0,f'Reservelit:{phone["endpointId"]}@{n}')
            else:
                if exception:
                    raw_lane=seats[endpoint['homePositionId']]['lane_key']
                    lane=shadow_map.get(raw_lane,raw_lane)
                    eligible=not blackout
                else:
                    phase='beforeM104' if end<=coordinate(104) else 'fromM104' if start>=coordinate(104,quarter_in_measure=1) else None
                    if phase:
                        details=routes[endpoint['homePositionId']]['phases'][phase]
                        if details['artisticallyEligible']:
                            raw_lane=details['laneKey']
                            lane=shadow_map.get(raw_lane,raw_lane)
                            index=bisect.bisect_right(gate_starts[raw_lane],start)-1
                            eligible=not blackout and index>=0 and gates[raw_lane][index][0]<=start and end<=gates[raw_lane][index][1]
                if value>0:
                    gate_positive_count+=1
                    require(eligible,f'Positiveheldbinoutsidefreshscore/exception:{phone["endpointId"]}@{n}')
                if lane:
                    expected_members[lane][n]+=1
                    expected_means[lane][n]+=value
                    expected_active[lane][n] |= value>0
            if blackout:
                require(value==0 and sparkle==0,f'Blackoutemission:{phone["endpointId"]}@{n}')
    for lane in lane_keys:
        expected_means[lane]=np.divide(expected_means[lane],expected_members[lane],out=np.zeros(count),where=expected_members[lane]>0)
    declared={lane['key']:lane for lane in states['inspectionLanes']}
    for lane in lane_keys:
        require(np.allclose(declared[lane]['brightnessMean'],expected_means[lane],atol=5.00001e-6,rtol=0),f'Meanfromactualassignedphones:{lane}')
        require(np.array_equal(declared[lane]['noteActive'],expected_active[lane]),f'Activityfromactualphones:{lane}')
        require(np.array_equal(declared[lane]['memberCount'],expected_members[lane]),f'Assignedphonecount:{lane}')
    midi=mido.MidiFile(midi_path)
    require(midi.type==1 and len(midi.tracks)==6,'Exactly six MIDI tracks')
    midi_tempos=[]
    tick=0
    for message in midi.tracks[0]:
        tick+=message.time
        if message.type=='set_tempo':
            midi_tempos.append((tick,message.tempo))
    require(len(midi_tempos)==2 and midi_tempos[0]==(0,588235),'MIDI tempo source and preroll')
    def midi_seconds(at_tick):
        total=0.0
        for index,(a,tempo) in enumerate(midi_tempos):
            if at_tick<=a:
                break
            b=midi_tempos[index+1][0] if index+1<len(midi_tempos) else at_tick
            total+=(min(at_tick,b)-a)*tempo/1e6/midi.ticks_per_beat
        return total
    def tick_bin(at_tick,label):
        seconds=midi_seconds(at_tick)
        n=round(seconds*10)
        require(abs(seconds-n/10)<=0.001,f'MIDIeventoff100msgrid:{label}@{seconds}')
        return n
    cc_count,note_on_count=0,0
    for channel,track in enumerate(midi.tracks):
        lane=lane_keys[channel]
        require(next((message.name for message in track if message.type=='track_name'),None)==lane_labels[channel],f'MIDItrackname:{channel}')
        tick=0; controllers={}; note_events={}; markers={}
        for message in track:
            tick+=message.time
            if message.type=='control_change':
                require(message.channel==channel and message.control==11,f'MIDIcontrolleridentity:{channel}')
                n=tick_bin(tick,f'CC{channel}')
                require(n not in controllers,f'DuplicateCCat100msbin:{channel}@{n}')
                controllers[n]=message.value; cc_count+=1
            elif message.type in ('note_on','note_off'):
                require(message.channel==channel and message.note==60,f'MIDInoteidentity:{channel}')
                n=tick_bin(tick,f'Note{channel}')
                value=message.type=='note_on' and message.velocity>0
                require(n not in note_events,f'DuplicateNoteat100msbin:{channel}@{n}')
                note_events[n]=value; note_on_count+=int(value)
            elif message.type=='marker':
                markers[message.text]=midi_seconds(tick)
        current_cc=0;current_active=False
        for n in range(count+1):
            current_cc=controllers.get(n,current_cc)
            current_active=note_events.get(n,current_active)
            expected_cc=round(127*round(float(expected_means[lane][n]),5)) if n<count else 0
            expected_note=bool(expected_active[lane][n]) if n<count else False
            require(current_cc==expected_cc,f'MIDICC11versusphoneaverage:{lane}@{n}:{current_cc}!={expected_cc}')
            require(current_active==expected_note,f'MIDInoteversusphoneactivity:{lane}@{n}')
        if channel==0:
            for measure in grid:
                name=f"Score M{measure['measure']}"
                require(name in markers and abs(markers.get(name,-1)-float(coordinate(measure['measure'])))<=0.001,f'MIDIsourceclockmarker:{name}')
    values=np.asarray([phone['brightness'] for phone in phones if endpoints[phone['endpointId']]['role']=='primary'])
    delta=np.abs(np.diff(values,axis=1,prepend=values[:,0:1]))
    metrics=[]
    for section in states['sections']:
        mask=(np.arange(count)/10>=section['startSeconds'])&(np.arange(count)/10<section['endSeconds'])
        metrics.append({'id':section['id'],'meanBrightness':float(values[:,mask].mean()),'meanAbsoluteChangePerSecond':float(delta[:,mask].mean()*10),'meanLitPhoneCount':float(np.sum(values[:,mask]>0,axis=0).mean())})
    peak_activity=max(metrics,key=lambda row:row['meanAbsoluteChangePerSecond'])
    require(peak_activity['id'] in ('interlude-waves','interlude-responses','interlude-fragments'),'Interlude is greatest average activity')
    late=[]
    for lane in ('soprano_l2','alto_l2'):
        start=coordinate(133)
        mask=np.arange(count)/10>=float(start)
        require(not np.any(expected_active[lane][mask]),f'Late-restinglane:{lane}')
        late.append(lane)
    result={'schemaVersion':1,'kind':'independent-expanded-V36-fresh-MusicXML-and-MIDI-acceptance','verified':not failures,'sourceHashes':{str(path.resolve()):digest(path) for path in (states_path,midi_path,fresh_score,topology_path)},'method':'Independent MusicXML measure/cursor/voice parser, exact rational102/72tempo integration and raw-note interval unions; independent topology membership; mido SMF decode. Does not invoke light-show generator gate/evaluator methods.','freshScoreNoteheads':noteheads,'phoneSampleChecks':len(phones)*count,'positiveHeldBinsChecked':gate_positive_count,'blackoutBinsChecked':len(blackout_bins),'reservedPhonesChecked':sum(e['role']=='reserve' for e in endpoints.values()),'midiTracks':len(midi.tracks),'midiCC11EventsChecked':cc_count,'midiNoteOnSpansChecked':note_on_count,'midiMeasureMarkersChecked':141,'lateRestingLanesChecked':late,'maximumAverageActivitySection':peak_activity,'sectionMetrics':metrics,'failures':failures[:100],'failureCount':len(failures),'limits':['This validates serialized state/MIDI against score and routing; Blender emission-driver/frame/render acceptance is a separate check.','Audio alignment uncertainty remains50ms for score-to-bounce and10ms onset detector resolution for the isolated strings; no human audition claim.']}
    save(output/'independent_acceptance.json',result)
    print(json.dumps(result,indent=2))
    if failures:
        raise ValueError(f'Independent acceptance failed:{len(failures)} checks')
    return result


def packet_timing_summary(packets):
    """PTS may reorder in HEVC decode order; DTS and decoded PTS must not."""
    result={}
    for stream_index in sorted({packet['stream_index'] for packet in packets}):
        selected=[packet for packet in packets if packet['stream_index']==stream_index]
        values={key:[float(packet[key]) for packet in selected if packet.get(key) not in (None,'N/A')] for key in ('pts_time','dts_time','duration_time')}
        pts,dts=values['pts_time'],values['dts_time']
        result[str(stream_index)]={'packetCount':len(selected),'allPtsPresent':len(pts)==len(selected),'allDtsPresent':len(dts)==len(selected),'decodeOrderPacketPtsMonotonic':all(b>a for a,b in zip(pts,pts[1:])),'packetDtsMonotonic':all(b>a for a,b in zip(dts,dts[1:])),'decodeOrderPtsReversals':sum(b<=a for a,b in zip(pts,pts[1:])),'firstPacketPtsSec':pts[0] if pts else None,'lastPacketPtsSec':pts[-1] if pts else None,'firstPacketDtsSec':dts[0] if dts else None,'lastPacketDtsSec':dts[-1] if dts else None,'packetDurationMinSec':min(values['duration_time'],default=None),'packetDurationMaxSec':max(values['duration_time'],default=None),'paddingSideData':[data for packet in selected for data in packet.get('side_data_list',[]) if data.get('side_data_type')=='Skip Samples']}
    return result


def compare_lossy_audio(reference,encoded,rate=12000):
    """Check preserved source content, gain and timing; this is not audition."""
    count=min(len(reference),len(encoded))
    a,b=reference[:count],encoded[:count]
    reference_power=float(np.dot(a,a))
    encoded_power=float(np.dot(b,b))
    dot=float(np.dot(a,b))
    gain=dot/reference_power if reference_power else None
    correlation=dot/np.sqrt(reference_power*encoded_power) if reference_power and encoded_power else None
    residual=float(np.dot(b-a,b-a))
    snr=10*np.log10(reference_power/residual) if reference_power and residual else None
    # These windows are tied to the already-audited score/bounce clock. They do
    # not reinterpret the constant-tempo Logic ruler as score measure numbers.
    windows=[('opening-sweep',5.912,12.912),('M79-M81-transition',216.1276862745094,224.1276862745094),('M83-M85-responses',228.6276862745094,236.6276862745094),('M86-M88-climax',238.6276862745094,248.6276862745094),('M89-M91-dissipation',248.6276862745094,258.6276862745094),('M97-M98-return',275.29435294117604,283.29435294117604),('M104-handoff',297.6276862745094,305.6276862745094),('M133-chandelier',396.96101960784273,406.96101960784273),('M139-ending',416.96101960784273,428.96101960784273),('complete-final-ten-second-tail',len(reference)/rate-10,len(reference)/rate)]
    landmarks=[]
    for label,start,end in windows:
        i,j=max(0,round(start*rate)),min(len(reference),round(end*rate))
        template=reference[i:j]
        direct=encoded[i:min(j,len(encoded))]
        reference_rms=float(np.sqrt(np.mean(template*template))) if len(template) else 0
        encoded_rms=float(np.sqrt(np.mean(direct*direct))) if len(direct) else 0
        row={'label':label,'startSec':i/rate,'endSec':j/rate,'referenceSamples':len(template),'encodedSamplesAtZeroLag':len(direct),'referenceRms':reference_rms,'encodedRmsAtZeroLag':encoded_rms}
        if len(direct)!=len(template):
            row.update(verified=False,reason='Encoded content ends before reference tail')
        elif reference_rms<1e-6:
            row.update(quietReference=True,verified=encoded_rms<=max(2e-6,reference_rms*2),reason='Near-silent reference: duration coverage and encoded silence are checked instead of an undefined correlation.')
        else:
            search_start=max(0,i-round(0.15*rate))
            search_end=min(len(encoded),j+round(0.15*rate))
            candidates=encoded[search_start:search_end]
            if len(candidates)<len(template):
                row.update(verified=False,reason='Insufficient encoded samples for landmark')
            else:
                values=normalized_correlation(template,candidates)
                peak=int(np.argmax(values))
                lag=(search_start+peak-i)/rate
                aligned_correlation=float(normalized_correlation(template,direct)[0])
                local_gain=float(np.dot(template,direct)/np.dot(template,template))
                row.update(lagSec=lag,peakCorrelation=float(values[peak]),zeroLagCorrelation=aligned_correlation,zeroLagGain=local_gain,verified=abs(lag)<=0.001 and aligned_correlation>=0.95 and abs(local_gain-1)<=0.05)
        landmarks.append(row)
    return {'analysisSampleRate':rate,'referenceDecodedSamples':len(reference),'encodedDecodedSamples':len(encoded),'decodedDurationDifferenceSec':(len(encoded)-len(reference))/rate,'fullProgramZeroLagCorrelation':float(correlation) if correlation is not None else None,'fullProgramZeroLagGain':gain,'fullProgramSnrDb':float(snr) if snr is not None else None,'landmarkLagToleranceSec':0.001,'landmarkMinimumCorrelation':0.95,'gainToleranceFraction':0.05,'landmarks':landmarks,'landmarksVerified':all(row['verified'] for row in landmarks),'method':'FFmpeg decode/downmix/resample both files to mono12kHz; full-program zero-lag correlation/gain and ten independent0.15-second-search waveform landmarks, including complete final10seconds. AAC quantization is allowed; offset or gain changes are not.'}


def video_acceptance(video_path,reference_path,output):
    """Portable host-local final MP4 audit; run only after encoding is complete."""
    def probe(*arguments):
        return json.loads(subprocess.check_output(['ffprobe','-v','error',*arguments,'-of','json',str(video_path)]))
    failures=[]
    def require(condition,message):
        if not condition:
            failures.append(message)
    source=metadata(reference_path)
    require(source['sha256']=='d7490f69dacb58f67d9784b0ad388ce9295a15db64276e41a5b1ebc072a4dfd0','Reference WAV is the specified September9bounce')
    file_before=(video_path.stat().st_size,video_path.stat().st_mtime_ns)
    container=probe('-show_format','-show_streams')
    video_streams=[stream for stream in container['streams'] if stream.get('codec_type')=='video']
    audio_streams=[stream for stream in container['streams'] if stream.get('codec_type')=='audio']
    if len(video_streams)!=1 or len(audio_streams)!=1:
        raise ValueError('Expected exactly one video and one audio stream')
    video,audio_stream=video_streams[0],audio_streams[0]
    video_duration=float(video.get('duration',0))
    audio_duration=float(audio_stream.get('duration',0))
    require(video.get('codec_name')=='hevc','HEVC video codec')
    require(video.get('width')==1280 and video.get('height')==720,'1280x720 video raster')
    require(video.get('pix_fmt')=='yuv420p10le' and video.get('profile')=='Main 10','10bit420 Main10 encoding')
    require(Fraction(video.get('r_frame_rate','0/1'))==10 and Fraction(video.get('avg_frame_rate','0/1'))==10,'Constant10fps stream rates')
    require(video.get('color_transfer')=='smpte2084' and video.get('color_primaries')=='bt2020' and video.get('color_space')=='bt2020nc','HDR10 PQ/BT2020/nonconstant-luminance signaling')
    require(abs(video_duration-441.9)<0.0001,'441.900000second video duration')
    require(abs(audio_duration-441.844458)<=0.001,'Complete441.844458second audio stream within1ms container precision')
    require(abs(float(video.get('start_time','nan')))<=0.0001,'Video presentation begins at time zero')
    require(abs(float(audio_stream.get('start_time','nan')))<=0.001,'Audio presentation begins at time zero, after codec priming/edit handling')
    require(audio_stream.get('codec_name')=='aac' and int(audio_stream.get('sample_rate',0))==48000 and audio_stream.get('channels')==2,'Stereo48kHzAAC audio')
    decoded=subprocess.run(['ffmpeg','-nostdin','-v','error','-xerror','-err_detect','explode','-i',str(video_path),'-map','0:v:0','-map','0:a:0','-f','null','-'],capture_output=True,text=True)
    require(decoded.returncode==0,'Full audio/video error-sensitive decode')
    frames=probe('-select_streams','v:0','-show_frames','-show_entries','frame=best_effort_timestamp_time,pts_time,duration_time,pkt_duration_time,pict_type')['frames']
    pts=[float(frame.get('best_effort_timestamp_time',frame.get('pts_time','nan'))) for frame in frames]
    require(len(frames)==4419,'Exactly4419 fully decoded video frames')
    require(all(np.isfinite(value) for value in pts),'Every decoded frame has a finite presentation timestamp')
    require(all(b>a for a,b in zip(pts,pts[1:])),'Decoded-frame presentation PTS strictly increases')
    grid_error=max((abs(value-index/10) for index,value in enumerate(pts)),default=float('inf'))
    require(grid_error<=0.0001,'Decoded-frame PTS equals0.0,0.1,...441.8seconds')
    packet_data=probe('-show_packets','-show_entries','packet=stream_index,pts_time,dts_time,duration_time:packet_side_data=side_data_type,skip_samples,discard_padding')
    packet_summary=packet_timing_summary(packet_data.get('packets',[]))
    for index,summary in packet_summary.items():
        require(summary['allPtsPresent'] and summary['allDtsPresent'],f'All packet PTS/DTS present onstream{index}')
        require(summary['packetDtsMonotonic'],f'Packet DTS strictly increases onstream{index}')
    audio_packet=packet_summary.get(str(audio_stream['index']),{})
    require(audio_packet.get('decodeOrderPacketPtsMonotonic') is True,'Audio packet PTS strictly increases')
    video_packet=packet_summary.get(str(video['index']),{})
    has_b_frames=bool(video.get('has_b_frames')) or any(frame.get('pict_type')=='B' for frame in frames)
    require(video_packet.get('decodeOrderPacketPtsMonotonic') is True or has_b_frames,'Video packet PTS reordering occurs only with declared/decoded Bframes')
    first_frames=probe('-select_streams','v:0','-read_intervals','%+1','-show_frames')
    side_data=[item for frame in first_frames.get('frames',[]) for item in frame.get('side_data_list',[])]+video.get('side_data_list',[])
    mastering=next((item for item in side_data if item.get('side_data_type','').lower()=='mastering display metadata'),None)
    content_light=next((item for item in side_data if item.get('side_data_type','').lower()=='content light level metadata'),None)
    require(mastering is not None,'HDR mastering-display metadata is present')
    require(content_light is not None,'HDR MaxCLL/MaxFALL metadata is present')
    if mastering:
        require(float(Fraction(mastering.get('max_luminance','0')))>float(Fraction(mastering.get('min_luminance','0')))>=0,'Valid HDR mastering luminance range')
        for key in ('red_x','red_y','green_x','green_y','blue_x','blue_y','white_point_x','white_point_y'):
            require(0<float(Fraction(mastering.get(key,'0')))<1,f'Valid HDR mastering chromaticity:{key}')
    if content_light:
        require(0<int(content_light.get('max_average',0))<=int(content_light.get('max_content',0)),'Valid declared MaxFALL/MaxCLL')
    reference_audio,encoded_audio=decode(reference_path,12000),decode(video_path,12000)
    audio_comparison=compare_lossy_audio(reference_audio,encoded_audio,12000)
    require(audio_comparison['landmarksVerified'],'All ten zero-offset AAC/WAV landmarks and full audio tail')
    require(audio_comparison['fullProgramZeroLagCorrelation'] is not None and audio_comparison['fullProgramZeroLagCorrelation']>=0.98,'Full-program AAC/WAV zero-lag correlation>=0.98')
    require(audio_comparison['fullProgramZeroLagGain'] is not None and abs(audio_comparison['fullProgramZeroLagGain']-1)<=0.05,'Full-program AAC/WAV gain preserved within5percent')
    # MP4 AAC end padding can decode up to one extra1024-sample frame. Stream
    # duration is checked separately, and the entire reference tail is compared.
    require(-0.001<=audio_comparison['decodedDurationDifferenceSec']<=1024/48000+0.001,'Decoded AAC coverage permits only one codec-padding frame and no material truncation')
    file_after=(video_path.stat().st_size,video_path.stat().st_mtime_ns)
    require(file_before==file_after,'Video file stayed unchanged throughout full audit')
    result={'schemaVersion':1,'kind':'finished-expanded-V36-HDR10-video-and-audio-acceptance','verified':not failures,'video':{'path':str(video_path.resolve()),'sha256':digest(video_path),'bytes':video_path.stat().st_size,'codec':video.get('codec_name'),'profile':video.get('profile'),'pixelFormat':video.get('pix_fmt'),'width':video.get('width'),'height':video.get('height'),'rate':video.get('avg_frame_rate'),'startTimeSec':float(video.get('start_time','nan')),'durationSec':video_duration,'frameCountDecoded':len(frames),'firstDecodedPtsSec':pts[0] if pts else None,'lastDecodedPtsSec':pts[-1] if pts else None,'maximum100msPresentationGridErrorSec':grid_error,'hasBFrames':has_b_frames},'audio':{'codec':audio_stream.get('codec_name'),'sampleRate':audio_stream.get('sample_rate'),'channels':audio_stream.get('channels'),'startTimeSec':float(audio_stream.get('start_time','nan')),'streamDurationSec':audio_duration,'expectedDurationSec':441.844458,'containerDurationToleranceSec':0.001,'videoHoldBeyondSourceAudioSec':video_duration-441.844458},'sourceAudio':source,'fullDecode':{'exitCode':decoded.returncode,'errors':decoded.stderr[-8000:]},'packetTiming':packet_summary,'packetTimingInterpretation':'Packet DTS must increase in decode order; decoded-frame PTS must increase in presentation order. HEVC Bframes legitimately reorder packet PTS in decode order; this property is reported, not mistaken for a timing error. Audio packet PTS must increase.','hdr10':{'primaries':video.get('color_primaries'),'transfer':video.get('color_transfer'),'matrix':video.get('color_space'),'range':video.get('color_range'),'masteringDisplayMetadata':mastering,'contentLightLevelMetadata':content_light,'interpretation':'These are the declared delivery metadata; they are not a measurement of display luminance or audience visual acceptance.'},'audioComparison':audio_comparison,'failures':failures,'failureCount':len(failures),'limits':['Numerical decode, timing, HDR signaling and source-audio integrity checks do not constitute human visual approval or audition.','Score-to-bounce clock uncertainty remains50ms from the separately recorded source audit; AAC/WAV export alignment is checked here to1ms.','Run this portable tool on the host where the completed MP4 and source WAV reside; it does not wait on or modify an ongoing render job.']}
    save(output/'finished_video_acceptance.json',result)
    print(json.dumps({'verified':result['verified'],'report':str((output/'finished_video_acceptance.json').resolve()),'video':result['video'],'audio':result['audio'],'fullDecode':result['fullDecode'],'hdr10':result['hdr10'],'audioSummary':{key:value for key,value in audio_comparison.items() if key!='landmarks'},'failureCount':len(failures),'failures':failures},indent=2))
    if failures:
        raise ValueError(f'Finishedvideoacceptance failed:{len(failures)} checks')
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output-dir',type=Path, default=DEFAULT_OUTPUT)
    sub = parser.add_subparsers(dest='command',required=True)
    align = sub.add_parser('align')
    align.add_argument('--reference-audio',type=Path,default=OLD_VIDEO)
    align.add_argument('--current-audio',type=Path,default=NEW_AUDIO)
    align.add_argument('--max-lag',type=float,default=8)
    score = sub.add_parser('score')
    score.add_argument('--fresh-score',type=Path,required=True)
    score.add_argument('--reference-score',type=Path,default=OLD_SCORE)
    strings=sub.add_parser('strings')
    strings.add_argument('--midi',type=Path,required=True)
    strings.add_argument('--audio',type=Path,required=True)
    strings.add_argument('--placement-evidence',type=Path,required=True)
    strings.add_argument('--duration',type=float,default=441.844458)
    midi=sub.add_parser('midi')
    midi.add_argument('--midi',type=Path,required=True)
    placement=sub.add_parser('placement')
    placement.add_argument('--midi',type=Path,required=True)
    placement.add_argument('--audio',type=Path,required=True)
    placement.add_argument('--bounce',type=Path,default=NEW_AUDIO)
    acceptance=sub.add_parser('acceptance')
    acceptance.add_argument('--states',type=Path,required=True)
    acceptance.add_argument('--midi',type=Path,required=True)
    acceptance.add_argument('--fresh-score',type=Path,default=DEFAULT_OUTPUT/'FlashlightsInTheDark_v36_FreshFinale_2026-09-09.musicxml')
    acceptance.add_argument('--topology',type=Path,default=ROOT/'Show-Control/Topology/FlashlightsInTheDark_v36_36PhoneTopology.json')
    video=sub.add_parser('video',help='Audit a completed MP4 on this host; never waits for an ongoing render')
    video.add_argument('--video',type=Path,required=True)
    video.add_argument('--reference-audio',type=Path,default=NEW_AUDIO)
    args = parser.parse_args()
    if args.command=='align':
        align_audio(args.reference_audio,args.current_audio,args.output_dir,args.max_lag)
    elif args.command=='score':
        compare_scores(args.fresh_score,args.reference_score,args.output_dir)
    elif args.command=='strings':
        strings_features(args.midi,args.audio,args.placement_evidence,args.output_dir,args.duration)
    elif args.command=='midi':
        result=read_midi(args.midi)
        save(args.output_dir/'liquid_strings_midi_inventory.json',result)
        print(json.dumps({key:value for key,value in result.items() if key!='notes'},indent=2))
    elif args.command=='placement':
        verify_strings_placement(args.midi,args.audio,args.bounce,args.output_dir)
    elif args.command=='acceptance':
        independent_acceptance(args.states,args.midi,args.fresh_score,args.topology,args.output_dir)
    elif args.command=='video':
        video_acceptance(args.video,args.reference_audio,args.output_dir)


if __name__=='__main__':
    main()
