#!/usr/bin/env bats
# tests/browser-kit.bats: the layout audit in kit/browser/.
#
# Every rule has a page in tests/fixtures/browser/ that shows that rule and
# nothing else. clean.html is the opposite: correct layout that simpler checks
# call broken. Both need a real browser. A developer machine without one skips
# those cases (without Node, all of them); with CI=true they fail. When
# Playwright is installed outside this repository's parent folders, point
# PLAYWRIGHT_MODULE_DIR at its node_modules.

setup_file() {
  export FIXTURES="$BATS_TEST_DIRNAME/fixtures/browser"
  export KIT="$BATS_TEST_DIRNAME/../kit/browser"
  export REPORT="$BATS_FILE_TMPDIR/report.json"
  export BROWSER_RC=0
  node "$FIXTURES/audit-fixtures.mjs" >"$REPORT" 2>"$REPORT.err" || BROWSER_RC=$?

  python3 -u -m http.server 0 --bind 127.0.0.1 --directory "$FIXTURES/site" \
    >"$BATS_FILE_TMPDIR/server" 2>&1 3>&- &
  echo $! >"$BATS_FILE_TMPDIR/server.pid"
  local try port=""
  for try in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    port="$(sed -n 's/.* port \([0-9]*\) .*/\1/p' "$BATS_FILE_TMPDIR/server")"
    [ -n "$port" ] && break
    sleep 0.25
  done
  [ -n "$port" ] || { cat "$BATS_FILE_TMPDIR/server"; return 1; }
  export BASE="http://127.0.0.1:$port"
}

teardown_file() { kill "$(cat "$BATS_FILE_TMPDIR/server.pid")"; }

setup() {
  [ "${CI:-}" = "true" ] || command -v node >/dev/null || skip "no browser: Node, which starts it, is not installed"
}

needs_browser() {
  case "$BROWSER_RC" in
    0) return 0 ;;
    3) [ "${CI:-}" = "true" ] || skip "no browser: $(cat "$REPORT.err")" ;;
  esac
  cat "$REPORT.err"
  return 1
}

# shows <page> <rules> [off]: the page reports exactly these rules, as shipped
# or with its own rule switched off.
shows() {
  jq -c --arg page "$1" '.[$page]' "$REPORT"
  [ "$(jq -r --arg page "$1" --arg run "${3:-found}" '.[$page][$run] | unique | join(" ")' "$REPORT")" = "$2" ]
}

# audit [args]: the runner on the small test site, at one size and theme.
audit() {
  run node "$KIT/layout-audit.mjs" --base "$BASE" --sizes 320x568 --themes light "$@"
  echo "$output"
}

config() { # <javascript object>: write it as a settings file, in a folder with a space
  mkdir -p "$BATS_TEST_TMPDIR/my app"
  CONFIG="$BATS_TEST_TMPDIR/my app/layout.mjs"
  printf 'export default %s;\n' "$1" >"$CONFIG"
}

# ---------------------------------------------------------------------------
# The rules
# ---------------------------------------------------------------------------

@test "every rule has a page that shows it" {
  needs_browser
  diff <(node --input-type=module -e 'const { RULES } = await import(process.argv[1]); console.log(Object.keys(RULES).sort().join("\n"))' "$KIT/audit.mjs") \
    <(jq -r '.[].rule // empty' "$REPORT" | sort -u)
}

@test "page-h-scroll: the page scrolls sideways" {
  needs_browser
  shows page-h-scroll--wide.html page-h-scroll
}

@test "page-h-scroll: the pane that holds the page scrolls sideways" {
  needs_browser
  shows page-h-scroll--shell.html page-h-scroll
}

@test "page-h-scroll: in a mobile context, where such a page moves every fixed box, it is the only finding" {
  needs_browser
  shows page-h-scroll--wide.html@mobile page-h-scroll
}

@test "page-h-scroll: a page with no viewport tag is drawn 980px wide on a phone" {
  needs_browser
  shows page-h-scroll--no-viewport.html page-h-scroll
}

@test "escape-x: a control runs off the edge of the window" {
  needs_browser
  shows escape-x--control.html escape-x
}

@test "escape-x: text is cut off where the page locks sideways scrolling" {
  needs_browser
  shows escape-x--text.html escape-x
}

@test "escape-fixed-y: a fixed sheet hangs below the fold" {
  needs_browser
  shows escape-fixed-y.html escape-fixed-y
}

