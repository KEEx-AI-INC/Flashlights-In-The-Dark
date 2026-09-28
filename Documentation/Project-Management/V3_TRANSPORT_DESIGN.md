# V3 live transport — design contract, not implemented

Joint iOS, Android and macOS implementation follows successful full V36 section
traversal. V2 remains the current candidate. Do not advertise v3 prematurely.

## Authority and time

Use rational quarter-note score beats. Messages carry protocol 3, session UUID,
package hash, cancellation generation, route-lease generation, stable event
identity and monotonic sequence. Tempo anchors carry beat, conductor timestamp,
BPM and bounded validity. Convert execution to calibrated monotonic deadlines.

A tempo change replaces future scheduling, not the ledger of already-performed
attacks. Late attacks are dropped. New sessions and discontinuous seeks require
deliberate Prepare/Arm. Sustains and releases follow explicit authored policies.
M104 darkness is one quarter-note, not a fixed 833 ms at every performed tempo.
Note gates/blackouts apply after all expression and AI inputs.

## Reserve ownership

Each route has one exclusive lease. Confirm revocation, or wait for bounded lease
expiry, before granting the replacement a later generation. Silence during an
uncertain handoff is preferable to two owners. Recovered phones remain inactive
until an approved return point; they never replay missing attacks. Test stale
grant/revoke ordering and split connectivity.

## Local sound and expression

Preload authored attacks, textures, primers and releases. Send compact beat/tempo
anchors and route expression; native serial timing executes local patterns.
Preserve pitch/tails. Holds use auditioned loops/sustains, not accidental frozen
transport. Keep six distinct primer parts and approve the ensemble electronics mix.

If measured prepared playback fails targets, migrate to scheduled AVAudioEngine
PCM on iOS and Oboe/AAudio on Android, then repeat fleet acceptance. [Android
low-latency guidance](https://developer.android.com/games/sdk/oboe/low-latency-audio)

## AI boundary

AI proposes phrases and bounded gestures for Jon to audition. Record accepted
gestures, provenance, seeds and limits. Later local suggestions may read score
position/operator tempo, but cannot fire cues, acquire leases, bypass note gates
or delay the timing engine. AI failure leaves manual performance available.

## Conformance gates

Cross-platform fixtures; drift/clock steps; loss/duplicates/reordering; tempo edit
just before attack; stop during preparation/tails; restart/rejoin; lease expiry;
zero duplicate attacks; M104 at multiple tempi; invalid/slow AI; bounded voices;
offline cold launch. Follow with physical timing and Jon/Clare's musical acceptance
on all 36 phones. Model tests alone cannot select the premiere mode.
