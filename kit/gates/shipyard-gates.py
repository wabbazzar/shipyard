#!/usr/bin/env python3
"""shipyard-gates.py: the commit, push and CI checks of a Shipyard project.

Shipyard installs this file as scripts/shipyard-gates.py and replaces it on every
install, so do not edit the copy. Settings go under [gates] in .agents/config.toml.

  secrets [SCOPE]      only scan: --tree (tracked files, the default), --staged or --push [REMOTE URL]
  commit               scan what is staged for a commit
  message FILE         scan a commit message; a "fix:" commit must change a test
  push [REMOTE URL]    scan every commit the remote lacks, then run typecheck and test_cmd
  ci [--base REV]      scan every tracked file and every commit since REV, then the same
  land                 send HEAD to the trunk: open a pull request, wait for its checks, move the trunk
  origin               print the name of the trunk, then owner/name when origin is on GitHub
  self-test            plant one example of each rule and check that it is found
  hook NAME [ARG...]   what the installed Git hooks run

Exit 0 pass, 1 blocked, 2 could not run. Git stops the commit or push on 1 and 2.
land also exits 3 when it stopped waiting or the owner has to merge, and 4 when you must rebase first.
A finding names the file, line and rule. It never shows the text that matched.
"""
import os
import sys

# scripts/ may hold a file named like a standard module. Never import from there.
sys.path[:] = [entry for entry in sys.path if entry != os.path.dirname(os.path.realpath(__file__))]

import argparse
import contextlib
import functools
import json
import re
import subprocess
import tempfile
import time
import traceback
from fnmatch import fnmatchcase
from pathlib import Path

if sys.version_info < (3, 11):  # no tomllib; a newer Python may be installed beside this one
    for name in ("python3.13", "python3.12", "python3.11", "python3.14", "python3.15"):
        with contextlib.suppress(OSError):
            os.execvp(name, [name, *sys.argv])
    print("gates: could not run: this needs Python 3.11 or newer on PATH", file=sys.stderr)
    sys.exit(2)

import tomllib

CONFIG = ".agents/config.toml"
MARKER = "leak-allow"
GIT_ENV = dict(os.environ, GIT_NO_REPLACE_OBJECTS="1", GIT_OPTIONAL_LOCKS="0")
LONG, HEX = "a1B2c3D4e5" * 6, "0123456789abcdef" * 4
# What is not a secret although it has the shape of one: an example, your-..., one character again and again.
PLACEHOLDER = re.compile(rb"(?i)example|your[-_]|x{4}$|(\w)\1{7}")
# Files with a private name that are usually public. Only their content is checked.
PUBLIC_FILE = re.compile(rb"(?is)(?:^|/)(?:\.env\.(?:development|test)|templates/(?:.*/)?secrets?\.ya?ml)$")

