# V36 full 3D demo production

This local Blender production translates the composer-designated V36
minimum-viable 2D light-show draft into a cinematic 3D concert-hall proof.
It is a visual review artifact and remains `runtimeEligible: false`.

## Frozen source contract

- 59 logical singer positions: 28 Shadow Chorus and 31 Light Chorus.
- Round 2 appearance is device-based rather than membership-based: all 36
  registered phone positions use the Light singer mesh, whose source geometry
  already contains its hanging phone; all 23 non-phone positions use the
  Shadow singer mesh. The distributed endpoint layout creates the mixed stage
  pattern without changing show-control routing.
- Four elliptical-shell rows with 14, 15, 15, and 15 singers.
- The topology's `r2` and `r4` retain the half-position horizontal offset.
- Because the source drawing numbers rows upstage-to-downstage, physical riser
  elevation is explicitly mapped `r4=stage`, `r3=12in`, `r2=24in`,
  `r1=36in`.
- 30 primary phones and six connected, normally dark reserves.
- Exact strict note gating, decorative brightness texture, and phase ownership
  come from the committed V36 render sources—not compressed-pixel inference.
- No procedural duplicate phone, screen, or lanyard is added in Round 2. A
  small emissive cap is aligned to the top edge of the phone already modeled
  in the Light mesh. Authored phone color is evaluated at 60 fps: normal pearl white, the m96
  gold-glitter approach, the unified warm m104 glow, and the ending
  pearl/gold glimmer. Sparse 3D phone-top sparks remain note-gated and only
  appear above the source texture's explicit sparkle threshold.
- Measure 104 changes phase at 298.6276862745 seconds and stays globally dark
  until the shared attack at 299.4610196078 seconds.
- The approved 48 kHz stereo reference audio is muxed without artistic change.

The accepted named video remains under the ignored `Blender/References/`
directory. Round 2 embeds no performer names and renders no text labels. Do
not commit performer identifiers or publish the private reference.

## Camera direction

`camera-plan.json` preserves frequent full-group views and the centered
conductor relationship established by the 2D proof. One wide view now verifies
the complete tech-control asset at stage-right behind the chorus (audience
left). New closeups and moving
angles are cut at score/form landmarks. A continuous crane-wide shot spans the
measure-104 blackout so the redistribution remains legible rather than hidden
by an edit.

## Rendering

The production target is 3840x2160, 60 fps, 440.2 seconds, HDR10/PQ HEVC with
the accepted AAC audio stream. The scene retains a Cycles/Metal archival
profile, while the complete production master uses Blender 5.2 EEVEE with
full-resolution screen ray tracing, Fast GI, TAA8, motion blur, and authored
closeup depth of field. Both profiles use linked instances of the two singer
sources plus one supplied conductor and one supplied seated tech-control
station. Never realize 59 independent singer mesh copies. Two modeled PA
speaker cabinets sit mostly obscured behind the outer back-row singers.

The resumable HDR pipeline renders 120-frame OpenEXR transactions, fully
validates each HDR10 HEVC segment, atomically records hash-bound state, and
deletes only EXRs belonging to an already verified segment. The final assembly
stream-copies the accepted AAC packets, performs a full decode and HDR metadata
audit, creates an SDR review proxy, and can atomically deliver the master to
`/Users/JDNelson` on Nomad-01.

```bash
python3 Visual-Production/Blender/Scripts/render_v36_round2_3d_hdr_pipeline.py preflight
python3 Visual-Production/Blender/Scripts/render_v36_round2_3d_hdr_pipeline.py benchmark
caffeinate -dimsu -- python3 Visual-Production/Blender/Scripts/render_v36_round2_3d_hdr_pipeline.py run --deliver-after-run
```
