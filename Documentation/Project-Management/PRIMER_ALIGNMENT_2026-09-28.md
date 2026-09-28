# Primer alignment checkpoint — September 28, 2026

## Release hold

Jon explicitly paused BOTH iOS and macOS TestFlight uploads pending his listening approval. Do not resume uploads merely because tests or builds pass. No upload was submitted during this checkpoint; an iOS Xcode archive was created before the hold and is now stale relative to the Dry calibration.

## Timing and listening reference

The earlier unanswered additional 50 ms request was not applied. Source and the local Mac/iOS build bundles matched 1.3 quarter notes plus 440 ms anticipation. The superseding request advanced all 1,035 attacks another 40 ms, to 1.3 quarters plus 480 ms. Electronics, lights, stems, and other transport data were checked unchanged.

The Mac Primers fader previously loaded only a Dry stereo render; its bank selector was not connected. It now has distinct Dry and Normal renders, scheduled on the same transport, and switches their gain without restarting playback. Jon subsequently reported Normal aligned but Dry not aligned. Normal is now the preserved listening reference; its render SHA-256 is f4e322decb601bdfa8e91a4eedbd1c78716397922a5646b0bd4fe2faf7d66d61.

## Dry correction candidate

The sample attack envelopes differ by pitch. `measure_primer_bank_alignment.py` measures the first 30 ms sustained above 10% of peak 10 ms RMS for all 47 pairs. It produces per-note Dry offsets (-360 to +570 ms), matching that landmark to Normal without editing either sample's waveform. This threshold is a reproducible acoustic proxy, not proof of identical perceived timing. Composer listening approval remains required.

The canonical plan carries these offsets; the Mac Dry render and phone Dry schedule both consume them. Normal uses the original corrected event time. Asset hashes invalidate stale calibration. Dry render SHA-256: 8477405efcf03ca8cad6cbb462e881a6c12ac9b8ca1635ddc06bf4df0dcff888. Normal render bytes were verified unchanged.

## Evidence and limits

- Targeted generator tests pass, including complete bank coverage and calibrated attack landmarks.
- Mac build and 36 unit tests pass; controller restarted after regeneration.
- Flutter tests pass; release build verification recorded separately from installation.
- USB installation was refused because the iPhone was unavailable. This is not TestFlight installation evidence.
- Jon's alignment observations refer to Mac playback; no new physical iPhone playback confirmation is established.

## Superseding checkpoint: common within-file attack landmark

The earlier pairwise correction above was superseded by Jon's request to align ALL playback samples internally. `align_primer_sample_attacks.py` preserves the original 94 MP3s under `DAW-Production/Exports/primer-alignment-originals-2026-09-28`, adds silence without trimming their tails, encodes playback derivatives, and decodes/rechecks each output. The proxy now uses 10 ms RMS with a 1 ms hop, sustained for 30 ms above 10% of peak RMS. Measured output landmarks are 1085–1086 ms: a one-millisecond spread, not a claim of identical physical transients. Per-sample cue compensation preserves the original Normal acoustic landmark relative to the score. Normal render bytes are consequently no longer identical, though its intended musical landmark is preserved.

Both banks use compensated render and phone cue times. Phone start-from-playhead supports seeking past added silence when the upcoming attack still lies ahead; missed preparation wake times execute immediately only if the native attack deadline is still in the future. Updated iOS release and Mac builds pass, and all 41 Flutter tests pass. Physical verification of this seek path remains outstanding. USB installation failed earlier; no wireless install succeeded.

Jon's latest musical requirement is alignment to the FULL score tempo grid, including valid triplets/sixteenths, superseding the temporary quarter/eighth restriction. The score changes from quarter=102 to quarter=72 at measure 30, quarter 116, timeline 77.794352941 seconds. The existing generator integrates the tempo map correctly across that boundary. A 1.3-quarter advance spans 764.706 ms in the first region versus 1083.333 ms in the second, plus the fixed 480 ms. Sample calibration alone does not prove these empirical offsets meet the new grid requirement. Clarification is pending whether the acoustic landmark should be on the written note onset or a specified number of beats ahead; do not silently quantize notes or claim grid acceptance.

Wireless diagnosis: Mac is bound to UDP 9000 on the selected en0 Wi-Fi interface. Xcode's run destinations do not include the physical iPhone; Device Hub and devicectl report it unavailable. A fresh wireless install is blocked by device reachability/pairing before app installation. Same Wi-Fi name alone does not establish reachability. No security/network settings were changed. TestFlight remains explicitly held, with no uploads submitted.

## Latest authoritative target and local candidate

Jon clarified that “transient” means the perceived terminal/pre-cutoff arrival, NOT the initial audible onset. He then specified that this ending peak coincides with the corresponding sung Light Chorus written note onset, including triplets/sixteenths and tempo changes. The earlier onset-threshold calibration is explicitly superseded, not accepted. Its generator and calibration are preserved in the terminal-peak audit directory.

