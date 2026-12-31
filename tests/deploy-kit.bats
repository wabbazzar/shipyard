#!/usr/bin/env bats
#
# deploy-kit.bats: kit/deploy/static-deploy.py in the sandbox of tests/fixtures/deploy/box.bash.
# deploy-kill.bats stops it at every step; deploy-install.bats has the timer, doctor and levels.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  load fixtures/deploy/box
  deploy_setup
}
teardown() { deploy_teardown; }

# --- one deploy ------------------------------------------------------------

@test "without a [deploy] table: exit 3 and nothing is touched" {
  printf 'project_name = "box"\n' >"$P/.agents/config.toml"
  for option in "" --check --status --rollback --dry-run; do
    deploy $option
    [ "$status" -eq 3 ]
    says "[deploy]"
  done
  [ ! -e "$HOME/.local" ]
  [ -z "$(ls -A "$WEB")" ]
  [ ! -e "$NPM_LOG" ]
}

@test "end to end: build, publish, confirm; then nothing to do until the next commit" {
  # The web root still holds what an older deployer put there.
  mkdir -p "$WEB/_app/immutable"
  echo "<!doctype html>old" >"$WEB/index.html"
  echo "// old" >"$WEB/_app/immutable/old.js"
  # A page is its own file, a folder with an index (which a web server asks for with a slash), or the first page.
  setting deploy.verify live_paths '["/", "/about", "/help/", "/help", "/some/page", "/docs/tool.skill"]'
  deploy
  [ "$status" -eq 0 ]
  site_is A
  [ -e "$WEB/_app/immutable/old.js" ] # which is not ours to delete, and no news: old scripts need nothing
  [ "$(cat "$STATE/beside.txt")" = _app/immutable/old.js ]
  [ "$(marker)" = "$(sha A)" ]
  [ "$(events_json | jq -r 'select(.event == "deploy.end") | "\(.status) \(.sha)"')" = "ok $(sha A)" ]
  [ "$(notified)" -eq 0 ]
  nothing_left_behind

  deploy --timer
  [ "$status" -eq 0 ]
  quiet
  deploy
  says "is live"
  [ "$(runs_of 'run build')" -eq 1 ]

  commit B
  umask 077 # the web server must be able to read the files whatever this is
  deploy --timer
  [ "$status" -eq 0 ]
  site_is B
  [ "$(marker)" = "$(sha B)" ]
  [ -e "$WEB/_app/immutable/entry/app.A.js" ]
  [ -z "$(find "$WEB" -type f ! -perm -044)" ]
  [ -z "$(find "$WEB" -type d ! -perm -055)" ]
}

@test "the branch and state of the checkout do not matter" {
  quick
  site_is A
  git -C "$P" checkout -q -b half-done
  echo "work in progress" >"$P/README.md"
  echo "new" >"$P/untracked"
  git -C "$P" add README.md
  # Repository hooks must not run for a deploy.
  printf '#!/bin/sh\ntouch "%s/hook ran"\nexit 1\n' "$BATS_TEST_TMPDIR" >"$P/.git/hooks/post-checkout"
  chmod +x "$P/.git/hooks/post-checkout"
  git -C "$P" status --porcelain >"$BATS_TEST_TMPDIR/before"
  commit B
  # Called from a git hook or alias, git's own variables point at the checkout.
  GIT_DIR="$P/.git" GIT_INDEX_FILE="$P/.git/index" quick --timer
  [ "$status" -eq 0 ]
  site_is B
  git -C "$P" status --porcelain | diff "$BATS_TEST_TMPDIR/before" -
  [ "$(git -C "$P" symbolic-ref --short HEAD)" = half-done ]
  [ ! -e "$BATS_TEST_TMPDIR/hook ran" ]
}

@test "a commit that is only in this checkout waits until it is on origin" {
  quick
  site_is A
  git -C "$P" pull -q origin main
  echo B >"$P/release"
  git -C "$P" commit -qam B
  quick
  says "is live"
  site_is A
  commit C # both sides moved on
  quick --timer
  [ "$status" -eq 0 ]
  site_is C
}

@test "a rewritten remote is refused until a person names the commit" {
  commit B
  quick
  site_is B
  git -C "$AUTHOR" reset -q --hard HEAD~1
  commit C fail-test
  quick --timer
  [ "$status" -eq 1 ]
  says "--ref $(sha C)"
  site_is B
  quick --timer
  [ "$(notified)" -eq 1 ]
  quick --ref "$(sha C)"
  [ "$status" -eq 1 ]
  [[ "$output" != *"once more"* ]] # the timer does not try it
  commit D
  quick --ref "$(sha D)"
  [ "$status" -eq 0 ]
  site_is D
}

@test "files go out in order: hashed, other, pages, service worker, stamp; the check sees the site after deleting" {
  quick
  commit B
  DEPLOY_TRACE="$BATS_TEST_TMPDIR/trace" quick
  site_is B
  python3 - "$BATS_TEST_TMPDIR/trace" "$WEB/" <<'PY'
import sys
web = sys.argv[2]
def rank(name):
    if name == "version.json": return 4
    if name == "service-worker.js": return 3
    if name.startswith("_app/immutable/"): return 0
    return 2 if name.endswith(".html") else 1
steps = []
for line in open(sys.argv[1]).read().splitlines():
    event, _, path = line.partition(" ")
    if event == "socket.connect":
        steps.append("ask")
    elif path.startswith(web) and "/.shipyard" not in path:
        steps.append(rank(path[len(web):]) if event == "os.rename" else "delete")
puts = [step for step in steps if isinstance(step, int)]
assert puts == sorted(puts) and set(puts) == {0, 1, 2, 3, 4}, steps
stamped = steps.index(4)
assert "delete" in steps[stamped:] and "ask" not in steps[stamped:steps.index("delete", stamped)], steps
assert "delete" not in steps[steps.index("ask", stamped):], steps
PY
}

@test "files that a release leaves as they are get a new date too, because a browser goes by it" {
  quick
  echo "by hand" >"$WEB/mine.txt"
  fixture_set_mtime_ago $((60 * 86400)) "$WEB"/{favicon.ico,mine.txt,_app/immutable/chunks/shared.js}
  commit B
  quick
  [ -n "$(find "$WEB/favicon.ico" -mmin -5)" ]
  # The name of a hashed file changes with its content, and the third one is not ours.
  [ -z "$(find "$WEB"/{mine.txt,_app/immutable/chunks/shared.js} -mmin -5)" ]
}

@test "files that no release brought stay, and the owner hears of each place once" {
  mkdir -p "$WEB/.well-known" "$WEB/uploads"
  mkdir -m 000 "$WEB/private" # a folder that nobody here can read is not ours either
  echo "<!doctype html>old" >"$WEB/index.html"
  echo '{"api": "https://api.example.com"}' >"$WEB/config.json"
  echo "proof" >"$WEB/.well-known/assetlinks.json"
  quick
  [ "$status" -eq 0 ]
  [ "$(notified)" -eq 1 ]
  notify_log | grep -q "\.well-known/assetlinks.json, config.json"
  for word in B C; do
    echo photo >"$WEB/uploads/$word.jpg" # another program goes on putting files there
    commit "$word"
    quick
    [ "$status" -eq 0 ]
  done
  [ "$(notified)" -eq 2 ]
  notify_log | grep -q "does not: uploads/B.jpg, " # what is new comes first
  [ -s "$WEB/config.json" ]
  [ -s "$WEB/uploads/B.jpg" ]
  [ ! -e "$WEB/only in A.txt" ] # which a release did bring
  rm "$WEB/config.json" # as the message advised. One place less is no news
  commit D
  quick
  echo "by hand" >"$WEB/only in E.txt"
  commit E
  quick
  [ "$(notified)" -eq 2 ]
  # The list names nothing that is live, so that somebody may delete all of it.
  [ "$(cat "$STATE/beside.txt")" = "$(printf '%s\n' .well-known/assetlinks.json uploads/B.jpg uploads/C.jpg)" ]
  quick --rollback
  grep -qx "only in E.txt" "$STATE/beside.txt"
  rm -r "$WEB/.well-known" "$WEB/uploads" "$WEB/only in E.txt"
  rmdir "$WEB/private"
  site_is D
}

@test "taking a deploy back restores what people had put in the place of its files, and nothing else" {
  local older; older="$(git -C "$AUTHOR" rev-list --max-parents=0 HEAD)"
  echo "$older" >"$P/.git/BOX_FRONTEND_DEPLOYED_SHA" # by the deployer before this one
  mkdir "$WEB/data"
  echo "<!doctype html>old" >"$WEB/index.html"
  echo "by hand" >"$WEB/favicon.ico" # every release has one too
  echo "one comment" >"$WEB/data/comments.txt"
  echo "a password" >"$WEB/.htpasswd"
  mkdir "$WEB/docs"
  echo "private" >"$WEB/docs/env.txt"
  chmod 640 "$WEB/favicon.ico"
  chgrp "$(id -G | tr ' ' '\n' | tail -1)" "$WEB/favicon.ico" # as for a web server that reads it through its group
  chmod 600 "$WEB/.htpasswd"
  local owner; owner="$(ls -ln "$WEB/favicon.ico" | cut -d' ' -f1-4)"
  quick
  [ "$status" -eq 0 ]
  [[ "$(notify_log)" != *"Something other"* ]]
  echo "two comments" >"$WEB/data/comments.txt" # by another program
  setting deploy.verify live_404 '["/docs/env.txt"]' # must not come back
  quick --rollback
  [ "$status" -eq 0 ]
  says "serves what was there before the first deploy"
  [ ! -e "$WEB/docs" ]
  [ "$(ls -ln "$WEB/favicon.ico" | cut -d' ' -f1-4)" = "$owner" ]
  [ ! -s "$STATE/beside.txt" ] # all of it is live now
  [ "$(cat "$WEB/index.html" "$WEB/favicon.ico" "$WEB/data/comments.txt")" = "$(printf '%s\n' \
    "<!doctype html>old" "by hand" "two comments")" ]
  [ "$(find "$WEB" -type f -perm 640)" = "$WEB/favicon.ico" ]
  [ "$(find "$WEB" -type f -perm 600)" = "$WEB/.htpasswd" ]
  [ ! -e "$WEB/about.html" ]
  [ "$(marker)" = "$older" ]
  # The next one that fails goes back to what is there now, also to what came while it was built.
  echo "<!doctype html>newer" >"$WEB/index.html"
  setting deploy.verify live_404 '[]'
  setting deploy.verify smoke true
  setting deploy.verify smoke_cmd "'echo later >\"$WEB/about.html\"'"
  commit B
  misbehave '{"path": "/service-worker.js", "mode": "404"}'
  quick
  [ "$status" -eq 1 ]
  says "serves what was there before the first deploy again, and that is confirmed"
  [ "$(cat "$WEB/index.html" "$WEB/about.html")" = "$(printf '%s\n' "<!doctype html>newer" later)" ]
  misbehave ""
  quick
  [ "$status" -eq 0 ]
}

