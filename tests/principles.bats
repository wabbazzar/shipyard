#!/usr/bin/env bats
#
# principles.bats: with a level, the installer keeps one copy of the engineering
# principles in CLAUDE.md, or in AGENTS.md when CLAUDE.md only points there, and
# doctor reports a missing or old one. Without a level none of this happens.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  quartet_setup
  quartet_memory_cache_setup
  make_stub_script systemctl '
u=""; for a in "$@"; do case "$a" in *.timer) u="$a";; esac; done
case "$*" in
  *is-enabled*) [ -n "$u" ] && [ -f "$HOME/.config/systemd/user/$u" ] ;;
  *) exit 0 ;;
esac'
  make_stub crontab 0 ""
  make_stub gh 0
  make_stub claude 0
  CORE="$QUARTET_ROOT"
  SECTION="$QUARTET_ROOT/agents/lib/principles-section.md"
  P="$BATS_TEST_TMPDIR/projects/app"
  mkdir -p "$P"
  printf '# app\n' >"$P/README.md"
  _git_init_repo "$P"
}

inst() {
  run env QUARTET_DIR="$CORE" QUARTET_EVENTS_DIR="$EVENTS_DIR" \
    QUARTET_NOTIFY_CMD="$NOTIFY_CMD" bash "$CORE/install.sh" --project "$P" "$@"
}

ok() { echo "$output"; [ "$status" -eq 0 ]; }

finds() { echo "$output"; [ "$status" -eq 1 ]; grep -Fq "DOCTOR $1" <<<"$output"; }

# has <file> <text-file>: the file holds that text, line for line.
has() {
  python3 - "$1" "$2" <<'PY'
import sys
text, wanted = open(sys.argv[1]).read(), open(sys.argv[2]).read().strip("\n") + "\n"
sys.exit(0 if ("\n" + text).count("\n" + wanted) == 1 else 1)
PY
}

copies() { cat "$P/CLAUDE.md" "$P/AGENTS.md" | grep -c "^## $1" || true; }

own_agents_md() { printf '# How we work\n\nOwn rule one.\n' >"$P/AGENTS.md"; }

committed() { git -C "$P" add -A; git -C "$P" commit -qm "$1"; }

unchanged() { [ -z "$(git -C "$P" status --porcelain)" ]; }

# ---------------------------------------------------------------------------
# the text
# ---------------------------------------------------------------------------

@test "the text is one heading and twelve numbered items in under 400 words" {
  [ "$(grep -c '^#' "$SECTION")" = "1" ]
  [ "$(head -n 1 "$SECTION")" = "## Engineering principles" ]
  [ "$(grep -oE '^[0-9]+\.' "$SECTION" | tr -d '\n')" = "1.2.3.4.5.6.7.8.9.10.11.12." ]
  [ "$(wc -w <"$SECTION")" -lt 400 ]
  [ "$(grep -ciE 'ui-design|shipyard|20[0-9][0-9]' "$SECTION")" = "0" ]
}

# ---------------------------------------------------------------------------
# one copy, in the right file
# ---------------------------------------------------------------------------

@test "level 0 writes the principles once, and a second install changes nothing" {
  inst --level 0; ok
  has "$P/AGENTS.md" "$SECTION"
  [ "$(copies 'Engineering principles')" = "1" ]
  [ "$(copies 'Worktree hygiene')" = "1" ]
  inst --doctor; ok
  committed "installed"
  inst; ok
  unchanged
  inst --relink; ok
  unchanged
}

@test "a crew level writes them too" {
  P="$(make_fixture_project crew clean-install.toml)"
  inst --level 4; ok
  [ "$(copies 'Engineering principles')" = "1" ]
  inst --doctor; ok
}

@test "a repository with only AGENTS.md gets a CLAUDE.md that leads to it" {
  own_agents_md
  inst --level 0; ok
  grep -Fxq '@AGENTS.md' "$P/CLAUDE.md"
  grep -Fxq 'Own rule one.' "$P/AGENTS.md"
  has "$P/AGENTS.md" "$SECTION"
  [ "$(copies 'Engineering principles')" = "1" ]
  [ "$(copies 'Worktree hygiene')" = "1" ]
  inst --doctor; ok
}

