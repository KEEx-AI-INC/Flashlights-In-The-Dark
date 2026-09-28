# V36 musical playback — development checkpoint, September 21

## Primer trigger switch and connection checkpoint

An explicit Primer triggers switch defaults OFF on launch, independently of
Normal/Dry. It gates isolated TEST primers and the legacy MIDI primer dispatch
path (that MIDI path remains blocked for the incomplete V36 package). Changes
invalidate preparation and disarm. A revision check suppresses pending Mac
dispatch work even after an OFF/ON cycle. Already-dispatched four-second tones
finish; emergency STOP remains the cancellation control. This is not a mute for
primers embedded in the fixed reference recording, nor a completed V36 primer
scheduler. The switch is also exposed in the permanent transport bar.

The added switch regression passed in `/tmp/flashlights-primer-switch-tests.log`;
the macOS test run succeeded. The personal iPhone launched under Flutter debug,
but remained Searching and the Mac reported zero phones. The Mac had a UDP 9000
listener and enabled Local Network permission. At this check, the Mac's en0
address was 192.168.0.224 and the phone reported 192.168.0.4; ping failed and ARP
resolution remained incomplete. This does not establish a root cause. Packet
capture requires unavailable administrator authorization. No security settings
were changed and no live sound/light synchronization success is claimed.

## Metronome and mixer expansion

The Mac mixer now includes an independent metronome toggle and level, master
Cantamus mute, Shadow/Light Chorus group mutes, and nine individual vocal-part
mutes. These and Liquid Strings change gain without restarting playback.
Master MacBook speakers still controls every local sound, including the click.

The generated click track follows all 514 authored notated beats and the score's
meter/tempo changes, accents measure starts, and is silent during preroll and
final decay. It shares the same native scheduled start, seek, pause and STOP as
the other audition files. It is not sent to phones. The default is off.
`prepare_mac_metronome.py` generates this local-only WAV; the main audition
installer also invokes it. A sample-level test checks click placement, accents,
silence outside click windows and peak safety.

Recorded effects / musique concrète is exposed as an **unavailable** group until
an aligned clean V36 stem is supplied. Six existing `MusiqueConcrete_Track1*.mp3`
files are each about 46.997 seconds and are wired into the older trigger/tour-cut
generator. Their presence does not prove current V36 placement or separate
jingling-versus-foley content. No guessed placement, source separation, old
arrangement substitution, or silent omission from a claimed full mix was used.
The full reference still contains its effects, which cannot be independently
muted inside that stereo file. New primer scheduling remains unfinished.

Verification: 33 Mac tests passed, zero failures, in
`Test-FlashlightsInTheDark-2026.09.21_05-56-17--0500.xcresult`; metronome
sample-placement test passed. Relaunched console reports 12 local tracks ready.
Visually verified the metronome switch, separate-stem controls, expanded choir
groups and all nine part switches. Speakers and metronome left off, transport
paused. No new physical phone or listening-acceptance claim is made.

This is a **read-only visual transport**, not authorization to play the production
on phones. Complete phone audio remains mandatory for the requested rehearsal.

## Delivered

- `musical_playback.json`: 141 score measures, 514 notated beat positions,
  23 section locators, six exact held-brightness lane overviews.
- `Flashlights_V36_GrandStaff_Reduction.mid`: tempo/score-marker track plus treble
  and bass tracks, representing all six choral score parts. 2,058 source note
  segments become 1,577 tie-merged visual notes; overlapping same-part unisons
  are merged for MIDI note-lifetime safety. All pitched source segments accounted
  for; no grace/unpitched exclusions in this source.
- Mac console: beat back/forward, measure/section locate, continuous seek,
  Play/Pause, start, STOP ALL, three horizontal zoom levels; scrolling light
  rolls and duration-aware MIDI grand staff. Native full-screen launch retained.
- Preview has no phone-network dependency. Optional local Mac audition is
  separate from phone audio. STOP ALL still calls the existing panic and stops
  local audition even on repeated presses while panic is already latched.

## Mac audition mixer follow-up

- Master MacBook-speaker toggle, default off, selects built-in output per player
  without changing the system output device. Level defaults to 50%.
- Full-reference mode plays the hash-verified September 9 reference bounce at
  the shared playhead. This contains historical primers, vocals and strings;
  it is NOT the new clean phone package or a newly approved September 7 mix.
- Separate-stems mode excludes the full mix and plays the isolated Liquid
  Strings plus nine Cantamus files. Strings/vocals may be muted independently
  without restarting their players. This is labeled PARTIAL: no clean electronics
  or new short-primer scheduling is supplied by this mode yet.
