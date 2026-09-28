# Concert readiness runbook

Updated September 11, 2026. **Development candidate, not released or concert-ready.**
This replaces the March 28-device/V26 assumptions. Consult the release manifest
and implementation log for actual build, installation and physical evidence.

## September 28 local resilience candidate

The primary beat-based workflow now uses per-phone available-ensemble admission; see [AVAILABLE_ENSEMBLE_RESILIENCE.md](AVAILABLE_ENSEMBLE_RESILIENCE.md) for the updated contract, bounded recovery policy and evidence limits. The older fixed-cohort section workflow below remains under Advanced and must not be confused with the primary Play phones path. Candidate 17 is local only; uploaded build 16 remains the store baseline.

## Historical section candidate

- Matched iOS/Android/macOS versions: 1.1.0 build 14; protocol v2 plus
  release-v36-rehearsal-1 capability and exact V36 package hash.
- Generated map: 23 proposed live sections covering the opening through final
  tail, the 141-measure V36 score, and September 9 held light states.
- Current package is runtimeReady:false. The 138 clean lane/section audio files
  and musical transition/routing approvals are missing; it cannot arm. Legacy
  V26 and tour-cut profiles are inactive historical references.
- Thirty primaries and six reserves. Reserve slots are 2, 6, 15, 19, 27, 31—not
  the final six slot numbers. Sound assignments remain independent of lights.
- Strict readiness requires all 36 anonymous endpoints, matching session,
  capability/hash and selected prepared section, fresh calibrated clocks, no
  duplicate assignment, available torch and built-in speaker with media volume.
  A heartbeat does not authorize playback; there is no readiness override.
- Verify assigned-lane content, then prepare current/next sections with at most
  two active overlapping electronics voices. Automatic reserve takeover is absent.
- Audio remains natural fixed-rate. Tap tempo is reference-only; no v3 transport,
  AI cue firing, automatic loops or automatic fixed-playback fallback is enabled.

## Operator flow

1. Ethernet from nomad-01 to the dedicated router. Select the actual Ethernet
   interface in the controller. Keep phone apps foregrounded, with content local.
2. Confirm anonymous assignments, build/package, phone speaker/volume and brief
   sound/light tests. Cold-start the entire setup without internet.
3. Start a fresh session, select section, Prepare, wait for exact-section readiness,
   Arm, then GO at Clare's entrance. Previous/next select; they do not fire.
   Hold-next governs preparation, not an audio sustain or musical loop.
4. Use taps as an operator reference and intensity for the live light cue.
   Audition tails before closely spaced entrances.
5. Stop latches, disarms, cancels pending/repeating work and sends repeated
   broadcast plus known-device unicast stop messages. Phones stop sound/torch
   even if preparation failed.
6. Recover deliberately with Fresh session, Prepare and Arm. Rejoining the stopped
   session cannot resume playback. Never replay missed attacks.

### Explicit two-/six-phone bench sessions

Disarm first. Expand Physical bench, enter exactly two or six actual matching
discovered slots, and start a new BENCH session. Their slot/device identities are
pinned; wait for new-session discovery, Prepare, Arm Bench, then GO. Package
approval, clocks, native readiness and exact-section checks remain mandatory.
There are no synthetic phones and no production override. Missing phones are
rejected. Returning to PRODUCTION 36 starts another fresh session. Scope is
visible in the UI and exported receipts; subset evidence is not ensemble evidence.
Bench operation is still blocked by this package's missing audio/approval.

## Transport safety

One controller is authoritative per session. Discovery/all-stop can broadcast;
normal cues use unicast. The v2 envelope is slot, protocol, session UUID, sequence,
cue UUID, sent-at milliseconds and payload. Retries retain identity and payload.
ACKs correlate session/cue/sequence/slot/epoch and acceptance/failure; they do not
prove physical output.

Clock offset is conductor minus phone, added to the phone clock. Convert execution
times to monotonic deadlines. Stop/disconnect/session changes cancel delayed starts.
Stale section commands are discarded, not played late from their beginning.
Local diagnostics can contain device/network identifiers: redact before sharing
and do not commit singer names or real device identifiers.

## Gates still required

- Confirm current Logic source, export clean electronics and exactly six primer
  lanes, audition boundaries/anticipations/M104/final tails, and bind approved
  sources. Follow V36_AUDIO_ACCEPTANCE.md.
- Package/sign both phone platforms and Mac; reopen/verify tester access. Actually
  install using ordinary TestFlight/Play tester accounts. Compilation is not
  distribution or installation evidence.
- Physical tests: scheduled cue then stop; overlapping output stop; interrupted
  preparation; disconnect/reconnect/restart; wrong package, missing/corrupt assets,
  duplicate assignments, unavailable outputs and reserve readiness.
- Traverse all sections and restart each on two, six, then all 36 phones. Measure
  button-to-light and button-to-sound separately from network acknowledgments.
- Three full ensemble traversals and 45 minutes of operation before concert freeze,
  Jon/Clare's musical approval, and Monona Terrace audience-position listening.
  A click does not fix insufficient phone volume or balance.

Targets, not measurements: section-release physical response p95 <=200 ms and
across-phone spread <=40 ms; premiere <=100/30 ms. Zero duplicate attacks or output
after latched stop. Close-mic measurements and room listening are separate tests.
Review flashing-light suitability with the production team; rendering is not
audience-safety acceptance.

## Verification and release record

Operations/Scripts/build_show_runtime.py --check verifies generated copies.
After audio approval, supply the same --audio-manifest used for generation.
Operations/Scripts/verify.sh runs package, frozen-version, Flutter, Mac and
transport-model checks. The soak model now defaults to 36 clients; it is not the
native apps, real Wi-Fi or physical output.

Operations/Scripts/record_rehearsal_release.py --write refreshes exact source and
package identities while retaining evidence. A dirty base revision alone is not
a reproducible released source revision. Record artifact hashes, signing, actual
installation and measured results explicitly.

Operations/Tools/analyze_physical_timing.py validates physical capture data and
calculates separate sound/light p95 latency and ensemble spread. Its documentation
defines capture/timebase/cohort requirements and a 100-trial engineering sampling
convention; synthetic fixtures and undersized samples cannot certify acceptance.
No physical data have been collected here.

Installed toolchain/dependency locks are preserved. Forced ad-hoc iOS signing and
archive-time version mutation were removed. Unsigned/ad-hoc builds are not a
substitute for distribution signing.

Current full-build status: signed Android AAB/APK built; APK signature, 1.1.0/14
and embedded package verified. Mac unsigned Release built and clean UI checked
with network disabled. Full iOS build is blocked by missing platform support;
Xcode offers a 10.6 GB component. With 17 GiB free, installation awaits a scoped
storage plan. iOS native typechecking is not an app build or device test.

## Schedule and fallback

The previously inspected iOS invitation was closed; new store installation is
unverified. TestFlight builds expire after 90 days and external testing can need
review. Prepare a fresh November candidate; September may not cover the concert.
[Apple TestFlight guidance](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/)

September 14 is an ambitious full-show attempt, not a promised release. September
28 targets 36-phone evidence; November 2 selects the demonstrated mode; November
16 freezes only after acceptance. Prefer tested simplified live cues if a gate
fails. Fixed playback must be rehearsed separately and must never take over
automatically after live tempo has diverged.
