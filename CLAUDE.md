# shipyard — working notes for Claude

Public repo (`git@github.com:wabbazzar/shipyard.git`, trunk `main`). It ships a
crew of five autonomous agents — each a headless `claude` invocation on a
systemd user timer (Linux) or LaunchAgent (macOS) — that design, build, release,
repair, and document *other* repos. This repo is the **implementation**; it
holds no project state.

Read `README.md` first for the product-level story. This file covers the things
that are only obvious after breaking something.

## Canonical model

Five **role ids** — `design build release medic scribe` — are the stable
identity: agent dir `agents/<role>/`, config section `[<role>]`, project prompt
`.agents/<role>.md`, event field `role:`. **Display names** (scheduler job names,
notification voice) come from the project config's `[names]` block, baked at
install time by `--theme plain|spacetime|custom:d,b,r,m,s`. No `[names]` block →
display == role id.

Never reintroduce the retired vocabulary (`quartet` as a role word, `augur`,
`guardian` as config sections/dirs). The `QUARTET_*` env vars and `QUARTET_DIR`
are the one intentional exception — they are the stable env contract baked into
every generated scheduler job.

`agents/lib/naming.sh` owns role→display/dir resolution. Use it; do not
hand-roll name mapping.

**Automation levels:** `[install] level = 0..5` (guide, gates, deploy, watch,
build, merge) decides which roles run and what they may do. `agents/lib/level.py`
is its only owner; `load_config_json` applies it. Unset = the behavior from
before levels. Write "level 3 (watch)", never `L3`: that is a config layer.

## Layout

```
agents/<role>/runner.sh   the entry point each scheduler job calls
agents/<role>/role.md     generic prompt; project appends .agents/<role>.md
agents/lib/               load-config.sh naming.sh post-run.sh log_event.sh
                          revert-merge.sh detect-trunk.sh mentat-proposal.sh
                          spawn.sh outcome-lineage.sh release-verdict.sh
                          shoulder-wire.sh toml-python.sh
                          incident-classification.sh rules-memory.py
                          job-fail-streak.sh scribe-publish.sh
                          build-worktree.sh path-fence.py
                          proposal_dedup.py incident-recovery.sh
                          gate-audit.py
                          hygiene-section.md principles-section.md
                          work-items.py
                          explain.py explain.sh explain-guide.md
                          release-cpu.py level.py crew-policy.sh
                          report-only-hooks/ own-skill.sh
agents/build/work-queue.py  approved work items → tickets → builds (docs/work-items.md)
agents/release/critic-*   shoulder mode (queue → watch → cold critique)
skills/                   the shared skills + install skill + gates template
kit/evals/eval-result.py  does an LLM eval's result file count as a pass?
kit/browser/              layout audit: audit.mjs (rules), layout-audit.mjs (runner)
kit/gates/                what level 1 copies into a project: the gate script,
                          one shim for every Git hook, the CI workflow
kit/deploy/               static-deploy.py: publish a static site, verify, roll back
install.sh                per-project installer / --doctor / --uninstall
dashboard/                private loopback operations view (dashboard/README.md)
scripts/                  leak-check, deck generator + freshness/render gates
tests/                    bats suite
docs/                     INSTALL.md, ADAPTING.md, shoulder-mode.md, the deck
```

## Gates — run these before claiming anything works

```bash
bash scripts/run-tests.sh        # full suite, ~4 min, no network/LLM (PATH shims); one file: bats tests/x.bats
bash scripts/leak-check.sh       # no owner/machine-specific data (also a pre-commit hook)
bash scripts/check-deck-fresh.sh # docs/shipyard-data.json regenerates byte-identical
bash scripts/check-syntax.sh     # every shell and Python file parses, no test line that bats ignores
node scripts/check-deck-render.mjs   # optional; exit 3 = playwright absent, not a failure
```

CI (`.github/workflows/checks.yml`) runs git-identity, leak-check,
check-syntax, deck-fresh (+ deck-complete), ticket-lifecycle, bats, and a
browser job (layout audit, deploy smoke check, deck render, dashboard) on push
to main and every PR. `core.hooksPath=.githooks`
is set locally, so leak-check blocks commits with a home path, private email,
or key-shaped string. If you need a literal example of a forbidden pattern, end
the line with the `leak-allow` marker rather than weakening the regex.

**Deck coupling:** `docs/shipyard-data.json` is *generated* from skill
frontmatter (`roles:`, `kind:`) + `install.sh`'s `GENERIC_SKILLS` line +
`docs/deck-editorial.json`. Touch a SKILL.md's frontmatter or the skill list and
you must `python3 scripts/gen-deck-data.py` and commit the regenerated JSON.
Prose edits go in `deck-editorial.json`, never in the generated file.
Avoid documentation bloat: update the existing canonical document instead of
adding a parallel explainer unless it serves a genuinely different reader and
job. When shipped behavior or public claims change, update the existing README
and GitHub Pages deck in the same ticket; completion requires the published
deck bytes to match the committed source.

