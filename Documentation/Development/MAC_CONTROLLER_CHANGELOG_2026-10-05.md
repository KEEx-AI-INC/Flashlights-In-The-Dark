# Mac controller changes through October 5, 2026

This audit distinguishes the phone build used for tonight's compatibility test
from the Mac's independently numbered releases. Private singer names, device
identifiers and operator records are excluded.

## Which “build 19”?

| Anchor | Verified evidence | Meaning |
| --- | --- | --- |
| **Mac 1.2.0 (19)** | Source checkpoint `34d3b8b852cde5194b5c1c76a1cf83283e53366f`, September 28, 2026, 16:49:10 CDT; retained Mac archive created 21:46:45 UTC that day | Earlier controller baseline; not the October 2 phone upload |
| **iOS 1.2.0 (19)** | Release commit `8688a29b9d4dcb652fdbbade6871d4096a732c98`, based on `178c44e`; archive created October 2 at 08:55:57 UTC; release report records upload accepted at **09:09:54 UTC** | The phone-19 compatibility anchor requested in the current investigation |
| **Mac 1.2.0 (20)** | Prior release-session record: upload accepted October 2 at approximately 09:11 UTC, delivery `2addaab8-8dba-4626-835f-399ef83a924d` | A later controller build; its original temporary archive was unavailable during this audit |
| **Mac 1.2.0 (21)** | Exact source manifest and signed archive retained locally; upload accepted October 5, receipt `67446e41-82ce-4b9e-9ef1-1fd9f677dced`; subsequent availability reported by the user | Includes the delivered controller snapshot and additive official choir-part metadata |
| **Mac 1.2.0 (22), local revision** | Signed local Release build, October 5; not uploaded at this checkpoint | Adds clearer assignment diagnostics and closed-UDP discovery recovery |

The iOS release report records delivery `2b3067f6-3a62-4d91-9f77-eb99e6f51ecb`.
Its archive lives in the mobile worker's `releases/` folder, outside the default
Xcode Archives directory. The report explicitly associates it with the release
commit. Timestamp proximity alone is not proof of source equivalence.

**Chronology limit:** much of the controller work was delivered as a dirty
snapshot. It cannot all be dated to before or after the October 2 phone upload
from Git history. The broad list below is the material delta from the September
28 **Mac-19 source checkpoint** to the delivered Mac-21 snapshot. It must not be
misrepresented as work all performed after the phone-19 upload. The clearly dated
later additions are official choir-part metadata on October 3 and the local
Mac-22 changes on October 5.

## Material controller changes already included in Mac 21

