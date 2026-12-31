#!/usr/bin/env bats
#
# deploy-smoke.bats: the built-in smoke check of kit/deploy/static-deploy.py. CI runs this file in its job with a
# browser. Elsewhere it is skipped when there is none, unless PLAYWRIGHT_MODULE_DIR has promised one.

setup() {
  # The sandbox gets a home folder of its own, and Playwright looks for its browsers in the real one.
  local cache="${XDG_CACHE_HOME:-$HOME/.cache}"
  [ "$(uname -s)" != Darwin ] || cache="$HOME/Library/Caches"
  export PLAYWRIGHT_BROWSERS_PATH="${PLAYWRIGHT_BROWSERS_PATH:-$cache/ms-playwright}"
  load helpers
  load fixtures/deploy/box
  deploy_setup
}
teardown() { deploy_teardown; }

@test "the built-in smoke check opens the staged release in a real browser" {
  rm "$SHIM_BIN/node"
  command -v node >/dev/null || skip "node is not installed"
  setting deploy.verify smoke true
  # A browser cannot open a download, whether its name tells or not.
  also .well-known/app-links "{}"
  commit A2
  setting deploy.verify live_paths '["/", "/about", "/docs/tool.skill", "/.well-known/app-links"]'
  quick
  if [[ "$output" == *"no browser"* && -z "${PLAYWRIGHT_MODULE_DIR:-}" ]]; then
    skip "no Playwright browser: set PLAYWRIGHT_MODULE_DIR or NODE_PATH"
  fi
  [ "$status" -eq 0 ]
  site_is A2
  export NEVER="$URL/never" # another site whose script does not come
  misbehave '{"path": "/never", "mode": "hang"}'
  commit B odd-never
  quick
  site_is B
  commit C odd-throw # every file is there, but a script fails when it runs
  quick
  [ "$status" -eq 1 ]
  says "boom"
  site_is B
  [ -s "$STATE/smoke.png" ]
  setting deploy.verify live_paths '["/docs/tool.skill"]' # no page in it: then the first page has to do
  quick --retry
  [ "$status" -eq 1 ]
  says "/: boom"
  also docs/new.skill "a download that the live site does not have yet"
  also docs/v1.2.html "<!doctype html><script>throw new Error('no such version')</script>"
  commit D odd-throw
  setting deploy.verify live_paths '["/docs/new.skill", "/about.html", "/docs/v1.2"]'
  quick
  [ "$status" -eq 1 ]
  says "/about.html: boom"
  commit E
  quick
  [ "$status" -eq 1 ]
  says "/docs/v1.2: no such version"
  site_is B
  also old.htm "<!doctype html><script>throw new Error('too old')</script>"
  commit F
  setting deploy.verify live_paths '["/old.htm"]'
  quick
  [ "$status" -eq 1 ]
  says "/old.htm: too old"
}
