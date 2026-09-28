# Official 1.2.0 source checkpoint — September 28, 2026

This is the official source snapshot for the mobile 1.2.0 rehearsal release and
its companion controller development. It is not a claim of concert readiness.
Earlier chronological development notes describe earlier states; this checkpoint
supersedes their release-status statements.

## Distribution checkpoint

- Android 1.2.0 (18): Google Play internal testing reports available to internal
  testers. The signed AAB SHA-256 is
  `1d9159cb1692d584a65e6ec9de81392bc20f01cb091aa25b678e684340d1a2ba`.
- iOS 1.2.0 (18): uploaded and assigned to the external TestFlight group;
  **Waiting for Review** at the last verified checkpoint. Older 1.0.5 (14) remains
  Testing. Group membership does not prove installation or latest-build access.
- macOS remains separately versioned at 1.1.0 (17), uploaded earlier. The latest
  local controller source contains further integration changes; the earlier
  uploaded Mac binary must not be described as containing every change here.
- This source checkpoint includes Android compatibility work made after the iOS
  upload. It does not assert byte-for-byte reconstruction of every uploaded app.

## Included functionality

The controller supplies private singer identities, saved seat roles and routing,
paired vertical Mac/phone mixers, component and seating-region controls, saved
levels, automatic preparation and shared-time rehearsal starts from the playhead.
Phones play bundled electronics, voice-part Cantamus stems, primers, metronome
and reference locally. Stop, cancellation, re-preparation and available-ensemble
readiness are explicit protocol behavior. UI refresh is throttled separately
from cue timing. Per-seat settings distinguish singer part from smartphone role.

Native iOS primer scheduling and Android native preparation/scheduling are
included. Android uses AudioTrack static PCM for primers and MediaPlayer for
continuous sources, with monotonic future deadlines, seek, late-start rejection,
component gain changes and cancellation. Android scheduling is not a claim of
hardware-timestamped sample-accurate starts. Network ACKs are not physical-output
measurements.

Audio includes normalized playback derivatives, the expanded low primer bank,
Demon Core channel routes and generated transport manifests. The current primer
calibration targets the terminal peak at written score onset; canonical empirical
beat and millisecond advances are zero. Earlier incremental timing requests are
superseded by that calibration. Original DAW sources remain separate from runtime
copies. Private Mac audition files are generated into application support and
are not checked in; regenerating these requires the original authorized DAW
sources described by the preparation scripts.

Android AAC derivatives avoid unsupported lossless files. Android transport
manifest SHA-256:
`26a99e891484c2f09a9d14ecb30a78e865cf2c262ef260fdaf806e66e1e04b4b`.
AAC conversion is decoded and verified; inherited source peak metadata does not
constitute a new true-peak measurement of the lossy derivatives.

## Validation and limits

- Flutter: 42 tests passed at the release checkpoint.
- macOS: latest local build succeeded; 45 unit tests passed at the earlier
  checkpoint. A UI test runner initialization timed out, so no complete UI-suite
  pass is claimed.
- Android API 36 emulator: native instrumentation passed, loading all 145 primer
  MP3 assets and exercising continuous-source seek/start, gains, stop and restart
  cancellation. This does not establish audible speaker or physical torch timing.
- Earlier physical iPhone isolated Normal/Dry sound and light were confirmed by
  the operator. This is not verification of every expanded mixer channel or
  ensemble start/stop/restart behavior in the latest release.
- Physical Android validation, full-ensemble clock/drift/latency measurements,
  dedicated-router rehearsal and sustained performance acceptance remain open.

Private roster records, tester addresses, device identifiers, signing keys,
local SDK paths, temporary build products and unrelated score/demo edits are
excluded. See `TESTER_ACCESS_FOLLOW_UP_2026-09-28.md` for the sanitized tester
coverage checkpoint. No new choir message or invitation is implied by this commit.

## Source audit checks

The legacy section-package validator still reports `runtimeReady: false` because
clean section exports have not been bound; that gate is distinct from the newer
beat rehearsal transport. The whole repository Python discovery also encounters
seven unrelated engraving/legacy-schema errors (missing pypdf, casting-break
validation, and an obsolete schema path). These are not claimed as passing.
The release-record test has been updated from stale Mac build 14 to build 17.

Final source checks: 42 targeted Python release/audio/timing tests passed; Flutter
analysis reported no issues and all 42 Flutter tests passed. Both beat manifests
match their canonical and Mac copies. All 30 continuous-audio manifest references
and 94 primer-bank hashes were verified against the staged asset paths.
