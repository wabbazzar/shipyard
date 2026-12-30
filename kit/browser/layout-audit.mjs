#!/usr/bin/env node
// layout-audit.mjs: open an app's pages in a real browser at phone and desktop
// sizes and report broken layout. --help lists the settings and the rules.

import { mkdir } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';
import { RULES, emulateInsets, inspectLayout, launchBrowser } from './audit.mjs';

/** What the runner itself watches for while a page opens. */
const PAGE_RULES = {
  'page-error': 'a script on the page threw an error that nothing caught',
  'failed-request': 'the page, or a script, stylesheet, picture or font from the same site, did not load',
  redirect: 'the page sent the browser to another page',
};
const ALL_RULES = { ...RULES, ...PAGE_RULES };

const DEFAULTS = {
  base: '',
  routes: ['/'],
  sizes: ['320x568', '390x844', '1280x900'],
  themes: ['light', 'dark'],
  off: [],
  shots: '',
  states: [],
  setup: null,
  knownGaps: [],
  touchTarget: 0,
  lightPalette: [],
  timeout: 60,
};

const USAGE = `Open an app's pages in a real browser and report broken layout.

  node layout-audit.mjs --base http://127.0.0.1:4173 --routes /,/settings

  --base URL      where the app is already running (required)
  --routes LIST   pages to open, separated by commas (default /)
  --sizes LIST    window sizes (default ${DEFAULTS.sizes})
  --themes LIST   light, dark or both (default ${DEFAULTS.themes})
  --off LIST      rules to leave out
  --shots DIR     save a picture of every page view here
  --config FILE   a .mjs file that exports any of these settings and the ones below
  --project DIR   the project whose Playwright to use (default: this folder)

Only in the settings file, as \`export default { ... }\`:
  states        [{ name, route, prepare(page) }]: pages as they look after a click or with data
  setup         async context => {}: runs before each page opens, for a guest login or stored settings
  knownGaps     [{ rule, ticket, route, size, element }]: findings to accept until the ticket is done;
                route, size and element (a part of its description) are optional and narrow the entry
  touchTarget   44 turns on touch-target
  lightPalette  ["#fff", ...] turns on theme-leak
  timeout       seconds one page view may take (default ${DEFAULTS.timeout})

Exit 0: clean. 1: findings. 2: a bad call, or a page that could not be checked.
3: no browser. That is not a pass: at level 1 (gates) and above, treat it as a failure.

data-audit-allow="rule-a rule-b" on an element exempts it and everything inside it.
Where a finding names two elements, the mark counts on either.

Rules:
${Object.entries(ALL_RULES).map(([rule, meaning]) => `  ${rule.padEnd(17)} ${meaning}`).join('\n')}`;

class BadCall extends Error {}
const need = (condition, message) => { if (!condition) throw new BadCall(message); };