- Cantamus mono stems pan to the mean horizontal column for each corresponding
  choir part in the private formation, not one duplicated recording per singer.
  Draft formation use is explicit and does not authorize phone assignments.
- Play, pause, locate and STOP share the visual transport. All selected layers
  use a common future start deadline. Local audition is paused on production
  arming and cannot be started while armed.
- Eleven AAC derivatives (93.6 MiB) installed privately in the sandbox's
  `Application Support/FlashlightsMacAudition`. All hashes and full decodes pass;
  originals unchanged. Generator: `Operations/Scripts/prepare_mac_audition_audio.py`.
- Liquid Strings uses its verified BWF common origin (zero offset). Cantamus
  placement is 8.585171568627452 seconds, from the observed Logic region position
  bar 4 / beat 3 / division 3 / tick 91 at 102 BPM. Individual vocal alignment and
  musical balance still require listening acceptance.
- UI verified: local library loads, reference and stem modes start from the
  playhead without native start failure, Space play/pause works after clicking
  the timeline. User listening acceptance was requested, not assumed.
- Horizontal wheel handling is implemented, preserving vertical page scrolling.
  The computer-control tool's horizontal scroll attempts returned
  `noWindowsAvailable`; actual trackpad gesture acceptance remains unverified.
- Final audition build: 32 Mac tests passed, zero failures, in
  `Test-FlashlightsInTheDark-2026.09.21_05-51-09--0500.xcresult`. Console relaunched
  full screen with all 11 local tracks ready, speakers off, preview paused,
  production unarmed and zero phones connected. No listening acceptance or
  clean full-phone-package completion is implied.

The six score parts include both choirs. This is not a newly engraved or
idiomatically playable piano arrangement. Recorded electronics have not been
invented as MIDI notes. No score text or canonical source is changed.

Generation:

```sh
python3 Operations/Scripts/build_v36_playback_timeline.py
python3 -m unittest discover -s Operations/Scripts -p test_v36_playback_timeline.py -v
```

Source hashes are verified by the existing V36 source audit before generation.
The score tempo changes fall on exported beat positions. Score M1 is at
9.559058823529 playback seconds; MIDI bar numbers do not equal score measures.
The light rolls retain the original 100 ms held samples; displaying them on a
musical grid does not quantize away authored anticipations or blackouts. Lane
averages are an overview, not per-phone output or physical-light feedback.

## Verification

- Five Python tests passed: full source-note coverage, all beat coordinates,
  every held light sample, MIDI note-on/off pairing, preview-only status and
  exact app-resource copy.
- Mac Debug build succeeded; all 30 Mac tests passed, zero failures, including
  three new transport/model tests. Result bundle:
  `Test-FlashlightsInTheDark-2026.09.21_05-34-17--0500.xcresult`.
- Visually observed full-screen launch, beat stepping from preroll to M1,
  continuous playhead advance, rendered light rolls and treble/bass display.
- No Flutter or native-phone transport implementation was changed in this pass.
  No physical phone playback or complete rehearsal has been demonstrated.

## Remaining work and source findings

1. Complete clean electronics and separate short-primer scheduling package,
   capability negotiation, native seek, pause/restart/cancellation, phone UI and
   physical playback verification remain unfinished. Existing production
   readiness is not bypassed. Console currently observes zero connected phones.
2. `DAW-Production/Exports/FM8_PrimerTones_r2_timing_export.mid` contains 30 FM8
   tracks (A–E for each of six lanes), plus conductor and Liquid Strings tracks.
   Jon confirmed **combine A–E within each lane** on September 21. Do not
   distribute one voice per phone. This export is a candidate timing
   source, not yet reconciled against the current saved master.
3. Current Logic master includes chromatic extraction material in Alto L1
   Voice E and only the later original region (Logic bar 115 onward). Do not
   silently treat that chromatic scale as production primer notes.
4. Native Save As was initiated to the separate
   `Flashlights-in-the-Dark_V36_Clean-Electronics_Render-Revision_2026-09-21_r1.logicx`
   in `DAW-Production/Logic-Working`. The package exists, but subsequent Logic
   accessibility and screenshot calls repeatedly timed out. Its save completion
   and reopen have NOT been verified. No isolation edits or bounce were made.
   The working master and original September 7 source remain preserved.

Musical approval, phone assignments, actual discovery, output failure/STOP
tests, ensemble timing, full traversals and soak acceptance remain release gates.
