// Optional, read-only task round-trip audit against the running local application.
// PLAYWRIGHT_MODULE=/path/to/playwright node test/browser/task_journeys.mjs
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { mkdir } from 'node:fs/promises';
import { join } from 'node:path';
const require = createRequire(import.meta.url);
const { chromium, webkit } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const engine = process.env.BEATGRID_BROWSER || 'chromium';
const base = process.env.BEATGRID_URL || 'http://127.0.0.1:4003';
const evidence = process.env.BEATGRID_EVIDENCE_DIR;
const browser = await { chromium, webkit }[engine].launch({ headless: true });
const viewports = [{ width: 1280, height: 720 }, { width: 375, height: 812 }];
const checks = [];
const unavailable = [];
if (evidence) await mkdir(evidence, { recursive: true });

const comparable = (value) => {
  const url = new URL(value, base);
  url.searchParams.sort();
  return url.pathname + url.search;
};
const matches = (expected) => (url) => comparable(url.href) === comparable(expected);
async function connected(page) {
  await page.locator('[data-phx-main].phx-connected').waitFor({ timeout: 15_000 });
  await page.evaluate(() => document.fonts.ready);
}
async function visit(page, route) {
  const response = await page.goto(new URL(route, base).href, { waitUntil: 'domcontentloaded' });
  assert.equal(response?.status(), 200);
  await connected(page);
}
async function roundTrip(page, name, route, nav, source, beforeClick = async () => {}) {
  await visit(page, route);
  await beforeClick(page);
  const origin = comparable(page.url());
  const link = page.locator('main a[href^="/track/"]').filter({ visible: true }).first();
  if (!(await link.count())) {
    unavailable.push(`${name} ${page.viewportSize().width}: no real track link`);
    return;
  }
  const href = await link.getAttribute('href');
  assert(href, `${name}: track link missing`);
  const linkUrl = new URL(href, base);
  assert.equal(linkUrl.searchParams.get(source.key), source.value, `${name}: entry lost context`);
  await link.click();
  await page.waitForURL(matches(href));
  await connected(page);
  await page.goBack();
  await page.waitForURL(matches(origin));
  await connected(page);
  await page.goForward();
  await page.waitForURL(matches(href));
  await connected(page);
  await page.reload({ waitUntil: 'domcontentloaded' });
  await connected(page);
  const back = page.locator('#track-return');
  await back.waitFor({ state: 'visible' });
  assert.equal(comparable(await back.getAttribute('href')), origin, `${name}: wrong return destination`);
  assert(await page.locator(`a[href="${nav}"][aria-current="page"]`).count(), `${name}: active nav mismatch`);
  if (evidence) await page.screenshot({ path: join(evidence, `${engine}-${page.viewportSize().width}-${name}-detail.png`) });
  await back.click();
  await page.waitForURL(matches(origin));
  await connected(page);
  checks.push({ name, width: page.viewportSize().width, return: 'visible link + history + reload' });
  if (name === 'recovery-filter') {
    assert.equal(await page.locator('#quarantine-query').inputValue(), 'forró');
    assert.equal(await page.locator('#quarantine-availability').inputValue(), 'ready');
  }
}
async function searchRecovery(page, name, route, options) {
  await visit(page, route);
  const opening = options.open && page.locator(options.open);
  const input = page.locator(options.input);
  if (opening && await opening.count() && !(await input.isVisible())) {
    await opening.click();
    await input.waitFor({ state: 'visible', timeout: 5000 });
  }
  if (!(await input.isVisible())) {
    unavailable.push(`${name} ${page.viewportSize().width}: search panel not visible`);
    return;
  }
  await input.fill('zzzz-beatgrid-no-matching-result-zzzz');
  await page.locator(options.status).filter({ hasText: options.message }).waitFor({ state: 'visible' });
  const clear = page.locator(options.clear);
  await clear.focus();
  await clear.press('Enter');
  await clear.waitFor({ state: 'detached' });
  await page.waitForFunction(selector => {
    const field = document.querySelector(selector);
    return field?.value === '' && document.activeElement === field;
  }, options.input);
  checks.push({ name, width: page.viewportSize().width, return: 'empty search clears and restores focus' });
}
async function panelDrilldown(page) {
  await visit(page, '/painel');
  await page.locator('#dashboard-kpis').waitFor({ state: 'visible' });
  for (const selector of ['#dashboard-genres a[href*="genre_folder="]', '#dashboard-kpis a[href="/?confidence=high"]', '#dashboard-kpis a[href="/?confidence=low"]']) {
    const link = page.locator(selector).first();
    if (!(await link.count()) && selector.includes('genre_folder=')) {
      unavailable.push(`panel ${page.viewportSize().width}: no genre sample`);
      continue;
    }
    await link.waitFor({ state: 'visible' });
    const href = await link.getAttribute('href');
    const label = await link.getAttribute('aria-label');
    const count = label?.match(/(\d+ faixas?)$/)?.[1];
    assert(count, 'Panel link has no accessible count');
    await link.click();
    await page.waitForURL(matches(href));
    await connected(page);
    assert.equal((await page.locator('#library-workspace header [role="status"]').innerText()).trim(), count);
    await page.goBack();
    await page.waitForURL(matches('/painel'));
    await connected(page);
    await page.locator('#dashboard-kpis').waitFor({ state: 'visible' });
    checks.push({ name: 'panel-drilldown', width: page.viewportSize().width, filter: new URL(href, base).search, count });
  }
}
async function discover(page, route, prefix, predicate = async () => true) {
  await visit(page, route);
  const candidates = [...new Set(await page.locator(`main a[href^="${prefix}"]`).evaluateAll((links) => links.map(link => link.getAttribute('href'))))];
  for (const candidate of candidates.slice(0, 20)) {
    await visit(page, candidate);
    if (await predicate(page)) return candidate;
  }
  return null;
}
try {
  const discovery = await browser.newPage({ viewport: viewports[0] });
  const set = await discover(discovery, '/set', '/set/', async p => !!(await p.locator('main a[href^="/track/"]').count()));
  const recording = await discover(discovery, '/sets-online', '/sets-online/', async p => !!(await p.locator('main a[href^="/track/"]').count()));
  await discovery.close();
  for (const viewport of viewports) {
    const page = await browser.newPage({ viewport, reducedMotion: 'reduce' });
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await panelDrilldown(page);
    await roundTrip(page, 'review', '/revisao?aba=classifications', '/revisao', { key: 'from', value: 'review' });
    await roundTrip(page, 'imports', '/importados', '/importados', { key: 'from', value: 'imports' });
    await roundTrip(page, 'recovery', '/resgate', '/resgate', { key: 'from', value: 'rescue' });
    await visit(page, '/resgate');
    if (await page.locator('#quarantine-search').count()) {
      await roundTrip(page, 'recovery-filter', '/resgate', '/resgate', { key: 'from', value: 'rescue' }, async p => {
        await p.locator('#quarantine-query').fill('forró');
        await p.locator('#quarantine-availability').selectOption('ready');
        await p.waitForURL(matches('/resgate?availability=ready&query=forr%C3%B3'));
      });
    } else unavailable.push(`recovery-filter ${viewport.width}: no quarantine rows`);
    if (recording) await roundTrip(page, 'recording', recording, '/sets-online', { key: 'from', value: 'recording' });
    else unavailable.push(`recording ${viewport.width}: no matched recording`);
    if (set) await roundTrip(page, 'set', set, '/set', { key: 'set_id', value: new URL(set, base).pathname.split('/').pop() });
    else unavailable.push(`set ${viewport.width}: no populated set`);
    if (set) await searchRecovery(page, 'planner-search', set, {
      open: '#set-find-track', input: '#track-search-input', clear: '#set-search-clear',
      status: '#set-search-empty', message: 'Nenhuma faixa encontrada'
    });
    if (viewport.width >= 1024) await searchRecovery(page, 'booth-search', '/discotecagem', {
      input: '#dj-lib-query', clear: '#dj-lib-clear', status: '#dj-lib-search-status',
      message: 'Nenhuma faixa corresponde à busca'
    });
    assert.deepEqual(errors, [], `JavaScript errors at ${viewport.width}`);
    await page.close();
  }
  assert(checks.length > 0, 'No real-data journeys exercised');
  console.log(JSON.stringify({ engine, checks, unavailable }, null, 2));
} finally {
  await browser.close();
}
