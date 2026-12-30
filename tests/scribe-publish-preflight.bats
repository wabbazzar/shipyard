#!/usr/bin/env bats
#
# scribe-publish-preflight.bats -- the docs crew checks where its commit can go
# BEFORE running, so it never leaves a commit on someone's feature branch and
# never reports a failure because a human has unpushed work on trunk. Replays
# the three failed runs of 2026-12-05/06: a checkout on a feature branch, and
# local trunk ahead of origin (twice).

setup() {
  load helpers
  quartet_setup
  P="$(make_git_topology "$BATS_TEST_TMPDIR/topo" main)"
  NAME=pre
  mkdir -p "$P/.agents" "$P/tmp" "$P/docs"
  sed "s/__PROJECT_NAME__/$NAME/g" "$FIXTURES_DIR/branch-present.toml" >"$P/.agents/config.toml"
  cat >>"$P/.agents/config.toml" <<'TOML'

[scribe]
content_paths = ["docs"]
auto_commit = true
publish = "pr"
TOML
  for a in release build medic scribe design; do printf '# %s\n' "$a" >"$P/.agents/$a.md"; done
  printf 'tmp/\n' >"$P/.gitignore"
  echo "v1" >"$P/docs/guide.md"
  git -C "$P" add -A && git -C "$P" commit -qm "fixture: docs + agents" && git -C "$P" push -q origin main
  export P NAME
  # The model edits one doc and reports a pass.
  make_stub_script claude '
echo "refreshed" >> "$P/docs/guide.md"
[ -n "${SCRIBE_STUB_NEW_FILE:-}" ] && echo "new page" > "$P/docs/new-page.md"
printf "{\"pass\":true}\n" > "$P/tmp/$NAME-scribe-result.json"
printf "%s\n" "{\"result\":\"fixture\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}"'
  make_stub_script gh '
case "$1 $2" in
  "pr create") echo "https://example.invalid/pull/7" ;;
  "pr list") echo "[]" ;;
esac
exit 0'
}

job_end() { events_json | jq -c 'select(.event=="job.end")' | tail -1; }

@test "on trunk and in sync: the refresh still goes out as a PR and trunk is left clean" {
  run run_runner scribe "$P" --mode daily
  [ "$status" -eq 0 ]
  [ "$(job_end | jq -r '.status')" = "ok" ]
  [ "$(job_end | jq -r '.commit_outcome')" = "pr_opened" ]
  [ -z "$(git -C "$P" status --porcelain)" ]
  [ "$(git -C "$P" rev-parse HEAD)" = "$(git -C "$P" rev-parse origin/main)" ]
}

@test "checkout on a feature branch: skipped before the model runs, nothing committed there" {
  git -C "$P" checkout -q -b fix/todo-delete-race
  before="$(git -C "$P" rev-parse HEAD)"

  run run_runner scribe "$P" --mode daily
  [ "$status" -eq 0 ]
  [ "$(job_end | jq -r '.status')" = "skipped" ]
  [ "$(job_end | jq -r '.reason')" = "not_on_trunk" ]
  [ "$(stub_calls claude)" = "0" ]
  # The person's branch and tree are exactly as they left them.
  [ "$(git -C "$P" rev-parse HEAD)" = "$before" ]
  [ -z "$(git -C "$P" status --porcelain)" ]
}

@test "local trunk ahead of origin: the refresh stays on local trunk, run is ok, nothing published" {
  echo "human work" >"$P/notes.txt"
  git -C "$P" add notes.txt && git -C "$P" commit -qm "unpushed human commit"
  origin_before="$(git -C "$P" rev-parse origin/main)"

  run run_runner scribe "$P" --mode daily
  [ "$status" -eq 0 ]
  [ "$(job_end | jq -r '.status')" = "ok" ]
  [ "$(job_end | jq -r '.commit_outcome')" = "committed_local_trunk_ahead" ]
  [ "$(git -C "$P" log -1 --format=%s | cut -c1-22)" = "scribe: nightly refres" ]
  [ -z "$(git -C "$P" status --porcelain)" ]
  # No branch pushed, no PR, the human commit is not published.
  [ "$(git -C "$P" ls-remote origin 'refs/heads/scribe/*' | wc -l | tr -d ' ')" = "0" ]
  [ "$(git -C "$P" ls-remote origin refs/heads/main | cut -f1)" = "$origin_before" ]
  ! grep -q 'pr create' "$SHIM_LOG/gh.argv" 2>/dev/null || false
}

# --- the tree is left as clean as it was found -------------------------------

@test "someone's uncommitted edit in content_paths: skipped, their edit untouched and not committed" {
  echo "half-written human edit" >>"$P/docs/guide.md"
  before="$(git -C "$P" rev-parse HEAD)"

  run run_runner scribe "$P" --mode daily
  [ "$status" -eq 0 ]
  [ "$(job_end | jq -r '.status')" = "skipped" ]
  [ "$(job_end | jq -r '.reason')" = "content_paths_dirty" ]
  [ "$(stub_calls claude)" = "0" ]
  [ "$(git -C "$P" rev-parse HEAD)" = "$before" ]
  grep -qx "half-written human edit" "$P/docs/guide.md"
}

@test "a run whose commit fails leaves a clean tree and keeps its output as a patch" {
  printf '#!/bin/sh\nexit 1\n' >"$P/.git/hooks/pre-commit"; chmod +x "$P/.git/hooks/pre-commit"
  export SCRIBE_STUB_NEW_FILE=1

  run run_runner scribe "$P" --mode daily
  [ "$status" -eq 0 ]
  [ "$(job_end | jq -r '.status')" = "fail" ]
  [ "$(job_end | jq -r '.commit_outcome')" = "commit_failed" ]
  [ "$(job_end | jq -r '.uncommitted')" = "set_aside" ]
  [ -z "$(git -C "$P" status --porcelain)" ]
  [ ! -e "$P/docs/new-page.md" ]
  [ "$(cat "$P/docs/guide.md")" = "v1" ]
  grep -q '^+refreshed' "$P/tmp/$NAME-scribe-uncommitted.patch"
  grep -q 'new-page.md' "$P/tmp/$NAME-scribe-uncommitted.patch"
}

@test "guard: a successful run reports nothing set aside" {
  run run_runner scribe "$P" --mode daily
  [ "$(job_end | jq -r '.uncommitted // "none"')" = "none" ]
  [ ! -e "$P/tmp/$NAME-scribe-uncommitted.patch" ]
}
