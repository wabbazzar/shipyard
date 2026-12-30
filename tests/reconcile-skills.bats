#!/usr/bin/env bats
# tests/reconcile-skills.bats — scripts/reconcile-skills.sh brings an installed
# project's skill symlinks up to the current GENERIC_SKILLS without a full
# reinstall: it creates missing symlinks, refreshes stale ones, never clobbers a
# real dir, and never touches units/config. --all discovers projects from the
# systemd user units' --project arg (HOME redirected → hermetic).

setup() {
  load helpers
  quartet_setup
}

SCRIPT="scripts/reconcile-skills.sh"
run_reconcile() { QUARTET_DIR="$QUARTET_ROOT" bash "$QUARTET_ROOT/$SCRIPT" "$@"; }

# generic_skills — the list reconcile targets, read the same way it does.
generic_skills() {
  grep -m1 -oE 'GENERIC_SKILLS="[^"]*"' "$QUARTET_ROOT/install.sh" \
    | sed 's/^GENERIC_SKILLS="//;s/"$//'
}

@test "no --project and no --all exits 2" {
  run run_reconcile
  [ "$status" -eq 2 ]
}

@test "unknown arg exits 2" {
  run run_reconcile --bogus
  [ "$status" -eq 2 ]
}

@test "creates a missing generic-skill symlink for Claude/Hermes and Codex" {
  P="$(make_fixture_project rc1)"
  mkdir -p "$P/.claude/skills"
  # a skill that must exist after reconcile
  local one; one="$(generic_skills | awk '{print $1}')"
  [ ! -e "$P/.claude/skills/$one" ]
  run run_reconcile --project "$P"
  [ "$status" -eq 0 ]
  [ -L "$P/.claude/skills/$one" ]
  [ "$(readlink -f "$P/.claude/skills/$one")" = "$(readlink -f "$QUARTET_ROOT/skills/$one")" ]
  [ -L "$P/.agents/skills/$one" ]
  [ "$(readlink -f "$P/.agents/skills/$one")" = "$(readlink -f "$QUARTET_ROOT/skills/$one")" ]
}

@test "does NOT clobber a real (non-symlink) skill dir" {
  P="$(make_fixture_project rc2)"
  local one; one="$(generic_skills | awk '{print $1}')"
  mkdir -p "$P/.claude/skills/$one"          # a real dir the operator owns
  printf 'mine\n' > "$P/.claude/skills/$one/keep.md"
  run run_reconcile --project "$P"
  [ "$status" -eq 0 ]
  [ ! -L "$P/.claude/skills/$one" ]          # still a real dir
  [ -f "$P/.claude/skills/$one/keep.md" ]    # content intact
}

@test "is idempotent — second run reports up-to-date, changes nothing" {
  P="$(make_fixture_project rc3)"
  run_reconcile --project "$P" >/dev/null
  run run_reconcile --project "$P"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q "up-to-date"
}

@test "--all discovers a project from a unit's --project arg and relinks it" {
  P="$(make_fixture_project rc4)"
  mkdir -p "$HOME/.config/systemd/user"
  printf 'ExecStart=/bin/bash %s/agents/scribe/runner.sh --project %s --mode nightly\n' \
    "$QUARTET_ROOT" "$P" > "$HOME/.config/systemd/user/rc4-chronicler.service"
  local one; one="$(generic_skills | awk '{print $1}')"
  run run_reconcile --all
  [ "$status" -eq 0 ]
  [ -L "$P/.claude/skills/$one" ]
  [ -L "$P/.agents/skills/$one" ]
}

@test "--all discovers a project from a launchd plist and relinks it" {
  P="$(make_fixture_project rc5)"
  export SHIPYARD_SCHEDULER=launchd
  mkdir -p "$HOME/Library/LaunchAgents"
  cat >"$HOME/Library/LaunchAgents/rc5-release.plist" <<EOF
<plist><dict><key>ProgramArguments</key><array>
<string>/bin/bash</string>
<string>$QUARTET_ROOT/agents/release/runner.sh</string>
<string>--project</string>
<string>$P</string>
</array></dict></plist>
EOF
  local one; one="$(generic_skills | awk '{print $1}')"
  run run_reconcile --all
  [ "$status" -eq 0 ]
  [ -L "$P/.claude/skills/$one" ]
  [ -L "$P/.agents/skills/$one" ]
}

@test "--all leaves projects alone when their jobs run a different checkout" {
  # A scratch clone or git worktree of this repo shares the scheduler dir. Its
  # post-commit hook must not repoint the fleet at the copy.
  P="$(make_fixture_project rc6)"
  mkdir -p "$HOME/.config/systemd/user"
  printf 'ExecStart=/bin/bash /somewhere/else/shipyard/agents/scribe/runner.sh --project %s --mode nightly\n' \
    "$P" > "$HOME/.config/systemd/user/rc6-chronicler.service"
  local one; one="$(generic_skills | awk '{print $1}')"
  mkdir -p "$P/.claude/skills"
  ln -s /somewhere/else/shipyard/skills/"$one" "$P/.claude/skills/$one"

  run run_reconcile --all
  [ "$status" -eq 0 ]
  [ "$(readlink "$P/.claude/skills/$one")" = "/somewhere/else/shipyard/skills/$one" ]
  [ ! -e "$P/.agents/skills/$one" ]
}

