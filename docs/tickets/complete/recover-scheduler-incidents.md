# Close incidents from the service that actually recovered

- **Status:** Complete
- **Type:** bugfix
- **Priority:** high
- **Estimated points:** 3

## Reproduction

A successful daily release left its post-run incident open. The originating
failed job had the same episode ID as the incident, but the tracker had
prefixed its already-qualified unit a second time. Two frozen scheduler
incidents also persisted after successful deploys. These oneshots do not
write crew result files. An inactive service can represent either success
or failure.

## Repair and verification

The post-run source now supplies its canonical unit. For old tracker rows,
use the originating failed job, matching its episode and service, to
identify the unit. Apply the existing newer-pass test to its result.
For a systemd failure with no crew result file, inspect the named user
oneshot. Require a successful, normally exited invocation that started
after the incident and has finished by the time of inspection. Cache the
query per unit during each scan. An unavailable manager supplies no
recovery evidence.

Delegation: inline (the prior fix to the source was already in progress;
the operator ran the reproduction and verified the repair).

- [x] Regression tests failed against the earlier implementation for both
  the qualified-name case and a real scheduler incident ID.
- [x] A probe with the same name, a different job with the same episode, an
  old run, an in-progress run and an unsuccessful exit leave the incident
  tracked.
- [x] A later successful invocation closes the matching incident once.
- [x] Test both in the normal recovery helper; confirm the dashboard through
  existing medic scans and keep the historical event stream append-only.

## Verification ledger

The full Bats suite passed all 1,073 cases, including the inconclusive-check
contract. Syntax, leak, deck and lifecycle checks passed. On installed
projects the scheduled scans emitted two resolutions supported by a later
successful deploy invocation and four supported by the originating failed
episode plus a later passing release result. The normal scan removed those
six tracker entries while retaining the original failure events.
