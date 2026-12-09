# December concert source and validation

This repository checkpoint recovers the macOS 1.2.1 (36) concert source and
1.2.2 (41) singer-client source, with the platform-specific Android lifecycle
behavior retained. It is not a new App Store or Play release. See the
[release baseline](DECEMBER_2026_RELEASE_BASELINE.md) for build provenance.

## What changed

- The controller supports fixed-tempo Mac-only and Mac + phones operation,
  readiness checks, an operator-controlled ready subset, roster resend, and
  session diagnostics. Build 45 is not a successor to Build 36's roster
  workflow: the preserved 36 source includes the later resend change.
- The phones use synchronized fixed-tempo cue, audio, and light data. Android
  fixed-tempo output does not depend on a camera foreground service. Native
  diagnostic tests and the generic monitor are included.
- The public checkout starts without named performers or hardware routes.
  The bundled hardware route resource is an empty object; the original
  device map, private roster sidecars, raw logs, and recordings are not included.
  Regenerate machine-specific CocoaPods files and plugin links locally.
- Private stereo masters and reference media used in the packaged performances
  remain in the retained private snapshots; the public source is not a
  byte-for-byte reconstruction of the concert applications. Do not substitute
  silence or older mixes and label them as the concert masters.

## What the concerts established

The three controller-run records were archived privately. The Saturday and
Sunday Mac transport reached the planned score end; the Friday run was
manually stopped shortly before it. Several phones did not reach readiness
or stopped early. In the Sunday run, a cluster of phone audio/light reports
went inactive following a network error and rebind around measures 80–81,
while the Mac kept playing. Those reports are device telemetry, not proof of
physical output or causation. The outdoor glare in the video prevents a
reliable independent light count.

## Follow-up checks

Exercise transient network loss during an active run on an isolated network,
verify that explicit Stop can't be undone by reconnect, and run two consecutive
complete performances without relaunching. Distinguish the known mid-run
dropout from the natural-end controller issue. Verify real phones separately
from fixture and simulator runs before releasing a new version.
