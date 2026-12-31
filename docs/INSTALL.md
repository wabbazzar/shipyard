# Installing the crew — the six-layer model

A harness ships in layers: a generic core at the bottom, operator taste at the
top. **Installing is writing the top layers; upgrading is pulling the bottom
one.** Every layer is inspectable and revertable, and the repo keeps nothing it
didn't choose.

The `install` skill (`skills/install/SKILL.md`) drives the human-facing flow;
`install.sh` does the mechanical writes. This document is the model they both
implement.

## Automation levels

`[install] level` in `.agents/config.toml` decides how much Shipyard does for a
project. Set it with `install.sh --project <dir> --level N`. Each level includes
the ones before it.

| Level | Name | Adds | Scheduled roles |
|---|---|---|---|
| 0 | guide | engineering principles, skills, gate file, ticket folders, worktree rules | none |
| 1 | gates | [commit, push and CI checks](#level-1-commit-push-and-ci-checks) | none |
| 2 | deploy | [verified deploys, a drift check, rollback](OPERATIONS.md#deploys), for a static site with a `[deploy]` table | none |
| 3 | watch | agents that watch and propose | design, release, medic |
| 4 | build | agents that open pull requests | all five |
| 5 | merge | `can_merge` is on | all five |

- **Unset** means the behavior from before levels: `--agents`, `can_merge` and
  the rest work as documented below.
- **Levels 0 to 2 run no agents.** They need git, jq and Python 3.11+, from
  level 1 up `gh` to land on GitHub, and no `claude`, scheduler, role prompts or
  existing config. On a repository without `.agents/config.toml`, `--level 0` to
  `--level 2` creates it. From level 1 up the project must be the top folder of
  its Git repository.
- **From level 2 up a `[deploy]` table gets a timer,** `<project>-deploy`, which
  needs systemd. On macOS the installer prints the command to run instead. A
  unit of that name that this installer did not write is never replaced: the
  install stops and names it. Below level 2 the timer is removed. The site stays
  as it is.
- **On Linux run `loginctl enable-linger` once.** Without it systemd stops your
  timers, the crew's and the deploy's, when you log out.
- **Fewer roles:** `[install] agents = ["scribe"]` keeps only the listed roles
  of those the level allows. It needs a level, and `--agents` is refused next to
  one.
- **Changing the level:** run the installer again. Going down stops the jobs the
  new level does not run, a run in progress included, and removes them. The
  release critic (`--wire-shoulder`) goes when `release` does, and is restarted
  when it stays.
- **Contradictions are refused.** The installer stops before writing anything,
  and doctor reports, when a key disagrees with the level: `can_merge = true`
  below 5 or `false` at 5, `allow_no_ci = true` from 1 up, `[scribe] publish =
  "push"` from 4 up, `[shoulder] auto_wire = true` where `release` does not run.
- **At level 3 git enforces "propose only".** A crew run cannot commit, change a
  branch, rebase or push in this project, `--no-verify` included. It can stash,
  fetch, and fast-forward to what the remote already has, but not fetch straight
  into a local branch (`git fetch origin main:main`). People working in the same
  checkout and other repositories the run touches are not affected. This needs
  git 2.31 or newer; without it the run refuses to start.
  What you approve at this level you build yourself, for example with
  `/execute-ticket`. In a project with [a ledger](work-items.md#starting-a-project)
  the work board says so. It closes the item when the finished ticket names it in
  its metadata and the work queue, or `work-items.py sync`, has run since.
- **That stops accidents, not a model working around it.** Git cannot refuse a
  switch to another branch, a commit on a detached HEAD, a stash, or a merge or
  `git rebase --no-verify` left unfinished. When the run does one of these and
  the branch, the index or the stash list ends up different, you are notified.
  Not covered: staging and unstaging files, `git branch -c`, `git stash drop`,
  edits to files, and commands that clear their environment, push from another
  clone or call the GitHub API. For a guarantee, give the crew credentials that
  cannot write.
- **At level 4 and 5 every build gets a git worktree of its own**,
  `<worktree_dir>/build-<ticket>` on branch `build/<ticket>`, cut from the remote
  trunk. The shared checkout keeps its branch, commit and files. Only the ticket
  is taken from there, so edits in progress neither stop a build nor end up in
  one, and `[build] reconcile_trunk` is not used. A second try gets a new branch,
  `build/<ticket>-2`, when the first one left work on its branch. If the project
  does not ignore the worktree folder, the runner lists it in `.git/info/exclude`.
- **The runner publishes, not the model.** When the model stops, the runner
  compares the changed files with `[build] forbidden_paths` and `in_scope_paths`,
  and scans the new commits for secrets with the
  [level 1](#level-1-commit-push-and-ci-checks) settings, whatever hooks the
  project has. Then it pushes the branch, opens the pull request and removes the
  worktree. A nightly run opens at most one pull request.
- **When a check fails or cannot run, nothing is published.** The work stays on
  the local branch and the owner gets one notice with the reason. The same happens
  when the model fails, runs out of time or says the work is not ready, when those
  two path lists or `[gates]` change during the build, when its commits are already
  on the remote, and when a git stash with the same files disappears meanwhile. If
  only the model's report may hold a secret, the pull request opens without the
  report.
- **A build that is cut off is reported too:** at once when it was stopped, by the
  next build when it was killed. A failed nightly build still exits 0, because
  medic would page again for a failed unit; its `job.end` says `fail`. When
  systemd's own time limit stops it, the unit fails all the same, and medic does
  page again.
- **The worktree stays only when git cannot save the work on the branch,** for
  example because the model committed or left new files in a submodule. The notice
  says where it is, and no later build touches it.
- **This holds git, not the machine.** While the model runs, git refuses its
  pushes to any remote, any change to another branch and every command in the
  shared checkout. That needs git 2.31 or newer; without it the build does not
  start. A model can still write to other folders, call the GitHub API with the
  token it finds, clear its environment, and push from another clone or a
  submodule. Where git's settings have a `pushurl` or a `pushInsteadOf`,
  `git push --no-verify --no-signed` can get out as well.
- **`can_merge` reports the decision; it does not merge.** Merging is done by
  whatever watches your pull requests. It should read `[install] level` from
  `.agents/config.toml` on the remote base branch, where a pull request cannot
  raise it, and below level 5 leave crew pull requests to the owner, except those
  that change only documentation.

Projects with a level are listed in `~/.config/shipyard/projects`, which is how
skill updates reach the ones that have no scheduler jobs.
The skill links point at this machine's Shipyard checkout, so the installer lists
them in `.git/info/exclude`: each clone of the project runs the installer itself.

`agents/lib/level.py` is the only place these rules live. Levels are always
written with their name, because `L0` to `L5` below are the configuration
layers, which are something else.

### Level 1: commit, push and CI checks

One script does the checking, `scripts/shipyard-gates.py`. The installer copies
it into the project. Commit it, so that CI and other machines have it too: it
needs Python 3.11+ and no Shipyard checkout. Every install replaces it, so do not
edit it, and leave it out of your formatter and linter.

| When | What must be true |
|---|---|
| commit | nothing staged, and nothing in the message, looks like a secret. A `fix:` commit changes a test, or its message has a `No-test: <reason>` line. `fix(deps):` needs neither |
| push | no commit that the remote lacks holds a secret, not even one that a later commit removes. Then `typecheck` and `test_cmd` pass, here or, on the way to a pull request, in CI. Nothing goes straight to the trunk on GitHub |
| CI | the same, for every tracked file and every new commit |

- **Commits reach the trunk through CI.** Commit on the trunk as usual. Instead of
  `git push`, run this in the background:

  ```sh
  python3 scripts/shipyard-gates.py land
  ```

  It opens a pull request, waits for the checks and moves the trunk to that same
  commit. It needs `gh`, the GitHub CLI, version 2.40 or newer and signed in, and
  a green run of a GitHub workflow for the pull request. Checks of pushes and of
  other services can stop a landing but are not enough for one: a project whose
  tests run elsewhere sets `landing = "push"`. Exit 0 landed, 1 the checks failed
  (it prints why; commit the repair on top and run it again), 2 could not run, or
  `gh` kept failing, 3 still waiting, 4 rebase first. With 4 it also closes the
  pull request that it had opened for the old version, unless that one waits for
  the owner.
- **Crew pull requests** wait for the owner below level 5, and `land` ends with 3,
  unless they change only documentation: `README.md` and Markdown files under
  `docs/`, but no links, hidden folders or names such as `CLAUDE*`, `AGENTS*` and
  `GEMINI*`. A document that `CLAUDE.md` includes still counts, so keep what steers
  agents out of `docs/`.
- **Straight to the trunk** may go the first push of a new repository and a push
  that only takes back earlier commits (`git revert`). `landing = "push"` under
  `[gates]` allows all of them, and so does a remote that is not on GitHub. The
  hook stops accidents: protect the branch on GitHub too, if your plan has that.
- **The trunk** is `branch` in the config, or else what `origin/HEAD` names, `main`,
  `master` or, as a last guess, the current branch. Set `branch` if it is another.
- **A check that cannot run blocks**, like one that fails. A missing `test_cmd`
  or `typecheck` counts as one. A project with nothing to run says so:
  `typecheck = "true"`. A branch from before the install has the settings of the
  trunk.
- **Findings** name the file, line and rule, never the text. To make an
  exception, put `leak-allow` on the line, or add an entry such as
  `"private-file:config/dev.pem"` to `[gates] allow`. The output counts
  exceptions. These need none: placeholders (`EXAMPLE`, `your-...`, one character
  repeated), passwords for `localhost`, and `.env.development`, `.env.test` and
  Helm's `templates/secret.yaml` as long as no key is in them. `.envrc` and
  `*.tfvars` are refused by name, whatever is in them: allow yours. The public
  profile cannot tell a web route that starts with `/home/` from a home folder, and
  does not see one inside Markdown emphasis. Compressed files are not opened. CI
  also scans the files you had before: `python3 scripts/shipyard-gates.py secrets`
  shows what it will find.
- **Hooks you already have keep running**, before the gate, with the same
  arguments and input. Git reads hooks from one folder only, so the installer
  points `core.hooksPath` at `shipyard-hooks` inside the Git folder, and the
  hooks there call yours. Level 0 and uninstall put the setting back. Git does
  not copy hooks to a new clone: run the installer there too. Run it again after
  you move the project folder, because until then Git finds no hooks at all.
  `pre-commit install` and lefthook 2.2 refuse while `core.hooksPath` is set: run
  `git config --unset core.hooksPath`, then theirs, then Shipyard's installer. An
  older lefthook writes over Shipyard's hooks at every `npm install`; doctor sees
  that. Update it first.
- **A project that manages its own hooks** is left alone: `core.hooksPath` names
  another folder, there is a `.githooks` or `.husky`, or simple-git-hooks has
  settings. Add these lines to them. Doctor looks for the first and the last, in
  the hooks and in the `.sh` and `.py` files that they name.

  ```sh
  python3 scripts/shipyard-gates.py commit || exit $?        # pre-commit
  python3 scripts/shipyard-gates.py message "$1" || exit $?  # commit-msg
  python3 scripts/shipyard-gates.py push "$@" || exit $?     # pre-push, before anything that reads stdin
  ```

- **CI** is `.github/workflows/shipyard-gates.yml`. The installer writes it only
  when no workflow runs the script, and never changes it afterwards. Add what
  your tests need. It is also what catches a commit made with `--no-verify`. It
  reads `.agents/config.toml` from the repository, so commit that file too, with
  `git add -f` if Git ignores it.
- **A push connects twice**, because the script asks the remote what it has. Git
  also keeps the connection open while the tests run, so keep `[gates] test_cmd`
  to a few minutes.

## The layers

### L0 — core
**Where:** the harness repo, shared by every project.
**What:** runners, the shared lib, the skills, the installer — generic, with
zero personal facts (enforced by `scripts/leak-check.sh` in CI). **Scheduler
jobs execute runners from the clone, so a merge to trunk is fleet-live at the next timer
fire.** This is the only layer an upgrade touches; every project inherits it.

### L1 — hub knobs
**Where:** baked into systemd units (Linux) or LaunchAgent plists (macOS).
**What:** where events, notifications, and dashboard state flow:

```
QUARTET_NOTIFY_CMD   # the single owner-alert path (a notify wrapper)
QUARTET_OPS_JSON     # dashboard ops-state file (optional)
QUARTET_EVENTS_DIR   # append-only JSONL event stream directory
```

`QUARTET_*` is a legacy compatibility prefix, not Shipyard branding. It is the
supported interface today; do not introduce new configuration under that name.
The operational reference and migration posture are in
[OPERATIONS.md](OPERATIONS.md#notifications-and-environment-variables).

Jobs **bake** env; they don't read it live. Changing a knob means re-running
the installer. User scheduler jobs start with a near-empty environment, so an
unbaked knob silently mutes notifications and disables the ops scan — the
installer propagates each set knob into every job it writes.

For a local macOS fleet, use `<harness>/scripts/notify-macos.sh` as
`QUARTET_NOTIFY_CMD`; it delivers through Notification Center without an
additional service.

### L2 — theme
**Where:** `--theme` flag → `[names]` block in `.agents/config.toml`.
**What:** display names for units, svc strings, and notification voice:
`plain` (role IDs verbatim: design/build/release/medic/scribe), `spacetime`
(five themed names), or `custom:d,b,r,m,s` (five names in role order). **Role
IDs underneath never change** — they drive the agent dir, the config section,
and the event `role:` field. A legacy install with no `[names]` block keeps its
exact unit names until re-baked with a theme (the safety property: merging a
rename must not rename the running fleet).

### L3 — project config
**Where:** `.agents/config.toml`.
**What:** the gates and budgets: `can_merge` (default **no**), `allow_no_ci`
(default **no**), trunk branch, token caps (1M/day per agent — all caps are
token-based, never dollars), `test_cmd` / `typecheck`, paths. Plus the gate
file `.agents/gates.md` (test/build/lint commands, which gate classes apply,
the Traps appendix) that polish-ticket and execute-ticket read.

| Project key | Purpose | Default and validation |
|---|---|---|
| `[build].forbidden_paths`, `[build].in_scope_paths` | Files a build may never change and, when the second list is not empty, the only files it may change. The nightly prompt shows both. At [level](#automation-levels) 4 and 5 every build's prompt does, and `agents/lib/path-fence.py` checks the finished branch before a pull request opens. A pattern without a slash means that name in any folder; one with a slash, `src/` too, starts at the top of the repository. `*` and `?` stay inside one name, `**` crosses folders, everything else is literal. A pattern that names a folder covers everything in it. A rename counts under both names, and a deletion counts | `[]`: no limit. At level 4 and 5 no build may change `.agents/config.toml`, `scripts/shipyard-gates.py` or `.github/workflows/shipyard-gates.yml`, because they judge its work; add your own CI files if they do that too. `in_scope_paths` need not list the ticket being built, and a pattern the check cannot read stops the build before the model starts |
| `[build].worktree_setup` | One shell command that puts files into the new worktree of a level 4 or 5 build that git does not, such as `ln -s "$SHIPYARD_PROJECT_DIR/node_modules" node_modules`. It runs in the worktree before the model starts; `SHIPYARD_PROJECT_DIR` is the shared checkout. Through a link the build can change the original, so copy what must stay as it is. Its time comes on top of `wall_clock_sec`: when the two together can pass 3900 seconds, raise `[build] unit_timeout_sec`. If the command fails, or leaves something git would commit, the build does not start and the owner is told | unset: nothing runs. Without a level it is ignored; with one, a value that is not text exits 2 |
| `[build].reconcile_trunk` | Opt live build preflight into fetching remote trunk, fast-forwarding remote-only commits, or merging clean divergence before an ordinary push. A conflict aborts the merge, preserves the original clean checkout, skips the build with exit 0 and `job.end status=abort reason=push_diverged`, and sends at most one actionable owner notice per UTC day/project. If integration changes project configuration, the run skips before model work so the next invocation reloads its gates. Actual Git state/fetch/push errors remain nonzero; abort/failure events carry bounded `detail` (at most 300 characters). Never rebases or force-pushes; dry-run does no reconciliation | Boolean; unset/`false` keeps the legacy preflight unchanged |
| `[build].trunk_push_cmd` | Command the live build preflight runs, from the project root, instead of `git push origin <trunk>` when local trunk is ahead. For projects whose trunk only takes CI-tested commits: point it at a script that opens a pull request from `HEAD`, and have it return without waiting for CI. It is limited to 300 seconds; a nonzero exit ends the run with `job.end status=abort reason=push_failed` | unset: the direct push, as before. A non-string or empty value exits 2 |
| `[design].usage_path` | Directory whose `*.jsonl` beacons count as real product usage for mentat and fleet inspection | `data/usage`; when set, it must be a readable project-relative directory. Absolute paths, `..`, non-strings, and project-escaping symlinks are invalid. Missing, empty, unreadable, and malformed sources remain explicit coverage states rather than measured zero. |
| `[design].fyi_closures_log` | Project-relative JSONL file that closes owner requests handled outside the proposal path (a direct fix, a hand-written ticket). Each row is `{id, ts, reason, ref}`; a request in `data/fyi-requests.jsonl` whose `id` equals a row's `id` exactly is no longer shown to the design crew | unset: no closures, even when such a file exists. A missing or unreadable file, malformed lines, an absolute path, or a `..` segment all mean no closures, never a failed run. `design --check-config` prints the value. |
| `[design].failure_detail` | When `true`, a `claude_failed` design run adds `exit_code` and `cause` (`empty_output`, `stall_exhausted`, `timeout`, `exit_nonzero`) to `job.end` and appends the stderr to `tmp/<svc>-last-failure.log`, which later runs do not truncate | `false`: `job.end` and files are byte-identical to before |
| `[explain].required`, `.about`, `.writer_attempts` | When `required = true`, every design proposal and medic repair proposal carries a plain-language `explain` object for the owner, accepted or refused by `agents/lib/explain.py`. `about` is one sentence on what the project is; `writer_attempts` bounds the rewrite calls. See [Operations](OPERATIONS.md#plain-language-explanations) | `false`: prompts, result files and events are as before. `about` falls back to `[design].north_star`; `writer_attempts` defaults to `2` |
| `[install].level`, `[install].agents` | How much Shipyard does for the project, and an optional shorter list of roles, which needs a level. See [Automation levels](#automation-levels) | unset: the behavior from before levels |
| `[gates].profile`, `.hooks`, `.landing`, `.allow`, `.test_cmd`, `.typecheck` | The [level 1 checks](#level-1-commit-push-and-ci-checks). `profile = "public"` also refuses home paths, email addresses, phone numbers and private host names. `hooks = "managed"` installs the Git hooks and `"project"` leaves them to you. `allow` lists exceptions as `"rule:file"`, where `*` matches anything. The two commands are what a push and CI run | `profile = "secrets"`; `hooks` is `managed` unless the project has a hooks folder of its own; no exceptions; the commands under `[release]`. A wrong `profile`, `hooks` or `allow` is refused before any write (exit 2) |
| `[install].paused` | Switch a project's **scheduled** crew off on purpose while keeping its skills installed. `install.sh` refuses to write or enable any job (exit 2, even `--dry-run`); Doctor reports only jobs or a shoulder watcher that are *still* enabled, never the intentionally absent ones. Disable the live timers yourself when you set it (`systemctl --user disable --now <project>-*.timer <project>-<release>-watch.service`); remove the key to reinstall | `false` |
| `[doctor].ignore` | Findings you have decided to accept, each by its exact text up to the dash: `ignore = ["fence: src/old/**", "orphan tests: tools"]`. It covers what `agents/lib/gate-audit.py` finds: the [doctor](#doctor--audit-what-an-install-owns) classes `fence`, `check`, `path`, `gates`, `unit env`, `orphan tests`, and `config` for a key nothing reads. An entry that matches no finding is itself a finding (class `ignore`), so the list cannot go stale | `[]`. A list of strings; anything else is a finding (class `audit`) |
| `[<role>].unit_timeout_sec` | systemd's outer limit on one run of that role's unit (`TimeoutStartSec`), for a project whose nightly battery outgrows 65 minutes. Keep it above the role's own limits (for release: the model run's `wall_clock_sec` plus `[release.blocking_gate] timeout_sec`), so a slow suite is reported as a gate timeout instead of a killed run. Re-run `install.sh` after changing it | `3900`, and units are byte-identical when it is unset; whole seconds from 600 to 21600, anything else is refused before any write (exit 2). systemd only |
| `[release].llm_eval_result`, `.llm_eval_max_age_days` | The result file a project's LLM eval writes, relative to the project (see the `llm-eval` skill). Every daily release run checks it and puts the outcome first in its report. A missing, malformed, unfinished or failed result, a skip past its date, or a pass older than `llm_eval_max_age_days` fails the run. A skip still in date is shown as a skip and lets the run pass. Hook runs do not read it | unset: nothing is read. The age limit is a whole number of days, `7` when unset |
| `[scribe].publish` | Where a nightly scribe commit goes: `local` (stays on the trunk checkout), `push` (straight to trunk), or `pr` (moved to a `scribe/<utc-stamp>` branch, pushed, opened as a PR with Acceptance/Verification evidence; the trunk checkout is reset back with `git reset --keep` so unrelated local edits survive; older open `scribe/*` PRs are closed as superseded). Whatever watches your pull requests then merges it when CI is green; with a level below 5, only when it changes nothing but documentation. Checked before the run starts: with `push` or `pr`, a checkout that is not on trunk skips the run (`job.end status=skipped reason=not_on_trunk`, nothing written); with `pr`, a local trunk ahead of origin keeps the refresh as a local trunk commit (`commit_outcome=committed_local_trunk_ahead`) so it ships with the trunk it documents. With `auto_commit`, content paths that already hold uncommitted edits skip the run (`reason=content_paths_dirty`), and a run whose output does not land (lifecycle gate or commit failed) has that output saved as `<result_dir>/<unit>-uncommitted.patch` and the content paths restored, so a run never leaves the tree dirtier than it found it | unset → `pr` from level 4 up. Without a level: `push` if the legacy `auto_push = true`, else `local` |
| `[memory].mode`, `[memory].ledger` | Opt a project into diff-associated historical-rule retrieval while keeping its ledger project-owned | absent/off; initialize advisory with `shipyard memory init`, validate before use, and promote to `required` only after replay |

Rules-memory source data stays in the project at
`.agents/rules-ledger.jsonl`. Shipyard owns its schema, local retrieval index,
review/receipt protocol, and diagnostics. The derived index lives under the
platform user cache, never in the checkout; it may be moved aside and rebuilt
by a bounded `shipyard memory query`. Runtime receipts under `tmp/` are
observability artifacts, not ledger authority. See `docs/ADAPTING.md` for the
authoring, migration, and rollout contract.

### L4 — roles + conventions
**Where:** `.agents/<role>.md`.
**What:** project-specific prompt extensions per crew role, and — on
`release.md` — the **`## Conventions`** block: the operator's stated taste (LOC
economy, dependency policy, naming, comment density) that the release critic
grades against. Asked for at install time; never inferred.

### L5 — skills
**Where:** `<project>/.agents/skills/` for Codex and
`<project>/.claude/skills/` for Claude/Hermes (both symlink into
`<harness>/skills/`), plus the root `AGENTS.md` bridge.
**What:** `write-ticket`, `bugfix`, `feature`, `polish-ticket`, `execute-ticket`,
`coverage-audit`, `shipyard`, `ui-design`, `eda`, `bug-audit`, `llm-eval` —
**the same files agents load headless and humans invoke in-session.** The
installer creates the `AGENTS.md` bridge when absent and never rewrites an
existing one's content, apart from the managed sections (see
[Repair](#repair-relink)); a core upgrade therefore reaches both discovery roots
without an agent-only fork. Shipyard guarantees repository-local discovery, not
registration or labeling in a host-managed/global skill-picker UI.

`eda` keeps exploratory analysis evidence-first and reproducible: typed column
profiles, distributions and relationships, feature recommendations,
interpretable baselines, statistical tests, explicit unavailable states, and
rendered verification all remain tied to named backing data rather than
free-form conclusions.

The first three are the **front doors** into the design loop. `bugfix`
(reproduce-and-root-cause first) and `feature` (clarify and set a Definition of
Done first) do the intent-specific intake, then hand `write-ticket` a scope;
`write-ticket` is the requirements-gathering precursor that emits the ticket
`polish-ticket` hardens. The chain is one road — a **human** ask enters through
`bugfix`/`feature`, a **machine** ask enters as a stamped mentat proposal, and both
converge on `write-ticket → polish-ticket → execute-ticket`. Because the design
crew loads the identical symlinked `write-ticket` file a human does, a stamped
proposal drafts into a ticket the same way, no agent-only fork.

`bug-audit` looks for bugs nobody has reported yet. It runs the probes a project
lists in `.agents/bug-audit/probes.md`, files the hits that reproduce as tickets,
and names every probe that did not run. It changes no code. Start it in a session
or from a job of your own; no crew job runs it.

`llm-eval` tests a feature where a model writes the answer, such as a chat. It
says how to write the cases, grade them in code, repeat them, compare them with a
baseline and cap the cost. The project keeps its own in `.agents/llm-eval/`. The
eval ends in a result file, and
`python3 <harness>/kit/evals/eval-result.py check FILE` exits 0 only for a
finished and recent pass with every run of every case the file lists.

A project may keep its own skill under one of these names. When either skills
folder holds a real folder with that name, install, `--relink` and skill updates
link nothing under it, remove the link they made in the other folder, and print
how to switch to the shared one. Doctor mentions it as a note, or as a finding
while the folder is not committed.

## The flow

```
recon  →  interview  →  write L2–L5  →  bake units  →  verify
```

1. **Recon first.** `coverage-audit` reads the project's session history
   (bugs the operator reported that tests missed) before anything is
   configured — those failure classes tune the release rubric and build.
   Plus a shell sweep: stack (Python vs Node), git remote + `gh auth`,
   tracked-secrets sweep, medic service surface, chat-DB shape, checked-in
   subagents.
2. **Interview.** Theme, gates, service surface, conventions, the merge/data
   forks, and “What is real usage here, and which project-relative directory
   contains its JSONL beacons?” — bring a concrete proposal, confirm only what
   can't be inferred.
3. **Write L2–L5.** Author `.agents/config.toml` + per-role blocks; drop
   `gates.md` (installer, from the template — never clobbering an existing
   one) and fill it in; the theme block; the conventions block.
4. **Bake jobs.** `install.sh --project <dir> --theme <t>` writes systemd units
   on Linux or LaunchAgent plists on macOS with L1 env baked in, symlinks the
   L5 skills, enables the timers, and removes legacy cron launchers. If the
   project has a `.gitignore`, it appends `.worktrees/`,
   `.agents/shoulder.env`, and `data/work-items.jsonl` (skipping rules already
   present) so crew runtime state never dirties the build pre-flight. It also
   writes the worktree hygiene
   section into `CLAUDE.md` and `AGENTS.md`, and with a level the engineering
   principles into one of them (see [Repair](#repair-relink)).
5. **Verify.** `medic --mode scan --dry-run` loads clean, the release gates
   are green now, the scheduler reports each job loaded, and every shared skill
   symlink resolves.

## Private local operations dashboard

The public deck in `docs/` explains Shipyard. The operations dashboard shows
private runtime events from this machine. They are separate surfaces: the
dashboard never publishes event content into the deck and never binds beyond
loopback.

Install the single native user service after the crew jobs exist:

```bash
# Preview performs no writes or scheduler calls.
scripts/install-dashboard.sh --install --dry-run

# Default: 127.0.0.1:8765. Override the port when that socket is occupied.
SHIPYARD_DASHBOARD_PORT=8766 scripts/install-dashboard.sh --install
scripts/install-dashboard.sh --doctor

# Optional: the Work view, owner actions and the work-queue timer.
# --work-root is the directory holding your project checkouts.
scripts/install-dashboard.sh --install --work-root ~/code            # Work view, look only
scripts/install-dashboard.sh --install --work-root ~/code --actions  # approve, deny, build now, drop, reopen
scripts/install-dashboard.sh --install --work-root ~/code --work-queue --dry-run
scripts/install-dashboard.sh --install --no-actions                  # turn actions back off

# Non-interactive by default; --open is the only browser-launching path.
skills/shipyard/shipyard.sh dashboard
skills/shipyard/shipyard.sh dashboard --open
```

### Operator adapter contract

The versioned adapter surface is:

```text
GET /api/operator?window=24h
GET /api/operator?window=7d
GET /api/operator?window=30d
```

Schema v1 returns `kind: "shipyard.operator"` plus `metadata`, `brief`, `narrative`,
`promises`, `outcomes`, `graphs`, `topology`, `changes`, `attention`, `coverage`, and
`evidence`. The committed, deterministic example is
[`dashboard/tests/fixtures/operator-v1.json`](../dashboard/tests/fixtures/operator-v1.json).
It is a contract fixture, not evidence that a dashboard is installed or
running on the current machine. A downstream Ice server adapter can parse that
JSON directly; it does not import Shipyard Python and does not read event
JSONL.

Shipyard core owns semantic states, promise and KPI rules, thresholds,
priority, narrative wording, topology, limitations, and array order. Adapters
preserve those values and order exactly. `metadata.inspection_state` is
`fresh`, `stale`, or `unavailable`: stale serves the last good snapshot, and
unavailable remains unknown rather than becoming an empty healthy fleet.
Likewise, `unknown`, `partial`, `unverified`, and `not_applicable` are never
collapsed into zero or success. The maximums are 200 attention items, 500
evidence objects, and eight narrative beats; coverage reports truncation.

The additive `brief` supplies one takeaway and action, no more than four
qualified signals, and no more than eight core-grouped attention rows. Counts
always retain their unit, state, and observed/total coverage. Summary modes use
counted controls such as `Review 18 records`; only Evidence/detail renders the
opaque IDs carried by `evidence_ids`. Clients must not regroup attention,
rewrite the takeaway, or infer success from missing data.

`graphs` is the bounded, additive visualization surface. It separates fleet
architecture, each named project's runtime, unattributed evidence, and each
project's delivery lineage. Its nodes are grouped into producer-supplied Kahn
`ranks`; its exact edges are repeated in the browser's semantic connection
table. Named graphs can use only installed inspection project IDs and their
controlled installed labels. Unknown, ambiguous, or invalid event project
claims remain unattributed; event data cannot invent a project graph. A
projectless event can join an installed project only through an unambiguous
explicit run ID. Delivery edges require explicit event identifiers. The build
outcome emitter accepts an optional, bounded opaque `upstream_work_id` and
emits no result prose or file data with it. Missing correlated
ask, ticket, pull-request, deploy, or usage evidence is shown as a controlled
gap, never filled from timestamp adjacency, titles, paths, or prose. The legacy
`topology` member remains available for schema-v1 readers.

An open branch or pull request is not automatically live in the installed
dashboard. Check `metadata.source_revision`, `source_state`, and
`source_digest` against the intended checkout. Producer changes take effect
only when that checkout is installed and the dashboard service is restarted;
the running server reports later on-disk drift as modified rather than silently
claiming the new revision.

Compatibility within schema v1 is additive. Readers ignore unknown object
members, retain supplied array order, and display an unrecognized enum as
unknown/unavailable. Removing or retyping a member, changing its meaning, or
reassigning a stable promise ID requires a new schema version. No adapter
payload may contain filesystem paths, prompts, messages, diffs, filenames,
result bodies, or critique prose.

The dashboard is loopback-only and emits no CORS allowance. It is read-only
unless installed with `--actions`: without that flag every write is refused
with 405. With it, the Work tab can approve or deny a proposal and ask for a
build, drop or reopen of a work item. Each write must come from the dashboard's
own page (matching `Origin`), carry the token that page was issued by
`GET /api/session`, and be JSON; it goes through the same checks as
`work-items.py act` and `decide` (see `docs/work-items.md`). The work root and
the actions choice are kept on later installer runs. `--work-queue` installs
the five-minute `shipyard-work-queue.timer` (systemd only), baking in
`QUARTET_NOTIFY_CMD`, `QUARTET_OPS_JSON` and `QUARTET_SESSIONS_CMD` when set;
it refuses to overwrite a unit of that name it did not write. Its
browser uses same-origin requests. Another local product must fetch the
loopback endpoint from its server side and project the returned contract; it
must not embed the dashboard, expose the endpoint remotely, or parse raw
history as a competing source of operator meaning. To keep the service bounded,
the in-memory index skips canonical daily files older than the largest
supported 30-day window; the files remain untouched on disk.

The installer writes exactly one service:

| Platform | Definition | Event fallback | Logs |
|---|---|---|---|
| macOS | `~/Library/LaunchAgents/com.shipyard.dashboard.plist` | `~/Library/Application Support/Shipyard/events/` | `~/Library/Logs/Shipyard/dashboard.log` and `dashboard.err.log` |
| Linux | `${XDG_CONFIG_HOME:-~/.config}/systemd/user/shipyard-dashboard.service` | `${XDG_STATE_HOME:-~/.local/state}/shipyard/events/` | `${XDG_STATE_HOME:-~/.local/state}/shipyard/logs/dashboard.log` and `dashboard.err.log` |

Event-path precedence is deliberate: explicit `--events-dir`, then
`QUARTET_EVENTS_DIR`, then one unambiguous path already baked into crew
manifests, then the existing dashboard manifest, then the clean-install
fallback above. This preserves current history. The installer never copies,
moves, rewrites, or deletes JSONL files. If crew jobs need a different path,
re-run the project installer with the new `QUARTET_EVENTS_DIR` so those jobs
are rebaked, then run the dashboard installer with the same explicit path.
Moving old history remains a separate manual owner decision.

`--doctor` is read-only and detects an absent/stopped service, a wrong host,
port, or event directory, and source/asset version drift. Reinstall is
byte-stable. Uninstall removes only the dashboard service and deliberately
leaves events and logs:

```bash
scripts/install-dashboard.sh --uninstall --dry-run
scripts/install-dashboard.sh --uninstall
```

The server accepts only loopback/localhost `Host`, emits no CORS allowance,
and exposes read-only health, summary, event, and live-stream endpoints. It is
not an authenticated LAN, tailnet, or public service. Notification Center
remains the actionable/urgent attention path. A future Slack or BopBop adapter
may sit downstream of classified notifications; it must not replace the local
append-only event history.

## Opt-in Git identity

A project may track only its non-sensitive identity policy at
`.shipyard-git-identity.toml`:

```toml
[git_identity]
enforce = true
name = "your-github-user"
```

Keep the email outside tracked files. After setting the intended effective
`user.name` and `user.email`, configure and verify the repository-local keys:

```bash
install.sh --configure-git-identity --project <project_dir>
```

This enables `.githooks`, stores the canonical email in local Git config, and
prints only a redacted marker. CI obtains the same value only from the
`SHIPYARD_IDENTITY_EMAIL` repository secret.

## Doctor — audit what an install owns

`install.sh` can report drift in a crew install without changing anything:

```bash
install.sh --doctor --project <project_dir>
```

It rebuilds the expected manifest from the project's own config (the same
inputs install uses) and checks it against reality, one `DOCTOR <class>:
<detail>` line per finding (exit 0 clean, 1 on any drift). `<class>` is a
word prefix, not a letter — the prefixes actually emitted are:

| class | catches |
|-------|---------|
| `paused` | (`[install] paused = true` only) a crew job or shoulder watcher still enabled on a project whose crew is switched off; replaces every other role/unit check for that project |
| `level` | a scheduled job of a role the level does not run, or a key that contradicts the level |
| `prompt` | an expected `.agents/<role>.md` project prompt is missing |
| `unit` | an expected role's scheduler job missing, disabled, or pointing outside `$QUARTET_DIR` |
| `stale` | a stale duplicate — more than one job running the same role runner |
| `dropin` | Linux only: a foreign `<crew-unit>.service.d/` or `<project>-deploy.service.d/` drop-in — flagged, never removed |
| `deploy` | the deploy timer or service is missing, disabled or not what `[deploy]` asks for, is still there without a reason, or the settings cannot work |
| `config` | retired config keys/sections (USD-era budget decimals, retired vocabulary); a key in a Shipyard section that no Shipyard code, project prompt or project script names, so nothing enforces it |
| `identity` | (opt-in only) tracked name, repository-local name/email policy, or `core.hooksPath=.githooks` missing or mismatched |
| `skill` | a shared-skill symlink missing or not resolving into `$QUARTET_DIR/skills` |
| `skill bridge` | the root `AGENTS.md` bridge is missing |
| `hook` | a `.claude/settings.json` hook command naming a script that does not exist (dead wiring) |
| `launcher` / `cron` | legacy per-project launcher scripts / crontab lines |
| `ledger` | (hub only) a dispatch decision in `data/news/decisions.jsonl` not mirrored into the target project's `data/decisions.jsonl` |
| `shoulder` | (opt-in only — flagged only once a project has enabled shoulder mode) the capture hook not wired into the authoring harness's native config, the delivery env or watcher unit/plist missing or stale, or a Linux watcher whose configured reviewer cannot be found on its process PATH; refresh generated wiring with `install.sh --wire-shoulder` |
| `memory` | (opt-in only) invalid ledger/config, unavailable embedding backend, absent/stale/corrupt derived index for active rules, or a degraded/stale/invalid latest exact-diff receipt; fix with the emitted validate/query/review action |
| `lifecycle` | a ticket sitting in a folder its own `Status:` line contradicts — delegated to `scripts/ticket-lifecycle.sh --check` (a flat project with no lifecycle layout is not a finding) |
| `gate kit` | (level 1 and up) `scripts/shipyard-gates.py` is missing or differs from Shipyard's; Git does not use the installed hooks, or the project's own do not run the scan; no workflow runs the script; Git ignores `.agents/config.toml`, so CI has no settings |
| `hygiene` | `CLAUDE.md` or `AGENTS.md` lacks the current worktree hygiene section (`agents/lib/hygiene-section.md`); a git worktree whose directory is gone, or whose branch is already in trunk and which has sat clean and untouched for a day; any leftover stash. Work in progress in the main tree is not a finding |
| `principles` | (only with a level) the project's copy of the engineering principles is missing or differs from `agents/lib/principles-section.md`, there is no `CLAUDE.md`, or one of the files cannot be read |
| `fence` | a `[build] forbidden_paths` or `in_scope_paths` pattern that names a place where git tracks no file, usually because the code moved. Patterns for files that may turn up anywhere (`*.db`) and paths git ignores are not judged |
| `check` | `[[medic.checks]]`, `[[medic.probes]]` or `[[medic.freshness]]` entries in a project where no medic job is scheduled |
| `path` | a script of the project that a configured command runs, but that does not exist |
| `gates` | `.agents/gates.md` still holds unanswered lines of the template a day after it was written |
| `unit env` | an enabled crew job without `QUARTET_NOTIFY_CMD` or `QUARTET_EVENTS_DIR`, while another project's jobs from the same checkout have them |
| `orphan tests` | a folder with test files (bats, Python, JavaScript or TypeScript) that no CI workflow, package script, gate file or configured command runs |
| `ignore` | a `[doctor] ignore` entry that matches no finding |
| `audit` | the checks for gates could not run; the line says why |

The classes from `fence` to `audit` find gates that exist on paper but check
nothing. They come from `agents/lib/gate-audit.py`, which stays silent when it
cannot be sure, so a clean result does not prove that every test runs. They count
once the project sets a [level](#automation-levels). Until then doctor prints
them on stderr as notes, and its findings and exit code are what they were.
Accept a finding with `[doctor] ignore`. The script also runs alone, with
`--project <project_dir>`; it then skips `check` and `unit env`, which need
doctor's list of jobs.

It is strictly read-only (no writes, cache rebuilds, receipt touches, model or
network calls, or scheduler mutation) and finishes in
well under a second, so it runs as a `[[medic.checks]]` entry every scan —
the next self-written drop-in or dead hook pages within one tick instead of
surfacing weeks later.

### Choosing checks for doctor

Start with a concrete incident and identify the promise the installer made.
Add a doctor check when the configured component needs that property to do
its job, a cheap read-only observation can verify it in the component's own
context, and the finding points the operator to a specific repair. Exercise
both the broken installation and the repaired one in a regression test.
When a property can only be observed during use, require a bounded record
that identifies the installed component and says when the observation was
made. Treat missing or stale evidence as unverified.

For example, an active shoulder watcher can repeatedly fail before its first
model call. On Linux, doctor reads its systemd MainPID and checks executable
lookup using the running process's launch environment. It reports when procfs
evidence is unavailable. This verifies executable discovery. Authentication,
provider availability and critique delivery require a completed review.
Use medic and the event stream for those outcomes and for historical failure
streaks. Old events remain valuable after repair without keeping a repaired
installation in an alarm state.

A second read-only helper, `agents/lib/job-fail-streak.sh --svc <svc>
[--threshold N=2] [--events-dir D]`, is meant for the same `[[medic.checks]]`
slot: it exits 1 (one-line reason on stdout) when the service's trailing run of
`job.end status=fail` events reaches the threshold. `status=skipped` is ignored;
any other status breaks the streak. Exit 2 = bad arguments.

## Repair (relink)

Doctor is read-only, so a missing skill symlink (class `skill`) otherwise waits for
a manual reinstall. Recreating a symlink is a deterministic, reversible
filesystem op — not a code change — so `--relink` repairs exactly that drift
class, plus the `hygiene` rules section and, with a level, the `principles`, and
nothing else:

```bash
install.sh --relink --project <project_dir> [--dry-run]
```

It recreates only the installer-owned skill symlinks that resolve wrong
(missing, broken, or pointing outside `$QUARTET_DIR/skills`), leaves correct
ones untouched, and **never** replaces [a project's own skill](#l5--skills).
In `CLAUDE.md` and `AGENTS.md` it writes or replaces only the block under the
`## Worktree hygiene` heading (a full install does the same); the rest of both
files is the project's. It touches nothing else — no scheduler, config, or gate
file — and exits 0 even when nothing needed fixing. `--dry-run` prints the plan
without writing.

With an [automation level](#automation-levels), install and `--relink` also keep
the twelve engineering principles in the project, under
`## Engineering principles`. The text comes from
`agents/lib/principles-section.md`.

- **One copy.** It goes into `CLAUDE.md`, or into `AGENTS.md` when `CLAUDE.md`
  only points there: it imports the file with `@AGENTS.md`, or says nothing
  except to read it. It stays there as long as `CLAUDE.md` names that file. A
  project without a `CLAUDE.md` gets one that imports `AGENTS.md`. A `CLAUDE.md`
  that leads to `AGENTS.md` needs no copy of the worktree hygiene section either.
  Codex reads only `AGENTS.md`: when `CLAUDE.md` has rules of its own, Codex sees
  the principles only if `AGENTS.md` sends it to `CLAUDE.md`.
- **The section belongs to Shipyard.** With a level, a managed section runs to
  the next `#` or `##` heading, and an update replaces everything in it. Put
  project rules under a heading of their own. If the project already has a
  section titled `Engineering principles`, rename it before you set a level.
- **A file that cannot be read or written stops the run** with exit 1 and the
  reason.

## Uninstall

Remove exactly the installer-owned surface (scheduler jobs, shared-skill
symlinks and the level 1 checks); the config you wrote and your data are left in
place:

```bash
install.sh --uninstall --project <project_dir> [--dry-run]
```

It disables + removes this project's systemd units or LaunchAgent plists, the
deploy timer (the site and its kept releases stay) and the release critic with its
hook in the project's Claude settings,
removes the shared skill symlinks that resolve into `$QUARTET_DIR/skills`
(a real dir or a symlink pointing elsewhere is left untouched), gives Git back
the hooks folder it had, and removes the gate script and its workflow. A workflow
you changed stays, and so does the script while another file names it. It prints
the deliberate leave-behind: `.agents/` (config, prompts, gates.md), `data/`,
`tmp/`, and the sections it wrote in `CLAUDE.md` and `AGENTS.md`. `--dry-run`
prints the identical plan without writing.

Reinstall is `install.sh --project <dir>` again — **uninstall + install
converges to a fresh install's job set.** Add `--wire-shoulder` when the project
had a release critic; the uninstaller prints the command. The crew leaves no code
behind, only the config the operator wrote and the rules sections named above.