| Area | What changed from the Mac-19 source checkpoint | Main source areas |
| --- | --- | --- |
| Operator layout | Linked Mac/Flock mixer banks with equal channel widths; reference video trades width with the combined mixer group. Shared dividers align reference/Performance Controls and mixer/Director regions. Larger transport controls, revised Director treatment, seating curtain/resizing and clipping behavior | `View/PairedOutputMixerView.swift`, `ComposerConsoleView.swift`, `MusicalPlaybackView.swift`, `PremiereStageView.swift` |
| Score display | Dedicated score timeline, clef drawing, cached interval lookup and viewport rendering; source-linked MusicXML loading checks the canonical score hash. Musical and spatial staff displays are distinguished | `Model/MusicalPlayback.swift`, `View/ScoreTimelineView.swift`, `ScoreClefDrawing.swift`; bundled V36 MusicXML |
| Palette and legends | Updated musical part palette, six-part legend and explicit spatial lane labels; spatial display order is separate from part color order. Status indicators and readable text treatments were refined | `Color+Theme.swift`, `LightLaneLegendBar.swift`, `LightStaffStageLayout.swift`, `ParticipationBadge.swift` |
| Native reference video | Bundled reference video and provenance; native muted video follows the authoritative transport, seeks/scrubs, scheduled starts, pauses/stops and drift correction | `Model/ReferenceVideoPlayback.swift`, `View/ReferenceVideoPanel.swift`, video/provenance resources |
| Local audition | Removed separate Liquid Strings playback/solo behavior because it is already baked into Demon Core; retained compatibility with optional old manifest entries. Meter work is active only during playback and avoids repeated main-actor tasks | `Model/MacAuditionMixer.swift` |
| Spatial lighting | Separate validated spatial plan and physical-stage orientation; saved per-seat lane preference, reset and stopped-state controls. Orientation confirmation remains required; an override does not independently activate lighting | `Model/SpatialLighting.swift`, `SeatPlaybackConfiguration.swift`, seat controls and spatial-plan resource |
| Device assignment | Persistent installation-to-technical-route registry, acknowledged session assignment, explicit replacement/revocation, duplicate-device protection and a physical-phone view. Technical routes are distinct from singer seats | `Model/DeviceAssignmentRegistry.swift`, `Network/OscBroadcaster.swift`, `View/DiscoveredPhonesView.swift`, `ViewModel/ConsoleState.swift` |
| Roster and identities | Explicit singer claims and roster responses to paired clients; retained confirmed/proven participant eligibility filter. Musical audio role remains separate from official choir voice part | `Model/PremiereRoster.swift`, `Network/OscBroadcaster.swift` |
| Official choir-part metadata | Optional validated `choirVoicePart` added to roster JSON without replacing `part`. Sidecar defaults fill missing/invalid values independently for draft and approved records. Explicit valid entries win; ambiguous names are not guessed | Commit `def52dd094a3377611a4a6323da1ed259a98ed3c`, October 3, 12:45:02 CDT; focused Swift validation |
| Rehearsal transport/status | More explicit pending-start, cancellation, ready/attention and stopped status; supporting shared-time visual clock and reliability helpers. Existing beat playback remains distinct from historical section Prepare/Arm/GO | `Model/RehearsalProtocol.swift`, `MusicalPlayback.swift`, `ViewModel/ConsoleState.swift`, transport views |
| Performance recording | Automatic bounded local JSONL sessions, pseudonymous devices, runs/score references, clock/output observations, queue/disk loss accounting, segment rotation, consistent export and crash-tail handling; Session logs UI | `Model/PerformanceSessionRecorder.swift`, `View/SessionDiagnosticsView.swift`, recorder integration and validation |
| Network diagnostics | Durable local network journal, interface health/error visibility and export; selected-interface binding, clock/discovery diagnostics and optional native platform metadata | `Model/NetworkDiagnostics.swift`, `Network/OscBroadcaster.swift`, `ConsoleState.swift` |
| Packaged resources | Updated beat transport manifests, validated spatial plan, source score, reference video/provenance and font-license resource; additions are part of the application snapshot, not merely documentation | `FlashlightsInTheDark_MacOS/Resources/` |
| Validation | Standalone recorder, native video, transport-status and official choir-part checks added alongside existing tests | `Software/Conductor-MacOS/Validation/` |

The baseline already had a controller, paired playback/mixing, native phone audio,
OSC, and a beat rehearsal workflow. Those capabilities are not wholly new in the
above releases. Public documentation and repository presentation work occurred
separately and does not change app behavior.

Commit `8449a06` is an October 3 local checkpoint of the already-delivered Mac-20
roster/broadcaster baseline, not the creation date of every feature it contains.
Most other delivered files remain dirty/untracked relative to the source baseline;
a clean Git SHA alone does not reproduce the application.

## Exact Mac 21 → revised local Mac 22 delta

Comparison against the complete pre-archive Mac-21 file-hash manifest found exactly
three changed source files:

1. **`View/PremiereStageView.swift`** — renamed the misleading “Voice part” picker
   to “Composition audio part” and showed the separate official choir part.
   Existing singer names, part values, seats and spatial assignments were preserved.
2. **`View/DiscoveredPhonesView.swift`** — displayed each phone's actual admission
   phase/reason and a missing saved-identity hint. Added an explanation for phone
   build 19's legacy reserve labels on technical routes 2, 6, 15, 19, 27 and 31.
   This does not reassign those routes or weaken readiness gates.
