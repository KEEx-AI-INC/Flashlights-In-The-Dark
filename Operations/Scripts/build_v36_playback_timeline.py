#!/usr/bin/env python3
"""Generate an inspectable musical transport, never production authorization.

The reduction preserves every pitched source note, merging only contiguous
same-pitch ties in the same source voice. Grand-staff assignment is a display
split, not a claim of a newly composed playable piano arrangement.
"""
from __future__ import annotations

import json
import math
import struct
import xml.etree.ElementTree as ET
from fractions import Fraction as F

from expanded_v36_light_show import ROOT, PPQ, load_clock, meta, vlq, sha256
from build_v36_rehearsal_package import STATES, sections, verify_sources, canonical

OUTPUT = ROOT / "Show-Control/Playback/V36"


def score_notes(source, clock):
    result, excluded = [], []
    root = ET.parse(source).getroot()
    names = {p.attrib['id']: p.findtext('part-name') for p in root.findall('./part-list/score-part')}
    for part in root.findall('part'):
        divisions, transpose, ties = F(1), 0, {}
        measures = part.findall('measure')
        if len(measures) != len(clock.measures):
            raise ValueError('Score part has incomplete measure extent')
        for measure, grid in zip(measures, clock.measures, strict=True):
            cursor, onset = F(0), F(0)
            for element in measure:
                if element.tag == 'attributes':
                    divisions = F(element.findtext('divisions', str(divisions)))
                    trans = element.find('transpose')
                    if trans is not None:
                        transpose = int(trans.findtext('chromatic', '0')) + 12 * int(trans.findtext('octave-change', '0'))
                elif element.tag in ('backup', 'forward'):
                    cursor += F(element.findtext('duration')) / divisions * (-1 if element.tag == 'backup' else 1)
                elif element.tag == 'note':
                    duration = F(element.findtext('duration', '0')) / divisions
                    if element.find('chord') is None:
                        onset = cursor
                        cursor += duration
                    pitch = element.find('pitch')
                    if pitch is None or duration <= 0:
                        if element.find('rest') is None:
                            excluded.append({'part': part.attrib['id'], 'measure': grid['measure'], 'reason': 'unpitched or zero-duration grace'})
                        continue
                    step, octave = pitch.findtext('step'), int(pitch.findtext('octave'))
                    alter = F(pitch.findtext('alter', '0'))
                    midi = 12 * (octave + 1) + dict(C=0,D=2,E=4,F=5,G=7,A=9,B=11)[step] + alter + transpose
                    if midi.denominator != 1 or not 0 <= midi <= 127:
                        raise ValueError('Unsupported MIDI pitch; do not silently round')
                    start = F(grid['startQuarter']) + onset
                    end = start + duration
                    if start < 0 or end > clock.span:
                        raise ValueError('Note lies outside canonical score span')
                    voice = element.findtext('voice', '1')
                    key = (voice, element.findtext('staff', '1'), int(midi))
                    types = {t.attrib['type'] for t in element.findall('tie')}
                    previous = ties.pop(key, None) if 'stop' in types else None
                    if previous is not None and F(previous['endQuarter']) == start:
                        previous['endQuarter'] = str(end)
                        previous['endSeconds'] = float(clock.origin + clock.elapsed(end))
                        previous['sourceSegments'] += 1
                        note = previous
                    else:
                        note = dict(part=part.attrib['id'], partName=names[part.attrib['id']], voice=voice,
                                    midi=int(midi), diatonic=octave * 7 + 'CDEFGAB'.index(step),
                                    accidental=int(alter), staff='treble' if midi >= 60 else 'bass',
                                    startQuarter=str(start), endQuarter=str(end),
                                    startSeconds=float(clock.origin + clock.elapsed(start)),
                                    endSeconds=float(clock.origin + clock.elapsed(end)), sourceSegments=1)
                        result.append(note)
                    if 'start' in types:
                        ties[key] = note
    return sorted(result, key=lambda n: (F(n['startQuarter']), n['midi'], n['part'], n['voice'])), excluded


def encode_track(events):
    data, previous = bytearray(), 0
    for tick, priority, payload in sorted(events, key=lambda x: (x[0], x[1])):
        data.extend(vlq(tick - previous) + payload)
        previous = tick
    data.extend(b'\x00\xff\x2f\x00')
    return b'MTrk' + struct.pack('>I', len(data)) + data


