#!/usr/bin/env bats
#
# gate-land.bats: landing through a pull request, with `land` and the push rule of
# kit/gates/shipyard-gates.py. GitHub is a local bare repository and a stand-in gh.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  quartet_setup
  GATES="$QUARTET_ROOT/kit/gates/shipyard-gates.py"
  R="$BATS_TEST_TMPDIR/app"
  O="$BATS_TEST_TMPDIR/origin.git"
  HUB="$BATS_TEST_TMPDIR/hub"   # what the stand-in gh knows and was asked
  mkdir -p "$HUB"
  git init -q --bare -b main "$O"
  git init -q -b main "$R"
  cd "$R"
  # The project's own address says GitHub; the traffic goes to the folder.
  git config --global "url.$O.insteadOf" "https://github.com/owner/app.git"
  git remote add origin "https://github.com/owner/app.git"
  printf '#!/bin/sh\nexec python3 "%s" push "$@"\n' "$GATES" >.git/hooks/pre-push
  chmod +x .git/hooks/pre-push
  config 1
  commit "first"
  git push -q origin main 2>/dev/null
  checks SUCCESS
  runs completed success
  cat >"$SHIM_BIN/gh" <<'STUB'
#!/usr/bin/env python3
import json, os, subprocess, sys
from pathlib import Path
hub, origin, trunk, args = Path(os.environ["HUB"]), os.environ["O"], os.environ["T"], sys.argv[1:]
with (hub / "asked").open("a") as log: log.write(" ".join(args).split("\n")[0] + "\n")
def git(*a): return subprocess.run(["git", "-C", origin, *a], capture_output=True, text=True)
def tip(name): return git("rev-parse", "-q", "--verify", f"refs/heads/{name}").stdout.strip()
def turn(name):  # answers in order; the last one repeats
    files = sorted(hub.glob(name + ".*"))
    if len(files) > 1: files[0].rename(hub / ("done-" + files[0].name))
    return json.loads(files[0].read_text()) if files else []
def option(name, otherwise=""): return args[args.index(name) + 1] if name in args else otherwise
def fields(row): return {name: row.get(name) for name in option("--json").split(",")}  # only what was asked for
if args == ["--version"]:
    sys.exit(print("gh version " + ((hub / "version").read_text() if (hub / "version").exists() else "2.83.2 (2025-12-10)")))
if (hub / "offline").exists(): sys.exit("error connecting to api.github.com")
fault = hub / f"fail-{args[0]}-{args[1]}"  # "<how many calls fail> <what gh says>"
if fault.exists():
    times, words = fault.read_text().split(" ", 1)
    if int(times): fault.write_text(f"{int(times) - 1} {words}"); sys.exit(words)
prs = {int(p.name[3:]): p.read_text() for p in hub.glob("pr-*")}
if args[:2] == ["pr", "list"]:
    rows = [{"number": number, "headRefName": name, "headRefOid": tip(name), "isCrossRepository": False}
            for number, name in sorted(prs.items()) if tip(name) and not (hub / f"closed-{number}").exists()]
    if (hub / "fork").exists():
        rows.append(dict(zip(("headRefName", "headRefOid"), (hub / "fork").read_text().split()), number=99, isCrossRepository=True))
    print(json.dumps([fields(row) for row in rows]))
elif args[:2] == ["pr", "create"]:
    number = len(prs) + 1
    (hub / f"pr-{number}").write_text(option("--head"))
    (hub / "title").write_text(option("--title"))
    print(f"https://github.com/owner/app/pull/{number}")
elif args[:2] == ["pr", "close"]:
    (hub / f"closed-{args[2]}").touch()
    if "--delete-branch" in args: git("update-ref", "-d", f"refs/heads/{prs[int(args[2])]}")
elif args[:2] == ["pr", "view"]:
    head = tip(prs[int(args[2])]) or (hub / "last-head").read_text()
    (hub / "last-head").write_text(head)
    merged = git("merge-base", "--is-ancestor", head, trunk).returncode == 0
    state = "CLOSED" if (hub / f"closed-{args[2]}").exists() else "MERGED" if merged else "OPEN"
    print(json.dumps(fields({"state": state, "headRefOid": (hub / "stale-head").read_text() if (hub / "stale-head").exists() else head,
                             "statusCheckRollup": turn("checks")})))
elif args[:2] == ["run", "list"]:
    print(json.dumps([fields(row) for row in turn("runs")[:int(option("--limit", 20))]]))
elif args[:2] == ["run", "view"]:
    print("job\tstep\tTIME the test that failed")
elif args[0] == "api" and "PATCH" in args:
    sha = next(a[4:] for a in args if a.startswith("sha="))
    if (hub / "race").exists(): subprocess.run((hub / "race").read_text(), shell=True)
    if git("merge-base", "--is-ancestor", trunk, sha).returncode or "force=false" not in args:
        sys.exit("gh: Update is not a fast forward (HTTP 422)")
    git("update-ref", next(a for a in args if "git/refs" in a).split("/git/")[1], sha)
elif args[0] == "api" and "DELETE" in args:
    git("update-ref", "-d", next(a for a in args if "git/refs" in a).split("/git/")[1])
else:
    sys.exit(f"stand-in gh does not know: {args}")
STUB
  chmod +x "$SHIM_BIN/gh"
  export HUB O T=main
}

