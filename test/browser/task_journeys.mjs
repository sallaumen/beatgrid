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
async function libraryReturn(page) {
  // A second-page row catches fixes that only scroll through the initial DOM.
  const route = '/?bpm_min=80&dir=desc&sort=bpm';
  await visit(page, route);
  const rows = page.locator('#library-rows [id^="library-track-"]');
  const sentinel = page.locator('#library-sentinel');
  const firstPage = await rows.count();
  if (firstPage === 0) {
    unavailable.push(`library return ${page.viewportSize().width}: no tracks matching this filter`);
    return;
  }
  const hasMore = await sentinel.count() > 0;
  if (hasMore) {
    await sentinel.scrollIntoViewIfNeeded();
    await rows.nth(firstPage).waitFor({ state: 'attached' });
  } else {
    unavailable.push(`library deep return ${page.viewportSize().width}: only one page in this filter`);
  }
  const row = rows.nth(hasMore ? Math.min(firstPage + 3, (await rows.count()) - 1) : firstPage - 1);
  const rowId = await row.getAttribute('id');
  const title = row.locator('a[href^="/track/"]').first();
  await title.focus();
  await title.press('Enter');
  const detail = page.locator('#track-return');
  await detail.waitFor();
  const detailUrl = page.url();
  const verifyReturn = async () => {
    await connected(page);
    await page.waitForFunction(id => {
      const link = document.getElementById(id)?.querySelector('a[href^="/track/"]');
      if (!link || document.activeElement !== link) return false;
      const bounds = link.getBoundingClientRect();
      const pane = document.getElementById('library-rows').getBoundingClientRect();
      const hit = document.elementFromPoint(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2);
      return link.contains(hit) && bounds.top >= Math.max(0, pane.top) &&
        bounds.bottom <= Math.min(innerHeight, pane.bottom) + 1;
    }, rowId, { timeout: 10_000 });
    const query = new URL(page.url()).searchParams;
    for (const [name, value] of new URL(route, base).searchParams) {
      assert.equal(query.get(name), value);
    }
  };
  await page.goBack();
  await verifyReturn();
  await page.goForward();
  await page.waitForURL(matches(detailUrl));
  await page.reload({ waitUntil: 'domcontentloaded' });
  await connected(page);
  await detail.click();
  await verifyReturn();
  const outline = await page.locator(':focus').evaluate(element => {
    const style = getComputedStyle(element);
    return style.outlineStyle !== 'none' && parseFloat(style.outlineWidth) >= 2;
  });
  assert(outline, 'The returned track needs a visible focus mark after a pointer return');
  if (evidence) await page.screenshot({ path: join(evidence, `${engine}-${page.viewportSize().width}-library-return.png`) });
  await page.keyboard.press('Tab');
  const markCleared = await page.locator(`#${rowId} a[href^="/track/"]`).first().evaluate(link =>
    document.activeElement !== link && getComputedStyle(link).outlineStyle === 'none');
  assert(markCleared, 'The focus mark should follow the keyboard away from the restored track');
  checks.push({ name: hasMore ? 'library-deep-return' : 'library-return', width: page.viewportSize().width, return: 'same visible and focused track after history and detail reload' });
}

async function libraryFilterFocus(page) {
  for (const view of ['collection', 'mix']) {
    await visit(page, view === 'mix' ? '/?view=mix&bpm_min=100&gold=true' : '/?bpm_min=100&gold=true');
    const toggle = page.getByRole('button', { name: 'Filtros', exact: true });
    if (view === 'mix' && await toggle.getAttribute('aria-expanded') === 'true') {
      await toggle.press('Enter');
      await page.locator('#library-filter-panel').waitFor({ state: 'hidden' });
    }
    const gold = page.locator('#library-remove-gold');
    const bpm = page.locator('#library-remove-bpm');
    await gold.focus();
    await page.keyboard.press('Enter');
    await gold.waitFor({ state: 'detached' });
    assert(await bpm.evaluate(el => document.activeElement === el), 'Focus should stay with remaining filters');
    await page.keyboard.press('Enter');
    await bpm.waitFor({ state: 'detached' });

    const mode = page.locator('#library-filter-section-' + view);
    assert(await mode.evaluate(el => document.activeElement === el && el.getClientRects().length > 0),
      `Removing the final filter should focus the visible ${view} control`);
  }
  checks.push({ name: 'library-filter-focus', width: page.viewportSize().width });
}

