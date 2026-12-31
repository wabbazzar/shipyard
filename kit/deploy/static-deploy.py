#!/usr/bin/env python3
"""static-deploy.py: publish a static site, confirm that the live site serves it, or put the old one back.

The settings are the [deploy] tables in <project>/.agents/config.toml; docs/OPERATIONS.md,
"Deploys", lists them.

  static-deploy.py --project DIR   deploy the newest commit of the branch if it is not live
      --ref SHA     deploy this commit: an older one, or one from a rewritten history
      --retry       take the newest commit off hold and try it again
      --rollback    put the previous release back and hold the newest commit
      --dry-run     every step up to publishing; records nothing (alone or with --ref)
      --check       is the live site current? Changes nothing; made for [[medic.checks]]
      --status      what is live, on hold and kept
      --timer       for the installed timer: quiet when there is nothing to do
      --unit KIND   print the systemd service or timer, for install.sh

Exit: 0 done, or nothing to do. 1 not live; the reason is printed. 2 a bad call, or settings
or a record that cannot work. 3 no [deploy] table. 75 --check cannot tell.

Its record is in ~/.local/state/shipyard/deploy/<project>/. XDG_STATE_HOME is ignored on
purpose: the timer does not see it, and two folders would mean two locks.
"""
import argparse
import contextlib
import fcntl
import fnmatch
import functools
import hashlib
import html.parser
import http.client
import http.server
import importlib.util
import json
import os
import re
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from pathlib import Path
from types import SimpleNamespace
from urllib.parse import quote, unquote, urljoin, urlsplit

SHIPYARD = Path(__file__).resolve().parents[2]
SHELL, STAMP, HOLDING = "index.html", "version.json", ".shipyard-publish"
PACKED = ("gz", "br", "zst")

LINGER = 30  # seconds that helpers of the build may still run after it
LIVE_WINDOW, LIVE_PAUSE = 90, 2  # how long a new release may take to show: a server may have to reload its routes
LOOK_LIMIT = 60  # one look at all of its files
HTTP_LIMIT, INSTALL_LIMIT = 10, 600
FETCH_LIMIT, QUICK_FETCH = 300, 20  # a large push needs its time; --check has to answer soon
WORK_LIMIT = 900  # from checkout to smoke check
UNIT_LIMIT = 1800  # systemd's limit: a repair, a fetch, the work, a publish and a rollback, each with its check
ATTEMPTS = 2  # for each commit, because a test may fail by chance
GRACE = 1800  # how old a new commit may get before --check calls it late: enough for both attempts
KEEP_RELEASES, KEEP_ASSETS = 3, 14 * 86400
PATIENCE = 10  # runs in a row that could not start before the owner hears of it
NOT_STARTED = f"The last {PATIENCE} deploys of "
MESSAGE, TELL_LIMIT = 1900, 30  # characters, because some services refuse more than 2000; seconds to send them
NOTHING = {"id": "", "commit": "", "at": ""}  # the live release before the first deploy
STOP_SIGNALS = {signal.SIGINT, signal.SIGTERM, signal.SIGHUP}

# Every setting with its default; the default also gives the type. "" means "not set".
SETTINGS = {
    "deploy": {"webroot": "", "url": "", "cpu_affinity": ""},
    "deploy.build": {"test_cmd": "npm test", "out_dir": "build", "env_file": "", "env_allow": []},
    "deploy.verify": {"hashed_dir": "_app/immutable", "sw_files": [], "allow_missing": [], "smoke": True,
                      "smoke_cmd": "", "live_paths": ["/"], "live_404": []},
    "deploy.server": {"paths": [], "unit": ""},
}
KINDS = {str: "text in quotes", bool: "true or false", list: "a list of texts"}

# Files that a page or script asks for by name.
ASSET = r"[^\"'`\s()<>?#]+\.(?:m?js|css)(?![\w.-])"
IMPORTS = re.compile(rf"\b(?:from|import)\s*\(?\s*[\"'`]({ASSET})")
VITE_LISTS = re.compile(r"__vite__mapDeps=[^\[]*\[([^\]]*)\]")
CODE = (".js", ".mjs", ".css")
MAPS = tuple(f"{kind}.map" for kind in CODE)
PAGES = (".html", ".htm")
PRIVATE = re.compile(r"(^|/)(\.env(\.[^/]+)?|\.git/.+)$")  # never part of a site

SMOKE = r"""
const path = require("path"), { createRequire } = require("module");
const [base, picture, pages, ...places] = process.argv.slice(1);
(async () => {
  let browser, reason = "Playwright was not found";
  for (const place of places) for (const name of ["playwright", "@playwright/test", "playwright-core"]) {
    if (browser) break;
    let found;
    try { found = createRequire(path.join(place, "noop.js"))(name).chromium; } catch { continue; }
    try { browser = await found.launch(); } catch (error) { reason = String(error.message).split("\n")[0]; }
  }
  if (!browser) { console.log("no browser: " + reason); process.exit(3); }
  const context = await browser.newContext();
  const problems = [];
  for (const address of JSON.parse(pages)) {
    const page = await context.newPage();
    const note = (text) => problems.push(`${address}: ${text}`);
    page.on("pageerror", (error) => note(error.message));
    try {
      // Not "load": that also waits for scripts of other sites.
      const answer = await page.goto(base + address, { waitUntil: "domcontentloaded", timeout: 30000 });
      if (!answer.ok()) note(`answers ${answer.status()}`);
      await page.waitForTimeout(1000);
    } catch (error) { note(String(error.message).split("\n")[0]); }
    if (problems.length) { await page.screenshot({ path: picture }).catch(() => {}); break; }
    await page.close();
  }
  await browser.close();
  console.log(problems.join("\n"));
  process.exit(problems.length ? 1 : 0);
})();
"""


class ConfigError(Exception):
    """The settings cannot work: exit 2, and no attempt is counted."""


class Failed(Exception):
    """The commit is not live. The site still has, or has again, the release before it."""

    def __init__(self, reason, tail="", status="failed"):
        super().__init__(reason)
        self.tail, self.status = tail, status


class Broken(Exception):
    """The previous release could not be confirmed either. The journal stays, so the next run tries again."""


class Stop(Exception):
    """The run ends here, with this exit code and these words."""

    def __init__(self, code, words=""):
        super().__init__(words)
        self.code = code


# --- small tools -----------------------------------------------------------


def level_rules():
    spec = importlib.util.spec_from_file_location("shipyard_level", SHIPYARD / "agents/lib/level.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def records():
    return Path.home().resolve() / ".local/state/shipyard/deploy"


def short(commit):
    return commit[:10] if commit else "an unknown commit"


def some(names):
    return ", ".join(names[:5]) + (f" and {len(names) - 5} more" if len(names) > 5 else "")


def say(words):
    try:
        print(words, flush=True)
    except OSError:  # nobody reads it any more, as with `| head`. That is no reason to stop a deploy
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())


def run(argv, *, limit, env, cwd=None, out=subprocess.DEVNULL, err=subprocess.STDOUT, linger=0):
    """The exit code, or None at the time limit. Nothing that the command started outlives it. With linger, what it
    left running has that many seconds to end by itself: it may still be writing."""
    process = subprocess.Popen(argv, env=env, cwd=cwd, stdin=subprocess.DEVNULL, stdout=out, stderr=err,
                               start_new_session=True)
    try:
        code, end = process.wait(timeout=limit), time.monotonic() + linger
        with contextlib.suppress(ProcessLookupError):
            while linger and code == 0:
                os.killpg(process.pid, 0)
                if time.monotonic() > end:
                    raise Failed(f"programs that it had started were still running {linger} seconds after it ended")
                time.sleep(0.05)
        return code
    except subprocess.TimeoutExpired:
        return None
    finally:
        with contextlib.suppress(OSError):
            os.killpg(process.pid, signal.SIGKILL)
        process.wait()


def write_atomic(path, text):
    scratch = path.with_name(path.name + ".new")
    with open(scratch, "w") as file:
        file.write(text)
        file.flush()
        os.fsync(file.fileno())
    os.replace(scratch, path)


def remove(path):
    """Delete a file, link or folder. Nothing there is fine."""
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path)
    else:
        path.unlink(missing_ok=True)


def clear(folder):
    """Delete a folder as far as possible, also one in which a test has left folders that nobody may write."""
    shutil.rmtree(folder, ignore_errors=True)
    if folder.exists():
        subprocess.run(["chmod", "-R", "u+rwX", str(folder)], stderr=subprocess.DEVNULL)
        shutil.rmtree(folder, ignore_errors=True)


def listing(root, strict=True):
    """{relative name: is it a plain file} for everything under root. With strict, a folder that cannot be read is an
    error."""
    def stop(error):
        if strict:
            raise error

    found = {}
    for folder, folders, files in os.walk(root, onerror=stop):
        for name in files + [name for name in folders if os.path.islink(os.path.join(folder, name))]:
            path = os.path.join(folder, name)
            found[os.path.relpath(path, root)] = os.path.isfile(path) and not os.path.islink(path)
    return found


def same_file(one, other):
    with contextlib.suppress(OSError):
        return os.path.samefile(one, other)
    return False


def in_the_way(names, files):
    """Those names that are a file where these files need a folder, or lie in a folder where they need a file."""
    folders = {str(folder) for name in files for folder in Path(name).parents}
    return {name for name in names if name in folders or any(str(folder) in files for folder in Path(name).parents)}


def copy_file(source, target, mode=0):
    """Copy a file with its mode and group, or with this mode. Returns the sha256 of what was copied."""
    digest = hashlib.sha256()
    with open(source, "rb") as reader, open(target, "wb") as writer:
        info = os.fstat(reader.fileno())
        while block := reader.read(1 << 20):
            digest.update(block)
            writer.write(block)
    if not mode:
        with contextlib.suppress(OSError):  # it may be the group through which a web server reads the file
            os.chown(target, -1, info.st_gid)
    os.chmod(target, mode or info.st_mode & 0o777)
    return digest.hexdigest()