@test "--all (launchd) leaves projects alone when their jobs run a different checkout" {
  P="$(make_fixture_project rc7)"
  export SHIPYARD_SCHEDULER=launchd
  mkdir -p "$HOME/Library/LaunchAgents"
  cat >"$HOME/Library/LaunchAgents/rc7-release.plist" <<EOF
<plist><dict><key>ProgramArguments</key><array>
<string>/bin/bash</string>
<string>/somewhere/else/shipyard/agents/release/runner.sh</string>
<string>--project</string>
<string>$P</string>
</array></dict></plist>
EOF
  local one; one="$(generic_skills | awk '{print $1}')"
  run run_reconcile --all
  [ "$status" -eq 0 ]
  [ ! -e "$P/.claude/skills/$one" ]
}

@test "a new link the project neither tracks nor ignores never shows in git status" {
  P="$(make_fixture_project rc8)"
  [ -z "$(git -C "$P" status --porcelain)" ]
  run run_reconcile --project "$P"
  [ "$status" -eq 0 ]
  [ -z "$(git -C "$P" status --porcelain)" ]
  # idempotent: a second run adds no duplicate exclude lines
  local n; n="$(wc -l <"$P/.git/info/exclude")"
  run_reconcile --project "$P" >/dev/null
  [ "$(wc -l <"$P/.git/info/exclude")" = "$n" ]
}

@test "links already on disk but showing as untracked are taken out of git status" {
  P="$(make_fixture_project rc9)"
  run_reconcile --project "$P" >/dev/null
  : >"$P/.git/info/exclude"
  [ -n "$(git -C "$P" status --porcelain)" ]
  run_reconcile --project "$P" >/dev/null
  [ -z "$(git -C "$P" status --porcelain)" ]
}

@test "links of a project in a subfolder stay out of git status, and are excluded once" {
  P="$(make_fixture_project rc11)"
  mkdir -p "$P/pkg/.agents"; echo x >"$P/pkg/.agents/release.md"
  git -C "$P" add pkg; git -C "$P" commit -qm "a package"
  run_reconcile --project "$P/pkg" >/dev/null
  [ -z "$(git -C "$P" status --porcelain)" ]
  local n; n="$(wc -l <"$P/.git/info/exclude")"
  run_reconcile --project "$P/pkg" >/dev/null
  [ "$(wc -l <"$P/.git/info/exclude")" = "$n" ]
}

@test "guard: a tracked link stays tracked and --dry-run excludes nothing" {
  P="$(make_fixture_project rc10)"
  run run_reconcile --project "$P" --dry-run
  [ "$status" -eq 0 ]
  ! grep -q "skills" "$P/.git/info/exclude" 2>/dev/null || false
  [ ! -e "$P/.claude/skills" ]

  local one; one="$(generic_skills | awk '{print $1}')"
  mkdir -p "$P/.claude/skills"
  ln -s "$QUARTET_ROOT/skills/$one" "$P/.claude/skills/$one"
  git -C "$P" add ".claude/skills/$one" && git -C "$P" commit -qm "track link"
  run_reconcile --project "$P" >/dev/null
  ! grep -qx "/.claude/skills/$one" "$P/.git/info/exclude" || false
  git -C "$P" ls-files --error-unmatch ".claude/skills/$one" >/dev/null
}

@test "--all gets past projects that keep their own bug-audit, and reaches the rest" {
  mkdir -p "$HOME/.config/shipyard"
  local core; core="$(cd "$QUARTET_ROOT" && pwd -P)"
  folder="$(make_fixture_project "a own folder")"
  linked="$(make_fixture_project "b linked")"
  plain="$(make_fixture_project "c plain")"
  for p in "$folder" "$linked" "$plain"; do
    printf '%s\t%s\n' "$core" "$p" >>"$HOME/.config/shipyard/projects"
  done
  mkdir -p "$folder/.claude/skills/bug-audit" "$linked/.agents/skills/bug-audit" "$linked/.claude/skills"
  echo "folder audit" >"$folder/.claude/skills/bug-audit/SKILL.md"
  echo "linked audit" >"$linked/.agents/skills/bug-audit/SKILL.md"
  ln -s ../../.agents/skills/bug-audit "$linked/.claude/skills/bug-audit"

  for pass in first second; do
    run run_reconcile --all
    echo "$pass: $output"
    [ "$status" -eq 0 ]
    grep -Fxq "folder audit" "$folder/.claude/skills/bug-audit/SKILL.md"
    [ ! -e "$folder/.agents/skills/bug-audit" ]
    grep -Fxq "linked audit" "$linked/.claude/skills/bug-audit/SKILL.md"
    [ "$(printf '%s\n' "$output" | grep -c 'move its scripts and notes into')" -eq 4 ]
    for p in "$folder" "$linked" "$plain"; do
      [ "$(readlink -f "$p/.claude/skills/bugfix")" = "$core/skills/bugfix" ]
    done
    [ "$(readlink -f "$plain/.claude/skills/bug-audit")" = "$core/skills/bug-audit" ]
  done

  # The printed command works as printed, spaces in the path included.
  switch="$(printf '%s\n' "$output" | sed -n 's/.*, then run: //p' | head -n 1)"
  rm -r "$folder/.claude/skills/bug-audit"
  make_stub systemctl 0; make_stub gh 0; make_stub claude 0
  printf 'project_name = "own"\n[install]\nlevel = 0\n' >"$folder/.agents/config.toml"
  run eval "$switch"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(readlink -f "$folder/.claude/skills/bug-audit")" = "$core/skills/bug-audit" ]
}