config() { mkdir -p .agents; printf 'project_name = "app"\n%s\n[install]\nlevel = %s\n[gates]\ntypecheck = "true"\ntest_cmd = "echo tests ran"\n%s\n' "${3:-}" "$1" "${2:-}" >.agents/config.toml; }
commit() { echo "$1" >>notes.txt; git add -A; git commit -qm "$1"; }
at() { echo "\"startedAt\":\"2026-01-01T10:0${1:-0}:00Z\""; }
checks() { local i=0 c; rm -f "$HUB"/checks.*; for c in "$@"; do i=$((i + 1)); case "$c" in
  none) echo '[]' ;; PENDING) echo '[{"name":"tests","workflowName":"ci","conclusion":"",'"$(at)"'}]' ;;
  *) echo '[{"name":"tests","workflowName":"ci","conclusion":"'"$c"'",'"$(at)"'},{"context":"preview","state":"SUCCESS",'"$(at)"'}]' ;; esac >"$HUB/checks.$i"; done; }
runs() { local i=0; rm -f "$HUB"/runs.*; while [ $# -gt 0 ]; do i=$((i + 1))
  echo '[{"databaseId":7,"workflowDatabaseId":1,"workflowName":"ci","event":"pull_request","status":"'"$1"'","conclusion":"'"$2"'",'"$(at)"'}]' >"$HUB/runs.$i"; shift 2; done; }
land() { run python3 "$GATES" land --poll 0.05 --minutes "${MINUTES:-0.2}" "$@"; echo "$output"; }
trunk() { git -C "$O" rev-parse main; }
head() { git rev-parse HEAD; }

@test "a commit lands when its checks pass, and the trunk is that same commit" {
  commit "add a thing"
  checks PENDING PENDING SUCCESS
  land
  [ "$status" -eq 0 ]
  [ "$(trunk)" = "$(head)" ]
  [ "$(cat "$HUB/title")" = "add a thing" ]
  [ "$(git rev-parse origin/main)" = "$(head)" ]
  # Nothing is left behind, and the tests ran in CI, not here.
  [ "$(git -C "$O" for-each-ref --format='%(refname:short)')" = "main" ]
  [[ "$output" != *"tests ran"* ]]
  land
  [ "$status" -eq 0 ]
  [ "$(grep -c '^pr create' "$HUB/asked")" -eq 1 ]
}

@test "red, missing and unfinished checks never land, and each says which it was" {
  commit "add a thing"
  local before; before="$(trunk)"
  checks FAILURE; runs completed failure
  land
  [ "$status" -eq 1 ]
  [[ "$output" == *"tests"*"the test that failed"* ]]

  checks none; rm "$HUB"/runs.*
  land --no-checks-after 0.1
  [ "$status" -eq 2 ]
  [[ "$output" == *"no check ran"* ]]

  checks PENDING; runs in_progress ""
  MINUTES=0.02 land
  [ "$status" -eq 3 ]
  [[ "$output" == *"still"* ]]

  # The first job is green while the workflow still has jobs to start.
  checks SUCCESS; runs in_progress ""
  MINUTES=0.02 land
  [ "$status" -eq 3 ]
  checks CANCELLED; runs completed cancelled
  land
  [ "$status" -eq 1 ]
  [ "$(trunk)" = "$before" ]
}

@test "checks that passed on an older commit do not land a newer one" {
  commit "add a thing"
  git rev-parse HEAD~1 | tr -d '\n' >"$HUB/stale-head"
  MINUTES=0.02 land
  [ "$status" -eq 3 ]
  [ "$(trunk)" != "$(head)" ]
}

@test "a second attempt adds to the open pull request instead of opening another" {
  commit "add a thing"
  checks FAILURE; runs completed failure
  land
  [ "$status" -eq 1 ]
  commit "repair the thing"
  checks SUCCESS; runs completed success
  land
  [ "$status" -eq 0 ]
  [ "$(trunk)" = "$(head)" ]
  [ "$(grep -c '^pr create' "$HUB/asked")" -eq 1 ]
}

@test "a trunk that moved gives exit 4 and changes nothing, before the checks and after" {
  git clone -q "$O" "$BATS_TEST_TMPDIR/other"
  local push_other="git -C '$BATS_TEST_TMPDIR/other' push -q origin HEAD:main"
  git -C "$BATS_TEST_TMPDIR/other" commit -q --allow-empty -m "theirs"
  commit "mine"
  printf '%s' "$push_other" >"$HUB/race"   # they land while the checks run
  land
  [ "$status" -eq 4 ]
  [[ "$output" == *"git pull --rebase origin main"* ]]
  [ "$(git -C "$O" log -1 --format=%s main)" = "theirs" ]
  land
  [ "$status" -eq 4 ]
  [ "$(git log -1 --format=%s)" = "mine" ]
}

@test "a crew run lands by itself at level 5 only, read from the trunk" {
  commit "by the crew"
  export QUARTET_ROLE=build
  config 5; commit "and raise the level"
  land
  [ "$status" -eq 3 ]
  [[ "$output" == *"owner"* ]]
  [ "$(cat "$HUB/pr-1")" = "crew/build/$(git rev-parse --short=10 HEAD)" ]
  [ "$(git -C "$O" show main:.agents/config.toml | grep -c 'level = 5')" -eq 0 ]
  # The same commit, landed by someone who is not the crew, still waits.
  unset QUARTET_ROLE
  land
  [ "$status" -eq 3 ]
  # The owner merges it. From then on the crew may.
  git -C "$O" update-ref refs/heads/main "$(head)"
  export QUARTET_ROLE=build; commit "by the crew again"
  land
  [ "$status" -eq 0 ]
  [ "$(trunk)" = "$(head)" ]
}

@test "below level 5 a crew lands documentation, and nothing next to it" {
  export QUARTET_ROLE=build
  mkdir -p docs/tickets/pending; echo "# a ticket" >docs/tickets/pending/7.md; echo hi >README.md
  git add -A; git commit -qm "docs(tickets): 7"
  land
  [ "$status" -eq 0 ]
  [ "$(trunk)" = "$(head)" ]
  local file
  # What steers agents is not documentation, and neither is a file moved into docs/.
  for file in CLAUDE.md docs/build.sh .agents/build.md; do
    echo x >"$file"; echo more >>docs/tickets/pending/7.md
    git add -A; git commit -qm "docs: and $file"
    land
    [ "$status" -eq 3 ]
    git reset -q --hard origin/main
  done
  git mv notes.txt docs/notes.md; git commit -qm "docs: move a file"
  land
  [ "$status" -eq 3 ]
}

@test "documentation means Markdown files: no link, submodule, script, hidden folder or file that steers agents" {
  git -c protocol.file.allow=always submodule --quiet add "$O" vendored
  mkdir -p docs/pending; echo "# seven" >docs/pending/7.md; echo x >docs/run.md; chmod +x docs/run.md
  commit "a submodule and two documents"; git push -q --no-verify origin main
  export QUARTET_ROLE=build
  local name
  # waits <what>: what is staged now has to wait for the owner.
  waits() { git commit -qm "docs: $1"; land; [ "$status" -eq 3 ]; git reset -q --hard origin/main; git clean -qffd; }
  ln -s ../.agents/config.toml docs/link.md; git add -A; waits "a link"
  git add docs; echo more >>docs/run.md; git add -A; waits "an executable file"
  for name in docs/.claude/skills/deploy/SKILL.md docs/a/.cursor/rules.md docs/CLAUDE.local.md docs/GEMINI.md \
      docs/a/AGENTS.override.md docs/a/b/claude.md docs/agents.local.md docs/AGENTS/x.md .github/README.md docs/README.txt; do
    mkdir -p "$(dirname "$name")"; echo x >"$name"; echo x >docs/ok.md
    git add -A; waits "$name"
  done
  git -c protocol.file.allow=always submodule --quiet add "$O" docs/sub.md; git add -A; waits "a submodule"
  # A submodule that moves, although the settings hide it from git diff.
  git config diff.ignoreSubmodules all
  git -C vendored commit -q --allow-empty -m "moved"; git add vendored; echo x >docs/ok.md; git add docs/ok.md
  [ "$(git -c diff.ignoreSubmodules=none diff --cached --name-only | wc -l)" -eq 2 ]
  git commit -qm "docs: beside a submodule"
  land
  [ "$status" -eq 3 ]
  git reset -q --hard origin/main

  # Ordinary work on documents still lands: new ones, a moved one, a deleted one, odd but harmless names.
  mkdir -p "docs/v1.2/our agents" docs/done docs/agents; echo x >"docs/v1.2/our agents/(old) notes.md"; echo hi >README.md
  echo x | tee docs/agent-guide.md docs/claude-setup.md docs/agents/overview.md >docs/done/Gemini.notes-2.md
  git mv docs/pending/7.md docs/done/7.md
  git add docs README.md; git commit -qm "docs: a day's work"
  land
  [ "$status" -eq 0 ]
  git rm -q docs/done/7.md; git commit -qm "docs: remove one"
  land
  [ "$status" -eq 0 ]
}

@test "a pull request that someone closed, or that landed with a newer commit, ends the wait" {
  commit "add a thing"
  checks PENDING; touch "$HUB/closed-1"
  land
  [ "$status" -eq 1 ]
  [[ "$output" == *"closed without landing"* ]]
  rm "$HUB/closed-1"

  # Another run lands this commit together with the next one.
  git clone -q "$O" "$BATS_TEST_TMPDIR/other"
  (sleep 1; cd "$BATS_TEST_TMPDIR/other"; git fetch -q origin; git checkout -q "$(cat "$HUB/pr-1")"
   git commit -q --allow-empty -m "newer"; git push -q origin HEAD HEAD:main) 3>&- &
  land
  [ "$status" -eq 0 ]
  git merge-base --is-ancestor HEAD origin/main
}

@test "a crew push is scanned here and tested in CI" {
  commit "by the crew"
  QUARTET_ROLE=build run git push origin HEAD:refs/heads/build/7
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"files checked: 1"* && "$output" != *"tests ran"* ]]
}