@test "a CLAUDE.md that only points to AGENTS.md is left exactly as it is" {
  local pointer
  for pointer in \
    'Read and follow [AGENTS.md](AGENTS.md) for this repository.' \
    '@AGENTS.md' \
    $'# App\n\nThe guide for every agent in this repository\nis ./AGENTS.md.\n\n@AGENTS.md'; do
    rm -rf "$P/.agents" "$P/.claude" "$P/docs"
    own_agents_md
    printf '%s\n' "$pointer" >"$P/CLAUDE.md"
    inst --level 0; ok
    [ "$(cat "$P/CLAUDE.md")" = "$pointer" ]
    has "$P/AGENTS.md" "$SECTION"
    [ "$(copies 'Worktree hygiene')" = "1" ]
    inst --doctor; ok
  done
}

@test "a pointer that already carries the hygiene section still counts as a pointer" {
  P="$(make_fixture_project older clean-install.toml)"
  own_agents_md
  printf '# App\n\nFollow [AGENTS.md](AGENTS.md).\n' >"$P/CLAUDE.md"
  inst; ok
  cp "$P/CLAUDE.md" "$BATS_TEST_TMPDIR/before"
  inst --level 0; ok
  cmp "$P/CLAUDE.md" "$BATS_TEST_TMPDIR/before"
  has "$P/AGENTS.md" "$SECTION"
  inst --doctor; ok
}

@test "a CLAUDE.md with rules of its own holds the principles, and AGENTS.md does not" {
  local own
  for own in \
    $'# App\n\nSee AGENTS.md for the list of skills.\n\n- Use tabs.' \
    'Read ../AGENTS.md and docs/AGENTS.md.' \
    'Use tabs.'; do
    rm -rf "$P/.agents" "$P/.claude" "$P/docs" "$P/AGENTS.md"
    printf '%s\n' "$own" >"$P/CLAUDE.md"
    inst --level 0; ok
    has "$P/CLAUDE.md" "$SECTION"
    [ "$(copies 'Engineering principles')" = "1" ]
    [ "$(copies 'Worktree hygiene')" = "2" ]   # both, as without a level
    inst --doctor; ok
  done
}

@test "one file under two names gets one copy" {
  printf '# App\n' >"$P/CLAUDE.md"
  ln -s CLAUDE.md "$P/AGENTS.md"
  inst --level 0; ok
  [ -L "$P/AGENTS.md" ]
  [ "$(grep -c '^## Engineering principles' "$P/CLAUDE.md")" = "1" ]
  inst --doctor; ok

  rm "$P/CLAUDE.md"                    # the link is all that is left
  inst --relink; ok
  [ "$(grep -c '^## Engineering principles' "$P/AGENTS.md")" = "1" ]
}

@test "rules added to a pointing CLAUDE.md later cause no drift and no second copy" {
  own_agents_md
  printf 'Read and follow AGENTS.md.\n' >"$P/CLAUDE.md"
  inst --level 0; ok
  has "$P/AGENTS.md" "$SECTION"
  printf '\n## Ours\n\n- Use tabs.\n' >>"$P/CLAUDE.md"
  inst --doctor; ok
  committed "own rules"
  inst --relink; ok
  unchanged
}

@test "a CLAUDE.md rewritten without the pointer is reported and gets the text back" {
  inst --level 0; ok
  printf '# App\n\nUse tabs.\n' >"$P/CLAUDE.md"
  inst --doctor
  finds "principles: CLAUDE.md engineering principles section missing"
  inst --relink; ok
  has "$P/CLAUDE.md" "$SECTION"
  has "$P/AGENTS.md" "$SECTION"
  inst --doctor; ok
}

@test "only the project's own words make CLAUDE.md a pointer, so one repair is enough" {
  inst --level 0; ok
  printf '# App\n\nUse tabs.\n\n## Worktree hygiene\n\nOld text that names AGENTS.md.\n' >"$P/CLAUDE.md"
  inst --relink; ok
  has "$P/CLAUDE.md" "$SECTION"
  inst --doctor; ok
}

