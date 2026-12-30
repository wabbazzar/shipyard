#!/usr/bin/env bats
#
# gate-kit.bats: the commands of kit/gates/shipyard-gates.py, against real
# repositories and real pushes. What the installer does with the file is
# gate-kit-install.bats.

bats_require_minimum_version 1.5.0

setup() {
  load helpers
  quartet_setup
  GATES="$QUARTET_ROOT/kit/gates/shipyard-gates.py"
  R="$BATS_TEST_TMPDIR/my repo"
  O="$BATS_TEST_TMPDIR/origin.git"
  # Assembled here, so that this file never holds a real match.
  KEY="AK""IA""QWERTYUIOPASDFGH"
  git init -q -b main "$R"
  git init -q --bare -b main "$O"
  cd "$R"
  git remote add origin "$O"
}

gates() { run python3 "$GATES" "$@"; }

clean()   { echo "$output"; [ "$status" -eq 0 ]; }
hidden()  { [[ "$output" != *"$KEY"* ]]; }
blocked() { echo "$output"; [ "$status" -eq 1 ] && hidden && [[ "$output" == *"$1"* ]]; }
cannot()  { echo "$output"; [ "$status" -eq 2 ] && hidden && [[ "$output" == *"$1"* ]]; }

put() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" >"$1"; }

# commit <message> [<file> <content>]...
commit() {
  local message="$1"; shift
  while [ $# -gt 0 ]; do put "$1" "$2"; git add -- "$1"; shift 2; done
  git commit -q --allow-empty -m "$message"
}

# scan_pushes: git itself runs the scan as this repository's pre-push hook.
scan_pushes() {
  printf '#!/bin/sh\nexec python3 "%s" secrets --push "$@"\n' "$GATES" >.git/hooks/pre-push
  chmod +x .git/hooks/pre-push
}

# seed_remote <args>: how commits reached the remote before it had gates.
seed_remote() { git -c core.hooksPath=/dev/null push -q origin "$@"; }

on_remote() { git -C "$O" for-each-ref --format='%(refname:short)' | paste -sd, -; }

# ---------------------------------------------------------------------------
# Rules, profiles and exemptions
# ---------------------------------------------------------------------------

@test "self-test finds its example of every rule, and fails when any one rule stops working" {
  gates self-test
  clean
  run python3 - "$GATES" <<'PY'
import contextlib, importlib.util, io, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("gates", sys.argv[1])
gates = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gates)
rules = list(gates.RULES)
assert len(rules) >= 16, len(rules)
for index, (name, profile, _, example) in enumerate(rules):
    gates.RULES[index] = (name, profile, rb"(?!)", example)
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        code = gates.main(["self-test"])
    assert code == 1 and name in out.getvalue(), (name, code, out.getvalue())
    gates.RULES[index] = rules[index]
# Every prefix has an example of its own, so that none can stop working unseen.
prefixes = {"slack-token": [b"xox[", b"xoxc-", b"xoxd-", b"xapp-"], "private-file": [b"rc", b"tfvars"], "home-path": [b"/home/", b"/Users/"]}
for index, (name, profile, pattern, example) in enumerate(rules):
    for prefix in prefixes.get(name, []):
        assert prefix in pattern, (name, prefix)
        gates.RULES[index] = (name, profile, pattern.replace(prefix, b"#", 1), example)
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = gates.main(["self-test"])
        assert code == 1 and name in out.getvalue(), (name, prefix, code, out.getvalue())
    gates.RULES[index] = rules[index]
PY
  clean
}

@test "a finding names the file, line and rule and never shows the text" {
  put src/app.py $'one\ntwo\nkey = "'"$KEY"'"'
  git add .
  gates secrets --staged
  blocked 'LEAK [aws-key] src/app.py:3'
  gates secrets --tree
  blocked 'LEAK [aws-key] src/app.py:3'
  # A name that is itself a finding is not shown either.
  git rm -qf src/app.py
  put "backup-$KEY.txt" ordinary
  git add .
  gates secrets --staged
  blocked 'LEAK [aws-key]'
}

@test "the secrets profile leaves personal data alone; the public profile adds it" {
  put notes.md "/home/""alice and alice@""gmail.com and +1""3125559876 and box.tail1.ts"".net"
  git add .
  gates secrets --staged
  clean
  gates secrets --staged --profile public
  local rule
  for rule in home-path private-email real-phone-number tailnet-host; do blocked "[$rule] notes.md:1"; done
  put .agents/config.toml $'[gates]\nprofile = "public"'
  gates secrets --staged
  blocked "[home-path] notes.md:1"
}

@test "private file types are findings by name; examples, deletions and public keys are not" {
  local name
  for name in .env app/.env.production keys/server.pem id_ed25519 credentials.json; do
    put "$name" x
    git add -f -- "$name"
    gates secrets --staged
    blocked "LEAK [private-file] $name"
    git rm -qf --cached -- "$name"
  done
  put .env.example 'TOKEN='
  put id_ed25519.pub 'ssh-ed25519 AAAA'
  git add .env.example id_ed25519.pub
  gates secrets --staged
  clean
  git add -f .env && git commit -qm "old mistake" && git rm -q --cached .env
  gates secrets --staged
  clean
}