@test "a direct push to the trunk is refused with the command to run; other pushes are not" {
  commit "add a thing"
  run git push origin main
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"shipyard-gates.py land"* ]]
  [[ "$output" != *"tests ran"* ]]
  run git push origin HEAD:refs/heads/topic
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tests ran"* ]]
  git remote add copy "$BATS_TEST_TMPDIR/copy.git"; git init -q --bare "$BATS_TEST_TMPDIR/copy.git"
  git push -q copy main~1:refs/heads/main; git push -q copy main
}

@test "a revert may be pushed to the trunk at once; a revert with anything beside it may not" {
  commit "break it"
  git push -q --no-verify origin main
  git revert --no-edit HEAD >/dev/null
  run git push origin main
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(trunk)" = "$(head)" ]
  git revert --no-edit HEAD >/dev/null; commit "and something else"
  run git push origin main
  [ "$status" -ne 0 ]
  # Only the words: a commit that calls itself a revert.
  git reset -q --hard origin/main; commit 'Revert "something"'
  run git push origin main
  echo "$output"
  [ "$status" -ne 0 ]
}

@test '[gates] landing = "push" allows direct pushes, after the tests' {
  config 1 'landing = "push"'
  commit "add a thing"
  run git push origin main
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tests ran"* ]]
}

