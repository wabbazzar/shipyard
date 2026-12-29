// audit.mjs: layout rules for a page that is open in Playwright's Chromium.
//
//   import { auditLayout } from '<shipyard>/kit/browser/audit.mjs';
//   const findings = await auditLayout(page);   // [{ rule, element, detail }]
//
// The rules only measure boxes, so they know nothing about any one app. Most of
// them come from a bug an owner saw on a phone while the unit tests passed.
// layout-audit.mjs, beside this file, runs them over a whole site.
//
// data-audit-allow="rule-a rule-b" (or "all") on an element exempts it and
// everything inside it.

import { createRequire } from 'node:module';
import { join } from 'node:path';

/** Every rule and what it reports. The last two run only when their option is set. */
export const RULES = {
  'page-h-scroll': 'the page scrolls sideways, or is drawn wider than a phone',
  'escape-x': 'text or a control is cut off by the left or right edge of the window',
  'escape-fixed-y': 'a fixed box hangs partly past the top or bottom of the window',
  'box-overflow': 'content is wider than the box that holds it',
  'icon-squashed': 'an icon is squeezed by what sits beside it',
  'off-center-fixed': 'a fixed box starts at the middle of the window instead of being centered',
  covered: 'a fixed or sticky box covers a control and scrolling does not free it',
  'nested-scroll': 'a scrolling box sits inside another scrolling box',
  'scroller-escape': 'a box is placed outside the scroller it sits in, so it does not scroll with it',
  unreachable: 'a control is cut off and nothing scrolls to it',
  'sibling-overlap': 'two neighboring controls overlap',
  'safe-area': 'a control or heading is under the status bar, the notch or the home bar',
  'top-edge-fill': 'a home-screen app has no bar, or the wrong color, behind the status bar',
  'touch-target': 'a control is smaller than touchTarget pixels',
  'theme-leak': 'a large surface keeps a lightPalette color in dark mode',
};

/**
 * @param {import('playwright').Page} page
 * @param {{ off?: string[], insets?: object, touchTarget?: number, lightPalette?: string[] }} [options]
 *   insets: what emulateInsets was given for this page; safe-area needs them.
 * @returns {Promise<{ rule: string, element: string, detail: string }[]>}
 */
export async function auditLayout(page, options) {
  return (await inspectLayout(page, options)).findings;
}

/** auditLayout, plus what was exempted and what was not checked and why ('' = not at this window size). */
export async function inspectLayout(page, { off = [], insets = null, touchTarget = 0, lightPalette = [] } = {}) {
  await page.mouse.move(1, 1); // so that nothing is measured as it looks under the pointer
  await page.evaluate(standStill);
  const { bar, ...result } = await page.evaluate(measure, { off, insets, touchTarget, lightPalette });
  if (bar) {
    // iOS paints the status bar in the color the bar declares, whatever the page shows there.
    const png = await page.screenshot({ clip: { x: bar.x, y: bar.y, width: 1, height: 1 }, scale: 'css' });
    const painted = await page.evaluate(async base64 => {
      const bytes = Uint8Array.from(atob(base64), char => char.charCodeAt(0));
      const canvas = new OffscreenCanvas(1, 1).getContext('2d');
      canvas.drawImage(await createImageBitmap(new Blob([bytes])), 0, 0);
      return [...canvas.getImageData(0, 0, 1, 1).data].slice(0, 3);
    }, png.toString('base64'));
    if (painted.some((value, i) => Math.abs(value - bar.declared[i]) > 3)) {
      (bar.exempt ? result.allowed : result.findings).push({
        rule: 'top-edge-fill',
        element: bar.element,
        detail: `colors the status bar rgb(${bar.declared.join(', ')}) but the page below it is rgb(${painted.join(', ')})`,
      });
    }
  }
  return result;
}

/** Give the page an iPhone's notch and home bar. Call it before opening the page. Throws where Chromium cannot. */
export async function emulateInsets(page, insets) {
  const session = await page.context().newCDPSession(page);
  await session.send('Emulation.setSafeAreaInsetsOverride', { insets });
}

/**
 * Start Chromium with the project's own Playwright, or else the environment's:
 * PLAYWRIGHT_MODULE_DIR, NODE_PATH, or a node_modules folder above this file.
 */
