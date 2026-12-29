// Runs auditLayout over every fixture page here, as shipped and again with the
// page's own rule switched off, and prints the rules each run reported as JSON:
//   { "<page>": { "rule": "<its rule>", "found": [...], "off": [...] } }
// covered--pill.html is a page for the rule "covered"; clean.html has no rule.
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
const runs = [
  ...[
    { size: phone, insets: notch, touchTarget: 44 },
    { size: { width: 390, height: 844 }, insets: notch, touchTarget: 44 },
    { size: { width: 1280, height: 900 } },
  ].map(options => ({ page: 'clean.html', key: `clean.html@${options.size.width}`, ...options })),
  // The same page while a tour or a dialog is open, and a page too wide for the phone as Playwright's isMobile lays it out.
  ...['clean.html#tour', 'clean.html#modal', 'clean.html#dialog'].map(page => ({ page, key: page, size: { width: 390, height: 844 }, insets: notch })),
  { page: 'page-h-scroll--wide.html', key: 'page-h-scroll--wide.html@mobile', size: phone, insets: notch, isMobile: true },
  ...readdirSync(here).filter(file => file.endsWith('.html') && file !== 'clean.html').map(page => {
    const rule = page.replace(/(--.*)?\.html$/, '');
    return { page, key: page, rule, size: phone, ...special[rule] };
  }),
];

const { browser } = await launchBrowser(here).catch(error => {
  console.error(error.message);
  process.exit(3);
});
const report = {};
await Promise.all(runs.map(async ({ page: file, key, rule, size, theme, isMobile, ...options }) => {
  const context = await browser.newContext({ viewport: size, colorScheme: theme, isMobile, hasTouch: size.width < 600 });
  const page = await context.newPage();
  if (options.insets) await emulateInsets(page, options.insets);
  await page.goto(new URL(file, import.meta.url).href);
  const findings = await auditLayout(page, options);
  const without = rule ? await auditLayout(page, { ...options, off: [rule] }) : [];
  report[key] = { rule, found: findings.map(f => f.rule), off: without.map(f => f.rule), findings };
  await context.close();
}));
await browser.close();
console.log(JSON.stringify(report, null, 2));