def reduction_midi(notes, clock):
    conductor = [(0, 0, meta(3, b'V36 score clock; score M markers authoritative'))]
    for quarter, bpm in clock.tempos:
        tick = 0 if quarter == 0 else clock.midi_tick(clock.origin + clock.elapsed(quarter))
        conductor.append((tick, 0, meta(0x51, round(60000000 / bpm).to_bytes(3, 'big'))))
    previous_meter = None
    for m in clock.measures:
        tick = clock.midi_tick(clock.seconds({'measure': m['measure']}))
        conductor.append((tick, 0, meta(6, f"Score M{m['measure']}".encode())))
        meter = (int(m['beats']), int(m['beatType']))
        if meter != previous_meter:
            conductor.append((0 if previous_meter is None else tick, 0, meta(0x58, bytes((meter[0], int(math.log2(meter[1])), 24, 8)))))
            previous_meter = meter
    tracks = [encode_track(conductor)]
    # Separate source-part channels prevent one choir's note-off cutting off
    # another choir's simultaneous unison. Same-part/voice overlaps are merged.
    for staff in ('treble', 'bass'):
        events = [(0, 0, meta(3, f'Grand staff - {staff}'.encode()))]
        grouped = {}
        for n in notes:
            if n['staff'] == staff:
                channel = int(n['part'][1:]) - 1
                grouped.setdefault((channel, n['midi']), []).append((n['startSeconds'], n['endSeconds']))
        for (channel, pitch), spans in grouped.items():
            merged = []
            for start, end in sorted(spans):
                if merged and start < merged[-1][1] - 1e-8:
                    merged[-1][1] = max(end, merged[-1][1])
                else:
                    merged.append([start, end])
            for start, end in merged:
                events.extend([(clock.midi_tick(F(str(start))), 2, bytes((0x90 + channel, pitch, 80))),
                               (clock.midi_tick(F(str(end))), 1, bytes((0x80 + channel, pitch, 0)))])
        tracks.append(encode_track(events))
    return b'MThd' + struct.pack('>IHHH', 6, 1, len(tracks), PPQ) + b''.join(tracks)


def build():
    states = json.loads((ROOT / STATES).read_text())
    sources = verify_sources(states, ROOT)
    activity = json.loads((ROOT / 'Engraving/Score-Study/FlashlightsInTheDark_v36_LightChorusNoteActivity.json').read_text())
    clock, source = load_clock(activity, F(str(states['scoreOriginSeconds'])))
    notes, excluded = score_notes(source, clock)
    beats = []
    for m in clock.measures:
        for beat in range(1, int(m['beats']) + 1):
            q = clock.quarter({'measure': m['measure'], 'beat': beat})
            beats.append(dict(measure=int(m['measure']), beat=beat, quarter=float(q), seconds=float(clock.origin + clock.elapsed(q)), meter=m['meter']))
    lanes = []
    for lane in states['inspectionLanes']:
        bins = lane['brightnessMean']
        spans, first = [], 0
        for index in range(1, len(bins) + 1):
            if index == len(bins) or bins[index] != bins[first]:
                if bins[first] > 0:
                    spans.append(dict(startSeconds=first / states['fps'], endSeconds=min(index / states['fps'], states['durationSeconds']), level=bins[first]))
                first = index
        lanes.append(dict(key=lane['key'], label=lane['label'], spans=spans))
    payload = dict(schemaVersion='v36-musical-playback-1', runtimeEligible=False,
                   durationSeconds=states['durationSeconds'], scoreOriginSeconds=states['scoreOriginSeconds'],
                   scoreEndSeconds=states['scoreEndSeconds'], sources=sources,
                   audioStatus='Incomplete: clean electronics and six-lane short-primer schedules not yet approved',
                   reductionScope='All six pitched choral score parts; electronics remain audio, not invented MIDI notes',
                   excludedNotes=excluded, beats=beats, notes=notes, lanes=lanes, sections=sections(states))
    OUTPUT.mkdir(parents=True, exist_ok=True)
    content = canonical(payload) + b'\n'
    for directory in (OUTPUT, ROOT / 'Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Resources'):
        (directory / 'musical_playback.json').write_bytes(content)
    (OUTPUT / 'Flashlights_V36_GrandStaff_Reduction.mid').write_bytes(reduction_midi(notes, clock))
    print(json.dumps(dict(notes=len(notes), sourceSegments=sum(n['sourceSegments'] for n in notes), beats=len(beats), measures=len(clock.measures), lightLanes=len(lanes), excluded=excluded, sha256=sha256(OUTPUT / 'musical_playback.json')), indent=2))


if __name__ == '__main__':
    build()
