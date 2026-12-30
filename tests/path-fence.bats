#!/usr/bin/env bats
#
# path-fence.bats: agents/lib/path-fence.py decides whether a branch stayed
# inside [build] forbidden_paths and in_scope_paths. Exit 0 inside, 1 outside
# (names the files), 2 cannot tell. The builds that use it are build-worktree.bats.

setup() {
  load helpers
  quartet_setup
  FENCE="$QUARTET_ROOT/agents/lib/path-fence.py"
  R="$BATS_TEST_TMPDIR/my repo"
  mkdir -p "$R/.agents" "$R/src/routes/[id]" "$R/server/data" "$R/docs"
  config 'forbidden_paths = ["server/auth.py", "server/data/**", "*.db", "src/routes/[id]/**", "vault/keys/**"]'
  echo 1 >"$R/server/auth.py"; echo 1 >"$R/server/app.py"; echo 1 >"$R/server/data/keep"
  echo 1 >"$R/src/routes/[id]/page"; echo 1 >"$R/src/i.js"; echo 1 >"$R/docs/a.md"
  git -C "$R" init -q -b main
  git -C "$R" add -A
  git -C "$R" commit -qm base
  git -C "$R" checkout -q -b work
}

config() { printf '[build]\n%s\n' "$1" >"$R/.agents/config.toml"; }
commit() { git -C "$R" add -A && git -C "$R" commit -qm "${1:-change}"; }
fence() { run python3 "$FENCE" --repo "$R" --base main --head HEAD "$@"; echo "status=$status: $output"; }

@test "a branch that stays inside passes" {
  echo 2 >"$R/server/app.py"; echo new >"$R/src/new.js"; git -C "$R" rm -q docs/a.md; commit
  fence
  [ "$status" -eq 0 ]
}

@test "editing, adding, deleting or replacing a forbidden file is refused and named" {
  local change
  for change in \
    'echo 2 >server/auth.py|server/auth.py' \
    'rm server/auth.py|server/auth.py' \
    'chmod +x server/auth.py|server/auth.py' \
    'ln -sf app.py server/auth.py|server/auth.py' \
    'mkdir -p deep/er && echo x >deep/er/users.db|deep/er/users.db' \
    'rm -r server/data && ln -s /live/data server/data|server/data' \
    'ln -s /elsewhere vault|vault'; do
    git -C "$R" checkout -q -B work main
    (cd "$R" && eval "${change%|*}"); commit
    fence
    [ "$status" -eq 1 ]
    grep -qF "${change##*|}: forbidden_paths has" <<<"$output"
  done
}

@test "a rename counts as both names: out of a forbidden path and into one" {
  git -C "$R" mv server/auth.py src/helper.py; commit
  fence
  [ "$status" -eq 1 ]
  [[ "$output" == *"server/auth.py"* ]]
  git -C "$R" checkout -q -B work main
  git -C "$R" mv src/i.js server/data/i.js; commit
  fence
  [ "$status" -eq 1 ]
  [[ "$output" == *"server/data/i.js"* ]]
}

@test "with in_scope_paths every changed file must be inside; forbidden still wins" {
  git -C "$R" checkout -q main
  config 'in_scope_paths = ["src/**", "server/**"]
forbidden_paths = ["server/auth.py"]'; commit
  git -C "$R" checkout -q -B work
  echo 2 >"$R/src/i.js"; commit
  fence
  [ "$status" -eq 0 ]
  echo 2 >"$R/docs/a.md"; commit
  fence
  [ "$status" -eq 1 ]
  [[ "$output" == *"docs/a.md"*"in_scope_paths"* ]]
  [[ "$output" != *"src/i.js"* ]]
  fence --allow docs/a.md
  [ "$status" -eq 0 ]
  echo 2 >"$R/server/auth.py"; commit
  fence --allow docs/a.md --allow server/auth.py
  [ "$status" -eq 1 ]
}

@test "src/ in in_scope_paths is the folder at the top, not every folder called src" {
  git -C "$R" checkout -q main; config 'in_scope_paths = ["src/"]'; commit
  git -C "$R" checkout -q -B work
  mkdir -p "$R/src/deep/src"; echo 2 >"$R/src/i.js"; echo 1 >"$R/src/deep/src/a.js"; commit
  fence
  [ "$status" -eq 0 ]
  mkdir -p "$R/infra/src"; echo 1 >"$R/infra/src/new.tf"; commit
  fence
  [ "$status" -eq 1 ]
  [[ "$output" == "infra/src/new.tf: not in in_scope_paths" ]]
}

