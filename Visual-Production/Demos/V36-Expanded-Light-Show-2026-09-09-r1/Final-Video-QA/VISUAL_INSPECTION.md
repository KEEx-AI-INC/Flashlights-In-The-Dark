# Final movie: bounded visual inspection

Twenty exact frames were extracted from the finished HDR movie and inspected as SDR previews. No material visual defect was found in these samples. This is a still-image inspection, not an audio audition or continuous-motion review.

![Final movie contact sheet](final_video_contact_sheet.jpg)

## Provenance

- Movie: `FlashlightsInTheDark_v36_Expanded_720p10_HDR10_2026-09-09.mp4`
- Size: 27,489,495 bytes.
- SHA-256: `bc3da6b4a6dda7921438dd8cbadd12dbead9ab8ef5c2db708490faf3203cac63`.
- Extraction was performed on Apex-01 after matching its movie hash to the local delivery. The finished movie was not modified.
- Exact zero-based frame selection: `n = 10 × seconds`, with no approximate seeking. HDR BT.2020/PQ was converted back to linear BT.709 using the established 100-nit reference, then processed through the approved Mobius SDR preview transform.
- [Machine-readable evidence](final_video_stills.json) includes each frame's timestamp, frame index, full-resolution still path, SHA-256, corresponding control-state counts, probe results, and exact conversion filter.

## Observations

| Passage and sampled times | Visual result |
| --- | --- |
| Opening: 6.3, 8.0, 10.0 seconds | Illumination progresses from audience left through the center to the right, with soft residual points. Floor and nearby bodies visibly receive light; the emitters remain compact points. The separate samples establish spatial progression, not smooth-motion acceptance. |
| Opening end: 11.8 and 11.9 seconds | Phone emitters and their associated spill are extinguished; faint shell and ensemble outlines remain. |
| Before/interlude: 216.1, 219.5, 220.3, 232.0 seconds | Right-half note-linked activity broadens across both halves in the electronic section. Individual phone points remain distinguishable. |
| Dense climax: 243.7 seconds | Both halves are active. Readable phone points, body edges, floor spill, and restrained haze convey the ensemble-wide illumination without dominant compositor halos. |
| Dissipation: 249.0 and 253.0 seconds | Density and spill visibly fall from the peak to isolated residual points. Serialized control states at these samples contain 19 and 4 active phones, respectively, versus 30 at the sampled climax. |
| Blackout: 255.2 and 275.2 seconds | No phone points or lingering phone-light pools are visible. Faint ensemble and shell silhouettes remain. |
| Tender return: 276.3 and 279.6 seconds | A localized return opens into a wider, softer right-half glow; it is visibly less intense than the sampled climax. |
| M104 handoff: 298.6 and 299.5 seconds | A clean dark frame is followed by the clear bilateral shared attack. |
| Chandelier: 420.0 seconds | Soft overlapping glows and sparse points read distinctly from the dense interlude, with much lower spill. |
| Final held image: 441.8 seconds | All phone effects are extinguished. Very faint ensemble and conductor traces remain, but the SDR preview is intentionally near-black; the tail should not be described as brightly readable silhouettes. This final frame covers through 441.9 seconds. |

All sampled views retain the same audience-wide framing and contain the whole ensemble. The phone points appear in the modeled smartphone region, below the folder's upper edge; the dedicated earlier close-up audit established the actual camera-flash surface anchor.

## Limits

SDR tone mapping is not a calibrated HDR display assessment. Individual stills cannot prove flashing cadence, smooth motion, musical response, or audience comfort. No sound was auditioned in this inspection. Frame/timing, source-audio alignment, and whole-file decoding were verified separately. Continuous musical review with sound remains the composer's artistic acceptance step.
