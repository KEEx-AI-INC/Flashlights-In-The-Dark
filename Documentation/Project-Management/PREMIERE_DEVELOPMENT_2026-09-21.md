# Premiere development checkpoint — 2026-09-21

Status: **partial implementation, not concert-ready**. No production, seating,
audio-routing or musical acceptance was granted by this work. Existing manual
changes, Logic originals and archived assets were preserved. Nothing was committed
or published. Names are stored in private local files, not in this document or
the general application bundles.

## Follow-up: source selection, participation and iPhone recovery

- Jon authorized removal/reinstallation of only the Flashlights iPhone app.
  Uninstallation and fresh installation succeeded; the client was visibly
  launched with a Flutter debug connection. Its local assignment reset to the
  default endpoint. It is still searching for the controller: installation and
  launch do not prove live pairing or output.
- Jon selected the open September 7 Logic session. A renamed native Save As
  working master now resides in `DAW-Production/Logic-Working/`, with original
  preserved, 53 copied audio hashes verified and successful close/reopen.
  That folder's README is the working-source index. Source ambiguity below is
  resolved; export/package/musical acceptance gates are not.
- A separate private participation registry now records prospective (purple
  plus), confirmed (green check), and witnessed working (gold star) statuses.
  Nine named confirmations and three named prospects were recorded from Jon's
  explicit instructions, with setup notes retained. Names/seat-status records
  are not checked in. Unspecified people remain unmarked.
- Two composer-supplied phone gold stars are pinned at the lower right. These
  record Jon's reported witness status, not automatic live readiness or new
  endpoints. No singer/phone routing assignment was inferred.
- Registration status, setup note and evidence are editable in the private
  roster sheet, independently of approved seating. New persistence/permissions,
  invalid-seat/duplicate-phone and round-trip tests pass; 27 Mac tests passed.

The earlier checkpoint below remains a history of the first development pass;
the follow-up supersedes its source-selection and iPhone-installation blockers.

## Implemented

- Native full-screen entry once per Mac process, saved-display preference with
  current-display fallback, visible full-screen command and Control-Command-F.
  Escape retains priority as emergency STOP. Roster editing suspends transport
  shortcuts; normal text fields are excluded from keyboard cue capture.
- Clare's four-row, fifteen-column arrangement, including the empty first-row
  position and the three location labels. The local 59-seat transcription is an
  explicitly unreviewed draft. No singer-to-phone assignments were guessed.
- Private import/save/review editor with stable seat IDs, duplicate/shape checks,
  explicit approval and cross-voice routing warnings. Seat position does not
  rewrite the package audio lane. Approved-revision distribution and physical
  phone identity binding are **not yet implemented**.
- Intended-light rendering from the dispatched event, time, target phones,
  intensity and authored held/linear keyframes; separate bounded phone output
  reports at 500 ms, stale after two seconds. Reports are software/native status,
  never measurements of physical light. Offline preview cannot transmit and
  requires approved assignments. Hardware modulation rate was not increased.
- Pinned current/next, Prepare, Arm, GO, STOP, connection summary and Normal/Dry
  controls. Mac audio monitoring defaults off. Expensive legacy controls are
  hidden behind an explicit advanced-controls action.
- Performance-network selection, saved interface pinning, fresh-session action
  and actionable diagnostic errors. Actual logs showed an unreachable auxiliary
  interface followed by a closed shared UDP channel. Selecting Wi-Fi restored a
  live UDP socket; this is not proof of phone pairing or end-to-end delivery.
  Replaced-socket closure is distinguished from failure of the current socket.
- Isolated TEST capability, explicit connected-phone selection, four-second
  Normal/Dry primer audition and brief light test. TEST excludes production
  preparation/arming, respects STOP and cancels on stale phone feedback. Local
  phone practice/test output is blocked while operator TEST is active.
- Actual primer preloading with the 90-file hash manifest, strict native playback
  result handling, cancellation checks around awaited audio activation, and
  failed rather than successful acknowledgments when native STOP/torch output
  fails. Historical MIDI/keyboard routes are blocked in V36 pending approved
  six-lane external-MIDI routing; full MIDI restoration is **not complete**.

