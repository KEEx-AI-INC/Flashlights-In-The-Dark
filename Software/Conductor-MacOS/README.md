# macOS controller

The SwiftUI application used by the conductor or Mac operator to configure seats, prepare phones, and run the score.

- [Xcode project](FlashlightsInTheDark.xcodeproj/): use the `FlashlightsInTheDark` scheme.
- [Views](FlashlightsInTheDark_MacOS/View/) and [console state](FlashlightsInTheDark_MacOS/ViewModel/ConsoleState.swift): operator controls, seating, routing, and session state.
- [Models](FlashlightsInTheDark_MacOS/Model/), [networking](FlashlightsInTheDark_MacOS/Network/), and [Live Tap](FlashlightsInTheDark_MacOS/LiveTap/): playback, discovery and phone coordination, and experimental conductor-driven timing.
- [Unit tests](FlashlightsInTheDarkTests/) and [UI tests](FlashlightsInTheDarkUITests/).

See the [developer guide](../../Documentation/Development/README.md) for build commands and cross-platform code paths, or the [performance manual](../../Documentation/Performance-Playbooks/Flashlights-in-the-Dark-Technical-and-Performance-Manual.pdf) for operating instructions.
