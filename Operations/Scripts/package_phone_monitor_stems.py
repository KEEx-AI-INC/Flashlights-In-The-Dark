#!/usr/bin/env python3
"""Package verified normalized local monitor sources for offline phone playback."""
import hashlib,json,shutil
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2]
source=Path.home()/'Library/Containers/KEEx.AI.FlashlightsInTheDark/Data/Library/Application Support/FlashlightsMacAudition'
dest=ROOT/'Software/Singer-Client/available-sounds/phone-stems'
dest.mkdir(parents=True,exist_ok=True)
manifest=json.loads((source/'manifest.json').read_text()); assets={}
for t in manifest['tracks']:
    if t['kind'] not in ['vocal','metronome','reference','strings']: continue
    data=(source/t['file']).read_bytes()
    if hashlib.sha256(data).hexdigest()!=t['sha256']: raise ValueError('Source hash mismatch')
    name=('cantamus-'+t['id'] if t['kind']=='vocal' else t['id'])+'.m4a'
    (dest/name).write_bytes(data)
    assets[t['id']]={'file':'available-sounds/phone-stems/'+name,'sha256':t['sha256'],'offsetSeconds':t['offsetSeconds']}
(dest/'manifest.json').write_text(json.dumps(assets,indent=2)+'\n')
print('Packaged',len(assets),'verified audio sources')
