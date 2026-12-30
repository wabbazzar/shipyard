# shellcheck shell=bash
# build-worktree.sh: a build in a worktree of its own, published by code.
#
# Sourced by agents/build/runner.sh and used only at level 4 and 5. The model
# edits and commits in <worktree_dir>/build-<id> on branch build/<id>, cut from
# the remote trunk. When it stops, this code compares the diff with the path
# fence, scans the commits for secrets, pushes the branch, opens the pull request
# and removes the worktree. What the model says it published decides nothing.
#
#   build_worktree_run ID TICKET TITLE ABOUT SPAWN-ARGS...
#
# TICKET is relative to the project, or "" for a nightly run. A nightly model
# writes its result to $MODEL_RESULT; the corrected copy lands in $RESULT_FILE.
# The rules for the model are added to the runner's $PROMPT here. Sets the
# SPAWN_* globals as spawn_model does, and:
#
#   BW_OUTCOME  opened; nothing (no change to publish); or one word for what
#               stopped the pull request
#   BW_REASON   for the owner: what happened and what to do next. "" if all is
#               well, which includes a nightly run that found nothing to do
#   BW_NEWS     BW_REASON, or the address of the pull request
#   BW_CLASS    how loud that is: routine, actionable or urgent
#   BW_PR_URL, BW_HEAD, and BW_FIELDS for the job.end event
#
# The runner then tells the owner and writes job.end. For a run that is stopped
# the exit trap does that, and for one that was killed outright the next build.
#
# Work that is not published stays on its local branch. The worktree goes, unless
# it holds something that git cannot put on a branch.

# shellcheck source=agents/lib/toml-python.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/toml-python.sh"

BW_COMMON="" # the shared .git folder
BW_RUN="" # this run's folder in there: a marker that says whose it is, and _bw_guard's files
BW_PATH="" BW_BRANCH="" BW_ADMIN="" BW_BASE="" BW_HEAD=""
BW_SAFE="" # this commit needs no saving: the base, the ticket, then what is pushed
BW_SAVED="" # set when nothing in the worktree needs saving any more
BW_NESTED="" # repositories inside the worktree with work that no branch here can hold
BW_GIT_CONFIG="${GIT_CONFIG_COUNT:-0}" # to lift _bw_limits again
BW_STASHES="" BW_REFS="" # git stash list and git ls-remote before the model ran
BW_NEXT="Build again." # should it be cut off
BW_DONE="" BW_OUTCOME="" BW_REASON="" BW_NEWS="" BW_CLASS=routine BW_ALSO="" BW_STRAY="" BW_PR_URL="" BW_ALLOW=() BW_FIELDS=()

build_worktree_run() {
  local id="$1" ticket="$2" title="$3" about="$4"; shift 4
  # Without a model run the nightly unit ends well: the owner is told here, and a
  # failed unit would page a second time.
  SPAWN_RAW="" SPAWN_RC=0 SPAWN_TEXT="" SPAWN_TOKENS=0
  # Not for a ticket: those run in the work queue's unit, which has a limit of its own.
  [ -n "$ticket" ] || BW_NEXT="$BW_NEXT If its time ran out, raise [build] unit_timeout_sec first."
  trap _bw_exit EXIT
  trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
  # Before anything slow: a run without a marker can be killed without anybody noticing.
  { BW_COMMON="$(cd "$PROJECT_DIR" && common="$(git rev-parse --git-common-dir)" && cd "$common" && pwd -P)" &&
      mkdir -p "$BW_COMMON/shipyard" && BW_RUN="$(mktemp -d "$BW_COMMON/shipyard/build.XXXXXX")" && _bw_mark; } 2>>"$LOG_FILE"
  (_bw_sweep)
  if _bw_start "$id" "$ticket"; then
    _bw_spawn "$@" --prompt "$PROMPT$(_bw_rules "$ticket")"
    if [ -z "$ticket" ] && [ -s "$MODEL_RESULT" ]; then cat "$MODEL_RESULT" >"$RESULT_FILE"; fi
    _bw_publish "$ticket" "$title" "$about"
  fi
  # The rest takes seconds, so a stop waits for it.
  trap '' HUP INT TERM
  BW_DONE=1
  [ -n "$ticket" ] || _bw_result
  _bw_end
  [ -z "$BW_ALSO" ] || BW_REASON="${BW_REASON:+$BW_REASON }${BW_PR_URL:+Pull request $BW_PR_URL is open. }$BW_ALSO"
  [ -z "$BW_REASON" ] || BW_CLASS=actionable
  [ "$BW_OUTCOME" != already_published ] || BW_CLASS=urgent
  BW_NEWS="${BW_REASON:-Pull request: $BW_PR_URL}"
}

# For the runner, once it has told the owner: what comes next, medic for one, can
# take long. It can be stopped, and that is no longer news about the build.
build_worktree_told() {
  _bw_forget
  trap - HUP INT TERM
}

_bw_forget() { [ -z "$BW_RUN" ] || rm -rf "$BW_RUN"; }

_bw_log() { echo "[$SVC] $*" >>"$LOG_FILE"; }

_bw_fail() {
  BW_OUTCOME="$1" BW_REASON="$2" BW_FIELDS=("reason=$1")
  _bw_log "no pull request ($1): $2"
  return 1
}

# _bw_also SENTENCE: something the owner has to know, whatever the outcome.
_bw_also() {
  BW_ALSO="${BW_ALSO:+$BW_ALSO }$1"
  _bw_log "$1"
}

_bw_git() { git -C "$BW_PATH" "$@"; }

# What git would commit. The files in a submodule are for _bw_nested.
_bw_left() { _bw_git -c diff.ignoreSubmodules=dirty status --porcelain; }