@test "land says what is missing: gh, GitHub, a trunk, a commit, the network" {
  commit "add a thing"
  touch "$HUB/offline"
  land
  [ "$status" -eq 2 ]
  [[ "$output" == *"error connecting"* ]]
  rm "$HUB/offline"
  mv "$SHIM_BIN/gh" "$BATS_TEST_TMPDIR/gh"
  run env PATH="$BATS_TEST_TMPDIR/none:$(dirname "$(command -v python3)"):/usr/bin:/bin" bash -c 'command -v gh >/dev/null && exit 77; python3 "$1" land' _ "$GATES"
  [ "$status" -eq 77 ] || { [ "$status" -eq 2 ]; [[ "$output" == *"gh"* ]]; }
  mv "$BATS_TEST_TMPDIR/gh" "$SHIM_BIN/gh"
  git remote set-url origin "$O"
  land
  [ "$status" -eq 2 ]
  [[ "$output" == *"GitHub"* ]]
  run git push origin main   # nothing to land through, so the tests decide
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "a secret does not leave this machine on the way to a pull request" {
  rm .git/hooks/pre-push
  echo "AK""IA""QWERTYUIOPASDFGH" >key.txt; commit "add a key"
  land
  [ "$status" -eq 1 ]
  [[ "$output" == *"LEAK [aws-key] key.txt:1"* ]]
  [ "$(git -C "$O" for-each-ref --format='%(refname:short)')" = "main" ]
}

# ---------------------------------------------------------------------------
# Which result counts
# ---------------------------------------------------------------------------

check() { echo '{"name":"'"${3:-Test}"'","workflowName":"build","conclusion":"'"$1"'",'"$(at "$2")"'}'; } # <result> <minute> [<name>]
# ran <workflow> <event> <result> <minute> [<number of the run>]
ran() { echo '{"databaseId":'"${5:-1}"',"workflowDatabaseId":'"$1"',"workflowName":"build","event":"'"$2"'","conclusion":"'"$3"'",'"$(at "$4")"'}'; }
app() { echo '{"context":"Vercel","state":"SUCCESS",'"$(at)"'}'; }

# verdict <exit code> <checks> <runs>: how a landing ends when GitHub gives these answers. Each starts afresh.
verdict() {
  rm -f "$HUB"/pr-* "$HUB"/closed-* "$HUB"/checks.* "$HUB"/runs.*
  git -C "$O" update-ref refs/heads/main "$FIRST"
  git -C "$O" for-each-ref --format='delete %(refname)' refs/heads/land | git -C "$O" update-ref --stdin
  echo "[$2]" >"$HUB/checks.1"; echo "[$3]" >"$HUB/runs.1"
  if [ "$1" -eq 3 ]; then MINUTES=0.015 land; else land --no-checks-after 0.5; fi
  [ "$status" -eq "$1" ]
  if [ "$1" -eq 0 ]; then [ "$(trunk)" = "$(head)" ]; else [ "$(trunk)" = "$FIRST" ]; fi
}

@test "a workflow that ran twice: the newest run counts, for the push and the pull request apart" {
  FIRST="$(trunk)"; commit "add a thing"
  # Red for the pull request, green for the push, whichever came last and in whatever order GitHub lists them.
  verdict 1 "$(check FAILURE 2),$(check SUCCESS 1)" "$(ran 1 pull_request failure 2),$(ran 1 push success 1)"
  verdict 1 "$(check SUCCESS 1),$(check FAILURE 2)" "$(ran 1 push success 1),$(ran 1 pull_request failure 2)"
  verdict 1 "$(check SUCCESS 3),$(check FAILURE 2)" "$(ran 1 push success 3),$(ran 1 pull_request failure 2)"
  verdict 1 "$(check SUCCESS 3),$(check FAILURE 2)" "$(ran 1 pull_request success 3),$(ran 1 push failure 2)"
  verdict 3 "$(check "" 2),$(check SUCCESS 1)" "$(ran 1 pull_request "" 2),$(ran 1 push success 1)"
  verdict 3 "$(check SUCCESS 1),$(check "" 2)" "$(ran 1 push success 1),$(ran 1 pull_request "" 2)"
  # The same event twice: the newer one replaces the older.
  verdict 0 "$(check SUCCESS 3),$(check CANCELLED 2)" "$(ran 1 pull_request success 3),$(ran 1 pull_request cancelled 2)"
  verdict 0 "$(check FAILURE 2),$(check SUCCESS 3)" "$(ran 1 pull_request failure 2),$(ran 1 pull_request success 3)"
  verdict 1 "$(check FAILURE 3),$(check SUCCESS 2)" "$(ran 1 pull_request failure 3),$(ran 1 pull_request success 2)"
  verdict 0 "$(check SUCCESS 1),$(check SUCCESS 2)" "$(ran 1 pull_request success 1),$(ran 1 push success 2)"
  # A newer run that was skipped tested nothing, so the older result stands.
  verdict 1 "$(check FAILURE 1),$(check SKIPPED 2)" "$(ran 1 pull_request failure 1),$(ran 1 pull_request skipped 2),$(ran 2 pull_request success 2)"
  verdict 0 "$(check SUCCESS 1),$(check SKIPPED 2)" "$(ran 1 pull_request success 1),$(ran 1 push skipped 2)"
  # Two workflow files with the same name and job name.
  verdict 1 "$(check SUCCESS 2),$(check FAILURE 1)" "$(ran 1 pull_request success 2),$(ran 2 pull_request failure 1)"
  # Often a newer run cancels the older one, and the jobs of that one stay on record, some under names of their own.
  # What was cancelled stands only when the pull request's run of the same workflow did not take its place.
  local replaced; replaced="$(check CANCELLED 1 'tests ${{ matrix.os }}'),$(check CANCELLED 1 deploy),$(check SKIPPED 3 deploy)"
  verdict 0 "$replaced,$(check SUCCESS 3)" "$(ran 1 pull_request success 3),$(ran 1 push cancelled 1)"
  verdict 0 "$replaced,$(check SUCCESS 3)" "$(ran 1 pull_request success 3),$(ran 1 pull_request cancelled 1)"
  verdict 3 "$replaced,$(check "" 3)" "$(ran 1 pull_request "" 3),$(ran 1 push cancelled 1)"
  verdict 1 "$replaced,$(check FAILURE 3)" "$(ran 1 pull_request failure 3),$(ran 1 push cancelled 1)"
  verdict 1 "$replaced,$(check SUCCESS 1)" "$(ran 1 pull_request cancelled 3),$(ran 1 pull_request success 1)"
  verdict 1 "$(check SUCCESS 3)" "$(ran 1 pull_request success 3),$(ran 2 push cancelled 1)"
  verdict 1 "$(check SUCCESS 3)" "$(ran 1 pull_request success 3),$(ran 2 pull_request cancelled 1)"
  # Of an event other than the pull request's, a cancelled run says nothing, also when only skipped ones follow it.
  verdict 0 "$(check SUCCESS 3)" "$(ran 1 pull_request success 3),$(ran 2 pull_request_target skipped 2),$(ran 2 pull_request_target cancelled 1)"
  verdict 1 "$(check SUCCESS 3)" "$(ran 1 pull_request success 3),$(ran 2 pull_request skipped 2),$(ran 2 pull_request cancelled 1)"
  verdict 1 "$(check SUCCESS 3)" "$(ran 1 pull_request success 3),$(ran 2 pull_request_target skipped 2),$(ran 2 pull_request_target failure 1)"
  # Two runs in the same second: the higher number is the newer one, wherever GitHub lists it.
  verdict 0 "$(check CANCELLED 1),$(check SUCCESS 1)" "$(ran 1 pull_request cancelled 1 7),$(ran 1 pull_request success 1 8)"
  verdict 1 "$(check SUCCESS 1)" "$(ran 1 pull_request success 1 7),$(ran 1 pull_request failure 1 8)"
  # A check that has not started has no date yet.
  verdict 3 "$(check SUCCESS 2),$(sed 's/2026-01/0001-01/' <<<"$(check "" 0)")" "$(ran 1 pull_request success 2)"
}

@test "a failed run counts, however many others there are" {
  FIRST="$(trunk)"; commit "add a thing"
  local many i; many="$(ran 1 pull_request success 9)"
  for i in $(seq 2 30); do many="$many,$(ran "$i" push success 5)"; done
  verdict 1 "$(app)" "$many,$(ran 99 pull_request failure 1)"
}

@test "no workflow run for the pull request means that nothing was tested" {
  FIRST="$(trunk)"; commit "add a thing [skip ci]"
  local runs
  for runs in "" "$(ran 1 push success 1)" "$(ran 1 pull_request skipped 1)" "$(ran 1 pull_request_target success 1)"; do
    verdict 2 "$(app)" "$runs"
    [[ "$output" == *"no check ran"*"pull requests"* ]]
  done
  verdict 0 "$(app)" "$(ran 1 pull_request success 1)"
  verdict 0 "$(app),$(check SKIPPED 1)" "$(ran 1 pull_request success 1),$(ran 2 pull_request skipped 1)"
}

@test "gh failing for a moment changes nothing; when it goes on, its error ends the wait" {
  commit "add a thing"
  echo "2 HTTP 502: Bad Gateway" >"$HUB/fail-pr-view"
  echo "1 HTTP 502: Bad Gateway" >"$HUB/fail-run-list"
  land
  [ "$status" -eq 0 ]
  local call
  for call in pr-view run-list; do
    commit "and another"
    echo "9999 GraphQL: Resource not accessible by personal access token" >"$HUB/fail-$call"
    MINUTES=0.02 land
    [ "$status" -eq 2 ]
    [[ "$output" == *"Resource not accessible"* && "$output" != *"still waiting"* ]]
    SECONDS=0
    MINUTES=5 land --no-checks-after 0.5
    [ "$status" -eq 2 ]
    [ "$SECONDS" -lt 30 ]
    [[ "$output" == *"Resource not accessible"*"owner/app#"*"land again"* ]]
    rm "$HUB/fail-$call"
  done
  [ "$(trunk)" != "$(head)" ]
  # GitHub refuses to move the trunk, for example because a rule protects it.
  echo "9999 gh: Changes must be made through a pull request (HTTP 422)" >"$HUB/fail-api---method"
  land
  [ "$status" -eq 2 ]
  [[ "$output" == *"did not move main"*"Changes must be made through a pull request"* ]]
}

@test "a gh that is too old is named before anything is pushed" {
  commit "add a thing"
  local version
  for version in "2.39.2 (2023-11-27)" "2.4.0+dfsg1 (2022-03-23 Ubuntu 2.4.0+dfsg1-2)" "1.14.0 (2021-08-04)"; do
    printf '%s' "$version" >"$HUB/version"
    land
    [ "$status" -eq 2 ]
    [[ "$output" == *"2.40"*"${version%%.*}."* ]]
    [ "$(git -C "$O" for-each-ref --format='%(refname:short)')" = "main" ]
  done
  for version in "2.40.0 (2023-12-07)" "3.0.1 (2027-01-01)" "DEV"; do
    printf '%s' "$version" >"$HUB/version"
    commit "for $version"
    land
    [ "$status" -eq 0 ]
  done
}

# ---------------------------------------------------------------------------
# Whose pull request it is
# ---------------------------------------------------------------------------

@test "a pull request from a fork is not ours, whatever its branch is called" {
  local name before
  for name in main patch-1 land/fix; do
    before="$(trunk)"
    commit "from a fork, on its branch $name"
    echo "$name $(head)" >"$HUB/fork"
    checks FAILURE; runs completed failure
    land
    [ "$status" -eq 1 ]
    [ "$(trunk)" = "$before" ]
    [ "$(git -C "$O" for-each-ref --format='%(refname:short)' "refs/heads/$name")" = "$([ "$name" != main ] || echo main)" ]
    checks SUCCESS; runs completed success
    land
    [ "$status" -eq 0 ]
    [ "$(trunk)" = "$(head)" ]
  done
}

# overtaken: somebody else's commit reaches the trunk when the checks have passed.
overtaken() {
  git clone -q "$O" "$BATS_TEST_TMPDIR/other"
  git -C "$BATS_TEST_TMPDIR/other" commit -q --allow-empty -m "theirs"
  printf '%s' "git -C '$BATS_TEST_TMPDIR/other' push -q origin HEAD:main" >"$HUB/race"
}
branches() { git -C "$O" for-each-ref --format='%(refname:short)' refs/heads | paste -sd ' ' -; }

@test "exit 4 closes the pull request that can no longer land, and the next landing opens another" {
  overtaken
  commit "mine"
  land
  [ "$status" -eq 4 ]
  [ -e "$HUB/closed-1" ]
  [ "$(branches)" = "main" ]
  rm "$HUB/race"
  git pull -q --rebase origin main
  land
  [ "$status" -eq 0 ]
  [ "$(trunk)" = "$(head)" ]
}

@test "exit 4 also closes what an earlier landing of the same work left open" {
  overtaken
  commit "mine"
  checks FAILURE; runs completed failure
  land
  [ "$status" -eq 1 ]
  commit "repair it"; checks SUCCESS; runs completed success
  land                       # joins the first pull request, then is overtaken
  [ "$status" -eq 4 ]
  [ -e "$HUB/closed-1" ]
  [ "$(branches)" = "main" ]

  rm "$HUB/race"
  git pull -q --rebase origin main
  checks PENDING
  MINUTES=0.02 land
  [ "$status" -eq 3 ]
  git -C "$BATS_TEST_TMPDIR/other" commit -q --allow-empty -m "theirs again"
  git -C "$BATS_TEST_TMPDIR/other" push -q origin HEAD:main
  echo "1 HTTP 403: Resource not accessible" >"$HUB/fail-pr-close"
  land                       # overtaken before it starts, and GitHub does not let it close anything
  [ "$status" -eq 4 ]
  [[ "$output" == *"may still be open"*"Resource not accessible"*"git pull --rebase"* ]]
  land
  [ "$status" -eq 4 ]
  [ -e "$HUB/closed-2" ]
  [ "$(branches)" = "main" ]
}

@test "exit 4 closes the crew's own pull request at level 5" {
  config 5; commit "level 5"; git push -q --no-verify origin main
  overtaken
  commit "by the crew"
  QUARTET_ROLE=build land
  [ "$status" -eq 4 ]
  [ -e "$HUB/closed-1" ]
  [ "$(branches)" = "main" ]
}

@test "exit 4 leaves alone what this command did not open, and what waits for the owner" {
  git clone -q "$O" "$BATS_TEST_TMPDIR/other"
  theirs() { git -C "$BATS_TEST_TMPDIR/other" commit -q --allow-empty -m "$1"; git -C "$BATS_TEST_TMPDIR/other" push -q origin HEAD:main; }
  # The crew opened it, and only the owner may merge it. A newer trunk does not change that.
  commit "by the crew"
  QUARTET_ROLE=build land
  [ "$status" -eq 3 ]
  theirs "theirs"
  QUARTET_ROLE=build land
  [ "$status" -eq 4 ]
  land
  [ "$status" -eq 4 ]
  local crew; crew="crew/build/$(git rev-parse --short=10 HEAD)"
  [ "$(branches)" = "$crew main" ]

  # Opened by hand for the commit that lands now. At level 5 land follows them to the end.
  git reset -q --hard main~1; git pull -q --rebase origin main
  config 5; commit "level 5"; git push -q --no-verify origin main
  git -C "$BATS_TEST_TMPDIR/other" pull -q origin main
  printf '%s' "git -C '$BATS_TEST_TMPDIR/other' commit -q --allow-empty -m late; git -C '$BATS_TEST_TMPDIR/other' push -q origin HEAD:main" >"$HUB/race"
  local name number=1
  for name in feature land/by-hand; do
    git pull -q --rebase origin main; number=$((number + 1))
    commit "mine on $name"
    git push -q --no-verify origin "HEAD:refs/heads/$name"
    printf '%s' "$name" >"$HUB/pr-$number"
    land
    [ "$status" -eq 4 ]
    [[ "$output" == *"is in owner/app#$number;"* ]]
  done
  # Somebody else is landing their own work.
  git -C "$BATS_TEST_TMPDIR/other" commit -q --allow-empty -m "their next"
  git -C "$BATS_TEST_TMPDIR/other" push -q origin HEAD:refs/heads/land/0123456789
  printf land/0123456789 >"$HUB/pr-4"
  commit "mine again"
  land
  [ "$status" -eq 4 ]
  [ -z "$(ls "$HUB" | grep closed-)" ]
  [ "$(branches)" = "$crew feature land/0123456789 land/by-hand main" ]
}

# ---------------------------------------------------------------------------
# What a push may do
# ---------------------------------------------------------------------------

@test "with landing = push the crew's own push to the trunk is tested here" {
  config 4 'landing = "push"'
  commit "by the crew"
  export QUARTET_ROLE=build
  run git push origin main:refs/heads/build/7
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"CI runs"* && "$output" != *"tests ran"* ]]
  commit "by the crew again"
  run git push origin main
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tests ran"* && "$output" != *"CI runs"* ]]
  # The trunk beside another branch, and a push list that a hook before this one has read.
  commit "and again"
  run git push origin main:refs/heads/build/8 main
  [[ "$output" == *"tests ran"* ]]
  commit "and once more"
  run python3 "$GATES" push origin "$O" </dev/null
  echo "$output"
  [[ "$output" == *"tests ran"* ]]
}