export async function launchBrowser(project) {
  const from = [join(project, 'x.js'), process.env.PLAYWRIGHT_MODULE_DIR && join(process.env.PLAYWRIGHT_MODULE_DIR, 'x.js'), import.meta.url];
  for (const place of from.filter(Boolean)) {
    for (const name of ['playwright', '@playwright/test']) {
      const require = createRequire(place);
      let path, playwright;
      try {
        path = require.resolve(name);
        playwright = require(name);
      } catch { continue; }
      const version = `Playwright ${require(`${name}/package.json`).version} from ${path}`;
      try {
        const browser = await playwright.chromium.launch();
        return { browser, version: `${version}, Chromium ${browser.version()}` };
      } catch (error) {
        throw new Error(`${version} could not start Chromium: ${error.message.split('\n')[0]}\n`
          + `Install its browser: npx playwright install chromium (in the folder that has this Playwright).`);
      }
    }
  }
  throw new Error('No Playwright found. Install it in the project (npm install --save-dev playwright, then '
    + 'npx playwright install chromium), or point PLAYWRIGHT_MODULE_DIR at a node_modules folder that has it.');
}

/** Wait until nothing has moved for half a second, for 3 seconds at most. Runs inside the page. */
async function standStill() {
  for (let last, still = 0, tries = 30; still < 5 && tries; tries--) {
    await new Promise(done => setTimeout(done, 100));
    const fading = document.getAnimations().some(a => a.playState === 'running' && a.timeline === document.timeline && a.effect?.getComputedTiming().endTime !== Infinity);
    const places = [...document.body.querySelectorAll('*')].map(el => { const b = el.getBoundingClientRect(); return [b.left, b.top, b.right, b.bottom]; }).join();
    still = places === last && !fading ? still + 1 : 0;
    last = places;
  }
}

