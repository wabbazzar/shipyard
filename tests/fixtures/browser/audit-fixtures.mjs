// Runs auditLayout over every page here and prints what it reported as JSON:
//   { "<page>": { "rule": "<its rule>", "expected": 1, "off": [...], "findings": [...] } }
// covered--pill.html is a page for the rule "covered". It holds one finding, or
// as many as <html data-findings="2"> says; "off" has the rules it reports with
// its own rule switched off. A page whose name starts with "clean" has no rule.
// It runs at three sizes, and more often where it can open something.
// Exit 3: no browser.
import { readdirSync } from 'node:fs';
import { dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { auditLayout, emulateInsets, launchBrowser } from '../../../kit/browser/audit.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const notch = { top: 47, bottom: 34 };
const phone = { width: 320, height: 568 };
const special = {
  covered: { insets: notch },
  'escape-x': { insets: notch },
  'safe-area': { insets: notch },
  'top-edge-fill': { insets: notch },
  'touch-target': { touchTarget: 44 },
  'theme-leak': { theme: 'dark', lightPalette: ['#fff'] },
};
const pages = readdirSync(here).filter(file => file.endsWith('.html'));
const isClean = page => page.startsWith('clean');
const runs = [
  ...pages.filter(isClean).flatMap(page => [phone, { width: 390, height: 844 }, { width: 1280, height: 900 }].map(size => ({
    page, key: `${page}@${size.width}`, size, theme: page.includes('dark') ? 'dark' : 'light', lightPalette: ['#fff'], ...(size.width < 600 && { insets: notch, touchTarget: 44 }),
  }))),
  // A tour or a dialog is open, and a page too wide for the phone as Playwright's isMobile lays it out.
  ...['clean.html#tour', 'clean.html#modal', 'clean.html#dialog'].map(page => ({ page, key: page, size: { width: 390, height: 844 }, insets: notch })),
  { page: 'page-h-scroll--wide.html', key: 'page-h-scroll--wide.html@mobile', rule: 'page-h-scroll', size: phone, insets: notch, isMobile: true },
  ...pages.filter(page => !isClean(page)).map(page => {
    const rule = page.replace(/(--.*)?\.html$/, '');
    return { page, key: page, rule, size: phone, ...special[rule] };
  }),
];

const { browser } = await launchBrowser(here).catch(error => {
  console.error(error.message);
  process.exit(3);
});
const report = {};
async function open({ page: file, key, rule, size, theme, isMobile, ...options }) {
  const context = await browser.newContext({ viewport: size, colorScheme: theme, isMobile, hasTouch: size.width < 600 });
  const page = await context.newPage();
  if (options.insets) await emulateInsets(page, options.insets);
  await page.goto(new URL(file, import.meta.url).href);
  const expected = Number(await page.evaluate(() => document.documentElement.dataset.findings ?? 1));
  const findings = await auditLayout(page, options);
  const without = rule ? await auditLayout(page, { ...options, off: [rule] }) : [];
  report[key] = { rule, expected: rule ? expected : 0, off: without.map(f => f.rule), findings };
  await context.close();
}
await Promise.all(Array.from({ length: 8 }, async () => { while (runs.length) await open(runs.shift()); }));
await browser.close();
console.log(JSON.stringify(report, null, 2));
