// Optional read-only motion regression against the already running Beatgrid.
// Uses the same externally available Playwright as notebook_viewports.mjs.
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const { chromium, webkit } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const engine = process.env.BEATGRID_BROWSER || 'chromium';
const engines = { chromium, webkit };
const base = process.env.BEATGRID_URL || 'http://127.0.0.1:4003';
const viewport = { width: 1280, height: 720 };

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

async function visit(page, path) {
  const response = await page.goto(new URL(path, base).href, { waitUntil: 'domcontentloaded' });
  assert(response?.status() === 200, `${path}: HTTP ${response?.status()}`);
  await page.locator('[data-phx-main].phx-connected').waitFor();
}

async function observe(page, reduced, target, name, duration, action) {
  const cursor = await page.evaluate(() => window.beatgridMotion.length);
  await action();
  const surface = page.locator(target).first();
  await surface.waitFor({ state: 'visible' });
  if (!reduced) {
    await page.waitForFunction(({ cursor, target, name }) =>
      window.beatgridMotion.slice(cursor).some((event) => event.name === name && event.target.matches(target)),
    { cursor, target, name });
  }
  await page.waitForTimeout(270);
  const frames = await page.evaluate(({ cursor, target, name }) =>
    window.beatgridMotion.slice(cursor).filter((event) => event.name === name && event.target.matches(target))
      .map(({ duration, opacity, transform }) => ({ duration, opacity, transform })),
  { cursor, target, name });
  assert(frames.length === (reduced ? 0 : 1), `${target}: unexpected animation count ${frames.length}`);
  if (!reduced) assert(frames[0].duration === duration, `${target}: wrong duration`);
  const settled = await surface.evaluate((element) => {
    const css = getComputedStyle(element);
    return { opacity: css.opacity, transform: css.transform, running: element.getAnimations().some((a) => a.playState === 'running') };
  });
  assert(settled.opacity === '1' && settled.transform === 'none' && !settled.running, `${target}: did not settle`);
  const geometry = await page.evaluate(() => ({ width: document.documentElement.scrollWidth, height: document.documentElement.scrollHeight }));
  assert(geometry.width <= viewport.width + 2 && geometry.height <= viewport.height + 2, `${target}: document overflow`);
  return { target, name, frames, settled };
}

async function check(browser, reduced) {
  const page = await browser.newPage({ viewport, reducedMotion: reduced ? 'reduce' : 'no-preference' });
  const errors = [];
  page.on('pageerror', (error) => errors.push(error.message));
  await page.addInitScript(() => {
    window.beatgridMotion = [];
    document.addEventListener('animationstart', (event) => {
      const css = getComputedStyle(event.target, event.pseudoElement || null);
      window.beatgridMotion.push({ target: event.target, name: event.animationName, duration: css.animationDuration, opacity: css.opacity, transform: css.transform });
    }, true);
  });
  const states = [];
  try {
    await visit(page, '/');
    const spine = await page.locator('#app-navigation a[aria-current=page]').evaluate((element) => getComputedStyle(element, '::before').animationName);
    assert(spine === (reduced ? 'none' : 'booth-spine-in'), 'Navigation active spine');
    const menu = page.locator('[id^=library-row-trigger-]').first();
    assert(await menu.count() > 0, 'Library sample required for motion check');
    const actionId = (await menu.getAttribute('id')).replace('library-row-trigger-', 'library-row-actions-');
    states.push(await observe(page, reduced, `#${actionId}`, 'booth-disclosure-in', '0.16s', () => menu.click()));
    await page.keyboard.press('Escape');
    await page.locator(`#${actionId}`).waitFor({ state: 'hidden' });
    assert(await menu.evaluate((element) => element === document.activeElement), 'Library menu focus return');
    const trackPath = await page.locator('main a[href^="/track/"]').first().getAttribute('href');
    await visit(page, trackPath);
    states.push(await observe(page, reduced, '#track-markers', 'booth-context-in', '0.2s', async () => {
      await page.locator('#track-sections-nav a[href="#track-markers"]').focus();
      await page.keyboard.press('Enter');
      await page.locator('#track-markers[data-current=true]').waitFor();
    }));
    assert(await page.locator('#track-markers').evaluate((element) => document.activeElement === element), 'Track panel focus');
    await visit(page, '/discotecagem');
    states.push(await observe(page, reduced, '#dj-details-scratch > .booth-panel', 'booth-panel-in', '0.16s', () => page.locator('#dj-details-scratch > summary').click()));
    await page.locator('#dj-details-trans > summary').click();
    states.push(await observe(page, reduced, '#dj-rehearse-dialog', 'booth-sheet-in', '0.24s', () => page.locator('#dj-rehearsal > button').click()));
    await page.keyboard.press('Escape');
    await page.locator('#dj-rehearse-dialog').waitFor({ state: 'hidden' });
    assert(await page.locator('#dj-rehearsal > button').evaluate((element) => document.activeElement === element), 'Rehearsal focus return');
    await visit(page, '/ajustes');
    const choice = page.locator('button[aria-controls^="ajustes-group-"][aria-pressed=false]').first();
    const panel = await choice.getAttribute('aria-controls');
    states.push(await observe(page, reduced, `#${panel} [data-settings-body]`, 'booth-context-in', '0.2s', () => choice.click()));
    assert(errors.length === 0, errors.join('\n'));
    return { reduced, states, errors };
  } finally {
    await page.close();
  }
}

assert(engines[engine], `Unknown browser: ${engine}`);
const browser = await engines[engine].launch({ headless: true });
try {
  const results = [];
  for (const reduced of [false, true]) results.push(await check(browser, reduced));
  console.log(JSON.stringify({ engine, results }, null, 2));
} finally {
  await browser.close();
}
