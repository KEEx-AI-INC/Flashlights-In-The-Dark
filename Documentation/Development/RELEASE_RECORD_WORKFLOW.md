# Release record workflow

Every rehearsal or distribution build needs a tracked record of what changed, what was built and what was actually verified. This workflow records evidence; it does not authorize deployment or bypass rehearsal acceptance.

## Before building

- [ ] Copy the [release entry template](RELEASE_ENTRY_TEMPLATE.md) to a dated platform/version/build file and link it from the root [release history](../../CHANGELOG.md).
- [ ] Name the comparison baseline independently for Mac and phone. Include source commit, branch, dirty status and any unresolved chronology limits.
- [ ] For a dirty source snapshot, retain an exact file manifest with SHA-256 hashes and a recoverable patch/archive in approved release storage. A commit alone does not reproduce dirty files; temporary paths are not durable storage.
- [ ] Record intended behavior, UI, audio, roster/assignment, resource and protocol changes, including explicitly unchanged compatibility contracts.
- [ ] Preserve current operator data and identify a known rollback artifact. Keep private backups and raw diagnostics outside the public repository.

## Before calling a build verified

- [ ] Record platform, version/build, toolchain, build configuration, signing/bundle identity, artifact hash and asset-manifest hashes.
- [ ] List each tested Mac/phone pairing and exact versions. Do not infer compatibility from matching build numbers.
- [ ] Separate unit/component tests, simulated integration and physical-device tests. Record commands, counts, date, outcome and limitations; a mock response is not a live controller acknowledgement.
- [ ] For physical acceptance, trace discovery, roster receipt, dropdown selection, Save feedback, outgoing identity, controller claim/admission, readiness, STOP and reconnect. Record any missing step as unverified.
- [ ] Record known issues, rehearsal impact, rollback steps and remaining acceptance gates. Use synthetic identities in committed examples.

## Distribution and follow-up

- [ ] Record archive creation and upload times in UTC and local time with timezone/offset. Record upload acceptance and receipt separately from processing completion and tester availability.
- [ ] State local-only, uploaded, processing, available, rejected or superseded explicitly. A successful upload does not prove availability or physical readiness.
- [ ] Link sanitized durable evidence. Keep secrets, real singer/device identifiers and private operator records out of tracked files.
- [ ] Verify relative links, inspect the exact staged diff and commit only intended release documentation when the checkout is dirty. Preserve concurrent changes. Push/upload only under the applicable authorization.
- [ ] Update the entry after physical retesting or supersession, retaining earlier failed results and their dates. Add a new entry when a new artifact is built; identify revisions that share a version/build by hash.

## Current compatibility checkpoint

| Mac | Phone | Evidence | Remaining gate |
| --- | --- | --- | --- |
| 1.2.0 (21) | iOS 1.2.0 (19) | Physical discovery, clocks and visible roster after a user-directed network change | Physical identity/readiness test failed |
| Revised local 1.2.0 (22) | iOS 1.2.0 (19) | Signed Mac build and isolated form tests; one physical phone reached Ready after reinstall/Save, then again after phone app restart | STOP/fresh-session recovery, physical outputs, sustained reconnect and actual socket-loss recovery remain unverified |
| Revised local 1.2.0 (22) | Unchanged phone 19 source in iOS Simulator | App built and launched; shared host IP/UDP 9000 blocked representative roster/Save test | No end-to-end Simulator pass; temporary route removed |

See the [October 5 audit](MAC_CONTROLLER_CHANGELOG_2026-10-05.md) for the baseline caveat and release details.
