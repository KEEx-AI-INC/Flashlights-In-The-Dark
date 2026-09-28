# Rehearsal transport vision

Recorded September 28, 2026 at the composer's explicit request.

## Intended experience

The macOS controller is the rehearsal transport: locate any beat, prepare the selected singers' phones, start them against one shared clock, stop cleanly while retaining position, and restart quickly. Prioritize low operator latency, stable timing, and lightweight phone operation. Keep all source audio local to the phones; the network carries control and synchronization messages rather than streamed audio.

The controller owns the roster, seating, and clear left/center/right routing. Electronics use the left channel on the left, stereo in the center, and the right channel on the right. Lights follow the same seating groups. Useful visual feedback must not compromise cue delivery. Source tracks are normalized; faders set the mix without hidden channel trims, and operator settings persist.

## Reliability direction authorized by composer

- Schedule primer attacks ahead on native audio clocks.
- Acknowledge preparation and start/stop commands, with bounded retries and duplicate suppression.
- Filter clock measurements, estimate drift, report actual playback position, and validate a correction policy before enabling it.
- Bound graphical work and isolate expensive processing from timing-critical work.
- Show per-phone connection, audio readiness, clock quality, and command acknowledgement.
- Validate one-phone start/stop/restart, then multiple phones, then the full group on the dedicated offline router. Measure full-piece drift and recovery behavior.

## Evidence snapshot

Implemented and built: selected-phone preparation and timed start path, local electronics seek, score-driven primer and light schedules, seat-derived 20/20/19 routing, normalized Mac stems with independent faders, persistent fader levels and speaker toggle, and 24/48/96/128/256-quarter views (96 default). The Mac playhead refresh is capped at 10 Hz; that is not a comprehensive performance audit.

Physical evidence: the composer previously heard Normal and Dry isolated primer tests and saw the iPhone torch respond. The release app launches independently. In the new transport, the iPhone acknowledged preparation. Start was rejected by the clock-quality guard; one observed round trip was 243 ms. A bounded wait for an acceptable sample has since been built, but a successful complete live start/stop/restart cycle has not yet been verified.

Current primer timing: 1.3 quarter notes plus 440 milliseconds earlier than the original score attacks. The stereo Dry monitor and both apps' generated transport packages derive from the same timing configuration. The latest iPhone release is installed and launched; musical timing acceptance remains an audition decision.

Not yet complete: native-clock primer scheduling, continuous drift tracking/correction, robust live transport retries, full device-status integration, Android parity for arbitrary-position transport, and multi-phone/offline-router acceptance. The new rehearsal path is a development candidate, not concert-ready. The legacy section package remains gated separately. The approved Demon Core phone assets exist, but the Mac separate-stems mixer still shows the dedicated electronics monitor stem as unavailable.