# Fetch the remote trunk and print its commit.
_bw_fetch() {
  git -C "$PROJECT_DIR" fetch -q origin \
    "+refs/heads/$TRUNK_BRANCH:refs/remotes/origin/$TRUNK_BRANCH" >>"$LOG_FILE" 2>&1 &&
    git -C "$PROJECT_DIR" rev-parse --verify -q "refs/remotes/origin/$TRUNK_BRANCH^{commit}"
}

# path-fence.py with the config this run started with, not the one on disk now.
_bw_fence() {
  local python
  python="$(toml_python_bin)" || { echo "Python 3.11 or newer was not found"; return 2; }
  jq_from_json "$CFG_JSON" -c . | "$python" "$QUARTET_DIR/agents/lib/path-fence.py" \
    --repo "$PROJECT_DIR" --config - ${BW_ALLOW[@]+"${BW_ALLOW[@]}"} "$@" 2>&1
}

# Shipyard's own copy of the gate script, whatever hooks the project has. Its settings
# come from the worktree if git tracks them, else from the shared checkout: a file that
# only the model can see must not allow anything.
_bw_gate() {
  local python from="$PROJECT_DIR"
  python="$(toml_python_bin)" || { echo "Python 3.11 or newer was not found"; return 2; }
  ! _bw_git cat-file -e HEAD:.agents/config.toml 2>/dev/null || from="$BW_PATH"
  (cd "$from" && "$python" "$QUARTET_DIR/kit/gates/shipyard-gates.py" "$@" 2>&1)
}

# _bw_scan BASE: look for secrets in the commits after BASE. Exit 1 prints what it
# found, any other failure why it could not look.
_bw_scan() {
  local out rc
  out="$(printf '%s\n' "refs/heads/$BW_BRANCH $BW_HEAD refs/heads/$BW_BRANCH $1" | _bw_gate secrets --push origin origin)"; rc=$?
  _bw_log "secret scan (exit $rc): $out"
  [ "$rc" -ne 0 ] || return 0
  if [ "$rc" -eq 1 ] && grep '^LEAK' <<<"$out"; then return 1; fi
  tail -n 1 <<<"$out" | sed 's/^gates: could not run: //'
  return 2
}

# The first lines of a check's output, as one line.
_bw_list() {
  local text
  text="$(head -n 5 <<<"$1" | tr '\n' ';' | sed 's/;$//; s/;/; /g')"
  [ "$(wc -l <<<"$1")" -le 5 ] || text="$text; and more, listed in $LOG_FILE"
  printf '%s' "$text"
}

# True when the build's branch holds commits that are nowhere else.
_bw_has_work() {
  local count
  git -C "$PROJECT_DIR" show-ref -q --verify "refs/heads/$BW_BRANCH" || return 1
  count="$(git -C "$PROJECT_DIR" rev-list --count "refs/heads/$BW_BRANCH" --not \
    "refs/remotes/origin/$TRUNK_BRANCH" ${BW_SAFE:+"$BW_SAFE"} 2>/dev/null)" || return 0 # keep it if in doubt
  [ "$count" -gt 0 ]
}

# Where that work is, to follow another sentence.
_bw_kept() {
  ! _bw_has_work || printf ' The work is kept on local branch %s.' "$BW_BRANCH"
  [ -z "$BW_STRAY" ] || printf " Commits made outside the build's branch are on local branch %s." "$BW_STRAY"
}

# ---- before the model -------------------------------------------------------

_bw_start() {
  local id ticket="$2" name n=1 path setup out
  [ -n "$BW_RUN" ] && [ -f "$BW_RUN/run" ] || {
    _bw_fail worktree_failed "The build did not start: nothing could be written to the project's .git folder. The reason is at the end of $LOG_FILE."
    return; }
  id="$(printf '%s' "$1" | LC_ALL=C tr -c 'A-Za-z0-9_-' '-' | cut -c1-80)"
  BW_BASE="$(_bw_fetch)" &&
    BW_REFS="$(git -C "$PROJECT_DIR" ls-remote origin 2>>"$LOG_FILE")" || {
    _bw_fail fetch_failed "The build did not start: origin/$TRUNK_BRANCH could not be fetched. Check the network and this machine's git access, then build again."
    return; }

  # A branch from an earlier try may hold work nobody has looked at yet.
  name="$id"
  while git -C "$PROJECT_DIR" show-ref -q --verify "refs/heads/build/$name" ||
        [ -e "$WORKTREE_DIR/build-$name" ] || grep -q "refs/heads/build/$name\$" <<<"$BW_REFS"; do
    n=$((n + 1)); name="$id-$n"
  done
  path="$(cd "$WORKTREE_DIR" && pwd)/build-$name"
  _bw_hide "${path%/*}"
  # Take the name before git fills the folder. Then whatever goes wrong from here on, what
  # is there is ours to remove.
  mkdir "$path" 2>>"$LOG_FILE" && BW_PATH="$path" BW_BRANCH="build/$name" &&
    _bw_mark && _bw_add --no-track -b "$BW_BRANCH" "$BW_PATH" "$BW_BASE" || {
    _bw_fail worktree_failed "The build did not start: git could not create $path. The reason is at the end of $LOG_FILE."
    return; }
  BW_HEAD="$BW_BASE"

  setup="$(jq_from_json "$CFG_JSON" -r '.build.worktree_setup // empty')"
  if [ -n "$setup" ]; then
    (cd "$BW_PATH" && SHIPYARD_PROJECT_DIR="$PROJECT_DIR" timeout "$WALL_CLOCK" bash -c "$setup") \
      >>"$LOG_FILE" 2>&1 </dev/null || {
      _bw_fail setup_failed "The build did not start: [build] worktree_setup failed.$(_bw_says "$(tail -n 1 "$LOG_FILE")") Correct the command in .agents/config.toml, then build again."
      return; }
    _bw_loose >"$BW_RUN/loose"
    out="$({ _bw_left | cut -c4-; _bw_nested; } | head -n 5 | tr '\n' ' ')"
    [ -z "$out" ] || {
      _bw_fail setup_failed "The build did not start: [build] worktree_setup left changes that git would commit: ${out% }. Add them to .gitignore (for a link, without a slash at the end) or change the command."
      return; }
  fi

  if [ -n "$ticket" ]; then _bw_bring "$ticket" || return; fi
  BW_SAFE="$BW_HEAD"
  _bw_mark
  out="$(_bw_fence --base "$BW_BASE" --head "$BW_HEAD")" || {
    _bw_fail fence_failed "The build did not start. $out. Correct [build] in .agents/config.toml, then build again."
    return; }
  out="$(_bw_scan "$BW_BASE")" || {
    _bw_fail scan_failed "The build did not start, because the secret scan would stop it: $(_bw_list "$out"). Correct that, then build again."
    return; }
  _bw_guard >>"$LOG_FILE" 2>&1 || {
    _bw_fail worktree_failed "The build did not start: the limits on what the model may do with git could not be set. The reason is at the end of $LOG_FILE."
    return; }
}

