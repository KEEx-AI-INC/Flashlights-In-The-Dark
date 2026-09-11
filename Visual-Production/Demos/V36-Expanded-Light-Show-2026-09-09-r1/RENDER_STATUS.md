# Expanded V36 Blender review — render continuation

Status: complete and ready for local delivery. All 4,419 frames completed at 2026-09-10 02:01:16 UTC; the final Apex validation receipt was written at 02:01:34 UTC (21:01:34 Central on September 9). The local copy matches the receipt and passed the independent full audio/video audit with zero failures. Final visual spot-checks of the actual delivered movie also passed.

Launched on Apex-01 at 2026-09-09 22:35:27 UTC (17:35:27 Central), using two independent render workers. Initial launcher/render PID: **98801**. The detached process is independent of the SSH session and uses `caffeinate` to prevent idle sleep. Do not terminate unrelated processes.

Current-task follow-up automation: `finish-flashlights-hdr-review` is now **PAUSED**, verified after updating it through the app. Its render monitoring, retrieval and independent acceptance work is complete. This task has not been archived. No local Mac keep-awake requirement remains for this finished follow-up.

## Completed movie and independent acceptance

Local movie: `FlashlightsInTheDark_v36_Expanded_720p10_HDR10_2026-09-09.mp4` beside this document; 27,489,495 bytes.

SHA-256: `bc3da6b4a6dda7921438dd8cbadd12dbead9ab8ef5c2db708490faf3203cac63`.

`Blender-Render-Audit/audit/final-validation.json` confirms the matching production contract, successful full decode, full source audio, HDR10 metadata and unchanged original scene. The remote supervisor exited after completion; there is no render to restart.

`Source-Audit/Finished-Video/finished_video_acceptance.json` independently passes with `verified: true` and zero failures. It confirms 4,419 decoded 1280×720 Main 10 frames, exact 10 fps presentation timestamps from 0.0 through 441.8 seconds, 441.9-second video duration, BT.2020/PQ and HDR10 mastering/CLL metadata. Both presentation streams begin at zero. All ten AAC/WAV landmarks have zero measured offset, with minimum correlation 0.9995314; the complete final ten seconds also pass. The source WAV's 441.844458 seconds are covered, with 11.5 ms decoded AAC padding and 55.542 ms final-image hold beyond the source tail. These are numerical audio checks, not human audition.

`Final-Video-QA/VISUAL_INSPECTION.md` and its frame evidence document 20 exact-frame, SDR-tone-mapped extractions from the final movie, with hashes bound to the same MP4 and control-state source. Opening travel, M79–98 activity and dissipation, M91 darkness, tender return, M104 darkness/shared attack, chandelier and final-image coverage pass. Root additionally viewed the contact sheet and full-size climax, M91 blackout, M104 attack and final image. No material visual defects were found; final silhouettes are deliberately very faint. These still checks are not continuous-motion audition or calibrated HDR-display acceptance.

Production job:

`/Users/JDNelson/KEEx-AI-INC/Flashlights-In-The-Dark/Visual-Production/Blender/Renders/V36-Expanded-Review-2026-09-09-720p10-HDR-r1`

Contract: `8d5c7845d8c235df79f336e3bf87f4061d0dae3ee84d34e1fc537085c4183d4f`

Frozen renderer SHA-256: `1ea360f34805cdd20b95a7d4d0447e61a01f08c5ddbd075182773c1708da79bd`

States SHA-256: `b3624e4312edbfecc0c820363961455b4abb4799f21bdbb3db07cbe650669995`

Audio SHA-256: `d7490f69dacb58f67d9784b0ad388ce9295a15db64276e41a5b1ebc072a4dfd0`

Original scene SHA-256: `d7248bfb353d92a77ef2627a057d55d6ce3b7bd0e1483c0d4cd8df3a1e5db2c6`

## Accepted review specification

1280×720, 10 fps, 4,419 video frames (441.9 seconds); complete new 441.844458-second WAV, no audio truncation. HDR10 HEVC Main10, BT.2020/PQ, hvc1, declared 1000-nit mastering, MaxCLL 1000/MaxFALL 400. Video may outlast the audio by about 56 ms. Exact 100 ms sample-and-hold state grid; source scene evaluated at frame `1 + 6*tick` on its preserved 60 fps clock. Fixed `Camera_18_center_full_static`.