Current canonical empirical advances are both zero. The terminal-peak generator uses a paired Dry cutoff (largest 50 ms energy loss in the original note body), then the maximum 10 ms RMS at 1 ms resolution in the preceding 120 ms; Normal includes an additional 80 ms around release to accommodate the wet attack, excluding much later reflections. This is an explicitly provisional proxy for perceived arrival, not perceptual proof or the absolute largest waveform sample. Original envelopes and tails remain intact; derivatives add silence and are decoded/rechecked. The 94 derived file landmarks measure 1751–1752 ms, with individual measured offsets compensated in scheduling. No sample clips. The originals' hashes are unchanged.

Mac mono downmix can move the measured peak, so the stereo-monitor generator measures the actual mono contribution before panning and uses that offset independently. Its report records each monitor sample's peak. Both banks now aim at score note onset. The 2,070 bank/event checks match canonical score timing within 0.000471 ms of arithmetic rounding; this does not measure physical playback or prove perceived arrival. The metronome uses the same timeline beat origin and tempo map.

Current local builds pass; 41 Flutter tests and 37 Mac unit tests pass. Both local Mac render banks regenerated and the controller restarted. The iOS release bundle's 94 samples and transport bytes match current source, but the iPhone remains unavailable in Xcode/Device Hub and no fresh wireless install occurred. Both store uploads remain held until explicit listening approval; nothing was submitted.

A separate Demon Core bug was repaired: the fader level persisted while its independent enable flag defaulted off. Enable now defaults on and persists deliberate changes. A regression test verifies enabled/disabled level behavior across reconstruction. This is a confirmed state mismatch, not proof that every possible audio dropout is resolved.

Read-only runtime query: Mac built-in output 512 frames at 48 kHz = 10.667 ms. Apps do not explicitly configure hardware I/O buffer duration. Phone runtime buffer unmeasured while unavailable. Live phone start lead is max(500 ms, cue lead) plus required negative seat-offset allowance; primer native scheduling lookahead is 250 ms. Mac-only monitor compensation was discussed but not implemented or changed; audio/playhead currently follow the shared start anchor, separate from per-seat audio/light offsets.

## Local monitor compensation implemented

Following Jon's explicit authorization, the Mac playback view now exposes “Mac audio & playhead delay”, 0–2000 ms, default zero and persisted. Positive values delay local audio, timeline/playhead, and beat labels while the underlying transport position, preparation and phone timestamps retain their shared clock. Settings are editable while stopped to avoid time jumps. Stop/pause remain immediate; tests cover delay/persistence/clamping and immediate cancellation. Live phone telemetry/acknowledgements are not artificially delayed. Visual refresh remains 10 Hz, so this is not a claim of millisecond display precision. All 38 Mac tests pass; the relaunched UI shows the new control at zero. No hardware-buffer changes were made.

## Wired recovery after wireless-unavailable state

Jon explicitly reconnected the iPhone by cable and authorized setup toward wireless operation. Apple now reports paired, Developer Mode enabled, transport wired. The current corrected release app was successfully installed and launched through Xcode's device tooling. This does NOT establish a wireless installation or discovery. The conductor still showed zero online phones at the subsequent check. First-run bootstrap awaits Camera permission before starting UI/networking; Local Network access is also needed. Jon was asked to respond to prompts, leave the app open, and unplug so wireless transport can be verified separately. No wireless success or physical playback is claimed. Xcode Device Hub screen sharing is unavailable on this iOS 26.5 device because that feature requires iOS 27; this is separate from application installation.

## Matching mixer / scroll checkpoint, September 28

- Added independent Liquid Strings to both matching vertical mixer banks, including saved phone gain and L/C/R mutes. Reference remains available. Verified the isolated normalized strings source hash before packaging; all twelve packaged stem hashes match the signed release bundle. Phone continuous-audio window now allows five voices.
- Mac monitoring uses AVAudioEngine player nodes into a shared mixer with master output gain. Actual bus stereo sample peaks and a resettable clipping latch are shown only as Mac measurements at 10 Hz. No phone-output meter is claimed. Phone master continues to multiply every component gain, including primers and strings, so zero mutes every component without restarting playback.
- Replaced obsolete Recorded effects/Jingling-foley wording with Demon Core, retaining source files. No source audio deleted.
- Removed the explicit transport.pause from horizontal timeline scrolling. Vertical-dominant scroll gestures still pass to the enclosing scroll view. This fixes a definite stop path (including diagonal gestures classified as horizontal); a complete physical two-finger regression remains unverified because concurrent screen input interrupted CUA.
- 40 Mac tests passed, including real offline mixer summing/master mute and stereo clipping latch tests; 41 Flutter tests passed. iOS release build 729.4 MB installed successfully through USB before disconnection. Mac relaunched and live stereo meter activity observed while playback advanced. Latest test-only visibility change does not alter running behavior.
- With USB unplugged, CoreDevice reports the paired iPhone unavailable and the controller reports no connected phones. Device Hub has Pair Nearby Device but no Connect via network checkbox in inspected device controls. Developer Mode already enabled. Mac LAN route uses en0, address 192.168.0.224; VPN is also active but not established as cause. Phone IP/Local Network permission requested to isolate reachability from discovery. No VPN/network changes made.
- Primer terminal-peak alignment, local monitor delay, immediate STOP, and Demon Core enable persistence preserved. Both TestFlight uploads remain on hold; no email sent.