async function libraryNotebookControls(page) {
  await visit(page, '/');
  const field = page.getByLabel('Ordenar por', { exact: true });
  assert(await field.isVisible(), 'Notebook sorting must include fields omitted from the table');
  await field.selectOption('energy');
  await page.waitForURL(matches('/?dir=asc&sort=energy'));
  await page.getByRole('button', { name: 'Inverter ordem', exact: false }).click();
  await page.waitForURL(matches('/?dir=desc&sort=energy'));
  await field.selectOption('loudness');
  await page.waitForURL(matches('/?dir=asc&sort=loudness'));
  checks.push({ name: 'library-notebook-sort', width: page.viewportSize().width });

  const triggerId = await page.locator('#library-rows').evaluate(pane => {
    const bottom = Math.min(innerHeight, pane.getBoundingClientRect().bottom);
    return [...pane.querySelectorAll('[id^="library-folder-trigger-"]')].filter(button => {
      const rect = button.getBoundingClientRect();
      return rect.top >= pane.getBoundingClientRect().top && rect.bottom <= bottom;
    }).at(-1)?.id;
  });
  if (!triggerId) {
    unavailable.push('Notebook folder menu: no visible tracks');
    return;
  }
  const trigger = page.locator('#' + triggerId);
  await trigger.focus();
  const pane = page.locator('#library-rows');
  const scrollBefore = await pane.evaluate(list => list.scrollTop);
  await trigger.press('Enter');
  const menu = page.getByRole('group', { name: 'Mover para outra pasta' });
  await menu.waitFor();
  assert(await menu.evaluate(el => {
    const rect = el.getBoundingClientRect();
    const bounds = el.closest('#library-rows').getBoundingClientRect();
    return rect.height > 0 && rect.top >= bounds.top - 1 && rect.bottom <= bounds.bottom + 1;
  }), 'The folder chooser must open inside the visible crate');
  assert.equal(await pane.evaluate(list => list.scrollTop), scrollBefore, 'Opening choices moved the tracks');
  await page.keyboard.press('Escape');
  await menu.waitFor({ state: 'detached' });
  assert(await trigger.evaluate(el => document.activeElement === el), 'Escape must return to the folder cell');
  checks.push({ name: 'library-folder-at-edge', width: page.viewportSize().width });
}

