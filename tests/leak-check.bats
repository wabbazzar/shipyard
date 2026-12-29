#!/usr/bin/env bats
#
# leak-check.bats — every pattern in scripts/leak-check.sh must catch a planted
# example. The private-key pattern starts with a dash, so grep read it as an
# option, failed, and the hidden error read as "clean" (2026-06 to 2026-12).
# Samples are assembled at run time so this file never holds a real match.

setup() {
  load helpers
  quartet_setup
  REPO="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$REPO/scripts"
  cp "$QUARTET_ROOT/scripts/leak-check.sh" "$REPO/scripts/"
  git -C "$REPO" init -q
}

plant() { # <text> — track one file holding only <text>
  printf '%s\n' "$1" >"$REPO/planted.txt"
  git -C "$REPO" add planted.txt
}

sample_for() {
  local a20="abcdefghijklmnopqrst"
  case "$1" in
    real-phone-number) printf '+1%s' 2065550123 ;;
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

pattern_names() {
  sed -n "/^PATTERNS=(/,/^)/s/^ *'\([a-z-]*\)|.*/\1/p" "$QUARTET_ROOT/scripts/leak-check.sh"
}

@test "leak-check: every configured pattern catches a planted example" {
  local name sample checked=0 missed=""
  while IFS= read -r name; do
    sample="$(sample_for "$name")" || { echo "no planted sample for pattern '$name'"; return 1; }
    plant "$sample"
    run bash "$REPO/scripts/leak-check.sh"
    if [ "$status" -ne 1 ] || ! grep -q "\[$name\]" <<<"$output"; then missed+=" $name"; fi
    checked=$((checked + 1))
  done < <(pattern_names)
  echo "checked=$checked missed=[$missed ]"
  [ "$checked" -ge 11 ]
  [ -z "$missed" ]
}

@test "leak-check: ordinary text passes" {
  plant "nothing to see here: /home/user, user@example.com, +15555550100"
  run bash "$REPO/scripts/leak-check.sh"
  [ "$status" -eq 0 ]
}

@test "leak-check: a pattern grep cannot run fails the check instead of passing it" {
  fixture_replace_in_place "$REPO/scripts/leak-check.sh" "^PATTERNS=\\($" "PATTERNS=(\n    'broken|(unclosed'"
  plant "nothing to see here"
  run bash "$REPO/scripts/leak-check.sh"
  [ "$status" -eq 2 ]
  grep -q "broken" <<<"$output"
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
