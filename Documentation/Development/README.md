# Developer guide

Start with the path for the behavior you want to inspect. The source and tests are separate for the controller and the singer app; check both sides if you change a message or a playback contract.

| Area | Entry points |
| --- | --- |
| Mac entry point and operator UI | [App entry](../../Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/FlashlightsInTheDarkApp.swift), [views](../../Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/View/), [console state](../../Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/ViewModel/ConsoleState.swift) |
| Seat and readiness model | [Participation registry](../../Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Model/ParticipationRegistry.swift), [seat configuration](../../Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Model/SeatPlaybackConfiguration.swift), [phone session](../../Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Model/FlockPhoneSession.swift) |
| Mac discovery and transport | [Network sources](../../Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Network/), [OSC messages](../../Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/OscMessages.swift), [flock wire model](../../Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Model/FlockWire.swift) |
| Phone UI and state | [Dart entry point](../../Software/Singer-Client/lib/main.dart), [performer view](../../Software/Singer-Client/lib/performer_view.dart), [client state](../../Software/Singer-Client/lib/model/client_state.dart) |
| Phone cues and native audio | [Dart networking and scheduling](../../Software/Singer-Client/lib/network/), [native audio channel](../../Software/Singer-Client/lib/native_audio.dart), [iOS host](../../Software/Singer-Client/ios/Runner/), [Android host](../../Software/Singer-Client/android/app/src/main/) |
| Timing and playback | [Mac musical playback](../../Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Model/MusicalPlayback.swift), [phone rehearsal transport](../../Software/Singer-Client/lib/model/rehearsal_transport.dart), [experimental Live Tap](../../Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/LiveTap/) |
| Diagnostics and tests | [Mac session recorder](../../Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Model/PerformanceSessionRecorder.swift), [Mac unit tests](../../Software/Conductor-MacOS/FlashlightsInTheDarkTests/), [Flutter tests](../../Software/Singer-Client/test/), [network simulator](../../Operations/Tools/concert_sim.py) |

## Build and test

Use macOS with Xcode for the Swift controller, Flutter 3.29 or later with Dart 3.8 or later (within the [lockfile constraints](../../Software/Singer-Client/pubspec.lock)) for the phone client, and Python 3 for the show tooling. The controller target specifies macOS 15.3. These commands run from the repository root and do not sign or distribute an app.

```sh
xcodebuild -project Software/Conductor-MacOS/FlashlightsInTheDark.xcodeproj \
  -scheme FlashlightsInTheDark -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO build

(cd Software/Singer-Client && flutter pub get --enforce-lockfile && flutter analyze && flutter test)
```

The [verification script](../../Operations/Scripts/verify.sh) combines asset, format, test, and simulator checks. Its V36 asset check currently expects references from the original production checkout; it stops at that check in a fresh clone. Use the app checks above individually and run the [soak script](../../Operations/Scripts/soak_sim.sh) separately for a synthetic network run. Neither a simulator nor a unit test proves that a torch or speaker fired at the right instant. Use signed builds and physical phones on the dedicated router to check discovery, preparation, sound, light, Stop, and a second run after a natural ending.

## Change score and cue data in the right place

1. Start with the authored sources in [Engraving](../../Engraving/) and versioned inputs in [Show-Control](../../Show-Control/). Check [the working-text note](../Project-Management/FALL_2026_WORKING_TEXT.md) before changing lyrics: it records editorial intent distinct from the shipped runtime.
2. Use [the generators](../../Operations/Scripts/) to update derived data. Do not hand-edit both runtime copies of a generated package.
3. Check both apps against the regenerated package. The [legacy OSC reference](../Technical/osc-schema.md) describes older primitives; use the paired Swift and Dart implementations above as the current contract.
4. Record build and device evidence separately using the [release record workflow](RELEASE_RECORD_WORKFLOW.md). See the [December validation notes](DECEMBER_2026_CONCERT_VALIDATION.md) for the scope and limits of the public source.

The [web hub](../../Web-Surfaces/Communiti-Flashlights/) is separate from the onstage transport. See its [deployment notes](../../Web-Surfaces/Communiti-Flashlights/DEPLOYMENT.md) before publishing it. Keep private rosters and device IDs out of fixtures, logs, and screenshots; use fictional seats and names for development.