# Keep the worktrees out of the shared checkout's git status. The installer can do that
# only for the default folder, and only in a project that has a .gitignore.
_bw_hide() {
  local top line file="$BW_COMMON/info/exclude"
  top="$(cd "$PROJECT_DIR" && pwd)"
  [ "${1#"$top"/}" != "$1" ] && ! git -C "$PROJECT_DIR" check-ignore -q "$1/build-x" 2>/dev/null || return 0
  line="$(sed 's/[][*?\\ ]/\\&/g' <<<"${1#"$top"}")/build-*/"
  grep -qxF -e "$line" "$file" 2>/dev/null || { mkdir -p "${file%/*}" && printf '\n%s\n' "$line" >>"$file"; }
}

# What the next build has to know about this one, should it be killed.
_bw_mark() {
  printf '%s\n' "$$" "$MODE" "${QUARTET_RUN_ID:-}" "$BW_PATH" "$BW_BRANCH" "$BW_ADMIN" "$BW_SAFE" "$BW_SAVED" "$BW_NEXT" \
    >"$BW_RUN/run.new" && mv -f "$BW_RUN/run.new" "$BW_RUN/run"
}

# Without the project's hooks: one that fails there would count as a worktree that failed.
# The lock stops a model that tidies up behind itself.
_bw_add() {
  { git -C "$PROJECT_DIR" -c core.hooksPath=/dev/null worktree add "$@" &&
    BW_ADMIN="$(_bw_git rev-parse --absolute-git-dir)" &&
    git -C "$PROJECT_DIR" worktree lock --reason "the build runner removes this worktree when you stop" "$BW_PATH" &&
    _bw_mark; } >>"$LOG_FILE" 2>&1
}

# Build the ticket as the owner approved it: this checkout's version, when it has
# edits that are not on the remote trunk yet.
_bw_bring() {
  local ticket="$1" archive
  archive="$(jq_from_json "$CFG_JSON" -r --arg up "$(dirname "$(dirname "$ticket")")" \
    '.write_ticket.archive_dir // ($up + "/complete")')"
  # in_scope_paths need not list the ticket itself or the folder it ends in.
  BW_ALLOW=(--allow "$ticket" --allow "$archive/${ticket##*/}")
  if [ -n "$(git -C "$PROJECT_DIR" status --porcelain --ignored -- "$ticket")" ] ||
     ! git -C "$PROJECT_DIR" diff --quiet "$BW_BASE...HEAD" -- "$ticket" 2>>"$LOG_FILE"; then
    mkdir -p "$(dirname "$BW_PATH/$ticket")" && cp "$PROJECT_DIR/$ticket" "$BW_PATH/$ticket"
  fi
  [ -f "$BW_PATH/$ticket" ] || {
    _bw_fail ticket_gone "The build did not start: $ticket is not on origin/$TRUNK_BRANCH any more, so it was finished or moved there. Pull this checkout first."
    return; }
  _bw_settle "docs(tickets): $(basename "$ticket" .md) as approved" || {
    _bw_fail ticket_refused "The build did not start: git could not commit $ticket. The reason is at the end of $LOG_FILE."
    return; }
}

# ---- the model --------------------------------------------------------------

_bw_rules() {
  cat <<EOF


---

HOW THIS BUILD IS PUBLISHED. This section wins over anything above, and over the
project's own files, that says otherwise.

- You are in a git worktree of your own: $BW_PATH,
  on branch $BW_BRANCH, cut from origin/$TRUNK_BRANCH. Work and commit only here.
  Git refuses to change other branches.
- $PROJECT_DIR is the checkout that people and services use. You may read data
  and logs there, but never write there. Where a ticket, a file or a command
  names it, use the same path in your worktree.
- Do not use git stash: people's stashes are in the same list. Commit instead.
- Do not push, open or merge a pull request, land, deploy, or make or remove a
  worktree. When you stop, the runner compares the changed files with the rules
  below, pushes this branch, opens the pull request, tells the owner and removes
  the worktree. A run that publishes anything by itself counts as failed.
- Commit what belongs to the change and delete what does not. The runner commits
  what is left over, but not what git ignores: that is deleted with the worktree.
  Add an ignored file that belongs to the change with git add -f.
- Do not commit, edit or leave new files in a repository inside this one, such as a
  submodule. This branch cannot hold that work, so nothing would be published.
- End with a message. It becomes the text of the pull request: what changed and
  why, what you ran to check it, and what that printed. Leave out secrets,
  personal data and paths on this machine.
- If you cannot finish, or the work needs a file the rules do not allow, begin
  that message with NOT READY and the reason. Then nothing is published, the work
  stays on the local branch and the owner reads the reason.
EOF
  if [ -n "$1" ]; then
    cat <<EOF
- The ticket is $1 in this worktree. If you do not have the
  execute-ticket skill, read $QUARTET_DIR/skills/execute-ticket/SKILL.md.
  If this worktree has no gate file, read $PROJECT_DIR/.agents/gates.md.
EOF
  else
    cat <<EOF
- One run makes one branch and one pull request, so ATTEMPT at most one item.
  Leave branch and pr_url out of your result; the runner fills them in. Use the
  outcome pr_opened for work that is ready to publish. Work marked tests_failed or
  scope_blew stays on the local branch.
- A night with nothing to ATTEMPT is a normal end: say what you looked at.
  NOT READY is only for an item that you marked ATTEMPT.
EOF
  fi
  printf '\n%s\n' "$(_bw_fence --explain --base "$BW_BASE")"
}

# Limits on the git commands of the model's run. In the worktree a push goes
# nowhere and only the build's own branch can change; the project's hooks still
# run. In the shared checkout no git command works: git stops at a setting it
# cannot read, and prints it. Other repositories are not affected: a project's
# tests may commit and push in ones of their own.
_bw_guard() {
  local hooks="$BW_RUN/hooks" nowhere=/nonexistent/the-build-runner-pushes-this-branch-when-you-stop/ theirs hook remote
  theirs="$(cd "$BW_PATH" && cd "$(git rev-parse --git-path hooks)" 2>/dev/null && pwd)"
  mkdir -p "$hooks" || return
  for hook in ${theirs:+"$theirs"/*}; do
    [ ! -f "$hook" ] || [ ! -x "$hook" ] || printf '#!/bin/bash\nexec %q "$@"\n' "$hook" >"$hooks/${hook##*/}" || return
  done
  cat >"$hooks/pre-push" <<'EOF' || return
#!/bin/bash
echo "shipyard: nothing was pushed. The build runner checks this branch and pushes it when you stop." >&2
exit 1
EOF
  cat >"$hooks/reference-transaction" <<EOF || return
#!/bin/bash
[ "\${1:-}" = prepared ] || exit 0
while read -r _ new ref; do
  case "\$ref" in
    refs/heads/$BW_BRANCH) [ -z "\${new//0/}" ] || continue ;; # all zeros: it would be deleted
    refs/heads/*|refs/stash) ;;
    HEAD) [ "\$(git rev-parse --absolute-git-dir)" -ef $(printf %q "$BW_ADMIN") ] && continue ;;
    *) continue ;;
  esac
  echo "shipyard: \$ref was not changed. This build may only commit to $BW_BRANCH, in its own worktree." >&2
  exit 1
done
exit 0
EOF
  chmod +x "$hooks"/*
  git config --file "$BW_RUN/config" "url.$nowhere.pushInsteadOf" "" || return
  # A longer rule in the owner's own settings wins over that one, but not over this.
  for remote in $(git -C "$PROJECT_DIR" remote); do git config --file "$BW_RUN/config" "remote.$remote.pushurl" "$nowhere" || return; done
  # Where the project sets a push address itself, git pushes to both. There a push has to
  # be signed, which GitHub does not accept.
  git config --file "$BW_RUN/config" push.gpgSign true &&
    git config --file "$BW_RUN/config" core.hooksPath "$hooks" &&
    git config --file "$BW_RUN/config-shared" core.fileMode \
      "shipyard: not in the shared checkout. This build works in $BW_PATH" || return
  [ "$(_bw_limits; _bw_git config core.hooksPath)" = "$hooks" ] || {
    echo "git does not apply them. It must be 2.31 or newer, and the project's path must be without * ? [ ]"
    return 1; }
}

# From here on those limits hold for every git command this run starts.
_bw_limits() {
  local n="$BW_GIT_CONFIG"
  # The first pattern is the shared checkout, the second each of its worktrees.
  export "GIT_CONFIG_COUNT=$((n + 2))" \
    "GIT_CONFIG_KEY_$n=includeIf.gitdir:$BW_COMMON.path" \
    "GIT_CONFIG_VALUE_$n=$BW_RUN/config-shared" \
    "GIT_CONFIG_KEY_$((n + 1))=includeIf.gitdir:$BW_COMMON/worktrees/*.path" \
    "GIT_CONFIG_VALUE_$((n + 1))=$BW_RUN/config"
}

_bw_spawn() {
  cd "$BW_PATH" || return
  BW_STASHES="$(_bw_stash_list)"
  _bw_limits
  spawn_model "$@"
  export "GIT_CONFIG_COUNT=$BW_GIT_CONFIG"
  cd "$PROJECT_DIR" || return
}

# ---- after the model --------------------------------------------------------

# Make git commands in the worktree mean the worktree. Without its .git file git
# would find the shared checkout around it instead.
_bw_attach() {
  [ -d "$BW_PATH" ] || return 1
  [ -d "$BW_PATH/.git" ] || { rm -f "$BW_PATH/.git"; printf 'gitdir: %s\n' "$BW_ADMIN" >"$BW_PATH/.git"; }
  [ "$(_bw_git rev-parse --absolute-git-dir 2>/dev/null)" -ef "$BW_ADMIN" ]
}

# _bw_settle MESSAGE [GIT-COMMIT-OPTIONS]: put everything in the worktree on the
# build's branch. Fails when git or a commit hook refuses, when the model ended
# somewhere else, or when a branch cannot hold it (_bw_nested).
_bw_settle() {
  local message="$1" left; shift
  if [ "$(_bw_git symbolic-ref -q HEAD)" != "refs/heads/$BW_BRANCH" ]; then
    _bw_git -c core.hooksPath=/dev/null checkout -q --detach >>"$LOG_FILE" 2>&1 || return 1
  fi
  left="$(_bw_left)" || return 1
  if [ -n "$left" ]; then
    { _bw_git add -A && _bw_git commit -q -m "$message" "$@"; } >>"$LOG_FILE" 2>&1 || return 1
  fi
  BW_HEAD="$(_bw_git rev-parse HEAD)" || return 1
  _bw_git merge-base --is-ancestor "refs/heads/$BW_BRANCH" "$BW_HEAD" &&
    _bw_git update-ref "refs/heads/$BW_BRANCH" "$BW_HEAD" && [ -z "$(_bw_nested)" ]
}

# The repositories inside the worktree, such as submodules.
_bw_inner() {
  local path
  _bw_git ls-files -s -z | tr '\0' '\n' | sed -n $'s/^160000 [^\t]*\t//p' | while IFS= read -r path; do
    [ ! -e "$BW_PATH/$path/.git" ] || printf '%s\n' "$path"
  done
}

# The files in them that git does not track and that no .gitignore names.
_bw_loose() {
  local path file
  _bw_inner | while IFS= read -r path; do
    git -C "$BW_PATH/$path" ls-files -z --others --exclude-standard | tr '\0' '\n' |
      while IFS= read -r file; do printf '%s/%s\n' "$path" "$file"; done
  done
}

# What is new in them since the setup: files, and repositories with edits or with commits
# that their remotes lack. A branch here records only the name of a commit there.
_bw_nested() {
  local path known
  if [ -e "$BW_RUN/loose" ]; then _bw_loose | grep -vxFf "$BW_RUN/loose"; else _bw_loose; fi
  _bw_inner | while IFS= read -r path; do
    known="$(_bw_git rev-parse -q --verify "$BW_SAFE:$path")"
    if [ -n "$(_bw_git --literal-pathspecs status --porcelain --untracked-files=no --ignore-submodules=untracked -- "$path")" ] || {
         [ -n "$(_bw_unshared "$path" "$known" </dev/null)" ] &&
         # Its remote may have them under a tag only.
         [ -n "$(git -C "$BW_PATH/$path" ls-remote --tags 2>/dev/null | sed 's/^\([0-9a-f]*\).*/^\1/' | _bw_unshared "$path" "$known")" ]; }; then
      printf '%s\n' "$path"
    fi
  done
}

