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
  setting deploy.verify live_paths '["/", "/about"]'
  quick
  if [[ "$output" == *"no browser"* && -z "${PLAYWRIGHT_MODULE_DIR:-}" ]]; then
    skip "no Playwright browser: set PLAYWRIGHT_MODULE_DIR or NODE_PATH"
  fi
  [ "$status" -eq 0 ]
  site_is A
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
}