@test "a revert on the trunk does not take another branch past the tests" {
  commit "break it"
  git push -q --no-verify origin main
  git switch -qc topic; commit "new work"
  git switch -q main; git revert --no-edit HEAD >/dev/null
  run git push origin main topic
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tests ran"* ]]
  [ "$(trunk)" = "$(head)" ]
}

@test "a push that drops commits of the trunk is not a revert; reverts of several commits and of a merge are" {
  commit "break it"; local bad; bad="$(head)"
  commit "good work 1"; commit "good work 2"
  git push -q --no-verify origin main
  local before; before="$(trunk)"
  git reset -q --hard "$bad"; git revert --no-edit HEAD >/dev/null
  run git push --force origin main
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"shipyard-gates.py land"* ]]
  [ "$(trunk)" = "$before" ]

  git reset -q --hard origin/main
  git revert --no-edit HEAD~2.. >/dev/null
  run git push origin main
  echo "$output"
  [ "$status" -eq 0 ]
  git switch -qc side; echo x >side.txt; git add -A; git commit -qm "side"
  git switch -q main; git merge -q --no-ff --no-edit side
  git push -q --no-verify origin main
  git revert -m 1 --no-edit HEAD >/dev/null
  run git push origin main
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(trunk)" = "$(head)" ]
}