@test "box-overflow: items too wide for the row that holds them" {
  needs_browser
  shows box-overflow--row.html box-overflow
}

@test "box-overflow: one long word, with no child elements" {
  needs_browser
  shows box-overflow--word.html box-overflow
}

@test "icon-squashed: an icon crushed by the text beside it" {
  needs_browser
  shows icon-squashed.html icon-squashed
}

@test "off-center-fixed: left 50% with nothing moving it back" {
  needs_browser
  shows off-center-fixed.html off-center-fixed
}

@test "covered: a fixed pill under the bottom bar" {
  needs_browser
  shows covered--pill.html covered
}

@test "covered: a last button that no scrolling brings clear of the bottom bar" {
  needs_browser
  shows covered--last-button.html covered
}

@test "covered: an overlay not marked as a dialog is one finding, not one for each control" {
  needs_browser
  shows covered--overlay.html covered
  [ "$(jq '.["covered--overlay.html"].findings | length' "$REPORT")" -eq 1 ]
}

@test "nested-scroll: a scrolling list inside a scrolling panel" {
  needs_browser
  shows nested-scroll.html nested-scroll
}

@test "scroller-escape: a hidden checkbox laid out far below its list" {
  needs_browser
  shows scroller-escape.html scroller-escape
}

@test "unreachable: a button below the edge of a card that does not scroll" {
  needs_browser
  shows unreachable--clipped.html unreachable
}

@test "unreachable: a button below the fold of a page that cannot scroll" {
  needs_browser
  shows unreachable--locked-page.html unreachable
}

@test "sibling-overlap: two buttons overlap" {
  needs_browser
  shows sibling-overlap.html sibling-overlap
}

@test "safe-area: a button under the status bar" {
  needs_browser
  shows safe-area--top.html safe-area
}

@test "safe-area: a last link that stays under the home bar" {
  needs_browser
  shows safe-area--bottom.html safe-area
}

@test "safe-area: a bottom bar that leaves no room for the home bar" {
  needs_browser
  shows safe-area--bar.html safe-area
}

@test "top-edge-fill: a home-screen app with nothing at its top edge" {
  needs_browser
  shows top-edge-fill--missing.html top-edge-fill
}

@test "top-edge-fill: a status bar strip in another color than the page" {
  needs_browser
  shows top-edge-fill--color.html top-edge-fill
}

@test "top-edge-fill: a white status bar strip above a page that opens in blue" {
  needs_browser
  shows top-edge-fill--hero.html top-edge-fill
}

@test "touch-target: a button too small to tap" {
  needs_browser
  shows touch-target.html touch-target
}

@test "theme-leak: a white card left over in dark mode" {
  needs_browser
  shows theme-leak.html theme-leak
}

@test "a clean page full of known false alarms reports nothing at 320, 390 and 1280" {
  needs_browser
  shows clean.html@320 ""
  shows clean.html@390 ""
  shows clean.html@1280 ""
}

@test "the clean page still reports nothing while a tour or a dialog is open" {
  needs_browser
  shows clean.html#tour ""
  shows clean.html#modal ""
  shows clean.html#dialog ""
}

@test "switching a rule off makes its test fail" {
  needs_browser
  local page rule checked=0
  while IFS=$'\t' read -r page rule; do
    shows "$page" "$rule" >/dev/null
    if shows "$page" "$rule" off >/dev/null; then
      echo "$page still passes its test with $rule switched off"
      return 1
    fi
    checked=$((checked + 1))
  done < <(jq -r 'to_entries[] | select(.value.rule) | [.key, .value.rule] | @tsv' "$REPORT")
  [ "$checked" -ge 15 ]
}

# ---------------------------------------------------------------------------
# The runner
# ---------------------------------------------------------------------------

@test "a clean site exits 0 and still prints the count of exemptions" {
  needs_browser
  run node "$KIT/layout-audit.mjs" --base "$BASE"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"0 findings in 6 page views"* ]]
  [[ "$output" == *"0 exempt"* ]]
}

@test "a page whose body scrolls instead of the window is judged like any other" {
  needs_browser
  audit --routes /body-scrolls.html
  [ "$status" -eq 0 ]
}