async function curateFromLibrary(page) {
  if (page.viewportSize().width === 1280) await libraryNotebookControls(page);
  await visit(page, '/?bpm_min=80&dir=desc&sort=bpm');
  const rows = page.locator('#library-rows [id^="library-track-"]');
  if (await rows.count() < 3) {
    unavailable.push(`curation ${page.viewportSize().width}: fewer than three tracks match the filter`);
    return;
  }
  const row = rows.nth(1);
  const nextId = (await rows.nth(2).getAttribute('id')).slice('library-track-'.length);
  const trigger = row.getByRole('button', { name: /^Ações de / });
  await trigger.focus();
  await trigger.press('Enter');
  const scores = row.getByRole('toolbar', { name: 'Nota da faixa' });
  const saved = scores.locator('[aria-pressed=true]');
  const savedValue = await saved.getAttribute('phx-value-n');
  await page.waitForFunction(() => document.activeElement?.matches('[role=toolbar] [aria-pressed=true]'));
  await page.keyboard.press('Home');
  await page.keyboard.press('ArrowRight');
  assert.equal(await page.locator(':focus').getAttribute('phx-value-n'), '1');
  await page.keyboard.press('ArrowDown');
  assert.equal(await page.locator(':focus').getAttribute('phx-value-n'), '7');
  assert.equal(await saved.getAttribute('phx-value-n'), savedValue, 'Exploring scores changed the saved value');
  // macOS WebKit uses Option+Tab to include links and buttons in normal traversal.
  await page.keyboard.press(engine === 'webkit' ? 'Alt+Tab' : 'Tab');
  const menu = row.locator('[id^="library-row-actions-"]');
  assert(await menu.evaluate(panel =>
    panel.contains(document.activeElement) && !document.activeElement.closest('[role=toolbar]')
  ), 'One keyboard stop should reach another action in the same menu');
  await page.keyboard.press('Escape');
  await scores.waitFor({ state: 'detached' });
  assert(await trigger.evaluate(element => document.activeElement === element));
  checks.push({ name: 'library-score-keyboard', width: page.viewportSize().width, return: 'one keyboard stop, no write while exploring, focus returns to row' });

  const pane = page.locator('#library-rows');
  const bottomTrigger = await pane.evaluate(list => {
    const bottom = Math.min(list.getBoundingClientRect().bottom, innerHeight);
    const top = Math.max(list.getBoundingClientRect().top, 0);
    return [...list.querySelectorAll('[id^="library-row-trigger-"]')].filter(button => {
      const rect = button.getBoundingClientRect();
      return rect.top >= top && rect.bottom <= bottom;
    }).at(-1)?.id;
  });
  assert(bottomTrigger, 'No visible row action at the edge of the list');
  await page.locator('#' + bottomTrigger).click();
  const clear = pane.getByRole('button', { name: 'Sem nota', exact: true });
  await clear.waitFor();
  assert(await clear.evaluate(button => {
    const rect = button.getBoundingClientRect();
    return button.contains(document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2));
  }), 'The last visible row should expose the clear action inside the list');
  if (evidence) await page.screenshot({ path: join(evidence, `${engine}-${page.viewportSize().width}-row-rating.png`) });
  await page.keyboard.press('Escape');
  await clear.waitFor({ state: 'detached' });
  checks.push({ name: 'library-score-bottom-row', width: page.viewportSize().width, return: 'clear action reachable at the edge of the list' });

  await row.locator('a[href^="/track/"]').first().click();
  await connected(page);
  const artist = page.getByRole('button', { name: 'Editar Artista', exact: true });
  await artist.press('Enter');
  await page.getByRole('textbox', { name: 'Artista', exact: true }).press('Escape');
  await page.waitForFunction(() => document.activeElement?.getAttribute('aria-label') === 'Editar Artista');
  checks.push({ name: 'track-cancel-editor', width: page.viewportSize().width, return: 'Escape returns to the edit control' });
  // Set the explicit section through its link even on the stacked phone layout.
  const sectionLink = page.locator('a[href="#track-curation"]').filter({ visible: true }).first();
  await sectionLink.click();
  const next = page.locator('#track-library-next');
  await page.waitForFunction(() => document.getElementById('track-library-next')?.hash === '#track-curation');
  const href = new URL(await next.getAttribute('href'), base);
  assert.equal(href.pathname, '/track/' + nextId);
  const crate = new URL(href.searchParams.get('library'), base);
  assert.equal(crate.searchParams.get('focus'), nextId);
  assert.equal(crate.searchParams.get('sort'), 'bpm');
  assert.equal(crate.searchParams.get('dir'), 'desc');
  assert.equal(crate.searchParams.get('bpm_min'), '80');
  await next.click();
  await page.waitForURL(url => url.pathname === href.pathname && url.hash === '#track-curation');
  await connected(page);
  assert(await page.locator('#player-audio').evaluate(audio => audio.paused));
  await page.locator('#track-return').click();
  await connected(page);
  await page.waitForFunction(id => document.activeElement?.id === 'library-title-' + id, nextId);
  checks.push({ name: 'library-adjacent-detail', width: page.viewportSize().width, return: 'same section and filter, silent audio, return to the new track' });
}

