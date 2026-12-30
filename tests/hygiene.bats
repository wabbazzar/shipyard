#!/usr/bin/env bats
#
# hygiene.bats — the installer puts the mandatory worktree hygiene section into
# a project's CLAUDE.md and AGENTS.md, and --doctor reports a project that
# lacks it, a stale or prunable git worktree, and a leftover stash.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  HY_BASH="$(PATH="${SHIPYARD_TEST_COMMAND_PATH:-$PATH}" command -v bash)"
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
  P="$(make_fixture_project hyg clean-install.toml)"
  SECTION="$QUARTET_ROOT/agents/lib/hygiene-section.md"
}

install() {
  QUARTET_DIR="$QUARTET_ROOT" QUARTET_EVENTS_DIR="$EVENTS_DIR" QUARTET_NOTIFY_CMD="$NOTIFY_CMD" \
    bash "$QUARTET_ROOT/install.sh" --project "$P" "$@"
}
doctor() { run env QUARTET_DIR="$QUARTET_ROOT" "$HY_BASH" "$QUARTET_ROOT/install.sh" --doctor --project "$P"; }

# has_section <file> — the file contains the shipped section, line for line.
has_section() {
  python3 - "$1" "$SECTION" <<'PY'
import sys
text, section = open(sys.argv[1]).read(), open(sys.argv[2]).read().strip("\n")
sys.exit(0 if section in text else 1)
PY
}

@test "install writes the hygiene section into CLAUDE.md and AGENTS.md, creating them" {
  [ ! -e "$P/CLAUDE.md" ]
  install >/dev/null 2>&1
  has_section "$P/CLAUDE.md"
  has_section "$P/AGENTS.md"
  grep -q '.agents/skills/execute-ticket/SKILL.md' "$P/AGENTS.md"   # bridge kept
  doctor
  [ "$status" -eq 0 ]
}

@test "existing rules files keep every line of their own; the section is appended once" {
  printf '# My project\n\nOwn rule one.\n' >"$P/CLAUDE.md"
  printf 'MY OWN AGENTS FILE\n' >"$P/AGENTS.md"
  install >/dev/null 2>&1
  install >/dev/null 2>&1
  grep -Fxq 'Own rule one.' "$P/CLAUDE.md"
  grep -Fxq 'MY OWN AGENTS FILE' "$P/AGENTS.md"
  has_section "$P/CLAUDE.md"
  [ "$(grep -c '^## Worktree hygiene' "$P/CLAUDE.md")" = "1" ]
  [ "$(grep -c '^## Worktree hygiene' "$P/AGENTS.md")" = "1" ]
}

@test "an older hygiene section is replaced in place; sections around it survive" {
  printf '# P\n\n## Before\nkeep-before\n\n## Worktree hygiene\nold wording, be tidy\n\n## After\nkeep-after\n' >"$P/CLAUDE.md"
  install >/dev/null 2>&1
  has_section "$P/CLAUDE.md"
  ! grep -q 'old wording' "$P/CLAUDE.md" || false
  grep -Fxq 'keep-before' "$P/CLAUDE.md"
  grep -Fxq 'keep-after' "$P/CLAUDE.md"
  [ "$(grep -n '^## After' "$P/CLAUDE.md" | cut -d: -f1)" -gt "$(grep -n '^## Worktree hygiene' "$P/CLAUDE.md" | cut -d: -f1)" ]
}

@test "without a level any heading ends the section, so deeper headings below it survive" {
  printf '# P\n\n## Worktree hygiene\nold wording\n\n### Our branches\nkeep-deeper\n\n## After\nkeep-after\n' >"$P/CLAUDE.md"
  install --relink >/dev/null 2>&1
  has_section "$P/CLAUDE.md"
  [ "$(grep -c 'old wording' "$P/CLAUDE.md")" = "0" ]
  grep -Fxq '### Our branches' "$P/CLAUDE.md"
  grep -Fxq 'keep-deeper' "$P/CLAUDE.md"
  grep -Fxq 'keep-after' "$P/CLAUDE.md"
}

@test "with a level the section ends at the next heading of the same or higher level" {
  printf '\n[install]\nlevel = 0\n' >>"$P/.agents/config.toml"
  printf '# P\n\n## Worktree hygiene\nold wording\n\n### Old detail\nold-deeper\n\n## After\nkeep-after\n' >"$P/CLAUDE.md"
  install --relink >/dev/null 2>&1
  has_section "$P/CLAUDE.md"
  [ "$(grep -cE 'old wording|Old detail|old-deeper' "$P/CLAUDE.md")" = "0" ]
  grep -Fxq 'keep-after' "$P/CLAUDE.md"
}

