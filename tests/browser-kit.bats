#!/usr/bin/env bats
# tests/browser-kit.bats: the layout audit in kit/browser/.
#
# Every page in tests/fixtures/browser/ shows the one rule it is named after and
# nothing else. The clean pages are the opposite: correct layout that simpler
# checks call broken. Both need a real browser. A developer machine without one
# skips those cases (without Node, all of them); with CI=true they fail. When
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

@test "every page was opened, and every rule has a page that shows it" {
  needs_browser
  diff <(ls "$FIXTURES" | grep '\.html$' | sort) <(jq -r 'keys[] | sub("[@#].*"; "")' "$REPORT" | sort -u)
  diff <(node --input-type=module -e 'const { RULES } = await import(process.argv[1]); console.log(Object.keys(RULES).sort().join("\n"))' "$KIT/audit.mjs") \
    <(jq -r '.[].rule // empty' "$REPORT" | sort -u)
}

# pages <jq condition>: the pages it holds for, with what each was meant to show and what was found.
pages() {
  jq -r 'to_entries[] | .key as $page | .value | ([.findings[].rule] == [range(.expected) as $_ | .rule]) as $right | select('"$1"')
    | "\($page): expected \(.expected) x \(.rule // "nothing"), found:", (.findings[] | "    \(.rule) \(.element) \(.detail)")' "$REPORT"
}

@test "every page shows the rule it is named after, as often as it says, and nothing else" {
  needs_browser
  run pages '.rule and ($right | not)'
  echo "$output"
  [ -z "$output" ]
}

@test "every clean page, full of known false alarms, reports nothing at 320, 390 and 1280" {
  needs_browser
  run pages '(.rule | not) and ($right | not)'
  echo "$output"
  [ -z "$output" ]
}

