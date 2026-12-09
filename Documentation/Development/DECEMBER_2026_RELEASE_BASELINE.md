# December 2026 release baseline

The December performances used build-specific source snapshots. The October
1.2.0 checkpoint on `main` is useful history, but does not reproduce the
December runtime.

| Product | Reference | Use |
| --- | --- | --- |
| macOS controller | 1.2.1 (36) | December concert reference; includes **Resend Singer Names**. |
| macOS controller | 1.2.1 (45) | Later-numbered Quiet Bells comparison build; not the concert build. |
| iPhone singer app | 1.2.2 (41) | December compatibility baseline. Start from the retained iOS 41 source and archive. |

Identify the Mac artifact by its packaged `Info.plist`; the build number in
the source project can differ. Mac builds 36 and 45 have byte-identical
`concert-performance-mix.wav`, `musical_playback.json`, `beat_transport.json`,
and `spatial_light_lanes.json`. That does not establish controller-code
equivalence. Keep the mix and cues paired when qualifying a candidate.

## Public release handoff

1. Start from the preserved December sources on Nomad-01. Compare later
   controller changes with the concert reference instead of choosing a build
   solely by its number. Keep the premiere edition intact.
2. Strip bundled singer identifiers and device mappings from public source
   and packages. Use fictional data in tests and screenshots. Verify rights
   for bundled media before distribution.
3. Verify a blank chart, editing, persistence, and portable save/open. Restored
   registration must not show a disconnected phone as ready.
4. On a signed Mac/iPhone pair, check discovery, roster resend, seat selection,
   audio and lights, reconnect, and a natural ending followed by a second run.
5. Record packaging, App Store Connect upload, processing, and physical
   acceptance separately. No new upload or release is established by this note.

The December source snapshots, raw concert logs, and recordings remain
private. This repository does not distribute them.