@test "GitHub is recognized however its address is written, and other hosts are not" {
  # What ssh -G says about a host that ~/.ssh/config renames.
  make_stub_script ssh 'case "$*" in "-G -- github-work"|"-G -- github.com-work") echo "hostname github.com" ;;
    "-G -- github-443") printf "user git\nhostname ssh.github.com\nport 443\n" ;; *) echo "hostname ${*: -1}" ;; esac'
  local address before
  # address <address>: origin gets it; the traffic still goes to the folder.
  address() { git config --global --replace-all "url.$O.insteadOf" "$1"; git remote set-url origin "$1"; }
  before="$(trunk)"; commit "add a thing"
  for address in https://github.com/owner/app https://GitHub.com/owner/app.git https://github.com/Owner/App.git/ \
    https://me:token@github.com/owner/app.git git@github.com:owner/app.git git@github.com:/owner/app github.com:owner/app.git \
    ssh://git@github.com/owner/app.git/ ssh://git@github.com:22/owner/app.git ssh://git@ssh.github.com:443/owner/app.git \
    git@ssh.github.com:owner/app.git git@github.com-work:owner/app.git git@github-work:owner/app.git \
    github-work:owner/app.git ssh://git@github-443/owner/app.git; do
    address "$address"
    run git push origin main
    echo "$address: $output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"shipyard-gates.py land"* ]]
    [ "$(trunk)" = "$before" ]
  done
  for address in https://gitlab.com/owner/app.git git@gitlab.com:owner/app.git https://notgithub.com/owner/app.git \
    https://github.com.example.org/owner/app.git ssh://git@nas/github.com/owner/app.git "$O"; do
    git -C "$O" update-ref refs/heads/main "$before"
    address "$address"
    run git push origin main
    echo "$address: $output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"tests ran"* ]]
  done
}