@test "a page reports nothing under its rule once that rule is off" {
  needs_browser
  run pages '.rule as $rule | .off | index($rule)'
  echo "$output"
  [ -z "$output" ]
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

@test "a finding exits 1 and names the page, the size, the rule and the element" {
  needs_browser
  config '{ states: [{ name: "one card removed", route: "/tabs.html", prepare: page => page.click("button") }] }'
  audit --routes /tabs.html --config "$CONFIG"
  [ "$status" -eq 1 ]
  # The third tab exists only after the click, so the plain route is clean. The button is too wide only while the pointer rests on it.
  [[ "$output" == *"/tabs.html (one card removed)"* ]]
  [[ "$output" == *": 1 finding in 2 page views"* ]]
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

@test "data-audit-allow exempts what is inside it, on either element of a pair, and the exemptions are counted" {
  needs_browser
  audit --routes /allowed.html
  [ "$status" -eq 0 ]
  [[ "$output" == *"3 exempt by data-audit-allow"* ]]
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

  # It counts for the page, the size and the element it names, and never for a page that did not load.
  audit --config "$CONFIG" --sizes 320x568,390x844
  [ "$status" -eq 0 ]
  config "{ $state, knownGaps: [{ rule: 'box-overflow', size: '320x568', ticket: 'docs/tickets/7.md' }] }"
  audit --config "$CONFIG" --sizes 320x568,390x844
  [ "$status" -eq 1 ]
  [[ "$output" == *"[390x844 light]"*"1 known gap"* ]]
  local where
  for where in 'route: "/"' 'element: "#other"'; do
    config "{ $state, knownGaps: [{ rule: 'box-overflow', $where, ticket: 'docs/tickets/7.md' }] }"
    audit --config "$CONFIG"
    [ "$status" -eq 1 ]
    [[ "$output" == *box-overflow*"0 known gaps"* ]]
  done
  config "{ knownGaps: [{ rule: 'failed-request', ticket: 'docs/tickets/7.md' }] }"
  audit --config "$CONFIG" --routes /nowhere.html
  [ "$status" -eq 1 ]
  [[ "$output" == *failed-request*404* ]]
}

# gap <where> [more settings]: a full run of /tabs.html, as the settings file asks for it, with one known gap
gap() {
  config "{ sizes: ['320x568'], themes: ['light'], routes: ['/tabs.html'], knownGaps: [{ rule: 'box-overflow', ticket: 'docs/tickets/7.md', $1 }] ${2:-} }"
  run node "$KIT/layout-audit.mjs" --base "$BASE" --config "$CONFIG"
  echo "$output"
}

@test "a known gap that matches nothing is reported, but only by a run that looked for it" {
  needs_browser
  local where
  # The second and the third are misspelled, so no run would ever look for them.
  for where in 'route: "/tabs.html"' 'route: "/tab.html"' 'size: "320x56"'; do
    gap "$where"
    [ "$status" -eq 1 ]
    [[ "$output" == *"$(cut -d'"' -f2 <<<"$where") "*"docs/tickets/7.md"*"delete the entry"* ]]
  done

  # Not by one that stopped halfway, was sent elsewhere, or was narrowed by hand.
  gap 'route: "/tabs.html"' ', states: [{ name: "crash", route: "/tabs.html", prepare: () => { throw new Error("no"); } }]'
  [ "$status" -eq 2 ]
  [[ "$output" != *"delete the entry"* ]]
  config "{ routes: ['/settings.html'], knownGaps: [{ rule: 'box-overflow', route: '/settings.html', ticket: 'docs/tickets/7.md' }] }"
  run node "$KIT/layout-audit.mjs" --base "$BASE" --config "$CONFIG"
  [[ "$output" == *redirect* ]]
  [[ "$output" != *"delete the entry"* ]]
  gap 'route: "/tabs.html"'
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

@test "a page that sends you elsewhere is a finding, a trailing slash or a tidied address is not" {
  needs_browser
  audit --routes '/settings.html,/router.html#/settings,/router.html?page=settings,/router.html#!/settings'
  [ "$status" -eq 1 ]
  [[ "$output" == *redirect*index.html*redirect*"#/login"*redirect*"?page=login"*redirect*"#!/login"* ]]
  audit --routes '/docs,/router.html#/about,/router.html#/list,/router.html#news,/router.html?page=about'
  [ "$status" -eq 0 ]
}

@test "a page that registers a service worker is not blamed for the browser that refuses it" {
  needs_browser
  audit --routes /worker.html,/sealed.html # which has a frame that may not have one
  [ "$status" -eq 0 ]
  # Without https a page has no service workers at all.
  config '{ setup: context => context.route("http://app.test/", route => route.fulfill({ contentType: "text/html", body: "<meta name=viewport content=width=device-width><h1>Home</h1>" })) }'
  audit --base http://app.test --config "$CONFIG"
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

  # A color mixed with what lies under it, or read above content that has scrolled there, says nothing.
  config '{ states: [{ name: "scrolled", route: "/bar.html", prepare: page => page.evaluate(() => { document.querySelector("header").style.background = "#fff"; scrollTo(0, 500); }) }] }'
  audit --routes /bar.html --config "$CONFIG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not checked: top-edge-fill: the color of <header"*"(/bar.html, /bar.html (scrolled))"* ]]

  # A dialog that is there on arrival hides the page from three rules. A state opens its dialog on purpose.
  config '{ states: [{ name: "asked", route: "/consent.html", prepare: () => {} }] }'
  audit --routes /consent.html --sizes 320x700 --config "$CONFIG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not checked: covered, safe-area, unreachable: <dialog \"Cookies\"> is open"*"(/consent.html)"* ]]

  # What a map moves by itself cannot be judged, even when another size shows all of it.
  audit --routes /map.html --sizes 320x700,1280x900
  [ "$status" -eq 0 ]
  [[ "$output" == *"not checked: covered, safe-area, unreachable: <div#map"*"(/map.html)"* ]]

  # Nor what lies past the edge of a row that may be a carousel.
  config '{ states: [{ name: "row", route: "/", prepare: page => page.evaluate(() => { document.body.innerHTML = `<div style="width:120px;overflow:hidden"><div style="display:flex;transition:transform .2s"><span style="flex:0 0 100px">Order</span><span style="flex:0 0 100px">Total</span></div></div>`; }) }] }'
  audit --config "$CONFIG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not checked: box-overflow: <div"* ]]

  # Nor what sits in another document or a shadow root, open or closed.
  audit --routes /sealed.html,/component.html
  [ "$status" -eq 0 ]
  [[ "$output" == *"not checked: frames and web components: "*"<iframe>"*"2 more (/sealed.html)"* ]]
  [[ "$output" == *"not checked: frames and web components: "*"<my-app>"*"(/component.html)"* ]]
}

@test "a page that shows nothing is not a pass, but one picture or button is something" {
  needs_browser
  audit --routes /blank.html
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not check /blank.html"*"shows nothing"* ]]
  # A skip link, a closed drawer and a component that never started are not the page.
  local html
  for html in '<a href="#a" style="position:absolute;top:-60px">Skip</a>' '<aside style="position:fixed;left:0;width:280px;transform:translateX(-100%)">Home</aside>' \
    '<app-root style="display:block;height:100px"></app-root>'; do
    config "{ states: [{ name: 'empty', route: '/', prepare: page => page.evaluate(html => { document.body.innerHTML = html; }, \`$html\`) }] }"
    audit --config "$CONFIG"
    [ "$status" -eq 2 ]
    [[ "$output" == *"shows nothing"* ]]
  done

  config '{ routes: [], states: ["<canvas>", "<img width=99 height=99>", "<video>", "<svg><text y=20>Hi</text></svg>", "<button style=width:44px;height:44px>"]
    .map(html => ({ name: html, route: "/", prepare: page => page.evaluate(html => { document.body.innerHTML = html; }, html) })) }'
  audit --config "$CONFIG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"0 findings in 5 page views"* ]]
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

