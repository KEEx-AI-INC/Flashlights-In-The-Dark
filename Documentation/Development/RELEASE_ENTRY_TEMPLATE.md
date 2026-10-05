# Platform version build release record

Replace placeholders with verified facts or “unverified.” Keep Mac and phone versions separate. Do not include private singer names, installation identifiers or secrets.

## Artifact and source

| Field | Value |
| --- | --- |
| Platform and version/build | TODO |
| Artifact revision and SHA-256 | TODO |
| Bundle identity, signing and configuration | TODO |
| Source commit and branch | TODO |
| Clean or dirty source snapshot | TODO |
| Recoverable source archive/patch and file-hash manifest | TODO durable location and hash |
| Toolchain and dependency lockfiles | TODO |
| Bundled score/audio/video/spatial manifest hashes | TODO |
| Comparison baseline and chronology limits | TODO separate Mac and phone anchors |

## Material changes

- Behavior and audio: TODO
- UI and operator workflow: TODO
- Protocol and compatibility: TODO
- Roster, singer identity and technical assignment: TODO
- Resources and diagnostics: TODO
- Preserved behavior and excluded proposals: TODO

## Compatibility and validation

| Mac version/build and artifact revision | Phone platform/version/build | Unit/component evidence | Simulator/integration evidence | Physical evidence and remaining gate |
| --- | --- | --- | --- | --- |
| TODO | TODO | TODO | TODO | TODO |

Record test date, command/procedure, result/count and sanitized evidence location. For physical tests distinguish discovery, roster, Save feedback, outgoing claim, controller admission, readiness, STOP, audio/torch and reconnect. Identify injected fixtures, mocked output, shared-port limitations and steps not exercised.

## Distribution events

| Event | UTC timestamp | Local timestamp with timezone/offset | Evidence or status |
| --- | --- | --- | --- |
| Archive created | TODO | TODO | TODO |
| Upload accepted | TODO or not uploaded | TODO | Receipt/status |
| Processing completed | TODO or unverified | TODO | TODO |
| Available to intended testers | TODO or unverified | TODO | TODO |
| Physical acceptance | TODO or failed/unverified | TODO | TODO |

## Known issues and rollback

- Known failures and rehearsal impact: TODO
- Remaining acceptance gates: TODO
- Previous compatible artifact, hash and availability: TODO
- Operator-state backup and restoration procedure: TODO private approved location, no contents
- Rollback steps and compatibility constraints: TODO
- Superseded artifact or later correction: TODO

## Evidence retention

Link sanitized durable reports and identify approved private storage for raw diagnostics and backups. Do not rely on a temporary directory as the sole release archive. Follow the [workflow](RELEASE_RECORD_WORKFLOW.md) and add this entry to [release history](../../CHANGELOG.md).
