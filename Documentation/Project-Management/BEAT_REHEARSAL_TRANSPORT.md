# Beat-position rehearsal transport

Development in progress; not an enabled or verified phone transport.

The operator locates any score beat, prepares the chosen connected endpoints,
then starts them at one future conductor-clock deadline. The same anchor drives
the Mac playhead and monitor mix. Rehearsal Stop holds the current score position;
locating a new beat invalidates preparation. Emergency STOP remains latched.

Each run binds session, monotonically increasing run generation, package hash,
position, exact endpoint/device identities, primer bank, and electronics routing.
Prepare must acknowledge these exact values plus native audio and clock readiness.
GO is rejected unless every selected endpoint has fresh matching readiness.
Duplicate GO is idempotent; stale GO, old prepare completions and delayed packets
cannot revive a stopped run. Reconnects require new preparation.

Electronics: composer-designated DemonCore source, aligned at time zero, with
authorized end trim to 441.844458 seconds. Local bundled audio seeks to the
chosen score position before the scheduled start. No streaming. Android must
complete asynchronous seek before declaring ready; unsupported native versions
must reject offset playback rather than silently play from zero.

Primers: local preloaded Normal/Dry bank, score-derived discrete attacks. At a
restart, attacks before the chosen position are skipped, including their tails.
Attacks exactly at the chosen beat are included. No catch-up burst.

Lights: compute the level at the restart time, then schedule subsequent changes
from the same anchor. A span ending exactly at the restart is inactive.

Routing: singer identity does not implicitly change musical routes. The operator
assigns electronics routing in the controller: seL gets left only, seC
gets full stereo, and seR gets right only, per the composer. The legacy seL/seC/seR
color-group membership differs from V36 light-route side names on 20 primary
endpoints; confirm which map represents physical placement before activation. Primer lanes follow reviewed musical assignments. A subset rehearsal must
remain visibly distinct from full-ensemble readiness.

Verification required: beginning/middle/final-tail starts, fractional positions,
rapid repeated stop/start, duplicate and reordered packets, late starts, stale
prepare completion, reconnect, old-client rejection, missing assets, changed audio
routes, multiple-device clock alignment, and physical speaker/torch evidence.