All 36 phone emitters, spotlights and spark anchors were moved to the modeled smartphone camera-flash feature. The phone meshes themselves are unchanged. Slight physical haze, pronounced independent phone spill/shadows, and faint ambient silhouettes during phone blackouts were visually approved. Original star-flare helper threshold remains above 0.5, while the new sparkle data remains below it: those extra flare meshes intentionally stay off. Shimmer/glints are represented by held brightness changes, not added synthetic star halos.

All artifacts are review-only (`runtimeEligible: false`); this work does not authorize or alter concert runtime assets.

## Verification already completed

- Root visually approved phone-camera closeups, opening travel at 6.3/8.0/10.0 seconds, sparse vocal activity, climax at 243.7 seconds, residue at 253 seconds, M91 blackout, M104 attack, chandelier and a consecutive 20-frame climax contact sheet.
- QA HDR clip passed metadata checks and complete decode.
- Independent scene audit checked all 432 downstream drivers: no hidden frame/time source, stale action/NLA, constraints, or parent offsets remain on the light rigs.
- Portable saved review `.blend` reopened and passed 636,336 full-bin sample-and-hold checks; all 36 camera origins and fixed camera verified. New WAV is packed. Original `.blend` hash was unchanged.
- Three host regression tests pass, including recovery after a crash between final-video promotion and receipt creation.
- The production renderer's frame/lighting/encoding functions are AST-identical to the approved QA renderer; only finalization recovery changed. Proof is in `audit/approved-qa-provenance.json`.
- Benchmark: serial warm 3.63 seconds/frame; two-worker warm 2.50 seconds/output frame, 3.02 including two initial loads for a 20-frame test. Initial estimate is about 3.2–3.8 hours; actual chunk progress should replace this estimate.

## First production checkpoint

Both `chunk_0000` (ticks 0–99) and `chunk_0001` (ticks 100–199) have matching production-contract receipts with `status: pass`, complete decode, HEVC Main10, 100 frames/10 seconds at 1280×720/10 fps, BT.2020/PQ, mastering metadata and MaxCLL/MaxFALL. They were downloaded to `Blender-Render-Audit/segments/`; local SHA checks matched their Apex receipts and both were decoded again locally with error-sensitive FFmpeg. Local FFprobe independently counted exactly 100 decoded frames for the first chunk and confirmed its dimensions/rate/HDR tags/start/duration. The workers proceeded into chunks 0002 and 0003 without intervention.

- `chunk_0000.mp4`: `57a51d35fa225cb4acc8e42ff80c50f06b7b1f7e5663c934f3edcd0c1794927f`
- `chunk_0001.mp4`: `b288ed805154237f62b95a7b15c5a6a450ca2fbd31113ac5818bd476db2adfad`

The first 200 frames took about 6 minutes 44 seconds including startup and encoding. This opening sample contains extensive darkness and is not a representative whole-show ETA; retain the conservative estimate until more sections have completed. Live remote progress is authoritative after this snapshot.

## Durable artifacts

Local saved scene (transfer completed and local SHA-256 matches the verified Apex receipt):

`/Users/JDNelson/KEEx-AI-INC/Flashlights-In-The-Dark/Visual-Production/Demos/V36-Expanded-Light-Show-2026-09-09-r1/FlashlightsInTheDark_v36_Expanded_10Hz_Review.blend`

Saved scene SHA-256: `b3b22a4324f0095c26405bfb3e73c61ab490a126d29edcd222e9d3283f0f5de0`; size 901,160,347 bytes. The saved scene uses its original 60 fps timeline with lighting keys every six frames, CONSTANT interpolation, frame end 26,514; the review movie is 10 fps.

Local QA directory:

`/Users/JDNelson/KEEx-AI-INC/Flashlights-In-The-Dark/Visual-Production/Review-Renders/V36-Expanded-Review-2026-09-09/Blender-QA/musical`

Contains the opening/section PNGs, `peak_2430_2449_contact_SDR.png`, and both HDR/SDR `strip_002430_020` clips. The contact sheet reads left-to-right, then top-to-bottom, 100 ms per frame.

Actual launch command, contract, scene receipt and QA provenance have been copied into the adjacent `Blender-Render-Audit/` directory. Live remote progress and receipts are authoritative; local copies can be stale.

Finished movie on Apex:

`<production job>/FlashlightsInTheDark_v36_Expanded_720p10_HDR10_2026-09-09.mp4`

## Check, resume and retrieve

The following commands are retained as historical recovery documentation. Production is complete and the validated movie is already local; do not restart the completed render.

Use Tailscale SSH, with the configured remote command disabled. These local shell variables are narrowly scoped convenience values, not home-directory overrides.

```sh
render_job='/Users/JDNelson/KEEx-AI-INC/Flashlights-In-The-Dark/Visual-Production/Blender/Renders/V36-Expanded-Review-2026-09-09-720p10-HDR-r1'
delivery_dir='/Users/JDNelson/KEEx-AI-INC/Flashlights-In-The-Dark/Visual-Production/Demos/V36-Expanded-Light-Show-2026-09-09-r1'
ssh -o RemoteCommand=none -o RequestTTY=no -o BatchMode=yes -o ConnectTimeout=8 apex-01 "tail -12 '$render_job/production.log'"
ssh -o RemoteCommand=none -o RequestTTY=no -o BatchMode=yes -o ConnectTimeout=8 apex-01 "tail -20 '$render_job/progress.json'"
ssh -o RemoteCommand=none -o RequestTTY=no -o BatchMode=yes -o ConnectTimeout=8 apex-01 'ps -p 98801 -o pid,etime,command'
```

Only after confirming that the recorded job process has exited, resume the same frozen job. The launcher is idempotent when its recorded process is still alive; do not edit the frozen renderer or contract. Completed segment receipts and hashes are rechecked, corrupt/incomplete owned outputs are retained with `.interrupted-…` names, and only missing work is rendered. A 20 GiB free-space reserve pauses work. Do not manually delete the source scene or unrelated outputs.

```sh
ssh -o RemoteCommand=none -o RequestTTY=no -o BatchMode=yes -o ConnectTimeout=8 apex-01 "/opt/homebrew/bin/python3 '$render_job/scripts/expanded_v36_blender_launch.py' --job '$render_job' --states '$render_job/inputs/expanded_v36_light_show_states.json' --audio '$render_job/inputs/FlashlightsInTheDark-MockupFall2026_PrimerTones_Cantamus_VocalAux_2026-09-09_r2_01.wav' --workers 2 --qa-accepted --resume"
```

Each 100-frame chunk is encoded and fully decoded before its receipt is written; its owned intermediate EXRs are then removed. Final assembly validates 4,419 frames, complete audio duration, HDR metadata and full decode, checks original scene preservation, then writes `audit/final-validation.json`. Existence of the movie alone is not completion evidence.

After that final receipt exists, transfer the final movie and audit records without deleting anything remotely:

```sh
rsync -av --partial -e 'ssh -o RemoteCommand=none -o RequestTTY=no -o BatchMode=yes' "apex-01:$render_job/FlashlightsInTheDark_v36_Expanded_720p10_HDR10_2026-09-09.mp4" "$delivery_dir/"
rsync -av --exclude=inputs/ --exclude=scripts/ --exclude=frames/ --exclude=logs/ --include='*/' --include='*.json' --exclude='*' -e 'ssh -o RemoteCommand=none -o RequestTTY=no -o BatchMode=yes' "apex-01:$render_job/" "$delivery_dir/Blender-Render-Audit/"
shasum -a 256 "$delivery_dir/FlashlightsInTheDark_v36_Expanded_720p10_HDR10_2026-09-09.mp4"
ffmpeg -v error -xerror -i "$delivery_dir/FlashlightsInTheDark_v36_Expanded_720p10_HDR10_2026-09-09.mp4" -f null -
```

Compare the downloaded movie SHA with `Blender-Render-Audit/audit/final-validation.json`; inspect beginning, climax, blackouts, M104 handoff and ending/tail locally before claiming delivery. Update this file with first-chunk and final-delivery evidence as it becomes available. The user asked for the completed local movie, not only submission of the render job.

Required independent final acceptance: follow the exact local command in [VIDEO_ACCEPTANCE.md](/Users/JDNelson/KEEx-AI-INC/Flashlights-In-The-Dark/Visual-Production/Demos/V36-Expanded-Light-Show-2026-09-09-r1/Source-Audit/VIDEO_ACCEPTANCE.md). That audit independently checks complete decode, source-audio identity/alignment/tail and the 4,419-frame HDR10 timing; the renderer's own receipt does not replace it.