@test "passwords in URLs are findings; placeholders are not" {
  put a.txt "postgres://app:""Tr0ub4dor@db.example.com/app"
  git add .
  gates secrets --staged
  blocked "[credential-url] a.txt:1"
  [[ "$output" != *"Tr0ub4dor"* ]]
  cat >a.txt <<'EOF'
postgres://app:${DB_PASSWORD}@db/app
postgres://app:{password}@db/app
https://user:<password>@example.com
https://user:password@example.com
postgres://postgres:postgres@localhost/test
http://localhost:3000/@fs/x
git+ssh://git@github.com:owner/repo.git
EOF
  git add .
  gates secrets --staged
  clean
}

# passes <line>... and finds <rule> <line>...: what the scan says about each line, alone in a file.
passes() { for line in "$@"; do put a.txt "$line"; git add a.txt; gates secrets --staged; [ "$status" -eq 0 ] || { echo "refused: $line"; return 1; }; done; }
finds() { local rule="$1"; shift; for line in "$@"; do put a.txt "$line"; git add a.txt; gates secrets --staged; [[ "$status" -eq 1 && "$output" == *"LEAK [$rule] a.txt:1"* ]] || { echo "missed: $line"; return 1; }; done; }

@test "placeholders are not leaks; a real value beside one still is" {
  # Some are in two parts, because GitHub refuses a push with even a placeholder in these formats.
  passes 'ANTHROPIC_API_KEY=sk-ant-your-key-here' 'KEY=sk-ant-api03-YOUR_KEY_HERE' 'KEY=sk-ant-api03-xxxxxxxxxxxxxxxxxxxx' \
    'SLACK_BOT_TOKEN=xoxb-your-token-here' 'xox''b-000000000000-000000000000-xxxxxxxxxxxxxxxxxxxxxxxx' \
    'https://hooks.slack''.com/services/T00000000/B00000000/XXXXXXXXXXXXXXXXXXXXXXXX' \
    'GITHUB_TOKEN=ghp_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx' 'AIzaSyXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX' \
    'AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE' 'AKIAXXXXXXXXXXXXXXXX' 'sk_''live_xxxxxxxxxxxxxxxxxxxxxxxx' \
    'mongodb://root:example@localhost:27017' 'mongodb://root:example@mongo:27017' 'postgres://app:0000@db/app' \
    'postgres://app:devpass@localhost:5432/app' 'redis://:devpass@127.0.0.1:6379' 'amqp://app:devpass@[::1]/' \
    'mysql://root:your-password@db/app' 'mysql://root:****@db/app' 'postgres://app:devpass@LOCALHOST/app'
  finds aws-key "AKIAIOSFODNN7EXAMPLE $KEY" "$KEY AKIAIOSFODNN7EXAMPLE" "EXAMPLE: $KEY" "your-key=$KEY"
  finds credential-url "postgres://example:""Tr0ub4dor@db.internal/app" "postgres://your-app:""Tr0ub4dor@db.internal/app" \
    "postgres://app:""Tr0ub4dor@localhost.db.internal/app" \
    "postgres://a:b1b1@localhost/x postgres://app:""Tr0ub4dor@db.internal/app" "https://app:""Tr0ub4dor@example.com/"
}

@test ".env.development, .env.test and a Helm secret template may be committed, but not a key inside them" {
  local name
  for name in .env.development .env.test web/.env.test chart/templates/secret.yaml templates/secrets.yml chart/templates/auth/secret.yaml; do
    put "$name" 'password: {{ .Values.password }}'; git add -f -- "$name"
    gates secrets --staged
    clean
    put "$name" "key: $KEY"; git add -f -- "$name"
    gates secrets --staged
    blocked "LEAK [aws-key] $name:1"
    git rm -qf --cached -- "$name"
  done
  for name in .env.development.local .env.test.local .env.local .env.production web/.env secret.yaml k8s/secrets.yaml \
      my-templates/secret.yaml templates/.env templates/server.pem templates/credentials.json; do
    put "$name" x; git add -f -- "$name"
    gates secrets --staged
    blocked "LEAK [private-file] $name"
    git rm -qf --cached -- "$name"
  done
}