/** All rules but the color comparison. Runs inside the page, so it can use nothing from this file. */
function measure({ off, insets, touchTarget, lightPalette }) {
  const root = document.documentElement;
  const { body } = document;
  // Never innerWidth: in a mobile context it grows to fit whatever overflows, and hides the overflow.
  const vw = root.clientWidth;
  const vh = root.clientHeight;
  const findings = [];
  const allowed = [];
  const skipped = {};
  const unknown = lightPalette.find(color => !CSS.supports('color', color));
  if (unknown) throw new Error(`lightPalette: "${unknown}" is not a color`);
  if (innerWidth > screen.width + 1) {
    for (const rule of ['escape-fixed-y', 'off-center-fixed', 'covered', 'unreachable', 'safe-area']) {
      off.push(rule);
      skipped[rule] = 'the page is wider than the phone, which moves every fixed box; fix page-h-scroll first';
    }
  }

  const style = el => getComputedStyle(el);
  const box = el => el.getBoundingClientRect();
  const px = value => `${Math.round(value)}px`;
  // What the stylesheet asked for ("50%", "auto"), where getComputedStyle gives the pixels it became.
  const asked = (el, property) => String(el.computedStyleMap().get(property));
  const moved = el => ['transform', 'translate', 'rotate', 'scale'].some(property => style(el)[property] !== 'none');

  const name = el => {
    if (el === body || el === root) return 'the page';
    const mark = el.id ? `#${el.id}` : el.classList.length ? `.${el.classList[0]}` : '';
    const label = (el.getAttribute('aria-label') || el.innerText || el.getAttribute('placeholder') || '').trim().replace(/\s+/g, ' ').slice(0, 40);
    const text = `<${el.tagName.toLowerCase()}${mark}${label && ` "${label}"`}>`;
    return mark || label ? text : `${text} in ${name(el.parentElement)}`;
  };

  const exempt = (rule, el) => {
    for (let n = el; n; n = n.parentElement) {
      const rules = (n.getAttribute('data-audit-allow') ?? '').split(/\s+/);
      if (rules.includes(rule) || rules.includes('all')) return true;
    }
    return false;
  };
  const report = (rule, el, detail) => {
    if (!off.includes(rule)) (exempt(rule, el) ? allowed : findings).push({ rule, element: name(el), detail });
  };

  // An endless animation is measured at its first frame, so a spinner is not caught mid-turn.
  const spinning = document.getAnimations().filter(a => a.timeline === document.timeline && a.effect?.getComputedTiming().endTime === Infinity).map(a => [a, a.currentTime]);
  for (const [animation] of spinning) animation.currentTime = 0;
  const endless = el => spinning.some(([animation]) => animation.effect.target?.contains(el));

  // ---- what is on the page ----

  const all = [...body.querySelectorAll('*')].filter(el => !el.ownerSVGElement);
  const readerOnly = new Set();
  const shown = all.filter(el => {
    const b = box(el);
    if (readerOnly.has(el.parentElement) || (b.width <= 1 && b.height <= 1 && style(el).overflow !== 'visible')) {
      readerOnly.add(el);
      return false;
    }
    return b.width > 0 && b.height > 0 && el.checkVisibility({ opacityProperty: true, visibilityProperty: true });
  });
  if (!shown.length) throw new Error('the page shows nothing, so there was nothing to check');
  const sealed = shown.filter(el => el.matches('iframe, frame') || el.shadowRoot);
  if (sealed.length) skipped['frames and web components'] = `the audit does not look inside ${name(sealed[0])}${sealed.length > 1 ? ` and ${sealed.length - 1} more` : ''}`;

  const isControl = el => el.matches('button, a[href], input:not([type=hidden]), select, textarea, summary, [role=button], [role=tab], [role=link]')
    && !el.closest('[aria-hidden=true], [inert]');
  const controls = shown.filter(isControl);

  // An open dialog hides the page behind it on purpose, so only its own controls are tried.
  let dialog = [...document.querySelectorAll('[aria-modal=true], dialog:modal')].filter(el => el.checkVisibility({ opacityProperty: true, visibilityProperty: true })).pop();
  const usable = el => !dialog || dialog.contains(el);

  // ---- how boxes hold, clip and scroll each other ----

  // The box this one is placed in and moves with. None for a box fixed to the window.
  const holder = el => /absolute|fixed/.test(style(el).position) ? el.offsetParent : el.parentElement;
  const holders = el => {
    const list = [];
    for (let n = holder(el); n && n !== body && n !== root; n = holder(n)) list.push(n);
    return list;
  };
  const scrollsY = el => /auto|scroll/.test(style(el).overflowY) && el.scrollHeight > el.clientHeight + 1;
  const scrollsX = el => /auto|scroll/.test(style(el).overflowX) && el.scrollWidth > el.clientWidth + 1;
  const clips = value => /hidden|clip/.test(value);
  // The window takes its overflow from <html>, or from <body> when <html> sets none. When it does, <body> may scroll by itself.
  const windowOverflow = axis => style(root)[axis] === 'visible' ? style(body)[axis] : style(root)[axis];
  const pageScrolls = (root.scrollHeight > vh + 1 && !clips(windowOverflow('overflowY'))) || scrollsY(body);
  const fixedTo = el => [el, ...holders(el)].find(n => style(n).position === 'fixed');
  const movesByScroll = el => holders(el).some(scrollsY) || (!fixedTo(el) && pageScrolls);

  // A map or a carousel holds more than it shows and turns the browser's own panning off: it moves its content by script.
  const dragged = (rule, el, pan) => {
    const surface = [el, ...holders(el)].find(n => !/auto|manipulation/.test(style(n).touchAction) && !style(n).touchAction.includes(pan)
      && (n.scrollWidth > n.clientWidth + 1 || n.scrollHeight > n.clientHeight + 1));
    if (surface) skipped[rule] = `${name(surface)} moves its content by script, so what lies past its edge or under a bar was not judged`;
    return surface;
  };

  // The part of a box, or of a line of text in it, that is left once everything around it has clipped it.
  const visiblePart = (el, whole = box(el)) => {
    let { left, top, right, bottom } = whole;
    for (const n of holders(el).filter(n => style(n).overflow !== 'visible')) {
      const b = box(n);
      left = Math.max(left, b.left); top = Math.max(top, b.top); right = Math.min(right, b.right); bottom = Math.min(bottom, b.bottom);
    }
    return { left, top, right, bottom };
  };
  const textBox = node => {
    const range = document.createRange();
    range.selectNodeContents(node);
    return range.getBoundingClientRect();
  };
  // What a reader must be able to see: a control's own box, or else the text directly in an element.
  const content = el => isControl(el) ? [box(el)] : [...el.childNodes].filter(n => n.nodeType === Node.TEXT_NODE && n.data.trim()).map(textBox);

  // ---- page-h-scroll, escape-x ----

  if (root.scrollWidth > vw + 1 && !clips(windowOverflow('overflowX'))) report('page-h-scroll', body, `is ${root.scrollWidth}px wide in a ${vw}px window`);
  else {
    // An app may scroll in one large pane instead. A pane that scrolls both ways and fills the window holds the page.
    const pane = [body, ...all].find(el => scrollsX(el) && scrollsY(el) && box(el).width >= vw * 0.9 && box(el).height >= vh * 0.5);
    if (pane) report('page-h-scroll', pane, `scrolls sideways: it holds ${pane.scrollWidth}px in ${pane.clientWidth}px`);
  }
  const viewportTag = document.querySelector('meta[name=viewport]')?.content ?? '';
  if (screen.width < 600 && !/device-width|initial-scale/.test(viewportTag)) {
    report('page-h-scroll', body, 'has no width=device-width viewport tag, so a phone draws it 980px wide');
  }

  const crosses = b => (b.right > vw + 1 && b.left < vw - 1) || (b.left < -1 && b.right > 1);
  const trimmed = el => [el, ...holders(el)].some(n => style(n).textOverflow === 'ellipsis' && clips(style(n).overflowX));
  const cutOff = new Set();
  for (const el of shown) {
    if (!content(el).some(crosses) || holders(el).some(scrollsX) || endless(el) || trimmed(el)) continue;
    const part = visiblePart(el);
    if (part.left > 1 && part.right < vw - 1) continue; // cropped by its own box, not by the window
    if (dragged('escape-x', el.parentElement, 'pan-x')) continue;
    let outer = el;
    while (outer.parentElement !== body && crosses(box(outer.parentElement))) outer = outer.parentElement;
    if (cutOff.has(outer)) continue;
    cutOff.add(outer);
    const b = box(outer);
    report('escape-x', outer, b.left < -1 ? `runs ${px(-b.left)} past the left edge of the window` : `runs ${px(b.right - vw)} past the right edge of the window`);
  }

  // ---- one box at a time ----

  for (const el of shown) {
    const s = style(el);
    const b = box(el);

    if (el.clientWidth && s.overflowX === 'visible' && el.scrollWidth > el.clientWidth + 2) {
      // scrollWidth also counts badges hung outside on purpose, so look for a child or text that is really too wide.
      const left = b.left + el.clientLeft - 2;
      const right = left + el.clientWidth + 4;
      const tooWide = [...el.childNodes].some(node => {
        if (node.nodeType === Node.TEXT_NODE) return node.data.trim() && textBox(node).right > right;
        if (node.nodeType !== Node.ELEMENT_NODE) return false;
        const c = style(node);
        const placed = /absolute|fixed/.test(c.position) || moved(node) || parseFloat(c.marginLeft) < 0 || parseFloat(c.marginRight) < 0;
        return !placed && box(node).width > 0 && (box(node).right > right || box(node).left < left);
      });
      const onlyRow = scrollsX(el.parentElement) && el.parentElement.childElementCount === 1; // it scrolls, and there is nothing to run into
      if (tooWide && !onlyRow && !dragged('box-overflow', el, 'pan-x')) report('box-overflow', el, `holds ${el.scrollWidth}px of content in ${el.clientWidth}px`);
    }

    if (s.position === 'fixed') {
      if ((b.top < -1 && b.bottom > 1) || (b.bottom > vh + 1 && b.top < vh - 1)) {
        // A bar may reach past the edge to fill it; what counts is whether anything in it is lost there.
        const inside = shown.filter(n => el.contains(n)).flatMap(n => content(n).map(part => visiblePart(n, part)));
        const [above, below] = [Math.max(...inside.map(part => -part.top)), Math.max(...inside.map(part => part.bottom - vh))];
        if (Math.max(above, below) > 1) report('escape-fixed-y', el, `holds something that hangs ${above > below ? `${px(above)} past the top` : `${px(below)} past the bottom`} edge of the window`);
      }

      if (asked(el, 'left') === '50%' && asked(el, 'right') === 'auto' && Math.abs(b.left - vw / 2) <= 1 && b.width > 8 && b.right < vw - 1) {
        report('off-center-fixed', el, `is ${px(b.width / 2)} off center: it has left: 50% and nothing moves it back`);
      }
    }

    if (el.localName === 'svg' && el.viewBox.baseVal?.width && Math.max(b.width, b.height) <= 64 && !/none/.test(el.getAttribute('preserveAspectRatio'))) {
      const [width, height] = [parseFloat(s.width), parseFloat(s.height)]; // not the box, which turns with the icon
      const shape = width / height / (el.viewBox.baseVal.width / el.viewBox.baseVal.height);
      const [side, size] = shape < 1 ? ['width', width] : ['height', height];
      // A stylesheet may ask for an odd shape; the drawing then just sits centered in it.
      const wanted = /px$/.test(asked(el, side)) ? parseFloat(asked(el, side)) : Infinity;
      if ((shape < 0.75 || shape > 1.33) && size < wanted * 0.75) report('icon-squashed', el, `is squeezed to ${px(width)} by ${px(height)}`);
    }

    if (scrollsY(el) && !el.matches('textarea, select') && !el.isContentEditable) {
      const outer = holders(el).find(scrollsY);
      if (outer) report('nested-scroll', el, `scrolls inside ${name(outer)}, which scrolls too, so swipes get stuck between them`);
    }

    if (lightPalette.length && matchMedia('(prefers-color-scheme: dark)').matches && b.width * b.height > 40000 && !el.matches('img, canvas, video, svg')) {
      const color = String(rgba(s.backgroundColor));
      if (lightPalette.some(light => String(rgba(light)) === color)) report('theme-leak', el, `is still ${s.backgroundColor} in dark mode`);
    }
  }

  // Hidden boxes too: a visually hidden checkbox is the usual offender.
  for (const el of all) {
    if (style(el).position !== 'absolute' || !el.offsetParent) continue;
    const inside = [];
    for (let n = el.parentElement; n && n !== el.offsetParent && n !== body; n = n.parentElement) inside.push(n);
    const scroller = inside.find(scrollsY);
    // Placed by top or bottom and inside that box, it is a close button that stays put on purpose.
    const [b, outer] = [box(el), box(el.offsetParent)];
    const pinned = (asked(el, 'top') !== 'auto' || asked(el, 'bottom') !== 'auto') && b.top >= outer.top && b.bottom <= outer.bottom;
    if (scroller && !pinned) report('scroller-escape', el, `is placed in ${name(el.offsetParent)}, outside its scroller ${name(scroller)}, so it does not scroll with it`);
  }

  // ---- one control at a time ----

  // A negative margin is a stack of faces or a joined pair, overlapped on purpose.
  const stacked = el => ['marginLeft', 'marginRight', 'marginTop', 'marginBottom'].some(side => parseFloat(style(el)[side]) < 0);
  const families = Map.groupBy(controls.filter(el => style(el).display !== 'inline' && !stacked(el)), el => el.parentElement);
  for (const family of families.values()) {
    family.forEach((a, i) => family.slice(i + 1).forEach(b => {
      const [p, q] = [box(a), box(b)];
      const wide = Math.min(p.right, q.right) - Math.max(p.left, q.left);
      const tall = Math.min(p.bottom, q.bottom) - Math.max(p.top, q.top);
      // One wholly inside the other is a clear button in its field, or a card that is one big link.
      const within = (wide >= Math.min(p.width, q.width) - 1) && (tall >= Math.min(p.height, q.height) - 1);
      if (wide > 1 && tall > 1 && !within) report('sibling-overlap', a, `overlaps ${name(b)} by ${px(wide)} by ${px(tall)}`);
    }));
  }

  if (touchTarget) {
    for (const el of controls.filter(el => style(el).display !== 'inline')) {
      const sizes = [el, ...(el.labels ?? [])].map(box);
      if (sizes[0].bottom + scrollY <= 0 || sizes[0].right <= 0) continue; // a skip link, for the keyboard only
      if (!sizes.some(b => b.width >= touchTarget - 0.5 && b.height >= touchTarget - 0.5)) {
        report('touch-target', el, `is ${px(box(el).width)} by ${px(box(el).height)}, smaller than ${touchTarget}px`);
      }
    }
  }

  // ---- what a finger would touch, with everything scrolled to its start and then to its end ----

  const coverOf = el => {
    const b = el.getClientRects()[0];
    const part = visiblePart(el);
    const [x, y] = [b.left + b.width / 2, b.top + b.height / 2];
    if (x < Math.max(part.left, 0) || x >= Math.min(part.right, vw) || y < Math.max(part.top, 0) || y >= Math.min(part.bottom, vh)) return null;
    // A toast lets touches through to what is under it, and must still count as being on top.
    const [letsThrough, { pointerEvents }] = [style(el).pointerEvents === 'none', el.style];
    if (letsThrough) el.style.pointerEvents = 'auto';
    const hit = document.elementFromPoint(x, y);
    if (letsThrough) el.style.pointerEvents = pointerEvents;
    if (!hit || hit.contains(el) || el.contains(hit)) return null;
    let cover = hit;
    while (cover && !/fixed|sticky/.test(style(cover).position)) cover = cover.parentElement;
    return cover && !cover.contains(el) ? cover : null;
  };
  const targets = new Set([...controls, ...shown.filter(el => style(el).position === 'fixed' && el.innerText.trim())]);
  const reported = new Set();
  const tryCovers = atStart => {
    for (const el of targets) {
      const cover = usable(el) && !reported.has(el) && coverOf(el);
      if (!cover) continue;
      const { top, bottom, width } = box(cover);
      if (width >= vw * 0.9 && bottom - top >= vh * 0.9) {
        report('covered', cover, 'covers the whole page; if it is an open dialog, give it aria-modal="true"');
        dialog = cover; // judge it as one from here on
        continue;
      }
      // Scrolling down frees what a bottom bar covers, except at the end; a top bar, except at the start.
      const middle = (top + bottom) / 2;
      if (movesByScroll(el) && (atStart ? middle > vh / 2 : middle < vh / 2)) continue;
      if (dragged('covered', el.parentElement, 'pan-y')) continue;
      reported.add(el);
      report('covered', el, `is under ${name(cover)}, and scrolling does not free it`);
    }
  };
  const readable = shown.filter(el => isControl(el) || el.matches('h1, h2, h3, label'));
  const trySafeArea = sides => {
    for (const el of readable.filter(usable)) {
      const s = style(el);
      const b = visiblePart(el);
      const inner = { top: b.top + parseFloat(s.paddingTop), bottom: b.bottom - parseFloat(s.paddingBottom), left: b.left + parseFloat(s.paddingLeft), right: b.right - parseFloat(s.paddingRight) };
      if (inner.bottom - inner.top < 1 || inner.right - inner.left < 1 || inner.bottom <= 0 || inner.top >= vh || inner.right <= 0 || inner.left >= vw) continue;
      const hit = document.elementFromPoint(Math.min(Math.max((inner.left + inner.right) / 2, 0), vw - 1), Math.min(Math.max((inner.top + inner.bottom) / 2, 0), vh - 1));
      if (!hit || !(hit.contains(el) || el.contains(hit))) continue;
      const depth = { top: insets.top - inner.top, bottom: inner.bottom - (vh - insets.bottom), left: insets.left - inner.left, right: inner.right - (vw - insets.right) };
      const side = sides.find(side => insets[side] && depth[side] > 0.5);
      if (side && !dragged('safe-area', el.parentElement, 'pan-y')) report('safe-area', el, `is ${px(depth[side])} into the ${px(insets[side])} an iPhone keeps clear at the ${side}`);
    }
  };

  const scrollers = [document.scrollingElement, body, ...all].filter((el, i, list) => el && list.indexOf(el) === i && (el === document.scrollingElement ? pageScrolls : scrollsY(el)));
  const positions = scrollers.map(el => el.scrollTop);
  const scrollAll = top => scrollers.forEach((el, i) => el.scrollTo({ top: top ?? positions[i], behavior: 'instant' }));
  if (!insets) skipped['safe-area'] = '';
  else if (!/viewport-fit\s*=\s*cover/.test(viewportTag)) skipped['safe-area'] = 'the page does not set viewport-fit=cover, so an iPhone keeps it clear by itself';
  const notch = !('safe-area' in skipped);
  // Only a black-translucent home-screen app runs under the status bar; elsewhere iOS starts the page below it.
  const underStatusBar = document.querySelector('meta[name=apple-mobile-web-app-status-bar-style]')?.content === 'black-translucent';
  insets = { top: 0, bottom: 0, left: 0, right: 0, ...insets };
  scrollAll(0);
  tryCovers(true);
  if (notch) trySafeArea(underStatusBar ? ['top', 'left', 'right'] : ['left', 'right']);
  scrollAll(1e9);
  tryCovers(false);
  if (notch) trySafeArea(['bottom']);
  scrollAll();
  if (dialog) skipped.covered = `${name(dialog)} is open, so only its own controls were tried`;

  for (const el of controls.filter(usable)) {
    const middle = box(el).top + box(el).height / 2;
    const chain = holders(el);
    const scroller = chain.findIndex(scrollsY);
    const cut = chain.slice(0, scroller < 0 ? undefined : scroller).find(n => clips(style(n).overflowY) && box(n).height > 1 && (middle > box(n).bottom || middle < box(n).top));
    if (!cut && !(scroller < 0 && !fixedTo(el) && !pageScrolls && middle > vh)) continue;
    const edge = cut ? box(cut) : { top: 0, bottom: vh };
    // A panel shifted wholly out of sight is closed, and a clamped text is cut on purpose.
    if ([el, ...chain].some(n => moved(n) && (box(n).top >= edge.bottom - 1 || box(n).bottom <= edge.top + 1))) continue;
    if ((cut && style(cut).webkitLineClamp !== 'none') || dragged('unreachable', el.parentElement, 'pan-y')) continue;
    report('unreachable', el, cut ? `is cut off by ${name(cut)}, which does not scroll` : 'is below the window on a page that does not scroll');
  }

  // ---- top-edge-fill: the bar iOS takes the status bar color from ----

  function rgba(color) {
    const canvas = new OffscreenCanvas(1, 1).getContext('2d', { willReadFrequently: true });
    canvas.fillStyle = color;
    canvas.fillRect(0, 0, 1, 1);
    return [...canvas.getImageData(0, 0, 1, 1).data];
  }
  // A see-through layer over the whole window: a tour or a menu is open, and the page under it is not in its own colors.
  const dims = el => box(el).height >= vh * 0.9 && ![0, 255].includes(rgba(style(el).backgroundColor)[3]);
  let bar = null;
  const homeScreen = document.querySelector('link[rel~=manifest], meta[name=apple-mobile-web-app-capable], meta[name=mobile-web-app-capable]');
  if (vw >= 600) skipped['top-edge-fill'] = '';
  else if (!homeScreen) skipped['top-edge-fill'] = 'the page has no manifest link, so it is not a home-screen app';
  else if (dialog?.matches(':modal')) skipped['top-edge-fill'] = `${name(dialog)} is open and hides the top edge from this check`;
  else if (!off.includes('top-edge-fill')) {
    // The same probe as WebKit's: the middle of the top edge, 4px down, whatever pointer-events says.
    const x = Math.floor(vw / 2);
    const probe = new CSSStyleSheet(); // unlike a <style>, no content policy blocks it
    probe.replaceSync('* { pointer-events: auto !important; }');
    document.adoptedStyleSheets.push(probe);
    const [hit, ...below] = document.elementsFromPoint(x, 4);
    document.adoptedStyleSheets.pop();
    let node = hit;
    let declared = null;
    let blur = null;
    for (; node; node = node.parentElement) {
      const s = style(node);
      if (s.backdropFilter !== 'none') blur = node;
      const color = rgba(s.backgroundColor);
      if (!declared && color[3] > 12) declared = color;
      if (/fixed|sticky/.test(s.position) && box(node).width >= vw * 0.9) break;
    }
    if (!node) report('top-edge-fill', body, 'has no full-width fixed or sticky bar at its top edge, so iOS blurs it behind the status bar');
    else if (blur) report('top-edge-fill', blur, 'has a backdrop-filter, so iOS cannot read a color for the status bar');
    else if (box(node).height <= 10) report('top-edge-fill', node, `is ${px(box(node).height)} tall; iOS reads its color only above 10px`);
    else if (!declared) report('top-edge-fill', node, 'has no background color for iOS to paint the status bar with');
    else if (declared[3] === 255 && !document.scrollingElement.scrollTop && !below.some(dims)) {
      // Where only the page's own padding lies under the bar, its first row of content is what must match.
      const beneath = below.find(el => !node.contains(el));
      const padding = !beneath || beneath === body || beneath === root ? Math.ceil(parseFloat(style(root).paddingTop)) : 0;
      bar = { x, y: padding + 4, declared: declared.slice(0, 3), element: name(node), exempt: exempt('top-edge-fill', node) };
    }
  }

  for (const [animation, time] of spinning) animation.currentTime = time;
  return { findings, allowed, skipped, bar };
}