@test "the fence itself is out of bounds with nothing configured, however it is changed" {
  local change
  for change in 'echo "# x" >>.agents/config.toml' 'git rm -q .agents/config.toml' \
    'git mv .agents/config.toml src/config.toml' \
    'mv .agents moved && ln -s moved .agents'; do
    git -C "$R" checkout -q -B work main
    config 'in_scope_paths = ["**"]'; commit; git -C "$R" branch -f loose
    (cd "$R" && eval "$change"); commit
    run python3 "$FENCE" --repo "$R" --base loose --head HEAD --config - <<<'{"build":{"in_scope_paths":["**"]}}'
    echo "$change: status=$status: $output"
    [ "$status" -eq 1 ]
    [[ "$output" == *".agents"* ]]
  done
}

@test "a fence that git does not track cannot be slipped in or replaced by a branch" {
  git -C "$R" checkout -q main
  git -C "$R" rm -rq --cached .agents; echo .agents/ >"$R/.gitignore"; commit
  git -C "$R" checkout -q -B work
  echo 2 >"$R/server/auth.py"; commit
  fence
  [ "$status" -eq 1 ]
  git -C "$R" checkout -q -B work main
  git -C "$R" add -f .agents/config.toml; commit
  fence
  [ "$status" -eq 1 ]
  [[ "$output" == *".agents/config.toml"* ]]
}

@test "when the fence is a link, the file it points to is the fence" {
  git -C "$R" checkout -q main
  mkdir "$R/conf"; git -C "$R" mv .agents/config.toml conf/shipyard.toml
  ln -s ../conf/shipyard.toml "$R/.agents/config.toml"; commit
  git -C "$R" checkout -q -B work
  config 'forbidden_paths = []'; commit
  fence --config - <<<'{}'
  [ "$status" -eq 1 ]
  [[ "$output" == *"conf/shipyard.toml"* ]]
}

@test "the gate script and its workflow are out of bounds with nothing configured, however they are changed" {
  local change
  git -C "$R" checkout -q main; config ''
  mkdir -p "$R/scripts" "$R/.github/workflows"
  echo 1 >"$R/scripts/shipyard-gates.py"; echo 1 >"$R/scripts/build.sh"
  echo 1 >"$R/.github/workflows/shipyard-gates.yml"; echo 1 >"$R/.github/workflows/test.yml"; commit
  for change in \
    'echo 2 >scripts/shipyard-gates.py|scripts/shipyard-gates.py' \
    'chmod +x scripts/shipyard-gates.py|scripts/shipyard-gates.py' \
    'git mv scripts tools|scripts/shipyard-gates.py' \
    'git rm -rq scripts; ln -s /elsewhere scripts|scripts' \
    'echo 2 >.github/workflows/shipyard-gates.yml|.github/workflows/shipyard-gates.yml' \
    'git rm -q .github/workflows/shipyard-gates.yml|.github/workflows/shipyard-gates.yml' \
    'git rm -rq .github; echo x >.github|.github'; do
    git -C "$R" checkout -q -f -B work main
    (cd "$R" && eval "${change%|*}"); commit
    fence --config - <<<'{"build":{"in_scope_paths":["**"]}}'
    [ "$status" -eq 1 ]
    grep -F "${change##*|}: " <<<"$output"
  done
  # What lies beside them may change.
  git -C "$R" checkout -q -f -B work main
  echo 2 >"$R/scripts/build.sh"; echo 2 >"$R/.github/workflows/test.yml"; echo 1 >"$R/scripts/shipyard-gates.md"; commit
  fence
  [ "$status" -eq 0 ]
  run python3 "$FENCE" --repo "$R" --explain
  [[ "$output" == *"scripts/shipyard-gates.py"* && "$output" == *".github/workflows/shipyard-gates.yml"* ]]
  # A project that has neither yet does not get a home-made one from a build.
  git -C "$R" checkout -q -f -B work main~1
  mkdir -p "$R/scripts"; echo 'print("fine")' >"$R/scripts/shipyard-gates.py"; commit
  fence
  [ "$status" -eq 1 ]
}

