# Resolve the shoulder critic in the watcher environment

- **Status:** Complete
- **Type:** bugfix
- **Priority:** high
- **Estimated points:** 3
- **Created:** 2026-12-15

## Reproduction and scope

The systemd release watcher repeatedly emitted `release.critique.spawn_failed`
with exit 127 and `claude: command not found`. Its process PATH omitted the
user's executable directory. The CLI was executable there and the scheduled
release job completed. Doctor still reported a clean installation. The
watcher template introduced in `19abfe27` omits the search path supplied to
scheduled jobs. Neither an API request nor a retry can repair that lookup.

## Implementation and verification

One phase. Use the scheduled jobs' existing executable search path for the
generated watcher. For an opted-in systemd watcher, check its installed
declaration and resolve the configured reviewer using the live process's
environment. Report absent evidence separately. Describe how incident
evidence qualifies an install invariant for doctor in the install guide.

Delegation: subagent — implement the installer, fixture, guide and public deck.
The operator owns deployment and verifies the fresh service.

- [x] A regression fixture exposes the old false clean. Doctor detects a
  missing executable when the same CLI resolves in the operator's shell.
- [x] Installing the watcher and providing the configured executable clears
  the finding. Checking it never invokes a model or prints environment values.
- [x] Cover an unavailable process, a stale reviewer, and a non-executable file.
- [x] Run focused and full Bats suites, bash syntax, leak, lifecycle and deck gates.

Dependencies: the current-user systemd service and Linux procfs provide live
launch evidence. LaunchAgent behavior is outside this incident. Keep old
event history available to medic and preserve the existing opt-in behavior.

## Verification ledger

Builder: delegated installer and doctor repair. The new regression failed on
the original implementation because doctor exited 0. After the change the
32 shoulder wiring tests and all 1,069 tests in the full local suite passed.
Syntax, public leak, generated deck, deck completeness and render gates passed.

The operator confirmed the finding against the running Linux installation,
refreshed four generated watcher units and verified that all four doctors
cleared. In an isolated one-file review with the same hook and watcher,
the original service environment produced exit 127, zero tokens and a
retained queue. The refreshed environment produced a critique, 17 tokens and
a consumed queue.