## Vertical meters and Mute/Solo refinement

- Matching master strips now place vertical L/R segmented meters immediately beside the fader. Actual Mac meter colors: green below -18 dBFS, yellow from -18, red from -6; each stereo side has its own latched full-scale clip dot, click either to reset both. This is digital sample clipping, not an intersample true-peak or acoustic measurement.
- Every component in both banks has saved Mute and Solo state independent of its fader and independent of the other bank. Multiple solos are additive; Mute wins over Solo; a soloed channel at zero remains silent. Phone operations send effective component gains through the existing acknowledged mix command, leaving the saved fader values intact.
- Phone master meter slots explicitly show N/A and unavailable telemetry, not a copy or estimate of the Mac. Genuine phone summed-output meters remain unimplemented: the phone uses independent AVAudioPlayers, so individual player meters cannot establish the mixed waveform or clipping. This requires a shared phone mixer and output-status protocol extension, plus physical validation.
- 41 Mac tests pass including mute/solo restoration, additive solos, priority and unchanged gains, plus per-side clip latch. Controller relaunched and both matching banks visually inspected. No new phone binary is required for controller-side mute/solo; previously installed Liquid Strings build supports those gain commands. End-to-end phone check remains blocked by wireless reachability.

## Meter motion refinement

- Master meter presentation now targets 60 updates/second using a common-runloop timer and a separate observed master-strip object. No 60 Hz publications on MacAuditionMixer or ConsoleState; main playhead remains 10 Hz.
- Audio callbacks use Accelerate peak extraction and retain maxima until consumed, so a short peak cannot disappear merely because a quieter audio buffer arrives before a display tick. Clip latches are independent of consumption and preserved on STOP.
- Continuous green/yellow/red bars use immediate attack, 18 dB/second release, and a white one-second peak hold marker with 12 dB/second release. Phone meter regions remain unavailable/inactive.
- 42 Mac tests pass including peak retention, ballistics, clipping, mute/solo and shared output gain. Relaunched current build and observed active colored L/R meters and hold markers during playback. Configured 60 FPS is a target, not measured rendered-frame proof.

## Wireless connection resolved on main Wi-Fi

After Jon moved both devices from guest Wi-Fi to the main Wi-Fi network, CoreDevice reports the paired iPhone connected with Transport Type localNetwork (not wired). Mac en0 address changed to 192.168.0.228. Independently, the running controller reports 1/36 phones online, 0 prepared. No playback started. Both development wireless access and app discovery recovered without disabling Tailscale or changing pairing; this strongly implicates the guest-network path but does not prove the router's exact isolation policy. Latest Liquid Strings release was already installed successfully; controller-only meter/mute changes require no new phone binary. TestFlight holds remain.

## Upload authorization and USB deferral

Jon explicitly released the TestFlight hold and requested fresh Xcode uploads of iOS first, then macOS. Build 16 is being prepared. Physical five-channel playback and STOP remain unverified; authorization to upload does not imply concert readiness. No chorus email is authorized. USB experiments have been removed from runtime source and preserved under Operations/Prototypes/usb-transport-deferred; the standalone helper is inactive.

## iOS build 16 uploaded

Fresh Xcode archive `Flashlights-iOS-1.1.0-16-USBDeferred.xcarchive` passed after all 41 Flutter tests. The archive includes all 12 monitor stem files with matching SHA-256 hashes and all three Demon Core routes with matching hashes, plus the 1,035-attack primer schedule. Xcode Organizer confirmed `flashlights_client 1.1.0 (16) uploaded` on September 28 at 11:13 AM America/Chicago. ContentDelivery reports `UPLOAD SUCCEEDED with no errors` and that the uploaded package is processing. This is Apple intake evidence, not TestFlight tester availability. App Store Connect browser is signed out. The full beat-rehearsal preparation path currently explicitly requires iOS; do not claim Android parity from Flutter packaging. Mac 1.1.0 (16) archive also succeeded (Intel and Apple silicon); its separate upload is in progress.

## macOS build 16 uploaded

Xcode Organizer independently confirmed `FlashlightsInTheDark 1.1.0 (16) uploaded` after the successful universal Mac archive. Both fresh build 16 uploads have now been accepted by Apple. TestFlight processing completion and tester-group access remain unverified because the browser requires sign-in. No chorus message was sent. No new physical five-channel playback/STOP claim is made.