3. **`Network/OscBroadcaster.swift`** — after a real closed-socket failure was
   observed, limited clock probes to endpoints with fresh acknowledged hellos,
   added bounded same-interface recovery of a closed discovery socket, coalesced
   binding refreshes and retained native error details in unicast failure logs.
   Recovery retries discovery, not failed cues; it does not change session IDs,
   STOP state, singer assignments or network-security settings.

The revised local executable SHA-256 is
`69206918aa1a68f48e7587ba706f492c11e911c67c93e6d22052861ab0ec8b0b`.
Version 22 was supplied as a local build setting; the shared project's stored
version was not rewritten. No Mac-22 TestFlight upload occurred at this checkpoint.

## Compatibility and observed failures

- Real iOS **1.2.0+19** connected to Mac 21/22 after the user manually changed
  networks. Heartbeats, clock replies and roster sends were observed; the user
  and private screenshots confirmed the name list appeared. Router guest
  isolation was not independently established as the mechanism.
- Official choir parts and explicit seasonal audio parts matched all 59 premiere
  singers in the private audit. No blanket reassignment was justified.
- Phone 19 derives its reserve banner from a legacy packaged endpoint number;
  the Mac's beat workflow determines reserve state from the selected physical
  seat. A technical route of 2 can therefore show “Reserve phone” independently
  of a singer's role. The 31-person roster filter is a separate policy.
- Phone 19 renders dark Alto-2 name labels white for readability. The underlying
  audio-part palette agrees with the Mac. Its preview colors use the saved
  identity; the dropdown can show an unsaved selection.
- **The physical readiness test failed:** after selecting test identities, the
  user still saw “Needs attention.” Mac 22 captured “Choose a singer / seat” and
  no saved claim. This is evidence of the received state, not proof the user
  forgot Save. A definitive physical Save/claim failure mechanism is unresolved.
- Later, while the phone was away, a unicast clock-probe error closed the UDP
  socket. The original local Mac 22 kept sending to the closed channel. The
  revised local build addresses that additional failure; it does not establish
  that the separate physical identity failure is fixed.

## What has not changed or has not been proven

- No phone-19 upgrade, new singer participation status, reseating, technical-route
  migration, router/security change or public roster publication was performed.
- The proposed larger recorder-retention/logging patch remains unapplied.
- No opening-light reversal or explicit-only lighting activation was installed.
- Original live mixer values and private seat configuration were preserved.
- Passing automated checks do not prove speaker/torch timing, physical Save or
  reconnect persistence, or full-ensemble rehearsal readiness.

## Evidence and remaining verification

Mac signed build, choir metadata, transport status, recorder export/recovery and
native video checks passed. The phone-19 targeted safety suite passed 41 tests;
a new actual form-to-wire synthetic regression and 17 claim/network checks passed.
Recovery policy tests cover single-flight, retry timing and stale-probe boundaries.
These use isolated fixtures/mocked output and do not replace the failed physical test.

The archived phone-19 iOS/Android beat manifests and spatial plan match revised
Mac 22 exactly. Current simulator investigation uses an unchanged phone-19 source
build; the App Store ARM-device binary cannot run in iOS Simulator. Simulator
networking/output constraints and any result are reported separately.

Local evidence roots (not public downloads): `/tmp/flashlights-macos-release21/`,
`/tmp/flashlights-macos-local22/`, and the mobile worker's `releases/` directory.
They include manifests, signatures, test logs, source patches and private operator
backups. Do not commit raw diagnostic exports or private backups. Temporary paths
are not durable release storage; retain approved artifacts through the project’s
release process before relying on them long-term.

## Physical follow-up on October 5

At 20:30:57 UTC, after the user reinstalled phone 19 and saved an identity, the controller recorder reported one physical phone Ready. Native metadata confirmed iOS 1.2.0+19. The installation identity differed from the earlier test; this is not a controlled test of the socket fix alone, and does not establish that the earlier user omitted Save.