@test "the site from before the first deploy comes back as it was, days later and after the same commit went out twice" {
  cp -a "$BUILDS/A/." "$WEB" # by an older deployer
  echo "// of the last build" >"$WEB/_app/immutable/chunks/shared.js"
  chmod 604 "$WEB/index.html"
  echo "compressed" >"$WEB/index.html.gz"
  cp -a "$WEB" "$BATS_TEST_TMPDIR/first"
  quick
  echo "compressed since then" >"$WEB/index.html.gz"
  quick --ref "$(sha A)"
  commit B
  quick
  quick --rollback
  fixture_set_mtime_ago $((15 * 86400)) "$STATE"/past/*.json
  quick --rollback
  says "serves what was there before the first deploy"
  says "would bring back what this takes out"
  diff -r "$BATS_TEST_TMPDIR/first" "$WEB"
  [ "$(find "$WEB" -perm 604)" = "$WEB/index.html" ]
}

@test "a link where a release needs a folder stops the deploy, and a dry run says so before" {
  mkdir "$BOX/disk"
  quick
  ln -s "$BOX/disk" "$WEB/songs"
  commit B odd-songs
  for option in --dry-run ""; do
    quick $option
    [ "$status" -eq 1 ]
    says "songs is in the way"
  done
  rm "$WEB/songs"
  site_is A
  quick --retry
  site_is B
}

@test "a web root that something else has changed is reported" {
  quick
  echo "<!doctype html>from another deploy script" >"$WEB/index.html"
  echo "edited on the server" >"$WEB/only in A.txt"
  commit B
  quick --timer
  [ "$status" -eq 0 ]
  [ "$(notified)" -eq 2 ]
  notify_log | grep -q "Something other than this script has changed .*: index.html, only in A.txt"
  [ "$(cat "$WEB/only in A.txt")" = "edited on the server" ] # nobody else has a copy
  notify_log | grep -q "files that the live release does not: only in A.txt"
  rm "$WEB/only in A.txt"
  site_is B
  # A link to a file with the same content is not the release's file.
  mv "$WEB/favicon.ico" "$BOX/icon"
  ln -s "$BOX/icon" "$WEB/favicon.ico"
  # An older deploy timer that is still on does this every time.
  echo "<!doctype html>from another deploy script" >"$WEB/about.html"
  commit C
  quick --timer
  site_is C
  [ ! -L "$WEB/favicon.ico" ]
  [ "$(notify_log | grep -c "Something other than this script")" -eq 1 ]
}

# --- builds that must not go out -------------------------------------------

@test "a partial or unsafe build is refused before the site is touched" {
  quick
  site_is A
  commit B odd-missing-chunk
  refused "_app/immutable/chunks/page.B.js"
  commit C odd-link
  refused "link.txt"
  commit I odd-lost-file # its service worker would not install
  refused "_app/immutable/chunks/gone.js"
  commit D fail-build
  refused "the build of D broke"
  echo "lock two" >"$AUTHOR/package-lock.json"
  commit E fail-install
  refused "left-pad"
  setting deploy.verify hashed_dir '"assets"'
  commit F
  refused "hashed_dir"
  setting deploy.verify hashed_dir '"_app/immutable"'
  # Never part of a site, whatever the settings say.
  commit G odd-secret
  refused "/.env"
  commit J odd-git
  refused "/copy/.git/config"
  setting deploy.verify live_404 '["/private"]'
  commit K odd-folder
  refused "/private/keys.txt"
  commit L odd-stats
  refused "/stats/script.js"
  commit H odd-guide # which only shows and comments out what a page could load
  quick
  says "serves $(short H)"
  setting deploy.verify allow_missing '["/stats/s*.js", "/stats/[id].js"]' # another program answers there
  commit M odd-stats
  quick
  says "serves $(short M)"
}

@test "a file that live_paths names must be in the build, while a page may be one that only the app knows" {
  setting deploy.verify live_paths '["/song.mp3", "/docs/v1.2", "/docs/v2.0", "/version.json", "/some/page"]'
  also song.mp3 la
  also docs/v1.2.html "<!doctype html>a page with a dot in its address"
  also docs/v2.0/index.html "<!doctype html>a folder with a dot in its name"
  commit B
  quick
  [ "$status" -eq 0 ]
  site_is B
  rm "$AUTHOR/public/song.mp3"
  commit C
  quick
  [ "$status" -eq 1 ]
  says "the build has no /song.mp3, which [deploy.verify] live_paths names. With a dot in its last part"
  says "Log: $STATE/failed.log" # in which the build may say why
  site_is B
}

@test "a build without a folder of hashed files goes out when hashed_dir is empty, and its old scripts go" {
  quick
  commit B odd-plain
  refused "hashed_dir"
  setting deploy.verify hashed_dir '""'
  quick
  says "serves $(short B)"
  [ ! -e "$WEB/_app" ]
  for word in C D E; do
    commit "$word" odd-root
    quick
  done
  site_is E
  [ "$(ls "$WEB"/chunk-*.js | wc -l)" -eq 14 ]
  [ "$(notified)" -eq 2 ] # both about B
}

@test "a page may name its files as <base> says" {
  commit B odd-base
  quick
  site_is B
}

@test "submodules are in the build, and so is what a sparse checkout leaves out" {
  git init -q "$BOX/articles"
  echo "an article" >"$BOX/articles/one"
  git -C "$BOX/articles" add one
  git -C "$BOX/articles" commit -q -m one
  git -C "$AUTHOR" -c protocol.file.allow=always submodule --quiet add "$BOX/articles" articles
  mkdir "$AUTHOR/photos"
  echo "a photo" >"$AUTHOR/photos/one"
  commit B
  git config --global protocol.file.allow always
  git -C "$P" sparse-checkout set --no-cone '/*' '!/photos/'
  quick
  [ "$status" -eq 0 ]
  [ "$(cat "$WEB/docs/parts.txt")" = "$(printf 'an article\na photo')" ]
  nothing_left_behind
  # Its repository moves. Nothing remembers the old address, and git does not ask there on its own.
  [ -z "$(git -C "$P" config --get-regexp '^submodule\.')" ]
  git clone -q --recurse-submodules "$BOX/origin.git" "$BOX/home/other"
  git config --global submodule.recurse true
  git -C "$P" submodule --quiet update --init
  git -C "$P" submodule --quiet deinit --force articles
  mv "$BOX/articles" "$BOX/moved"
  git -C "$AUTHOR" -c protocol.file.allow=always submodule --quiet set-url articles "$BOX/moved"
  commit C
  quick
  [ "$status" -eq 0 ]
}

@test "a build is whole before it goes out: its helpers may finish, and one that does not end is an error" {
  quick
  commit C odd-endless-helper
  quick
  [ "$status" -eq 1 ]
  says "still running"
  site_is A
  commit D odd-helper
  quick
  says "serves $(short D)"
  [ "$(cat "$WEB/song.txt")" = song ]
}

# --- the smoke check -------------------------------------------------------

@test "smoke_cmd gets the staged release on its own port, and can stop the deploy" {
  quick
  cat >"$BATS_TEST_TMPDIR/smoke.sh" <<'SH'
python3 -c 'import sys, urllib.request as u; print(u.urlopen(sys.argv[1]).read().decode())' \
  "http://127.0.0.1:$DEPLOY_PORT/some/page" >"$1/seen"
echo "$DEPLOY_SHA $DEPLOY_PREV_SHA" >"$1/shas"
[ -s "$DEPLOY_OUT_DIR/index.html" ] && [ ! -e fail-smoke ]
SH
  setting deploy.verify smoke_cmd "'bash \"$BATS_TEST_TMPDIR/smoke.sh\" \"$BATS_TEST_TMPDIR\"'"
  commit B fail-smoke
  refused "smoke"
  grep -q "index of B" "$BATS_TEST_TMPDIR/seen"
  [ "$(cat "$BATS_TEST_TMPDIR/shas")" = "$(sha B) $(sha A)" ]
  commit C
  quick
  site_is C
}

@test "the staged release gives a part of a file, which a player needs to jump within a recording" {
  cat >"$BATS_TEST_TMPDIR/smoke.py" <<'PY'
import sys, urllib.error, urllib.request
for part in ("1-2", "4-4", "3-", "-2", "-9", "0-99", "5-", f"{10 ** 20}-", "2-1", "-", "0-1,3-4"):
    try:
        answer = urllib.request.urlopen(urllib.request.Request(sys.argv[1], headers={"Range": f"bytes={part}"}))
    except urllib.error.HTTPError as error:
        answer = error
    print(part, answer.status, answer.headers["Content-Range"], answer.headers["Content-Length"], answer.read())
try:
    urllib.request.urlopen(urllib.request.Request(sys.argv[1] + ".mp3", headers={"Range": "bytes=0-"}))
except urllib.error.HTTPError as error:
    print("no such file", error.status)
PY
  setting deploy.verify smoke_cmd \
    "'python3 \"$BATS_TEST_TMPDIR/smoke.py\" http://127.0.0.1:\$DEPLOY_PORT/favicon.ico >\"$BATS_TEST_TMPDIR/parts\"'"
  quick
  site_is A
  [[ "$output" != *Traceback* ]]
  diff - "$BATS_TEST_TMPDIR/parts" <<'TXT'
1-2 206 bytes 1-2/5 2 b'co'
4-4 206 bytes 4-4/5 1 b'\n'
3- 206 bytes 3-4/5 2 b'n\n'
-2 206 bytes 3-4/5 2 b'n\n'
-9 206 bytes 0-4/5 5 b'icon\n'
0-99 206 bytes 0-4/5 5 b'icon\n'
5- 416 bytes */5 0 b''
100000000000000000000- 416 bytes */5 0 b''
2-1 200 None 5 b'icon\n'
- 200 None 5 b'icon\n'
0-1,3-4 200 None 5 b'icon\n'
no such file 404
TXT
  # A player that has enough hangs up, which is no error to report.
  cat >"$BATS_TEST_TMPDIR/smoke.py" <<'PY'
import socket, sys
for part in (b"", b"Range: bytes=0-\r\n"):
    with socket.create_connection(("127.0.0.1", int(sys.argv[1].split(":")[2].split("/")[0]))) as player:
        player.sendall(b"GET /song.mp3 HTTP/1.1\r\nHost: x\r\n" + part + b"\r\n")
        assert b" 20" in player.recv(20)
PY
  commit B odd-long
  quick
  [ "$status" -eq 0 ]
  [[ "$output" != *Traceback* ]]
}