_bw_unshared() {
  git -C "$BW_PATH/$1" rev-list -1 --ignore-missing --stdin HEAD --branches --not --remotes ${2:+"$2"} 2>/dev/null
}

# Keep what is there on a local branch, whatever the commit hooks say. Fails when
# something could not be committed. (In a trap a bare `return` gives the status
# from before the trap, so name it.)
_bw_save() {
  local left
  _bw_settle "Unfinished: $BW_BRANCH" --no-verify --no-gpg-sign && return 0
  BW_NESTED="$(_bw_nested)"
  [ -z "$BW_NESTED" ] || { _bw_log "in a repository of its own:"$'\n'"$BW_NESTED"; BW_NESTED="$(_bw_list "$BW_NESTED")"; return 1; }
  left="$(_bw_left)" && [ -z "$left" ] || return 1
  # The model ended somewhere else, on commits that are not on top of the branch.
  BW_STRAY="$BW_BRANCH-stray-$(_bw_git rev-parse --short=12 HEAD)"
  _bw_git branch -f "$BW_STRAY" HEAD >>"$LOG_FILE" 2>&1 || return 1
  _bw_log "commits made outside $BW_BRANCH are on local branch $BW_STRAY"
}

_bw_stash_list() { git -C "$PROJECT_DIR" stash list --format='%H %gs' 2>/dev/null; }

