# Singer app

The Flutter companion runs on iOS and Android. It shows the singer's connection, seat, readiness, and local sound/light status rather than the conductor's mixer or transport. Being connected does not make a phone ready to perform.

## Source map

- [Entry point](lib/main.dart) and [performer screen](lib/performer_view.dart)
- [Seat, runtime, and rehearsal models](lib/model/)
- [Discovery, OSC, and cue scheduling](lib/network/)
- [Dart audio bridge](lib/native_audio.dart), [iOS native code](ios/Runner/), and [Android native code](android/app/src/main/)
- [Flutter tests](test/)

## Local checks

From this directory, using a Flutter SDK whose Dart version satisfies [the pubspec](pubspec.yaml):

```sh
flutter pub get --enforce-lockfile
flutter analyze
flutter test
```

For a local iOS device build, configure a valid signing team in the Xcode Runner project. Do not commit local signing settings. Test torch, speaker output, local-network discovery, and reconnect on physical iOS and Android devices. A stopped phone should not resume simply because it reconnects.

The conductor's Mac is the source of the session roster. Use a dedicated rehearsal network: the local roster transport is not an authenticated or encrypted directory. Do not use real singers or hardware identifiers in fixtures.

See the [developer guide](../../Documentation/Development/README.md) for cross-platform checks and the [performance manual](../../Documentation/Performance-Playbooks/Flashlights-in-the-Dark-Technical-and-Performance-Manual.pdf) for setup and rehearsal.
