#!/usr/bin/env python3
"""Generate Android AAC derivatives and manifest without changing the iOS package or masters."""
import hashlib,json,subprocess
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2]
CLIENT=ROOT/'Software/Singer-Client'
package=json.loads((CLIENT/'assets/beat_transport.json').read_text())
dest=CLIENT/'available-sounds/android-performance';dest.mkdir(parents=True,exist_ok=True)
for entry in [*package['audio'].values(),*package['stems'].values()]:
    source=CLIENT/entry['file']
    assert hashlib.sha256(source.read_bytes()).hexdigest()==entry['sha256'],source
    target=dest/(source.stem+'.m4a')
    subprocess.run(['ffmpeg','-nostdin','-v','error','-y','-i',str(source),'-map','0:a:0','-c:a','aac','-b:a','256k','-movflags','+faststart',str(target)],check=True)
    info=json.loads(subprocess.check_output(['ffprobe','-v','error','-show_streams','-of','json',str(target)]))['streams'][0]
    assert info['codec_name']=='aac',info
    subprocess.run(['ffmpeg','-nostdin','-v','error','-i',str(target),'-f','null','-'],check=True)
    entry['file']='available-sounds/android-performance/'+target.name
    entry['sha256']=hashlib.sha256(target.read_bytes()).hexdigest()
    entry['codec']='aac'
    print(target.name, target.stat().st_size,flush=True)
package['audioEncoding']='Android AAC-LC derivatives; original sample timeline and source masters preserved'
data=json.dumps(package,sort_keys=True,separators=(',',':')).encode()
for path in [CLIENT/'assets/beat_transport_android.json',ROOT/'Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Resources/beat_transport_android.json',ROOT/'Show-Control/Playback/V36/beat_transport_android.json']:
    path.write_bytes(data)
print('Android package',hashlib.sha256(data).hexdigest(),flush=True)