async function readSettings(argv) {
  const text = { type: 'string' };
  let flags;
  try {
    flags = parseArgs({ args: argv, options: { base: text, routes: text, sizes: text, themes: text, off: text, shots: text, config: text, project: text, help: { type: 'boolean', short: 'h' } } }).values;
  } catch (error) { throw new BadCall(error.message); }
  const { config: file, project = '.', help, ...given } = flags;
  if (help) return { help };

  let config = {};
  if (file) {
    try {
      config = (await import(pathToFileURL(resolve(file)).href)).default;
    } catch (error) { throw new BadCall(`cannot read ${file}: ${error.message}`); }
    need(config && typeof config === 'object', `${file} must have \`export default { ... }\``);
    for (const key of Object.keys(config)) need(key in DEFAULTS, `${file}: "${key}" is not a setting; use ${Object.keys(DEFAULTS).join(', ')}`);
  }
  for (const [key, value] of Object.entries(given)) if (Array.isArray(DEFAULTS[key])) given[key] = value.split(',').map(item => item.trim()).filter(Boolean);
  const narrowed = Boolean(given.routes || given.sizes || given.themes);
  const settings = { ...DEFAULTS, ...config, ...given, narrowed, project: resolve(project) };

  need(/^https?:\/\/./.test(settings.base), '--base must be the address the app is running at, like http://127.0.0.1:4173');
  for (const key of ['routes', 'sizes', 'themes', 'off', 'states', 'knownGaps', 'lightPalette']) need(Array.isArray(settings[key]), `${key} must be a list`);
  for (const state of settings.states) need(state.name && typeof state.prepare === 'function', 'every state needs a name, a route and a prepare(page) function');
  for (const route of [...settings.routes, ...settings.states.map(state => state.route)]) need(/^\//.test(route), `the route "${route}" must start with /`);
  for (const size of settings.sizes) need(/^\d+x\d+$/.test(size), `the size "${size}" must look like 390x844`);
  for (const theme of settings.themes) need(/^(light|dark)$/.test(theme), `the theme "${theme}" must be light or dark`);
  need(settings.timeout > 0, 'timeout must be a number of seconds');
  need(settings.routes.length + settings.states.length && settings.sizes.length && settings.themes.length, 'routes, sizes and themes must each name at least one');
  for (const rule of [...settings.off, ...settings.knownGaps.map(gap => gap.rule)]) need(rule in ALL_RULES, `"${rule}" is not a rule; --help lists them`);
  need(![...settings.off, ...settings.knownGaps.map(gap => gap.rule)].includes('redirect'), 'redirect cannot be switched off or accepted: a page that sends you elsewhere is never checked. List the page it goes to instead');
  for (const gap of settings.knownGaps) {
    need(gap.ticket, `the known gap for ${gap.rule} needs a ticket: where is the fix tracked?`);
    for (const key of Object.keys(gap)) need(['rule', 'ticket', 'route', 'size', 'element'].includes(key), `the known gap for ${gap.rule} has an unknown key "${key}"`);
  }
  return settings;
}

// iPhones longer than 2:1 have a notch and a home bar. Older ones and other windows have neither.
function insetsFor(width, height) {
  if (Math.min(width, height) >= 500) return null;
  if (height > width * 2) return { top: 47, bottom: 34 };
  return width > height * 2 ? { left: 47, right: 47, bottom: 21 } : null;
}

const count = (n, word) => `${n} ${word}${n === 1 ? '' : 's'}`;
// Many apps keep the page in a #/hash or in ?page=, so what was asked for there must still be there. A hash is compared
// like an address of its own, because an app may complete it in the same way.
const samePage = (asked, got) => {
  const [from, to] = [new URL(asked), new URL(got)];
  const [x, y] = [from, to].map(url => url.origin + url.pathname.replace(/\/(index\.html)?$/, ''));
  const [hash, now] = [from, to].map(url => /^#!?\//.test(url.hash) && url.origin + url.hash.replace(/^#!?/, ''));
  return x === y && (!hash || (now && samePage(hash, now)))
    && [...from.searchParams].every(([key, value]) => to.searchParams.getAll(key).includes(value));
};

/** Check one page view in a fresh browser profile, within the time limit. */
async function look(browser, settings, view) {
  const [width, height] = view.size.split('x').map(Number);
  // isMobile stays off: there Chromium grows the window to fit what overflows, and moves every fixed box with it.
  const context = await browser.newContext({ viewport: { width, height }, colorScheme: view.theme, hasTouch: Math.min(width, height) < 500 });
  let timer;
  const late = new Promise((_, fail) => { timer = setTimeout(() => fail(new Error(`it was not ready after ${count(settings.timeout, 'second')}`)), settings.timeout * 1000); });
  try {
    return await Promise.race([check(context, settings, view, insetsFor(width, height)), late]);
  } catch (error) {
    return { blocked: error.message.split('\n')[0].replace('page.evaluate: Error: ', ''), findings: [], allowed: [] };
  } finally {
    clearTimeout(timer);
    await context.close().catch(() => {}); // the browser may be gone already
  }
}

async function check(context, settings, view, insets) {
  // A service worker would answer in place of the app. Here register() never does, which every page must bear.
  await context.addInitScript(() => {
    try {
      navigator.serviceWorker.register = () => new Promise(() => {});
    } catch { /* http and sandboxed frames have none */ }
  });
  await settings.setup?.(context);
  const page = await context.newPage();
  const findings = [];
  const found = (rule, element, detail) => { if (!settings.off.includes(rule)) findings.push({ rule, element, detail }); };
  const url = settings.base.replace(/\/+$/, '') + view.route;
  const failed = (request, why) => {
    const address = new URL(request.url());
    // Other sites and data calls may fail without breaking the page; a signed-out 401 is normal.
    if (address.origin === new URL(url).origin && ['document', 'script', 'stylesheet', 'image', 'font'].includes(request.resourceType())) {
      found('failed-request', address.pathname, `did not load: ${why}`);
    }
  };
  page.on('pageerror', error => found('page-error', 'a script', `threw "${error.message.split('\n')[0]}" and nothing caught it`));
  page.on('response', response => { if (response.status() >= 400) failed(response.request(), `HTTP ${response.status()}`); });
  page.on('requestfailed', request => { if (request.failure()?.errorText !== 'net::ERR_ABORTED') failed(request, request.failure()?.errorText); });

  let noInsets = '';
  if (insets) await emulateInsets(page, insets).catch(() => { insets = null; noInsets = 'this Chromium cannot pretend to have a notch'; });

  const response = await page.goto(url, { waitUntil: 'load', timeout: 0 }); // look() has the clock
  // Data often arrives after the load event. A page that keeps polling never goes idle.
  await page.waitForLoadState('networkidle', { timeout: 3000 }).catch(() => {});
  if (!samePage(url, page.url())) found('redirect', 'the page', `sent the browser to ${page.url()}; list that page instead if this is right`);
  // What came instead of the page, a login or an error, is not judged in its place.
  if (!samePage(url, page.url()) || (response?.status() >= 400 && !settings.off.includes('failed-request'))) return { findings, allowed: [] };
  await view.prepare?.(page);
  const result = await inspectLayout(page, { ...settings, insets });
  if (noInsets) result.skipped['safe-area'] = noInsets;
  // A state opens its dialog on purpose.
  if (result.dialog && !view.prepare) for (const rule of ['covered', 'safe-area', 'unreachable']) result.skipped[rule] = `${result.dialog} is open, so only its own controls were tried`;
  if (settings.shots) await page.screenshot({ path: join(settings.shots, view.picture), fullPage: true });
  return { ...result, findings: [...findings, ...result.findings] };
}

async function main() {
  const settings = await readSettings(process.argv.slice(2));
  if (settings.help) { console.log(USAGE); return 0; }
  const { browser, version } = await launchBrowser(settings.project).catch(error => { console.error(`layout-audit: ${error.message}`); return {}; });
  if (!browser) return 3;
  console.log(`layout-audit: ${version}`);

  const pages = [...settings.routes.map(route => ({ page: route, route })), ...settings.states.map(state => ({ ...state, page: `${state.route} (${state.name})` }))];
  const views = pages.flatMap(page => settings.sizes.flatMap(size => settings.themes.map(theme => ({ ...page, size, theme }))));
  views.forEach((view, i) => { view.picture = `${String(i + 1).padStart(3, '0')}-${view.page.replace(/[^a-z0-9]+/gi, '-')}-${view.size}-${view.theme}.png`; });
  if (settings.shots) await mkdir(settings.shots, { recursive: true });

  const results = [];
  let next = 0;
  try {
    await Promise.all(Array.from({ length: 4 }, async () => {
      while (next < views.length) {
        const i = next++;
        results[i] = await look(browser, settings, views[i]);
        if (results[i].blocked) next = views.length; // the run can no longer pass, so stop here
      }
    }));
  } finally {
    await browser.close();
  }
  return summarize(settings, views.map((view, i) => ({ ...view, ...results[i] })).filter(view => view.findings));
}

/** Print each broken element once, as the first view shows it, with every size and theme that has it. Returns the exit code. */
function summarize({ off, knownGaps, narrowed }, views) {
  const blocked = views.filter(view => view.blocked);
  const [open, exempt, accepted] = [new Map(), new Set(), new Set()];
  const matched = new Set();
  const covers = (gap, view) => (!gap.route || gap.route === view.route) && (!gap.size || gap.size === view.size);
  for (const view of views) {
    const id = f => JSON.stringify([view.page, f.rule, f.element]);
    for (const finding of view.allowed) exempt.add(id(finding));
    for (const finding of view.findings) {
      // A view without `skipped` was never judged, and nothing may turn that into a pass.
      const gap = view.skipped && knownGaps.find(gap => gap.rule === finding.rule && covers(gap, view) && (!gap.element || finding.element.includes(gap.element)));
      if (gap) { matched.add(gap); accepted.add(id(finding)); continue; }
      if (!open.has(id(finding))) open.set(id(finding), { ...finding, page: view.page, where: new Set() });
      open.get(id(finding)).where.add(`${view.size} ${view.theme}`);
    }
  }
  let heading = '';
  let findings = open.size;
  for (const { page, rule, element, detail, where } of open.values()) {
    if (page !== heading) console.log(heading = page);
    console.log(`  ${rule.padEnd(17)} ${element} ${detail}  [${[...where].join(', ')}]`);
  }
  // Only a full run that judged the page by this rule can say that a gap is closed. Views without `skipped` were not judged.
  // An entry for a page or a size that is not in the run at all, such as a misspelled one, never matches anything.
  const unmatched = knownGaps.filter(gap => {
    const due = views.filter(view => covers(gap, view));
    return !matched.has(gap) && !off.includes(gap.rule) && (!due.length || due.some(view => view.skipped && !(gap.rule in view.skipped)));
  });
  for (const gap of narrowed || blocked.length ? [] : unmatched) {
    findings += 1;
    console.log(`known gap: ${gap.rule} on ${gap.route ?? 'every page'}${gap.size ? ` at ${gap.size}` : ''} (${gap.ticket}) matches nothing now; correct or delete the entry`);
  }
  if (narrowed && unmatched.length) console.log('not checked: known gaps: only a run without --routes, --sizes and --themes can tell which are closed');

  const notes = new Map(off.length ? [['switched off', { rules: new Set(off), where: new Set() }]] : []);
  for (const page of new Set(views.map(view => view.page))) {
    const seen = views.filter(view => view.page === page && view.skipped);
    for (const rule of new Set(seen.flatMap(view => Object.keys(view.skipped)))) {
      if (off.includes(rule)) continue;
      const reasons = new Set(seen.map(view => view.skipped[rule]).filter(Boolean));
      if (!reasons.size && seen.every(view => rule in view.skipped)) reasons.add('not at these window sizes');
      for (const reason of reasons) {
        if (!notes.has(reason)) notes.set(reason, { rules: new Set(), where: new Set() });
        notes.get(reason).rules.add(rule);
        notes.get(reason).where.add(page);
      }
    }
  }
  for (const [reason, { rules, where }] of notes) console.log(`not checked: ${[...rules].sort().join(', ')}: ${reason}${where.size ? ` (${[...where].join(', ')})` : ''}`);

  for (const view of blocked) console.error(`layout-audit: could not check ${view.page} at ${view.size} ${view.theme}, so the run stopped: ${view.blocked}`);
  console.log(`layout-audit: ${count(findings, 'finding')} in ${count(views.length - blocked.length, 'page view')}. ${exempt.size} exempt by data-audit-allow, ${count(accepted.size, 'known gap')}.`);
  return blocked.length ? 2 : findings ? 1 : 0;
}

process.exitCode = await main().catch(error => {
  console.error(`layout-audit: ${error instanceof BadCall ? error.message : error.stack}`);
  return 2;
});
