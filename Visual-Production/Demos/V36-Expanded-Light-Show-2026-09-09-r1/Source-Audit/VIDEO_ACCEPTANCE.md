# Finished-video acceptance command

The completed local production movie has passed this independent audit with **`verified: true`, zero failures, and a zero process exit status**. Its 27,489,495-byte local copy matches the Apex final-validation receipt and expected SHA-256 `bc3da6b4a6dda7921438dd8cbadd12dbead9ab8ef5c2db708490faf3203cac63`.

The authoritative result is `Finished-Video/finished_video_acceptance.json`. Full audio/video decoding produced no errors. All 4,419 decoded frames have exact presentation timestamps from 0.0 through 441.8 seconds, with zero 100 ms grid error; video duration is 441.9 seconds. Video and audio packet PTS/DTS are monotonic with no reversals. The AAC priming packet is correctly marked with 1,024 skipped samples; both streams begin presentation at zero.

Delivery is HEVC Main 10, 1280×720, 10 fps, `yuv420p10le`, PQ/BT.2020 with the non-constant-luminance matrix. Mastering metadata declares 0.0001–1,000 cd/m², and MaxCLL/MaxFALL are 1,000/400. These are declared delivery values, not an independent luminance measurement.

All ten AAC/WAV landmarks passed at **zero measured lag**. Correlations range from 0.9995314 to 0.9999072; the complete final ten-second tail measures 0.9999072, with all reference samples covered. Full-program correlation is 0.9996942, least-squares gain 0.9808448, and SNR 30.197 dB, within the declared lossy-codec tolerances. Container audio duration is 441.844 seconds versus the 441.844458-second source, a 0.458 ms reporting difference within the 1 ms allowance. Raw AAC decoding includes 11.5 ms of permitted codec padding. The final image extends 55.542 ms beyond the exact source-audio duration.

This is numerical media acceptance. Human audition and final visual approval remain separate.

## Local delivery audit

```sh
python3 '/Users/JDNelson/KEEx-AI-INC/Flashlights-In-The-Dark/Operations/Scripts/expanded_v36_source_audit.py' \
  --output-dir '/Users/JDNelson/KEEx-AI-INC/Flashlights-In-The-Dark/Visual-Production/Demos/V36-Expanded-Light-Show-2026-09-09-r1/Source-Audit/Finished-Video' \
  video \
  --video '/Users/JDNelson/KEEx-AI-INC/Flashlights-In-The-Dark/Visual-Production/Demos/V36-Expanded-Light-Show-2026-09-09-r1/FlashlightsInTheDark_v36_Expanded_720p10_HDR10_2026-09-09.mp4' \
  --reference-audio '/Users/JDNelson/Documents/FlashlightsInTheDark-MockupFall2026_PrimerTones_Cantamus_VocalAux_2026-09-09_r2_01.wav'
```

The result is `Source-Audit/Finished-Video/finished_video_acceptance.json`. Success requires both a zero process exit status and `verified: true`, with zero failures. A failed result is retained and the command exits unsuccessfully. Use a newly named output directory for a later revision; existing differing reports are never overwritten.

The same mode can run directly on Apex after completion. Put this audit script on that host and supply the production MP4 and staged source WAV as host-local absolute paths, with a new audit output directory. Requirements are Python 3 with NumPy/SciPy and FFmpeg/FFprobe on PATH. It neither polls nor changes the render job.

## Checks performed

- Fully decodes both audio and video with error-sensitive FFmpeg settings, then independently reads every decoded video presentation timestamp and every audio/video packet timestamp.
- Requires 4,419 decoded frames, 1280×720, constant 10 fps, HEVC Main 10, `yuv420p10le`, 441.9 seconds, and presentation timestamps exactly on the 100 ms grid starting at zero.
- Requires BT.2020 primaries, PQ transfer, BT.2020 non-constant-luminance matrix, mastering-display metadata, and valid MaxCLL/MaxFALL. These are declared delivery metadata, not measured display luminance.
- Requires stereo 48 kHz AAC beginning at presentation time zero and retaining the 441.844458-second source duration within 1 ms container precision. The expected final image extends approximately 55.542 ms beyond that source audio.
- Reports packet PTS monotonicity explicitly. Packet DTS and decoded-frame presentation PTS must increase; audio packet PTS must increase. HEVC B-frame packet PTS reordering is permitted only when B-frames are declared or decoded. **This production encoder uses `bframes=0`, so its packet PTS are expected to increase as well.**
- Decodes the MP4 audio and the hash-verified September 9 WAV to the same mono 12 kHz analysis format. Checks full-program gain/correlation plus ten independent short landmarks spanning the opening, M79–98, M104 handoff, chandelier, ending, and the complete final ten seconds of audio.
- Allows AAC quantization and up to one decoded AAC frame of end padding. Requires numerical landmark lag within 1 ms, correlation at least 0.95, gain within 5%, and complete reference-tail coverage. Near-silent tails are checked for duration and silence rather than assigning an undefined correlation.
- Checks that the MP4's size and modification time remain unchanged during the audit and records the final file SHA-256.

## Tool self-checks

The script compiles and `video --help` runs. In-memory tests passed for exact audio identity, rejection of a 10 ms audio shift, rejection of a 20% gain change, and correct identification of valid reordered HEVC packet PTS with monotonic DTS. The FFprobe frame-entry options were also exercised against the existing minimum-viable review without changing it. No synthetic movie or modified source audio was created.

These self-checks preceded the completed-movie acceptance recorded above. Numerical audio verification is not listening. Human audition remains separate, as do visual approval and physical phone deployment.