@test "with a level an underlined title ends the section too" {
  local title
  for title in $'Our rules\n=========' $'Our rules\n---'; do
    printf '# P\n\n## Worktree hygiene\nold wording\n\n%s\n\n- Use tabs.\n' "$title" >"$P/CLAUDE.md"
    install --level 0 >/dev/null 2>&1
    has_section "$P/CLAUDE.md"
    [ "$(grep -c 'old wording' "$P/CLAUDE.md")" = "0" ]
    [ "$(tail -n 4 "$P/CLAUDE.md")" = "$title"$'\n\n- Use tabs.' ]
  done
}

@test "a project's own text below an intact section is left alone, with or without a level" {
  install >/dev/null 2>&1
  printf '\nCommit messages say why.\n' >>"$P/CLAUDE.md"
  install --relink >/dev/null 2>&1
  grep -Fxq 'Commit messages say why.' "$P/CLAUDE.md"
  install --level 0 >/dev/null 2>&1
  grep -Fxq 'Commit messages say why.' "$P/CLAUDE.md"
  doctor
  [[ "$output" != *"DOCTOR hygiene:"* ]]
}

@test "AGENTS.md that is a symlink to CLAUDE.md gets one section, not two" {
  printf '# P\n' >"$P/CLAUDE.md"
  ln -s CLAUDE.md "$P/AGENTS.md"
  install >/dev/null 2>&1
  [ -L "$P/AGENTS.md" ]
  [ "$(grep -c '^## Worktree hygiene' "$P/CLAUDE.md")" = "1" ]
}

@test "doctor flags a missing or reworded section; --relink repairs it; --dry-run writes nothing" {
  install >/dev/null 2>&1
  fixture_replace_in_place "$P/CLAUDE.md" '^## Worktree hygiene.*' '## Something else'
  fixture_replace_in_place "$P/AGENTS.md" 'never `-A`' 'sometimes -A'
  doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"DOCTOR hygiene: CLAUDE.md worktree hygiene section missing"* ]]
  [[ "$output" == *"DOCTOR hygiene: AGENTS.md worktree hygiene section outdated"* ]]

  before="$(cat "$P/CLAUDE.md" "$P/AGENTS.md" | sha256sum)"
  install --relink --dry-run >/dev/null 2>&1
  [ "$(cat "$P/CLAUDE.md" "$P/AGENTS.md" | sha256sum)" = "$before" ]

  install --relink >/dev/null 2>&1
  doctor
  [[ "$output" != *"DOCTOR hygiene:"* ]]
}

@test "doctor reports a leftover stash" {
  install >/dev/null 2>&1
  git -C "$P" add -A && git -C "$P" commit -qm "install"
  echo wip >>"$P/CLAUDE.md"
  git -C "$P" stash -q
  doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"DOCTOR hygiene: 1 stash(es) left behind"* ]]
}

@test "doctor reports a prunable worktree and a merged one left for a day, not live work" {
  install >/dev/null 2>&1
  git -C "$P" add -A && git -C "$P" commit -qm "install"
  W="$BATS_TEST_TMPDIR/wt"; mkdir -p "$W"

  git -C "$P" worktree add -q "$W/gone" -b gone-branch
  rm -rf "$W/gone"                                   # directory deleted, entry left

  git -C "$P" worktree add -q "$W/merged" -b merged-branch
  fixture_set_mtime_ago 259200 "$W/merged"

  git -C "$P" worktree add -q "$W/fresh" -b fresh-branch   # cut from trunk just now

  git -C "$P" worktree add -q "$W/active" -b active-branch
  echo work >"$W/active/new.txt"
  git -C "$W/active" add new.txt && git -C "$W/active" commit -qm "unmerged work"
  fixture_set_mtime_ago 259200 "$W/active"

  git -C "$P" worktree add -q "$W/dirty" -b dirty-branch
  echo edit >"$W/dirty/uncommitted.txt"
  fixture_set_mtime_ago 259200 "$W/dirty"

  doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"DOCTOR hygiene: worktree $W/gone is prunable"* ]]
  [[ "$output" == *"DOCTOR hygiene: worktree $W/merged is stale (merged-branch is already in"* ]]
  [[ "$output" != *"$W/fresh"* ]]
  [[ "$output" != *"$W/active"* ]]
  [[ "$output" != *"$W/dirty"* ]]
}

@test "guard: work in progress in the main tree is not a doctor finding" {
  install >/dev/null 2>&1
  git -C "$P" add -A && git -C "$P" commit -qm "install"
  echo wip >>"$P/CLAUDE.md"; echo scratch >"$P/untracked.txt"
  doctor
  [[ "$output" != *"DOCTOR hygiene:"* ]]
  grep -Fxq wip "$P/CLAUDE.md"
}