@test "no browser and no smoke_cmd: refused until the config says smoke = false" {
  setting deploy.verify smoke true
  make_stub_script node 'if [ "$1" = --version ]; then echo v20.1.0; else exit 3; fi'
  quick
  [ "$status" -eq 1 ]
  says "smoke = false"
  [ -z "$(ls -A "$WEB")" ]
}

@test "a site whose live pages fail the built-in smoke check too is not judged by it, and that is said once" {
  setting deploy.verify smoke true
  make_stub_script node 'echo "/: the map needs its server"; exit 1'
  quick
  [ "$status" -eq 1 ] # nothing is live yet to compare with
  says "the map needs its server"
  setting deploy.verify smoke false
  quick --retry
  site_is A
  setting deploy.verify smoke true
  for word in B C; do
    commit "$word"
    quick
    [ "$status" -eq 0 ]
    site_is "$word"
  done
  [ "$(notify_log | grep -c "cannot judge")" -eq 1 ]
}

# --- the live site ---------------------------------------------------------

rolls_back() { # <what the server does while B is live>
  quick
  commit B
  misbehave "$(jq -cn --arg b "$(sha B)" "$1 + {while: \$b}")"
  quick --timer
  [ "$status" -eq 1 ]
  site_is A
  [ "$(marker)" = "$(sha A)" ]
  [ "$(events_json | jq -r 'select(.event == "deploy.end") | .status' | tail -1)" = rolled_back ]
  notify_log | grep -q "serves $(short A) again, and that is confirmed"
  nothing_left_behind
}