@test "tokens with a fixed prefix are found in each provider's format; their names in a text are not" {
  local a h name; a="$(printf 'a1B2c3D4e5%.0s' 1 2 3 4 5 6 7 8 9)"; h="$(printf '0123456789abcdef%.0s' 1 2 3 4)"
  finds openrouter-key "sk-or-v1-$h"
  finds groq-key "GROQ_API_KEY=gsk_${a:0:52}"
  finds xai-key "xai-${a:0:80}"
  finds slack-token "xapp-1-A0B1C2D3E4F-1234567890123-$h" "xoxc-""1234567890-1234567890-1234567890123-$h" "d=xoxd-a1%2B2c3%2F${a:0:40}%3D%3D"
  finds webhook-secret "whsec_${a:0:32}" "whsec_${a:0:20}/+${a:0:21}="
  finds discord-webhook "https://discord.com/api/webhooks/123456789012345678/${a:0:60}_-${a:0:6}" \
    "https://ptb.discord.com/api/v10/webhooks/1234567890123456789/${a:0:68}" "https://discordapp.com/api/webhooks/12345678901234567/${a:0:68}"
  finds shopify-token "shpat_${h:0:32}"
  finds digitalocean-token "dop_v1_$h"
  finds supabase-token "sbp_${h:0:40}"
  finds azure-key "DefaultEndpointsProtocol=https;AccountName=app;AccountKey=${a:0:40}+/${a:0:44}==;EndpointSuffix=core.windows.net"
  passes 'The prefixes are sk-or-v1-, gsk_, xai-, xapp-, xoxc-, xoxd-, whsec_, shpat_, dop_v1_, sbp_ and AccountKey=.' \
    'https://github.com/xai-org/grok-1 xapp-gtk3-module gsk_api_key = os.environ["GROQ_API_KEY"]' \
    'AccountKey=$AZURE_STORAGE_KEY;EndpointSuffix=core.windows.net AccountKey={key}' \
    'https://discord.com/api/webhooks/$ID/$TOKEN https://discord.com/api/webhooks/123456789012345678/your-token' \
    'whsec_your-secret gsk_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx xai-your-key' 'sbp_oauth_client_id shpat_token_from_shopify'
  # The key that Microsoft publishes for its storage emulator is in many test settings.
  passes "AccountName=devstoreaccount1;AccountKey=Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6tq/K1SZFPTOtr/KBHBeksoGMGw=="
  for name in .envrc app/.envrc .envrc.local prod.tfvars infra/terraform.tfvars x.auto.tfvars.json; do
    put "$name" x; git add -f -- "$name"
    gates secrets --staged
    blocked "LEAK [private-file] $name"
    git rm -qf --cached -- "$name"
  done
  for name in .envrc.example terraform.tfvars.example example.tfvars variables.tf env.rc; do put "$name" x; git add -f "$name"; done
  gates secrets --staged
  clean
}

@test "a home path is one only at the start of a path, and container users are not people" {
  put .agents/config.toml $'[gates]\nprofile = "public"'
  local h=/ho''me u=/Us''ers
  passes "import { Hero } from \"@/components$h/hero\"" "import x from \"@$h/hero\"" "import '@$h/hero.css'" "ssh://git@forge$h/node/app" "from '.$h/hero'" "from '..$h/hero'" "'~$h/hero'" \
    "fetch(\`\${base}$h/feed\`)" "https://example.org$h/about" "\$(pwd)$h/feed" "\"/api$u/Login\"" "src/pages$u/List.tsx" \
    "app/[locale]$h/page.tsx" "app/(shop)$h/page.tsx" "src/**$h/*.ts **$h/index.ts" "--- a$h/index.html" "src/x$h/y" "“.$h/hero”" "“~$h/x”" "é$h" "\$1$h/x" \
    "WORKDIR $h/node/app" "$h/runner/work/app" "$h/vscode/.cache" "$h/ubuntu" "$h/linuxbrew/.linuxbrew/bin" "$u/runner/work/app" "$h/user/x" "$h/example/x"
  finds home-path "$h/alice/x" "\"$h/alice\"" "see $h/alice." "file://$h/alice/x" "nas:$h/alice" "PATH=$h/alice/bin:$h/node" \
    "cc -I$h/alice/include" "docker run -v$h/alice:/data" "{\"out\": \"failed\\n$h/alice/x.py\"}" "\\u001b[0;32m$h/alice/x.py" "/var$h/alice" \
    "@$h/alice/.claude/shared.md" "curl -d @$h/alice/x.json" "-F file=@$h/alice/x.png" "@$u/alice/x" "git clone ssh://alice@nas$h/alice/app.git" "rsync://mac$u/alice/x" \
    $'\e[m'"$h/alice/x" $'\e[K'"$h/alice/x" "EnvironmentFile=-$h/alice/app.conf" "LDFLAGS=-L$h/alice/lib" "file:///C:$u/alice/x" \
    $'\xda'"0$h/alice/app/cache.py" $'\xda'")$h/alice/app/cache.py" $'\x12'"A$u/alice/app/cache.py" "$h/nodejs" "$h/runner2/x" "$h/ubuntu-alice" "C:$u/alice" "/c$u/alice" "/mnt/c$u/alice/x" "$u/alice" "($h/alice)" "<b>$h/alice</b>"
}

@test "phone numbers reserved for examples are not findings, in any area code" {
  put .agents/config.toml $'[gates]\nprofile = "public"'
  passes "+1""8005550100" "+1""2125550199" "+1""5551234567"
  finds real-phone-number "+1""8005551212" "+1""2125550200" "+1""2125550099" "+1""2065559876"
}

@test "leak-allow on a line is honored and counted, on that line only" {
  put doc.md "example: $KEY  (leak-allow)"
  git add .
  gates secrets --staged
  clean
  [[ "$output" == *"allowed: 1"* ]]
  printf '%s\n' "$KEY" >>doc.md
  git add .
  gates secrets --staged
  blocked "LEAK [aws-key] doc.md:2"
  [[ "$output" == *"findings: 1, allowed: 1"* ]]
}

@test "[gates] allow exempts one rule in one file, and is counted" {
  put 'routes/[id]/.env' "$KEY"
  git add -f .
  put .agents/config.toml $'[gates]\nallow = ["private-file:routes/[id]/.env"]'
  gates secrets --staged
  blocked 'LEAK [aws-key] routes/[id]/.env:1'
  [[ "$output" != *"private-file"* ]]
  put .agents/config.toml $'[gates]\nallow = ["private-file:routes/*", "aws-key:routes/*"]'
  gates secrets --staged
  clean
  [[ "$output" == *"allowed: 2"* ]]
}

