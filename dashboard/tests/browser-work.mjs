#!/usr/bin/env node
// Browser proof for the dashboard's Work tab: a real server, a fixture fleet,
// and a real Chromium driven over DevTools. No dependencies.
//
//   node dashboard/tests/browser-work.mjs --viewport 390x844 --screenshot-dir <dir>
//   node dashboard/tests/browser-work.mjs --viewport 1440x900 --screenshot-dir <dir>

import assert from "node:assert/strict";
import {spawn, execFileSync} from "node:child_process";
import {existsSync, mkdirSync, writeFileSync} from "node:fs";
import {mkdir, mkdtemp, readFile, readdir, rm, stat, writeFile} from "node:fs/promises";
import {homedir, tmpdir} from "node:os";
import {dirname, join, resolve} from "node:path";
import {fileURLToPath} from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const root = resolve(here, "..", "..");
const sleep = ms => new Promise(resolvePromise => setTimeout(resolvePromise, ms));

function parseArgs(argv) {
  const options = {viewport: "390x844", screenshotDir: null};
  for (let index = 0; index < argv.length; index += 2) {
    const key = argv[index];
    const value = argv[index + 1];
    if (key === "--viewport") options.viewport = value;
    else if (key === "--screenshot-dir") options.screenshotDir = value;
    else throw new Error(`unknown argument: ${key}`);
  }
  if (!options.screenshotDir) throw new Error("--screenshot-dir is required");
  const match = /^(\d+)x(\d+)$/.exec(options.viewport);
  if (!match) throw new Error("--viewport must use WIDTHxHEIGHT");
  options.width = Number(match[1]);
  options.height = Number(match[2]);
  if (options.width < 320 || options.height < 480) throw new Error("viewport is below the supported minimum");
  return options;
}

async function walkForExecutable(directory, name, depth = 5) {
  if (depth < 0 || !existsSync(directory)) return [];
  const found = [];
  for (const entry of await readdir(directory, {withFileTypes: true})) {
    const path = join(directory, entry.name);
    if (entry.isFile() && entry.name === name) found.push(path);
    else if (entry.isDirectory()) found.push(...await walkForExecutable(path, name, depth - 1));
  }
  return found;
}

async function chromiumExecutable() {
  const candidates = [];
  if (process.env.CHROMIUM_EXECUTABLE) candidates.push(process.env.CHROMIUM_EXECUTABLE);
  candidates.push(...await walkForExecutable(join(homedir(), "Library", "Caches", "ms-playwright"), "chrome-headless-shell"));
  candidates.push(
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    "/usr/bin/google-chrome",
    "/usr/bin/chromium",
  );
  for (const candidate of candidates) {
    try {
      const info = await stat(candidate);
      if (info.isFile() && (info.mode & 0o111)) return candidate;
    } catch {}
  }
  throw new Error("RED: no executable Chromium browser found; browser proof may not skip");
}

function processSet(pattern) {
  const output = execFileSync("ps", ["-axo", "pid=,command="], {encoding: "utf8"});
  return output.split("\n").filter(line => line.includes(pattern)).map(line => Number(line.trim().split(/\s+/, 1)[0])).filter(Boolean);
}

function waitForExit(child, timeout = 5000) {
  if (child.exitCode !== null || child.signalCode !== null) return Promise.resolve({code: child.exitCode, signal: child.signalCode});
  return new Promise((resolvePromise, reject) => {
    const timer = setTimeout(() => reject(new Error(`process ${child.pid} did not exit`)), timeout);
    child.once("exit", (code, signal) => { clearTimeout(timer); resolvePromise({code, signal}); });
  });
}

class Cdp {
  constructor(socket) {
    this.socket = socket;
    this.nextId = 1;
    this.pending = new Map();
    this.listeners = new Map();
    socket.addEventListener("message", event => {
      const message = JSON.parse(event.data);
      if (message.id) {
        const pending = this.pending.get(message.id);
        if (!pending) return;
        this.pending.delete(message.id);
        if (message.error) pending.reject(new Error(`${pending.method}: ${message.error.message}`));
        else pending.resolve(message.result);
        return;
      }
      for (const listener of this.listeners.get(message.method) || []) listener(message.params);
    });
  }

  send(method, params = {}, sessionId = undefined) {
    const id = this.nextId++;
    return new Promise((resolvePromise, reject) => {
      this.pending.set(id, {resolve: resolvePromise, reject, method});
      this.socket.send(JSON.stringify({id, method, params, ...(sessionId ? {sessionId} : {})}));
    });
  }

  on(method, listener) {
    this.listeners.set(method, [...(this.listeners.get(method) || []), listener]);
  }
}

