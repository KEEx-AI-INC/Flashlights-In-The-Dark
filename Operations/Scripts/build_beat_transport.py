#!/usr/bin/env python3
"""Build independent rehearsal transport data from canonical score and stage groups."""
import hashlib,json
from pathlib import Path
from build_v36_primer_trigger_plan import build,ROOT

def main():
    timeline=json.loads((ROOT/'Show-Control/Playback/V36/musical_playback.json').read_text())
    states=json.loads((ROOT/'Visual-Production/Demos/V36-Expanded-Light-Show-2026-09-09-r1/expanded_v36_light_show_states.json').read_text())
    groups=json.loads((ROOT/'Show-Control/Topology/FlashlightsInTheDark_StageGroups.json').read_text())
    audio=json.loads((ROOT/'Software/Singer-Client/available-sounds/demon-core/manifest.json').read_text())
    starts={s['id']:s['startSeconds'] for s in timeline['sections']}
    plan=build()
    def pos(seat):
        r,c=seat[1:].split('c');return int(c),int(r)
    primaries=sorted([p for p in states['phones'] if p['role']=='primary'],key=lambda p:pos(p['homePositionId']))
    seats={}
    for index,group in enumerate(groups['groups']):
        patterns=primaries[index*10:(index+1)*10]
        for rank,seat in enumerate(group['seats']):
            pattern=patterns[min(9,rank*10//len(group['seats']))]
            frames=[];previous=None
            for frame,level in enumerate(pattern['brightness']):
                if level!=previous: frames.append([round(frame/10,3),level]);previous=level
            seats[seat]={'group':group['id'],'electronics':group['electronics'],'sourcePattern':pattern['endpointId'],'lights':frames}
    stems=json.loads((ROOT/'Software/Singer-Client/available-sounds/phone-stems/manifest.json').read_text())
    bank=json.loads((ROOT/'Software/Singer-Client/assets/primer_banks.json').read_text())
    payload={'primerAttackLandmarkSeconds':bank.get('attackLandmarkMs',0)/1000,'stems':stems,'version':'beat-rehearsal-1','duration':timeline['durationSeconds'],'audio':audio['assets'],'seats':seats,
      'attacks':[{'seconds':max(0,starts[a['sectionId']]+(a['atMs']+a['normalOffsetMs'])/1000),'drySeconds':max(0,starts[a['sectionId']]+(a['atMs']+a['dryOffsetMs'])/1000),'lane':a['lane'],'normal':Path(a['normalSample']).name,'dry':Path(a['drySample']).name} for a in plan['attacks']],
      'sourceHashes':plan['sourceHashes'],'lightAssignmentPolicy':'Spatially ordered primary patterns in thirds; distributed in column/row order over 20/20/19 seats'}
    data=json.dumps(payload,sort_keys=True,separators=(',',':')).encode()
    for path in ['Software/Singer-Client/assets/beat_transport.json','Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Resources/beat_transport.json','Show-Control/Playback/V36/beat_transport.json']:
        (ROOT/path).write_bytes(data)
    print('Rehearsal package:',hashlib.sha256(data).hexdigest(),'; seats',len(seats),'; attacks',len(payload['attacks']))
if __name__=='__main__':main()