# ---------------------------------------------------------------------------
# What exactly is scanned
# ---------------------------------------------------------------------------

@test "a secret staged and then removed from the working copy is still caught" {
  put config.py "key = '$KEY'"
  git add .
  put config.py "key = None"
  gates commit
  blocked "LEAK [aws-key] config.py:1"
  rm config.py
  gates commit
  blocked "LEAK [aws-key] config.py:1"
  # And the reverse: an edit that is not staged does not block the commit.
  put config.py "key = None"
  git add .
  put config.py "key = '$KEY'"
  gates commit
  clean
  gates secrets --tree
  blocked "LEAK [aws-key] config.py:1"
}

@test "a secret added and removed in two unpushed commits is caught" {
  commit base a.txt one
  scan_pushes
  git push -q origin main
  commit "add" b.txt "$KEY"
  local bad; bad="$(git rev-parse --short=10 HEAD)"
  git rm -q b.txt && commit "remove"
  run git push origin main
  blocked "LEAK [aws-key] b.txt:1 in commit $bad"
  [ "$(git -C "$O" rev-parse main)" = "$(git rev-parse origin/main)" ]
  [ "$(git -C "$O" rev-parse main)" != "$(git rev-parse main)" ]
}

@test "odd file names, binary files, UTF-16 and links are read; submodules are skipped" {
  local name
  for name in $'new\nline' 'two words' '-dash' '"quoted"' $'caf\xe9' ':colon'; do
    put "./$name" "$KEY" 2>/dev/null || continue   # macOS refuses a name that is not UTF-8
    git add -- "./$name"
    gates secrets --staged
    blocked "LEAK [aws-key] "
    [ "$(grep -c '^LEAK' <<<"$output")" = 1 ]
    git rm -qf -- "./$name"
  done
  printf 'PNG\0\0\377%s\0\0' "$KEY" >image.png
  git add . && gates secrets --staged
  blocked "LEAK [aws-key] image.png"
  python3 -c 'import sys; open("u16.txt", "wb").write(sys.argv[1].encode("utf-16"))' "$KEY"
  git rm -qf image.png && git add . && gates secrets --staged
  blocked "LEAK [aws-key] u16.txt:1"
  git rm -qf u16.txt && ln -s "/data/$KEY" link && git add . && gates secrets --staged
  blocked "LEAK [aws-key] link:1"
  git rm -qf link
  git init -q sub && git -C sub commit -q --allow-empty -m x && git add sub 2>/dev/null
  head -c 200000 /dev/urandom >noise.bin && : >empty && git add noise.bin empty
  gates secrets --staged
  clean
  gates secrets --tree
  clean
}

@test "one very long line does not stall the scan" {
  python3 -c 'print("a" * 3000000 + "://" * 300000 + "x@" * 300000 + "http://a:" * 100000)' >min.js
  git add .
  SECONDS=0
  gates secrets --staged --profile public
  clean
  [ "$SECONDS" -lt 15 ]
}

@test "--tree reads a tracked file that is missing on disk from the index" {
  commit base gone.txt "$KEY" kept.txt x
  rm gone.txt
  gates secrets --tree
  blocked "LEAK [aws-key] gone.txt:1"
}

# ---------------------------------------------------------------------------
# Pushes
# ---------------------------------------------------------------------------

@test "a first push to an empty remote scans the whole history" {
  commit "add" old.txt "$KEY"
  git rm -q old.txt && commit "remove"
  scan_pushes
  run git push origin main
  blocked "LEAK [aws-key] old.txt:1 in commit"
  [ -z "$(on_remote)" ]
}

@test "only what the remote has now is skipped, not what the branches on record say" {
  commit "public part" a.txt one
  git push -q origin main
  commit "add" old.txt "$KEY"
  local bad; bad="$(git rev-parse --short=10 HEAD)"
  git rm -q old.txt && commit "remove"
  git push -q origin main main:side
  scan_pushes
  # The URL now names another repository: an empty one, then one with the first commit.
  git init -q --bare -b main "$BATS_TEST_TMPDIR/public.git"
  git remote set-url origin "$BATS_TEST_TMPDIR/public.git"
  run git push origin main
  blocked "LEAK [aws-key] old.txt:1 in commit $bad"
  seed_remote main~2:refs/heads/main
  git update-ref refs/remotes/origin/main main
  run git push origin main
  blocked "LEAK [aws-key] old.txt:1 in commit $bad"
  run git push origin main:refs/heads/new
  blocked "LEAK [aws-key] old.txt:1 in commit $bad"
  # A remote that does not answer has nothing we know of.
  gates secrets --push origin "$BATS_TEST_TMPDIR/nowhere.git" <<<"refs/heads/main $(git rev-parse HEAD) refs/heads/main $(printf '0%.0s' {1..40})"
  blocked "LEAK [aws-key] old.txt:1 in commit $bad"
}

