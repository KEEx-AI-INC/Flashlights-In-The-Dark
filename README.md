# Flashlights in the Dark

*Flashlights in the Dark* is an electroacoustic work by Jon D. Nelson for choir, electronics, and a coordinated ensemble of smartphone lights. Light is scored alongside sound: an individual phone can mark an entrance, and a group of phones can carry a rhythmic gesture across the stage.

The **macOS controller** manages seating, device readiness, playback, and cues. The **iOS and Android singer app** receives its part over a dedicated onstage Wi-Fi network. The performance network is designed to work without internet access.

## Start here

| I want to… | Go to… |
| --- | --- |
| Plan or run a performance | [Technical and Performance Manual (PDF)](Documentation/Performance-Playbooks/Flashlights-in-the-Dark-Technical-and-Performance-Manual.pdf): stage plot, router and phone setup, rehearsal, playback modes, and troubleshooting |
| Find the printed score | [Performer score booklets](https://artists.simphoni.ai/jdn/voice?package=flashlights), sold separately from the software |
| Read or build the app code | [Developer guide](Documentation/Development/README.md), [Swift macOS controller](Software/Conductor-MacOS/), and [Flutter singer app](Software/Singer-Client/) |
| Understand the concert baseline | [December source and validation notes](Documentation/Development/DECEMBER_2026_CONCERT_VALIDATION.md) and [release history](CHANGELOG.md) |

Fixed tempo with a drum track is the practical starting point for a new ensemble. The score also calls for a more flexible, experimental tap-driven approach, ideally with 30 phones. Check the manual and the specific build before rehearsing that mode; it is not enabled in the December fixed-tempo package. Rehearse the Mac-only fallback separately.

## Repository map

| Directory | Contents |
| --- | --- |
| [Software](Software/) | Swift controller, Flutter singer app, native phone bridges, and tests |
| [Show-Control](Show-Control/) | Versioned cue recipes, trigger maps, playback timelines, and topology |
| [Engraving](Engraving/) | Score sources, issued materials, and score study |
| [DAW-Production](DAW-Production/) | Tracked audio exports and production audits |
| [Visual-Production](Visual-Production/) | Blender scenes, light-show studies, and rendered demos |
| [Web-Surfaces](Web-Surfaces/Communiti-Flashlights/) | React resource hub and reusable component package |
| [Operations](Operations/) | Asset generators, validation scripts, simulation, and build tooling |
| [Documentation](Documentation/) | Performance manual, developer and release guides, and project references |

## Source and release scope

This is the public source and project reference. The concert builds used private production masters and machine-specific inputs that are not in this checkout. A local build is not a reproduction of those signed concert or App Store artifacts. Private rosters, device maps, raw logs, and concert recordings do not belong in the public repository.

The repository has no top-level license granting reuse of the project as a whole. Check the applicable terms for individual dependencies and obtain permission before redistributing the score, recordings, or other production assets.