# All worktrees share one list of stashes, and no hook sees a `git stash pop`. Look at
# what disappeared from the list during the run, and put it back unless somebody applied
# it in the shared checkout. Fails when the build changed the same files, because then
# that work may be in it.
_bw_stashes() {
  local now sha message files back="" used=0
  now="$(_bw_stash_list)"
  while read -r sha message; do
    [ -n "$sha" ] && ! grep -q "^$sha" <<<"$now" || continue
    # New files that were stashed with -u are in a third parent.
    files="$(_bw_names diff --name-only "$sha^" "$sha"; _bw_names ls-tree -r --name-only "$sha^3")"
    ! grep -qxFf <(printf '%s\n' "$files") <(_bw_names diff --name-only "$BW_SAFE" "$BW_HEAD") || used=1
    ! _bw_applied "$sha" "$files" || continue
    # Git drops the last stash in two steps, and the model's limits stop the second one.
    [ -n "$now" ] || git -C "$PROJECT_DIR" update-ref -d refs/stash "$sha" 2>/dev/null
    git -C "$PROJECT_DIR" stash store -m "$message" "$sha" >>"$LOG_FILE" 2>&1
    back="$back${back:+, }\"$message\""
  done <<<"$BW_STASHES"
  BW_STASHES=""
  [ -z "$back" ] || _bw_also "A git stash disappeared while the build ran and is back in the list: $back. If you took it out yourself, find it with git stash list and drop that one."
  return "$used"
}

_bw_names() { git -C "$PROJECT_DIR" -c core.quotePath=false -c diff.renames=false "$@" 2>/dev/null; }

# _bw_applied STASH FILES: the shared checkout has each of these files as the stash has it.
_bw_applied() {
  local file
  ! grep -qxFf <(printf '%s\n' "$2") <(_bw_names diff --name-only "$1") || return 1
  while IFS= read -r file; do
    [ -e "$PROJECT_DIR/$file" ] || return 1
  done < <(_bw_names ls-tree -r --name-only "$1^3")
}