@test "a push list without the remote's name is still checked" {
  commit "add" old.txt "$KEY"
  git rm -q old.txt && commit "remove"
  gates secrets --push <<<"refs/heads/main $(git rev-parse HEAD) refs/heads/main $(printf '0%.0s' {1..40})"
  blocked "LEAK [aws-key] old.txt:1 in commit"
  commit "fine" new.txt x
  gates secrets --push <<<"refs/heads/main $(git rev-parse HEAD) refs/heads/main $(git rev-parse HEAD~1)"
  clean
}

@test "history the remote already has is not scanned again for a new branch, a tag or a merge" {
  commit "legacy" old.txt "$KEY"
  git push -q origin main
  scan_pushes
  git switch -qc feature HEAD
  commit "work" new.txt fine
  run git push origin feature
  clean
  git tag -a v1 -m "first"
  run git push origin v1
  clean
  git switch -q main && commit "more legacy" old2.txt "$KEY" && seed_remote main
  git switch -q feature && git merge -q --no-edit main
  run git push origin feature
  clean
  [ "$(on_remote)" = "feature,main,v1" ]
}

@test "content that only a merge commit adds is scanned" {
  commit base a.txt one
  git push -q origin main
  git switch -qc feature && commit "work" b.txt two
  git switch -q main && commit "other" c.txt three
  git merge -q --no-commit --no-ff feature
  put sneaky.txt "$KEY" && git add . && git commit -qm "Merge feature"
  scan_pushes
  run git push origin main
  blocked "LEAK [aws-key] sneaky.txt:1 in commit"
}

@test "deleting a remote branch passes; other branches in the same push are still scanned" {
  commit base a.txt one
  git push -q origin main main:old main:older
  scan_pushes
  run git push origin :old
  clean
  commit "add" b.txt "$KEY"
  run git push origin :older main
  blocked "LEAK [aws-key] b.txt:1"
  [ "$(on_remote)" = "main,older" ]
}

@test "a force push over commits this clone never saw is scanned" {
  commit base a.txt one
  git push -q origin main
  git clone -q "$O" "$BATS_TEST_TMPDIR/other"
  git -C "$BATS_TEST_TMPDIR/other" commit -q --allow-empty -m elsewhere
  git -C "$BATS_TEST_TMPDIR/other" push -q origin main
  commit "add" b.txt "$KEY"
  git rm -q b.txt && commit "remove"
  scan_pushes
  run git push --force origin main
  blocked "LEAK [aws-key] b.txt:1 in commit"
  git reset -q --hard origin/main && commit "fine" b.txt two
  run git push --force origin main
  clean
}

@test "commit messages, tag messages and branch names are scanned" {
  commit base a.txt one
  scan_pushes
  git commit -q --allow-empty -m "use $KEY"
  run git push origin main
  blocked "LEAK [aws-key] commit message"
  git reset -q --hard HEAD~1
  git tag -a v1 -m "$KEY"
  run git push origin v1
  blocked "LEAK [aws-key] tag message"
  run git push origin "main:refs/heads/$KEY"
  # Git itself names the branch it could not push; the scan does not.
  [ "$status" -ne 0 ]
  grep '^LEAK \[aws-key\]' <<<"$output"
  ! grep '^LEAK' <<<"$output" | grep -q "$KEY" || false
  [ -z "$(on_remote)" ]
}

@test "a pushed name that is not a commit cannot be checked, so it is refused" {
  commit base a.txt "$KEY"
  scan_pushes
  run git push origin "$(git rev-parse HEAD:a.txt):refs/tags/blob"
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not run"* ]]
  [ -z "$(on_remote)" ]
}

@test "replace refs and the user's own git settings do not hide content" {
  commit "add" b.txt "$KEY"
  git rm -q b.txt && commit "remove"
  local bad; bad="$(git rev-parse HEAD~1:b.txt)"
  git replace "$bad" "$(printf 'harmless\n' | git hash-object -w --stdin)"
  git config color.ui always
  git config diff.renames copies
  git config log.showSignature true
  scan_pushes
  run git push origin main
  blocked "LEAK [aws-key] b.txt:1"
}

# ---------------------------------------------------------------------------
# push: the project's own checks
# ---------------------------------------------------------------------------

config() { put .agents/config.toml "$1"; }
push_head() { gates push origin "$O" <<<"refs/heads/main $(git rev-parse HEAD) refs/heads/main 0000000000000000000000000000000000000000"; }

@test "a test command that exits 1 without printing anything blocks the push" {
  commit base a.txt one
  config $'[gates]\ntypecheck = "true"\ntest_cmd = "exit 1"'
  push_head
  blocked "test_cmd failed with exit code 1"
  config $'[gates]\ntypecheck = "exit 3"\ntest_cmd = "true"'
  push_head
  blocked "typecheck failed with exit code 3"
  # A crash hidden behind a pipe is still a failure.
  config $'[gates]\ntypecheck = "true"\ntest_cmd = "kill -9 $$ | cat"'
  push_head
  blocked "test_cmd failed with exit code 137"
  config $'[gates]\ntypecheck = "true"\ntest_cmd = "true"'
  push_head
  clean
}

@test "a missing command is a failure that names the key, not a skip" {
  commit base a.txt one
  push_head
  cannot "typecheck"
  config $'[gates]\ntypecheck = "true"'
  push_head
  cannot "test_cmd"
  [[ "$output" == *".agents/config.toml"* ]]
  local nothing
  for nothing in '""' '"  "' true; do
    config $'[gates]\ntypecheck = "true"\ntest_cmd = '"$nothing"
    push_head
    cannot "test_cmd"
  done
}

