# Expanded V36 review — source and clock evidence

The current Finale export and September 9 bounce support retaining the established V36 score clock for this 100 ms lighting review. The files here are review evidence; they do not authorize phone deployment.

## Current notation

`FlashlightsInTheDark_v36_FreshFinale_2026-09-09.musicxml` was freshly exported through Finale from the canonical V36 `.musx` on September 9. Its SHA-256 is `de177ffe777cb7cc158396b412e0463b200ce68e85db0b2d96ca445bef5704ec`.

`fresh_score_comparison.json` verifies every pitched notehead's part, voice, onset, duration, pitch, tie flags, and cue flags against the source of the existing activity manifests. All six parts have 141 identical measure grids. All 2,058 pitched noteheads match (P1 223, P2 250, P3 290, P4 389, P5 439, P6 467). Tempo remains quarter = 102 at cumulative quarter 0, changing to quarter = 72 at quarter 116. This is a semantic timing comparison, not an engraving or lyric-fidelity claim.

The freshly exported electronic directions include flowing water at M1, robot sounds at M14, rockets at M15, ticking at M29, reversed impact at M55, musique concrète at M81, and the shimmering polytonal sound chandelier at M133. Explicitly approved blackouts take precedence over these images.

## Current audio clock

Use **score M1 = 9.559058823529 seconds**, hence **M2 beat 1 = 11.912 seconds**. The requested bounce is 441.844458 seconds, stereo 48 kHz/24-bit PCM, SHA-256 `d7490f69dacb58f67d9784b0ad388ce9295a15db64276e41a5b1ebc072a4dfd0`.

The authoritative result is `Final-Alignment/audio_alignment.json`. Ten distinctive, 12-second spectral landmarks spanning 377 seconds locate the new bounce within −30 to +30 ms of the previous accepted review; their median lag is +5 ms. Five waveform correlations independently corroborate the near-zero placement. The fitted drift is approximately −0.0000067 seconds per second, about −2.5 ms across the measured span. Zero shift is retained because it is inside the **±50 ms numerical uncertainty** of this changed-mix comparison. This supports 100 ms review timing, not sample accuracy.

Four other checkpoints are retained in the report as lower-confidence evidence. In particular, the final decay's broad similarity peak is not a distinctive landmark and is excluded from the accepted fit. The current full audio tail is preserved independently of the older review duration.

Earlier reports in this directory and `Refined/` record the exploratory waveform-first method, which appropriately failed its strict waveform criterion after the instruments and mix changed. `Final-Alignment/` uses frequency-band timing with explicit uniqueness and independent waveform checks. It does not hide the exploratory results or assert that changed instrumental waveforms should be identical.

## Liquid Strings

The isolated Logic-copy export is `../Liquid Strings_Isolated_PostInstrument_2026-09-09.wav`: stereo 48 kHz/24-bit PCM, 430.776667 seconds, SHA-256 `f32885b1ad36347e3b6a59e2793409bf156f3604363e7107636b139ff5fa2540`. The export includes the track's instrument, effects, volume/pan automation and audio tail, with normalization off. The original project remains separate.

The matching MIDI identifies the instrument as Liquid Strings and the region as TremStringsSection. It contains 287 fully paired notes at constant quarter = 102, preserving the Logic region's leading silence and position. Its tick-zero SMPTE origin, the isolated WAV's Broadcast-Wave origin, and the current full bounce's Broadcast-Wave origin all equal exactly 3,600 seconds. Both exports therefore use **zero offset** relative to the bounce. The first exported note starts at 17.64705 seconds; the isolated audio's first 10 ms RMS onset is 17.650 seconds, within 2.95 ms. `liquid_strings_placement.json` records this evidence and its 10 ms onset-detection resolution.

`strings_features.json` provides 4,419 analysis rows on the shared 100 ms clock: MIDI overlap, register, attack density, isolated audio RMS, normalized energy, and accumulation/rise measures. The final choreography selects four windows: M14–17; M71 beat 3–M73 beat 3; M74 beat 1–M76 beat 1; and M77 beat 4–M80 beat 2. Actual strings fall silent during most of the M81 onward electronic interlude, whose peak gestures are composed from the musique concrète direction. The M52–57 reverse-impact passage is not mislabelled as a strings accumulation: the measured strings peak occurs earlier, around M51, then thins.

## Independent state and MIDI acceptance

`independent_acceptance.json` passes with zero failures. A separate MusicXML cursor/voice parser and exact rational tempo integration checked all **159,084 phone sample bins** directly against the fresh score and topology, including 50,015 positive bins, 424 blackout bins, all six reserves, the M104 handoff, and late rests. It does not call the lighting generator's gate/evaluator functions.

An independent MIDI decode verifies six named tracks, 12,958 CC11 events against the assigned phones' actual mean brightness, 348 light-active note spans, and 141 score-measure markers. MIDI event/marker rounding remains within 1 ms of the source clock.

The activity metric `meanAbsoluteChangePerSecond` is **the mean absolute brightness change per primary phone per second**, with brightness normalized to 0–1. For each 100 ms sample, take each primary phone's absolute change from the preceding sample, average over the 30 primary phones and over the section's samples, and multiply by 10. The peak fragmentation section measures 3.0593019 in these units; overlapping responses measure 0.7948492 and shared warmth 0.1533309.

An aggregate change-per-frame metric uses a different scale: sum the 30 primary phones' changes and average over frames, without multiplying by 10. On identical windows and boundary conventions its value equals this report's per-phone/per-second value multiplied by three. Different values reported using these two units are therefore not a contradiction; exact section/boundary inclusion can also cause a small difference.

## Interpretation limits

This analysis verifies recorded common-material alignment, semantic score timing, source placement, and serialized state/MIDI integrity. It is not human audition and does not establish the musical precision of every synthesized vocal. Blender emission-driver verification, rendered frames, and the finished audio/video decode are separate acceptance checks.

The completed local movie has now passed the standalone audit documented in `VIDEO_ACCEPTANCE.md`. `Finished-Video/finished_video_acceptance.json` records **verified true, zero failures**, complete error-free decode, and the local/Apex-matched movie SHA-256 `bc3da6b4a6dda7921438dd8cbadd12dbead9ab8ef5c2db708490faf3203cac63` (27,489,495 bytes).

All 4,419 frames are 1280×720 HEVC Main 10 at 10 fps, with exact 0.0–441.8-second presentation timestamps and 441.9-second video duration. Video/audio PTS and DTS are monotonic. PQ/BT.2020 signaling, mastering-display metadata, and MaxCLL/MaxFALL 1,000/400 are present. The audio presents at time zero; all ten numerical AAC/WAV landmarks have zero measured lag and correlations above 0.9995, including the complete final ten-second tail. Full-program correlation is 0.9996942.

The AAC stream reports 441.844 seconds, within 0.458 ms of the 441.844458-second source; decoded codec padding is 11.5 ms and all reference-tail samples are covered. The final image holds 55.542 ms beyond the exact source-audio end. This completes numerical media acceptance while preserving the separate human-audition and visual-approval boundaries.