# ---------------------------------------------------------------------------
# kept current
# ---------------------------------------------------------------------------

@test "a changed source is reported by doctor and repaired by --relink" {
  CORE="$BATS_TEST_TMPDIR/core"
  mkdir "$CORE"
  cp -R "$QUARTET_ROOT/install.sh" "$QUARTET_ROOT/agents" "$QUARTET_ROOT/skills" "$QUARTET_ROOT/scripts" "$CORE/"
  own_agents_md
  inst --level 0; ok
  fixture_replace_in_place "$CORE/agents/lib/principles-section.md" '^12\. .*' '12. **Ask first:** new wording.'
  inst --doctor
  finds "principles: AGENTS.md engineering principles section outdated (run install.sh --relink)"

  cp "$P/AGENTS.md" "$BATS_TEST_TMPDIR/before"
  inst --relink --dry-run; ok
  grep -Fq 'would write engineering principles section: AGENTS.md (outdated)' <<<"$output"
  cmp "$P/AGENTS.md" "$BATS_TEST_TMPDIR/before"

  inst --relink; ok
  has "$P/AGENTS.md" "$CORE/agents/lib/principles-section.md"
  [ "$(copies 'Engineering principles')" = "1" ]
  grep -Fxq 'Own rule one.' "$P/AGENTS.md"
  inst --doctor; ok
}

@test "text added inside the section is replaced; every other byte is kept" {
  printf '# App\n\n## Engineering principles for the API\nkeep-before\n' >"$P/CLAUDE.md"
  inst --level 0; ok
  [ "$(head -n 4 "$P/CLAUDE.md")" = $'# App\n\n## Engineering principles for the API\nkeep-before' ]
  has "$P/CLAUDE.md" "$SECTION"
  printf '\n## After\nkeep-after\n\n### Deeper\nkeep-deeper' >>"$P/CLAUDE.md"
  cp "$P/CLAUDE.md" "$BATS_TEST_TMPDIR/clean"
  local where
  for where in middle end; do
    python3 - "$P/CLAUDE.md" "$where" <<'PY'
import sys
from pathlib import Path
path = Path(sys.argv[1])
head, tail = path.read_text().split("\n## Worktree hygiene", 1)
if sys.argv[2] == "middle":
    head = head.replace("5. **", "Our note between two items.\n5. **")
else:
    head += "13. Our rule.\n\n### Our notes\nmore\n"
path.write_text(head + "\n## Worktree hygiene" + tail)
PY
    inst --doctor
    finds "principles: CLAUDE.md engineering principles section outdated"
    inst; ok
    cmp "$P/CLAUDE.md" "$BATS_TEST_TMPDIR/clean"
  done
}

@test "a heading inside a code block is not taken for the section" {
  printf '# App\n\n```md\n## Engineering principles\nan example of ours\n```\n\n## Deploy\nkeep\n' >"$P/CLAUDE.md"
  cp "$P/CLAUDE.md" "$BATS_TEST_TMPDIR/own"
  inst --level 0; ok
  [ "$(head -n 9 "$P/CLAUDE.md")" = "$(cat "$BATS_TEST_TMPDIR/own")" ]
  has "$P/CLAUDE.md" "$SECTION"
  inst --doctor; ok
  # A block that never ends hides nothing, or every install would add a copy.
  printf '# App\n\n```\nnever closed\n' >"$P/CLAUDE.md"
  inst; ok; inst; ok
  [ "$(copies 'Engineering principles')" -eq 1 ]
}

@test "a line added at the end of the file is not taken for part of the principles" {
  P="$(make_fixture_project older clean-install.toml)"
  inst; ok                             # the hygiene section is there first
  inst --level 0; ok
  has "$P/CLAUDE.md" "$SECTION"
  echo '- Use tabs.' >>"$P/CLAUDE.md"
  inst --doctor; ok
  inst; ok
  grep -Fxq -- '- Use tabs.' "$P/CLAUDE.md"
}

