#!/usr/bin/env bash
# run-tests.sh [-j N] [FILE...]: run bats files, N at a time (4). Without FILE, all of tests/, the largest first.
#
# The reasons for failures come last. Exit 0 when every test passed, 1 when one failed, 2 when nothing ran.
# `bats tests/` runs the same files one after another, which takes three times as long.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
jobs=4
if [ "${1:-}" = -j ]; then jobs="$2"; shift 2; fi
[ "$#" -gt 0 ] || set -- $(ls -S tests/*.bats)
[ "$#" -gt 0 ] && logs="$(mktemp -d)" || { echo "run-tests: nothing ran" >&2; exit 2; }
trap 'rm -rf "$logs"' EXIT

printf '%s\n' "$@" | xargs -P "$jobs" -I{} sh -c '
  if bats --tap "$2" >"$1/${2##*/}" 2>&1; then echo "ok $2"; else echo "FAILED $2"; echo "$2" >>"$1/failed"; fi' _ "$logs" {} || exit 1
if [ -e "$logs/failed" ]; then
  while read -r file; do printf '\n== %s\n' "$file"; grep -v '^ok ' "$logs/${file##*/}"; done <"$logs/failed"
fi
count() { cat "$logs"/*.bats | grep -c "$1"; }
skipped="$(count '^ok .*# skip')"
echo "$# files: $(($(count '^ok ') - skipped)) tests passed, $(count '^not ok ') failed, $skipped skipped"
[ ! -e "$logs/failed" ]
