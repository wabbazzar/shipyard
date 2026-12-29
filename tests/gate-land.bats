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
hub, origin, args = Path(os.environ["HUB"]), os.environ["O"], sys.argv[1:]
with (hub / "asked").open("a") as log: log.write(" ".join(args).split("\n")[0] + "\n")
def git(*a): return subprocess.run(["git", "-C", origin, *a], capture_output=True, text=True)
def tip(ref): return git("rev-parse", "-q", "--verify", ref).stdout.strip()
def turn(name):  # answers in order; the last one repeats
    files = sorted(hub.glob(name + ".*"))
    if len(files) > 1: files[0].rename(hub / ("done-" + files[0].name))
    return json.loads(files[0].read_text()) if files else []
def option(name): return args[args.index(name) + 1]
prs = sorted(hub.glob("pr-*"))
if (hub / "offline").exists(): sys.exit("error connecting to api.github.com")
if args[:2] == ["pr", "list"]:
    print(json.dumps([{"number": int(p.name[3:]), "headRefName": p.read_text(), "headRefOid": tip(p.read_text())}
                      for p in prs if tip(p.read_text())]))
elif args[:2] == ["pr", "create"]:
    number = len(prs) + 1
    (hub / f"pr-{number}").write_text(option("--head"))
    (hub / "title").write_text(option("--title"))
    print(f"https://github.com/owner/app/pull/{number}")
elif args[:2] == ["pr", "view"]:
    branch = (hub / f"pr-{args[2]}").read_text()
    head = tip(branch) or (hub / "last-head").read_text()
    (hub / "last-head").write_text(head)
    merged = git("merge-base", "--is-ancestor", head, "main").returncode == 0
    state = "CLOSED" if (hub / "closed").exists() else "MERGED" if merged else "OPEN"
    print(json.dumps({"state": state, "headRefOid": (hub / "stale-head").read_text() if (hub / "stale-head").exists() else head,
                      "statusCheckRollup": turn("checks")}))
elif args[:2] == ["run", "list"]:
    print(json.dumps(turn("runs")))
elif args[:2] == ["run", "view"]:
    print("job\tstep\tTIME the test that failed")
elif args[0] == "api" and "PATCH" in args:
    sha = next(a[4:] for a in args if a.startswith("sha="))
    if (hub / "race").exists(): subprocess.run((hub / "race").read_text(), shell=True)
    if git("merge-base", "--is-ancestor", "main", sha).returncode or "force=false" not in args:
        sys.exit("gh: Update is not a fast forward (HTTP 422)")
    git("update-ref", "refs/heads/main", sha)
elif args[0] == "api" and "DELETE" in args:
    git("update-ref", "-d", next(a for a in args if "git/refs" in a).split("/git/")[1])
else:
    sys.exit(f"stand-in gh does not know: {args}")
STUB
  chmod +x "$SHIM_BIN/gh"
  export HUB O
}

config() { mkdir -p .agents; printf 'project_name = "app"\n%s\n[install]\nlevel = %s\n[gates]\ntypecheck = "true"\ntest_cmd = "echo tests ran"\n%s\n' "${3:-}" "$1" "${2:-}" >.agents/config.toml; }
commit() { echo "$1" >>notes.txt; git add -A; git commit -qm "$1"; }
checks() { local i=0 c; rm -f "$HUB"/checks.*; for c in "$@"; do i=$((i + 1)); case "$c" in
  none) echo '[]' ;; PENDING) echo '[{"name":"tests","status":"IN_PROGRESS","conclusion":""}]' ;;
  *) echo '[{"name":"tests","status":"COMPLETED","conclusion":"'"$c"'"},{"context":"preview","state":"SUCCESS"}]' ;; esac >"$HUB/checks.$i"; done; }
runs() { local i=0; rm -f "$HUB"/runs.*; while [ $# -gt 0 ]; do i=$((i + 1))
  echo '[{"databaseId":7,"workflowName":"ci","status":"'"$1"'","conclusion":"'"$2"'"}]' >"$HUB/runs.$i"; shift 2; done; }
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

@test "a pull request that someone closed, or that landed with a newer commit, ends the wait" {
  commit "add a thing"
  checks PENDING; touch "$HUB/closed"
  land
  [ "$status" -eq 1 ]
  [[ "$output" == *"closed without landing"* ]]
  rm "$HUB/closed"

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