@test "a commit that works at the second try: the owner, who heard of the first, hears of that too" {
  rolls_back '{path: "/version.json", mode: "stale"}'
  misbehave ""
  quick --timer
  site_is B
  [ "$(notified)" -eq 2 ]
  notify_log | grep -q "It did work in the end: .* serves $(short B)"
  # What the first try had left in the web root was the release's own: it goes two weeks after the release does.
  fixture_set_mtime_ago $((15 * 86400)) "$STATE"/past/*.json
  quick --rollback
  site_is A
  [ -e "$WEB/_app/immutable/entry/app.B.js" ]
  fixture_set_mtime_ago $((15 * 86400)) "$STATE"/past/*.json
  commit C
  quick
  [ ! -e "$WEB/_app/immutable/entry/app.B.js" ]
}

@test "a live site that serves something else gets the previous release back: old scripts" {
  rolls_back '{path: "/_app/immutable/entry/app.B.js", mode: "stale"}'
}

@test "a live site that serves something else gets the previous release back: an old stamp" {
  rolls_back '{path: "/version.json", mode: "stale"}'
}

@test "a live site that serves something else gets the previous release back: a missing page" {
  setting deploy.verify live_paths '["/", "/about"]'
  rolls_back '{path: "/about", mode: "404"}'
}

@test "a live site that serves something else gets the previous release back: the first page in place of a file" {
  setting deploy.verify live_paths '["/docs/tool.skill"]' # as from a web server with a list of the kinds it knows
  rolls_back '{path: "/docs/tool.skill", mode: "shell"}'
}

@test "a live site that serves something else gets the previous release back: no answer at all" {
  rolls_back '{path: "/", mode: "hang"}'
}

@test "a web server that shows the new release a moment later is waited for" {
  quick
  commit B
  local new; new="$(sha B)"
  misbehave "$(jq -cn --arg b "$new" '{path: "/", mode: "stale", while: $b}')"
  (for _ in $(seq 600); do grep -q "$new" "$WEB/version.json" && break; sleep 0.1; done
    sleep 0.5; : >"$CONTROL") >/dev/null 3>&- &
  deploy
  [ "$status" -eq 0 ]
  site_is B
}

@test "a page address works with and without a slash at the end, whichever the web server wants" {
  setting deploy.verify live_paths '["/", "/about/", "/help"]'
  quick
  site_is A
  misbehave '{"path": "/*", "mode": "no slash"}'
  setting deploy.verify live_paths '["/", "/about", "/help", "/help/"]'
  commit B
  quick
  [ "$status" -eq 0 ]
  misbehave '{"path": "/about", "mode": "shell"}' # which then shows this page
  commit C
  quick
  [ "$status" -eq 0 ]
  misbehave ""
  site_is C
}

@test "a long recording in live_paths is no trouble, in however small pieces it comes" {
  setting deploy.verify live_paths '["/song.mp3"]'
  misbehave '{"path": "/song.mp3", "mode": "crumbs"}'
  commit B odd-long
  quick
  [ "$status" -eq 0 ]
  site_is B
}

@test "live_404 accepts the page that a web server has for every address it does not know" {
  setting deploy.verify live_404 '["/.env"]'
  misbehave '{"path": "/*", "mode": "fallback"}'
  quick
  [ "$status" -eq 0 ]
  site_is A
}

@test "a web root that refuses a file halfway gets the previous release back" {
  [ "$(id -u)" -ne 0 ] || skip "root may write everywhere"
  quick
  echo "lock two" >"$AUTHOR/package-lock.json" # which changes docs/lock.txt in the build
  commit B
  chmod 555 "$WEB/docs"
  quick --timer
  chmod 755 "$WEB/docs"
  [ "$status" -eq 1 ]
  says "Permission denied"
  site_is A
  nothing_left_behind
}

@test "https: this machine's server is asked by name, whatever its certificate" {
  command -v openssl >/dev/null || skip "openssl is not installed"
  local cert="$BATS_TEST_TMPDIR/cert"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost -keyout "$cert.key" -out "$cert" 2>/dev/null
  cat "$cert.key" >>"$cert"
  stop_site
  start_site "$cert"
  setting deploy url "\"https://localhost:$PORT\""
  quick
  [ "$status" -eq 0 ]
  says "https://localhost:$PORT serves $(short A)"
}

@test "a release that nobody can confirm does not stop a newer commit or --retry" {
  quick
  commit B
  misbehave '{"path": "/_app/immutable/entry/*", "mode": "404"}' # so B fails, and A cannot be confirmed any more
  quick --timer
  [ "$status" -eq 1 ]
  says "may be broken"
  quick --timer
  [ "$status" -eq 1 ]
  says "app.B.js" # the reason, not a guess that the run was stopped
  [ "$(runs_of 'run build')" -eq 2 ] # B was tried and is not to blame, so it is not built again and again
  misbehave '{"path": "/_app/immutable/entry/app.A.js", "mode": "404"}'
  quick --retry
  [ "$status" -eq 0 ]
  site_is B
  [ "$(state .pending)" = null ]
  notify_log | grep -q "is repaired"
  commit C
  misbehave '{"path": "/_app/immutable/entry/*", "mode": "404"}'
  quick --timer
  says "may be broken"
  commit D
  misbehave '{"path": "/_app/immutable/entry/app.B.js", "mode": "404"}'
  quick --timer
  [ "$status" -eq 0 ]
  site_is D
}

@test "each new commit that fails on a site nobody can confirm is told, and none is called killed later" {
  quick
  misbehave '{"path": "/service-worker.js", "mode": "404"}'
  for word in B C; do
    commit "$word"
    quick --timer
    [ "$status" -eq 1 ]
    quick --timer
  done
  [ "$(notify_log | grep -c "may be broken")" -eq 2 ]
  [ "$(state .running)" = null ]
  # Killed while it published, and the web server is not back yet.
  jq --arg c "$(sha C)" '.running = $c' "$STATE/state.json" >"$STATE/new" && mv "$STATE/new" "$STATE/state.json"
  quick --retry
  [ "$status" -eq 1 ]
  [[ "$output" != *Traceback* ]]
  misbehave ""
  quick --timer
  site_is C
  [[ "$(notify_log)" != *"Was it killed"* ]]
}

@test "what somebody puts in the web root while nobody can confirm the site stays there" {
  quick
  commit B
  misbehave '{"path": "/service-worker.js", "mode": "404"}'
  quick --timer
  says "may be broken"
  echo "by hand" >"$WEB/only in B.txt" # a name that the failed release had too
  quick --timer
  [ "$(cat "$WEB/only in B.txt")" = "by hand" ]
}

@test "secrets paths: a leaked file goes with the release that drops it, and a server that answers stops the deploy" {
  mkdir -p "$WEB/attacker"
  echo "<!doctype html>old" >"$WEB/index.html"
  echo "password: x" >"$WEB/attacker/docker-compose.yml"
  mkdir "$WEB/backup" # empty, but a web server knows it
  mkdir -p "$WEB/old/deeper"
  echo "password: x" | gzip >"$WEB/.env.gz" # which a web server may send to those who ask for /.env
  setting deploy.verify live_404 '["/attacker", "/.env", "/backup", "/old"]'
  misbehave '{"path": "/.env", "mode": "stale"}'
  quick
  [ "$status" -eq 1 ]
  says "/.env"
  [ "$(runs_of 'run build')" -eq 0 ]
  misbehave '{"path": "/.env", "mode": "401"}' # it says no in its own way
  quick
  [ "$status" -eq 0 ]
  site_is A
  [ ! -e "$WEB/backup" ]
  [ ! -e "$WEB/old" ]
  [ ! -e "$WEB/.env.gz" ]
  # What is behind a link is not in the web root, not even an empty folder.
  mkdir -p "$BOX/disk/old/empty"
  ln -s "$BOX/disk" "$WEB/files"
  setting deploy.verify live_404 '["/files/old"]'
  commit B
  quick
  [ -d "$BOX/disk/old/empty" ]
}

# --- commits that fail, and other trouble ----------------------------------

@test "a red commit is tried twice and reported once; a new commit or --retry goes on" {
  quick
  commit B fail-test
  quick --timer
  [ "$status" -eq 1 ]
  [ "$(notified)" -eq 1 ]
  notify_log | grep -q "expected B to pass"
  notify_log | grep -q "Log: $STATE/failed.log"
  quick --timer
  [ "$status" -eq 1 ]
  for _ in 1 2 3; do
    quick --timer
    [ "$status" -eq 0 ]
    quiet
  done
  [ "$(runs_of test)" -eq 3 ]
  [ "$(notified)" -eq 1 ]
  quick
  [ "$status" -eq 1 ]
  says "--retry"
  quick --retry
  [ "$status" -eq 1 ]
  [ "$(runs_of test)" -eq 4 ]
  site_is A
  commit C
  quick --timer
  site_is C
}

@test "what the commands of a failed run printed is still there after the next one" {
  quick
  setting deploy.build test_cmd "'echo \"the whole story of \$DEPLOY_SHA\"; test -e \"$BATS_TEST_TMPDIR/fine\"'"
  commit B
  quick --timer
  [ "$status" -eq 1 ]
  notify_log | grep -q "Log: $STATE/failed.log"
  touch "$BATS_TEST_TMPDIR/fine"
  quick --timer
  site_is B
  grep -q "the whole story of $(sha B)" "$STATE/failed.log"
  [[ "$(head -1 "$STATE/failed.log")" == "$(sha B) of box, "* ]]
  commit C
  rm "$BATS_TEST_TMPDIR/fine"
  quick --dry-run # which records nothing
  [ "$status" -eq 1 ]
  says "Log: $STATE/deploy.log"
  ! grep -q "$(sha C)" "$STATE/failed.log" || false
  touch "$BATS_TEST_TMPDIR/fine"
  misbehave '{"path": "/_app/immutable/entry/*", "mode": "404"}'
  quick --timer
  says "may be broken"
  grep -q "the whole story of $(sha C)" "$STATE/failed.log"
  misbehave ""
  # Where no copy can be made, the message still comes, and names what there is.
  rm "$BATS_TEST_TMPDIR/fine" "$STATE/failed.log"
  mkdir "$STATE/failed.log"
  commit D
  quick --timer
  notify_log | grep -q "Log: $STATE/deploy.log"
  [ ! -e "$STATE/failed.log" ]
}

@test "a message that could not be sent waits for the next run" {
  quick
  commit B odd-zero-byte # which no command line can carry
  make_notify_stub_rc 1
  quick --timer
  quick --timer
  QUARTET_NOTIFY_CMD="" quick # by hand, in a shell that does not know it
  : >"$NOTIFY_LOG"
  make_notify_stub_rc 0
  quick --timer # B is on hold: there is nothing else to do
  [ "$(notified)" -eq 1 ]
  notify_log | grep -q "expected  *to pass"
  quick --timer
  [ "$(notified)" -eq 1 ]
  # What only the person in such a shell has read, the timer tells when it happens again.
  commit B2 fail-build
  QUARTET_NOTIFY_CMD="" quick
  says "the build of B2 broke"
  quick --timer
  [ "$(notified)" -eq 2 ]
  # The oldest goes out first, or the last word about a healthy site is an alarm.
  make_notify_stub_rc 1
  commit C
  misbehave '{"path": "/service-worker.js", "mode": "404"}'
  quick --timer
  misbehave ""
  quick --timer
  : >"$NOTIFY_LOG"
  make_notify_stub_rc 0
  quick --timer
  [[ "$(notify_log)" == *"may be broken"*"is repaired"*"It did work in the end"*"serves $(short C)"* ]]
}

@test "a timer without a notify command does not repeat itself every minute either" {
  export QUARTET_NOTIFY_CMD=""
  commit B
  quick
  git -C "$AUTHOR" reset -q --hard HEAD~1
  commit C # which needs --ref
  quick --timer
  [ "$status" -eq 1 ]
  quick --timer
  [ "$status" -eq 0 ]
  quiet
}

@test "a message that a service refuses keeps no other back, and one that takes long is sent once" {
  quick
  cat >"$NOTIFY_CMD" <<SH
#!/usr/bin/env bash
case "\$2" in *"expected B"*) exit 1 ;; esac
printf '%s|%s\n' "\$1" "\$2" >>"$NOTIFY_LOG"
sleep 20
SH
  commit B fail-test
  quick
  commit C fail-build
  for _ in 1 2; do quick; done
  [ "$(notified)" -eq 1 ]
  notify_log | grep -q "the build of C broke"
  [ "$(state '.unsent | length')" -eq 1 ]
}

@test "a message is no longer than the services that carry it allow" {
  setting deploy.build test_cmd "'for n in \$(seq 20); do printf %0250d 0; echo; done; echo the end; exit 1'"
  quick
  [ "$(notify_log | wc -c)" -lt 2000 ]
  notify_log | grep -q "the end"
}

@test "output that nobody reads any more does not count against a release" {
  quick
  commit B
  python3 "$FIX/drive.py" "$SCRIPT" --project "$P" | true
  site_is B
  [ "$(state '.tries | length')" -eq 0 ]
}

slow_run() { # start a run in the background; returns when its tests are running
  python3 "$FIX/drive.py" "$SCRIPT" --project "$P" --timer >/dev/null 2>&1 3>&- &
  RUN_PID=$!
  for _ in $(seq 1200); do [ -s "$NPM_LOG.slow" ] && return; sleep 0.05; done
  return 1
}

@test "a run that was killed while testing counts as an attempt and is reported once" {
  quick
  commit B slow-test
  for _ in 1 2; do
    slow_run
    kill -9 "$RUN_PID" "$(cat "$NPM_LOG.slow")"
    wait "$RUN_PID" 2>/dev/null || true
    rm "$NPM_LOG.slow"
  done
  quick --timer
  [ "$status" -eq 0 ]
  [ "$(notified)" -eq 1 ]
  notify_log | grep -q "stopped during its test step"
  notify_log | grep -q "Log: $STATE/failed.log"
  site_is A
  nothing_left_behind
  commit C slow-test
  slow_run
  kill -9 "$RUN_PID" "$(cat "$NPM_LOG.slow")"
  wait "$RUN_PID" 2>/dev/null || true
  quick --ref "$(sha A)"
  says "$(short C) of box is not live. The last run stopped during its test step"
  [[ "$output" != *"once more"* ]] # because it is on hold now
}

@test "a stop request during the tests ends them, clears up and leaves the site alone" {
  quick
  commit B slow-test
  slow_run
  kill -TERM "$RUN_PID"
  wait "$RUN_PID" || [ $? -eq 143 ]
  run kill -0 "$(cat "$NPM_LOG.slow")"
  [ "$status" -ne 0 ]
  site_is A
  nothing_left_behind
}

@test "a process that the tests left running is gone after the run" {
  commit B odd-server
  quick
  [ "$status" -eq 0 ]
  run kill -0 "$(cat "$NPM_LOG.server")"
  [ "$status" -ne 0 ]
}

@test "a fetch that hangs is given up; the timer waits, and says so once after ten runs" {
  quick
  commit B
  git -C "$P" remote set-url origin "$URL/repo.git"
  misbehave '{"path": "/repo.git*", "mode": "hang"}'
  export FETCH_SECONDS=1.5
  SECONDS=0
  quick --timer
  [ "$status" -eq 0 ]
  [ "$SECONDS" -lt 20 ]
  [ -z "$(pgrep -f "$URL/repo.git" || true)" ]
  quick
  [ "$status" -eq 1 ]
  says "fetch"
  [ "$(notified)" -eq 0 ]
  jq '.waiting.count = 9' "$STATE/state.json" >"$STATE/new" && mv "$STATE/new" "$STATE/state.json"
  quick --timer
  quick --timer
  [ "$(notified)" -eq 1 ]
  site_is A
  # The same when the message does not get out either: once it does, it is about something that is over.
  jq '.waiting.count = 9' "$STATE/state.json" >"$STATE/new" && mv "$STATE/new" "$STATE/state.json"
  make_notify_stub_rc 1
  quick --timer
  [ "$(state '.unsent | length')" -eq 1 ]
  make_notify_stub_rc 0
  : >"$NOTIFY_LOG"
  unset FETCH_SECONDS
  git -C "$P" remote set-url origin "$BOX/origin.git"
  quick --timer
  site_is B
  [ "$(state .waiting.count)" -eq 0 ]
  [ "$(notified)" -eq 0 ]
}

@test "a fetch that is stopped halfway leaves nothing in the repository, and shows no login" {
  quick
  for n in $(seq 120); do head -c 3000 /dev/urandom >"$AUTHOR/song $n"; done # enough for git to write a pack
  commit B
  # Not head: it would keep git's greeting to itself, and then git never starts to write.
  printf '#!/bin/sh\ngit-upload-pack "$@" | { dd bs=8192 count=20 status=none; sleep 20; }\n' >"$BATS_TEST_TMPDIR/slow"
  chmod +x "$BATS_TEST_TMPDIR/slow"
  git -C "$P" config remote.origin.uploadpack "$BATS_TEST_TMPDIR/slow"
  FETCH_SECONDS=1.5 quick
  [ "$status" -eq 1 ]
  says "not done after"
  [ -n "$(find "$P/.git/objects" -name 'tmp_*')" ]
  sleep 2 # until it is older than any fetch that could still be writing it
  git -C "$P" config --unset remote.origin.uploadpack
  FETCH_SECONDS=1.5 quick --dry-run
  [ "$status" -eq 0 ]
  [ -z "$(find "$P/.git/objects" -name 'tmp_*')" ]
  misbehave '{"path": "/repo.git*", "mode": "401"}'
  git -C "$P" remote set-url origin "http://my-token@127.0.0.1:$PORT/repo.git"
  printf '#!/bin/sh\ntouch "%s"\n' "$BATS_TEST_TMPDIR/asked" >"$BATS_TEST_TMPDIR/ask" # opens a window
  chmod +x "$BATS_TEST_TMPDIR/ask"
  git -C "$P" config core.askPass "$BATS_TEST_TMPDIR/ask"
  GIT_ASKPASS="$BATS_TEST_TMPDIR/ask" quick
  says "git fetch"
  [[ "$output" != *my-token* ]]
  [ ! -e "$BATS_TEST_TMPDIR/asked" ]
  # A newer ssh warns first, and what git says ends in advice that fits every trouble.
  printf '#!/bin/sh\nprintf "%%s\\n" "** WARNING: not post-quantum." "** Store now." "** See openssh.com" "%s" >&2; exit 255\n' \
    "ssh: connect to host example.com port 22: Connection refused" >"$BATS_TEST_TMPDIR/ssh"
  chmod +x "$BATS_TEST_TMPDIR/ssh"
  git -C "$P" config core.sshCommand "'$BATS_TEST_TMPDIR/ssh'"
  git -C "$P" remote set-url origin git@example.com:box.git
  quick
  says "Connection refused"
}

@test "a login in the address of origin is shown nowhere, whichever program prints it" {
  quick
  # Git over plain HTTP, from the web server that this test has anyway.
  ln -s "$BOX/origin.git" "$WEB/repo.git"
  printf '#!/bin/sh\nexec git update-server-info\n' >"$BOX/origin.git/hooks/post-update"
  chmod +x "$BOX/origin.git/hooks/post-update"
  git -C "$P" remote set-url origin "http://deploy:my-token@127.0.0.1:$PORT/repo.git" # leak-allow
  printf '[submodule "lib"]\n\tpath = lib\n\turl = ../lib.git\n' >"$AUTHOR/.gitmodules"
  git -C "$AUTHOR" update-index --add --cacheinfo "160000,$(sha A),lib"
  mkdir "$AUTHOR/lib"
  commit B
  quick --timer
  [ "$status" -eq 1 ]
  says "lib.git" # which is not there
  # The way git-lfs names the login when its server has trouble. A token may stand in place of the user name. And
  # git looks for the end of a password at the wrong place when that has an @ in it.
  git -C "$P" config filter.lfs.required true
  echo "*.mp3 filter=lfs" >"$AUTHOR/.gitattributes"
  echo song >"$AUTHOR/song.mp3"
  local login
  for login in deploy:my-token my-token my-token:x-oauth-basic; do
    git -C "$P" remote set-url origin "http://$login@127.0.0.1:$PORT/repo.git"
    git -C "$P" config filter.lfs.smudge "echo 'lfs: (*url.Userinfo=&{${login/:/ } true}) //a:b@my-token@host' >&2; exit 1"
    commit "C $login"
    quick --timer
    [ "$status" -eq 1 ]
    says "url.Userinfo=&{"
  done
  [ "$(notified)" -eq 4 ]
  run grep -r my-token "$NOTIFY_LOG" "$EVENTS_DIR" "$STATE/state.json"
  [ "$status" -eq 1 ]
}

@test "a web server that shows something else than the web root stops the deploy before the build" {
  quick
  commit B
  misbehave '{"path": "/", "mode": "stale"}' # as with a url or webroot that is another site's
  for option in "" --dry-run; do
    quick $option
    [ "$status" -eq 1 ]
    says "does not show"
  done
  misbehave '{"path": "/", "mode": "404"}'
  quick
  says "404"
  [ "$(runs_of 'run build')" -eq 1 ]
  misbehave ""
  quick
  site_is B
}

@test "a web server that is down stops the deploy before the build, and is not the commit's fault" {
  quick
  commit B
  stop_site
  quick --timer
  [ "$status" -eq 0 ]
  [ "$(runs_of 'run build')" -eq 1 ]
  [ "$(state '.tries | length')" -eq 0 ]
  quick
  [ "$status" -eq 1 ]
  says "no web server for 127.0.0.1 answers on this machine at port $PORT"
}

@test "timer, manual and rollback runs share one lock" {
  quick
  commit B slow-test
  slow_run
  quick --timer
  [ "$status" -eq 0 ]
  quiet
  for option in "" --rollback --retry --dry-run; do
    quick $option
    [ "$status" -eq 1 ]
    says "another run"
  done
  quick --status
  says "running   $(short B)"
  kill -TERM "$RUN_PID"
  wait "$RUN_PID" || [ $? -eq 143 ]
  site_is A
}

# --- by hand ---------------------------------------------------------------

@test "--rollback puts the previous release back, and the timer leaves it there until a new commit" {
  quick
  commit B
  quick
  site_is B
  quick --rollback
  [ "$status" -eq 0 ]
  site_is A
  [ "$(marker)" = "$(sha A)" ]
  quick --timer
  [ "$status" -eq 0 ]
  quiet
  site_is A
  quick --rollback # before A the web root was empty, and nobody wants that back
  [ "$status" -eq 1 ]
  says "no older release"
  site_is A
  commit C
  quick --timer
  site_is C
}

@test "a rollback that nobody could confirm is not forgotten when the next commit fails" {
  export ATTEMPTS=1
  quick
  commit B
  quick
  misbehave '{"path": "/_app/immutable/*", "mode": "404"}'
  quick --rollback
  [ "$status" -eq 1 ]
  says "may be broken"
  says "would bring back what this takes out"
  commit C
  quick --timer
  [ "$status" -eq 1 ]
  misbehave ""
  cp -r "$STATE" "$BATS_TEST_TMPDIR/state"
  quick --timer
  site_is A
  rm -r "$STATE"
  mv "$BATS_TEST_TMPDIR/state" "$STATE"
  quick --ref "$(sha B)" # which is not live any more
  site_is B
}

@test "--rollback always reaches another commit, and goes back one release at a time" {
  quick
  commit B
  quick
  rm "$WEB/version.json" # what an older deployer does, and --check asks for this repair:
  quick --ref "$(sha B)"
  site_is B
  quick --rollback
  [ "$status" -eq 0 ]
  site_is A
  quick --ref "$(sha B)"
  quick --ref "$(sha A)"
  site_is A
  quick --rollback
  site_is B
  [[ "$output" != *"next commit"* ]] # it would bring nothing back: B is the newest one
  quick --rollback
  site_is A
}

@test "--rollback goes past releases that show the same, as after commits that only change a note" {
  quick
  commit B odd-map
  quick
  for number in one two three; do
    note "note $number"
    quick --timer
    [ "$status" -eq 0 ]
  done
  [ "$(marker)" = "$(sha "note three")" ]
  quick --rollback
  [ "$status" -eq 0 ]
  site_is A
  says "would bring back what this takes out"
  # Only the maps of scripts and styles count for nothing.
  also levels/one.map "a good level"
  commit C
  quick
  also levels/one.map "a broken level"
  note "another level"
  quick
  [ "$(cat "$WEB/levels/one.map")" = "a broken level" ]
  quick --rollback
  site_is C
}

@test "--rollback after a run that was killed while it published leaves the release before it" {
  quick
  commit B
  misbehave "$(jq -cn --arg b "$(sha B)" '{path: "/version.json", mode: "hang", while: $b}')"
  python3 "$FIX/drive.py" "$SCRIPT" --project "$P" --timer >/dev/null 2>&1 3>&- &
  for _ in $(seq 1200); do grep -q "$(sha B)" "$WEB/version.json" && break; sleep 0.05; done
  kill -9 $!
  wait $! || true
  misbehave ""
  quick --rollback
  [ "$status" -eq 0 ]
  site_is A
  says "would bring back what this takes out"
  notify_log | grep -q "stopped during its verify step"
  [[ "$(notify_log)" != *"once more"* ]] # because it is on hold now
  quick --timer
  quiet
  site_is A
}

@test "a compressed copy of one release's page never comes back beside the page of another" {
  echo "<!doctype html>old" | tee "$WEB/index.html" | gzip >"$WEB/about.html.gz"
  quick
  [ ! -e "$WEB/about.html.gz" ]
  commit B
  quick
  gzip -k "$WEB/index.html" # as another program does. A web server may send this one instead
  quick --ref "$(sha B)"
  site_is B
  gzip -k "$WEB/only in B.txt"
  note "only a note"
  quick
  gzip -k "$WEB/only in B.txt"
  quick --rollback
  site_is A
  [ ! -e "$WEB/only in B.txt.gz" ]
  gzip -k "$WEB/only in A.txt"
  commit C
  quick
  site_is C
  [ ! -e "$WEB/only in A.txt.gz" ]
  # The first version of this script did set such a copy aside.
  gzip -c "$WEB/index.html" >"$(ls -d "$STATE"/releases/*"$(short C)"*/before)/index.html.gz"
  quick --rollback
  site_is A
  [ ! -e "$WEB/index.html.gz" ]
}