@test "a link, a submodule or a file in place of a folder is caught behind a wildcard, and ordinary files are not" {
  local change
  git -C "$R" checkout -q main
  config 'forbidden_paths = ["server/*/build/**", "apps/**/keys/**", "*.db", "**/vault/**"]'
  mkdir -p "$R/server/app" "$R/apps/one/two" "$R/lib"
  echo 1 >"$R/server/app/main.py"; echo 1 >"$R/apps/one/two/a"; echo 1 >"$R/apps/one/b"; echo 1 >"$R/README.md"; ln -s README.md "$R/lib/link"; commit
  for change in \
    'git rm -rq server/app; ln -s /tmp server/app|server/app: forbidden_paths has server/*/build/**' \
    'git rm -rq server/app; echo x >server/app|server/app: forbidden_paths has server/*/build/**' \
    'git update-index --add --cacheinfo "160000,$(git rev-parse HEAD),server/sub"|server/sub: forbidden_paths has server/*/build/**' \
    'git rm -rq apps/one/two; ln -s /tmp apps/one/two|apps/one/two: forbidden_paths has apps/**/keys/**' \
    'git rm -rq server; ln -s /tmp server|server: forbidden_paths has server/*/build/**'; do
    git -C "$R" checkout -q -f -B work main
    (cd "$R" && eval "${change%|*}")
    if [[ "$change" == *cacheinfo* ]]; then git -C "$R" commit -qm submodule; else commit; fi
    fence
    [ "$status" -eq 1 ]
    grep -xF "${change##*|}" <<<"$output"
  done
  # None of these can hold a build/ folder, and none of them is one.
  git -C "$R" checkout -q -f -B work main
  echo 2 >"$R/server/app.py"; echo 1 >"$R/server/new.py"; echo 2 >"$R/server/app/main.py"; echo 2 >"$R/apps/one/two/a"
  echo 1 >"$R/apps/top"; echo 2 >"$R/README.md"; echo 1 >"$R/new-at-the-top"; ln -sf ../docs/a.md "$R/lib/link"
  git -C "$R" rm -q docs/a.md; mkdir -p "$R/docs/a.md"; echo 1 >"$R/docs/a.md/now-a-folder"; commit
  fence
  [ "$status" -eq 0 ]
}