def checksum(path):
    with open(path, "rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def address_of(name):
    return quote("/" + name, errors="surrogateescape")


def squeezed(name):
    """The file that this one is a compressed copy of, or "". A web server may send such a copy instead of the file."""
    stem, _, kind = name.rpartition(".")
    return stem if kind in PACKED else ""


def shown(files):
    """Those files of a release that a visitor can tell from others: not the stamp, and not the source maps, which name
    the folder of the build."""
    return {name: digest for name, digest in files.items() if name != STAMP and not name.endswith(MAPS)}


def meant(address, there):
    """The file that an address in live_paths means: the one of that name, with .html, or the first page of that folder,
    whichever is `there`. Else the first page of the site, or "" when a dot in the last part promises a file."""
    plain = address.strip("/")
    for name in (plain, plain + ".html", os.path.join(plain, SHELL)):
        if there(name):
            return name
    return "" if "." in os.path.basename(plain) else SHELL


class Preview(http.server.SimpleHTTPRequestHandler):
    """Serves a staged release the way single-page apps are served: its files, and the shell for page addresses."""

    def do_GET(self):
        """A player asks for a part of a recording to jump within it, and hangs up when it has enough."""
        path, part = self.translate_path(self.path), re.fullmatch(r"bytes=(\d*)-(\d*)", self.headers.get("Range", ""))
        first, last = part.groups() if part and os.path.isfile(path) else ("", "")
        with contextlib.suppress(ConnectionError):
            if not first and not last or first and last and int(first) > int(last):
                return super().do_GET()
            with open(path, "rb") as file:
                size = os.fstat(file.fileno()).st_size
                start = int(first) if first else max(0, size - int(last))
                end = min(int(last), size - 1) if first and last else size - 1
                there = start <= end
                self.send_response(206 if there else 416)
                self.send_header("Content-Type", self.guess_type(path))
                self.send_header("Content-Range", f"bytes {f'{start}-{end}' if there else '*'}/{size}")
                self.send_header("Content-Length", str(end - start + 1 if there else 0))
                self.end_headers()
                file.seek(min(start, size))
                while start <= end and (block := file.read(min(1 << 16, end - start + 1))):
                    self.wfile.write(block)
                    start += len(block)

    def translate_path(self, path):
        plain = super().translate_path(path).rstrip("/")
        for name in (plain, plain + ".html", os.path.join(plain, SHELL)):
            if os.path.isfile(name):
                return name
        # A script that asks for data must not get a page.
        visit = self.headers.get("Sec-Fetch-Mode", "navigate") == "navigate" and "." not in os.path.basename(plain)
        return os.path.join(self.directory, SHELL) if visit else plain + ".missing"

    def log_message(self, *args):
        pass


@contextlib.contextmanager
def preview(folder):
    """Serve a folder on a free port of this machine."""
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Preview, directory=str(folder)))
    threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True).start()
    try:
        yield str(server.server_port)
    finally:
        server.shutdown()
        server.server_close()


class Tags(html.parser.HTMLParser):
    """What a page loads. To a parser, a comment or a code sample is not a tag."""

    def __init__(self, page):
        super().__init__()
        self.files, self.code, self.script, self.base = set(), "", False, ""
        with contextlib.suppress(AssertionError):  # its way to say that a page is too broken to go on with
            self.feed(page)

    def handle_starttag(self, tag, attributes):
        value = dict(attributes).get
        self.script = tag == "script"
        if tag == "base":
            self.base = self.base or value("href") or ""
        loads = tag == "link" and re.search(r"stylesheet|preload", value("rel") or "")
        address = re.match(ASSET, (value("src") if self.script else value("href") if loads else "") or "")
        if address and ":" not in address[0]:
            self.files.add(address[0] if address[0].startswith(("/", ".")) else "./" + address[0])

    def handle_data(self, text):
        self.code += text if self.script else ""

    def handle_endtag(self, tag):
        self.script = False


# --- settings --------------------------------------------------------------


def read_settings(toml):
    """The [deploy] tables as one flat namespace, or ConfigError. Keys of [deploy.server] get the prefix server_."""
    found = {}
    for table, defaults in SETTINGS.items():
        part = table.partition(".")[2]
        values = toml["deploy"].get(part, {}) if part else toml["deploy"]
        if not isinstance(values, dict):
            raise ConfigError(f"[{table}] must be a table")
        known = [*defaults, *(() if part else (name.partition(".")[2] for name in SETTINGS if "." in name))]
        for key in values:
            if key not in known:
                raise ConfigError(f"[{table}] {key} is not a setting. Known here: {', '.join(known)}")
        for key, default in defaults.items():
            value, where = values.get(key, default), f"[{table}] {key}"
            items = value if type(value) is list else [value]
            if type(value) is not type(default) or (items is value and any(type(item) is not str for item in items)):
                raise ConfigError(f"{where} must be {KINDS[type(default)]}")
            if key in ("webroot", "url", "test_cmd", "out_dir") and not value.strip():
                raise ConfigError(f"{where} must be set")
            if key in ("out_dir", "hashed_dir", "sw_files", "allow_missing") and value:
                clean = [os.path.normpath(item.strip("/")) for item in items]
                if any(item.split("/")[0] in (".", "..") for item in clean):
                    raise ConfigError(f"{where} must name something inside the build, not {value!r}")
                value = clean if items is value else clean[0]
            # Files at the live_404 addresses are deleted, so an odd one could reach outside the web root.
            if key in ("live_paths", "live_404") and any(
                    not item.startswith("/") or (key == "live_404" and (item == "/" or os.path.normpath(item) != item))
                    for item in value):
                raise ConfigError(f"{where} must list plain addresses like /about, not {value!r}")
            found[f"server_{key}" if part == "server" else key] = value
    conf = SimpleNamespace(**found)
    try:
        url = urlsplit(conf.url.rstrip("/"))
        whole = url.scheme in ("http", "https") and url.hostname and not (url.path or url.query or "@" in url.netloc)
        conf.port = url.port or (443 if url.scheme == "https" else 80)
    except ValueError:  # a port that is no number, for one
        whole = False
    if not whole or not conf.url.isascii():
        shown = re.sub(r".*@", "...@", conf.url)
        raise ConfigError("[deploy] url must be the address of a whole site, like https://example.com, without a login "
                          f"and with a name like xn--mller-kva.example for special letters, not {shown!r}")
    conf.url = url
    if conf.cpu_affinity and not re.fullmatch(r"\d[\d ,-]*", conf.cpu_affinity):
        raise ConfigError(f'[deploy] cpu_affinity must look like "0-3 8", not {conf.cpu_affinity!r}')
    if conf.env_allow and not conf.env_file:
        raise ConfigError("[deploy.build] env_allow needs env_file, the file that holds these names")
    conf.branch = toml.get("branch") or "main"
    return conf