@test "a rollback that cannot work stops before it touches the site" {
  quick
  commit B
  quick
  mkdir "$WEB/only in A.txt" # where A has a file
  echo photo >"$WEB/only in A.txt/1.jpg"
  quick --rollback
  [ "$status" -eq 1 ]
  says "1.jpg is in the way"
  [ "$(cat "$WEB/only in A.txt/1.jpg")" = photo ]
  rm -r "$WEB/only in A.txt"
  echo "bit rot" >"$(ls -d "$STATE"/releases/*"$(short A)"*)/files/index.html"
  quick --rollback
  [ "$status" -eq 1 ]
  says "damaged"
  site_is B
  [ "$(state .pending)" = null ]
}

@test "a rollback stops where the older release has a file that somebody has put there since, as nobody has a copy" {
  also prices.txt "of B"
  commit B
  quick
  rm "$AUTHOR/public/prices.txt"
  commit C
  quick
  echo "by hand" >"$WEB/prices.txt"
  commit D
  quick
  quick --rollback # C has no such file, so nothing happens to it
  [ "$status" -eq 0 ]
  quick --rollback
  [ "$status" -eq 1 ]
  says "Nothing was changed: $WEB/prices.txt is not from a deploy"
  [ "$(cat "$WEB/prices.txt")" = "by hand" ]
  [ "$(jq -r .commit "$WEB/version.json")" = "$(sha C)" ]
  [ "$(state .pending)" = null ]
  ln -sf /nowhere "$WEB/prices.txt"
  quick --rollback
  [ "$status" -eq 1 ]
  says "$WEB/prices.txt is not from a deploy"
  rm "$WEB/prices.txt"
  quick --rollback
  site_is B
}