# What a project's config says about judging a build, to see whether it changed.
_bw_measure() { jq -c '[(.build // {} | .forbidden_paths, .in_scope_paths | . // [] | sort), .gates]' 2>/dev/null; }

# Whether other rules hold now than when this run started. A checkout that has no
# config right now, or half of one, changes nothing if git has it: _bw_fence reads that too.
_bw_rules_changed() {
  local now
  now="$(load_config_json "$CONFIG_FILE" 2>/dev/null | _bw_measure)"
  [ -n "$now" ] || ! git -C "$PROJECT_DIR" cat-file -e "$BW_BASE:.agents/config.toml" 2>/dev/null || return 1
  [ "$now" != "$(jq_from_json "$CFG_JSON" -c . | _bw_measure)" ]
}

# _bw_pushed TRUNK-COMMIT: name what changed on origin during the run and holds
# commits made here. The runner has pushed nothing yet. The reflogs tell the
# commits the model made from the ones it only fetched.
_bw_pushed() {
  local refs
  refs="$(git -C "$PROJECT_DIR" ls-remote origin 2>>"$LOG_FILE")" || return 1
  {
    git -C "$PROJECT_DIR" rev-list -1 "$BW_HEAD" --not "$1" "$BW_SAFE"
    { _bw_git log -g --format='%H %gs' HEAD; _bw_git log -g --format='%H %gs' "refs/heads/$BW_BRANCH"; } |
      sed -nE -e '/ cherry-pick: fast-forward$/d' \
        -e 's/^([0-9a-f]+) (commit|cherry-pick|revert|am)[ :(].*/\1/p' \
        -e 's/^([0-9a-f]+) [^:]*\((pick|reword|edit|squash|fixup|continue)\):.*/\1/p' \
        -e 's/^([0-9a-f]+) [^:]*: Merge made.*/\1/p'
    printf '\n%s\n\n%s\n' "$BW_REFS" "$refs"
    # Somebody may have pushed on top of it since.
    git -C "$PROJECT_DIR" rev-list "$BW_BASE..$1" | sed "s|\$| refs/heads/$TRUNK_BRANCH|"
  } | awk -v own="refs/heads/$BW_BRANCH" '
    !NF { section++; next }
    !section { made[$1]; next }
    section == 1 { before[$0]; next }
    ($0 in before) || $2 == "HEAD" || ($2 in seen) || !(($1 in made) || $2 == own) { next }
    { seen[$2]; name = $2 }
    name ~ /^refs\/pull\// { split(name, part, "/"); name = "pull request " part[3] }
    { sub(/^refs\/(heads\/)?/, "", name); printf "%s%s", comma, name; comma = ", " }'
}

# The start of a text as one line. jq counts whole characters in any locale.
_bw_says() {
  printf '%s' "$1" | jq -rRs '.[0:600] | gsub("\\s+"; " ") | .[0:300] | gsub("^[^\\p{L}\\p{N}]+|[ .]+$"; "")
    | if . == "" then . else " It says: \"\(.)\"." end'
}

