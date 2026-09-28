# Live performance system — December 2026

Decision recorded 2026-09-11. Implementation authorized by Jon in the planning
conversation. This is the production work record, not a claim of release or
physical-device acceptance.

## Musical decisions

- Clare conducts; Jon performs phrase cues, tempo taps and expression on nomad-01.
- nomad-01 connects by Ethernet to the dedicated TP-Link router. Performance
  operation is offline, with preloaded content and unicast OSC normal traffic.
- Thirty primary phones plus six reserves provide all electronics and lighting.
- Electronics plus exactly six Light Chorus primer lanes are the performance
  material. Mockup choir, practice piano and click are excluded.
- September 14 targets complete V36 coverage through live section entrances;
  audio inside those first sections plays at its natural fixed rate.
- Later phases introduce smaller attacks, natural tails and approved holds.
  Tempo taps do not stretch recorded audio. AI assistance is advisory/authoring;
  the operator and deterministic playback path remain authoritative.
- Fallback order: simplify live cues first; separately rehearse fixed playback
  only if needed. Never switch automatically into a divergent fixed timeline.

## Work sequence

1. Record source/build/network state; correct signing and release numbering.
   Measure disposable build caches before proposing cleanup; target 50 GB free.
2. Fix clock convention, cancellable scheduling, latched stop, session fencing,
   correlated acknowledgments, identical retries and strict media readiness.
3. Generate V36 profiles, full cue table and per-endpoint lighting from the
   September 9 reviewed choreography; preserve inactive legacy recipe releases.
4. Export current clean electronics and six normal-primer lanes from their common
   Logic origin. Generate section audio; Jon auditions transitions and tails.
5. Add Prepare/GO/section selection/hold-next/tap controls and phone diagnostics;
   build matched iOS, Android and macOS candidates and test ordinary installation.
6. Measure physical devices, increasing from both platforms to six then all 36.
7. Only after the full traversal passes, develop beat transport, fenced reserve
   takeover and expressive event scheduling. A new v3 contract must be explicitly
   implemented and tested on all three platforms; remembered drafts are not code.

## Calendar and ownership

| Date | Target |
| --- | --- |
| September 11–12 | Core repairs, source record, cue table, clean exports, build preparation |
| September 13 | Matched candidates, tester installation, full traversal on both platforms |
| September 14 | Full section-based rehearsal attempt and anonymous device inventory |
| September 28 | Full 36-phone evidence and finer live-tempo prototype |
| October | Refine holds, balance, timing, recovery and operator workload with Clare |
| November 2 | Select demonstrated premiere mode |
| November 16 | Freeze and install accepted concert candidate |

Codex implements and tests software, generators, diagnostics and release records.
Jon provides hardware/account access, auditions musical edits, and coordinates
Clare, singers and the venue. Exact December date and router model/firmware remain
unconfirmed. Both an iPhone and an Android are available for weekend testing.

## Acceptance

| Measurement | Section release | Premiere instrument |
| --- | ---: | ---: |
| Physical input-to-output latency p95 | <=200 ms | <=100 ms |
| Across-phone onset spread p95 | <=40 ms | <=30 ms |
| Duplicate starts / output after latched stop | 0 | 0 |

Targets are engineering gates, not observed results. Packet ACKs are not physical
sound/light onset. Test +/- clock offsets, loss/reordering/duplicates, scheduled
cue then panic, interruption during loading, restart/rejoin, mismatched packages,
missing assets, duplicate routing and unavailable outputs. Traverse every section,
the opening, M104 handoff and final tail. Require three full ensemble traversals
and 45 minutes of operation before concert freeze. Jon/Clare assess musical feel;
venue audience-position listening establishes phones-only audibility and balance.

## Known dependencies at implementation start

- Production apps use protocol v2 and legacy V26 recipes. V36 review files are
  separate authoring evidence and must not be marked ready just by repackaging.
- September 9 audio review includes rehearsal material. A verified current clean
  electronics-only export and six approved primer lanes must be established.
- TestFlight enrollment was closed to new testers; Android tester access was
  unverified. Store processing and actual installation are separate release gates.
- TestFlight expires after 90 days; distribute a fresh November candidate.
- Physical connection, optical/acoustic measurements, transition audition and
  venue approval cannot be substituted by automated test success.

See `IMPLEMENTATION_LOG_2026-09-11.md` for work and evidence as it accumulates.
