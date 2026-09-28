# Available-ensemble candidate 17

September 28, 2026. Local development candidate, not uploaded. Both iOS and macOS 1.1.0 (16) were previously accepted by Apple and remain the independent release baseline.

## Operator contract

The primary beat-based transport now admits ready available phones independently, instead of requiring a fixed cohort. Online phones are included automatically; the operator may exclude individual phones. Discovery is not permission to play. Background preparation checks identity, unique seat/role, content hash, native outputs and fresh clock. Play starts ready phones; other eligible phones prepare and join separately. A single phone's preparation, start acknowledgement or mix failure does not call global STOP or cancel healthy phones.

Legacy section transport retains its historical all-36/two-or-six bench contract under Advanced; it is no longer the primary toolbar workflow. Its package approval requirements are not a hidden override for this separate available-ensemble transport.

Lower-left counts distinguish Online, Preparing/Joining, Ready/Playing and Needs attention. Hover gives reasons; per-phone rows show status. Registration badges remain human-maintained records, separate from live availability.

## Recovery and timing

- A missing conductor heartbeat stops only the disconnected phone after eight seconds. Explicit operator STOP remains latched across reconnect and requires Fresh session; link loss alone does not set or clear that latch.
- Returning phones validate again and receive a start at a future score beat, using the actual tempo map and at least one second of scheduling lead plus any negative seat timing offset. Preparation is not repeated every beat for healthy players.
- GO supplies an exact score position. Continuous sources seek relative to their source origin and use an 80 ms native fade on rejoin. Lights restore the state at that position. Primer events whose terminal landmarks have elapsed are skipped; samples already in progress may seek forward only to deliver a still-future landmark. Late primer scheduling is skipped instead of replaying missed notes.
- Clock admission requires a recent sample, RTT at most 100 ms, and two stable phone calibrations. Running updates slew at most 2 ms/sample; a discontinuity over 50 ms cancels that phone's work for revalidation. Eight seconds without fresh calibration also stops that phone. Already scheduled native starts remain monotonic.
- Per-phone retries use exponential delays of approximately 2, 4, 8, then 15 seconds, with a small slot-derived stagger. Successful playing phones do not enter this retry path. Preparation ACK timeout is 20 seconds; other ACK timeout is four seconds. Existing same-identity packet retries and session/sequence/STOP checks remain.

## Evidence and limits

45 Mac tests passed, including a sweep of future-beat selection across the score and delays from zero to two seconds, bounded repeated-loss backoff, clock admission and STOP clearing recovery without changing saved mix. 42 Flutter tests passed, including repeated local cancellation/reconnect after explicit STOP and existing duplicate/stale-message, corrupt-package and native-preload safety tests. Both local builds succeeded. These are model/unit tests, not a multi-device packet-loss soak or acoustic synchronization measurement.

Native audio-clock rate drift is not yet measured or continuously corrected. Android full beat-rehearsal playback is not implemented; the new admission path explicitly asks for the iOS candidate capability rather than claiming Flutter implies parity. USB remains deferred and excluded. Physical start/stop/rejoin, audible fade, per-role output, clock disturbance and multi-phone/concert validation remain required. No chorus email or candidate-17 store upload is authorized by this implementation checkpoint.

## Local verification checkpoint — September 28, 11:37 AM

Candidate 17 installed and launched on the physical iPhone; devicectl launch succeeded again at this checkpoint. The rebuilt Mac candidate launched (PID 97715), and its updated online/ready header was visibly verified. All 45 Mac tests passed after stale idle-readiness recovery and isolated-TEST exclusion fixes. Prior 42 Flutter tests and iOS release build passed. The 100 ms phone-mix debounce is preserved.

The controller currently shows zero online phones. Physical playback, drop/rejoin, and STOP-across-reconnect remain unverified; a phone-screen status report is requested. Native UI inspection works, but attempted controller clicks return noWindowsAvailable, preventing further controlled UI testing at this checkpoint. No new store upload or chorus message was sent. Multi-phone reliability, continuous audio-clock drift correction, and Android transport parity remain outside the verified result.

## Authorized upload round

Jon explicitly authorized uploading the resilience changes despite outstanding physical validation. The recovery timer was corrected to start with the network, rather than only when show mode changed. Mac tests remained 45/45; Flutter tests 42/42. Both 1.1.0 (17) archives succeeded. During the iPhone upload Jon requested Flutter marketing version 1.2.0. Organizer Cancel was used while that upload was still processing, before any success confirmation. Flutter source is now 1.2.0+18 and Generated.xcconfig confirms 1.2.0 / 18; a new archive is being generated. Mac remains 1.1.0 (17).

Discovery is not resolved: phone reports Finding the conductor / Not connected yet. Mac is bound UDP 9000 on selected en0, now 192.168.0.224. No router/VPN changes or physical sound/light tests were performed. Raw packet capture is unavailable without additional system privileges. Build16 archives remain intact; USB transport remains deferred.

The corrected iOS archive succeeded and its actual Runner.app Info.plist was checked: com.keex.Flashlights-ITD-Client, 1.2.0, build 18. Xcode Organizer confirmed `flashlights_client 1.2.0 (18) uploaded` at 11:50 AM. The superseded 1.1.0 (17) attempt has an explicit UPLOAD CANCELED ContentDelivery result. Mac 1.1.0 (17), Intel and Apple silicon, is now submitting separately. App Store Connect browser remains on login with authResult=FAILED, so processing completion and tester access are not verified.

Final upload evidence: Xcode Organizer confirmed Mac 1.1.0 (17) uploaded at 11:53 AM, after iPhone 1.2.0 (18) at 11:50 AM. Both platform uploads succeeded. Chrome App Store Connect is now authenticated; iOS 1.2.0 (18) was directly observed as Processing. External-group inspection shows only 1.0.5 (14) in Testing, not the new build. Thus the earlier login blocker is resolved, but new tester access is not yet established. No email was sent and no new physical output success is claimed.