@test "a branch from before the install has the settings of the trunk; one that removes them has none" {
  commit base a.txt one
  git branch feature
  commit "install" .agents/config.toml $'[gates]\nallow = ["private-file:cert.pem"]\ntypecheck = "echo types-ran"\ntest_cmd = "echo tests-ran"'
  git switch -q feature
  commit "work" cert.pem x
  put cert.pem renewed; git add cert.pem
  gates commit
  clean
  git reset -q --hard
  # The install is on the trunk of this clone, then only on the remote's.
  local step
  for step in local remote; do
    [ ! -e .agents/config.toml ]
    push_head
    clean
    [[ "$output" == *"types-ran"*"tests-ran"* && "$output" == *"allowed: 1"* ]]
    if [ "$step" = local ]; then seed_remote main; git branch -qD main; fi
  done
  # A project with a crew had a config before the install: that one says nothing about the checks.
  commit "work" .agents/config.toml 'project_name = "app"'
  push_head
  clean
  [[ "$output" == *"types-ran"*"tests-ran"* ]]
  # One that has checks of its own keeps them.
  commit "work" .agents/config.toml $'[gates]\nallow = ["private-file:cert.pem"]\ntypecheck = "true"\ntest_cmd = "echo own-tests"'
  push_head
  clean
  [[ "$output" == *"own-tests"* && "$output" != *"tests-ran"* ]]
  git reset -q --hard HEAD~2
  # From a linked worktree too, whatever the main checkout has.
  git worktree add -q -b old "$BATS_TEST_TMPDIR/old tree" feature
  put .agents/config.toml $'[gates]\ntypecheck = "true"\ntest_cmd = "exit 1"'
  cd "$BATS_TEST_TMPDIR/old tree"
  push_head
  clean
  [[ "$output" == *"tests-ran"* ]]
  cd "$R"; rm .agents/config.toml
  git switch -q -c remove origin/main
  git rm -q .agents/config.toml; commit "remove the settings"
  push_head
  cannot "typecheck"
}

@test "a linked worktree of a project that ignores its settings has those of the main checkout" {
  commit base .gitignore .agents/ a.txt one
  config $'[gates]\ntypecheck = "true"\ntest_cmd = "echo tests-ran"'
  git worktree add -q -b side "$BATS_TEST_TMPDIR/side tree"
  cd "$BATS_TEST_TMPDIR/side tree"
  [ ! -e .agents ]
  push_head
  clean
  [[ "$output" == *"tests-ran"* ]]
}

@test "test_cmd and typecheck fall back to [release]; [gates] wins" {
  commit base a.txt one
  config $'[release]\ntypecheck = "echo release-types"\ntest_cmd = "echo release-tests"\n[gates]\ntest_cmd = "echo gate-tests"'
  push_head
  clean
  [[ "$output" == *"release-types"* && "$output" == *"gate-tests"* && "$output" != *"release-tests"* ]]
}

@test "commands run at the top of the project, without git's hook variables or the push list" {
  commit base a.txt one
  mkdir -p deep/er
  config $'[gates]\ntypecheck = "true"\ntest_cmd = "echo top=$PWD dir=[$GIT_DIR$GIT_INDEX_FILE$GIT_WORK_TREE] in=[$(cat)]"'
  cd deep/er
  GIT_DIR="$R/.git" GIT_INDEX_FILE="$R/.git/index" GIT_WORK_TREE="$R" gates push origin "$O" \
    <<<"refs/heads/main $(git rev-parse HEAD) refs/heads/main 0000000000000000000000000000000000000000"
  clean
  [[ "$output" == *"top=$R dir=[] in=[]"* ]]
}

@test "secrets stop the push before the tests run" {
  commit base a.txt "$KEY"
  config $'[gates]\ntypecheck = "true"\ntest_cmd = "echo tests-ran"'
  push_head
  blocked "LEAK [aws-key] a.txt:1"
  [[ "$output" != *"tests-ran"* ]]
}

@test "an up-to-date push and a delete run no tests; a push by hand checks HEAD" {
  commit base a.txt one
  git push -q origin main
  config $'[gates]\ntypecheck = "true"\ntest_cmd = "echo tests-ran"'
  gates push origin "$O" </dev/null
  clean
  [[ "$output" != *"tests-ran"* ]]
  commit "more" a.txt two
  # Git ran the installed hook with an empty list, so nothing is being pushed.
  gates hook pre-push origin "$O" </dev/null
  clean
  [[ "$output" != *"tests-ran"* ]]
  gates push origin "$O" <<<"(delete) 0000000000000000000000000000000000000000 refs/heads/x $(git rev-parse HEAD)"
  clean
  [[ "$output" != *"tests-ran"* ]]
  gates push </dev/null
  clean
  [[ "$output" == *"tests-ran"* ]]
  commit "add" b.txt "$KEY"
  gates push </dev/null
  blocked "LEAK [aws-key] b.txt:1"
}

@test "a hook that read the push list before the gate does not turn the gate off" {
  commit base a.txt one
  git push -q origin main
  commit "add" b.txt "$KEY"
  git rm -q b.txt && commit "remove"
  printf '#!/bin/sh\nwhile read -r line; do :; done\nexec python3 "%s" push "$@"\n' "$GATES" >.git/hooks/pre-push
  chmod +x .git/hooks/pre-push
  run git push origin main
  blocked "LEAK [aws-key] b.txt:1 in commit"
  [[ "$output" == *"note:"*"stdin"* ]]
}

