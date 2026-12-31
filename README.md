# shipyard

Shipyard installs a small autonomous engineering crew on a repository. The
crew turns evidence and human decisions into scoped changes, checks those
changes cold, and watches the installed system between runs.

It supports Linux user `systemd` and macOS `launchd`, with Claude Code by
default and optional Codex or Hermes harnesses.

## What the crew does

| Role | Cadence | Responsibility |
|---|---:|---|
| Design | nightly | turns usage, feedback, and incidents into at most three evidence-backed proposals for human approval |
| Build | nightly | turns approved work and small feedback items into reviewable changes |
| Release | daily + on edit | runs the configured verification battery and offers a cold-context shoulder critique |
| Medic | every 10 min | detects incidents, performs bounded mitigation, and routes regressions back to design |
| Scribe | daily | refreshes configured content and keeps ticket lifecycle folders consistent |

In hook and daily modes, a configured runner-owned blocking gate records its exit
code. A stage timeout records `timed_out`, its effective budget, and the gate
name in the terminal event. An expired stage budget fails the release even
when the hook still has time for other work.

The normal path is:

```text
evidence or human ask → ticket → hardened plan → verified change → review
```

Humans can start that path with `/feature` or `/bugfix`, or with `/bug-audit`,
which looks for bugs nobody has reported yet. Design proposals wait for an
explicit human stamp. See the full [architecture](docs/ARCHITECTURE.md)
for role boundaries, the approval loop, and optional overseer and specialist
components.

## Choose a level

You can use Shipyard's development practices without running any agents. One
setting, `[install] level`, decides how much a project gets, and each level
includes the ones before it.

| Level | Adds |
|---|---|
| 0 guide | the development skills, the gate file and the working rules |
| 1 gates | commit, push and CI checks: a secret scan, your typecheck and tests, and a test for every bug fix. Commits reach the trunk only through a green pull request |
| 2 deploy | verified deploys with rollback, for a static site with a `[deploy]` table |
| 3 watch | agents that watch and propose: Design, Release and Medic. Git refuses their commits |
| 4 build | agents that open pull requests: Build and Scribe |
| 5 merge | crew pull requests may merge when their checks pass |

```bash
/bin/bash ./install.sh --project /path/to/project --level 0
```

Levels 0 to 2 need only git, jq and Python 3.11+, and `gh` 2.40+ to land on GitHub.
They work on a repository with no Shipyard configuration.
[Deploys](docs/OPERATIONS.md#deploys) also need systemd and npm.
[Automation levels](docs/INSTALL.md#automation-levels) has the rules.

## Start the crew safely

These agents can run unattended and may have commit or PR permissions. Begin
with a low-stakes repository, keep `project_owner` set, and inspect every
installer write before accepting it.

```bash
# Prerequisites: Claude Code, jq, Python 3.11+, authenticated gh, and git.
# macOS also needs: brew install coreutils jq

/bin/bash ./install.sh --project /path/to/project --dry-run
/bin/bash ./install.sh --project /path/to/project --theme spacetime
install.sh --doctor --project /path/to/project
```

The minimal project configuration is:

```toml
project_name  = "myproject"
project_owner = "your-github-user"

[release]
test_cmd  = "npx vitest run"
typecheck = "npx tsc --noEmit"

[build]
allow_no_ci = false
reconcile_trunk = false

[medic]
can_merge = false
```

The installer is idempotent. Besides scheduler jobs and skill symlinks, it can
add theme and ticket-lifecycle keys to your config, create missing scaffolding
(`gates.md`, ticket folders, `AGENTS.md`), append `.gitignore` rules, and manage
the worktree hygiene section in `CLAUDE.md` and `AGENTS.md`. With a level it also
keeps the engineering principles in one of those two files. From level 1 up it
adds the gate script, a CI workflow, and Git hooks that run yours first. Existing
prompts, data, and gates stay project-owned.
For the full six-layer model, configuration reference, repair, and uninstall
behavior, read [the installation guide](docs/INSTALL.md).

Projects that deliberately keep local trunk commits can opt into
`[build].reconcile_trunk = true`. Before a live build, Shipyard fetches the
remote trunk, fast-forwards or merges clean divergence, then pushes normally.
Conflicts abort the merge and skip the build with an owner alert; history is
never rebased or force-pushed. If reconciliation changes project configuration,
the run stops so the next invocation loads the new gates. Unset or `false`
preserves the existing preflight.

If the remote trunk refuses direct pushes, set `[build].trunk_push_cmd` to the
command that sends local commits through your checks instead.

## Operate it

- Run `shipyard status` from an installed project to inspect jobs and drift.
- Run `shipyard dashboard` for the private, loopback-only operations view.
  Install with `scripts/install-dashboard.sh --on-demand` to skip background
  inspections when the operator view is unused (`SHIPYARD_DASHBOARD_ON_DEMAND=1`).
  Use `--keep-warm` to restore scheduled inspection.
- Medic can close a failed systemd oneshot incident after the same unit completes a later successful run.
- Use `install.sh --doctor --project <dir>` for a read-only install audit. On
  Linux it checks that the running shoulder watcher can find its configured
  reviewer, even before the next edit triggers a review.
- On shared hosts, [preview release CPU pressure and limit selected Linux
  runners](docs/OPERATIONS.md#release-cpu-budget) with a local policy.
- Keep the shoulder critic opt-in: `install.sh --wire-shoulder`.
- Set `[explain] required = true` so every request to the owner carries a
  [plain-language explanation](docs/OPERATIONS.md#plain-language-explanations)
  that a script has checked for jargon.

The [operations guide](docs/OPERATIONS.md) covers safety controls, probes,
notifications, environment compatibility names, and release security. The
[dashboard guide](dashboard/README.md) owns the renderer and schema contract.

## Documentation

| Need | Read |
|---|---|
| Install, configure, repair, or remove a crew | [Installation guide](docs/INSTALL.md) |
| Understand roles, approval, extensions, and telemetry | [Architecture](docs/ARCHITECTURE.md) |
| Configure safety, alerts, liveness checks, or security | [Operations](docs/OPERATIONS.md) |
| Enable the edit-time cold critique | [Shoulder mode](docs/shoulder-mode.md) |
| Track proposals to shipped fixes and build approved tickets | [Work items](docs/work-items.md) |
| Adapt the crew or use rules memory | [Adapting the crew](docs/ADAPTING.md) |
| Integrate the private operator dashboard | [Dashboard guide](dashboard/README.md) |
| See the fixed five-day fleet-trial result | [Trial findings](docs/tickets/pending/close-five-day-trial-findings.md) |
| Maintain Shipyard itself, its deck, or its pack | [Contributor notes](docs/CONTRIBUTING.md) |

## Repository map

```text
agents/     role prompts, runners, and shared shell library
skills/     project-installable workflow skills
kit/        what a project runs on itself: gates, layout audit, eval results, deploys
dashboard/  private operator dashboard (read-only unless actions are enabled)
docs/       operator, architecture, and contributor documentation
scripts/    installation, validation, and maintenance tools
tests/      automated coverage
```

Shipyard can also be installed as a [BopBop](https://github.com/wabbazzar/bopbop)
context pack:

```bash
bopbop pack install https://github.com/wabbazzar/shipyard
```

Per-project crew installation remains explicit.

## License

MIT
