# Uninterrupted iPhone rehearsal run — September 28, 2026

The composer reported a full, continuous playthrough of the piece on a physical
iPhone connected to the dedicated rehearsal router, with the intended audio mix
and responsive live mixer changes from the Mac controller. This is the first
reported uninterrupted full-piece run after the Mac clock reliability fixes.

## Controller changes

- Send separately timestamped direct clock probes to discovered phones in short,
  spaced bursts, independently of the interface run loop.
- Measure replies and deliver calibrations before the main-thread graphics handoff.
- Filter recent usable clock offsets, preserving valid calibration through isolated
  noisy replies without extending stale measurements or relaxing the delay limit.
- Reuse unchanged preparation when clock readiness recovers.
- Show readiness reasons directly in the ensemble list and retain clock diagnostics.
- Enable primer triggers by default and select Normal as the default bank; Dry
  remains available. The Normal default follows the successful run and listening review.

## Evidence and limits

All 47 Mac unit tests passed after the Normal-default change, including clock
filtering and primer-default checks. The installed phone app was unchanged for
these controller improvements.

The physical result is the composer's reported one-iPhone test, not a measured
multi-device synchronization result. Full-ensemble capacity, inter-device drift,
and a physical Android full-piece run remain separate validation tasks. This Git
milestone does not establish new App Store or Google Play release availability.

## macOS milestone upload

The controller was archived as version 1.2.0 (19) and successfully uploaded to
App Store Connect on September 28. Apple reported that the package was processing;
TestFlight tester availability was not yet verified. This replaces the intended
milestone labeling of the preceding 1.1.0 (18) upload. No phone update was made.