@test "a release that shows the same takes over what the one before it had set aside, and the older copy counts" {
  quick
  mkdir "$WEB/notes"
  echo first >"$WEB/notes/own.js.map"
  also notes/own.js.map "of a release"
  commit B
  quick
  rm "$AUTHOR/public/notes/own.js.map"
  note C
  quick
  mkdir -p "$WEB/notes"
  echo second | tee "$WEB/notes/own.js.map" >"$WEB/notes/other.js.map"
  also notes/own.js.map "of a release"
  also notes/other.js.map "of a release"
  note D
  quick
  quick --rollback
  [ "$(jq -r .commit "$WEB/version.json")" = "$(sha A)" ]
  [ "$(cat "$WEB/notes/own.js.map" "$WEB/notes/other.js.map")" = "$(printf 'first\nsecond')" ]
}

@test "a file that is renamed from Logo to logo stays on a disk that does not tell them apart" {
  also img/Logo.png picture
  commit B
  quick
  ln "$WEB/img/Logo.png" "$WEB/img/logo.png" # as if both names were one file
  rm "$AUTHOR/public/img/Logo.png"
  also img/logo.png picture
  commit C
  quick
  [ "$(cat "$WEB/img/Logo.png")" = picture ]
  [ "$(notified)" -eq 0 ] # nor is anybody told to delete it
  rm "$AUTHOR/public/img/logo.png"
  commit D
  quick
  [ ! -e "$WEB/img/logo.png" ]
}

@test "a damaged record or live copy is reported with what to do, and nothing is guessed" {
  quick
  local copy; copy="$(ls -d "$STATE"/releases/*"$(short A)"*)"
  cp "$copy/manifest.json" "$BATS_TEST_TMPDIR/manifest"
  echo '{"index' >"$copy/manifest.json"
  quick --check
  [ "$status" -eq 75 ]
  says "damaged"
  commit B
  quick
  [ "$status" -eq 1 ]
  says "move the folder"
  cp "$BATS_TEST_TMPDIR/manifest" "$copy/manifest.json"
  cp "$copy/files/about.html" "$BATS_TEST_TMPDIR/about"
  echo "bit rot" >"$copy/files/about.html" # the web root still has the right one, but a failed release needs this one
  quick
  [ "$status" -eq 1 ]
  says "about.html is damaged"
  says "move the folder"
  site_is A
  cp "$BATS_TEST_TMPDIR/about" "$copy/files/about.html"
  echo '{"releases": [' >"$STATE/state.json"
  for option in "" --timer --rollback --check --status; do
    quick $option
    [ "$status" -eq 2 ]
    says "move the folder"
  done
  [ "$(cat "$STATE/state.json")" = '{"releases": [' ]
  site_is A
}

@test "--rollback and --check do not need what only a build needs" {
  quick
  commit B
  quick
  setting deploy.build env_file '".env"' # there is none
  setting deploy.build env_allow '["PUBLIC_API"]'
  quick
  [ "$status" -eq 2 ]
  quick --check
  [ "$status" -eq 0 ]
  quick --rollback
  [ "$status" -eq 0 ]
  site_is A
}

@test "a timer left behind without a level, or below level 2, does not deploy; a person still can" {
  setting install level 1
  quick --timer
  [ "$status" -eq 3 ]
  says "[install] level is 1"
  fixture_replace_in_place "$P/.agents/config.toml" '^level = 1$' ''
  quick --timer
  [ "$status" -eq 3 ]
  says "[install] level is not set"
  [ ! -e "$NPM_LOG" ]
  quick
  [ "$status" -eq 0 ]
  site_is A
}

@test "--ref deploys an older commit and holds the branch where it is" {
  quick
  commit B
  quick
  commit C
  quick
  site_is C
  quick --ref "$(sha A)"
  [ "$status" -eq 0 ]
  site_is A
  quick --timer
  quiet
  site_is A
  quick --ref no-such-commit
  [ "$status" -eq 2 ]
  # Nothing but the newest commit is tried again by itself.
  setting deploy.build test_cmd '"false"'
  quick --ref "$(sha B)"
  [ "$status" -eq 1 ]
  says "The test step failed"
  [[ "$output" != *"once more"* && "$output" != *"--retry"* ]]
  setting deploy.build test_cmd '"npm test"'
  quick --retry
  site_is C
  setting deploy.build test_cmd '"false"'
  quick --ref "$(sha C)"
  [ "$status" -eq 1 ]
  says "$(short C) of box is live, but the run failed. The test step failed"
  [[ "$output" != *"once more"* ]]
  site_is C
}

@test "--ref with a commit of another branch leaves the branch in the checkout alone" {
  quick
  git -C "$P" checkout -q -b idea
  echo idea >"$P/release"
  git -C "$P" commit -q -am idea
  git -C "$P" checkout -q main
  quick --ref idea
  [ "$status" -eq 0 ]
  [ "$(git -C "$P" rev-parse main)" = "$(sha A)" ]
  quick --timer # which leaves it there
  [ "$status" -eq 0 ]
  quiet
}

@test "the owner's git settings and work are left alone" {
  git -C "$P" config merge.autoStash true
  git -C "$P" fetch -q origin main
  quick
  echo "half done" >"$P/release"
  local fetched; fetched="$(cat "$P/.git/FETCH_HEAD")"
  commit B
  quick
  site_is B
  [ "$(cat "$P/release")" = "half done" ]
  [ -z "$(git -C "$P" stash list)" ]
  [ "$(cat "$P/.git/FETCH_HEAD")" = "$fetched" ]
}

@test "--dry-run does everything up to publishing, and records and sends nothing" {
  quick
  commit F fail-test
  make_notify_stub_rc 1
  quick --timer # its message waits for the next run
  make_notify_stub_rc 0
  rm "$NOTIFY_LOG"
  commit B
  cp "$STATE/state.json" "$BATS_TEST_TMPDIR/before"
  quick --dry-run
  [ "$status" -eq 0 ]
  says "nothing was published"
  [ "$(runs_of 'run build')" -eq 2 ]
  site_is A
  nothing_left_behind
  commit C fail-test
  quick --dry-run
  [ "$status" -eq 1 ]
  diff "$BATS_TEST_TMPDIR/before" "$STATE/state.json"
  [ "$(notified)" -eq 0 ]
  quick --dry-run --rollback
  [ "$status" -eq 2 ]
}

@test "--status says what is live, on hold and kept" {
  quick --status
  [ "$status" -eq 0 ]
  says "nothing yet"
  quick
  commit B fail-test
  quick
  quick
  quick --status
  [ "$status" -eq 0 ]
  says "$(short A)"
  says "on hold"
  says "test"
}

# --- the drift check -------------------------------------------------------

@test "--check: 0 current or within the grace period, 1 drift with the reason, 75 cannot tell" {
  quick --check
  [ "$status" -eq 75 ]
  quick
  quick --check
  [ "$status" -eq 0 ]
  commit B fail-test
  quick --check
  [ "$status" -eq 0 ]
  says "grace"
  quick
  export GRACE=0
  cp "$STATE/state.json" "$BATS_TEST_TMPDIR/before"
  quick --check
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"$(short A)"*"$(short B)"* ]] # medic quotes the first line
  says "test"
  diff "$BATS_TEST_TMPDIR/before" "$STATE/state.json"
  misbehave '{"path": "/version.json", "mode": "401"}'
  quick --check
  [ "$status" -eq 1 ]
  says "it answers 401"
  misbehave '{"path": "/version.json", "mode": "hang"}'
  quick --check
  [ "$status" -eq 75 ]
  misbehave ""
  git -C "$P" remote set-url origin "$BOX/gone.git"
  quick --check
  [ "$status" -eq 75 ]
}

@test "--check notices a site that was changed behind the deploy's back" {
  quick
  cp -a "$WEB" "$BATS_TEST_TMPDIR/older"
  commit B
  quick
  cp -a "$BATS_TEST_TMPDIR/older/." "$WEB" # by an older deployer
  quick --check
  [ "$status" -eq 1 ]
  says "serves $(short A), although $(short B) was published"
  quick --ref "$(sha B)"
  quick --check
  [ "$status" -eq 0 ]
  echo "someone else's page" >"$WEB/index.html"
  quick --check
  [ "$status" -eq 1 ]
  rm "$WEB/version.json"
  quick --check
  [ "$status" -eq 1 ]
  says "version.json"
}

