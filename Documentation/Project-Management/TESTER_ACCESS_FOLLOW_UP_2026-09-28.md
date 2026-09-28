# Tester access follow-up — September 28, 2026

Saved at the composer's request for a later check. This is a dated checkpoint,
not a claim of current installation or performance readiness. No outreach or
scheduled follow-up is requested by this note.

## Verified checkpoint

- Google Play: five addresses added to the existing internal-testing list;
  all 58 original addresses preserved; 63 saved addresses total. Of 25
  Android/unknown-platform singers with reliable reconciled addresses, 24
  have a saved matching address. Build 1.2.0 (18) is available to internal testers.
- Apple: 16 testers added to the existing external TestFlight group; 57 total.
  All 31 reliably identified iOS/unknown-platform singers have their supplied
  preferred address in the group. Existing named members were preserved.
- Latest iOS build 1.2.0 (18) is assigned to the external group but **Waiting
  for Review**. Older build 1.0.5 (14) is marked Testing. Membership does not
  prove invitation delivery, installation, or latest-build availability.
- The two similarly named singers have been resolved as separate people in
  private records. Preserve their separate seats and assignments; do not merge
  or reopen that identity question.

## Questions for another day

- [ ] Obtain a Google-account email for the one uncovered singer whose supplied
  Yahoo address Google rejected. Do not interpret Google's rejection as proof
  that the mailbox does not exist.
- [ ] Confirm the Google account used by the singer whose preferred Gmail alias
  did not persist separately after saving. The existing contact address remains
  covered; equivalence of the two accounts has not been established.
- [ ] Clarify unmatched roster identities and missing reliable account emails
  using the private exception list. Do not guess addresses from names.
- [ ] Recheck Apple's external review status and actual availability of build
  1.2.0 (18), separately from tester membership and invitation state.
- [ ] Verify installation and physical sound/light behavior on Android hardware;
  emulator tests do not establish speaker/torch latency or ensemble stability.

Resolved non-blocker: the singer whose iCloud address Google rejected is already
covered through the existing Gmail address. Preserve that saved entry.

## Private evidence on this Mac

Names, email addresses, account-specific exceptions, and before/after exports
are deliberately kept outside the repository. Open:

```sh
open "$HOME/Library/Application Support/FlashlightsRosterAudit/2026-09-28/TESTER_COVERAGE.md"
```

The same directory contains `singer-email-platform-audit.csv`,
`tester-coverage-verification.json`, the Google before/after lists, and Apple
before/after exports. These files are local private evidence, not portable
repository dependencies. Do not commit or publish them.