## Automated and build evidence

- Final Mac console visibly relaunched full screen with the private draft map,
  saved Wi-Fi selection, no current network warning and production disabled.
  Escape visibly latched STOP without leaving full screen. Control-Command-F
  exited full screen; it remained windowed until explicitly toggled back.
  Physical display removal and window reopening were not tested.
- Mac: 24 test cases passed in the latest unit-test run, including new roster,
  light interpolation, telemetry freshness and monitoring/preparation cases.
- Flutter: clean analysis; 35 tests passed. New TEST regression uses the actual
  bank hashes and verifies native playback failure, failed blackout and latched
  STOP rejection. Native channels are mocked in that test, not physical output.
- Android debug APK built. Device inventory reports no attached Android device.
- iOS Debug built through XcodeBuildMCP 2.7.0 using the same derived-data location
  and command-line `IPHONEOS_DEPLOYMENT_TARGET=15.0` override required by Xcode 27.
  The project still targets iOS 14; baseline/toolchain migration needs an explicit
  release decision. A build without that override fails under this toolchain.
- All 90 primer hashes match source, Mac resources, iOS resources and Android APK.
  Full decode of every source yields 192,000 stereo frames at 48 kHz (four seconds).
  Highest decoded sample peak is -0.994 dBFS. Existing 500 ms fade and oversampled
  peak provenance is recorded in `PRIMER_TONES_2026-09-21.md`; this check did not
  independently re-identify pitches or recreate the fade analysis.
- `git diff --check` passed. No cleanup of unrelated dirty files was performed.

Local build/test logs are under `/tmp/flashlights-*`; Xcode test result bundles
remain in DerivedData. They are local evidence, not durable release certification.

## Blocking decisions and unfinished work

1. **Source authority:** the open September 7 PrimerTones/Cantamus Logic session
   contains the chromatic-extraction setup; older V36 acceptance notes identify a
   September 9 LightShowSourceExtraction copy. Jon must identify the latest
   approved full-show session before a revisioned clean-electronics render.
2. **Assignments:** review names/voice labels and select the actual 30 active and
   six reserve carriers. The map remains DRAFT and unassigned. Approval must bind
   a revision, physical identity, light route and audio lane before production.
3. **iPhone installation:** device rejected the update with
   `PackagePatchFailed`: a delta update was submitted for an app placeholder.
   Removal/reinstallation requires permission because local app settings can be
   erased. No clean launch of this final phone revision has been verified.
4. **New audio package:** clean electronics, exact six-lane primer schedules with
   anticipations, separate bank hashes/routing, new negotiated package capability,
   section/MIDI mutual exclusion and complete preparation remain unfinished.
   The old mixed-section contract and `runtimeReady:false` remain in place.
   Do not use the obsolete mixed-section instructions as the new design.
5. **Personal phone UI:** private approved assignment delivery and the singer-only
   seat/name/role display remain unfinished. Current Flutter practice screens
   have not yet been replaced by that premiere-specific interface.
6. **Physical validation:** no verified one-phone TEST output, two/six/36-phone
   timing trial, physical Android run, three ensemble traversals, 45-minute soak
   or musical acceptance. No p95/spread or concert-readiness claim is justified.
7. **Remaining regression coverage:** display removal/reopening, delayed or
   reordered status, identity conflicts during TEST, disconnect/cancellation
   races, all section boundaries and overlapping scheduled primer/section tails
   need dedicated tests and physical confirmation.

## Recommended next order

Resolve source identity and iPhone recovery first. Demonstrate one-phone TEST
with independent listening/visual confirmation. Implement and test the new
separate-electronics/primer package and explicit routing revision before enabling
production MIDI. Then bind private assignments and personal phone UI, audition
M52 anticipations, M80–91, M104 and the last decay, and progress through the
two/six/36-phone tests. Keep operator-led cues and reference-only tempo taps.