@test "a finding exits 1 and names the page, the size, the rule and the element" {
  needs_browser
  config '{ states: [{ name: "one card removed", route: "/tabs.html", prepare: page => page.click("button") }] }'
  audit --routes /tabs.html --config "$CONFIG"
  [ "$status" -eq 1 ]
  # The third tab exists only after the click, so the plain route is clean.
  [[ "$output" == *"/tabs.html (one card removed)"* ]]
  [ "$(grep -c box-overflow <<<"$output")" -eq 1 ]
  grep -q 'box-overflow.*<div "Ready.*320x568' <<<"$output"
}

@test "one broken element is one finding, however many sizes and themes show it" {
  needs_browser
  config '{ states: [{ name: "removed", route: "/tabs.html", prepare: page => page.click("button") }], routes: [] }'
  audit --config "$CONFIG" --sizes "300x568, 320x568" --themes light,dark
  [ "$status" -eq 1 ]
  [[ "$output" == *"[300x568 light, 300x568 dark, 320x568 light, 320x568 dark]"* ]]
  [[ "$output" == *": 1 finding in 4 page views"* ]]
}

@test "data-audit-allow exempts what is inside it, and the exemption is counted" {
  needs_browser
  audit --routes /allowed.html
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 exempt by data-audit-allow"* ]]
}

@test "a known gap needs a ticket and is counted" {
  needs_browser
  local state='states: [{ name: "removed", route: "/tabs.html", prepare: page => page.click("button") }]'

  config "{ $state, knownGaps: [{ rule: 'box-overflow', route: '/tabs.html' }] }"
  audit --config "$CONFIG"
  [ "$status" -eq 2 ]
  [[ "$output" == *ticket* ]]

  config "{ $state, knownGaps: [{ rule: 'box-overflow', route: '/tabs.html', ticket: 'docs/tickets/7.md' }] }"
  audit --config "$CONFIG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 known gap"* ]]
}

# gap <route> [more settings]: a full run, as the settings file asks for it, with one known gap on /tabs.html
gap() {
  config "{ sizes: ['320x568'], themes: ['light'], routes: ['$1'], knownGaps: [{ rule: 'box-overflow', route: '/tabs.html', ticket: 'docs/tickets/7.md' }] ${2:-} }"
  run node "$KIT/layout-audit.mjs" --base "$BASE" --config "$CONFIG"
  echo "$output"
}

@test "a known gap that matches nothing is reported, but only by a run that looked for it" {
  needs_browser
  gap /tabs.html
  [ "$status" -eq 1 ]
  [[ "$output" == *"docs/tickets/7.md"*"delete the entry"* ]]

  # Not by one that never opened the page, stopped halfway, was sent elsewhere, or was narrowed by hand.
  gap /
  [ "$status" -eq 0 ]
  gap /tabs.html ', states: [{ name: "crash", route: "/tabs.html", prepare: () => { throw new Error("no"); } }]'
  [ "$status" -eq 2 ]
  [[ "$output" != *"delete the entry"* ]]
  config "{ routes: ['/settings.html'], knownGaps: [{ rule: 'box-overflow', route: '/settings.html', ticket: 'docs/tickets/7.md' }] }"
  run node "$KIT/layout-audit.mjs" --base "$BASE" --config "$CONFIG"
  [[ "$output" == *redirect* ]]
  [[ "$output" != *"delete the entry"* ]]
  gap /tabs.html
  audit --config "$CONFIG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not checked: known gaps"* ]]
}

@test "an uncaught error on the page is a finding" {
  needs_browser
  audit --routes /throws.html
  [ "$status" -eq 1 ]
  [[ "$output" == *page-error*"cart is not defined"* ]]
}

@test "a missing page and a missing stylesheet are findings, a refused data call is not" {
  needs_browser
  audit --routes /missing-file.html,/nowhere.html
  [ "$status" -eq 1 ]
  [[ "$output" == *failed-request*gone.css*404* ]]
  [[ "$output" == *failed-request*nowhere.html*404* ]]
  [[ "$output" != *api/me* ]]
  # The error page itself is nobody's layout.
  [[ "$output" == *": 2 findings in"* ]]
}

@test "a page that sends you elsewhere is a finding, a trailing slash is not" {
  needs_browser
  audit --routes /settings.html
  [ "$status" -eq 1 ]
  [[ "$output" == *redirect*index.html* ]]
  audit --routes /docs
  [ "$status" -eq 0 ]
}