# What a nightly result says about the work: ready, failed, none (it tried nothing) or unclear.
_bw_verdict() {
  jq -r 'if (.items | type) != "array" then "unclear" else
    [.items[] | select(.classification == "ATTEMPT") | .outcome // "pr_opened"]
    | if . == [] then "none" elif all(. == "pr_opened") then "ready"
      elif any(. == "pr_opened") then "unclear" else "failed" end end' "$RESULT_FILE" 2>/dev/null
}

# Check what the model left, push it and open the pull request.
_bw_publish() {
  local ticket="$1" title="${2:0:200}" about="$3" clean=1 kept base pushed out rc scan report="${SPAWN_TEXT:0:20000}" owner

  # A model that removed its own worktree still has its branch.
  [ -d "$BW_PATH" ] || _bw_add -f -f "$BW_PATH" "$BW_BRANCH"
  _bw_attach || {
    _bw_fail worktree_lost "The model removed or damaged its worktree, so its work could not be checked.$(_bw_kept) Build again."
    return; }
  title="${title:-$(_bw_git log --reverse --format=%s "$BW_SAFE..refs/heads/$BW_BRANCH" | head -n 1)}"
  title="${title:-Nightly build $(date -u +%Y-%m-%d)}"
  if [ "$SPAWN_RC" -ne 0 ] || [ -n "$(_bw_git ls-files -u)" ] ||
     ! _bw_settle "$title" -m "The build runner committed this: the model had left it uncommitted."; then
    clean=0
    _bw_save
  fi

  base="$(_bw_fetch)" || base="$BW_BASE"
  kept="$(_bw_kept)"
  if ! pushed="$(_bw_pushed "$base")"; then
    _bw_fail remote_unreadable "origin could not be read after the build, so nothing was published.$kept Check the network, then build again."
  elif [ -n "$pushed" ]; then
    _bw_fail already_published "The build's commits are already on origin, at: $pushed. The runner did not push them, and nothing has checked them. Look at them now, and close or revert what you do not want.$kept"
  elif ! _bw_stashes; then
    _bw_fail stash_taken "No pull request: a git stash of this project disappeared while the build ran, and the build changed the same files, so the model may have used it.$kept Take out what came from the stash, then build again."
  elif _bw_rules_changed; then
    _bw_fail fence_changed "No pull request: forbidden_paths, in_scope_paths or [gates] in .agents/config.toml changed while the build ran, so it is unclear which rules count.$kept Check that file, then build again."
  elif [ "$SPAWN_RC" -eq 124 ]; then
    _bw_fail timed_out "The model ran out of time ($WALL_CLOCK seconds).$kept Raise [build] wall_clock_sec or make the task smaller, then build again."
  elif [ "$SPAWN_RC" -ne 0 ]; then
    _bw_fail model_failed "The model stopped with exit code $SPAWN_RC. The reason is at the end of $LOG_FILE.$kept"
  elif [ -n "$BW_NESTED" ]; then
    _bw_fail nested_work "No pull request: the build worked in a repository inside this one, and no remote of that has the work: $BW_NESTED.$kept"
  elif [ "$clean" -eq 0 ]; then
    _bw_fail not_committed "No pull request: the model left changes that could not be committed cleanly (a merge conflict, a commit hook that refused them, or work outside its branch). See the end of $LOG_FILE.$kept"
  elif grep -qE '^[^[:alnum:]]*NOT READY' <<<"$SPAWN_TEXT" &&
       ! { [ -z "$ticket$kept" ] && [ "$(_bw_verdict)" = none ]; }; then # some say it when there was nothing to do
    _bw_fail not_ready "The build stopped before the work was ready.$(_bw_says "${SPAWN_TEXT#*NOT READY}")$kept Settle that, then build again."
  elif [ -z "$kept" ] || _bw_git diff --quiet "$BW_SAFE" "$BW_HEAD"; then
    BW_OUTCOME=nothing
    [ -z "$ticket" ] || _bw_fail nothing "The build ended without changing anything.$(_bw_says "$SPAWN_TEXT") Check the ticket, then build again."
    return 1
  elif [ -n "$ticket" ]; then
    [ -n "$SPAWN_TEXT" ] || _bw_fail not_ready "The model ended without a last message, so nothing says that its work is ready.$kept Look at that branch, then build again."
  else
    case "$(_bw_verdict)" in
      ready) ;;
      failed) BW_OUTCOME=nothing; _bw_log "the build says its attempt failed.$kept"; return 1 ;;
      *) _bw_fail not_ready "The build left changes, but its result does not say that they are ready, so nothing was published.$kept Look at that branch." ;;
    esac
  fi
  [ -z "$BW_REASON" ] || return 1

  out="$(_bw_fence --base "$base" --head "$BW_HEAD")"; rc=$?
  _bw_log "path fence (exit $rc): $out"
  if [ "$rc" -eq 1 ]; then
    _bw_fail outside_fence "No pull request: the build changed files it may not touch. $(_bw_list "$out").$kept If the change is right, make it yourself, or change [build] in .agents/config.toml and build again."
    return
  elif [ "$rc" -ne 0 ]; then
    _bw_fail fence_failed "No pull request, because the changed files could not be checked. $out.$kept"
    return
  fi
  scan="$(_bw_scan "$base")"; rc=$?
  if [ "$rc" -eq 1 ]; then
    _bw_fail secret_found "No pull request: there may be a secret in the build's commits. $(_bw_list "$scan").$kept If it is none, list it under allow in [gates] in .agents/config.toml and land that. Then build again."
    return
  elif [ "$rc" -ne 0 ]; then
    _bw_fail scan_failed "No pull request, because the secret scan could not run: $scan.$kept Correct that, then build again."
    return
  fi

  BW_NEXT="It was being published: look on GitHub for branch $BW_BRANCH and its pull request before you build again."
  _bw_mark
  _bw_git push origin "$BW_HEAD:refs/heads/$BW_BRANCH" >>"$LOG_FILE" 2>&1 || {
    _bw_fail push_failed "The work passed the path check, but the push to origin failed. The reason is at the end of $LOG_FILE.$kept"
    return; }
  BW_SAFE="$BW_HEAD"
  _bw_mark
  # The gate script reads this as a commit message: there "fix:" at the start asks for a
  # test, and some lines count as comments. Neither goes for a pull request.
  if ! { { echo "A pull request"; printf '%s\n' "$title" "$report" | sed 's/^/ /'; } >"$BW_RUN/message" &&
         scan="$(_bw_gate message "$BW_RUN/message")"; }; then
    _bw_log "scan of the pull request's text: $scan"
    title="Build ${BW_BRANCH#build/}"
    report="The build's own report was left out, because it may hold a secret."
    _bw_also "Its title and text do not show what the build reported, because that may hold a secret. The report is at the end of $LOG_FILE."
  fi
  BW_PR_URL="$(cd "$PROJECT_DIR" && gh pr create --base "$TRUNK_BRANCH" --head "$BW_BRANCH" --title "$title" --body "$report

## Acceptance
- $about

## Verification
- The text at the top is the build's own report.
- Path check by the runner, on commit ${BW_HEAD:0:12}: $out.
- The checks on this pull request are the gate." 2>>"$LOG_FILE")" || {
    BW_PR_URL=""
    _bw_fail pr_failed "Branch $BW_BRANCH is on origin, but the pull request did not open. The reason is at the end of $LOG_FILE. Open it with: gh pr create --head $BW_BRANCH"
    return; }
  BW_PR_URL="$(tail -n 1 <<<"$BW_PR_URL")"
  BW_OUTCOME=opened BW_FIELDS=("branch=$BW_BRANCH" "pr_url=$BW_PR_URL")
  BW_NEXT="Pull request $BW_PR_URL is open."
  _bw_mark
  _bw_log "opened $BW_PR_URL"
  # GitHub refuses the author as reviewer, which is normal when the crew works
  # from the owner's account.
  owner="$(jq_from_json "$CFG_JSON" -r '.project_owner // empty')"
  [ -z "$owner" ] || (cd "$PROJECT_DIR" && gh pr edit "$BW_PR_URL" --add-reviewer "$owner") >>"$LOG_FILE" 2>&1 || true
}

