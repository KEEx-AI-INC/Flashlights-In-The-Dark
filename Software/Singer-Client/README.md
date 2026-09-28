# flashlights_client

## Performer view — September 21 rehearsal revision

### Linked identity development build

Help & setup → My name & phone receives the private roster from the paired Mac.
The singer chooses a roster identity; iOS/Android is reported automatically and
the model description is optional manual input. No hardware model detection is
claimed. The session-scoped claim is not persisted on the phone. The Mac returns
a provisional nearest same-part seat for duplicate choices, reserved by device
identity until the next session; it never silently changes endpoint routing.
No free same-part seat means the claim remains pending. The roster transfer is
a bounded, periodically retried UDP document, not an authenticated or encrypted
directory service: use only the private rehearsal network. Multi-phone loss,
duplicate-claim and reconnect acceptance tests remain outstanding.

Mac seat cards are clickable and expose editable phone-platform/model records
alongside existing name, voice part and registration fields. Phone-reported
identity is informational, not verified ownership or playback readiness. Automatic
whole-show redistribution and bidirectional operator assignment overrides are
not finished. Local Mac vocal panning now follows the explicit audience-facing
layout, independent of the screenshot columns: soprano left, men center, alto right.

The default screen is now a low-distraction companion to the Mac console:
connection, this phone's configured role, a plain-language cue/readiness state,
and local sound/light status. No mixer, local cue transport, manual torch slider,
or other singers' roster appears on the main screen. Help & setup retains the
existing assignment and diagnostic tools. Role labels describe the configured
endpoint; they do not claim a privately approved seat assignment.

The singer's Stop this phone action latches cancellation and requires a fresh
conductor session; native-stop failures produce an explicit warning. Reconnection
does not start playback. Connection alone is not readiness. Reserve, TEST,
preparation failure and stopped states are distinguished from performance.

The view uses scalable text, labeled controls, non-color-only indicators, a
scrolling narrow-screen layout and no flashing animation. Automated checks cover
status changes, hidden local controls, STOP dispatch and 320-point width at 200%
text scale. All 37 Flutter tests and static analysis passed for this revision.
The existing incomplete V36 package and network readiness gates are unchanged;
this UI update does not complete synchronized full-show phone audio.

A new Flutter project.

## Getting Started

This project is a starting point for a Flutter application.

A few resources to get you started if this is your first Flutter project:

- [Lab: Write your first Flutter app](https://docs.flutter.dev/get-started/codelab)
- [Cookbook: Useful Flutter samples](https://docs.flutter.dev/cookbook)

For help getting started with Flutter development, view the
[online documentation](https://docs.flutter.dev/), which offers tutorials,
samples, guidance on mobile development, and a full API reference.

## iOS build notes

The iOS Runner project uses the `DEVELOPMENT_TEAM` build setting. Set this value in your Xcode environment or define it in `ios/Flutter/Debug.xcconfig` and `ios/Flutter/Release.xcconfig`.

### Flutter dependencies

If you encounter build errors mentioning `UnmodifiableUint8ListView` from the
`win32` package, your local pub cache is likely using an outdated version of the
package. Run `flutter pub get` in this directory to refresh dependencies.
The project requires **Flutter 3.19** (Dart 3.7) or newer.