@test "the theme reaches the page" {
  needs_browser
  config '{ lightPalette: ["white"], states: [{ name: "card", route: "/", prepare: page => page.evaluate(() => { document.body.innerHTML = `<div style="width:300px;height:200px;background:#fff">Card</div>`; }) }] }'
  audit --config "$CONFIG"
  [ "$status" -eq 0 ]
  audit --config "$CONFIG" --themes light,dark
  [ "$status" -eq 1 ]
  grep -q 'theme-leak.*dark' <<<"$output"

  # A misspelled color would never match anything.
  config '{ lightPalette: ["zinc-50"] }'
  audit --config "$CONFIG"
  [ "$status" -eq 2 ]
  [[ "$output" == *zinc-50* ]]
}

@test "a rule that could not run is reported as not checked" {
  needs_browser
  # 320x700 is shaped like a phone with a notch; the test site ignores it.
  audit --sizes 320x568,320x700,1280x900
  [ "$status" -eq 0 ]
  [[ "$output" == *"not checked: safe-area"*viewport-fit=cover* ]]
  audit --sizes 1280x900
  [ "$status" -eq 0 ]
  [[ "$output" == *"not checked: safe-area, top-edge-fill: not at these window sizes (/)"* ]]
  audit --off covered
  [[ "$output" == *"not checked: covered: switched off"* ]]

  # What a map moves by itself cannot be judged, even when another size shows all of it.
  audit --routes /map.html --sizes 320x700,1280x900
  [ "$status" -eq 0 ]
  [[ "$output" == *"not checked: covered, safe-area, unreachable: <div#map"*"(/map.html)"* ]]

  # Nor what sits in another document or a shadow root.
  audit --routes /sealed.html
  [ "$status" -eq 0 ]
  [[ "$output" == *"not checked: frames and web components: "*"<iframe>"*"1 more (/sealed.html)"* ]]
}

@test "a page that shows nothing is not a pass" {
  needs_browser
  audit --routes /blank.html
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not check /blank.html"*"shows nothing"* ]]
}

@test "setup prepares every page before it opens" {
  needs_browser
  config '{ setup: context => context.addInitScript(() => { throw new Error("setup ran"); }) }'
  audit --config "$CONFIG"
  [ "$status" -eq 1 ]
  [[ "$output" == *"setup ran"* ]]
}

@test "shots saves one picture for each page view" {
  needs_browser
  audit --routes /,/docs/ --shots "$BATS_TEST_TMPDIR/shots here"
  [ "$status" -eq 0 ]
  [ "$(ls "$BATS_TEST_TMPDIR/shots here" | grep -c '\.png$')" -eq 2 ]
}

@test "a page that cannot be opened, or a state that cannot be reached, exits 2" {
  needs_browser
  run node "$KIT/layout-audit.mjs" --base http://127.0.0.1:9 --sizes 320x568 --themes light
  echo "$output"
  [ "$status" -eq 2 ]
  [[ "$output" == *"http://127.0.0.1:9"* ]]

  config '{ states: [{ name: "menu open", route: "/", prepare: page => page.click("#menu", { timeout: 200 }) }] }'
  audit --config "$CONFIG"
  [ "$status" -eq 2 ]
  [[ "$output" == *"menu open"* ]]
}

@test "a page that never gets ready stops the run instead of hanging it" {
  needs_browser
  config '{ timeout: 1, states: [{ name: "stuck", route: "/", prepare: () => new Promise(() => {}) }] }'
  audit --config "$CONFIG"
  [ "$status" -eq 2 ]
  [[ "$output" == *"stuck"*"1 second"* ]]

  config '{ timeout: 1, states: [{ name: "busy", route: "/", prepare: page => page.evaluate(() => { for (;;); }) }] }'
  audit --config "$CONFIG"
  [ "$status" -eq 2 ]
}

@test "a browser that goes away in the middle of a run is not a pass" {
  needs_browser
  config '{ states: [{ name: "crash", route: "/", prepare: page => page.context().browser().close() }] }'
  audit --config "$CONFIG"
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not check"*crash*closed* ]]
  [ "$(wc -l <<<"$output")" -lt 10 ]
}

@test "a bad call exits 2 before any browser starts" {
  local bad
  audit --frobnicate
  [ "$status" -eq 2 ]
  run node "$KIT/layout-audit.mjs"
  [ "$status" -eq 2 ]
  [[ "$output" == *--base* ]]
  for bad in '--sizes phone' '--themes sepia' '--off covred' '--routes settings' '--base localhost' \
    '--config /nowhere/layout.mjs'; do
    # shellcheck disable=SC2086
    audit $bad
    [ "$status" -eq 2 ]
  done
  config '{ route: ["/"] }'
  audit --config "$CONFIG"
  [ "$status" -eq 2 ]
  [[ "$output" == *'"route"'* ]]
}