async function settingsDraft(page) {
  await visit(page, '/ajustes');
  const field = page.locator('#ajuste-value-target_lufs');
  const audio = page.locator('#ajustes-select-audio');
  const curation = page.locator('#ajustes-select-curation');
  if (await audio.isVisible()) await audio.click();
  const saved = await field.inputValue();
  const draft = Number(saved) === -12.5 ? '-13.5' : '-12.5';
  await field.fill(draft);
  if (await curation.isVisible()) {
    await curation.click();
    await field.waitFor({ state: 'hidden' });
    await audio.click();
  } else {
    // At phone width the groups are consecutive sections in a single view.
    await page.locator('#ajuste-value-gold_view_threshold').focus();
  }
  await field.waitFor({ state: 'visible' });
  assert.equal(await field.inputValue(), draft);
  await page.locator('#ajuste-pending-target_lufs').filter({ hasText: 'Não salvo' }).waitFor();
  if (evidence) await page.screenshot({ path: join(evidence, `${engine}-${page.viewportSize().width}-settings-draft.png`) });
  // A separate visit verifies that editing alone did not write the preference.
  const other = await browser.newPage({ viewport: page.viewportSize() });
  try {
    await visit(other, '/ajustes?origem=volume');
    assert.equal(await other.locator('#ajuste-value-target_lufs').inputValue(), saved);
  } finally {
    await other.close();
  }
  const discard = page.locator('#ajuste-discard-target_lufs');
  await discard.focus();
  await discard.press('Enter');
  await page.waitForFunction(value => {
    const field = document.getElementById('ajuste-value-target_lufs');
    return field?.value === value && document.activeElement === field;
  }, saved);
  checks.push({ name: 'settings-unsaved-edit', width: page.viewportSize().width, return: 'draft kept locally, effective preference preserved' });
}

async function maintenanceJobs(page) {
  await visit(page, '/manutencao#maintenance-gain');
  const jobs = page.locator('#maintenance-gain a[href*="worker=GainApplyWorker"]');
  await jobs.click();
  await connected(page);
  assert.equal(await page.locator('#worker-filter').inputValue(), 'GainApplyWorker');
  const back = page.locator('#jobs-context-link');
  assert.equal(new URL(await back.getAttribute('href'), base).hash, '#maintenance-gain');
  await page.reload({ waitUntil: 'domcontentloaded' });
  await connected(page);
  await back.click();
  await connected(page);
  await page.waitForFunction(() => document.querySelector('#maintenance-volume')?.dataset.selected === 'true' &&
    document.activeElement?.id === 'maintenance-gain');
  if (evidence) await page.screenshot({ path: join(evidence, `${engine}-${page.viewportSize().width}-maintenance-gain.png`) });
  checks.push({ name: 'maintenance-task-origin', width: page.viewportSize().width, return: 'filtered jobs to the focused gain operation' });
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
    await libraryFilterFocus(page);
    await curateFromLibrary(page);
    await settingsDraft(page);
    await maintenanceJobs(page);
    await libraryReturn(page);
    await searchRecovery(page, 'library-search', '/', {
      input: '#library-search-input', clear: '#library-empty-clear',
      status: '#library-rows', message: 'Nenhuma faixa com esses filtros'
    });
    await panelDrilldown(page);
    await roundTrip(page, 'review', '/revisao?aba=classifications', '/revisao', { key: 'from', value: 'review' });
    await roundTrip(page, 'imports', '/importados', '/importados', { key: 'from', value: 'imports' });
    await roundTrip(page, 'recovery', '/resgate', '/resgate', { key: 'from', value: 'rescue' });
    await visit(page, '/resgate');
    if (await page.locator('#quarantine-search').count()) {
      await searchRecovery(page, 'quarantine-search', '/resgate', {
        input: '#quarantine-query', clear: '#clear-quarantine-filter',
        status: '#quarentena', message: 'Nenhuma faixa corresponde à busca e aos filtros'
      });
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
