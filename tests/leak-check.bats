#!/usr/bin/env bats
#
# leak-check.bats — scripts/leak-check.sh must catch a planted example of every
# rule it has ever had. The private-key pattern starts with a dash, so grep read
# it as an option, failed, and the hidden error read as "clean" (2026-06 to
# 2026-12). The scan itself is kit/gates/shipyard-gates.py (gate-kit.bats).
# Samples are assembled at run time so this file never holds a real match.

setup() {
  load helpers
  quartet_setup
  REPO="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$REPO/scripts" "$REPO/kit/gates"
  cp "$QUARTET_ROOT/scripts/leak-check.sh" "$REPO/scripts/"
  cp "$QUARTET_ROOT/kit/gates/shipyard-gates.py" "$REPO/kit/gates/"
  git -C "$REPO" init -q
}

plant() { # <text> — track one file holding only <text>
  printf '%s\n' "$1" >"$REPO/planted.txt"
  git -C "$REPO" add planted.txt
}

sample_for() {
  local a20="abcdefghijklmnopqrst"
  case "$1" in
    real-phone-number) printf '+1%s' 2065559876 ;;
    home-path)         printf '/%s/%s/code' home alice ;;
    private-email)     printf 'alice@%s.com' gmail ;;
    tailnet-host)      printf 'box.tail1234.%s.net' ts ;;
    anthropic-key)     printf 'sk-%s-%s' ant "$a20" ;;
    openai-key)        printf 'sk-%s%s' "$a20" "$a20" ;;
    github-token)      printf '%s_%s' ghp "$a20" ;;
    aws-key)           printf '%s%s' AKIA ABCDEFGHIJKLMNOP ;;
    slack-token)       printf '%s-%s' xoxb 1234567890ab ;;
    private-key)       printf -- '-----BEGIN RSA %s KEY-----' PRIVATE ;;
    signal-uuid-pair)  printf '%s: 01234567-89ab-cdef-0123-456789abcdef' sourceUuid ;;
    *) return 1 ;;
  esac
}

@test "leak-check: every rule catches a planted example and never prints it" {
  local name sample missed=""
  for name in real-phone-number home-path private-email tailnet-host anthropic-key openai-key \
      github-token aws-key slack-token private-key signal-uuid-pair; do
    sample="$(sample_for "$name")"
    plant "$sample"
    run bash "$REPO/scripts/leak-check.sh"
    if [ "$status" -ne 1 ] || ! grep -qF "[$name] planted.txt:1" <<<"$output"; then missed+=" $name"; fi
    if grep -qF -- "$sample" <<<"$output"; then missed+=" $name(printed)"; fi
  done
  echo "missed=[$missed ]"
  [ -z "$missed" ]
}

@test "leak-check: ordinary text passes" {
  plant "nothing to see here: /home/user, user@example.com, +15555550100"
  run bash "$REPO/scripts/leak-check.sh"
  [ "$status" -eq 0 ]
}

@test "leak-check: a scan that cannot run fails the check instead of passing it" {
  plant "nothing to see here"
  mv "$REPO/.git" "$REPO/not-git"
  run env GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR" bash "$REPO/scripts/leak-check.sh"
  [ "$status" -eq 2 ]
  mv "$REPO/not-git" "$REPO/.git"
  rm "$REPO/kit/gates/shipyard-gates.py"
  run bash "$REPO/scripts/leak-check.sh"
  [ "$status" -eq 2 ]
}

@test "leak-check: a line with leak-allow passes, and is counted" {
  plant "$(sample_for aws-key)  # leak-allow"
  run bash "$REPO/scripts/leak-check.sh"
  [ "$status" -eq 0 ]
  grep -q "allowed: 1" <<<"$output"
  grep -q "leak-check: clean" <<<"$output"
}

@test "leak-check: works from any folder, and reads unstaged edits of tracked files" {
  plant "nothing to see here"
  sample_for aws-key >"$REPO/planted.txt"
  cd /
  run bash "$REPO/scripts/leak-check.sh"
  [ "$status" -eq 1 ]
  grep -qF "[aws-key] planted.txt:1" <<<"$output"
}

@test "leak-check --staged: reads what is staged, not the edited working copy" {
  plant "$(sample_for aws-key)"
  printf 'cleaned up after staging\n' >"$REPO/planted.txt"
  run bash "$REPO/scripts/leak-check.sh" --staged
  [ "$status" -eq 1 ]
  grep -q "\[aws-key\] planted.txt:" <<<"$output"
}

@test "leak-check --staged: ignores an unstaged edit" {
  plant "nothing to see here"
  sample_for aws-key >"$REPO/planted.txt"
  run bash "$REPO/scripts/leak-check.sh" --staged
  [ "$status" -eq 0 ]
}