**Test convention:** new behavior lands with a bats case shown failing against
the pre-change code first. `tests/helpers.bash` gives you a PATH shim
(`make_stub`) so no test ever reaches GitHub, the network, or a model, plus
`make_fixture_project` / `make_git_topology` / `run_runner`.

## Runner conventions

- `set -uo pipefail`; resolve `QUARTET_DIR` from `BASH_SOURCE` with an env
  override; argv parsed with an explicit `while`/`case`; unknown arg → exit 2.
- Config: `source agents/lib/load-config.sh`, `load_config_json` → JSON, then
  `jq`. Parses TOML via python3 `tomllib` (3.11+).
- Every run emits `job.start`/`job.end` JSONL via `agents/lib/log_event.sh`;
  `post-run.sh` is the trailer (job.end + medic escalation on failure).
- Exit codes are load-bearing: `2` = bad invocation/config, `3` = deliberate
  no-op (e.g. `build --mode incident`, critic delivery not-delivered).
- Never call bare `claude -p` — a bats case (`tests/token-caps.bats`) asserts
  every invocation carries a wall-clock timeout and a token cap.
- Generated units inherit nothing from the shell, so any new env knob must be
  baked into the unit by `install.sh` *and* documented in the `docs/OPERATIONS.md` env table.

## Safety posture

These agents run `claude --dangerously-skip-permissions`, unattended, with
commit and PR rights. Defaults must stay conservative: `[medic] can_merge`,
`[build] allow_no_ci`, and `[build] ticket_mode` are all **false**; design is
opt-in in `--agents`; medic never auto-fixes a `regression` — it writes an
incident-repair proposal that waits for the same human stamp. When adding a
capability, ship it behind a config key whose unset value is exactly today's
behavior, and prove that with a test.

## Work on `main`. No branches, no worktrees, in THIS repo.

**This checkout IS the fleet's live install.** Units point directly at
`~/code/shipyard`, and `.claude/skills/*` in every installed project are
symlinks into `skills/` here. That makes the usual branch hygiene actively
harmful:

- `.githooks/post-commit` resolves `git rev-parse --show-toplevel` and runs
  `reconcile-skills.sh --all`. Inside a **git worktree** that resolves to the
  *worktree*, so committing `skills/` there silently repoints **every installed
  project** at your temporary tree. This really happened (2026-07-27): five
  projects ended up with 7/7 skill symlinks into `.worktrees/…`; removing the
  worktree would have broken skills fleet-wide.
- Long-lived branches also mean the working tree on disk — the thing the timers
  execute — is whatever branch you last checked out, not `main`.

`reconcile-skills.sh --all` now relinks only projects whose scheduler jobs run
the checkout it is called from, so a worktree or scratch clone can no longer
repoint the fleet (a clone did, 2026-12-06). The live-tree reason below still
stands.

So: **commit to `main`, in this checkout, in small verified steps.** Every gate
still applies per commit (the suite, leak-check, deck-fresh, check-syntax);
"no branches" is not "no gates", and a red gate still never gets committed.

**The build crew is the exception.** From level 4 up its runner gives every build
a worktree under `.worktrees/` and opens the pull request itself
(`agents/lib/build-worktree.sh`). A build stays in the folder it was started in.

**Two agents at once → coordinate, don't isolate.** Check `git status` and
`git log --oneline -3` before you start and before every commit; if another
session has uncommitted work in the tree, scope your `git add` to your own files
(never `git add -A`) and say what you're touching. Serialize on the file, not on
a branch.

Recovery, if worktree links ever appear again:
```bash
ls -l ~/code/*/.claude/skills/ | grep -c worktrees   # must be 0
bash scripts/reconcile-skills.sh --all               # from THIS checkout
```

## How it's installed on this machine

Checkout lives at `~/code/shipyard`; units point directly at it, so **an edit
here is live for every project on the next timer fire**. There is no per-project
copy of the runners.

All crews use `--theme spacetime`, so `ls
~/.config/systemd/user/*-{mentat,helldiver,proctor,suk,chronicler}.timer` lists
them. Shipyard itself is at level 4 and `quizly` at level 2: it has no crew, and
`quizly-deploy.timer` looks for a new commit every minute and publishes it with
`kit/deploy/static-deploy.py` from this checkout. The other projects have no
level yet. Config for each is `<project>/.agents/config.toml`.