# Rule, the profile it starts at, pattern, examples (one a line). They are split in two so that
# this file passes its own scan. "private-file" is matched against the path.
RULES = [
    ("private-key", "secrets", rb"-----BEGIN[ A-Z0-9]{0,40}PRIVATE KEY(?: BLOCK)?-----",
     "-----BEGIN RSA PRIVATE" " KEY-----"),
    ("anthropic-key", "secrets", rb"sk-ant-[\w-]{8,}", "sk-" "ant-" + LONG),
    ("openai-key", "secrets", rb"(?<![A-Za-z0-9])sk-(?:(?:proj|svcacct|admin)-[\w-]{20,}|[A-Za-z0-9]{32,})",
     "sk-" "proj-" + LONG),
    ("github-token", "secrets", rb"gh[pousr]_[A-Za-z0-9]{20,}|github_pat_\w{20,}", "github" "_pat_" + LONG),
    ("gitlab-token", "secrets", rb"glpat-[\w-]{20,}", "glpat" "-" + LONG),
    ("aws-key", "secrets", rb"(?:AKIA|ASIA)[0-9A-Z]{16}(?![A-Za-z0-9])", "AK" "IA" + "Q7" * 8),
    ("google-key", "secrets", rb"AIza[\w-]{35}|GOCSPX-[\w-]{28}", "AI" "za" + LONG[:35]),
    ("slack-token", "secrets", rb"xox[abeoprs]-[A-Za-z0-9-]{10,}|xoxc-[0-9][A-Za-z0-9-]{30,}|xoxd-[A-Za-z0-9%+/]{40,}"
                               rb"|xapp-[0-9]-[A-Za-z0-9-]{40,}|hooks\.slack\.com/services/[A-Za-z0-9/]{30,}",
     "xox" "b-" + LONG + "\nxox" "c-1" + LONG + "\nxox" "d-" + LONG + "\nxa" "pp-1-" + LONG),
    ("discord-webhook", "secrets", rb"discord(?:app)?\.com/api/(?:v[0-9]+/)?webhooks/[0-9]{17,20}/[\w-]{60,}",
     "discord.com/api/web" "hooks/" + HEX[1:10] * 2 + "/" + LONG),
    ("stripe-key", "secrets", rb"[rs]k_live_[A-Za-z0-9]{20,}", "sk_" "live_" + LONG),
    ("npm-token", "secrets", rb"npm_[A-Za-z0-9]{36}", "npm" "_" + LONG),
    ("pypi-token", "secrets", rb"pypi-[\w-]{50,}", "pypi" "-" + LONG),
    ("sendgrid-key", "secrets", rb"SG\.[\w-]{16,32}\.[\w-]{32,64}", "SG" "." + LONG[:22] + "." + LONG[:43]),
    ("huggingface-token", "secrets", rb"\bhf_[A-Za-z0-9]{30,}", "hf" "_" + LONG),
    ("telegram-token", "secrets", rb"(?<![0-9])[0-9]{8,10}:AA[\w-]{33}", "123456789" ":AA" + LONG[:33]),
    ("openrouter-key", "secrets", rb"sk-or-v1-[0-9a-f]{40,}", "sk-" "or-v1-" + HEX),
    ("groq-key", "secrets", rb"gsk_[A-Za-z0-9]{40,}", "gsk" "_" + LONG),
    ("xai-key", "secrets", rb"xai-[A-Za-z0-9]{60,}", "xai" "-" + LONG),
    ("webhook-secret", "secrets", rb"whsec_[A-Za-z0-9+/]{24,}", "whsec" "_" + LONG),
    ("shopify-token", "secrets", rb"shpat_[0-9a-f]{32}", "shpat" "_" + HEX),
    ("digitalocean-token", "secrets", rb"dop_v1_[0-9a-f]{64}", "dop" "_v1_" + HEX),
    ("supabase-token", "secrets", rb"sbp_(?:oauth_)?[0-9a-f]{40}", "sbp" "_" + HEX),
    # Not the two keys that Microsoft publishes for its emulators.
    ("azure-key", "secrets", rb"AccountKey=(?!Eby8vdM02x|C2y6yDjf5/)[A-Za-z0-9+/]{60,}", "Account" "Key=" + LONG),
    # Not a password: a variable, a placeholder, the user name again, fewer than four characters, or for this machine.
    ("credential-url", "secrets", rb"(?i)(?<=[a-z0-9])://([^\s/:@\"'`<>]{0,64}):(?![$#{\[<*]|%[sv(]"
                                  rb"|(?:\1|password|passwd|pass|pwd|secret|token|changeme|(.)\2*|your[\w-]*)@)"
                                  rb"([^\s/@\"'`<>]{4,128})@(?!(?:localhost|127\.0\.0\.1|\[::1\])(?![\w.-]))",
     "https://app:" "hunter22@db.example.com"),
    ("private-file", "secrets",
     rb"(?i)(?:^|/)(?![^/]*(?:example|sample|template)[^/]*$)(?:\.env(?:rc)?(?:[._-][^/]*)?"
     rb"|[^/]+\.(?:env|tfvars(?:\.json)?)"
     rb"|id_(?:rsa|dsa|ecdsa|ed25519)|[^/]*\.(?:pem|key|ppk|p12|pfx|jks|keystore|kdbx?)"
     rb"|\.(?:netrc|pgpass|pypirc|htpasswd|git-credentials)|(?:credentials|secrets?)\.(?:json|ya?ml|toml|ini)"
     rb"|(?:client_secret|service[-_]account)[^/]*\.json|(?:cookies|storage[-_]?state)\.(?:json|txt))$", ".env\n.envrc\nprod.tfvars"),
    # Only where a path starts: not after a name, a dot or a closing bracket. One letter is no name in "\n", in an option
    # such as -I, in a color code and in /c/Users, and in a binary file it can be a length. /var and /usr can hold /home.
    # "@/home/..." in quotes is an import alias; without them it is a file for curl or Claude Code.
    ("home-path", "public",
     rb"/home/(?:(?<![\w.@~*)}\]]/home/)|(?<=@/home/)(?<![\"'`~]@/home/)|(?<=[\\-]\w/home/)|(?<=[0-9\[][mK]/home/)|(?<=/(?:var|usr)/home/)"
     rb"|(?<=[\0-\x08\x0e-\x1f\xc0-\xff][!-~]/home/))"
     rb"(?!user\b|(?:node|runner|vscode|ubuntu|linuxbrew)(?![\w-]))[a-z][a-z0-9_-]+"
     rb"|/Users/(?:(?<![\w.@~*)}\]]/Users/)|(?<=@/Users/)(?<![\"'`~]@/Users/)|(?<=[\\/-]\w/Users/)|(?<=[0-9\[][mK]/Users/)"
     rb"|(?<=[\0-\x08\x0e-\x1f\xc0-\xff][!-~]/Users/))"
     rb"(?!(?:you|user|name|username|me|Shared|runner)\b)[A-Za-z][\w.-]+"
     rb"|(?:ssh|sftp|rsync)://[^\s/]+/(?:home|Users)/(?!(?:you|user|name|username|me|node|runner|vscode|ubuntu)(?![\w-]))[A-Za-z][\w.-]+",
     "/home" "/alice\n/Users" "/alice\nssh" "://alice@nas/home/" "alice"),
    ("private-email", "public", rb"(?i)(?<=[\w.%+-])@(?:gmail|googlemail|yahoo|outlook|hotmail|icloud|proton"
                                rb"|protonmail|aol|gmx|fastmail)\.[a-z]+", "alice" "@gmail.com"),
    # 555-0100 to 555-0199 are for examples, in every area code.
    ("real-phone-number", "public", rb"\+1(?!555|[0-9]{3}55501)[0-9]{9}", "+1" "2065559876"),
    ("tailnet-host", "public", rb"(?<=[a-z0-9-])\.ts\.net", "box.tail1234" ".ts.net"),
    ("signal-uuid-pair", "public", rb"sourceUuid.{0,40}[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}",
     "sourceUuid=0123" "4567-89ab-cdef-0123-456789abcdef"),
]


class CannotRun(Exception):
    """The check did not happen, so it must not count as a pass."""


def finds(pattern, data):
    """Whether a rule matches anything but placeholders. In a rule with groups the last one is the secret."""
    return any(not PLACEHOLDER.search(match[match.lastindex or 0]) for match in pattern.finditer(data))


def git(*args, data=b"", otherwise=None):
    """Git's output, or `otherwise` when Git fails. Git's own messages are dropped: they can quote a secret."""
    try:
        done = subprocess.run(["git", *args], input=data, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=GIT_ENV)
    except FileNotFoundError:
        raise CannotRun("git is not on PATH") from None
    if done.returncode and otherwise is None:
        raise CannotRun(f"git {args[0]} failed")
    return otherwise if done.returncode else done.stdout


def git_path(*args, otherwise=None):
    return os.fsdecode(git(*args, otherwise=otherwise).removesuffix(b"\n"))