async function launchBrowser(executable, profile, width, height) {
  const child = spawn(executable, [
    "--headless=new", "--remote-debugging-address=127.0.0.1", "--remote-debugging-port=0",
    `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check",
    "--disable-background-networking", "--disable-component-update", "--disable-default-apps",
    "--disable-sync", "--metrics-recording-only", "--no-pings",
    "--host-resolver-rules=MAP * 0.0.0.0, EXCLUDE 127.0.0.1, EXCLUDE localhost",
    "about:blank",
  ], {stdio: ["ignore", "ignore", "pipe"]});
  let stderr = "";
  const websocketUrl = await new Promise((resolvePromise, reject) => {
    const timer = setTimeout(() => reject(new Error(`Chromium did not expose DevTools: ${stderr}`)), 10000);
    child.stderr.on("data", chunk => {
      stderr += chunk.toString();
      const match = /DevTools listening on (ws:\/\/[^\s]+)/.exec(stderr);
      if (match) { clearTimeout(timer); resolvePromise(match[1]); }
    });
    child.once("exit", code => { clearTimeout(timer); reject(new Error(`Chromium exited before DevTools: ${code}: ${stderr}`)); });
  });
  const socket = new WebSocket(websocketUrl);
  await new Promise((resolvePromise, reject) => {
    const timer = setTimeout(() => reject(new Error("DevTools WebSocket did not open")), 5000);
    socket.addEventListener("open", () => { clearTimeout(timer); resolvePromise(); }, {once: true});
    socket.addEventListener("error", () => { clearTimeout(timer); reject(new Error("DevTools WebSocket failed")); }, {once: true});
  });
  const cdp = new Cdp(socket);
  const version = await cdp.send("Browser.getVersion");
  const {targetId} = await cdp.send("Target.createTarget", {url: "about:blank"});
  const {sessionId} = await cdp.send("Target.attachToTarget", {targetId, flatten: true});
  await Promise.all([
    cdp.send("Page.enable", {}, sessionId),
    cdp.send("Runtime.enable", {}, sessionId),
    cdp.send("Network.enable", {}, sessionId),
    cdp.send("Emulation.setDeviceMetricsOverride", {width, height, deviceScaleFactor: 1, mobile: false}, sessionId),
    cdp.send("Emulation.setEmulatedMedia", {features: [{name: "prefers-reduced-motion", value: "reduce"}]}, sessionId),
  ]);
  return {cdp, sessionId, child, socket, version, executable};
}

async function evaluate(browser, expression) {
  const result = await browser.cdp.send("Runtime.evaluate", {expression, awaitPromise: true, returnByValue: true}, browser.sessionId);
  if (result.exceptionDetails) {
    const detail = result.exceptionDetails.exception?.description || result.exceptionDetails.exception?.value || result.exceptionDetails.text;
    throw new Error(`browser evaluation failed: ${detail}`);
  }
  return result.result.value;
}

async function waitFor(browser, expression, message, timeout = 8000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (await evaluate(browser, expression)) return;
    await sleep(40);
  }
  throw new Error(`timed out: ${message}`);
}

async function press(browser, key, code, virtualKeyCode) {
  const params = {key, code, windowsVirtualKeyCode: virtualKeyCode, nativeVirtualKeyCode: virtualKeyCode};
  const text = key === "Enter" ? {text: "\r", unmodifiedText: "\r"} : {};
  await browser.cdp.send("Input.dispatchKeyEvent", {type: "keyDown", ...params, ...text}, browser.sessionId);
  await browser.cdp.send("Input.dispatchKeyEvent", {type: "keyUp", ...params}, browser.sessionId);
}

async function screenshot(browser, path) {
  // Capture from the top at the full viewport width, so fixed elements and the
  // right-hand margin appear where a person sees them.
  const width = await evaluate(browser, "(window.scrollTo(0, 0), window.innerWidth)");
  const metrics = await browser.cdp.send("Page.getLayoutMetrics", {}, browser.sessionId);
  const result = await browser.cdp.send("Page.captureScreenshot", {
    format: "png", captureBeyondViewport: true,
    clip: {x: 0, y: 0, width, height: metrics.cssContentSize.height, scale: 1},
  }, browser.sessionId);
  await writeFile(path, Buffer.from(result.data, "base64"));
}

// A real pointer click at the control's centre: proves it is reachable and not covered.
async function clickSelector(browser, selector) {
  const point = await evaluate(browser, `(() => {
    const item = document.querySelector(${JSON.stringify(selector)});
    if (!item) return null;
    item.scrollIntoView({block: 'center'});
    const box = item.getBoundingClientRect();
    const x = box.left + box.width / 2, y = box.top + box.height / 2;
    const hit = document.elementFromPoint(x, y);
    return {x, y, hit: hit === item || item.contains(hit), disabled: item.disabled === true};
  })()`);
  assert.ok(point, `no element for ${selector}`);
  assert.equal(point.hit, true, `${selector} is covered by another element`);
  assert.equal(point.disabled, false, `${selector} is disabled`);
  for (const type of ["mousePressed", "mouseReleased"]) {
    await browser.cdp.send("Input.dispatchMouseEvent", {type, x: point.x, y: point.y, button: "left", clickCount: 1}, browser.sessionId);
  }
}

const actionSelector = (id, action) => `.work-row[data-item-id="${id}"] [data-work-action="${action}"]`;

function seed(projectDir, id, event, data = {}, hoursAgo = 1, actor = "design") {
  execFileSync("python3", [
    "agents/lib/work-items.py", "append", "--project", projectDir, "--id", id, "--event", event,
    "--actor", actor, "--data", JSON.stringify(data), "--ts", new Date(Date.now() - hoursAgo * 3600 * 1000).toISOString().replace(/\.\d+Z$/, "Z"),
  ], {cwd: root});
}

async function jsonLines(path) {
  try {
    return (await readFile(path, "utf8")).split("\n").filter(Boolean).map(line => JSON.parse(line));
  } catch (error) {
    if (error.code === "ENOENT") return [];
    throw error;
  }
}

const HOSTILE_TITLE = "<img src=x onerror=\"window.__workXss=1\">Rotate the deploy key";
const IDS = {
  stale: "mentat:alpha:aaaaaaaa", approve: "mentat:alpha:aaaaaaab", ticketed: "mentat:alpha:aaaaaaac",
  failed: "mentat:alpha:aaaaaaad", shipped: "mentat:alpha:aaaaaaae",
  hostile: "mentat:beta:bbbbbbbb", building: "mentat:beta:bbbbbbbc", deny: "mentat:beta:bbbbbbbd",
};

function ticket(projectDir, folder, name, id, status) {
  const directory = join(projectDir, "docs", "tickets", folder);
  mkdirSync(directory, {recursive: true});
  writeFileSync(join(directory, name), `# ${name}\n\n- **Status**: ${status}\n- **Item**: \`${id}\`\n`);
}

function seedFleet(fleet) {
  const alpha = join(fleet, "alpha");
  const beta = join(fleet, "beta");
  for (const project of [alpha, beta]) {
    mkdirSync(join(project, ".agents"), {recursive: true});
    writeFileSync(join(project, ".agents", "config.toml"), "[build]\nticket_mode = true\n");
  }
  ticket(alpha, "pending", "cache-fleet-snapshot.md", IDS.ticketed, "Ready");
  ticket(alpha, "pending", "incident-scan-cadence.md", IDS.failed, "Ready");
  ticket(alpha, "complete", "work-ledger-docs.md", IDS.shipped, "Complete");
  ticket(beta, "pending", "split-on-call-scan.md", IDS.building, "Ready");
  seed(alpha, IDS.stale, "proposed", {title: "Tighten the retry budget for flaky deploys", severity: "high"}, 120);
  seed(alpha, IDS.approve, "proposed", {title: "Add a dry-run flag to the release battery"}, 5);
  seed(alpha, IDS.ticketed, "proposed", {title: "Cache the fleet snapshot between ticks"}, 60);
  seed(alpha, IDS.ticketed, "approved", {}, 50, "owner");
  seed(alpha, IDS.ticketed, "ticketed", {path: "docs/tickets/pending/cache-fleet-snapshot.md", status: "Ready"}, 20, "design");
  seed(alpha, IDS.failed, "proposed", {title: "Move the incident scan to a five minute cadence"}, 90);
  seed(alpha, IDS.failed, "approved", {}, 80, "owner");
  seed(alpha, IDS.failed, "ticketed", {path: "docs/tickets/pending/incident-scan-cadence.md", status: "Ready"}, 70);
  seed(alpha, IDS.failed, "failed", {reason: "The release battery failed twice on main"}, 6, "build");
  seed(alpha, IDS.shipped, "proposed", {title: "Document the work ledger events"}, 200);
  seed(alpha, IDS.shipped, "approved", {}, 190, "owner");
  seed(alpha, IDS.shipped, "ticketed", {path: "docs/tickets/complete/work-ledger-docs.md", status: "Complete"}, 180);
  seed(alpha, IDS.shipped, "shipped", {commit: "abc1234", path: "docs/tickets/complete/work-ledger-docs.md"}, 100, "build");
  seed(beta, IDS.hostile, "proposed", {title: HOSTILE_TITLE}, 3);
  seed(beta, IDS.building, "proposed", {title: "Split the on-call scan from the mitigation step"}, 40);
  seed(beta, IDS.building, "approved", {}, 30, "owner");
  seed(beta, IDS.building, "ticketed", {path: "docs/tickets/pending/split-on-call-scan.md", status: "Ready"}, 20);
  seed(beta, IDS.building, "build_started", {run: "run-1", trigger: "nightly"}, 1, "build");
  seed(beta, IDS.deny, "proposed", {title: "Rewrite the docs refresh as a single pass"}, 2);
  return {alpha, beta};
}

async function startServer(work, name, extraArgs, env = {}) {
  const portFile = join(work, `port-${name}`);
  const child = spawn("python3", ["dashboard/server.py", "--events-dir", join(work, "events"), "--host", "127.0.0.1", "--port", "0", "--port-file", portFile, ...extraArgs], {
    cwd: root, stdio: ["ignore", "pipe", "pipe"], env: {...process.env, ...env},
  });
  let log = "";
  child.stdout.on("data", chunk => { log += chunk.toString(); });
  child.stderr.on("data", chunk => { log += chunk.toString(); });
  const deadline = Date.now() + 10000;
  while (Date.now() < deadline) {
    if (child.exitCode !== null) throw new Error(`server exited before writing its port: ${child.exitCode}\n${log}`);
    try {
      const value = (await readFile(portFile, "utf8")).trim();
      if (value) return {child, origin: `http://127.0.0.1:${value}`, log: () => log};
    } catch {}
    await sleep(50);
  }
  child.kill("SIGTERM");
  throw new Error("server did not write its port within 10 seconds");
}

async function stopServer(server) {
  if (server.child.exitCode === null && server.child.signalCode === null) server.child.kill("SIGTERM");
  return waitForExit(server.child);
}

const LAYOUT = `(() => {
  const panel = document.getElementById('mode-work');
  const visible = item => !item.closest('[hidden]') && item.getClientRects().length > 0;
  const buttons = [...panel.querySelectorAll('button, summary, input')].filter(visible);
  const tab = document.getElementById('tab-work').getBoundingClientRect();
  return {
    overflow: document.documentElement.scrollWidth - window.innerWidth,
    panelOverflow: panel.scrollWidth - panel.clientWidth,
    small: buttons.map(item => [item.textContent.trim() || item.id, Math.round(item.getBoundingClientRect().height)]).filter(([, height]) => height < 44),
    outside: [...panel.querySelectorAll('.work-row, .work-row *')].filter(visible).filter(item => {
      const box = item.getBoundingClientRect();
      return box.right > window.innerWidth + 0.5 || box.left < -0.5;
    }).length,
    tabInView: tab.left >= 0 && tab.right <= window.innerWidth + 0.5 && tab.height >= 44,
  };
})()`;

const BOARD = `(() => {
  const rows = key => [...document.querySelectorAll('#work-' + key + '-list > .work-row')].map(row => ({
    id: row.dataset.itemId,
    state: row.dataset.workState,
    title: row.querySelector('.work-title').textContent,
    project: row.querySelector('.work-project').textContent,
    badge: row.querySelector('.work-state').textContent,
    age: row.querySelector('.work-age').textContent,
    flags: [...row.querySelectorAll('.work-flag, .work-tag')].map(item => item.textContent),
    reason: row.querySelector('.work-reason')?.textContent ?? null,
    ticket: row.querySelector('.work-ticket')?.textContent ?? null,
    actions: [...row.querySelectorAll('[data-work-action]')].map(item => item.textContent),
    error: row.querySelector('.work-error')?.textContent ?? null,
  }));
  return {
    needs: rows('needs'), crew: rows('crew'), closed: rows('closed'),
    counts: ['needs', 'crew', 'closed'].map(key => document.getElementById('work-' + key + '-count').textContent),
    closedOpen: document.getElementById('work-closed-group').open,
    tabCount: document.getElementById('work-tab-count').hidden ? null : document.getElementById('work-tab-count').textContent,
    flash: document.getElementById('work-flash').hidden ? null : [document.getElementById('work-flash').dataset.kind, document.querySelector('#work-flash p').textContent, [...document.querySelectorAll('#work-flash button')].map(item => item.textContent)],
    note: document.getElementById('work-actions-note').hidden ? null : document.getElementById('work-actions-note').textContent,
    summary: document.getElementById('work-summary').textContent,
    sessions: document.getElementById('work-sessions').hidden ? null : [...document.querySelectorAll('#work-session-list > li')].map(item => [...item.children].map(child => child.textContent)),
    actionButtons: document.querySelectorAll('[data-work-action]').length,
  };
})()`;

async function main() {
  const options = parseArgs(process.argv.slice(2));
  const size = `${options.width}x${options.height}`;
  const shots = resolve(options.screenshotDir);
  await mkdir(shots, {recursive: true});
  const work = await mkdtemp(join(tmpdir(), "shipyard-dashboard-work-"));
  const fleet = join(work, "fleet");
  await mkdir(join(work, "events"));
  await mkdir(fleet);
  const {alpha, beta} = seedFleet(fleet);
  const decisions = project => jsonLines(join(project, "data", "decisions.jsonl"));
  const ledger = project => jsonLines(join(project, "data", "work-items.jsonl"));
  const sessionsCmd = "printf 'helm\\tbusy\\t/srv/alpha\\tbuilding a ticket\\nscout\\tidle\\t/srv/beta\\t\\n'";

  let assertions = 0;
  const verify = {
    equal(actual, expected, message) { assertions += 1; assert.equal(actual, expected, message); },
    deepEqual(actual, expected, message) { assertions += 1; assert.deepEqual(actual, expected, message); },
    ok(value, message) { assertions += 1; assert.ok(value, message); },
    match(value, pattern, message) { assertions += 1; assert.match(value, pattern, message); },
  };
  const pageErrors = [];
  const consoleErrors = [];
  const origins = new Set();
  const servers = [];
  const pausedPosts = [];
  let holdPosts = false;
  let browser = null;
  let success = false;
  const screenshots = [];

  const openWork = async origin => {
    await browser.cdp.send("Page.navigate", {url: origin}, browser.sessionId);
    await waitFor(browser, "document.getElementById('brief-takeaway') && document.getElementById('loading-state').hidden", "operator view");
  };
  const board = () => evaluate(browser, BOARD);
  const rowIn = (id, key) => `[...document.querySelectorAll('#work-${key}-list > .work-row')].some(row => row.dataset.itemId === ${JSON.stringify(id)})`;
  const idle = "[...document.querySelectorAll('[data-work-action]')].every(item => !item.disabled)";
  const shoot = async name => {
    const path = join(shots, `${name}-${size}.png`);
    await screenshot(browser, path);
    screenshots.push(path);
  };

  try {
    browser = await launchBrowser(await chromiumExecutable(), join(work, "profile"), options.width, options.height);
    browser.cdp.on("Runtime.exceptionThrown", params => pageErrors.push(params.exceptionDetails.exception?.description || params.exceptionDetails.text));
    browser.cdp.on("Runtime.consoleAPICalled", params => {
      if (params.type === "error") consoleErrors.push(params.args.map(arg => arg.value ?? arg.description ?? "console error").join(" "));
    });
    browser.cdp.on("Network.requestWillBeSent", params => {
      if (/^https?:/.test(params.request.url)) origins.add(new URL(params.request.url).origin);
    });
    browser.cdp.on("Fetch.requestPaused", params => {
      if (holdPosts) pausedPosts.push(params);
      else browser.cdp.send("Fetch.continueRequest", {requestId: params.requestId}, browser.sessionId).catch(error => pageErrors.push(error.message));
    });
    await browser.cdp.send("Fetch.enable", {patterns: [{urlPattern: "*/api/decision"}]}, browser.sessionId);

    // ---- 1. Actions on. ----
    const live = await startServer(work, "on", ["--work-root", fleet, "--actions"], {QUARTET_SESSIONS_CMD: sessionsCmd});
    servers.push(live);
    await openWork(live.origin);
    await waitFor(browser, "document.getElementById('tab-work')", "Work tab");
    verify.deepEqual(await evaluate(browser, "[...document.querySelectorAll('[role=tablist] [role=tab]')].map(item => item.dataset.mode)"),
      ["outcomes", "crew", "evidence", "story", "work"], "Work is not the fifth tab");
    verify.deepEqual(await evaluate(browser, "(() => { const tab = document.getElementById('tab-work'); return [tab.getAttribute('aria-selected'), tab.getAttribute('aria-controls'), tab.tabIndex, document.getElementById('mode-work').getAttribute('aria-labelledby'), document.getElementById('mode-work').hidden]; })()"),
      ["false", "mode-work", -1, "tab-work", true], "Work tab does not follow the tab pattern before selection");

    await evaluate(browser, "document.getElementById('tab-outcomes').focus()");
    await press(browser, "End", "End", 35);
    verify.deepEqual(await evaluate(browser, "[document.activeElement.id, document.querySelector('[role=tab][aria-selected=true]').id, document.getElementById('mode-work').hidden, document.getElementById('mode-story').hidden, document.getElementById('tab-work').tabIndex]"),
      ["tab-work", "tab-work", false, true, 0], "End did not select the Work tab");
    await press(browser, "ArrowRight", "ArrowRight", 39);
    verify.equal(await evaluate(browser, "document.querySelector('[role=tab][aria-selected=true]').id"), "tab-outcomes", "ArrowRight did not wrap from Work to Outcomes");
    await press(browser, "ArrowLeft", "ArrowLeft", 37);
    verify.equal(await evaluate(browser, "document.querySelector('[role=tab][aria-selected=true]').id"), "tab-work", "ArrowLeft did not wrap to Work");
    await waitFor(browser, "document.querySelectorAll('#work-needs-list > .work-row').length === 5", "needs-you rows");
    await waitFor(browser, "!document.getElementById('work-sessions').hidden", "live sessions strip");

    let view = await board();
    verify.deepEqual(view.counts, ["5", "2", "1"], "group counts");
    verify.equal(view.tabCount, "5", "tab count");
    verify.equal(view.summary, "5 need you · 2 with the crew · 1 closed", "summary line");
    verify.equal(view.note, null, "actions-off note shown while actions are on");
    verify.equal(view.closedOpen, false, "Closed group is not collapsed");
    verify.deepEqual(view.needs.map(row => [row.id, row.state]).sort(), [
      [IDS.stale, "proposed"], [IDS.approve, "proposed"], [IDS.failed, "failed"], [IDS.hostile, "proposed"], [IDS.deny, "proposed"],
    ].sort(), "Needs you membership");
    verify.deepEqual(view.crew.map(row => [row.id, row.state]).sort(), [[IDS.ticketed, "ticketed"], [IDS.building, "building"]].sort(), "With the crew membership");
    verify.deepEqual(view.closed.map(row => [row.id, row.state]), [[IDS.shipped, "shipped"]], "Closed membership");
    const byId = rows => Object.fromEntries(rows.map(row => [row.id, row]));
    const needs = byId(view.needs);
    const crew = byId(view.crew);
    verify.deepEqual([needs[IDS.stale].title, needs[IDS.stale].project, needs[IDS.stale].badge, needs[IDS.stale].age, needs[IDS.stale].flags],
      ["Tighten the retry budget for flaky deploys", "alpha", "proposed", "5d", ["Stuck"]], "stale proposal row fields");
    verify.deepEqual([needs[IDS.failed].reason, needs[IDS.failed].ticket, needs[IDS.failed].age],
      ["The release battery failed twice on main", "docs/tickets/pending/incident-scan-cadence.md", "6h"], "failed row reason, ticket and age");
    verify.deepEqual(needs[IDS.approve].actions, ["Approve", "Approve and build", "Deny"], "proposed actions");
    verify.deepEqual(needs[IDS.failed].actions, ["Build now", "Reopen", "Drop"], "failed actions");
    verify.deepEqual(crew[IDS.ticketed].actions, ["Build now", "Drop"], "ticketed actions");
    verify.deepEqual(crew[IDS.building].actions, [], "a building item offers no action");
    verify.deepEqual(view.closed[0].actions, ["Reopen"], "shipped actions");
    verify.deepEqual(view.sessions, [["helm", "busy", "alpha"], ["scout", "idle", "beta"]], "live sessions strip");
    verify.equal(needs[IDS.hostile].title, HOSTILE_TITLE, "hostile title was not shown as text");
    verify.deepEqual(await evaluate(browser, "[document.querySelectorAll('#mode-work img, #mode-work script').length, window.__workXss === undefined, document.querySelectorAll('#mode-work form').length, document.querySelectorAll('#mode-work [style]').length]"),
      [0, true, 0, 0], "hostile markup became live, or a form or inline style appeared");

    let layout = await evaluate(browser, LAYOUT);
    verify.ok(layout.overflow <= 0, `horizontal overflow ${layout.overflow}px`);
    verify.equal(layout.outside, 0, "row content extends past the viewport");
    verify.deepEqual(layout.small, [], "controls under 44px tall");
    verify.equal(layout.tabInView, true, "Work tab is not fully inside the viewport");
    verify.deepEqual(await evaluate(browser, "[matchMedia('(prefers-reduced-motion: reduce)').matches, [...document.querySelectorAll('#mode-work *')].filter(item => { const style = getComputedStyle(item); return style.animationName !== 'none' || parseFloat(style.transitionDuration) > 0.00001; }).length]"),
      [true, 0], "the Work panel moves under reduced motion");

    // Keyboard reaches an action and shows focus.
    await evaluate(browser, `document.querySelector(${JSON.stringify(actionSelector(IDS.approve, "approve"))}).scrollIntoView({block: 'center'}); document.getElementById('mode-work').focus()`);
    await press(browser, "Tab", "Tab", 9);
    const focused = await evaluate(browser, "(() => { const item = document.activeElement; const style = getComputedStyle(item); return [item.dataset.workAction !== undefined, style.outlineStyle, style.outlineWidth, item.matches(':focus-visible')]; })()");
    verify.deepEqual(focused, [true, "solid", "3px", true], "first Tab stop in the panel is not a visibly focused action");
    await shoot("work-actions-on");

    // ---- Approve: held mid-flight to prove the in-progress state. ----
    holdPosts = true;
    await clickSelector(browser, actionSelector(IDS.approve, "approve"));
    await waitFor(browser, "document.querySelector('[data-work-action]').disabled", "in-flight disabled state");
    const deadline = Date.now() + 5000;
    while (pausedPosts.length === 0 && Date.now() < deadline) await sleep(20);
    verify.equal(pausedPosts.length, 1, "approve did not send exactly one request");
    const sent = pausedPosts[0].request;
    const header = name => Object.entries(sent.headers).find(([key]) => key.toLowerCase() === name)?.[1];
    verify.deepEqual([sent.method, new URL(sent.url).pathname, header("content-type"), JSON.parse(sent.postData)],
      ["POST", "/api/decision", "application/json", {id: IDS.approve, decision: "approve"}], "approve request shape");
    verify.match(header("x-shipyard-token") || "", /^[A-Za-z0-9_-]{20,}$/, "approve request carried no token");
    verify.deepEqual(await evaluate(browser, `[[...document.querySelectorAll('[data-work-action]')].every(item => item.disabled), document.querySelector(${JSON.stringify(actionSelector(IDS.approve, "approve"))}).textContent]`),
      [true, "Working…"], "controls stay enabled while a request is in flight");
    verify.deepEqual(await decisions(alpha), [], "a decision was written before the request was released");
    holdPosts = false;
    for (const params of pausedPosts.splice(0)) await browser.cdp.send("Fetch.continueRequest", {requestId: params.requestId}, browser.sessionId);
    await waitFor(browser, rowIn(IDS.approve, "crew"), "approved row moved to With the crew");
    await waitFor(browser, idle, "controls re-enabled after approve");
    let lines = await decisions(alpha);
    verify.equal(lines.length, 1, "alpha decisions.jsonl line count after approve");
    verify.deepEqual([lines[0].proposal_id, lines[0].decision, "build" in lines[0]], [IDS.approve, "approve", false], "approve decision line");
    verify.ok((await ledger(alpha)).some(row => row.id === IDS.approve && row.event === "approved" && row.actor === "owner"), "approve ledger event");
    view = await board();
    verify.deepEqual(view.counts, ["4", "3", "1"], "counts after approve");
    verify.deepEqual(view.flash, ["done", "Approved: Add a dry-run flag to the release battery", []], "approve confirmation");
    verify.deepEqual(byId(view.crew)[IDS.approve].actions, ["Drop"], "approved row actions");
    verify.equal(await evaluate(browser, "document.getElementById('mode-work').contains(document.activeElement)"), true, "focus left the Work panel after approve");

    // ---- Approve and build. ----
    await clickSelector(browser, actionSelector(IDS.hostile, "approve_build"));
    await waitFor(browser, rowIn(IDS.hostile, "crew"), "approve-and-build row moved");
    await waitFor(browser, idle, "controls re-enabled after approve and build");
    lines = await decisions(beta);
    verify.deepEqual([lines.length, lines[0].proposal_id, lines[0].decision, lines[0].build], [1, IDS.hostile, "approve", "now"], "approve-and-build decision line");
    verify.deepEqual(byId((await board()).crew)[IDS.hostile].flags, ["Build requested"], "build request is not shown on the row");

    // ---- Deny with an inline, optional reason. ----
    await clickSelector(browser, actionSelector(IDS.deny, "deny"));
    await waitFor(browser, "document.activeElement.id === 'work-deny-reason'", "deny reason input focused");
    verify.deepEqual(await evaluate(browser, `[...document.querySelectorAll('.work-row[data-item-id="${IDS.deny}"] [data-work-action]')].map(item => item.textContent)`), ["Deny proposal", "Cancel"], "deny confirmation controls");
    verify.deepEqual(await decisions(beta).then(rows => rows.length), 1, "opening the reason field wrote a decision");
    await press(browser, "Escape", "Escape", 27);
    verify.deepEqual(await evaluate(browser, `[document.getElementById('work-deny-reason'), document.activeElement.dataset.workAction, document.activeElement.dataset.itemId]`), [null, "approve", IDS.deny], "Escape did not close the reason field and return focus");
    await clickSelector(browser, actionSelector(IDS.deny, "deny"));
    await waitFor(browser, "document.activeElement.id === 'work-deny-reason'", "deny reason input focused again");
    layout = await evaluate(browser, LAYOUT);
    verify.deepEqual([layout.overflow <= 0, layout.small, layout.outside], [true, [], 0], "deny reason field breaks the layout");
    await shoot("work-deny-reason");
    await browser.cdp.send("Input.insertText", {text: "Out of scope for this quarter"}, browser.sessionId);
    await press(browser, "Enter", "Enter", 13);
    await waitFor(browser, `document.getElementById('work-closed-count').textContent === '2'`, "denied row closed");
    await waitFor(browser, idle, "controls re-enabled after deny");
    lines = await decisions(beta);
    verify.deepEqual([lines.length, lines[1].proposal_id, lines[1].decision, lines[1].reason], [2, IDS.deny, "deny", "Out of scope for this quarter"], "deny decision line");
    view = await board();
    verify.deepEqual(byId(view.closed)[IDS.deny].state, "denied", "denied row state");
    verify.deepEqual(byId(view.closed)[IDS.deny].actions, [], "a denied item offers no action");

    // ---- Build now. ----
    await clickSelector(browser, actionSelector(IDS.ticketed, "build_now"));
    await waitFor(browser, `[...document.querySelectorAll('.work-row[data-item-id="${IDS.ticketed}"] .work-tag')].some(item => item.textContent === 'Build requested')`, "build request shown");
    await waitFor(browser, idle, "controls re-enabled after build now");
    verify.ok((await ledger(alpha)).some(row => row.id === IDS.ticketed && row.event === "build_requested" && row.actor === "owner"), "build_requested ledger event");
    verify.deepEqual(byId((await board()).crew)[IDS.ticketed].actions, ["Drop"], "Build now is still offered after it was requested");

    // ---- Drop (confirm), then Undo. ----
    await clickSelector(browser, actionSelector(IDS.ticketed, "drop"));
    await waitFor(browser, `document.querySelector(${JSON.stringify(actionSelector(IDS.ticketed, "drop_confirm"))})`, "drop confirmation");
    verify.equal((await ledger(alpha)).some(row => row.id === IDS.ticketed && row.event === "superseded"), false, "Drop wrote before it was confirmed");
    await clickSelector(browser, actionSelector(IDS.ticketed, "cancel"));
    verify.deepEqual(await evaluate(browser, `[...document.querySelectorAll('.work-row[data-item-id="${IDS.ticketed}"] [data-work-action]')].map(item => item.textContent)`), ["Drop"], "Keep did not restore the row's actions");
    await clickSelector(browser, actionSelector(IDS.ticketed, "drop"));
    await waitFor(browser, `document.querySelector(${JSON.stringify(actionSelector(IDS.ticketed, "drop_confirm"))})`, "drop confirmation again");
    await clickSelector(browser, actionSelector(IDS.ticketed, "drop_confirm"));
    await waitFor(browser, "document.querySelector('#work-flash [data-work-action=undo]:not(:disabled)')", "Undo offered after drop");
    view = await board();
    verify.deepEqual(view.flash, ["done", "Dropped: Cache the fleet snapshot between ticks", ["Undo"]], "drop confirmation with Undo");
    verify.equal(view.crew.some(row => row.id === IDS.ticketed), false, "dropped row is still with the crew");
    verify.equal(view.counts[2], "3", "closed count after drop");
    verify.equal(await evaluate(browser, "document.activeElement.dataset.workAction"), "undo", "focus did not move to Undo");
    verify.deepEqual((await ledger(alpha)).filter(row => row.id === IDS.ticketed).at(-1).event, "superseded", "drop ledger event");
    layout = await evaluate(browser, LAYOUT);
    verify.deepEqual([layout.overflow <= 0, layout.small], [true, []], "Undo notice breaks the layout");
    await shoot("work-dropped-undo");
    await clickSelector(browser, "#work-flash [data-work-action=undo]");
    await waitFor(browser, rowIn(IDS.ticketed, "crew"), "Undo restored the row");
    await waitFor(browser, idle, "controls re-enabled after undo");
    view = await board();
    verify.deepEqual([byId(view.crew)[IDS.ticketed].state, view.flash, view.counts[2]], ["ticketed", ["done", "Restored: Cache the fleet snapshot between ticks", []], "2"], "state after Undo");
    verify.deepEqual((await ledger(alpha)).filter(row => row.id === IDS.ticketed).at(-1).event, "reopened", "undo ledger event");

    // ---- Reopen a closed item from the opened Closed group. ----
    await clickSelector(browser, "#work-closed-group > summary");
    await waitFor(browser, "document.getElementById('work-closed-group').open", "Closed group opened");
    // Opening it draws the rows once more. A click that began on an old row would be lost.
    await evaluate(browser, "new Promise(done => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(done))))");
    await clickSelector(browser, actionSelector(IDS.shipped, "reopen"));
    await waitFor(browser, rowIn(IDS.shipped, "needs"), "reopened row moved");
    await waitFor(browser, idle, "controls re-enabled after reopen");
    verify.deepEqual((await ledger(alpha)).filter(row => row.id === IDS.shipped && row.actor === "owner").at(-1).event, "reopened", "reopen ledger event");
    verify.match(byId((await board()).needs)[IDS.shipped].reason, /^Its ticket is in complete\/, but the trunk has no commit that moved it there since the item was reopened\./, "a reopened item does not say what it waits for");
    verify.deepEqual(byId((await board()).needs)[IDS.shipped].actions, ["Drop"], "Build now is offered though it can only be refused");

    // ---- A refusal: the item was decided elsewhere while this board was open. ----
    execFileSync("python3", ["agents/lib/work-items.py", "decide", "--root", fleet, "--id", IDS.stale, "--decision", "deny", "--reason", "decided elsewhere"], {cwd: root});
    const before = await decisions(alpha);
    await evaluate(browser, "document.getElementById('work-closed-group').open = false");
    await clickSelector(browser, actionSelector(IDS.stale, "approve"));
    await waitFor(browser, "document.getElementById('work-flash').dataset.kind === 'error' && !document.getElementById('work-flash').hidden", "refusal shown inline");
    view = await board();
    verify.deepEqual(view.flash, ["error", "This item is already denied; only a proposed item can be decided. Nothing was changed.", []], "refusal message");
    verify.equal(view.needs.some(row => row.id === IDS.stale), false, "refused row was not refreshed out of Needs you");
    verify.deepEqual(await decisions(alpha), before, "a refused approve wrote a decision");
    await clickSelector(browser, "#work-closed-group > summary");
    await waitFor(browser, `document.querySelector('.work-row[data-item-id="${IDS.stale}"] .work-error')`, "refusal shown on its row once visible");
    await waitFor(browser, "document.getElementById('work-flash').hidden", "refusal notice withdrawn once its row is visible");
    verify.deepEqual(await evaluate(browser, `(() => { const item = document.querySelector('.work-row[data-item-id="${IDS.stale}"] .work-error'); return [item.getAttribute('role'), item.textContent]; })()`),
      ["alert", "This item is already denied; only a proposed item can be decided. Nothing was changed."], "row error is not announced next to its row");
    verify.equal((await board()).summary, "2 need you · 4 with the crew · 2 closed", "summary after all actions");
    layout = await evaluate(browser, LAYOUT);
    verify.deepEqual([layout.overflow <= 0, layout.small, layout.outside], [true, [], 0], "final board breaks the layout");
    await shoot("work-after-actions");
    verify.deepEqual(pageErrors, [], `page errors with actions on: ${pageErrors.join(" | ")}`);
    verify.deepEqual(consoleErrors, [], `console errors with actions on: ${consoleErrors.join(" | ")}`);
    await stopServer(live);

    // ---- 2. Actions off: same fleet, read-only board. ----
    const readOnly = await startServer(work, "off", ["--work-root", fleet]);
    servers.push(readOnly);
    await openWork(readOnly.origin);
    await waitFor(browser, "document.getElementById('tab-work')", "Work tab with actions off");
    await clickSelector(browser, "#tab-work");
    await waitFor(browser, "document.querySelectorAll('#work-needs-list > .work-row, #work-crew-list > .work-row').length > 0", "read-only rows");
    view = await board();
    verify.equal(view.actionButtons, 0, "action buttons exist while actions are off");
    verify.equal(await evaluate(browser, "document.querySelectorAll('#mode-work button, #mode-work input').length"), 0, "controls exist in the read-only board");
    verify.match(view.note || "", /^Actions are off, so this board is read-only\. Start the dashboard with --actions /, "read-only explanation");
    verify.deepEqual(view.counts, ["2", "4", "2"], "read-only counts reflect the same fleet");
    verify.equal(view.sessions, null, "sessions strip shown without a configured command");
    verify.deepEqual(await evaluate(browser, "fetch('/api/session').then(response => response.json()).then(body => [body.actions, body.token, body.work])"), [false, null, true], "session with actions off");
    verify.equal(await evaluate(browser, `fetch('/api/decision', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify({id: ${JSON.stringify(IDS.failed)}, decision: 'approve'})}).then(response => response.status)`), 405, "write was not refused with actions off");
    layout = await evaluate(browser, LAYOUT);
    verify.deepEqual([layout.overflow <= 0, layout.outside, layout.tabInView], [true, 0, true], "read-only board breaks the layout");
    await shoot("work-actions-off");
    verify.deepEqual(pageErrors, [], `page errors with actions off: ${pageErrors.join(" | ")}`);
    await stopServer(readOnly);

    // ---- 3. No work root: the dashboard is exactly the four-tab one. ----
    const plain = await startServer(work, "plain", []);
    servers.push(plain);
    await openWork(plain.origin);
    await waitFor(browser, "performance.getEntriesByType('resource').some(entry => entry.name.endsWith('/api/session') && entry.responseEnd > 0)", "session answer without a work root");
    await sleep(150);
    verify.deepEqual(await evaluate(browser, "[[...document.querySelectorAll('[role=tab]')].map(item => item.dataset.mode), document.getElementById('mode-work'), document.querySelector('.mode-tabs').className]"),
      [["outcomes", "crew", "evidence", "story"], null, "mode-tabs"], "Work tab appeared without a work root");
    await stopServer(plain);
    verify.deepEqual(pageErrors, [], `page errors: ${pageErrors.join(" | ")}`);
    verify.equal([...origins].every(origin => /^http:\/\/127\.0\.0\.1:\d+$/.test(origin)), true, `non-local request origin: ${[...origins].join(",")}`);
    success = true;

    console.log(`browser=${browser.version.product} executable=${browser.executable}`);
    console.log(`viewport=${size} groups=needs,crew,closed actions=approve,approve_build,deny,build_now,drop,undo,reopen refusal=409_inline`);
    console.log(`decisions_alpha=${JSON.stringify(await decisions(alpha))}`);
    console.log(`decisions_beta=${JSON.stringify(await decisions(beta))}`);
    console.log(`actions_off=no_controls,405 no_work_root=four_tabs overflow=${layout.overflow}px console_errors=${consoleErrors.length} page_errors=${pageErrors.length}`);
    for (const path of screenshots) console.log(`screenshot=${path}`);
  } finally {
    if (browser) {
      try { await browser.cdp.send("Browser.close"); } catch {}
      try { await waitForExit(browser.child); } catch { browser.child.kill("SIGKILL"); await waitForExit(browser.child); }
      browser.socket.close();
      await sleep(100);
    }
    for (const server of servers) await stopServer(server);
    const leftovers = processSet(work);
    await rm(work, {recursive: true, force: true});
    assert.deepEqual(leftovers, [], "browser or server processes survived cleanup");
    console.log(`cleanup=browser_closed,servers_stopped,temp_removed success=${success} assertions=${assertions}`);
  }
}

main().catch(error => {
  console.error(error.stack || error.message);
  process.exitCode = 1;
});
