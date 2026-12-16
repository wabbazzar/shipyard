# Keep incidents open when a drift check cannot collect evidence

- **Status:** Complete
- **Priority:** high
- **Type:** feature
- **Estimated points:** 2

## Incident and contract

A deploy check timed out while obtaining its comparison input. Medic surfaced
a drift incident although no comparison had completed. A check can choose a
distinct application exit code when it detects that condition itself. Medic
needs to preserve its last confirmed result until the check can measure again.

## Acceptance and verification

Delegation: subagent — implement the per-check exit code, documentation in
the runner, and hermetic medic scan regressions. The operator owns downstream
check adoption.

- [x] An explicitly configured inconclusive result records the check and exit
  code in the run log and leaves the existing incident and last pass intact.
- [x] A subsequent positive observation resolves the earlier incident.
- [x] Default failures, invalid configurations and wrapper timeouts retain
  their existing failure handling. Validate these through the normal scan.
- [x] Run focused Bats, the full suite, syntax and the repository gates.

## Verification ledger

Builder: delegated runner implementation and scan tests. On the original
runner, a check that returned its configured inconclusive code produced a
new drift candidate. The regression now proves that a subsequent inconclusive
scan preserves both the previous pass timestamp and the tracked failure.
The classifier and restart command remain idle until the next observation.
A positive observation then resolves the incident. The full local Bats run
passed 1,073 tests. Shell syntax, leak, deck and lifecycle gates passed.