# The model wrote its result before anything was checked. Replace what it says
# about branches and pull requests with what happened.
_bw_result() {
  local kept=""
  [ -z "$BW_BRANCH" ] || ! _bw_has_work || kept="$BW_BRANCH"
  if [ "$BW_OUTCOME" = nothing ] && jq -e 'any(.items[]?; .outcome == "pr_opened")' "$RESULT_FILE" >/dev/null 2>&1; then
    _bw_fail nothing "The build reports a pull request, but it changed nothing in its worktree. See $LOG_FILE."
  fi
  if ! jq -e 'type == "object"' "$RESULT_FILE" >/dev/null 2>&1; then
    [ -n "$BW_REASON" ] || return 0
    echo '{}' >"$RESULT_FILE"
  fi
  jq --arg outcome "$BW_OUTCOME" --arg reason "$BW_REASON" --arg branch "$BW_BRANCH" \
    --arg url "$BW_PR_URL" --arg kept "$kept" '
    .items = [(.items | arrays)[] | objects | if .classification != "ATTEMPT" then . else
      del(.branch, .pr_url) + (if $kept == "" then {} else {branch: $kept} end)
      | if (.outcome // "pr_opened") != "pr_opened" then .
        elif $outcome == "opened" then . + {outcome: "pr_opened", branch: $branch, pr_url: $url}
        elif $outcome == "outside_fence" then . + {outcome: "scope_blew"}
        else del(.outcome) end end]
    | if $reason == "" then . else .pass = false | .errors = [(.errors | arrays)[], $reason] end' \
    "$RESULT_FILE" >"$RESULT_FILE.tmp" 2>>"$LOG_FILE" && mv "$RESULT_FILE.tmp" "$RESULT_FILE"
}

# ---- cleaning up ------------------------------------------------------------

# Save what is not published on the local branch, then remove the worktree. Whatever
# point it was cut off at, the exit trap or the next build can start it again.
_bw_end() {
  local path="$BW_PATH" how="delete that folder."
  [ -n "$path" ] || return 0
  export "GIT_CONFIG_COUNT=$BW_GIT_CONFIG"
  cd "$PROJECT_DIR" || return 1
  _bw_stashes
  git -C "$PROJECT_DIR" worktree unlock "$path" >>"$LOG_FILE" 2>&1
  [ -z "$BW_ADMIN" ] || rm -f "$BW_ADMIN/index.lock" # from a git command that was killed
  if [ -n "$BW_SAFE" ] && [ -z "$BW_SAVED" ] && [ -d "$path" ] &&
     ! { _bw_attach && how="run: git worktree remove --force $path" && _bw_save; }; then
    _bw_also "The work in $path could not be saved on a branch${BW_NESTED:+, because of what is in $BW_NESTED}, so that worktree is still there. Look at it, then $how"
  else
    BW_SAVED=1
    _bw_mark
    { git -C "$PROJECT_DIR" worktree remove -f -f "$path" || rmdir "$path"; } >>"$LOG_FILE" 2>&1
    [ ! -e "$path" ] || _bw_also "The worktree $path could not be removed completely. Delete that folder by hand."
  fi
  # Git keeps it while a worktree that is still there has it checked out.
  _bw_has_work || git -C "$PROJECT_DIR" branch -q -D "$BW_BRANCH" >>"$LOG_FILE" 2>&1
  BW_PATH=""
}

# The exit trap. A run that is not done when it gets here was stopped.
_bw_exit() {
  local rc=$?
  trap '' HUP INT TERM PIPE
  if [ -z "$BW_DONE" ]; then
    _bw_end
    _bw_report stopped "exit_code=$rc" "duration_s=$(($(date +%s) - JOB_START))" ${TICKET_LINEAGE[@]+"${TICKET_LINEAGE[@]}"}
    [ "$MODE" != live ] || rc=0 # the owner knows, and a failed unit would page again
  fi
  _bw_forget
  [ -z "$MODEL_RESULT" ] || rm -f "$MODEL_RESULT"
  [ "$MODE" != ticket ] || echo "$BW_NEWS" # last, because the work queue that reads it may be gone
  exit "$rc"
}

# _bw_report stopped|killed [FIELD...]: the notice and the job.end of a run that was cut off.
_bw_report() {
  local how="$1"; shift
  BW_NEWS="The build${BW_BRANCH:+ ${BW_BRANCH#build/}} was $how before it was done.$(_bw_kept) $BW_NEXT${BW_ALSO:+ $BW_ALSO}"
  quartet_notify --class actionable \
    --episode "$(agent_episode "$PROJECT_NAME" "$ROLE" "$MODE" "$how ${BW_RUN:-$JOB_START}" "")" \
    "$PROJECT_NAME $DISPLAY_TITLE FAILED ($MODE)" "$BW_NEWS" || true
  [ ! -x "$LOG_EVENT" ] || "$LOG_EVENT" "$SVC" job.end \
    mode="$MODE" status=fail reason="$how" project="$PROJECT_NAME" "$@"
}

# A run that was killed outright could neither clean up nor tell anybody. Its marker
# names a process that is gone. A worktree without a marker is somebody else's.
_bw_sweep() {
  local pid
  for BW_RUN in "$BW_COMMON"/shipyard/build.*; do
    [ -f "$BW_RUN/run" ] || continue
    { read -r pid; read -r MODE; read -r QUARTET_RUN_ID; IFS= read -r BW_PATH; read -r BW_BRANCH; IFS= read -r BW_ADMIN
      read -r BW_SAFE; read -r BW_SAVED; read -r BW_NEXT; } <"$BW_RUN/run"
    case "$(ps -p "$pid" -o args= 2>/dev/null)" in *runner.sh*) continue ;; esac
    BW_ALSO="" BW_STRAY="" BW_NESTED=""
    _bw_mark # this run finishes it, and no other
    _bw_end
    _bw_report killed
    _bw_forget
  done
}