class Site:
    """One project's site: its settings, its record on disk, and everything done to it."""

    def __init__(self, args):
        self.args = args
        self.project = Path(args.project).resolve()
        self.name, self.toml = self.project.name, {}  # until the settings are read
        self.told = records() / f"{hashlib.sha256(os.fsencode(self.project)).hexdigest()[:16]}.told"
        self.commit = ""  # what this run is trying to publish
        self.secrets = {}  # name: value that must not reach a message
        # Nobody is there to answer git or ssh, and on a desktop they would open a window every minute.
        self.env = dict(os.environ, GIT_TERMINAL_PROMPT="0", GIT_ASKPASS="", SSH_ASKPASS="",
                        SSH_ASKPASS_REQUIRE="never")
        self.tells = bool(self.env.get("QUARTET_NOTIFY_CMD"))  # else what waits to be sent waits on

    def identify(self):
        """Read the settings as far as they say whose site this is and whether it is to be deployed."""
        if not self.project.is_dir():
            raise ConfigError(f"there is no project folder {self.project}. Was it moved or deleted? Then switch the "
                              "old timer off: systemctl --user disable --now <project_name>-deploy.timer")
        path = self.project / ".agents/config.toml"
        rules = level_rules()
        try:
            self.toml = rules.load(str(path)) if path.exists() else {}
            self.policy = rules.policy(self.toml)
        except (OSError, ValueError) as error:
            raise ConfigError(f"{path}: {error}") from None
        if "deploy" not in self.toml:
            raise Stop(3, f"There is no [deploy] table in {path}, so there is nothing to deploy. Is an older branch "
                          "checked out?")
        name = self.toml.get("project_name")
        if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9][\w.-]*", name):
            raise ConfigError(f"project_name in {path} must be letters, digits, dots, dashes and underscores")
        self.name, self.dir = name, records() / name
        self.releases, self.past, self.work = self.dir / "releases", self.dir / "past", self.dir / "work"
        self.log = self.dir / "deploy.log"
        # A git hook or alias that calls this script points these at its own repository.
        for name in self.output("git", "rev-parse", "--local-env-vars")[1].split():
            self.env.pop(name, None)

    def configure(self):
        """Read the settings and check everything that can be checked before any work."""
        self.load()
        self.conf = read_settings(self.toml)
        self.address = self.conf.url.geturl()
        code, folder, error = self.git("rev-parse", "--path-format=absolute", "--git-common-dir")
        if code != 0:
            raise ConfigError(f"{self.project} is not a git checkout: {error}")
        self.git_dir = Path(folder)
        self.marker = self.git_dir / (re.sub(r"\W", "_", self.name).upper() + "_FRONTEND_DEPLOYED_SHA")
        self.check_webroot()
        # Going back to an older release and asking questions need no build, so an env file must not stop them.
        self.secrets = {} if self.args.rollback or self.args.check or self.args.status else self.read_env()

    def hide(self, text):
        """What a program printed, without the values from the env file and without logins: it goes to the owner."""
        # The longest first: a shorter one may be a part of it, and would leave the rest to be read.
        for name, value in sorted(self.secrets.items(), key=lambda item: -len(item[1])):
            if len(value) > 5:  # not every 1 in the text, because PUBLIC_STAGE=1
                text = text.replace(value, f"<{name}>")
        text = re.sub(r"(Userinfo=&\{).*?( (?:true|false)\})", r"\1...\2", text)  # as git-lfs prints a login
        return re.sub(r"//[^/\s]+@", "//", text)

    def check_webroot(self):
        given = Path(os.path.expanduser(self.conf.webroot))
        if not given.is_absolute():
            raise ConfigError(f"[deploy] webroot must be a full path, not {given}")
        if given.is_symlink():
            raise ConfigError(f"the web root {given} is a link. Name the real folder: files are replaced one by one")
        if not given.is_dir():
            raise ConfigError(f"the web root {given} does not exist. Create it, owned by the user who deploys")
        self.webroot = root = given.resolve()
        self.holding = root / HOLDING
        for own in (self.project, self.dir, SHIPYARD, Path.home().resolve()):
            if root == own or root in own.parents:
                raise ConfigError(f"the web root {root} contains {own}. A site needs a folder of its own")
        if not os.access(root, os.W_OK | os.X_OK):
            raise ConfigError(f"the web root {root} is not writable. Give the folder to the user who deploys")
        if self.state["webroot"] != str(root):
            if self.state["releases"] or self.state["pending"]:
                raise ConfigError(f"the web root was {self.state['webroot']} and is now {root}. The releases kept in "
                                  f"{self.dir} belong to the old one: move that folder away, then deploy again")
            # A new one may have a .well-known, a .htaccess or the lost+found of its disk.
            there = {name for name in os.listdir(root) if name == ".git" or name[0] != "." and name != "lost+found"}
            if there and (SHELL not in there or ".git" in there):
                raise ConfigError(f"the web root {root} is not empty and does not look like a published site (no "
                                  f"{SHELL}, or a git checkout). Name another folder, or empty this one")

    def read_env(self):
        """The names in env_allow with their values. Nothing else leaves the env file."""
        if not self.conf.env_allow:
            return {}
        path = self.project / os.path.expanduser(self.conf.env_file)
        try:
            lines = path.read_text(errors="replace").splitlines()
        except OSError as error:
            raise ConfigError(f"[deploy.build] env_file cannot be read: {error}") from None
        found = {}
        for line in lines:
            if match := re.match(r"\s*(?:export\s+)?(\w+)\s*=\s*(.*)", line):
                quoted = re.fullmatch(r"(['\"])(.*?)\1\s*(#.*)?", match[2])
                if not quoted and match[2][:1] in ("'", '"') and match[1] in self.conf.env_allow:
                    raise ConfigError(f"the value of {match[1]} in {path} does not end on its line, and only values "
                                      "of one line can be read")
                found[match[1]] = quoted[2] if quoted else match[2].partition(" #")[0].strip()
        missing = [name for name in self.conf.env_allow if not found.get(name)]
        if missing:
            raise ConfigError(f"{path} has no value for {', '.join(missing)}, listed in [deploy.build] env_allow")
        return {name: found[name] for name in self.conf.env_allow}

    # --- record, words and events ------------------------------------------

    def load(self):
        self.state = {"webroot": "", "releases": [], "pending": None, "running": None, "tries": {},
                      "waiting": {"count": 0, "reason": ""}, "told": {}, "unsent": [], **self.recorded()}

    def recorded(self):
        path = self.dir / "state.json"
        try:
            return dict(json.loads(path.read_text()))
        except FileNotFoundError:
            return {}
        except (OSError, TypeError, ValueError) as error:
            raise Stop(2, f"The record of earlier deploys cannot be read: {path}: {error}.\n"
                          f"{self.start_again()}") from None

    def start_again(self):
        return f"To start again from what is in the web root now, move the folder {self.dir} away."

    def save(self):
        if not self.args.dry_run:
            write_atomic(self.dir / "state.json", json.dumps(self.state, indent=1) + "\n")

    def helper(self, script, *words):
        """Shipyard's own event log and notifications. They must never stop a deploy. Returns whether it worked."""
        env = dict(self.env, QUARTET_DIR=str(SHIPYARD), PROJECT_NAME=self.name, SVC=f"{self.name}-deploy",
                   CFG_JSON=json.dumps({"notify": self.toml.get("notify", {})}, default=str))
        script = f'source "$QUARTET_DIR/agents/lib/load-config.sh"; {script}'
        words = [word.replace("\0", " ") for word in words]  # which no command line can carry
        with contextlib.suppress(OSError):
            # At the time limit the message may have got out, and one too few is better than one every minute.
            return run(["bash", "-c", script, "deploy", *words], limit=TELL_LIMIT, env=env) in (0, None)
        return False

    def event(self, status, **fields):
        fields = {"status": status, "sha": self.commit, **fields}
        if not self.args.dry_run:
            self.helper('"$QUARTET_DIR/agents/lib/log_event.sh" "$@"', f"{self.name}-deploy", "deploy.end",
                        *(f"{key}={value}" for key, value in fields.items()))

    def send(self, level, words):
        """One message to the owner. Returns whether it got out, or whether nobody wants any."""
        sent = 'quartet_notify --class "$@" && [ "$QUARTET_NOTIFY_RESULT" != "suppressed transport_failed" ]'
        words = words if len(words) <= MESSAGE else words[:MESSAGE - 2] + " …"
        return self.helper(sent, level, f"{self.name} deploy", words) or not self.env.get("QUARTET_NOTIFY_CMD")

    def send_all(self):
        """One try for each message that waits, the oldest first. A service may refuse only one of them."""
        for message in list(self.state["unsent"]) if self.tells else ():
            self.save()  # before it goes out: on a full disk it would go out again at every run
            if self.send(*message):
                self.state["unsent"].remove(message)
                self.save()

    def queue(self, level, words):
        """Note this for the owner. It goes out after the next write of the record."""
        say(words)
        if self.tells and not self.args.dry_run:
            self.state["unsent"] = [*self.state["unsent"], [level, words]][-20:]

    def notify(self, level, words):
        self.queue(level, words)
        if not self.args.dry_run:
            self.save()
            self.send_all()

    def complain(self, words):
        """The timer cannot work, perhaps because of the settings, the record or a full disk. So what the owner was
        told is remembered in a file that depends on neither. An empty one, which fits on any disk, says that
        something was told."""
        with contextlib.suppress(OSError):
            if self.told.exists() and self.told.read_text(errors="replace") in ("", words):
                return
            self.told.parent.mkdir(parents=True, exist_ok=True)
            self.told.write_text("")
            if self.send("actionable", f"The deploy timer cannot work: {words}"):
                self.told.write_text(words, errors="replace")
            else:
                self.told.unlink()

    def tell_once(self, about, level, words, facts=""):
        """Notify, unless the owner has heard about this. Returns whether this was the first time."""
        if about in self.state["told"]:
            say(words)
            return False
        if self.tells or self.args.timer:  # else only a person at a terminal has read it
            self.state["told"] = dict([*self.state["told"].items(), (about, facts or words)][-50:])
        self.notify(level, words)
        return True

    def remind(self, about, words, facts=""):
        """The site is live, but something is left to do by hand. Told again only when the facts change, or without
        any the words. No words: it is settled."""
        facts = (facts or words) if words else ""
        if self.state["told"].get(about, "") != facts:
            self.state["told"].pop(about, None)
            if words:
                self.tell_once(about, "actionable", words, facts)
            else:
                self.save()

    def step(self, name):
        say(f"[{name}]")
        self.state["tries"][self.commit]["step"] = name
        self.save()

    # --- git ---------------------------------------------------------------

    def output(self, *argv, limit=60):
        """(exit code, standard output, standard error). Files, not pipes: a pipe that a stray child holds open
        would block this script after the time limit."""
        with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
            code = run(argv, limit=limit, env=self.env, out=out, err=err)
            texts = []
            for file in (out, err):
                file.seek(0)
                texts.append(file.read().decode(errors="replace").strip())
        return code, *texts

    def git(self, *args, limit=60):
        # Settings of the owner's that suit a person: hooks, a stash of unfinished work, signatures in every log.
        ours = ("core.hooksPath=/dev/null", "merge.autoStash=false", "log.showSignature=false")
        code, out, error = self.output("git", "-C", str(self.project), *(word for one in ours for word in ("-c", one)),
                                       *args, limit=limit)
        return code, out, self.hide(error)

    def commit_of(self, name):
        code, commit, _ = self.git("rev-parse", "--verify", "--quiet", f"{name}^{{commit}}")
        return commit if code == 0 else ""

    def contains(self, commit, older):
        return self.git("merge-base", "--is-ancestor", older, commit)[0] == 0

    def fetch(self, limit=0):
        """Bring the branch up to date. Returns the problem, or ""."""
        branch, limit = self.conf.branch, limit or FETCH_LIMIT
        code, _, error = self.git("fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules",
                                  "origin", f"+refs/heads/{branch}:refs/remotes/origin/{branch}", limit=limit)
        if code == 0:
            return ""
        if code is None:
            return f"git fetch of {branch} was not done after {limit} seconds"
        return f"git fetch of {branch} did not work: {' '.join(error.split())[:400] or 'no reason given'}"

    def head(self):
        """The commit that should be live."""
        return self.commit_of(f"refs/remotes/origin/{self.conf.branch}")

    # --- which commit ------------------------------------------------------

    def live(self):
        return self.state["releases"][-1] if self.state["releases"] else NOTHING

    def serving(self):
        return short(self.live()["commit"]) if self.live()["id"] else "what was there before the first deploy"

    def marked(self):
        try:
            return self.marker.read_text().strip()
        except OSError:
            return ""

    def baseline(self):
        """The commit that is live. Before the first deploy by this script: what an older deployer recorded."""
        return self.live()["commit"] or self.marked()

    def wait(self, reason):
        """This run cannot start, and the commit is not to blame."""
        waiting = self.state["waiting"]
        waiting.update(count=waiting["count"] + 1, reason=reason)
        self.save()
        if waiting["count"] == PATIENCE:
            self.notify("actionable", f"{NOT_STARTED}{self.name} could not start. {reason}")
        raise Stop(0 if self.args.timer else 1, f"Waiting: {reason}")

    def choose(self):
        """The commit to deploy. Raises Stop when there is nothing to do, and Failed when only a person can decide."""
        problem = self.fetch()
        tries = self.state["tries"]
        if self.args.ref is not None:
            commit = self.commit_of(self.args.ref)
            if not commit:
                raise Stop(2, f"{self.args.ref!r} is not a commit in {self.project}. {problem}")
            tries.pop(commit, None)
        else:
            if problem:
                self.wait(problem)
            commit, base = self.head(), self.baseline()
            if self.live()["commit"] == commit:
                self.waited()
                raise Stop(0, "" if self.args.timer else f"Nothing to do: {short(commit)}, the newest commit, is live.")
            failure = tries.get(commit, {})
            if self.args.retry:
                tries.pop(commit, None)
            elif failure.get("count", 0) >= ATTEMPTS:
                self.waited()
                if self.args.timer:
                    raise Stop(0)
                raise Stop(1, f"{short(commit)} is on hold. {failure['step']}: {failure['reason']}\n"
                              "Push a fix, or run again with --retry.")
            if base and not self.contains(commit, base):
                self.commit = commit
                raise Failed(f"the live commit {short(base)} is not on {self.conf.branch} at origin. If it was never "
                             "pushed, push it. If the history was rewritten on purpose, deploy the newest commit by "
                             f"name: --ref {commit}")
        problem = self.server_problem()
        if problem:
            self.wait(problem)
        self.waited()
        return commit

    def waited(self):
        if self.state["waiting"]["count"]:
            self.state["waiting"] = {"count": 0, "reason": ""}
            self.state["unsent"] = [one for one in self.state["unsent"] if not one[1].startswith(NOT_STARTED)]
            self.save()

    # --- building ----------------------------------------------------------

    def command(self, text, *argv, limit=WORK_LIMIT, linger=0):
        """Run a shell command, or argv, in the build folder. Returns (exit code, last lines). The log has it all."""
        limit = max(1, min(limit, self.deadline - time.monotonic()))
        with open(self.log, "ab") as log:
            log.write(f"\n$ {text}\n".encode())
            log.flush()
            start = log.tell()
            code = run(argv or ["bash", "-eo", "pipefail", "-c", text],
                       limit=limit, env=self.build_env, cwd=self.tree, out=log, linger=linger)
        with open(self.log, "rb") as log:
            log.seek(max(start, log.seek(0, os.SEEK_END) - 65536))
            tail = self.hide(re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", log.read().decode(errors="replace")))
        lines = [re.sub(r"[\x00-\x1f\x7f]", " ", line)[:300] for line in tail.strip().splitlines()]
        tail = "\n".join(lines[-20:])[-1200:]  # the rest of a message needs room too
        if code is None:
            raise Failed(f"`{text}` was stopped after {int(limit)} seconds", tail)
        return code, tail

    def must(self, text, *argv, **options):
        code, tail = self.command(text, *argv, **options)
        if code != 0:
            lost = f". A program was not found. PATH={self.env.get('PATH')}" if code == 127 else ""
            raise Failed(f"`{text}` ended with exit code {code}{lost}", tail)
        return tail

    def build(self):
        """Check out, install, test, build, check, stage and smoke test the commit. Returns the staged release."""
        self.tree = self.work / f"deploy-{os.urandom(6).hex()}"
        out = self.tree / self.conf.out_dir
        self.build_env = {**self.env, "CI": "true", **self.secrets, "DEPLOY_SHA": self.commit,
                          "DEPLOY_PREV_SHA": self.baseline(), "DEPLOY_OUT_DIR": str(out)}
        self.step("checkout")
        # Somebody who has only a part of the files in the checkout still wants all of them on the site.
        code, _, error = self.git("-c", "core.sparseCheckout=false", "worktree", "add", "--quiet", "--detach",
                                  str(self.tree), self.commit, limit=300)
        if code != 0:
            raise Failed(f"git could not check the commit out: {error or 'it took too long'}")
        if (self.tree / ".gitmodules").is_file():
            # Not with --init, which would note today's addresses in the project's own settings for ever.
            self.must("git -c submodule.active=. submodule --quiet update --recursive")
        self.step("install")
        if not (self.tree / "package-lock.json").is_file():
            raise Failed("the commit has no package-lock.json, and npm ci needs one")
        self.must("npm ci --include=dev --no-audit --no-fund", limit=INSTALL_LIMIT)
        self.step("test")
        self.must(self.conf.test_cmd)
        self.step("build")
        remove(out)
        self.must("npm run build", linger=LINGER)
        self.step("completeness")
        self.check_build(out)
        self.step("stage")
        release = self.stage(out)
        if self.conf.smoke or self.conf.smoke_cmd:
            self.step("smoke")
            self.smoke(self.releases / release["id"] / "files")
        return release

    def check_build(self, out):
        """Refuse a build that is not whole, before anything is published."""
        if not (out / SHELL).is_file():
            raise Failed(f"npm run build made no {self.conf.out_dir}/{SHELL}. Is [deploy.build] out_dir right?")
        files = listing(out)
        odd = sorted(name for name, plain in files.items() if not plain)
        if odd:
            raise Failed(f"the build has a link or special file, which could publish something outside it: {odd[0]}")
        secret = sorted(name for name in files if PRIVATE.search(name) or self.forbidden(name))
        if secret:
            raise Failed(f"the build has /{secret[0]}, which must never be served")
        if self.conf.hashed_dir and not any(self.hashed(name) and name.endswith(CODE) for name in files):
            raise Failed(f"the build has no script or style in {self.conf.hashed_dir}. Is [deploy.verify] hashed_dir "
                         "the folder with the hashed files?")
        for address in self.conf.live_paths:
            if not meant(address, {*files, STAMP}.__contains__):
                raise Failed(f"the build has no {address}, which [deploy.verify] live_paths names. With a dot in its "
                             "last part it must be a file or a page of the build")
        allowed = self.conf.allow_missing
        missing = [f"/{name}" for name in self.missing_files(out, files)
                   if not any(fnmatch.fnmatchcase(name, pattern.replace("[", "[[]")) for pattern in allowed)]
        if missing:
            raise Failed(f"the build asks for files that it does not have: {', '.join(missing[:10])}. If that is "
                         "right, list them in [deploy.verify] allow_missing")

    def forbidden(self, name):
        """Is this one of the live_404 addresses or below one, or a compressed copy of such a file?"""
        return any(f"/{one}/".startswith(address + "/") for address in self.conf.live_404
                   for one in (name, squeezed(name)))

    def hashed(self, name):
        return bool(self.conf.hashed_dir) and name.startswith(self.conf.hashed_dir + "/")

    def missing_files(self, out, files):
        """Scripts and styles that a page or another script names but the build lacks."""
        missing, ours = set(), re.compile(rf"[\"'`](/{re.escape(self.conf.hashed_dir or 'none')}/{ASSET})")
        for name in files:
            if not name.endswith((".html", ".js", ".mjs")):
                continue
            text, loaded, here = (out / name).read_text(errors="replace"), set(), address_of(name)
            if name.endswith(".html"):
                page = Tags(text)
                text, loaded, here = page.code, page.files, urljoin(here, page.base)
            wanted = {*IMPORTS.findall(text), *ours.findall(text), *loaded}
            for names in VITE_LISTS.findall(text):
                wanted |= {item if item.startswith(("/", ".")) else "/" + item
                           for item in re.findall(r"[\"'`]([^\"'`]+)[\"'`]", names)}
            for item in wanted:
                # Anything else is a bare name in some text, or on another site.
                item = urljoin(here, item) if item.startswith(("/", ".")) else ""
                if item.startswith("/") and not item.startswith("//"):
                    missing.add(unquote(item[1:], errors="surrogateescape"))
        return sorted(missing - files.keys())

    def stage(self, source):
        """Copy the build to a release folder of its own. It gets `files` with a checksum for each in manifest.json,
        and `before` for what the release takes the place of (set_aside)."""
        moment = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        prefix = f"{moment[:19].replace(':', '')}-{self.commit[:10]}-"
        folder = Path(tempfile.mkdtemp(prefix=prefix, dir=self.releases))
        files = {}
        for name in listing(source):
            target = folder / "files" / name
            target.parent.mkdir(parents=True, exist_ok=True)
            files[name] = copy_file(source / name, target, 0o644)
        stamp, content = folder / "files" / STAMP, {}
        with contextlib.suppress(OSError, ValueError, TypeError):
            content = dict(json.loads(stamp.read_text()))  # an app may put facts of its own there
        stamp.write_text(json.dumps({**content, "commit": self.commit, "deployed_at": moment}) + "\n")
        stamp.chmod(0o644)
        files[STAMP] = checksum(stamp)
        (folder / "manifest.json").write_text(json.dumps(files))
        release = {"id": folder.name, "commit": self.commit, "at": moment}
        self.set_aside(release["id"])  # here too, so that a dry run finds what is in the way
        return release

    def set_aside(self, release):
        """Copy what this release will take the place of and no release has brought. Nobody else has a copy, and
        taking the release back must put it back."""
        before = self.releases / release / "before"
        remove(before)
        before.mkdir()
        new, earlier = self.manifest(release), self.manifest(self.live()["id"])
        others = {name: plain for name, plain in listing(self.webroot, strict=False).items()
                  if name not in earlier and not name.startswith(HOLDING)}
        replaced = {name for name in others if name in new or squeezed(name) in new}
        blocked = in_the_way({name for name in others if squeezed(name) not in earlier}, new)
        blocked |= {name for name in replaced if not others[name]}
        if blocked:
            raise Failed(f"{self.webroot / min(blocked)} is in the way of this release, and nothing could put it back "
                         "after a rollback. Move it away first")
        for name in self.theirs({name: True for name in replaced if squeezed(name) not in earlier}):
            (before / name).parent.mkdir(parents=True, exist_ok=True)
            copy_file(self.webroot / name, before / name)

    def theirs(self, names):
        """Which of these {name in the web root: is it a plain file} are not from an earlier release?"""
        gone = {file for names in self.gone().values() for file in names.items()}
        return [name for name, plain in names.items() if not plain or (name, checksum(self.webroot / name)) not in gone]

    def aside(self, release, back_to=""):
        """The folder with what this release has taken the place of. If finish() has joined it with that of the release
        before, whose id is in the folder's name, that counts from the moment in which the record drops the other."""
        joined = [folder for folder in (self.releases / release).glob("before.*") if folder.suffix != f".{back_to}"]
        return joined[0] if joined else self.releases / release / "before"

    def manifest(self, release):
        """{file: sha256} of a kept release, without anything that must never be served."""
        if not release:
            return {}
        try:
            files = json.loads((self.releases / release / "manifest.json").read_text())
        except (OSError, ValueError):
            raise OSError(f"the kept copy {self.releases / release} is damaged. {self.start_again()}") from None
        return {name: digest for name, digest in files.items() if not self.forbidden(name)}

    def copies(self, release, undone=""):
        """{file: (its kept copy, sha256)} of a release, and of what the undone one had taken the place of. Not of
        compressed copies of its files: they may be from another time."""
        before, files = self.aside(undone, back_to=release), self.releases / release / "files"
        found = {name: (files / name, digest) for name, digest in self.manifest(release).items()}
        aside = {name for name in (listing(before) if undone else ())
                 if name not in found and squeezed(name) not in found and not self.forbidden(name)}
        return found | {name: (before / name, checksum(before / name)) for name in aside - in_the_way(aside, found)}

    def smoke(self, files):
        """Try the staged release before anybody can see it."""
        if self.conf.smoke_cmd:
            with preview(files) as port:
                self.build_env["DEPLOY_PORT"] = port
                self.must(self.conf.smoke_cmd)
            return
        code, tail = self.open_pages(files)
        if code == 3:
            raise Failed("the built-in smoke check found no browser. Add Playwright to the project or set "
                         "PLAYWRIGHT_MODULE_DIR, name a check of your own in [deploy.verify] smoke_cmd, or go without: "
                         "smoke = false", tail)
        if code != 0 and not ((self.webroot / SHELL).is_file() and self.open_pages(self.webroot)[0] == 1):
            raise Failed(f"a page does not work in the browser. Picture: {self.dir}/smoke.png. If it does work for "
                         "you, name a check of your own in [deploy.verify] smoke_cmd, or set smoke = false", tail)
        self.remind("smoke", code and f"The built-in smoke check cannot judge {self.name}: its pages need more than "
                    "their files, and the ones that are live now fail it too. Name a check of your own in "
                    "[deploy.verify] smoke_cmd, or set smoke = false." or "")

    def open_pages(self, files):
        """Open the pages in live_paths of these files in a real browser. (0 fine, 1 trouble or 3 no browser; what it
        said)"""
        pages = [address for address in self.conf.live_paths
                 if meant(address, lambda name: (files / name).is_file()).endswith(PAGES)]
        places = [str(self.tree), str(self.project), self.env.get("PLAYWRIGHT_MODULE_DIR", "")]  # and NODE_PATH
        with preview(files) as port:
            return self.command("(built-in smoke check)", "node", "-e", SMOKE, "--", f"http://127.0.0.1:{port}",
                                str(self.dir / "smoke.png"), json.dumps(pages or ["/"]), *filter(None, places))

    # --- the live site -----------------------------------------------------

    def get(self, address):
        """(status, body) from the web server on this machine."""
        url, end = self.conf.url, time.monotonic() + HTTP_LIMIT
        connection = http.client.HTTPConnection(url.hostname, self.conf.port)
        try:
            connection.sock = socket.create_connection(("127.0.0.1", self.conf.port), timeout=HTTP_LIMIT)
            connection.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)  # or every request waits 40 ms
            if url.scheme == "https":
                context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)  # a bad certificate is not this release's fault
                context.check_hostname, context.verify_mode = False, ssl.CERT_NONE
                connection.sock = context.wrap_socket(connection.sock, server_hostname=url.hostname)
            connection.request("GET", quote(address, errors="surrogateescape"),
                               headers={"Host": url.netloc, "User-Agent": "shipyard-deploy"})
            answer, body = connection.getresponse(), bytearray()  # bytes would be copied for each small block
            while block := answer.read1(1 << 20):
                body += block
                if time.monotonic() > end:
                    raise TimeoutError("timed out")
            return answer.status, body
        except (OSError, http.client.HTTPException) as error:
            raise ConnectionError(str(error) or type(error).__name__) from None
        finally:
            connection.close()

    def server_problem(self, published=False):
        """Why no release could be confirmed right now, or "". Asked before the build, which takes minutes."""
        try:
            page, answer = self.webroot / SHELL, self.get("/")
            first = (200, page.read_bytes()) if page.is_file() else answer
            if answer != first:
                return (f"{self.address}/ does not show {page}: it answers {answer[0]}"
                        f"{' with something else' if answer[0] == 200 else ''}. Correct url and webroot in [deploy], "
                        "or the web server")
            for address in self.conf.live_404:
                if published or not (self.webroot / address.strip("/")).exists():  # publishing deletes them
                    answer = self.get(address)
                    # The first page, or what else it gives for an address that is not there, is no leak.
                    if not 400 <= answer[0] < 500 and answer not in (first, self.get(f"/{os.urandom(8).hex()}")):
                        return (f"the web server answers {answer[0]} for {address}, and [deploy.verify] live_404 says "
                                "that it must not. Correct the web server's rules")
        except ConnectionError as error:
            return self.no_answer(error)
        return ""

    def no_answer(self, error):
        return (f"no web server for {self.conf.url.hostname} answers on this machine at port {self.conf.port}, the one "
                f"in [deploy] url: {error}")

    def mismatch(self, files, new):
        """The first difference between the live site and these files, or ""."""
        wanted = [("/" + STAMP, {files[STAMP]})] if STAMP in files else []
        # Only a new release promises live_paths: they may be younger than the old one.
        pages = [address for address in dict.fromkeys(["/", *(self.conf.live_paths if new else [])]) if SHELL in files]
        for address in pages:
            page = address.strip("/")
            names = (page,) if page in files else (page + ".html", os.path.join(page, SHELL), SHELL)
            wanted.append((address, {files[name] for name in names if name in files}))
        wanted += [("/" + name, {files[name]}) for name in sorted(files) if name.endswith(CODE)]
        end = time.monotonic() + LOOK_LIMIT
        for address, digests in wanted:
            if time.monotonic() > end:
                return f"the web server was too slow to check every file in {LOOK_LIMIT} seconds"
            try:
                status, body = self.get(address)
                if status in (301, 302, 307, 308) and address in pages and address != "/":
                    # Some web servers want a slash at the end of a page's address, and some want none.
                    status, body = self.get(address.rstrip("/") if address.endswith("/") else address + "/")
            except ConnectionError as error:
                return f"{address} does not answer: {error}"
            if status != 200:
                return f"{address} answers {status}"
            if hashlib.sha256(body).hexdigest() not in digests:
                return f"{address} is not the published file"
        return self.server_problem(published=True) if new else ""

    def verify(self, files, new):
        """Ask the live site until it serves these files. Returns the problem, or ""."""
        end = time.monotonic() + LIVE_WINDOW
        while (problem := self.mismatch(files, new)) and time.monotonic() < end:
            time.sleep(LIVE_PAUSE)
        return problem

    # --- publishing --------------------------------------------------------

    def order(self, name):
        """Hashed files first, so that no page ever names a missing one. The stamp last: it stands for all the rest."""
        if name == STAMP:
            return 4
        if name in self.conf.sw_files:
            return 3
        if self.hashed(name):
            return 0
        return 2 if name.endswith(".html") else 1

    def holds(self, name, digest):
        """Has the web root still this very file? A link to it does not count, nor does one that nobody may read."""
        path = self.webroot / name
        with contextlib.suppress(OSError):
            return path.resolve() == path and path.is_file() and checksum(path) == digest
        return False

    def prepare(self, wanted, brought=()):
        """Copy what the web root lacks of these files into a folder inside it, so that switching is only renames. An
        error here leaves the site as it is: a full disk, a damaged copy, or something in the way that is not what the
        release that goes has `brought`."""
        remove(self.holding)
        others = {name for name in listing(self.webroot, strict=False) if name not in wanted}
        for name in sorted(in_the_way(others, wanted)):
            if squeezed(name) not in brought and not (name in brought and self.holds(name, brought[name])):
                raise OSError(f"{self.webroot / name} is in the way. Move it away first")
        self.holding.mkdir(mode=0o700)
        moves = []
        for name in sorted(wanted, key=self.order):
            (kept, digest), target = wanted[name], self.webroot / name
            if self.holds(name, digest):
                # One that the web server may not read although it should is as good as missing. And what was there
                # before a release gets its own mode back.
                has, wants = (path.stat().st_mode & 0o777 for path in (target, kept))
                if has == wants or has & wants & 0o004 and kept.relative_to(self.releases).parts[1] == "files":
                    continue
            copy = self.holding / str(len(moves))
            if copy_file(kept, copy) != digest:
                raise OSError(f"the kept copy {kept} is damaged")
            moves.append((copy, target))
        return moves

    def besides(self, files):
        """What else is in the web root. Not one of these files under its older name, which is there too on a disk that
        does not tell upper from lower case."""
        spelled = {name.casefold(): name for name in files}
        return [name for name in listing(self.webroot, strict=False) if name not in files
                and not same_file(self.webroot / name, self.webroot / spelled.get(name.casefold(), ""))]

    def surplus(self, wanted, brought):
        """What has to go when these files are live: others that a release `brought` and nobody has changed since, what
        must never be served, and compressed copies of all these files, which a web server might send instead.
        Everything else is not ours."""
        return [name for name in self.besides(wanted)
                if (name in brought and not self.hashed(name) and self.holds(name, brought[name])
                     or squeezed(name) in brought or squeezed(name) in wanted or self.forbidden(name))]

    def switch(self, moves, surplus):
        """Put the prepared files in place and delete the surplus ones. A stop request waits until it is done: half a
        site is worse."""
        signal.pthread_sigmask(signal.SIG_BLOCK, STOP_SIGNALS)
        try:
            for copy, target in moves:
                for folder in reversed(target.relative_to(self.webroot).parents[:-1]):
                    folder = self.webroot / folder
                    if folder.is_symlink() or not folder.is_dir():
                        remove(folder)
                        folder.mkdir()
                        folder.chmod(0o755)
                if target.is_dir() and not target.is_symlink():
                    remove(target)
                os.replace(copy, target)
            for path in [self.webroot / name for name in surplus]:
                with contextlib.suppress(OSError):  # what stays is named to the owner
                    path.unlink()
                    while (path := path.parent) != self.webroot:
                        path.rmdir()  # an error when something else is in it
            for place in (self.webroot / address.strip("/") for address in self.conf.live_404):
                # A web server may show an empty folder too. Behind a link it is not ours.
                for folder, _, _ in os.walk(place, topdown=False) if place.resolve() == place else ():
                    with contextlib.suppress(OSError):
                        os.rmdir(folder)
        finally:
            signal.pthread_sigmask(signal.SIG_UNBLOCK, STOP_SIGNALS)

    def renew(self, files):
        """Give the files that stayed a new date too, as a copy of the whole build would. Unless the web server says
        otherwise, a browser takes its own copy for a tenth of a file's age without asking, so it would miss the next
        change of an old file for days. The name of a hashed file changes instead."""
        for name in files:
            if not self.hashed(name):
                with contextlib.suppress(OSError):  # somebody else's file, which has the right content all the same
                    os.utime(self.webroot / name)

    def undo(self, release):
        """Take a release out of the web root again: back come the files of the live one, and those that nobody had
        brought. When it is out already, only the files of the live one are put right."""
        wanted, brought = self.copies(self.live()["id"], undone=release), self.manifest(release)
        self.switch(self.prepare(wanted, brought), self.surplus(wanted, brought) if release else [])
        if release:
            self.retire(release, back=wanted)

    def go_live(self, release):
        self.step("publish")
        if self.state["pending"]:
            self.undo(self.state["pending"]["release"])  # which the start of this run may not have managed
        live, new = self.manifest(self.live()["id"]), self.manifest(release["id"])
        # Could the live one be put back? If not, the deploy stops here.
        back = self.copies(self.live()["id"])
        for kept, digest in back.values():
            if checksum(kept) != digest:
                raise OSError(f"the kept copy {kept} is damaged. {self.start_again()}")
        changed = some(sorted(str(target.relative_to(self.webroot)) for _, target in self.prepare(back)))
        self.remind("changed", changed and f"Something other than this script has changed files in {self.webroot} "
                    f"since the last deploy: {changed}. Two deployers undo each other's work: is an older deploy timer "
                    "still on?", facts="yes")
        self.set_aside(release["id"])
        moves = self.prepare(self.copies(release["id"]), brought=live)
        os.sync()  # after a power cut the journal must not name what never reached the disk
        self.state.update(webroot=str(self.webroot), pending={"release": release["id"]})
        self.save()
        before, now = (sum(not self.hashed(name) for name in files) for files in (live, new))
        lost = before - now > max(10, 0.3 * before)  # So many fewer? Then the build has more likely lost them.
        try:
            self.switch(moves, self.surplus(new, {} if lost else live))
            self.renew(new)
            self.step("verify")
            problem = self.verify(new, new=True)
        except OSError as error:
            problem = f"publishing stopped: {error}"
        if problem:
            self.put_back(problem)
            raise Failed(f"{problem}. The site serves {self.serving()} again, and that is confirmed",
                         status="rolled_back")
        self.finish(release, same=shown(live) == shown(new))

    def put_back(self, problem):
        """Undo the release that the journal names, and confirm the one before it."""
        pending, page = self.state["pending"], self.webroot / SHELL
        try:
            self.undo(pending["release"])
            if pending["release"]:
                # It is out, and only a confirmation is left to get. A run that tries again must not delete what
                # somebody has put in the place of its files since then.
                os.sync()
                pending["release"] = ""
                self.save()
            # Before the first deploy there is no release to compare with, only perhaps a first page.
            files = self.manifest(self.live()["id"]) or ({SHELL: checksum(page)} if page.is_file() else {})
            still = self.verify(files, new=False)
        except OSError as error:
            still = str(error)
        if still:
            pending["why"] = problem  # for the run that tries again
            self.save()
            raise Broken(f"{problem}. That it serves {self.serving()} again could not be confirmed either: {still}")
        if not self.live()["id"]:  # what an older deployer had noted is true again
            older = self.state.pop("marker", None)
            with contextlib.suppress(OSError):
                if older:
                    write_atomic(self.marker, older + "\n")
                elif older == "":
                    self.marker.unlink()
        self.state["pending"] = None
        self.save()
        self.settle()

    def finish(self, release, same):
        """The new release is live and confirmed. One write to the record makes that official."""
        before, releases, live, back = self.baseline(), self.state["releases"], self.live(), ()
        if not releases:
            self.state["marker"] = self.marked()  # an older deployer's
        kept = [*releases, release][-KEEP_RELEASES:]
        if same or live["commit"] == self.commit:
            # The same commit once more, or one that shows visitors the same. It takes the place of that release,
            # because --rollback must reach another site, and inherits what that one had set aside. As links, which need
            # little room. The older copy wins. Where a file cannot go because of a folder or a full disk, both stay.
            folder = self.releases / release["id"]
            with contextlib.suppress(OSError):
                for one in (folder / "before", self.aside(live["id"])):
                    shutil.copytree(one, folder / "joining", dirs_exist_ok=True,
                                    copy_function=lambda old, new: Path(new).unlink(True) or os.link(old, new))
                joined = (folder / "joining").rename(folder / f"before.{live['id']}")
                kept, back = [*releases[:-1], release], listing(joined, strict=False)
        for one in releases:
            if one not in kept:
                with contextlib.suppress(OSError):  # a damaged copy matters only to those who want it back
                    self.retire(one["id"], back)
        os.sync()
        self.state.update(releases=kept, pending=None, running=None, tries={})
        newest = self.head() if self.args.ref is not None else ""
        if newest not in ("", self.commit):
            self.hold(newest, f"{short(self.commit)} was deployed by name instead")
        self.after(before)  # first, so that what it has to tell is in the same write
        self.save()
        self.settle()

    def hold(self, commit, reason):
        self.state["tries"][commit] = {"count": sys.maxsize, "step": "on hold by hand", "reason": reason}

    def settle(self, changed=True):
        """After the record says which release is live: end an alarm, and write the marker that other tools read."""
        live = self.live()["commit"]
        if self.state["told"].pop("broken", ""):
            self.notify("urgent", f"{self.address} is repaired: it serves {self.serving()}.")
        if live and live != self.marked():
            with contextlib.suppress(OSError):  # in a .git that nobody may write, the next fetch fails and is told
                write_atomic(self.marker, live + "\n")
        if changed:
            with contextlib.suppress(OSError, ValueError):
                self.tidy()

    def retire(self, release, back=()):
        """This release is not kept any more. Its hashed files stay for some days, so its record of them does too, but
        not of those in whose place an older file is `back`, or can come back."""
        files = self.manifest(release).items()
        write_atomic(self.past / f"{release}.json",
                     json.dumps({name: digest for name, digest in files if self.hashed(name) and name not in back}))

    def gone(self):
        """{record: {hashed file: sha256}} of the releases that are not kept any more."""
        gone = {}
        for record in self.past.glob("*.json"):
            with contextlib.suppress(OSError, ValueError):  # without one, some old files stay for ever
                gone[record] = json.loads(record.read_text())
        return gone

    def tidy(self):
        """Delete hashed files 14 days after the last kept release that brought them: a page that is still open may
        ask for them. Then list what else is there that the live release does not have, and tell the owner."""
        releases, live, past = self.state["releases"], self.manifest(self.live()["id"]), self.gone()
        over = [file for file in past if file.stat().st_mtime < time.time() - KEEP_ASSETS]
        ours = {*live, *(name for one in releases for name in self.manifest(one["id"]) if self.hashed(name)),
                *(name for file, names in past.items() if file not in over for name in names)}
        for file in over:
            for name, digest in past[file].items():
                if name not in ours and self.holds(name, digest):
                    for one in {name, *(f"{name}.{kind}" for kind in PACKED)} - ours:
                        with contextlib.suppress(OSError):
                            (self.webroot / one).unlink()
            file.unlink()
        beside = sorted(name for name in self.besides(ours) if releases and not name.startswith(HOLDING))
        (self.dir / "beside.txt").write_text("".join(f"{name}\n" for name in beside), errors="surrogateescape")
        # Old scripts need nothing, so they are only in the list. The owner hears of each other place once, by its new
        # files.
        places = {name: name.partition("/")[0] for name in beside if not self.hashed(name)}
        told = self.state["told"].get("beside") or []
        names = some(sorted(places, key=lambda name: (places[name] in told, name)))
        self.remind("beside", names and f"{self.webroot} has files that the live release does not: {names}. They stay, "
                    f"in case something needs them. If nothing does, delete them by hand. {self.dir}/beside.txt names "
                    "them all.", facts=sorted({*told, *places.values()}))

    # --- one run -----------------------------------------------------------

    @contextlib.contextmanager
    def lock(self):
        for folder in (self.dir, self.releases, self.past, self.work):
            folder.mkdir(parents=True, exist_ok=True)
        self.dir.chmod(0o700)
        with open(self.dir / "lock", "w") as file:
            try:
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                words = "" if self.args.timer else f"There is another run for {self.name}. Its log: {self.log}"
                raise Stop(1 if words else 0, words) from None
            yield

    def run(self):
        """One run, under the lock. Returns the exit code."""
        if self.args.timer and not (self.policy and self.policy["deploy"]):
            level = f"is {self.policy['level']}" if self.policy else "is not set"
            raise Stop(3, f"The timer works from level 2 up, and [install] level {level}. Run install.sh again: it "
                          "removes the timer.")
        self.configure()
        self.sweep()
        try:
            self.attempt()
            return 0
        except Failed as error:
            self.sweep()  # first, because the disk may be full
            return self.report(error)
        except Broken as error:
            tried, self.state["running"] = self.state["running"], None
            if tried:  # one more commit that did not work is news
                self.keep_log()
                self.state["tries"].setdefault(tried, {"step": "publish"})["reason"] = str(error)
                self.state["told"].pop("broken", "")
                self.state["told"][f"{tried} broken"] = "yes"
            words = (f"{self.address} may be broken. {error}. Every run tries to repair it, and so does a new commit, "
                     "--ref or --retry.")
            if self.tell_once("broken", "urgent", words):
                self.event("broken", reason=str(error)[:500])
            self.save()
            return 1
        finally:
            self.sweep()
            # A run that was asked to stop may have changed the record only in memory, and sending would write it.
            if not self.args.dry_run and not isinstance(sys.exc_info()[1], SystemExit):
                self.send_all()

    def sweep(self):
        """Delete build folders and release copies that no record names, from this run or a killed one."""
        clear(self.holding)
        named = set()
        for state in (self.state, self.recorded()):  # they differ when the last write failed, on a full disk
            named |= {release["id"] for release in state.get("releases", ())}
            named.add((state.get("pending") or {}).get("release"))
        for folder in self.releases.iterdir():
            if folder.name not in named:
                clear(folder)
        for tree in self.work.iterdir():
            # By hand: git does not remove a worktree that was killed while it was being made. Its folder goes
            # last, because the folder is how the next run finds the rest.
            clear(self.git_dir / "worktrees" / tree.name)
            clear(tree)
        # What a fetch had received when it was stopped is lost to the next one, and one a minute would fill the disk.
        for part in (self.git_dir / "objects/pack").glob("tmp_pack_*"):
            with contextlib.suppress(OSError):
                if part.stat().st_mtime < time.time() - FETCH_LIMIT:  # so nobody is still writing it
                    part.unlink()

    def attempt(self):
        """Repair what the last run left, then deploy or go back."""
        broken = repaired = None
        try:
            repaired = not self.args.dry_run and self.recover()
        except Broken as error:
            if self.args.rollback:
                raise
            broken = error
        if self.args.rollback:
            self.roll_back(repaired)
        try:
            commit = self.choose()
        except (Stop, Failed):
            if not broken:
                raise
            commit = ""
        # A site that nobody can confirm must not keep a new commit out. One that was tried has had its chance.
        if broken and (not commit or commit in self.state["tries"]):
            raise broken
        self.deploy(commit)

    def recover(self):
        """Repair what a killed run left. Returns whether the previous release had to be put back."""
        halfway, died = self.state["pending"], self.state["running"]
        if halfway:
            self.put_back(halfway.get("why") or "the last run was stopped while it was publishing")
        else:
            self.settle(changed=False)
        if died:
            self.commit = died
            again = f" The site serves {self.serving()} again, and that is confirmed." if halfway else ""
            self.report(Failed(f"Was it killed, out of memory or over its time limit?{again}"), died=True)
        return bool(halfway)

    def deploy(self, commit):
        """Every step for one commit. Raises Failed unless the live site serves it in the end."""
        self.commit, self.started = commit, time.time()
        tries = self.state["tries"]
        if self.args.ref is None:
            tries = self.state["tries"] = {commit: tries.get(commit, {})}  # older commits do not matter any more
        attempt = tries.setdefault(commit, {})
        attempt.update(count=attempt.get("count", 0) + 1, step="checkout", reason="under way")
        self.state["running"] = commit
        self.deadline = time.monotonic() + WORK_LIMIT
        say(f"Deploying {short(commit)} of {self.name}. Log: {self.log}")
        try:
            self.log.write_bytes(f"{commit} of {self.name}, {time.strftime('%Y-%m-%d %H:%M:%S')}\n".encode())
            release = self.build()
            if self.args.dry_run:
                raise Stop(0, f"{short(commit)} passed every step up to publishing. This was a dry run: nothing was "
                              "published.")
            self.go_live(release)
        except OSError as error:
            raise Failed(str(error)) from None

    def after(self, before):
        """The site is live. Servers run from the checkout, so it follows, unless something there is in the way. Not to
        a commit that is on another branch: the owner's next push would put that on this one."""
        branch = self.git("symbolic-ref", "--quiet", "--short", "HEAD")[1]
        if branch == self.conf.branch and self.contains(self.head(), self.commit):
            self.git("merge", "--ff-only", "--quiet", self.commit)
        changed = ""
        if before and self.conf.server_paths:
            code, changed, _ = self.git("diff", "--name-only", before, self.commit, "--", *self.conf.server_paths)
            changed = changed if code == 0 else f"perhaps: git cannot compare it with {short(before)}"
        self.event("ok", previous=before, duration_s=int(time.time() - self.started),
                   server_restart_due="true" if changed else "false")
        told, serves = self.state["told"], f"{self.address} serves {short(self.commit)}."
        failed = [told.pop(about) for about in list(told) if about.startswith(self.commit)]
        if changed:
            same = self.git("diff", "--quiet", self.commit, "--", *self.conf.server_paths)[0] == 0
            first = "" if same else f"bring {self.project} to that commit, then "
            self.queue("actionable", f"{short(self.commit)} is live and also changes the server "
                                     f"({changed.splitlines()[0]}). Now {first}restart "
                                     f"{self.conf.server_unit or 'the server'}: a deploy never does that.")
        elif failed:
            self.queue("actionable", f"It did work in the end: {serves}")
        else:
            say(serves)
        if self.commit == self.head():
            self.compare_settings()  # last, because a reminder writes the record, and that must have the rest by then

    def own_settings(self):
        """The [deploy] tables that self.commit has of its own, or those of this run."""
        toml = level_rules().parsed(self.git("show", f"{self.commit}:.agents/config.toml")[1])
        return (toml or {}).get("deploy", self.toml["deploy"])

    def compare_settings(self):
        """Tell the owner once when the newest commit went out by other [deploy] settings than its own."""
        path, used, own, now = self.project / ".agents/config.toml", self.toml["deploy"], self.own_settings(), None
        with contextlib.suppress(OSError, ValueError):  # which the next run reports
            now = level_rules().load(str(path)).get("deploy")  # the checkout may have moved up to the commit since
        words, again = "", f"--ref {short(self.commit)}"
        if own != used:
            words = f"{short(self.commit)} is live, but went out with the [deploy] settings "
            words += ("from before it. Its own count from now on. To publish it again with them, if nothing newer is "
                      f"live: {again}" if now == own else
                      f"in {path}, which differ from its own. If that folder is behind, bring it up to date, then "
                      f"publish it again: {again}. If the change there is yours, commit and push it, or undo it.")
        self.remind("settings", words, facts=json.dumps([used, own], sort_keys=True, default=str))

    def keep_log(self):
        """Copy the log of a run that failed, because the next one empties it. Returns the file to name."""
        kept = self.dir / "failed.log"
        try:
            return shutil.copyfile(self.log, kept)
        except OSError:
            remove(kept)  # half a copy may have taken the last room on the disk
            return self.log

    def report(self, error, died=False):
        """Record why self.commit is not live. The owner hears of each commit and step once. Returns the exit code."""
        attempt = self.state["tries"].setdefault(self.commit, {"step": "publish"})
        tried, self.state["running"] = self.state["running"], None
        if not tried:
            attempt["step"] = "choose"
        step, newest = attempt["step"], self.commit == self.head()  # only that one is tried again
        attempt["reason"] = str(error)
        self.save()
        about = f"{self.commit} {step}"
        if self.args.timer and not tried and about in self.state["told"]:
            return 0  # like a commit on hold
        live = self.commit == self.live()["commit"]
        words = f"{short(self.commit)} of {self.name} is {'live, but the run failed' if live else 'not live'}. "
        if tried:
            words += f"The last run stopped during its {step} step. " if died else f"The {step} step failed: "
        words += str(error)
        if (tried and newest and not (live or self.args.dry_run or self.args.rollback or died and self.args.ref)
                and self.contains(self.commit, self.baseline() or self.commit)):
            words += ("\nIt is tried once more, then held until a new commit or --retry."
                      if attempt.get("count", 0) < ATTEMPTS else
                      "\nIt is on hold now. Push a fix, or run again with --retry.")
        if newest and self.own_settings() != self.toml["deploy"]:
            words += (f"\nIts [deploy] settings differ from those in {self.project}, which are the ones that count. "
                      "If that folder is behind, bring it up to date and try again.")
        if tried:
            words += f"\nLog: {self.log if self.args.dry_run else self.keep_log()}"
        if error.tail:
            words += f"\n\n{error.tail}"
        self.tell_once(about, "actionable", words)
        self.event(error.status, step=step, reason=str(error)[:500], previous=self.baseline())
        return 1

    def roll_back(self, repaired):
        """--rollback: the release before the live one, unless repairing a killed run has just put that back."""
        releases, head = self.state["releases"], self.head()
        if not repaired:
            *older, taken = releases or [NOTHING]
            if not older and not (self.aside(taken["id"]) / SHELL).is_file():
                raise Stop(1, "There is no older release to go back to.")
            back = older[-1]["id"] if older else ""
            try:
                files, brought = self.manifest(back), self.manifest(taken["id"])
                self.prepare(self.copies(back, undone=taken["id"]), brought)
                here = listing(self.webroot, strict=False).items()
                theirs = self.theirs({name: plain for name, plain in here if name in files and name not in brought
                                      and not self.holds(name, files[name])})
                if theirs:
                    raise OSError(f"{self.webroot / min(theirs)} is not from a deploy, and the release that would come "
                                  "back has a file of that name. Move it away first")
            except OSError as error:
                raise Stop(1, f"Nothing was changed: {error}") from None
            # From here on the live one counts as gone, so the next run finishes what this one cannot.
            self.state.update(releases=older, pending={"release": taken["id"]})
        if head:
            self.hold(head, "the previous release was put back by hand")
        self.save()
        self.commit = self.live()["commit"]
        if self.commit != head:
            say("The next commit would bring back what this takes out, so revert what was wrong first.")
        if not repaired:
            self.put_back("A rollback was asked for")
            self.event("rolled_back", step="by hand", previous=taken["commit"])
        raise Stop(0, f"{self.address} serves {self.serving()} again. The timer leaves it there until a new commit or "
                      "--retry.")

    # --- questions ---------------------------------------------------------

    def check(self):
        """Is the live site current? Medic shows the first line of the answer."""
        unsure = "Cannot tell whether the live site is current: "
        problem = self.fetch(QUICK_FETCH)
        if problem:
            raise Stop(75, unsure + problem)
        head = self.head()
        try:
            status, stamp = self.get("/" + STAMP)
            page = self.get("/")[1]
        except ConnectionError as error:
            raise Stop(75, unsure + self.no_answer(error)) from None
        self.load()  # only now, because a run that is publishing has written its journal first
        served = ""
        if status == 200:
            with contextlib.suppress(ValueError, TypeError, KeyError):
                served = str(json.loads(stamp)["commit"])
        live = self.live()
        if not served and not live["id"]:
            raise Stop(75, f"{unsure}it has no {STAMP}, and this script has not deployed it yet")
        if live["id"] and not self.state["pending"]:
            changed = ""
            if not served:
                changed = f"names no commit in /{STAMP} (it answers {status})"
            elif served == live["commit"] and hashlib.sha256(page).hexdigest() != self.manifest(live["id"]).get(SHELL):
                changed = "shows another first page"
            elif live["commit"] == head and not self.contains(served, head):
                changed = f"serves {short(served)}"
            if changed:
                raise Stop(1, f"Deploy drift: {self.address} {changed}, although {short(live['commit'])} was "
                              "published. If its web server is fine, something else has changed the web root. Publish "
                              f"it again: --ref {live['commit']}")
        if self.contains(served, head):
            raise Stop(0, f"Current: {self.address} serves {short(served)}.")
        fetched = re.search(r"@\{(\d+)\}", self.git("log", "-g", "-1", "--format=%gd", "--date=unix",
                                                      f"refs/remotes/origin/{self.conf.branch}")[1])
        since = max(int(self.git("log", "-1", "--format=%ct", head)[1]), int(fetched[1]) if fetched else 0)
        age = max(0, int(time.time()) - since)
        facts = (f"{self.address} serves {short(served)}, and {self.conf.branch} has been at {short(head)} for "
                 f"{age // 60} minutes")
        if age < GRACE:
            raise Stop(0, f"Within the grace period: {facts}.")
        failure, waiting = self.state["tries"].get(head), self.state["waiting"]["reason"]
        reason = f"{failure['step']}: {failure['reason']}" if failure else waiting
        raise Stop(1, f"Deploy drift: {facts}. {reason or 'No run has tried it. Is the deploy timer running?'}")

    def status(self):
        lines, waiting = [f"site      {self.address} in {self.webroot}"], self.state["waiting"]
        if not self.live()["id"]:
            lines.append("live      nothing yet from this script")
        for word, release in zip(["live", *["kept"] * KEEP_RELEASES], reversed(self.state["releases"])):
            lines.append(f"{word}      {short(release['commit'])}, released {release['at']}")
        if self.state["pending"]:
            lines.append("journal   the last publish did not end well; every run tries to repair the site")
        for commit, attempt in self.state["tries"].items():
            held = attempt.get("count", 0) >= ATTEMPTS
            word = "running" if commit == self.state["running"] else "on hold" if held else "failed "
            lines.append(f"{word}   {short(commit)}, {attempt['step']}: {attempt['reason']}")
        if waiting["count"]:
            lines.append(f"waiting   {waiting['reason']}")
        return "\n".join([*lines, f"log       {self.log}\n"])

    def unit(self, kind):
        """The systemd unit. install.sh adds the line that marks it as Shipyard's."""
        def text(value):
            return '"' + str(value).replace("\\", "\\\\").replace('"', '\\"').replace("%", "%%") + '"'

        about = f"Description={self.name}: publish {self.conf.url.netloc} when {self.conf.branch} changes, and check it"
        about = f"[Unit]\n{about.replace('%', '%%')}\n"
        if kind == "timer":
            return (f"{about}\n[Timer]\nOnBootSec=60\nOnUnitActiveSec=60\nAccuracySec=1s\n\n[Install]\n"
                    "WantedBy=timers.target\n")
        script, project, python = Path(__file__).resolve(), self.project, sys.executable
        for plain in ("/usr/local/bin/python3", "/usr/bin/python3"):
            if os.path.realpath(plain) == os.path.realpath(python):
                python = plain  # there after an upgrade too, unlike python3.12
        command = f"{text(python)} {text(script)} --project {text(project)} --timer".replace("$", "$$")
        lines = ["Type=oneshot", f"ExecStart={command}",
                 'Environment="PATH=%h/.local/bin:/usr/local/bin:/usr/bin:/bin"']
        for name in ("QUARTET_NOTIFY_CMD", "QUARTET_EVENTS_DIR", "PLAYWRIGHT_MODULE_DIR", "PLAYWRIGHT_BROWSERS_PATH"):
            if os.environ.get(name):
                lines.append(f"Environment={text(f'{name}={os.environ[name]}')}")
        lines += [f"TimeoutStartSec={UNIT_LIMIT}", "MemoryHigh=10G", "MemoryMax=14G"]
        if self.conf.cpu_affinity:
            lines.append(f"CPUAffinity={self.conf.cpu_affinity}")
        return "\n".join([about, "[Service]", *lines, ""])


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--project", required=True, metavar="DIR")
    parser.add_argument("--dry-run", action="store_true")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--ref", metavar="SHA")
    for name in ("--retry", "--rollback", "--check", "--status", "--timer"):
        mode.add_argument(name, action="store_true")
    mode.add_argument("--unit", choices=("service", "timer"))
    args = parser.parse_args(argv)
    if args.dry_run and (args.retry or args.rollback or args.check or args.status or args.timer or args.unit):
        parser.error("--dry-run goes alone or with --ref")
    if sys.version_info < (3, 11):
        parser.error("this needs Python 3.11 or newer")
    for number in STOP_SIGNALS:
        signal.signal(number, lambda number, _: sys.exit(128 + number))
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(errors="backslashreplace")  # a file name may be in no known encoding
    site, lead, words = Site(args), "", ""
    try:
        site.identify()
        if args.check or args.status or args.unit:
            site.configure()
            print(site.unit(args.unit) if args.unit else site.check() if args.check else site.status(), end="")
            return 0
        with site.lock():
            code = site.run()
    except Stop as stop:
        code, words = stop.code, str(stop)
    except ConfigError as error:
        code, lead, words = 2, "" if args.unit else "Nothing was deployed: ", str(error)
    except Exception as error:
        code, lead, words = 75 if args.check else 1, "Stopped: ", str(error)
        if not isinstance(error, OSError):  # a full disk, a folder without permission or a damaged copy is no mistake
            words = f"{type(error).__name__}: {error}"
            traceback.print_exc()
    if words:
        say(lead + words)
    if args.timer and code and words:
        site.complain(words)
    elif args.timer:
        with contextlib.suppress(OSError):
            site.told.unlink(missing_ok=True)  # the next trouble of that kind is news again
    return code


if __name__ == "__main__":
    sys.exit(main())