At 20:31:37 UTC, the phone reported a STOP latch. A start requested at 20:32:31 timed out after 30 seconds. After the user force-closed and reopened the phone app, preparation retried, received accepted acknowledgements at 20:34:00, and reached Ready at 20:34:01. The selected identity changed during this sequence. The Mac subsequently displayed PLAYING. These are controller observations and user-reported actions, not independent confirmation of sound or torch output, durable reconnect recovery, or full-ensemble readiness.

The main transport retained its earlier timeout text after the phone panel became Ready; use fresh admission evidence when interpreting that message. The existing recovery control is **Performance controls → Performance network → Apply & start fresh session**, keeping the network selection unchanged. It stops the old session and generates a new session ID; phone 19's protocol clears the STOP latch for a new accepted session. This specific recovery path still needs physical acceptance testing; no STOP gate was bypassed.

The unchanged phone-19 Simulator source built and launched, but shared host IP/UDP 9000 prevented representative roster/Save testing. The dedicated Simulator was shut down and only its temporary route removed. Two further isolated actual-form tests passed: encoded hello content at Save callback includes the selected identity; callback failure retains saved identity and retry succeeds. These tests do not start a live network socket.

Future entries follow the [release record workflow](RELEASE_RECORD_WORKFLOW.md) and [template](RELEASE_ENTRY_TEMPLATE.md); see [release history](../../CHANGELOG.md).

### User-confirmed output and repeat-cycle limitation

The user subsequently confirmed countdown, audible sound and light on the physical iOS 19 phone. Controller records correlate this with scheduled acknowledgement at 20:34:53 UTC and the one-phone start time at 20:34:58. This is one user-observed output pass, not measured timing or an ensemble acceptance test.

The next cycle used the phone's **Stop this phone**, returned to practice, changed the singer and saved. The controller received the new identity but reported **Phone STOP latched; start a fresh session**; a subsequent start waited 30 seconds and timed out. Phone 19 deliberately calls its stop routine with `latch: true`; changing identity cancels previous work without clearing that session latch. Recovery requires an explicit fresh controller session using the control described above. No STOP override was applied. Physical acceptance of that fresh-session repeat cycle remains pending at this checkpoint.

## Revised local Mac 22 confirmed subset start

A further local Mac-only revision was signed and relaunched on October 5. It keeps phone 19 and bundled assets unchanged. This supersedes the earlier three-file-only description for the newest artifact; that description remains accurate for the earlier socket-recovery revision.

- Start collects a stable ready subset for up to five seconds, or proceeds sooner when all requested phones remain ready for half a second. At least one phone must actually confirm GO with a matching scheduled acknowledgement.
- GO confirmation has a three-second window. A recipient without a valid GO confirmation must acknowledge a scoped STOP before being excluded. If an uncertain recipient cannot confirm STOP, the attempt stops rather than assuming silence. Zero confirmations never start playback.
- Scheduled start lead is at least eight seconds, allowing the GO and exclusion-STOP windows before output begins. STOP, cancellation, current-session, identity, eligibility and deadline checks remain enforced.
- Exclusions are reported by phone number and removed from the active preparation set. They remain stopped until explicitly included through the existing preparation and safe join path. Failed GO cues are not replayed.
- Known phone rejection categories are recorded without persisting arbitrary phone text. The historical failed GO detail was not retained, so its exact cause remains unresolved. This change does not claim to fix that unobserved cause.
- Official choir parts now appear on the actual seating cards; composition audio roles are separately labeled in details and both editors. All 59 identified singers were checked against the private official source and live GUI (57 Accessibility labels plus two visible screenshot labels); 16 unmatched entries remain explicitly Not recorded. No saved singer or audio assignments were changed.
- Preparing/Joining cards use amber, and a later successful preparation clears stale start-failure messaging. Existing asset-preparation timeouts and explicit phone STOP behavior remain intact. Latest pre-change normal Mac STOP cycles recovered in approximately 2.5 and 4.4 seconds; the earlier longer delay is not treated as a proven fixed-duration bug.

