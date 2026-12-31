#!/usr/bin/env bash
# The sandbox of tests/deploy-{kit,kill,smoke}.bats: a real git remote, a project, a web root behind a real web
# server that can misbehave (site.py), and an npm stub. Every release puts its own word in its files, so a site
# mixed from two releases is easy to see (whole.py).

deploy_setup() {
  quartet_setup
  FIX="$FIXTURES_DIR/deploy"
  SCRIPT="$QUARTET_ROOT/kit/deploy/static-deploy.py"
  BOX="$BATS_TEST_TMPDIR/the box" # everything a deploy may change; spaces on purpose
  WEB="$BOX/web root"
  BUILDS="$BATS_TEST_TMPDIR/builds"
  CONTROL="$BATS_TEST_TMPDIR/control"
  AUTHOR="$BATS_TEST_TMPDIR/author"
  export HOME="$BOX/home" NPM_LOG="$BATS_TEST_TMPDIR/npm.log" TMPDIR="$BATS_TEST_TMPDIR"
  export QUARTET_EVENTS_DIR="$EVENTS_DIR" QUARTET_NOTIFY_CMD="$NOTIFY_CMD"
  STATE="$HOME/.local/state/shipyard/deploy/box"
  mkdir -p "$HOME" "$WEB" "$BUILDS"
  : >"$CONTROL"
  cp "$FIX/npm" "$SHIM_BIN/npm"
  make_stub node 0 v20.1.0
  P="$(make_git_topology "$BOX")"
  git clone -q "$BOX/origin.git" "$AUTHOR"
  printf '{"name":"box"}\n' >"$AUTHOR/package.json"
  printf 'lock one\n' >"$AUTHOR/package-lock.json"
  start_site
  URL="http://127.0.0.1:$PORT"
  mkdir -p "$P/.agents"
  cat >"$P/.agents/config.toml" <<TOML
project_name = "box"

[install]
level = 2

[deploy]
webroot = "$WEB"
url = "$URL"

[deploy.verify]
sw_files = ["service-worker.js"]
smoke = false
TOML
  commit A
}

deploy_teardown() { stop_site; }

start_site() { # [certificate]: serve $WEB; sets PORT
  rm -f "$BATS_TEST_TMPDIR/port"
  python3 "$FIX/site.py" "$WEB" "$CONTROL" "$BATS_TEST_TMPDIR/port" "$@" >"$BATS_TEST_TMPDIR/site.log" 2>&1 3>&- &
  SITE_PID=$!
  for _ in $(seq 1200); do [ -s "$BATS_TEST_TMPDIR/port" ] && break; sleep 0.05; done
  PORT="$(cat "$BATS_TEST_TMPDIR/port")"
}
stop_site() {
  [ -n "${SITE_PID:-}" ] || return 0
  kill "$SITE_PID" 2>/dev/null || true
  wait "$SITE_PID" 2>/dev/null || true
  SITE_PID=""
}

# commit <word> [file...]: a commit pushed to main from somewhere else. Its build
# carries the word; the files (see the npm stub) are created in it.
commit() {
  local word="$1" file
  shift
  git -C "$AUTHOR" rm -q --ignore-unmatch 'fail-*' 'odd-*' 'slow-*' >/dev/null
  echo "$word" >"$AUTHOR/release"
  for file in "$@"; do echo yes >"$AUTHOR/$file"; done
  send "$word"
}
# note <word>: a commit that changes only a note, and on the site nothing but what `also` did.
note() {
  echo "$1" >"$AUTHOR/NOTES.md"
  send "$1"
}
# also <file> <text>: from the next commit on, the site has this file too.
also() {
  mkdir -p "$(dirname "$AUTHOR/public/$1")"
  echo "$2" >"$AUTHOR/public/$1"
}
send() { # <word>: commit and push, and keep what a clean build of it gives, to compare the site with
  local word="$1" file clean="$BATS_TEST_TMPDIR/clean"
  git -C "$AUTHOR" add -A
  git -C "$AUTHOR" commit -q -m "$word"
  git -C "$AUTHOR" push -q -f origin HEAD:main
  sha "$word" >"$BUILDS/$word.commit"
  rm -rf "$clean"
  mkdir "$clean"
  for file in release package-lock.json public odd-base odd-long odd-never odd-root odd-songs; do
    [ ! -e "$AUTHOR/$file" ] || cp -R "$AUTHOR/$file" "$clean/"
  done
  (cd "$clean" && NPM_LOG=/dev/null "$FIX/npm" ci && NPM_LOG=/dev/null "$FIX/npm" run build)
  mv "$clean/build" "$BUILDS/$word"
}
sha() { git -C "$AUTHOR" log -1 --all --format=%H --grep="^$1\$"; }
short() { sha "$1" | cut -c1-10; }

# setting <table> <key> <value>: set one line of the config.
setting() {
  python3 - "$P/.agents/config.toml" "$@" <<'PY'
import re, sys
path, table, key, value = sys.argv[1:]
text = open(path).read()
head, found, rest = text.partition(f"[{table}]\n")
if not found:
    head, found, rest = text + "\n", f"[{table}]\n", ""
body, gap, tail = rest.partition("\n[")
body = re.sub(rf"(?m)^{key} = .*\n?", "", body)
open(path, "w").write(f"{head}{found}{key} = {value}\n{body}{gap}{tail}")
PY
}

deploy() { run python3 "$SCRIPT" --project "$P" "$@"; echo "$output"; }                # as shipped
quick() { run python3 "$FIX/drive.py" "$SCRIPT" --project "$P" "$@"; echo "$output"; } # shorter waits
quiet() { [ -z "$output" ] || { echo "expected no output"; return 1; }; }
says() { [[ "$output" == *"$1"* ]] || { echo "the output lacks: $1"; return 1; }; }
site_is() {
  local found
  found="$(python3 "$FIX/whole.py" "$WEB" "$URL" "$BUILDS")"
  [ "$found" = "$1" ] || { echo "the site is $found, expected $1"; return 1; }
}
notified() { notify_log | grep -c '^box deploy|' || true; }
runs_of() { cat "$NPM_LOG" 2>/dev/null | grep -c "^$1" || true; }
state() { jq -r "$1" "$STATE/state.json"; }
marker() { cat "$P/.git/BOX_FRONTEND_DEPLOYED_SHA"; }
misbehave() { printf '%s' "$1" >"$CONTROL"; }
nothing_left_behind() {
  [ "$(git -C "$P" worktree list | wc -l)" -eq 1 ]
  [ -z "$(ls -A "$STATE/work")" ]
  [ -z "$(find "$WEB" -name '.shipyard*')" ]
}
refused() { # <text>: the deploy fails, says so, and the site is still A
  quick
  [ "$status" -eq 1 ]
  says "$1"
  site_is A
  nothing_left_behind
}