def commit_id(name):
    """The commit a name stands for, or nothing when this checkout does not have it."""
    return git("rev-parse", "-q", "--verify", f"{name}^{{commit}}", otherwise=b"").strip()


@functools.cache
def reader():
    """One process that reads every object."""
    return subprocess.Popen(["git", "cat-file", "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, env=GIT_ENV)


def read(oid):
    pipe = reader()
    pipe.stdin.write(oid + b"\n")
    pipe.stdin.flush()
    header = pipe.stdout.readline().split()  # "<id> <kind> <size>" or "<id> missing"
    data = pipe.stdout.read(int(header[2]) + 1) if len(header) == 3 else b""  # Git adds a newline
    if not data or len(data) <= int(header[2]):
        raise CannotRun("Git cannot read one of its own objects; run git fsck")
    return data[:-1]


def has(commit, ancestor):
    """Whether `ancestor` is in the history of `commit`. No, when this clone lacks one of them."""
    return git("merge-base", "--is-ancestor", ancestor, commit, otherwise=False) is not False


def changed_files(*command, data=b""):
    """(commit, path, blob id) of each file that a Git diff command says was added or changed."""
    commit, parts = b"", iter(git(*command, "--raw", "-z", "--no-renames", "--no-abbrev", data=data).split(b"\0")[:-1])
    for part in parts:
        if not part.startswith(b":"):
            commit = part
            continue
        path, fields = next(parts), part.lstrip(b":").split()
        sides = len(fields) // 2  # a merge lists every parent, then the result
        if fields[sides - 1] not in (b"000000", b"160000"):  # deleted, submodule
            yield commit, path, fields[-2]


def committed_files(commits):
    # -c lists what a merge itself changed, not what it brought in from either side.
    return changed_files("diff-tree", "--stdin", "-r", "-c", "--root", data=b"".join(commit + b"\n" for commit in commits))


def trunk_of(config, ask):
    """The trunk, found in this order: `branch` in the config, origin/HEAD, main, master, the current branch.
    With `ask`, origin itself is asked before that last guess, which is wrong on a topic branch."""
    trunk = str(config.get("branch") or "") or git_path("symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD", otherwise=b"")
    for name in ("main", "master"):
        trunk = trunk or (name if commit_id(f"refs/heads/{name}") else "")
    if not trunk and ask:
        said = git("ls-remote", "--symref", "origin", "HEAD", otherwise=b"").decode(errors="replace")
        trunk = "".join(re.findall(r"^ref: refs/heads/(\S+)\tHEAD$", said, re.M))
    return (trunk or git_path("symbolic-ref", "-q", "--short", "HEAD", otherwise=b"") or "main").removeprefix("origin/")


def parsed(text):
    try:
        return tomllib.loads(text.decode())
    except ValueError:
        raise CannotRun(f"{CONFIG} is not valid TOML; fix it first") from None


def open_project(profile=None, ask=False):
    """Go to the top of the project and read [gates]. typecheck and test_cmd fall back to [release]."""
    top = git_path("rev-parse", "--show-toplevel", otherwise=b"")
    if not top:
        raise CannotRun("no Git working copy here; run it inside the project")
    os.chdir(top)
    file, text = Path(CONFIG), b""
    config = parsed(file.read_bytes()) if file.exists() else {}
    if "gates" not in config and "level" not in config.get("install", {}):
        # A branch from before the install takes the settings of the trunk. One that removed them has none.
        trunk = trunk_of(config, ask)
        for place in (f"refs/remotes/origin/{trunk}", f"refs/heads/{trunk}"):
            text = text or (b"" if has("HEAD", place) else git("show", f"{place}:{CONFIG}", otherwise=b""))
        if not text and not file.exists():
            # A linked worktree of a project that does not track its config has that of the main checkout.
            file = Path(git_path("rev-parse", "--git-common-dir")).parent / CONFIG
            text = file.read_bytes() if file.exists() else b""
        config = parsed(text) if text else config
    gates, release = config.get("gates", {}), config.get("release", {})
    if not isinstance(gates, dict) or not isinstance(release, dict):
        raise CannotRun(f"[gates] and [release] in {CONFIG} must be tables")
    settings = {"profile": "secrets", "hooks": "managed", "landing": "pr", "allow": [], **gates}
    for key, values in (("profile", ("secrets", "public")), ("hooks", ("managed", "project")), ("landing", ("pr", "push"))):
        if settings[key] not in values:
            raise CannotRun(f'[gates] {key} in {CONFIG} must be "{values[0]}" or "{values[1]}"')
    if not isinstance(settings["allow"], list) or not all(isinstance(entry, str) for entry in settings["allow"]):
        raise CannotRun(f'[gates] allow in {CONFIG} must be a list such as ["private-file:config/dev.pem"]')
    for key in ("typecheck", "test_cmd"):
        commands = [table[key] for table in (gates, release) if isinstance(table.get(key), str) and table[key].strip()]
        settings[key] = commands[0] if commands else None
    return {**settings, "profile": profile or settings["profile"], "trunk": trunk_of(config, ask)}


class Scan:
    def __init__(self, settings):
        self.rules = {rule: re.compile(pattern) for rule, starts_at, pattern, _ in RULES
                      if starts_at in ("secrets", settings["profile"])}
        self.name_rule = self.rules.pop("private-file")
        self.allow, self.allowed, self.files, self.findings = settings["allow"], 0, 0, []

    def report(self, rule, key, place, marked=False):
        """Record a match, unless its line or [gates] allow exempts it."""
        name = f"{rule}:{key}"
        if marked or any(entry == name or fnmatchcase(name, entry) for entry in self.allow):
            self.allowed += 1
        else:
            self.findings.append(f"LEAK [{rule}] {place}")

    def text(self, data, key, label=None, where=""):
        """Check content. `key` is what an allow entry names; `label` is what is shown."""
        for rule, pattern in self.rules.items():
            if pattern.search(data):
                for number, line in enumerate(data.split(b"\n"), 1):
                    if finds(pattern, line):
                        self.report(rule, key, f"{label or key}:{number}{where}", MARKER.encode() in line)

    def file(self, path, data, where=""):
        """Check a file's type, its name and its content, binary files included."""
        self.files += 1
        key, parts = os.fsdecode(path), path.replace(b"/", b"\n")  # so that a folder called home is not a home path
        in_name = [rule for rule, pattern in self.rules.items() if finds(pattern, parts)]
        plain = re.fullmatch(r"[\w./+@=,~()\[\]{}$% -]+", key, re.ASCII)
        label = "a file whose name is withheld" if in_name else key if plain else ascii(key)
        if self.name_rule.search(path) and not PUBLIC_FILE.search(path):
            in_name.append("private-file")
        for rule in in_name:
            self.report(rule, key, label + where)
        if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
            data = data.decode("utf-16", "replace").encode()
        self.text(data, key, label, where)

    def staged(self):
        for _, path, oid in changed_files("diff", "--cached"):
            self.file(path, read(oid))

    def tree(self):
        """Every tracked file as it is on disk, or from the index when it is not there."""
        for row in git("ls-files", "--stage", "-z").split(b"\0")[:-1]:
            mode, oid, _, path = re.split(rb"[ \t]", row, maxsplit=3)
            if os.path.islink(path):
                self.file(path, os.readlink(path))
            elif os.path.isfile(path):
                self.file(path, Path(os.fsdecode(path)).read_bytes())
            elif mode != b"160000":  # submodule
                self.file(path, read(oid))

    def commits(self, tips, known=()):
        """The message and files of each commit in tips and not in known. Returns {commit: [paths it changed]}."""
        # --ignore-missing: the remote can have commits that this clone lacks. The tips are here for certain.
        revs = b"\n".join([*tips, *(b"^" + oid for oid in known)])
        changed = {commit: [] for commit in git("rev-list", "--reverse", "--ignore-missing", "--stdin", data=revs).split()}
        for commit in changed:
            self.text(read(commit).partition(b"\n\n")[2], "commit message", where=f" in commit {commit[:10].decode()}")
        seen = set()
        for commit, path, oid in committed_files(changed):
            changed[commit].append(path)
            if (path, oid) not in seen:
                seen.add((path, oid))
                self.file(path, read(oid), f" in commit {commit[:10].decode()}")
        return changed

    def push(self, target, lines):
        """The names, tag messages and commits that a push sends. `lines` is the list that Git gives a pre-push hook."""
        if target and not lines:
            print("gates: note: no push list on stdin, so HEAD is checked. In a hook, run this before what reads stdin.")
        tips, known = ([], []) if lines else (commit_id("HEAD").split(), [])
        for line in lines.splitlines():
            sent = re.fullmatch(rb".* ([0-9a-f]{40,64}) (\S+) ([0-9a-f]{40,64})", line)
            if not sent:
                raise CannotRun("this is not the push list that Git gives a pre-push hook")
            tip, name, old = sent.groups()
            if not tip.strip(b"0"):
                continue  # deleting a branch sends nothing
            self.text(name, "branch or tag name")
            while (kind := git("cat-file", "-t", tip)) == b"tag\n":
                header, _, words = read(tip).partition(b"\n\n")
                self.text(words, "tag message")
                tip = header.split(b"\n")[0].removeprefix(b"object ")
            if kind != b"commit\n":
                raise CannotRun("a pushed name does not point at a commit, so its files have no names to check")
            tips.append(tip)
            known.append(old)
        if not tips:
            return {}
        # Skip only what the remote has right now. The remote branches on record can be out of date,
        # or describe another repository, for example after a private project got a public URL.
        if target:
            known += [row.split(b"\t")[0] for row in git("ls-remote", "--", target[-1], otherwise=b"").splitlines()]
        elif not lines:
            known = git("for-each-ref", "--format=%(objectname)", "refs/remotes").split()
        return self.commits(tips, known)

    def finish(self):
        print(*self.findings, f"gates: files checked: {self.files}, findings: {len(self.findings)}, "
                              f"allowed: {self.allowed}", sep="\n")
        if not self.findings:
            return 0
        print(f"gates: blocked. Take the value out. If it is not a secret, put {MARKER} on its line, "
              f'or add "rule:file" to allow under [gates] in {CONFIG}.')
        if any(" in commit " in finding for finding in self.findings):
            print("Deleting it in a newer commit does not help: change the commit that added it, for example with git "
                  "rebase -i. If it was ever pushed, replace the secret. If the remote has that commit, run git fetch.")
        return 1


def push(settings, target, lines):
    scan = Scan(settings)
    sent = scan.push(target, lines)
    if scan.finish():
        return 1
    names = [line.rsplit(b" ", 2)[1].decode(errors="replace") for line in lines.splitlines()]
    to_origin = bool(target and origin()) and pushed_to(target).lower() == origin().lower()
    verdict = to_trunk(settings, lines) if to_origin else ""
    if verdict == "refuse":
        print(f"gates: blocked. Commits reach {settings['trunk']} only after CI has passed. Keep your commit where it is "
              "and run this, in the background because it waits for the checks:\n    python3 scripts/shipyard-gates.py land")
        return 1
    if verdict == "revert" and len(names) == 1:
        print("gates: this only takes back what an earlier commit did, so it may go straight to the trunk")
        return 0
    if not sent:
        print("gates: no new commits to push, so typecheck and test_cmd did not run")
        return 0
    # The crew publishes through pull requests. An empty list can hold anything, the trunk too.
    if to_origin and names and f"refs/heads/{settings['trunk']}" not in names and (
            os.environ.get("QUARTET_ROLE") or all(name.startswith("refs/heads/land/") for name in names)):
        print("gates: this goes to a pull request, so CI runs typecheck and test_cmd")
        return 0
    if git("status", "--porcelain", "--untracked-files=no") or commit_id("HEAD") not in sent:
        print("gates: note: typecheck and test_cmd see the working copy, which is not exactly what is pushed "
              "(uncommitted changes, or another branch)")
    return run_commands(settings)


@functools.cache
def github(address):
    """owner/name of a repository address on GitHub, else nothing. The host of an SSH address can be an alias."""
    found = re.fullmatch(r"(?:([a-z+]+)://)?(?:[^/@]*@)?([^/:@]+)(?(1)(?::\d+)?/|:)/*([\w.-]+/[\w.-]+?)(?:\.git)?/*", address, re.I)
    if not found:
        return ""
    scheme, host, name = found.groups()
    known = ("github.com", "www.github.com", "ssh.github.com")
    if host.lower() not in known and (not scheme or "ssh" in scheme.lower()):
        with contextlib.suppress(OSError):  # no ssh here
            said = subprocess.run(["ssh", "-G", "--", host], stdin=subprocess.DEVNULL, capture_output=True, errors="replace").stdout
            host = "".join(re.findall(r"^hostname (\S+)$", said, re.M))
    return name if host.lower() in known else ""


def origin():
    """owner/name of origin on GitHub: as the config has it, or with Git's insteadOf rules, such as gh:owner/name."""
    return github(git_path("config", "remote.origin.url", otherwise=b"")) or github(git_path("remote", "get-url", "origin", otherwise=b""))


def pushed_to(target):
    """owner/name where a push goes. Git gives hooks the address after its insteadOf rules. When that is not on
    GitHub, the one that it stands for counts: in the config, or as typed when the remote has no name."""
    def lines(*command):
        return git(*command, otherwise=b"").decode(errors="replace").splitlines()
    name, address = target[0], target[-1]
    written = lines("config", "--get-all", f"remote.{name}.pushurl") or lines("config", "--get-all", f"remote.{name}.url")
    used = lines("remote", "get-url", "--push", "--all", name)
    return github(address) or github(dict(zip(used, written)).get(address, (written or [name])[-1]))


def to_trunk(settings, lines):
    """What a push to origin means for the trunk: "refuse", "revert" (may go at once), or nothing."""
    if settings["landing"] == "push":
        return ""
    for line in lines.splitlines():
        _, new, name, old = line.decode(errors="replace").rsplit(" ", 3)
        if name == f"refs/heads/{settings['trunk']}" and old.strip("0") and new.strip("0"):  # not its first push or its end
            return "revert" if only_takes_back(old, new) else "refuse"
    return ""


def only_takes_back(old, new):
    """Whether each commit from old to new puts files back exactly as they were before one commit that old has."""
    if not has(new, old):  # it also drops commits
        return False
    commits = git("rev-list", f"{old}..{new}", otherwise=b"").split()
    for commit in commits:
        undone = re.search(rb"\nThis reverts commit ([0-9a-f]{40,64})", read(commit))
        if not undone or not has(old, undone[1]) or b"\nThis reverts commit " in read(undone[1]):
            return False
        there, back = ([*pair] for pair in ((undone[1], undone[1] + b"^1"), (commit + b"^1", commit)))
        if git("diff-tree", "-r", "--raw", "--no-abbrev", *there) != git("diff-tree", "-r", "--raw", "--no-abbrev", *back):
            return False
    return bool(commits)


def run_commands(settings):
    """The project's own typecheck and tests, judged by their exit codes."""
    for key in ("typecheck", "test_cmd"):
        if not settings[key]:
            raise CannotRun(f"no {key} is set. Add {key} under [gates] in {CONFIG}. "
                            f'If this project has nothing to run, say so with {key} = "true"')
    # Tests that use Git must not inherit the repository this hook was started for.
    local = git("rev-parse", "--local-env-vars").decode().split()
    env = {name: value for name, value in os.environ.items() if name not in local or name.startswith("GIT_CONFIG")}
    for key in ("typecheck", "test_cmd"):
        print(f"gates: running {key}")
        code = subprocess.run(["bash", "-o", "pipefail", "-c", settings[key]], env=env, stdin=subprocess.DEVNULL).returncode
        if code:
            print(f"gates: blocked. {key} failed with exit code {code if code > 0 else 128 - code}. Fix it and try again.")
            return 1
    return 0


FIX = re.compile(rb"\s*fix(?:\((?!deps(?:-dev)?\))[^)\n]*\))?!?:", re.I)  # fix(deps) is a bot with a new version number
NO_TEST = re.compile(rb"^No-test:[ \t]*\S", re.I | re.M)
TEST_FILE = re.compile(rb"(?i:(?:^|/)(?:tests?|__tests__|spec|e2e)/|(?:^|[/._-])tests?[._-][^/]*$|[._-]spec\.[^/]+$|\.bats$)"
                       rb"|[a-z0-9](?:Tests?|Spec)\.\w+$")
NOT_A_TEST = re.compile(rb"^\.github/|\.(?:md|rst)$|spec\.(?:json|ya?ml)$", re.I)


def fix_without_test(which, message, paths):
    """1 when a commit fixes a bug, changes no test and does not say why."""
    tested = any(TEST_FILE.search(path) and not NOT_A_TEST.search(path) for path in paths)
    if tested or not FIX.match(message) or NO_TEST.search(message):
        return 0
    print(f"gates: blocked. {which} says it fixes a bug but changes no test. Add a test that fails without the fix, "
          "or add this line to the message: No-test: <reason>")
    return 1


def message(settings, file):
    text = re.split(rb"(?m)^\S+ -{20,} >8 -{20,}$", Path(file).read_bytes())[0]  # git commit -v adds the diff below this
    scan = Scan(settings)
    scan.text(text, "commit message")
    if (scan.findings or scan.allowed) and scan.finish():
        return 1
    text = re.sub(rb"(?m)^#.*$", b"", text).strip()
    paths, head = [path for _, path, _ in changed_files("diff", "--cached")], commit_id("HEAD")
    if head and (not paths or text.split(b"\n")[0] == read(head).partition(b"\n\n")[2].split(b"\n")[0]):
        paths += [path for _, path, _ in committed_files([head])]  # an amend or a reword: that commit's files count
    return fix_without_test("This commit", text, paths)


def ci(settings, base):
    scan, start = Scan(settings), commit_id(base)
    if not start:
        print("gates: note: there is no base commit to compare with, so every commit in this checkout is scanned and "
              "bug fixes are not checked for a test. In CI, set fetch-depth: 0 and pass --base.")
    scan.tree()
    changed = scan.commits([b"HEAD"], [start] if start else [])
    blocked = scan.finish()
    for commit, paths in changed.items() if start else ():
        headers, _, text = read(commit).partition(b"\n\n")
        if headers.count(b"\nparent ") < 2:  # a merge has its proof in the commits it brings in
            blocked = fix_without_test(f"commit {commit[:10].decode()}", text, paths) or blocked
    return blocked or run_commands(settings)


def gh(*args, otherwise=None):
    """GitHub's answer, or `otherwise` when gh fails."""
    try:
        done = subprocess.run(["gh", *args], stdin=subprocess.DEVNULL, capture_output=True, text=True)
    except FileNotFoundError:
        raise CannotRun("landing needs gh, the GitHub CLI, signed in (gh auth login). A project without it can set "
                        f'landing = "push" under [gates] in {CONFIG}') from None
    if done.returncode and otherwise is None:
        raise CannotRun(f"gh {' '.join(args[:2])}: {(done.stderr.strip().splitlines() or ['failed'])[-1]}")
    return otherwise if done.returncode else done.stdout


def checks_of(repo, number, commit):
    """One word for where a commit's checks are (passed, failed, running, none, over), and the names that failed."""
    pull = json.loads(gh("pr", "view", number, "--repo", repo, "--json", "state,headRefOid,statusCheckRollup"))
    if pull["state"] != "OPEN":
        return "over", []
    if pull["headRefOid"] != commit:  # GitHub is behind, or a newer commit joined
        return "running", []
    # A workflow counts too: between two of its jobs every check on record can be green. Each event has its own
    # result, because the same workflow can pass for the push and fail for the pull request.
    fields = "conclusion,databaseId,event,startedAt,workflowDatabaseId,workflowName"
    runs = json.loads(gh("run", "list", "--repo", repo, "--commit", commit, "--limit", "100", "--json", fields))
    entries = [((check.get("name") or check.get("context"), f"workflow {check.get('workflowName')}"), check) for check in pull["statusCheckRollup"] or []]
    entries += [((f"workflow {run['workflowName']}", run["workflowDatabaseId"], run["event"]), run) for run in runs]
    # The newest first. That is also what has not started yet: it has no date, or one in the year 1.
    entries.sort(key=lambda one: ((one[1].get("startedAt") or "9").replace("0001-", "9"), one[1].get("databaseId", 0)), reverse=True)
    results = {}
    for key, entry in entries:
        result = (entry.get("conclusion") or entry.get("state") or "").upper()
        # A run that was skipped takes nothing back, except that another event's run was cancelled.
        if key not in results or results[key] == "SKIPPED" and (result != "CANCELLED" or key[2:] == ("pull_request",)):
            results[key] = result
    # A newer run often cancels an older one. That has no say when the workflow runs, or has passed, for the pull request.
    alive = {part for key, result in results.items() if key[2:] == ("pull_request",) and result in ("", "SUCCESS") for part in key[:2]}
    results = {key: result for key, result in results.items() if result != "CANCELLED" or key[1] not in alive}
    failed = sorted({key[0] for key, result in results.items() if result not in ("", "PENDING", "EXPECTED", "SUCCESS", "NEUTRAL", "SKIPPED")})
    if failed:
        return "failed", failed
    tested = {result for key, result in results.items() if key[2:] == ("pull_request",)}
    if not tested & {"", "SUCCESS"}:
        return "none", []
    done = all(result in ("SUCCESS", "NEUTRAL", "SKIPPED") for result in results.values())
    return ("passed" if done and "SUCCESS" in tested else "running"), []


def open_pulls(repo, trunk):
    """(number, branch, commit) of the open pull requests from this repository. A fork's branch can have any name."""
    pulls = json.loads(gh("pr", "list", "--repo", repo, "--base", trunk, "--state", "open", "--limit", "200",
                          "--json", "number,headRefName,headRefOid,isCrossRepository"))
    return [(str(pull["number"]), pull["headRefName"], pull["headRefOid"]) for pull in pulls if not pull["isCrossRepository"]]


def pull_request(repo, trunk, prefix, commit):
    """Push the commit and return the number and branch of its pull request."""
    # One that this commit builds on is reused, so a repair joins it. A commit that
    # the crew has up for the owner to merge still waits for that, whoever runs this.
    number, branch = "", ""
    for pull, name, tip in open_pulls(repo, trunk):
        if not name.startswith("land/") and tip == commit:
            number, branch = pull, name
            break
        if not number and name.startswith(prefix) and has(commit, tip):
            number, branch = pull, name
    branch = branch or prefix + commit[:10]
    if subprocess.run(["git", "push", "--quiet", "origin", f"{commit}:refs/heads/{branch}"]).returncode:
        print(f"land: {branch} was not pushed, for the reason above")
        return "", ""
    if not number:
        title, *_ = git("log", "-1", "--format=%s", commit).decode(errors="replace").splitlines() or ["Land a commit"]
        commits = git("log", "--reverse", "--format=- %h %s", f"origin/{trunk}..{commit}").decode(errors="replace")
        number = gh("pr", "create", "--repo", repo, "--base", trunk, "--head", branch, "--title", title[:200],
                    "--body", f"Lands when its checks pass:\n\n{commits[:5000]}").strip().rpartition("/")[2]
    print(f"land: {commit[:10]} is in {repo}#{number}; waiting for its checks")
    return number, branch


def land(settings, asked):
    """Push HEAD to a branch, open or reuse its pull request, wait for the checks, then move the trunk to that same commit."""
    repo, trunk, role, commit = origin(), settings["trunk"], os.environ.get("QUARTET_ROLE", ""), commit_id("HEAD").decode()
    if not repo:
        raise CannotRun("origin is not on GitHub, so there is no pull request to land through. Use git push")
    if not commit:
        raise CannotRun("there is no commit to land")
    if not re.fullmatch("[a-z]*", role):
        raise CannotRun("QUARTET_ROLE is not the name of a crew role. When a person lands, it is not set")
    prefix = f"crew/{role}/" if role else "land/"

    def without_owner(branch):
        """Whether what is on this branch may land without the owner."""
        return branch.startswith("land/") or trunk_level(trunk) == 5 or documentation(trunk, commit)

    def moved():
        """0 when the trunk has the commit, 4 when it has others that the commit lacks, else nothing."""
        if git("fetch", "--quiet", "origin", f"+refs/heads/{trunk}:refs/remotes/origin/{trunk}", otherwise=False) is False:
            raise CannotRun(f"git fetch origin {trunk} failed. If the trunk is not on GitHub yet, push it once: git push origin {trunk}")
        if has(f"origin/{trunk}", commit):
            print(f"land: {trunk} has {commit[:10]}")
            return 0
        if not has(commit, f"origin/{trunk}"):
            try:  # what this command opened for this work would stay green, so somebody could still merge it
                for number, name, tip in open_pulls(repo, trunk) if without_owner(prefix) else ():
                    if re.fullmatch(prefix + "[0-9a-f]{10}", name) and has(commit, tip):
                        gh("pr", "close", number, "--repo", repo, "--delete-branch")
                        print(f"land: closed {repo}#{number}, because {trunk} has moved on")
            except CannotRun as error:
                print(f"land: a pull request with this version may still be open. Close it on GitHub ({error})")
            print(f"land: {trunk} has commits that yours lacks. Run git pull --rebase origin {trunk}, then land again.")
            return 4
        return None

    if (stop := moved()) is not None:
        return stop
    version = re.search(r"(\d+)\.(\d+)", gh("--version"))  # one that was built from source has none
    if version and (int(version[1]), int(version[2])) < (2, 40):
        raise CannotRun(f"landing needs gh 2.40 or newer, and this is {version[0]}. See https://github.com/cli/cli#installation")
    scan = Scan(settings)  # again in the pre-push hook, which a fresh clone does not have
    scan.push(["origin", "origin"], b"refs/heads/x %b refs/heads/x %b\n" % (commit.encode(), b"0" * len(commit)))
    if scan.findings:
        return scan.finish()

    number, branch = pull_request(repo, trunk, prefix, commit)
    if not number:
        return 1
    started = answered = time.monotonic()
    before, fault = "", None
    while time.monotonic() - started < asked.minutes * 60:
        time.sleep(asked.poll)
        try:
            state, failed = checks_of(repo, number, commit)
            answered, fault = time.monotonic(), None
        except CannotRun as error:  # a short outage passes, a missing permission does not
            fault = error
            if time.monotonic() - answered > asked.no_checks_after:
                break
            continue
        # Twice in a row: right after a push GitHub can still show what it knew before.
        settled, before = state == before, state
        if not settled or state == "running":
            continue
        if state == "none":
            if time.monotonic() - started > asked.no_checks_after:
                raise CannotRun(f"no check ran on {repo}#{number} as a pull request. Landing needs a GitHub workflow that runs on "
                                "pull requests; checks of pushes and of other services do not count")
            continue
        if state == "over":
            if (stop := moved()) is None:
                print(f"land: {repo}#{number} was closed without landing")
            return 1 if stop is None else stop
        if state == "failed":
            print(f"land: checks failed on {repo}#{number}: {', '.join(failed)}. Commit the repair on top and land again.")
            for run in json.loads(gh("run", "list", "--repo", repo, "--commit", commit, "--json", "databaseId,conclusion", otherwise="[]")):
                if run["conclusion"] == "failure":
                    log = gh("run", "view", str(run["databaseId"]), "--repo", repo, "--log-failed", otherwise="").splitlines()
                    print(*(line.split("\t")[-1][:240] for line in log[-60:]), sep="\n")
            return 1
        if not without_owner(branch):
            print(f"land: {repo}#{number} passed its checks and waits for the owner to merge it on GitHub.")
            return 3
        if (stop := moved()) is not None:
            return stop
        refused = ""
        try:
            gh("api", "--method", "PATCH", f"repos/{repo}/git/refs/heads/{trunk}", "-f", f"sha={commit}", "-F", "force=false")
        except CannotRun as error:
            refused = f" ({error})"
        if (stop := moved()) is None:
            raise CannotRun(f"GitHub did not move {trunk}, although the checks of {repo}#{number} passed{refused}. Its rules may ask for a review")
        if stop == 0:
            clean_up(repo, number, branch)
        return stop
    if fault:
        raise CannotRun(f"{fault}. {repo}#{number} stays open; when gh works, land again")
    print(f"land: {repo}#{number} is still waiting for its checks after {asked.minutes:g} minutes. Run this again to go on.")
    return 3


def documentation(trunk, commit):
    """Whether a commit changes only documentation: plain Markdown files, but none that steers agents, such as CLAUDE.md."""
    parts = git("diff", "--raw", "-z", "--no-renames", "--ignore-submodules=none", f"origin/{trunk}...{commit}").decode(errors="replace").split("\0")
    changes = list(zip(parts[::2], parts[1::2]))  # ":<mode before> <mode after> <ids> <letter>" and the path
    return bool(changes) and all(
        {*modes.lstrip(":").split()[:2]} <= {"100644", "000000"}  # 000000: there was, or is, no such file
        and re.fullmatch(r"README\.md|(?!.*/(?:CLAUDE|AGENTS|GEMINI|(?i:claude|agents|gemini)(?:\.\w+)?\.md$))docs(?:/[^./\n][^/\n]*)+\.md", name)
        for modes, name in changes)


def clean_up(repo, number, branch):
    """Delete the landed branch, once GitHub has seen that its pull request is merged: before that it would show as closed."""
    for _ in range(15):
        if json.loads(gh("pr", "view", number, "--repo", repo, "--json", "state", otherwise="{}")).get("state") == "MERGED":
            gh("api", "--method", "DELETE", f"repos/{repo}/git/refs/heads/{branch}", otherwise="")
            return
        time.sleep(2)


def trunk_level(trunk):
    """The level on the remote trunk, where a pull request cannot raise its own."""
    try:
        return tomllib.loads(git("show", f"origin/{trunk}:{CONFIG}", otherwise=b"").decode()).get("install", {}).get("level")
    except (ValueError, AttributeError):
        return None


def hook(name, *args):
    """Run the project's own hook of this name as Git would, then the gate. Git reads hooks from one folder only."""
    lines = sys.stdin.buffer.read() if name == "pre-push" else None
    folder = git_path("config", "--type=path", "--get", "shipyard.previousHooksPath", otherwise=b"")
    folder = folder or os.path.join(git_path("rev-parse", "--git-common-dir"), "hooks")
    own = os.path.join(folder, name)
    if os.path.isfile(own) and os.access(own, os.X_OK) and not os.path.samefile(folder, os.path.dirname(__file__)):
        # Through sh, because a hook without a #! line is a shell script, as it is for Git.
        code = subprocess.run(["/bin/sh", "-c", 'exec "$0" "$@"', own, *args], input=lines).returncode
        if code:
            return code if code > 0 else 1
    gate = {"pre-commit": ["commit"], "commit-msg": ["message", *args], "pre-push": ["push", *args]}.get(name)
    return run(gate, lines) if gate and lines != b"" else 0  # an empty list: this push sends nothing


def self_test():
    """Stage every rule's examples in a scratch repository and scan them like a commit."""
    for name in git("rev-parse", "--local-env-vars").decode().split():
        GIT_ENV.pop(name, None)
    scan, expected = Scan({"profile": "public", "allow": []}), set()
    with tempfile.TemporaryDirectory(prefix="shipyard-gates-") as folder, contextlib.chdir(folder):
        for rule, _, _, examples in RULES:
            for number, example in enumerate(examples.split("\n")):
                file = example if rule == "private-file" else f"{rule}-{number}.txt"
                Path(file).write_text(example)
                expected.add(f"LEAK [{rule}] {file}" if rule == "private-file" else f"LEAK [{rule}] {file}:1")
        git("init", "-q")
        git("add", "-f", ".")
        reader.cache_clear()
        scan.staged()
    missed = expected.difference(scan.findings)
    if missed or len(scan.findings) != len(expected):
        print(f"self-test: failed. {len(scan.findings)} findings for {len(expected)} examples. Missed: {', '.join(sorted(missed))}")
        return 1
    print(f"self-test: all {len(RULES)} rules find their examples")
    return 0


def run(argv, lines=None):
    if argv[:1] == ["hook"] and len(argv) > 1:
        return hook(*argv[1:])
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True, metavar="COMMAND")
    parsers = {name: commands.add_parser(name) for name in ("secrets", "commit", "message", "push", "ci", "land", "origin", "self-test")}
    parsers["message"].add_argument("file", type=os.path.abspath)
    parsers["push"].add_argument("target", nargs="*", metavar="REMOTE URL")
    parsers["ci"].add_argument("--base", default="")
    parsers["land"].add_argument("--minutes", type=float, default=45, help="how long to wait for the checks (45)")
    parsers["land"].add_argument("--poll", type=float, default=20, help="seconds between two looks (20)")
    parsers["land"].add_argument("--no-checks-after", type=float, default=300, help="seconds until no check, or no answer, is an error (300)")
    parsers["secrets"].add_argument("--profile", choices=("secrets", "public"))
    scope = parsers["secrets"].add_mutually_exclusive_group()
    for flag in ("--tree", "--staged"):
        scope.add_argument(flag, action="store_true")
    scope.add_argument("--push", dest="target", nargs="*", metavar=("REMOTE", "URL"))
    asked = parser.parse_args(argv)
    if asked.command == "self-test":
        return self_test()
    settings = open_project(getattr(asked, "profile", None), ask=asked.command in ("push", "land"))
    if asked.command == "message":
        return message(settings, asked.file)
    if asked.command == "ci":
        return ci(settings, asked.base)
    if asked.command == "land":
        return land(settings, asked)
    if asked.command == "origin":
        print(settings["trunk"], origin(), sep="\n")
        return 0
    scan = Scan(settings)
    if asked.command == "commit" or getattr(asked, "staged", False):
        scan.staged()
    elif asked.target is None:
        scan.tree()
    else:
        if lines is None:
            lines = b"" if sys.stdin.isatty() else sys.stdin.buffer.read()
        if asked.command == "push":
            return push(settings, asked.target, lines)
        scan.push(asked.target, lines)
    return scan.finish()


def main(argv):
    try:
        return run(argv)
    except (Exception, KeyboardInterrupt) as error:
        # The text of an unexpected error can hold file content, so name only its kind and place.
        place = traceback.extract_tb(error.__traceback__)[-1].name
        why = error if isinstance(error, CannotRun) else f"{type(error).__name__} in {place}"
        print(f"gates: could not run: {why}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.stdout.reconfigure(line_buffering=True)  # keep the order right between this and the commands it runs
    sys.exit(main(sys.argv[1:]))