@test "an insteadOf shorthand for GitHub is recognized, and land works through it" {
  # Git resolves a shorthand once. The second step to the folder is what a server would be. Ssh knows no gh:.
  make_stub_script ssh 'if [ "$1" = -G ]; then echo "hostname ${*: -1}" | sed "s/ .*@/ /"; else exec sh -c "$(sed "s|.owner/app.git.|$O|" <<<"${*: -1}")"; fi'
  git config --global --unset-all "url.$O.insteadOf"
  git config --global "url.git@github.com:.insteadOf" "gh:"
  git remote set-url origin gh:owner/app.git
  commit "add a thing"
  run git push origin main
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"shipyard-gates.py land"* ]]
  land
  [ "$status" -eq 0 ]
  [ "$(trunk)" = "$(head)" ]
}

@test "the trunk rule follows the address that a push goes to, not the name of the remote" {
  git remote add github https://github.com/Owner/App.git
  git config --global --add "url.$O.insteadOf" https://github.com/Owner/App.git
  commit "add a thing"
  local way
  for way in github https://github.com/owner/app.git; do
    run git push "$way" main
    echo "$way: $output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"shipyard-gates.py land"* ]]
  done
  # A repository of the same person with another name, such as a fork, has a trunk of its own.
  git init -q --bare -b main "$BATS_TEST_TMPDIR/fork.git"
  git config --global "url.$BATS_TEST_TMPDIR/fork.git.insteadOf" https://github.com/me/app.git
  git push -q --no-verify https://github.com/me/app.git main~1:refs/heads/main
  git remote add mine https://github.com/me/app.git
  run git push mine main
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tests ran"* ]]
  # The same when origin itself pushes to the fork.
  git remote set-url --push origin https://github.com/me/app.git
  commit "and another"
  run git push origin main
  echo "$output"
  [ "$status" -eq 0 ]
  # One remote with two addresses, a mirror and GitHub: only GitHub's is held back.
  git config --global --add "url.$BATS_TEST_TMPDIR/fork.git.insteadOf" https://gitlab.com/owner/app.git
  git remote set-url --push origin https://gitlab.com/owner/app.git
  git remote set-url --push --add origin https://github.com/owner/app.git
  commit "to both"
  run git push origin main
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"shipyard-gates.py land"* ]]
  [ "$(git -C "$BATS_TEST_TMPDIR/fork.git" rev-parse main)" = "$(head)" ]
  [ "$(trunk)" != "$(head)" ]
}