@test "a push from a dirty tree says the tests did not see exactly what is pushed" {
  commit base a.txt one
  config $'[gates]\ntypecheck = "true"\ntest_cmd = "true"'
  push_head
  clean
  [[ "$output" != *"note:"* ]]
  put a.txt changed
  push_head
  clean
  [[ "$output" == *"note:"*"uncommitted"* ]]
}

# ---------------------------------------------------------------------------
# message: proof for a bug fix
# ---------------------------------------------------------------------------

say() { printf '%s\n' "$1" >"$BATS_TEST_TMPDIR/msg"; gates message "$BATS_TEST_TMPDIR/msg"; }

@test "a fix that changes no test is refused; a test or a stated reason lets it through" {
  put src/a.py one && git add .
  local subject
  for subject in "fix: crash" "fix(api): crash" "fix!: crash" "Fix(api)!: crash"; do
    say "$subject"
    blocked "changes no test"
  done
  for subject in "fix(deps): update react to v18.2.0" "fix(deps-dev): bump vitest" "fix(deps)!: update react to v19" "Fix(deps): x"; do say "$subject"; clean; done
  for subject in "fix(depsy): crash" "fix(deps, api): crash" "fix(my-deps): crash" "fix(dep): crash"; do say "$subject"; blocked "changes no test"; done
  for subject in "feat: x" "docs: fix: y" "fixture: z" "prefix: a" 'Revert "fix: crash"'; do say "$subject"; clean; done
  say $'fix: crash\n\nNo-test: the bug was a typo in a label'; clean
  say $'fix: crash\n\nNo-test:   '; blocked "changes no test"
  say $'fix: crash\n\n# No-test: a comment is not a reason'; blocked "changes no test"
  local test
  for test in tests/x.sh tests/cases/crash.yaml src/__tests__/a.ts test_a.py a_test.go a.test.ts b.spec.js c.bats FooTest.java; do
    put "$test" x && git add -- "$test"
    say "fix: crash"; clean
    git rm -qf -- "$test"
  done
  for test in latest/notes.txt src/contest.py docs/test.md api-spec.yaml .github/workflows/test.yml; do
    put "$test" x && git add -- "$test"
    say "fix: crash"; blocked "changes no test"
    git rm -qf -- "$test"
  done
}

@test "deleting a test is not proof" {
  commit base tests/a.sh one src/a.py one
  git rm -q tests/a.sh && put src/a.py two && git add .
  say "fix: crash"
  blocked "changes no test"
}

@test "rewording a fix that already has its test passes" {
  commit base a.txt one
  commit "fix: crash" src/a.py two tests/a.sh one
  say "fix: a crash on start"
  clean
  put src/a.py three && git add .
  say "fix: crash"
  clean
  say "fix: another crash"
  blocked "changes no test"
}

@test "the message is scanned; the diff that git commit -v shows is not part of it" {
  put a.txt one && git add .
  say "use $KEY"
  blocked "LEAK [aws-key] commit message:1"
  # git commit -m keeps a line that starts with #.
  say $'feat: x\n# '"$KEY"
  blocked "LEAK [aws-key] commit message:2"
  say $'feat: x\n# ------------------------ >8 ------------------------\n+'"$KEY"
  clean
}

# ---------------------------------------------------------------------------
# ci
# ---------------------------------------------------------------------------

@test "ci checks the files, every new commit, its fix proof, and runs the commands" {
  commit base .agents/config.toml $'[gates]\ntypecheck = "echo types-ran"\ntest_cmd = "echo tests-ran"' a.txt one
  local base; base="$(git rev-parse HEAD)"
  commit "feat: fine" b.txt two
  gates ci --base "$base"
  clean
  [[ "$output" == *"types-ran"* && "$output" == *"tests-ran"* ]]
  commit "fix: no proof" b.txt three
  local bad; bad="$(git rev-parse --short=10 HEAD)"
  gates ci --base "$base"
  blocked "commit $bad"
  [[ "$output" == *"changes no test"* ]]
  git reset -q --hard "$base"
  commit "fix(deps): update dependency react to v18.2.0" package.json '{"react": "18.2.0"}'
  gates ci --base "$base"
  clean
  git reset -q --hard "$base"
  commit "add" c.txt "$KEY"; git rm -q c.txt; commit "remove"
  gates ci --base "$base"
  blocked "LEAK [aws-key] c.txt:1 in commit"
  git reset -q --hard "$base"
  put .agents/config.toml $'[gates]\ntypecheck = "true"\ntest_cmd = "exit 7"' && commit "break" x y
  gates ci --base "$base"
  blocked "test_cmd failed with exit code 7"
}