@test "the medic example works as its own comment says to register it" {
  local example="$QUARTET_ROOT/agents/medic/check-examples/frontend-deploy-drift.sh" cmd
  cmd="$(sed -n "s/^#   cmd *= '\(.*\)'$/\1/p" "$example")"
  [ -n "$cmd" ]
  quick
  cd "$P"
  export QUARTET_DIR="$QUARTET_ROOT"
  run bash -c "$cmd"
  echo "$output"
  [ "$status" -eq 0 ]
  rm "$WEB/version.json"
  run bash -c "$cmd"
  [ "$status" -eq 1 ]
}

# --- settings --------------------------------------------------------------

@test "only listed names leave the env file; a missing one is named, never shown" {
  printf '%s\n' 'export PUBLIC_API="https://api.example.com" # not the "old" one' \
    'SECRET_KEY=do-not-tell-anyone' 'SECRET_EMPTY=' 'PUBLIC_STAGE=1' >"$P/.env"
  setting deploy.build env_file '".env"'
  setting deploy.build env_allow '["PUBLIC_API", "SECRET_EMPTY"]'
  quick --timer
  [ "$status" -eq 2 ]
  says "SECRET_EMPTY"
  quick --timer
  [ "$(notified)" -eq 1 ]
  [ ! -e "$NPM_LOG" ]
  setting deploy.build env_allow '["PUBLIC_API", "PUBLIC_STAGE"]'
  quick
  [ "$status" -eq 0 ]
  [ "$(cat "$WEB/docs/env.txt")" = "api=https://api.example.com secret=none" ]
  run grep -rl do-not-tell-anyone "$STATE" "$EVENTS_DIR" "$SHIM_LOG"
  [ "$status" -eq 1 ]
  # A value that a tool prints does not reach the message either.
  setting deploy.build test_cmd "'echo 1 of 12 tests failed, calling \$PUBLIC_API; exit 1'"
  commit B
  quick
  [ "$status" -eq 1 ]
  notify_log | grep -q "1 of 12 tests failed, calling <PUBLIC_API>"
  run grep -rl api.example.com "$NOTIFY_LOG" "$EVENTS_DIR" "$STATE/state.json"
  [ "$status" -eq 1 ]
  # Not even when another listed value is a part of it.
  echo 'DATABASE_URL="postgres://shop:do-not-tell@db.example.com/shop"' >"$P/.env" # leak-allow
  echo 'DB_HOST=db.example.com' >>"$P/.env"
  setting deploy.build env_allow '["DB_HOST", "DATABASE_URL"]'
  setting deploy.build test_cmd "'echo cannot reach \$DATABASE_URL; exit 1'"
  commit C
  quick
  notify_log | grep -q "cannot reach <DATABASE_URL>"
  printf 'PUBLIC_KEY="-----BEGIN PUBLIC KEY-----\nMIIBIjANBg\n"\n' >"$P/.env"
  setting deploy.build env_allow '["PUBLIC_KEY"]'
  quick
  [ "$status" -eq 2 ]
  says "PUBLIC_KEY"
}

@test "a commit that brings [deploy] settings of its own is told where they count" {
  mkdir "$AUTHOR/.agents"
  echo 'project_name = "box"' >"$AUTHOR/.agents/config.toml"
  commit A1 fail-test # [deploy] is not committed yet, so there is nothing to compare
  quick
  [[ "$output" != *"settings differ"* ]]
  cp -r "$P/.agents" "$AUTHOR/"
  commit A2
  git -C "$P" clean -qfd .agents
  git -C "$P" pull -q
  quick
  site_is A2
  fixture_replace_in_place "$AUTHOR/.agents/config.toml" '^smoke = false$' \
    'smoke = false\nallow_missing = ["stats/*"]'
  commit B odd-stats
  quick
  [ "$status" -eq 1 ]
  says "Its [deploy] settings differ from those in $P"
  git -C "$P" pull -q
  quick --retry
  says "serves $(short B)"
  commit C fail-test
  quick
  [[ "$output" != *"settings differ"* ]]
  setting deploy.build test_cmd '"false"'
  quick --ref "$(sha A2)" # an older commit has older settings
  says "The test step failed"
  [[ "$output" != *"settings differ"* ]]
}

@test "a commit that goes live with other [deploy] settings than its own says so once" {
  cp -r "$P/.agents" "$AUTHOR/"
  commit A2
  git -C "$P" clean -qfd .agents
  git -C "$P" pull -q
  quick
  setting deploy.build test_cmd '"true"' # tried out in the checkout, and forgotten
  for word in B C; do
    commit "$word" fail-test
    quick --timer
    site_is "$word"
    [ "$(notified)" -eq 1 ]
  done
  notify_log | grep -q "$(short B) is live, but went out with the \[deploy\] settings in $P/.agents/config.toml"
  notify_log | grep -q "bring it up to date, then publish it again: --ref $(short B)"
  setting deploy.build test_cmd '"echo tried out"' # which is news again
  commit C2 fail-test
  quick --timer
  site_is C2
  [ "$(notified)" -eq 2 ]
  fixture_replace_in_place "$AUTHOR/.agents/config.toml" '^smoke = false$' 'smoke = false\nlive_404 = ["/old"]'
  commit D
  quick --timer # git leaves the file alone, because it has a change of the owner's
  site_is D
  [ "$(notified)" -eq 3 ]
  git -C "$P" checkout -q .agents/config.toml
  git -C "$P" pull -q
  commit E
  quick --timer
  site_is E
  [ "$(notified)" -eq 3 ]
  # A commit goes out before the checkout, which has the settings that count, moves up to it.
  fixture_replace_in_place "$AUTHOR/.agents/config.toml" '^smoke = false$' 'smoke = false\nlive_paths = ["/about"]'
  commit F
  quick --timer
  site_is F
  grep -q live_paths "$P/.agents/config.toml"
  [ "$(notified)" -eq 4 ]
  notify_log | tail -1 | grep -q "$(short F) is live, but went out with the \[deploy\] settings from before it"
  notify_log | tail -1 | grep -q "publish it again with them, if nothing newer is live: --ref $(short F)"
  quick --ref "$(short F)"
  [ "$status" -eq 0 ]
  says "$URL serves $(short F)"
  quick --ref "$(sha A2)" # an older commit has older settings
  site_is A2
  [ "$(notified)" -eq 4 ]
}

@test "settings that cannot work are refused with exit 2 and reported once" {
  bad() { # <expected text>
    quick --timer
    [ "$status" -eq 2 ]
    says "$1"
  }
  setting deploy.verify smok false
  bad "smok "
  bad "smok "
  [ "$(notified)" -eq 1 ]
  fixture_replace_in_place "$P/.agents/config.toml" '^smok .*\n' ''
  setting deploy.verify smoke '"no"'
  bad "smoke must be true or false"
  setting deploy.verify smoke false
  setting deploy url '"https://example.com/app"'
  bad "url"
  setting deploy url '"https://example.com:https"'
  bad "url"
  setting deploy url '"https://staging:do/not-tell@example.com"' # leak-allow
  bad "without a login"
  setting deploy url '"staging:do-not-tell@example.com"'
  bad "without a login"
  setting deploy url '["https://staging:do-not-tell@example.com"]' # leak-allow
  bad "must be text in quotes"
  run grep -r not-tell "$NOTIFY_LOG" "$HOME/.local"
  [ "$status" -eq 1 ]
  setting deploy url '"https://müller.example"'
  bad "xn--"
  setting deploy url "\"$URL\""
  setting deploy.build out_dir '"../elsewhere"'
  bad "out_dir"
  setting deploy.build out_dir '"build"'
  setting deploy.verify live_404 '["/"]' # it would delete the first page
  bad "live_404"
  setting deploy.verify live_404 '["/../elsewhere"]'
  bad "live_404"
  setting deploy.verify live_404 '[]'
  setting deploy webroot "\"$BOX/missing\""
  bad "does not exist"
  [ ! -e "$BOX/missing" ]
  ln -s "$WEB" "$BOX/link"
  setting deploy webroot "\"$BOX/link\""
  bad "link"
  setting deploy webroot "\"$BOX\""
  bad "contains"
  [ ! -e "$NPM_LOG" ]
}

@test "the table in docs/OPERATIONS.md has every setting and no other" {
  python3 - "$FIX" "$SCRIPT" "$QUARTET_ROOT/docs/OPERATIONS.md" <<'PY'
import re, sys
sys.path.insert(0, sys.argv[1])
import drive
section = open(sys.argv[3]).read().split("\n## Deploys\n")[1].split("\n## ")[0]
rows = [line.split(" | ")[0] for line in section.splitlines() if line.startswith("| ")][1:]
documented = {name for row in rows for name in re.findall(r"`(\w+)`", row)}
known = {key for table in drive.load(sys.argv[2]).SETTINGS.values() for key in table}
assert documented == known, documented ^ known
PY
}

@test "a web root that is not a site is refused before anything in it is deleted" {
  mkdir -p "$WEB/other-site"
  echo keep >"$WEB/other-site/index.html"
  quick
  [ "$status" -eq 2 ]
  says "index.html"
  [ "$(cat "$WEB/other-site/index.html")" = keep ]
  [ "$(find "$WEB" -type f | wc -l)" -eq 1 ]
  rm -r "$WEB/other-site"
  mkdir "$WEB/.git"
  quick
  [ "$status" -eq 2 ]
  rmdir "$WEB/.git"
  mkdir -p "$WEB/.well-known/acme-challenge" "$WEB/lost+found" # what an empty one may have
  quick
  [ "$status" -eq 0 ]
  site_is A
  mkdir "$BOX/second"
  setting deploy webroot "\"$BOX/second\""
  quick
  [ "$status" -eq 2 ]
  says "belong to the old one"
}