# ---------------------------------------------------------------------------
# Which branch the trunk is
# ---------------------------------------------------------------------------

# rename <name>: the trunk of the project and of GitHub gets another name.
rename() { git branch -q -m main "$1"; git -C "$O" branch -q -m main "$1"; git -C "$O" symbolic-ref HEAD "refs/heads/$1"; git fetch -q --prune origin; T="$1"; }

@test "a trunk called master is protected, and land reaches it, before git knows origin/HEAD" {
  rename master
  git remote set-head origin --delete || true # git 2.48 and later learn it with a fetch
  ! git rev-parse -q --verify refs/remotes/origin/HEAD || false
  commit "straight to the trunk"
  run git push origin master
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Commits reach master"*"shipyard-gates.py land"* ]]
  land
  [ "$status" -eq 0 ]
  [ "$(git -C "$O" rev-parse master)" = "$(head)" ]
  # A topic branch may be pushed again and again.
  git switch -qc topic
  for i in 1 2; do commit "topic $i"; run git push origin topic; [ "$status" -eq 0 ]; done
}

@test "a trunk with a name of its own is found from any branch, and the config has the last word" {
  rename develop
  commit "straight to the trunk"
  run git push origin develop
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Commits reach develop"* ]]
  git switch -qc topic
  for i in 1 2; do commit "topic $i"; run git push origin topic; echo "$output"; [ "$status" -eq 0 ]; done
  land
  [ "$status" -eq 0 ]
  [ "$(git -C "$O" rev-parse develop)" = "$(head)" ]
  # A branch called main beside it does not count, neither with origin/HEAD nor when the config names the trunk.
  git branch main HEAD~3; git switch -q develop; git merge -q --ff-only topic; commit "more"
  git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/develop
  run git push origin develop
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Commits reach develop"* ]]
  git symbolic-ref -d refs/remotes/origin/HEAD
  printf 'branch = "develop"\n%s\n' "$(cat .agents/config.toml)" >.agents/config.toml
  run git push origin develop
  [ "$status" -ne 0 ]
  run git push origin main topic
  echo "$output"
  [ "$status" -eq 0 ]
}