@test "ci works in a shallow checkout and says what it could not see" {
  commit base .agents/config.toml $'[gates]\ntypecheck = "true"\ntest_cmd = "true"' a.txt one
  local base; base="$(git rev-parse HEAD)"
  commit two b.txt two
  git push -q origin main
  git clone -q --depth 1 "file://$O" "$BATS_TEST_TMPDIR/shallow"
  cd "$BATS_TEST_TMPDIR/shallow"
  gates ci --base "$base"
  clean
  [[ "$output" == *"fetch-depth: 0"* ]]
  gates secrets --tree
  clean
  cd "$R" && commit three c.txt "$KEY" && git push -q origin main
  git clone -q --depth 1 "file://$O" "$BATS_TEST_TMPDIR/shallow2"
  cd "$BATS_TEST_TMPDIR/shallow2"
  gates ci --base "$base"
  blocked "LEAK [aws-key] c.txt:1"
}

@test "ci without a usable base scans every commit and says what it did not check" {
  commit "fix: old, without a test" .agents/config.toml $'[gates]\ntypecheck = "true"\ntest_cmd = "true"'
  local base
  for base in "" 0000000000000000000000000000000000000000 1111111111111111111111111111111111111111; do
    gates ci --base "$base"
    clean
    [[ "$output" == *"note:"*"--base"* ]]
  done
  commit "add" a.txt "$KEY"
  git rm -q a.txt && commit "remove"
  gates ci
  blocked "LEAK [aws-key] a.txt:1 in commit"
}

# ---------------------------------------------------------------------------
# Could not run is never a pass
# ---------------------------------------------------------------------------

@test "a scan that cannot run exits 2 and says why" {
  put a.txt one && git add .
  put .agents/config.toml '[gates'
  gates secrets --staged; cannot ".agents/config.toml"
  put .agents/config.toml $'[gates]\nprofile = "pubic"'
  gates secrets --staged; cannot "profile"
  put .agents/config.toml $'[gates]\nallow = "aws-key:a.txt"'
  gates secrets --staged; cannot "allow"
  put .agents/config.toml 'gates = 1'
  gates secrets --staged; cannot "[gates]"
  rm .agents/config.toml
  gates secrets --staged; clean
  gates nonsense; [ "$status" -eq 2 ]
  gates secrets --staged --tree; [ "$status" -eq 2 ]
  gates message "$BATS_TEST_TMPDIR/no-such-file"; cannot "could not run"
  local oid; oid="$(git rev-parse :a.txt)"
  rm -f ".git/objects/${oid:0:2}/${oid:2}"
  gates secrets --staged; cannot "could not run"
  gates push origin "$O" <<<"garbage"; cannot "could not run"
  cd "$BATS_TEST_TMPDIR"
  gates secrets --staged; cannot "Git"
}

@test "without git, or with a Python that is too old, the scan does not pass" {
  put a.txt one && git add .
  local python; python="$(python3 -c 'import sys; print(sys.executable)')"
  run env PATH="$BATS_TEST_TMPDIR/empty" "$python" "$GATES" secrets --staged
  cannot "git"
  local old_python='
import runpy, sys
sys.version_info = (3, 9, 6, "final", 0)
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")'
  run env PATH="$BATS_TEST_TMPDIR/empty" "$python" -c "$old_python" "$GATES" secrets --staged
  cannot "3.11"
  # A newer Python beside the old one does the work.
  local version
  for version in 3.12 3.14 3.15; do
    mkdir "$BATS_TEST_TMPDIR/$version"
    printf '#!/bin/sh\necho "newer: $*"\n' >"$BATS_TEST_TMPDIR/$version/python$version"
    chmod +x "$BATS_TEST_TMPDIR/$version/python$version"
    run env PATH="$BATS_TEST_TMPDIR/$version" "$python" -c "$old_python" "$GATES" secrets --staged
    [ "$output" = "newer: $GATES secrets --staged" ]
    # The installer and the runners look for it too, past a python3 that is too old.
    printf '#!/bin/sh\nexit 1\n' >"$BATS_TEST_TMPDIR/$version/python3"; chmod +x "$BATS_TEST_TMPDIR/$version/python3"
    run env PATH="$BATS_TEST_TMPDIR/$version" "$BASH" -c 'source "$1"; toml_python_bin' _ "$QUARTET_ROOT/agents/lib/toml-python.sh"
    [ "$output" = "$BATS_TEST_TMPDIR/$version/python$version" ]
  done
  # A machine that has one of the earlier ones keeps using it.
  run env PATH="$BATS_TEST_TMPDIR/3.15:$BATS_TEST_TMPDIR/3.12" "$BASH" -c 'source "$1"; toml_python_bin' _ "$QUARTET_ROOT/agents/lib/toml-python.sh"
  [ "$output" = "$BATS_TEST_TMPDIR/3.12/python3.12" ]
}

@test "a script of the project that is named like a Python module is not imported" {
  mkdir -p scripts && cp "$GATES" scripts/
  put scripts/argparse.py 'print("imported"); raise SystemExit(0)'
  put a.txt "$KEY" && git add .
  run python3 scripts/shipyard-gates.py secrets --staged
  blocked "LEAK [aws-key] a.txt:1"
  [[ "$output" != *"imported"* ]]
}

@test "an unexpected error prints no file content" {
  put a.txt "$KEY" && git add .
  run python3 - "$GATES" <<'PY'
import importlib.util, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("gates", sys.argv[1])
gates = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gates)
def broken(*args, **kwargs):
    raise RuntimeError(open("a.txt").read())
gates.Scan.file = broken
sys.exit(gates.main(["secrets", "--staged"]))
PY
  cannot "could not run"
}