# ---------------------------------------------------------------------------
# Finding a browser
# ---------------------------------------------------------------------------

# lonely <env dir or "">: the kit copied to a folder with no node_modules above
# it, run for an empty project, with PLAYWRIGHT_MODULE_DIR set to the argument.
lonely() {
  mkdir -p "$BATS_TEST_TMPDIR/project"
  cp -R "$KIT" "$BATS_TEST_TMPDIR/kit"
  run env -u NODE_PATH PLAYWRIGHT_MODULE_DIR="$1" node "$BATS_TEST_TMPDIR/kit/layout-audit.mjs" \
    --base "$BASE" --project "$BATS_TEST_TMPDIR/project"
  echo "$output"
}

fake_playwright() { # <node_modules folder> <what its launch says>
  mkdir -p "$1/playwright"
  printf '{ "name": "playwright", "version": "0.0.1", "main": "index.js" }\n' >"$1/playwright/package.json"
  printf 'exports.chromium = { launch: async () => { throw new Error("%s"); } };\n' "$2" >"$1/playwright/index.js"
}

@test "no Playwright exits 3 and says what to install" {
  lonely ""
  [ "$status" -eq 3 ]
  [[ "$output" == *"npm install"* ]]
}

@test "Playwright without its browser exits 3 and says what to install" {
  needs_browser
  PLAYWRIGHT_BROWSERS_PATH="$BATS_TEST_TMPDIR/empty" audit
  [ "$status" -eq 3 ]
  [[ "$output" == *"playwright install chromium"* ]]
}

@test "the project's own Playwright is used before the environment's" {
  fake_playwright "$BATS_TEST_TMPDIR/env/node_modules" "from the environment"
  lonely "$BATS_TEST_TMPDIR/env/node_modules"
  [ "$status" -eq 3 ]
  [[ "$output" == *"from the environment"* ]]
  fake_playwright "$BATS_TEST_TMPDIR/project/node_modules" "from the project"
  lonely "$BATS_TEST_TMPDIR/env/node_modules"
  [ "$status" -eq 3 ]
  [[ "$output" == *"from the project"* ]]
}

@test "without a browser these cases skip on a developer machine and fail in CI" {
  BROWSER_RC=3 CI= run needs_browser
  [ "$status" -eq 0 ]
  BROWSER_RC=3 CI=true run needs_browser
  [ "$status" -eq 1 ]
  BROWSER_RC=1 CI= run needs_browser
  [ "$status" -eq 1 ]
}

@test "CI runs this file in a job with a pinned browser, and every other file in the job without one" {
  local job rest
  cd "$BATS_TEST_DIRNAME/.."
  job="$(sed -n '/^  browser:/,/^  [a-z-]*:$/p' .github/workflows/checks.yml)"
  echo "$job"
  grep -qE 'node-version: [0-9]+\.[0-9]+\.[0-9]+' <<<"$job"
  grep -qE 'playwright@[0-9]+\.[0-9]+\.[0-9]+' <<<"$job"
  grep -q '^ *bats tests/browser-kit.bats$' <<<"$job"
  # Run the command that picks the files for the other job.
  rest="$(sed -n 's/^ *run: bash scripts\/run-tests.sh $(\(ls -S tests.*\))$/\1/p' .github/workflows/checks.yml)"
  diff <( (bash -c "$rest"; echo tests/browser-kit.bats) | sort) <(ls tests/*.bats | sort)
}

@test "help and the gate file describe the audit as it is" {
  local rule
  run node "$KIT/layout-audit.mjs" --help
  [ "$status" -eq 0 ]
  for rule in $(node --input-type=module -e 'console.log(Object.keys((await import(process.argv[1])).RULES).join(" "))' "$KIT/audit.mjs") page-error failed-request redirect; do
    grep -q "^  $rule " <<<"$output"
  done
  # The command an agent copies from the gate file must exist, and "no browser" must not read as a pass.
  grep -q 'QUARTET_DIR/kit/browser/layout-audit.mjs' "$BATS_TEST_DIRNAME/../skills/gates.md.template"
  tr '\n' ' ' <"$BATS_TEST_DIRNAME/../skills/gates.md.template" | grep -qE 'Exit 3[^.]*RED'
}