Every unit is generated with the same env block pointing back at the ice repo:
`QUARTET_NOTIFY_CMD=~/code/wabbazzar-ice/scripts/notify.sh`,
`QUARTET_EVENTS_DIR=~/code/wabbazzar-ice/data/events`,
`QUARTET_OPS_JSON=~/code/wabbazzar-ice/dashboard/src/content/ops.json`. So the
**live event stream is `~/code/wabbazzar-ice/data/events/YYYY-MM-DD.jsonl`**,
not `data/events/` in this repo (that dir only has stale local test output and
is gitignored). Shoulder-mode critics run as long-lived
`<project>-proctor-watch.service` units with
`CLAUDE_NOTE_CMD=~/code/wabbazzar-ice/scripts/critic-note.sh <project>`.

Useful:

```bash
systemctl --user list-timers '<project>-*'
./install.sh --doctor --project ~/code/<project>       # read-only drift audit, <1s
./install.sh --project ~/code/<project> --dry-run      # inspect before writing
systemctl --user start <project>-<display>.service     # run one crew now
tail -50 ~/code/wabbazzar-ice/data/events/$(date +%F).jsonl | jq .
```

`ice` also runs `--doctor` as a `[[medic.checks]]` entry, so install drift on
that project surfaces as a notify-only incident.

Day-to-day fleet operation is usually driven from the `~/code/wabbazzar-ice`
session (that repo is the owner's hub: notifications, dashboard, event store,
ticket queue). Work *on the agents themselves* happens here.

## CLAUDE.fragment.md

Not read by Claude Code. It is the **BopBop pack fragment** declared in
`pack.toml` (`fragment = "CLAUDE.fragment.md"`): when this repo is installed as
a context pack (`bopbop pack install …`), BopBop splices that file into the
consuming assistant's context. It is written for the *operator's* assistant —
"how do I check whether the agents ran, leave feedback, trigger a run" — not for
someone editing this repo. Keep it short, operator-voiced, and current with the
commands it names, the `packs/shipyard/` path, and the five canonical role ids.

## Engineering principles

The installer overwrites this section. Put project rules under their own
heading.

1. **Prove it, then claim it.** Run the change on the real system. Report what
   you ran, what you saw and what you could not check.
2. **Look at what you built.** Use the running interface with real input at its
   smallest supported size, including empty, long and error states. Unit tests
   do not show that it renders or can be reached.
3. **Reproduce before you fix.** Turn a reported bug into a test that fails
   along the path the user took, then make it pass. A test that passes without
   the fix proves nothing.
4. **Follow the evidence.** Read the real data, logs and earlier decisions
   before you form a theory. Correct a wrong value where it is produced, not
   where it is shown.
5. **Fail loudly.** No silent defaults, swallowed errors or quietly skipped
   steps. Unknown is not zero, and skipped is not passed.
6. **Never weaken a check to make it pass.** Fix the code or data, not the test,
   threshold or hook. If the check is wrong, say so and correct it as its own
   change.
7. **Keep tests off live systems.** Use disposable data. Never write to
   production, message real people or spend money from a test, and make the code
   refuse a live target.
8. **Keep one source of truth.** Look for an existing function, component or
   document before you add one. A fact shown in several places has one owner.
9. **Finish the whole path.** A change is done when a user can find it, use it
   and see the result after a reload, and everything else that uses the changed
   code still works. If that is too big, ship a smaller complete slice.
10. **Merged is not live.** After a release, confirm that the running system
    serves your commit. Before a live change, write down how to check and undo
    it.
11. **Protect what you did not create.** Preserve user data and other people's
    work. Stop only processes you started, by process ID.
12. **Stop when an outside service refuses you.** After one failed login or
    account challenge, tell the owner. Do not retry.

## Worktree hygiene — MANDATORY

The working tree must be clean before and after every task. A dirty tree
aborts the build crew, blocks deploys, and pages the owner.

1. **Before writing any file:** run `git status`. If there are changes you did
   not make, stop and find their owner; do not pile work on top of them.
2. **Before ending any task or session:** commit every change you made, with
   explicit `git add <files>` (never `-A`), or revert it. There is no "commit
   later".
3. **No untracked leftovers.** Every file you create is committed or added to
   `.gitignore` in the same commit. Scratch files live outside the repo.
4. **Extra git worktrees are temporary.** When the branch is merged or
   abandoned, `git worktree remove` it and delete the branch. Push a branch
   that still has unmerged work before removing its worktree. Never leave a
   worktree behind in `/tmp` or under the repo.
5. **No stashes left behind.** Apply or drop your stash before ending.
6. **Prove it:** `git status --short` prints nothing, and `git worktree list`
   shows only worktrees in active use right now.
