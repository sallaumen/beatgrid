// Run through set_timeline.exs so playback and edits stay in the disposable library.
import assert from 'node:assert/strict';
import { mkdir } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { join } from 'node:path';

const { chromium, webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const fixture = JSON.parse(process.argv[2]);
const output = process.env.BEATGRID_EVIDENCE_DIR;
if (output) await mkdir(output, { recursive: true });

async function openSet(page, id) {
  await page.goto(new URL('/set/' + id, fixture.url).href);
  await page.locator('[data-phx-main].phx-connected').waitFor();
}

function row(page, id) {
  return page.locator('#set-track-' + id);
}

async function hit(element) {
  // Playwright's click/press can scroll a hidden action into view and mask a broken layout.
  // Panels a wide desk opens by itself can still be settling, so give the layout a moment.
  for (let left = 20; ; left--) {
    const reachable = await element.evaluate(el => {
      const { x, y, width, height } = el.getBoundingClientRect();
      return width > 0 && height > 0 && el.contains(document.elementFromPoint(x + width / 2, y + height / 2));
    });
    if (reachable) return;
    assert(left > 0, 'Expected control to be visible and unobstructed');
    await element.page().waitForTimeout(100);
  }
}

async function waitForFocus(page, element) {
  const id = await element.getAttribute('id');
  assert(id, 'Keyboard target should expose a stable ID');
  await page.waitForFunction(id => document.activeElement?.id === id, id);
  await hit(element);
}

async function screenshot(page, suffix) {
  if (output && page.context().browser().browserType().name() === 'chromium') {
    await page.screenshot({ path: join(output, 'roteiro-' + page.viewportSize().width + '-' + suffix + '.png') });
  }
}

async function shortSets(page) {
  await openSet(page, fixture.empty);
  assert.equal(await page.locator('#set-track-scroll li').count(), 0);
  assert.equal(await page.locator('#set-passage-map:visible').count(), 0);
  await page.locator('#set-find-track').press('Enter');
  await waitForFocus(page, page.locator('#track-search-input'));

  await openSet(page, fixture.single);
  await hit(row(page, fixture.tracks[0]).getByRole('link').first());
  assert.equal(await page.locator('#set-passage-map:visible').count(), 0);
}

async function visitLandmarks(page) {
  const ids = [fixture.tracks[0], fixture.tracks[30], fixture.tracks.at(-1)];
  const timeline = page.locator('#set-running-order');
  const stops = timeline.locator('[data-route-track]');
  assert.deepEqual(await stops.evaluateAll(items => items.map(item => item.dataset.routeTrack)), fixture.tracks);
  const inOrder = n => stops.nth(n - 1);
  assert.equal(await inOrder(1).locator('[data-route-time]').innerText(), '0:00');
  assert.equal(await inOrder(31).locator('[data-route-time]').innerText(), '58:45');
  assert.match(await inOrder(31).innerText(), /Respiro/);
  assert.match(await inOrder(30).innerText(), /Em sequência/);
  assert.equal(await inOrder(33).locator('[data-route-time]').innerText(), '—');
  assert.equal(await stops.evaluateAll(items => items.filter(item => item.tabIndex === 0).length), 1);

  for (const [index, id] of ids.entries()) {
    const landmark = page.locator('[data-landmark="' + id + '"]');
    await hit(landmark);
    await landmark.press('Enter');
    const target = index === 0 ? page.locator('#set-position-' + id) : row(page, id).locator('[data-passage-target]');
    await waitForFocus(page, target);
    const current = timeline.locator('[aria-current="true"]');
    assert.equal(await current.getAttribute('data-route-track'), id);
    assert.equal(await current.getAttribute('tabindex'), '0');
    await hit(current);
    await screenshot(page, ['abertura', 'meio', 'fim'][index]);
  }

  const lastStop = timeline.locator('[data-route-track="' + ids[2] + '"]');
  await lastStop.focus();
  await lastStop.press('Home');
  assert.equal(await page.evaluate(() => document.activeElement?.dataset.routeTrack), ids[0]);
  await page.keyboard.press('End');
  assert.equal(await page.evaluate(() => document.activeElement?.dataset.routeTrack), ids[2]);
  await page.keyboard.press('ArrowUp');
  assert.equal(await page.evaluate(() => document.activeElement?.dataset.routeTrack), fixture.tracks.at(-2));
  await page.keyboard.press('Enter');
  await waitForFocus(page, row(page, fixture.tracks.at(-2)).locator('[data-passage-target]'));
}

async function findInTimeline(page) {
  const search = page.locator('#set-running-search');
  const results = page.locator('#set-running-order [data-route-track]:visible');
  await search.fill('joao marines');
  await page.waitForFunction(() => [...document.querySelectorAll('#set-running-order [data-route-track]')]
    .filter(item => item.getClientRects().length).length === 1);
  assert.equal(await results.getAttribute('data-route-track'), fixture.tracks[30]);
  await screenshot(page, 'busca-no-roteiro');
  await search.press('Enter');
  await waitForFocus(page, row(page, fixture.tracks[30]).locator('[data-passage-target]'));
  await search.fill('ausente no roteiro');
  await page.locator('#set-search-result').filter({ hasText: 'Nenhuma faixa' }).waitFor();
  assert.equal(await results.count(), 0);
  await search.press('Enter');
  await waitForFocus(page, search);
  await search.press('Escape');
  assert.equal(await search.inputValue(), '');
  await page.waitForFunction(count => [...document.querySelectorAll('#set-running-order [data-route-track]')]
    .filter(item => item.getClientRects().length).length === count, fixture.tracks.length);
  assert.deepEqual(await results.evaluateAll(items => items.map(item => item.dataset.routeTrack)), fixture.tracks);
  await waitForFocus(page, page.locator('#set-running-order [aria-current="true"]'));
  assert.equal(await page.evaluate(() => document.activeElement.dataset.routeTrack), fixture.tracks[30]);
}

async function findTrio(page, wide) {
  const search = page.locator('#set-running-search');
  const choice = page.locator('#set-passage-choice');
  const visible = page.locator('#set-running-order [data-route-track]:visible');
  if (wide) {
    for (const [query, expected] of [
      ['Trio 1', fixture.tracks.slice(0, 3)],
      ['Trio 12', fixture.tracks.slice(33, 36)],
      ['Trio 21', fixture.tracks.slice(60)],
      ['Trio 121', []],
      ['baiao-34.mp3', [fixture.tracks[33]]],
      ['Trio Nordestino', fixture.tracks.filter((_, i) => i % 5 === 1)],
      ['Trio 12 marines', [fixture.tracks[35]]],
    ]) {
      await search.fill(query);
      assert.deepEqual(await visible.evaluateAll(items => items.map(item => item.dataset.routeTrack)), expected, query);
      if (query === 'Trio 21') assert.match(await page.locator('[data-trio-heading]:visible').innerText(), /1 de 3 faixas/);
    }
    const heading = page.locator('[data-trio-heading]:visible');
    assert.equal(await heading.count(), 1);
    assert.match(await heading.innerText(), /Trio 12/);
    assert.match(await heading.innerText(), /Andamento em subida/);
    await search.press('Enter');
    await waitForFocus(page, row(page, fixture.tracks[35]).locator('[data-passage-target]'));
    await search.fill('');
  } else {
    for (const [number, expected] of [[1, fixture.tracks.slice(0, 3)], [12, fixture.tracks.slice(33, 36)], [21, fixture.tracks.slice(60)]]) {
      const options = choice.locator('optgroup[label="Trio ' + number + '"] option');
      assert.deepEqual(await options.evaluateAll(items => items.map(item => item.value)), expected);
    }
    await choice.selectOption(fixture.tracks[33]);
    await page.getByRole('button', { name: 'Ir à passagem escolhida' }).press('Enter');
    await waitForFocus(page, row(page, fixture.tracks[33]).locator('[data-passage-target]'));
  }
}

async function locate(page, id, wide) {
  if (wide) {
    await page.locator('[data-route-track="' + id + '"]').press('Enter');
  } else {
    await page.locator('#set-passage-choice').selectOption(id);
    await page.getByRole('button', { name: 'Ir à passagem escolhida' }).press('Enter');
  }
  const target = row(page, id).locator('[data-passage-target]');
  await waitForFocus(page, target);
  return target;
}

async function checkSuperUltrawide(page, referenceEditor) {
  const content = await page.locator('#workspace-content').boundingBox();
  const outline = await page.locator('#set-passage-map').boundingBox();
  const catalog = await page.locator('#set-catalog-tools').boundingBox();
  const editor = await page.locator('#set-track-scroll').boundingBox();
  const left = outline.x - content.x;
  const right = content.x + content.width - catalog.x - catalog.width;
  assert.ok(Math.min(left, right) >= (left + right) / 4 - 2,
    `Unused space should frame the running order and catalog on both sides (left ${left}px, right ${right}px)`);
  assert.ok(left + right <= content.width / 4,
    'At least three quarters of the usable width should serve the running order, editor and tools');
  assert.ok(Math.abs(editor.width - referenceEditor) <= referenceEditor * 0.2,
    'The editor should remain within 20% of its readable 21:9 width');

  const player = page.getByRole('region', { name: 'Reprodutor', exact: true });
  assert.equal(await player.count(), 1);
  const position = player.getByRole('slider', { name: 'Posição na faixa' });
  const toggle = player.getByRole('button', { name: 'Tocar ou pausar' });
  await hit(toggle);
  await hit(position);
  const seek = await position.boundingBox();
  assert.ok(seek.x >= outline.x && seek.x + seek.width <= catalog.x + catalog.width,
    'The playhead should remain within the horizontal reach of the work surface');
  await toggle.press('Enter');
  await page.waitForFunction(() => document.querySelector('#player-audio').paused);
  await position.press('ArrowRight');
  await page.waitForFunction(() => document.querySelector('#player-audio').currentTime >= 1);
  await position.press('Home');
  await page.waitForFunction(() => document.querySelector('#player-audio').currentTime < 0.2);
  await toggle.press('Enter');
  await page.waitForFunction(() => !document.querySelector('#player-audio').paused);
}

async function exercise(page, set, wide, referenceEditor) {
  await openSet(page, set);
  const rows = page.locator('ol[aria-label="Ordem das faixas"] > li');
  // A set past the hour reads as a clock (1h58), beside its track count.
  assert.match(await page.locator('#set-length').innerText(), /^61 faixas · 1h58 de áudio conhecido$/i);
  await row(page, fixture.tracks[0]).getByRole('button', { name: 'Tocar', exact: true }).click();
  await page.waitForFunction(() => document.querySelector('#player-audio').currentTime > 0);

  if (wide) {
    await visitLandmarks(page);
    await findInTimeline(page);
  } else {
    assert.equal(await page.locator('#set-running-order:visible').count(), 0);
  }

  await findTrio(page, wide);

  const mid = fixture.tracks[30];
  // Arriving at a passage lands on its summary; Enter opens the picker in place.
  const passage = await locate(page, mid, wide);
  assert.match(await passage.getAttribute('aria-label'), /: Eco\. Abrir controles$/);
  await passage.press('Enter');
  const technique = row(page, mid).getByRole('combobox', { name: /Transição para/ });
  await waitForFocus(page, technique);
  assert.equal(await technique.inputValue(), 'echo');
  await technique.selectOption('fade');
  await technique.locator('option[value="fade"][selected]').waitFor({ state: 'attached' });
  await screenshot(page, 'edicao');
  const sequence = page.locator('#set-track-scroll');
  const beforeTools = await sequence.boundingBox();

  const plan = page.locator('#set-panel-toggle-plan');
  if (await plan.getAttribute('aria-expanded') !== 'true') await plan.press('Enter');
  await page.locator('#set-find-track').press('Enter');
  const search = page.locator('#track-search-input');
  await waitForFocus(page, search);
  await search.fill(fixture.search);
  const add = page.locator('#set-search-' + fixture.spare).getByRole('button', { name: /Adicionar/ });
  await add.waitFor();
  if (wide) {
    const withTools = await sequence.boundingBox();
    assert.ok(Math.abs(withTools.x - beforeTools.x) <= 2 && Math.abs(withTools.width - beforeTools.width) <= 2,
      'Opening the catalog and planner should keep the passage at the same horizontal position and width');
    await hit(add);
    await hit(plan);
    if (page.viewportSize().width >= 2560) {
      const left = await page.locator('#set-planning-tools').boundingBox();
      const right = await page.locator('#set-catalog-tools').boundingBox();
      assert(left && right && right.x >= left.x + left.width - 1, 'The open catalog and planner should share a row');
    }
  }
  await screenshot(page, 'ferramentas');
  await add.press('Enter');
  await row(page, fixture.spare).waitFor({ state: 'attached' });
  await locate(page, fixture.spare, wide);
  await page.waitForFunction(() => {
    const root = document.documentElement;
    return root.scrollWidth <= innerWidth + 1 && root.scrollHeight <= innerHeight + 1;
  });
  assert(await page.locator('#player-audio').evaluate(el => !el.paused && el.currentTime > 0),
    'Navigating and editing should preserve playback');
  if (page.viewportSize().width === 5120) await checkSuperUltrawide(page, referenceEditor);

  await openSet(page, set);
  assert.deepEqual(await rows.evaluateAll(list => list.map(item => item.id.slice('set-track-'.length))),
    [...fixture.tracks, fixture.spare]);
  assert.match(await page.locator('#set-length').innerText(), /^62 faixas · \dh\d\d de áudio conhecido$/i);
  assert.match(await row(page, mid).locator('[data-passage-target]').getAttribute('aria-label'), /: Fade\. Abrir controles$/);
}

// BEATGRID_BROWSER=webkit runs one engine (CI installs WebKit only).
const engines = Object.entries({ chromium, webkit }).filter(([name]) => name === (process.env.BEATGRID_BROWSER || name));
assert(engines.length, 'Unknown browser: ' + process.env.BEATGRID_BROWSER);
for (const [engine, type] of engines) {
  const browser = await type.launch();
  try {
    let referenceEditor;
    for (const [width, height] of [[1280, 720], [1919, 900], [2560, 1080], [3440, 1440], [5120, 1440]]) {
      const page = await browser.newPage({ viewport: { width, height } });
      page.setDefaultTimeout(8000);
      const errors = [];
      page.on('pageerror', error => errors.push(error.message));
      await shortSets(page);
      await exercise(page, fixture.copies[engine + '-' + width], width >= 1920, referenceEditor);
      if (width === 3440) referenceEditor = (await page.locator('#set-track-scroll').boundingBox()).width;
      assert.deepEqual(errors, []);
      await page.close();
      console.log(engine, width + '×' + height, 'short sets, playback, navigation, editing, lookup and reload passed');
    }
  } finally {
    await browser.close();
  }
}