@test "patterns mean what the prompt says they mean" {
  run python3 - "$FENCE" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("fence", sys.argv[1])
fence = importlib.util.module_from_spec(spec); spec.loader.exec_module(fence)
table = [
    ("server/auth.py", "server/auth.py", True), ("server/auth.py", "server/auth.pyc", False),
    ("server/auth.py", "x/server/auth.py", False), ("/server/auth.py", "server/auth.py", True),
    ("./server/auth.py", "server/auth.py", True),
    ("Makefile", "Makefile", True), ("Makefile", "sub/Makefile", True), ("/Makefile", "sub/Makefile", False),
    ("*.db", "a.db", True), ("*.db", "a/b/c.db", True), ("*.db", "a.dbx", False),
    ("data/**", "data/a/b", True), ("data/**", "data", True), ("data/**", "xdata/a", False),
    ("data/**", "src/data/a", False), ("data", "src/data/a", True), ("data/", "data/a", True),
    ("data/", "src/data/a", False), ("src/lib/", "src/lib/a", True), ("src/lib/", "x/src/lib/a", False),
    ("aws", "aws/x/y", True), ("server/data", "server/data/live.sqlite", True),
    ("src/*.js", "src/a.js", True), ("src/*.js", "src/lib/a.js", False),
    ("src/**/*.js", "src/a.js", True), ("src/**/*.js", "src/x/y/a.js", True),
    ("**/secret/**", "a/b/secret/c", True), ("**", "anything/at/all", True),
    ("server/*/build/**", "server/app/build/x", True), ("server/*/build/**", "server/app/main.py", False),
    ("server/*/build/**", "server/app.py", False), ("a?.txt", "ab.txt", True), ("a?.txt", "a/b.txt", False),
    ("src/routes/[id]/**", "src/routes/[id]/page", True), ("src/routes/[id]/**", "src/routes/i/page", False),
    ("my docs/**", "my docs/a b.md", True),
]
bad = [row for row in table if fence.matches(row[0], row[1]) is not row[2]]
print(bad)
sys.exit(bool(bad))
PY
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "a pattern it cannot honour stops everything and says how to write it" {
  local pattern
  echo 2 >"$R/src/i.js"; commit
  for pattern in 'src/{a,b}/**' '!src/keep' 'src\\auth' '' ' data/**' 'src/**.js' '../other/**' '/'; do
    run python3 "$FENCE" --repo "$R" --base main --head HEAD --config - \
      <<<"$(jq -n --arg p "$(printf '%b' "$pattern")" '{build:{forbidden_paths:[$p]}}')"
    echo "'$pattern': status=$status: $output"
    [ "$status" -eq 2 ]
    [[ "$output" == *"forbidden_paths"* ]]
  done
}

@test "anything it cannot read is 'cannot tell', never inside and never outside" {
  local broken
  echo 2 >"$R/src/i.js"; commit
  fence; [ "$status" -eq 0 ]
  for broken in '"server/**"' '[1]' '{}'; do
    config "forbidden_paths = $broken"
    fence
    [ "$status" -eq 2 ]
  done
  echo 'build = "nonsense"' >"$R/.agents/config.toml"; fence; [ "$status" -eq 2 ]
  echo 'not toml [' >"$R/.agents/config.toml"; fence; [ "$status" -eq 2 ]
  rm "$R/.agents/config.toml"; fence; [ "$status" -eq 2 ]
  git -C "$R" checkout -q -- .agents
  fence --config - <<<'not json'; [ "$status" -eq 2 ]
  run python3 "$FENCE" --repo "$R" --base nowhere --head HEAD; [ "$status" -eq 2 ]
  run python3 "$FENCE" --repo "$R" --base main --head nowhere; [ "$status" -eq 2 ]
  run python3 "$FENCE" --repo "$BATS_TEST_TMPDIR" --base main --head HEAD; [ "$status" -eq 2 ]
  cp -R "$R/.agents" "$R/src/"
  run python3 "$FENCE" --repo "$R/src" --base main --head HEAD; [ "$status" -eq 2 ]
  rm -r "$R/src/.agents"
  run python3 "$FENCE" --repo "$R" --base main; [ "$status" -eq 2 ]
  git -C "$R" checkout -q --orphan unrelated; git -C "$R" commit -qm unrelated
  fence
  [ "$status" -eq 2 ]
  # Python itself failing exits 1 by default, which would read as "outside".
  run env PATH="$BATS_TEST_TMPDIR/none" "$(command -v python3)" "$FENCE" --repo "$R" --base main --head HEAD
  [ "$status" -eq 2 ]
}

@test "work that others put on the trunk is not blamed on the branch" {
  echo 2 >"$R/src/i.js"; commit
  git -C "$R" checkout -q main; echo 9 >"$R/server/auth.py"; commit theirs
  git -C "$R" checkout -q work
  fence
  [ "$status" -eq 0 ]
  git -C "$R" merge -q --no-edit main
  fence
  [ "$status" -eq 0 ]
}

@test "the config committed at the base counts too, so a stale checkout cannot loosen the fence" {
  echo 2 >"$R/server/auth.py"; commit
  config 'forbidden_paths = []'
  fence
  [ "$status" -eq 1 ]
  [[ "$output" == *"server/auth.py"* ]]
  git -C "$R" checkout -q -- .agents
  # The other way round: a tighter fence on disk, not pushed yet, also counts.
  git -C "$R" checkout -q -B work main; echo 2 >"$R/docs/a.md"; commit
  config 'forbidden_paths = ["docs/**"]'
  fence
  [ "$status" -eq 1 ]
}

@test "odd file names are matched and printed on one line" {
  mkdir -p "$R/server/data/a b"
  printf x >"$R/server/data/a b/new"$'\n'"line 'q' \"é\".txt"; commit
  fence
  [ "$status" -eq 1 ]
  [[ "$output" == *"server/data/a b/new\\nline"* ]]
}

@test "the caller's git settings and local history edits do not change the answer" {
  git -C "$R" config diff.renames copies
  git -C "$R" config diff.ignoreSubmodules all
  git -C "$R" config core.quotePath true
  echo 2 >"$R/server/auth.py"; commit forbidden
  # git replace hides the change here, but a push sends the real commit.
  git -C "$R" replace -f HEAD "$(git -C "$R" commit-tree -p main -m clean 'main^{tree}')"
  fence
  [ "$status" -eq 1 ]
  # So does a graft that makes the trunk look like it already has the change.
  git -C "$R" replace -d HEAD
  mkdir -p "$R/.git/info"; echo "$(git -C "$R" rev-parse main) $(git -C "$R" rev-parse HEAD)" >"$R/.git/info/grafts"
  fence
  [ "$status" -eq 1 ]
  rm "$R/.git/info/grafts"
  git init -q -b main "$BATS_TEST_TMPDIR/sub"; git -C "$BATS_TEST_TMPDIR/sub" commit -q --allow-empty -m sub
  git -C "$R" checkout -q -f -B work main
  git -C "$R" update-index --add --cacheinfo "160000,$(git -C "$BATS_TEST_TMPDIR/sub" rev-parse HEAD),server/data/sub"
  git -C "$R" commit -qm submodule
  fence
  [ "$status" -eq 1 ]
  [[ "$output" == *"server/data/sub"* ]]
}

@test "--explain prints the rules a model has to follow, from the same config" {
  run python3 "$FENCE" --repo "$R" --explain --allow docs/a.md
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *".agents/config.toml"* && "$output" == *"server/data/**"* && "$output" == *'*.db'* ]]
  [[ "$output" == *"any folder"* ]]
  [[ "$output" != *"docs/a.md"* ]]
  config 'in_scope_paths = ["src/**"]'
  run python3 "$FENCE" --repo "$R" --explain --allow docs/a.md --base main
  echo "$output"
  [[ "$output" == *"src/**"* && "$output" == *"docs/a.md"* && "$output" == *"server/auth.py"* ]]
}