@test "only the timeout setting limits how long a page may load" {
  needs_browser
  # The page takes longer than Playwright itself would wait, here cut from 30 seconds to 0.3.
  local slow='setup: async context => { context.setDefaultNavigationTimeout(300); await context.route("**", route => setTimeout(() => route.continue().catch(() => {}), 1000)); }'
  config "{ $slow }"
  audit --config "$CONFIG"
  [ "$status" -eq 0 ]
  config "{ $slow, timeout: 0.5 }"
  audit --config "$CONFIG"
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not check"*"0.5 seconds"* ]]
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
  for bad in '--sizes phone' '--themes sepia' '--off covred' '--off redirect' '--routes settings' '--base localhost' \
    '--config /nowhere/layout.mjs'; do
    # shellcheck disable=SC2086
    audit $bad
    [ "$status" -eq 2 ]
  done
  config '{ route: ["/"] }'
  audit --config "$CONFIG"
  [ "$status" -eq 2 ]
  [[ "$output" == *'"route"'* ]]
  # A page that sends you elsewhere is never checked, so nothing may turn that into a pass.
  config '{ knownGaps: [{ rule: "redirect", ticket: "docs/tickets/7.md" }] }'
  audit --config "$CONFIG"
  [ "$status" -eq 2 ]
  [[ "$output" == *"List the page it goes to instead"* ]]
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
  grep -q '^ *bats tests/browser-kit.bats tests/deploy-smoke.bats$' <<<"$job"
  # It runs the deck's check itself, which fails the step when it finds no browser.
  grep -q '^ *node scripts/check-deck-render.mjs$' <<<"$job"
  cp scripts/check-deck-render.mjs "$BATS_TEST_TMPDIR"
  run env -u NODE_PATH -u PLAYWRIGHT_MODULE_DIR node "$BATS_TEST_TMPDIR/check-deck-render.mjs"
  [ "$status" -ne 0 ]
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
  # "No browser" must not read as a pass.
  tr '\n' ' ' <"$BATS_TEST_DIRNAME/../skills/gates.md.template" | grep -qE 'Exit 3[^.]*RED'
}

@test "the commands in an installed gate file that are in Shipyard's folder work as they stand" {
  needs_browser
  # Playwright looks for its browsers in the real home folder.
  local real=(HOME="$HOME" XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}") command deck
  load helpers
  quartet_setup
  quartet_memory_cache_setup
  make_stub systemctl 0
  P="$BATS_TEST_TMPDIR/project"
  mkdir "$P"
  echo '# Shop' >"$P/README.md"
  _git_init_repo "$P"
  run env -u QUARTET_DIR bash "$QUARTET_ROOT/install.sh" --project "$P" --level 1
  [ "$status" -eq 0 ]
  command="$(sed -n 's/^ *`\(node .*layout-audit.*\)`$/\1/p' "$P/.agents/gates.md" | sed "s/<PORT>/${BASE##*:}/; s/<route>/docs/")"
  deck="$(sed -n 's/^| Shipyard deck completeness | `\([^`]*\)`.*/\1/p' "$P/.agents/gates.md")"
  cd "$P"
  # In a person's session nothing sets QUARTET_DIR. A crew's session has it, but its own checkout has no .claude/skills.
  run env -u QUARTET_DIR "${real[@]}" bash -c "$command"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"0 findings in 12 page views"* ]]
  env -u QUARTET_DIR bash -c "$deck"
  rm -r .claude
  run env QUARTET_DIR="$QUARTET_ROOT" "${real[@]}" bash -c "$command"
  echo "$output"
  [ "$status" -eq 0 ]
  QUARTET_DIR="$QUARTET_ROOT" bash -c "$deck"
}

@test "the build and the release crew tell their session where the gate file's commands are" {
  local crew
  load helpers
  quartet_setup
  make_stub systemctl 0
  make_stub gh 0
  make_stub_script claude 'echo "${QUARTET_DIR:-unset}" >>"$SHIM_LOG/told"; printf "{}"'
  for crew in "build can-merge-false.toml live" "release can-merge-true.toml daily"; do
    # shellcheck disable=SC2086
    set -- $crew
    P="$(make_fixture_project "$1-told" "$2")"
    run env -u QUARTET_DIR QUARTET_EVENTS_DIR="$EVENTS_DIR" bash "$QUARTET_ROOT/agents/$1/runner.sh" --project "$P" --mode "$3"
    echo "$output"
    [ "$(sort -u "$SHIM_LOG/told")" = "$QUARTET_ROOT" ]
    rm "$SHIM_LOG/told"
  done
}