@test "a server that runs from the checkout gets the new code, and its restart is asked for, never done" {
  setting deploy.server paths '["server"]'
  setting deploy.server unit '"box-api.service"'
  make_stub systemctl 0
  quick
  mkdir -p "$AUTHOR/server"
  echo one >"$AUTHOR/server/api.py"
  commit B
  echo "my note" >>"$P/.agents/config.toml.notes"
  quick
  [ "$status" -eq 0 ]
  [ "$(cat "$P/server/api.py")" = one ]
  [ -s "$P/.agents/config.toml.notes" ]
  notify_log | grep -q "Now restart box-api.service"
  [ "$(stub_calls systemctl)" -eq 0 ]
  commit C
  quick
  [ "$(notified)" -eq 1 ]
  # Work in the way stays, and the message says what to do first.
  echo "half done" >"$P/server/api.py"
  echo two >"$AUTHOR/server/api.py"
  commit D
  quick
  site_is D
  [ "$(cat "$P/server/api.py")" = "half done" ]
  notify_log | grep -q "Now bring $P to that commit, then restart box-api.service"
  # The checkout does not go back by itself, so a restart alone would start the newer server again.
  git -C "$P" checkout -q server/api.py
  git -C "$P" pull -q origin main
  : >"$NOTIFY_LOG"
  quick --ref "$(sha B)"
  site_is B
  notify_log | grep -q "Now bring $P to that commit, then restart box-api.service"
  # Where git cannot say what has changed, the owner decides.
  rm -r "$STATE"
  printf '%040d\n' 7 >"$P/.git/BOX_FRONTEND_DEPLOYED_SHA" # an older deployer's, from a history that is gone
  quick --ref "$(sha D)"
  notify_log | grep -q "perhaps.*Now restart box-api.service"
}

@test "a run that is stopped right after it has published forgets neither the checkout nor the restart" {
  local git
  git="$(command -v git)"
  setting deploy.server paths '["server"]'
  quick
  commit F fail-test
  make_notify_stub_rc 1
  quick --timer # its message waits for the next run
  mkdir "$AUTHOR/server"
  echo one >"$AUTHOR/server/api.py"
  commit B
  make_stub_script git "case \"\$*\" in *'merge --ff-only'*) kill -TERM \$PPID; sleep 1 ;; esac; exec '$git' \"\$@\""
  quick --timer
  [ "$status" -eq 143 ]
  rm "$SHIM_BIN/git"
  make_notify_stub_rc 0
  quick --timer
  site_is B
  [ "$(git -C "$P" rev-parse HEAD)" = "$(sha B)" ]
  notify_log | grep -q "Now restart the server"
}

@test "a timer that cannot work at all says so once" {
  local config="$P/.agents/config.toml"
  quick
  commit B
  cp "$config" "$BATS_TEST_TMPDIR/config"
  cp "$STATE/state.json" "$BATS_TEST_TMPDIR/record"
  told_once() { # <exit code> <text>
    : >"$NOTIFY_LOG"
    for _ in 1 2; do
      quick --timer
      [ "$status" -eq "$1" ]
      says "$2"
    done
    [ "$(grep -c "deploy|The deploy timer cannot work" "$NOTIFY_LOG")" -eq 1 ]
    cp "$BATS_TEST_TMPDIR/config" "$config"
    cp "$BATS_TEST_TMPDIR/record" "$STATE/state.json"
  }
  echo "<<<<<<< HEAD" >>"$config"
  told_once 2 "config.toml"
  printf 'project_name = "box"\n' >"$config" # as on a branch from before
  told_once 3 "[deploy]"
  setting install level 9
  told_once 2 "level"
  echo '{"releases": [' >"$STATE/state.json"
  told_once 2 "move the folder"
  chmod 000 "$STATE/releases"
  told_once 1 "Permission denied"
  chmod 700 "$STATE/releases"
  # It works again, and the next trouble is news.
  quick --timer
  site_is B
  echo '{"releases": [' >"$STATE/state.json"
  : >"$NOTIFY_LOG"
  quick --timer
  [ "$(notified)" -eq 1 ]
  mv "$P" "$P moved"
  quick --timer
  [ "$status" -eq 2 ]
  notify_log | grep -q "there is no project folder $P\..* disable --now"
}

@test "a program that is not there is named with the PATH, and so is a Python that is too old" {
  setting deploy.build test_cmd '"no-such-program"'
  quick
  [ "$status" -eq 1 ]
  says "PATH=$SHIM_BIN"
  run python3 - "$SCRIPT" --project "$P" <<'PY'
import runpy, sys
sys.modules["tomllib"], sys.version_info = None, (3, 10, 0)  # as in Python 3.10
sys.argv.pop(0)
runpy.run_path(sys.argv[0], run_name="__main__")
PY
  echo "$output"
  [ "$status" -eq 2 ]
  says "Python 3.11"
}

@test "a timer on a full disk, or without git, says so once" {
  quick
  commit B fail-test
  make_notify_stub_rc 1
  quick --timer # and its message waits
  : >"$NOTIFY_LOG"
  # Under a limit of 0 only empty files can be written, under one of 1 KB no record: then the disk with the home folder
  # is full, but /tmp is on another. Whoever carries the message may write.
  printf '#!/usr/bin/env bash\nulimit -S -f unlimited\nprintf "%%s|%%s\\n" "$@" >>"%s"\n' "$NOTIFY_LOG" >"$NOTIFY_CMD"
  commit C
  for limit in 0 0 1 1; do
    run bash -c 'ulimit -S -f "$0"; exec python3 "$@"' "$limit" "$FIX/drive.py" "$SCRIPT" --project "$P" --timer
    [ "$status" -eq 1 ]
  done
  [ "$(notified)" -eq 1 ]
  notify_log | grep -q "timer cannot work"
  site_is A
  quick --timer
  site_is C
  [ "$(notified)" -eq 2 ]
  mkdir "$BATS_TEST_TMPDIR/tools"
  for tool in bash cat date dirname env jq mkdir python3; do
    ln -s "$(command -v "$tool")" "$BATS_TEST_TMPDIR/tools/$tool"
  done
  for _ in 1 2; do
    PATH="$BATS_TEST_TMPDIR/tools" quick --timer
    [ "$status" -eq 1 ]
    says "'git'"
  done
  [ "$(notified)" -eq 3 ]
}

@test "file names in no known encoding, and folders that a test has closed, are no trouble" {
  quick
  touch "$WEB/$(printf 'caf\351.txt')" 2>/dev/null || skip "this disk takes no such names"
  commit B odd-readonly
  PYTHONIOENCODING=utf-8:strict quick
  [ "$status" -eq 0 ]
  [ "$(notified)" -eq 1 ]
  nothing_left_behind
  [ "$(events_json | jq -r 'select(.event == "deploy.end") | .status' | tail -1)" = ok ]
}

@test "XDG_STATE_HOME does not split the lock and the record" {
  quick
  XDG_STATE_HOME="$BATS_TEST_TMPDIR/xdg" quick
  says "is live"
  [ ! -e "$BATS_TEST_TMPDIR/xdg" ]
}

# --- clearing up -----------------------------------------------------------

@test "old hashed files stay 14 days after their last kept release, hand-made ones for ever" {
  local scripts="$WEB/_app/immutable/entry"
  quick
  echo "by hand" >"$WEB/_app/immutable/guide.pdf"
  echo "// D 1" >"$WEB/_app/immutable/chunks/D-1.js" # just what D will bring, and take away again
  fixture_set_mtime_ago $((20 * 86400)) "$WEB/_app/immutable/guide.pdf" # as cp -p leaves it
  for word in B C D; do
    commit "$word"
    quick
  done
  [ "$(ls "$STATE/releases" | wc -l)" -eq 3 ]
  fixture_set_mtime_ago $((13 * 86400)) "$STATE"/past/*.json
  quick --rollback
  commit E
  quick
  [ -e "$scripts/app.A.js" ]
  [ -e "$scripts/app.D.js" ] # somebody may still have a page of the release that was taken back
  gzip -k "$scripts/app.A.js" "$scripts/app.B.js" "$WEB/_app/immutable/guide.pdf" # as another program does
  fixture_set_mtime_ago $((15 * 86400)) "$STATE"/past/*.json
  echo '{"_app' >"$STATE/past/damaged.json" # only a list of old files, so no reason to stop
  commit F
  quick
  [ ! -e "$scripts/app.A.js" ]
  [ ! -e "$scripts/app.D.js" ]
  [ ! -e "$scripts/app.A.js.gz" ]
  [ -e "$scripts/app.B.js" ] # it was in a kept release until just now
  [ "$(cat "$WEB/_app/immutable/guide.pdf")" = "by hand" ]
  [ -s "$WEB/_app/immutable/chunks/D-1.js" ]
  [ ! -e "$WEB/_app/immutable/chunks/D-2.js" ]
  [ "$(grep -v B.js.gz "$STATE/beside.txt")" = "$(printf '_app/immutable/%s\n' chunks/D-1.js guide.pdf guide.pdf.gz)" ]
  [ "$(notified)" -eq 0 ]
  site_is F
}

@test "a release that has lost a third of the site keeps the old files and says so" {
  setting notify signal_level '"actionable"'
  commit A2 odd-songs
  quick
  commit B
  quick
  says "serves $(short B)"
  [ "$(ls "$WEB/songs" | wc -l)" -eq 30 ]
  [ "$(notified)" -eq 1 ]
  notify_log | grep -q "songs/1.txt.* and 26 more"
  commit C
  quick
  [ "$(notified)" -eq 1 ]
  [ ! -e "$WEB/only in B.txt" ]
  [ "$(state '.told | has("beside")')" = true ]
  # A rollback takes out all that the newer release brought.
  rm -r "$WEB/songs" "$WEB/only in A2.txt"
  commit D odd-songs
  quick
  [ "$(ls "$WEB/songs" | wc -l)" -eq 30 ]
  [ "$(state '.told | has("beside")')" = false ] # settled, so the next one is news again
  quick --rollback
  site_is C
}