Changed in this round: `ViewModel/ConsoleState.swift`, `Model/RehearsalProtocol.swift`, `View/MusicalPlaybackView.swift`, `View/PremiereStageView.swift`, and new `Validation/verify-confirmed-subset.py` under the Mac project. Existing earlier local fixes are retained.

Validation: signed Release build and signature verification passed; 18 subset-policy checks plus integration guards passed (all/some/zero, stale, cancel, STOP, late ACK and uncertain-stop cases); transport-status checks passed; 31 unchanged phone-19 transport/safety/assignment/listener tests passed. All saved preferences and private roster files matched the prelaunch backup after final relaunch. No TestFlight upload occurred.

Final executable SHA-256: `5bba0a1e8bf589b80247d654d582480a60694c0787718914d5d7f14650647449`.

The final build was observed running as a sole controller with UDP 9000 listening and transport STOPPED. The user's earlier one-phone countdown/audio/light passes were on the prior local revision and are not credited to this new binary. Physical subset operation with multiple phones, failed-recipient STOP confirmation, and explicit fresh-session recovery still require acceptance testing.

## Composition assignment correction from the new screenshot

A newly supplied October 5 roster screenshot explicitly separates nine Flashlights composition groups by its own color legend. It supersedes the earlier composition assumptions, while official choir voice parts remain separate. All 59 named seats were matched, using two previously established abbreviated-name aliases; no seating positions or official choir parts changed. Exactly three stored composition assignments were corrected: Alto Shadow to Soprano Shadow, Baritone Shadow to Alto Shadow, and Tenor Light to Bass Light. Private canonical source and runtime draft now agree, with private screenshot hash/provenance and backups retained outside tracked files.

Cards show both Choir and Flashlights parts. The Mac retains its existing composition palette rather than adopting the screenshot's colors. All 75 live composition labels were inspected, with group counts matching the screenshot's 59 singers plus one unassigned choir seat and 15 reserve/controller positions. The three corrections persisted after the actual local relaunch; seat playback configuration was unchanged and had no smartphone-role overrides.

The actual production roster serializer carries corrected legacy `part` values and separate official metadata. Mac preparation sends explicit `lane = smartphoneRole ?? seat.part`; all 59 effective lanes match the screenshot. Unchanged phone 19 uses this request lane to select stems and matching primer attacks, rather than the UI color or official choir label. Its archived manifest matches the Mac byte-for-byte: six light-chorus lanes contain 1,035 primer attacks, and all 92 referenced normal/dry native primer files exist in the retained phone-19 archive. The three shadow groups have stems but **no primer attacks in phone 19's bundled manifest**; no tones were invented or rerouted to conceal this limitation.

Phone 19 accepts and caches paired `/roster/list` updates, but does not overwrite an already-saved personal part when that list changes. Selecting the current name and saving updates that personal selection. Its palette and labels are compiled into phone 19; dark name labels can intentionally render white. These cosmetic/local-selection differences do not override the explicit Mac live preparation lane. Re-downloaded physical phone metadata still reported iOS 1.2.0+19.

Signed local Mac 1.2.0 (22) composition revision was actually relaunched, with confirmed-subset changes retained, one controller/UDP 9000 listener, and transport STOPPED. Executable SHA-256: `067464c96677e28aa26b6c22745daa2eea9014778c6fa746ccab2b8d2f3eaee9`. No upload occurred. Corrected singers' physical audible primer selection and multi-phone subset behavior remain acceptance checks; previous physical output passes are not claimed for this new artifact.

## Mac 22 upload accepted

On October 5 at 21:19:52 UTC (16:19:52 America/Chicago, CDT), Apple accepted the universal Mac 1.2.0 (22) package: delivery `b457db0e-af9d-4f1f-86c7-2c0bef6b5ab8`. This supersedes the earlier local-only distribution status, without changing the scope of those historical checkpoints. See the [versioned release record](MAC_1_2_0_22_RELEASE_2026-10-05.md) for the exact archive/source hashes, new one-phone physical pass and separate processing/tester-availability status. No production release or new tester invitation was performed.