@test "line endings and unusual bytes around the section survive" {
  printf '# App\r\n\r\ncaf\xe9 rules\r\n' >"$P/CLAUDE.md"
  cp "$P/CLAUDE.md" "$BATS_TEST_TMPDIR/before"
  inst --level 0; ok
  python3 - "$P/CLAUDE.md" "$BATS_TEST_TMPDIR/before" <<'PY'
import sys
after, before = (open(path, "rb").read() for path in sys.argv[1:])
assert after.startswith(before), after[:80]
assert after.count(b"\n") == after.count(b"\r\n")
assert after.count(b"## Engineering principles") == 1
PY
  inst --doctor; ok
  committed "installed"
  inst; ok
  unchanged
}

@test "a removed section and a removed pointer are reported and put back" {
  inst --level 0; ok
  committed "installed"
  rm "$P/CLAUDE.md"
  fixture_replace_in_place "$P/AGENTS.md" '^## Engineering principles' '## Something else'
  inst --doctor
  finds "principles: CLAUDE.md missing"
  finds "principles: AGENTS.md engineering principles section missing"
  git -C "$P" checkout -q AGENTS.md
  inst --relink; ok
  unchanged
  rm "$P/AGENTS.md"
  inst --relink; ok
  unchanged
}

@test "--dry-run shows the plan and writes nothing" {
  P="$(make_fixture_project dry clean-install.toml)"
  inst --level 0 --dry-run
  echo "$output"
  grep -Fq 'would create: CLAUDE.md (points to AGENTS.md)' <<<"$output"
  grep -Fq 'would write engineering principles section: AGENTS.md (missing)' <<<"$output"
  unchanged
}

@test "a rules file that cannot be read stops the install and is a doctor finding" {
  inst --level 0; ok
  rm "$P/AGENTS.md"; mkdir "$P/AGENTS.md"
  inst
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not"*"engineering principles"* ]]
  [[ "$output" != *"Traceback"* ]]
  [[ "$output" != *"install: OK"* ]]
  inst --doctor
  finds "principles: could not be checked"
}

@test "a rules file that cannot be written stops the install, whichever section it is for" {
  printf 'Use tabs.\n' >"$P/CLAUDE.md"
  ln -s missing/rules.md "$P/AGENTS.md"
  inst --level 0
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not put the worktree hygiene section into AGENTS.md"* ]]
  [[ "$output" != *"Traceback"* ]]
  [[ "$output" != *"install: OK"* ]]
  mkdir "$P/missing"
  inst; ok
  inst --doctor; ok
}

@test "a project path with spaces works" {
  P="$BATS_TEST_TMPDIR/my projects/app"
  mkdir -p "$P"
  printf '# app\n' >"$P/README.md"
  _git_init_repo "$P"
  inst --level 0; ok
  [ "$(copies 'Engineering principles')" = "1" ]
  inst --doctor; ok
}

# ---------------------------------------------------------------------------
# no level, no change
# ---------------------------------------------------------------------------

@test "without a level the principles are not written, checked or mentioned" {
  P="$(make_fixture_project nolevel clean-install.toml)"
  printf 'Read and follow AGENTS.md.\n\n## Engineering principles\n\nOur own twelve.\n' >"$P/CLAUDE.md"
  local mode
  for mode in --dry-run "" --relink --doctor; do
    # shellcheck disable=SC2086
    inst $mode
    echo "$output"
    [ "$(grep -ciE 'engineering principles|principles:' <<<"$output")" = "0" ]
  done
  [ "$status" -eq 0 ]                  # doctor, the last of them
  [ "$(head -n 5 "$P/CLAUDE.md")" = "$(printf 'Read and follow AGENTS.md.\n\n## Engineering principles\n\nOur own twelve.')" ]
  [ "$(copies 'Engineering principles')" = "1" ]
  [ "$(copies 'Worktree hygiene')" = "2" ]
}

# ---------------------------------------------------------------------------
# the gate file
# ---------------------------------------------------------------------------

@test "a new gate file asks for regression proof on every bug fix" {
  inst --level 0; ok
  grep -q '^### Regression proof  — APPLIES: yes' "$P/.agents/gates.md"
  local class
  class="$(sed -n '/^### Regression proof/,/^### Delegation/p' "$P/.agents/gates.md")"
  grep -q 'failing output' <<<"$class"
  grep -q 'After the fix' <<<"$class"
}
