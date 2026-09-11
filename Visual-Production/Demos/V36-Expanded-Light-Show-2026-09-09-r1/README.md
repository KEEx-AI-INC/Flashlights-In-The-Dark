# Flashlights in the Dark — expanded V36 review

The complete HDR review movie is now local and has passed independent full audio/video decoding, timing, HDR10, and source-audio alignment checks. Apex-01 finished all 4,419 frames and final assembly at 21:01 Central on September 9, after approximately 3 hours 26 minutes. The revised choreography and six-track MIDI are independently checked against a fresh export of the canonical Finale score. See `RENDER_STATUS.md` for the exact isolated job and completion evidence.

The local movie checksum matches the Apex completion receipt. Final spot-checks of the delivered movie's imagery passed: 20 exact-frame SDR extractions document opening travel, M79–98, M104, the chandelier and the final held image. No material visual defects were found. This review is ready for the composer's viewing with sound.

The scheduled render follow-up has been stopped after successful retrieval and acceptance. The task remains available for review and further revisions.

This is a choreography and visualization review, not authorization or a deployment package for phones. It contains rapid flashing textures.

## Review files

- `FlashlightsInTheDark_v36_Expanded_720p10_HDR10_2026-09-09.mp4`: complete 1,280 × 720, 10 fps, 10-bit BT.2020/PQ HDR10 movie with the September 9 bounce; 441.9 seconds, approximately 27.5 MB.
- `expanded_v36_six_lane_inspection.mid`: exactly six lighting-overview tracks, named Sop L1, Sop L2, Alto L1, Alto L2, Ten L1, and Bass L2.
- `expanded_v36_cue_map.md`: passage descriptions, text imagery, six gesture families, and conservative timing adjustments.
- `expanded_v36_cue_map.json`: the detailed cue map, including selected electronic feature windows.
- `expanded_v36_light_show_states.json`: the shared 4,419-sample state grid used by the MIDI export and Blender review.
- `FlashlightsInTheDark_v36_Expanded_10Hz_Review.blend`: the separate, packed review scene, transferred locally and checksum-verified.
- `Source-Audit/README.md`: notation, audio alignment, Liquid Strings extraction, and independent acceptance evidence.
- `Final-Video-QA/VISUAL_INSPECTION.md`: final-movie visual findings, with a contact sheet and exact-frame evidence alongside it. These are SDR-tone-mapped inspection images, not HDR display calibration or continuous-motion/audio audition.

The versioned authoring source is `Show-Control/Choreography/FlashlightsInTheDark_v36_ExpandedLightShow_2026-09-09.json` in the project repository. Original scene and runtime show-control assets are not replaced by this review.

## Viewing the six MIDI tracks

Open the MIDI as a separate project, or import it at absolute playback time zero into an inspection copy. Retain its tempo and meter information. The tracks are lighting diagrams, not a replacement for the singers' musical notes: C4 spans indicate any light activity, and CC11 shows mean brightness across the lane's currently assigned primary phones. The video supplies individual-phone spatial detail.

Use the **Score M1…M141 markers** for score locations. The real pre-roll and changing score meters mean a DAW's displayed bar numbers need not equal V36 measure numbers. Score M1 starts at 9.559058823529 seconds; the supplied September 9 bounce starts at playback zero. From M104, Shadow Soprano, Alto, and Baritone associations appear in Sop L1, Alto L1, and Bass L2 respectively.

## Musical changes

The opening is one full-stage sweep with a diminishing ember tail. Vocal-led passages remain inside their assigned sounding intervals, with different envelopes and spatial inflections for each lane. Four selected, verified Liquid Strings accumulation windows inform the robot/rocket passage and the approach to M80. The later electronic climax is composed from the musique-concrète direction: the isolated strings are mostly silent there.

M86–88 has the greatest measured activity. M89–90 dissipates in both brightness and participation. The actual staggered entrances after M97 and the dark M104 handoff lead into shared warmth and the delicate ending. Hard blackouts override every effect; all six reserve phones remain dark.

## Phone placement and review calibration

The emitter, spotlight, and sparkle origins are relocated together to the modeled smartphone's camera/flash feature, about 11 cm below the old folder-edge anchor. Each singer's individual transform is respected. The review uses an 8 mm source at the phone, rather than the former 42 mm folder-edge strip.

The full review retains the original 60 fps scene clock, samples frames 1 + 6n, and encodes 1,280 × 720 at 10 fps through the scene-linear EXR to BT.2020/PQ, 10-bit HEVC HDR10 workflow. Phone effects share the held 100 ms control grid. The 441.844458-second bounce is retained in full; 4,419 images cover 441.9 seconds, with approximately 56 ms of final-image hold beyond the audio.

## Verification boundary

Ten generator tests and three render-recovery tests pass. A separate parser also checked all 159,084 phone sample bins against fresh MusicXML and the topology, with zero failures. Independent MIDI decoding verified the six tracks, 12,958 CC11 values, 348 light-active spans, and all 141 score-measure markers.

The saved review scene was reopened and passed 636,336 sample-and-hold checks. All 36 phone-camera anchors and all 432 downstream light drivers passed inspection. Opening travel, sparse illumination, peak activity, dissipation, clean blackouts, M104 attack and the chandelier were visually checked in calibration renders.

The complete local movie passed `Source-Audit/Finished-Video/finished_video_acceptance.json` with zero failures. All 4,419 decoded frames have exact 100 ms presentation spacing, both audio and video start at playback zero, and the full 441.9-second video tail is present. HEVC Main 10, BT.2020/PQ, mastering metadata and MaxCLL/MaxFALL are verified. All ten AAC/WAV landmarks have zero measured lag, with correlations at least 0.99953, including complete source-tail coverage. The MP4's audio duration is rounded to 441.844 seconds; decoded AAC padding is 11.5 ms and the final image extends 55.542 ms beyond the source audio.

Score-to-bounce alignment has a stated ±50 ms numerical uncertainty; strings export placement is corroborated at 10 ms onset-analysis resolution. These are evidence-backed timing checks, not claims of sample accuracy or human audition. Final artistic acceptance remains the composer's review with sound.

Movie SHA-256: `bc3da6b4a6dda7921438dd8cbadd12dbead9ab8ef5c2db708490faf3203cac63`.
