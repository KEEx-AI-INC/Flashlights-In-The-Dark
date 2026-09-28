# Primer-tone debug integration — 2026-09-21

> Later premiere-readiness update: the historical channels 1–9 / 54-slot
> keyboard and MIDI routes are now blocked when the V36 package is loaded.
> They must not be mistaken for the approved six-lane topology. Normal/Dry
> auditions use isolated TEST; production MIDI restoration remains incomplete
> until the new package routing/preparation contract is implemented. See
> `PREMIERE_DEVELOPMENT_2026-09-21.md` for current status. The bullets below
> preserve the earlier integration evidence, not current production approval.

- Installed 45 normal and 45 dry MP3 files in both app resource directories. `Short3` through `Short47` map to MIDI pitches 39–83; dry variants use `_dry` before `.mp3`.
- Every encoded file decodes to 192,000 stereo frames at 48 kHz (four seconds), with a linear 500 ms fade from 3.5 seconds. Individually normalized after MP3 encoding to approximately -1 dBFS at 4x oversampling. Both built app bundles were checked against all 90 source hashes.
- Dry source: Logic bounce `FM8_Chromatic39-83_Dry_3secNotes_4secGaps_r1.wav`. QRS inserts on the Primer Tones bus and Stereo Out were bypassed, then restored. FM8, C4, mastering and EQ were unchanged. The validated dry set is `FM8_PrimerTones_Dry_r2_4sec_500msFade_Normalized` in the local MusicProduction folder, with its manifest. Original app assets are backed up there under `PrimerTone_AppAsset_Backup_20260921_031445`.
- Restored existing incoming MIDI group/sample-index protocol (channels 1–9). Both old duration banks select the new short samples; only indices 3–47 are available in this set. These are sample-index MIDI commands, not direct pitched MIDI notes. Existing routing and armed/panic authorization remain in effect. Note-off does not truncate the four-second one-shot; STOP/panic stops local playback.
- Controller button selects Normal or Dry for subsequent MIDI primer triggers, both locally and in phone filenames. Phone assets are now included in Flutter's bundle manifest.
- Mac Debug build passed. iOS Debug build passed with a command-line-only `IPHONEOS_DEPLOYMENT_TARGET=15.0` override required by Xcode 27; release project settings were not changed. Existing 33 Flutter tests passed, then all 12 OSC listener tests passed including the new dry-filename case.
- Current generated V36 runtime consistency check passes, but `runtimeReady` remains false: current clean electronics and six primer section exports have not been bound. The individual pitch bank does not replace those section exports. Do not describe full-show GO, network pairing, or physical playback as verified from these build checks.
