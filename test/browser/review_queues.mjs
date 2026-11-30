// Started by review_queues.exs against isolated, rollback-only fixtures.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { join } from 'node:path';

const require = createRequire(import.meta.url);
const browsers = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const base = process.env.BEATGRID_FIXTURE_URL;
const phase = process.argv[2];
assert(base && ['empty', 'populated', 'comparison'].includes(phase), 'Start with the review queue fixture');

async function visit(page, path) {
  await page.goto(base + path);
  await page.locator('[data-phx-main].phx-connected').waitFor();
}

async function inspect(page, engine, width, name) {
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  if (process.env.BEATGRID_SCREENSHOTS) {
    await page.screenshot({path: join(process.env.BEATGRID_SCREENSHOTS, `${name}-${phase}-${engine}-${width}.png`)});
  }
}

async function assertSideBySide(items, message) {
  await items.nth(1).waitFor();
  // A single layout read keeps both rectangles on the same frame during a LiveView patch.
  const [first, second] = await items.evaluateAll(nodes => nodes.slice(0, 2).map(node => {
    const { top, left, right, width, height } = node.getBoundingClientRect();
    return { top, left, right, width, height };
  }));
  assert.ok(first.width > 0 && first.height > 0 && second.width > 0 && second.height > 0, message);
  assert.equal(first.top, second.top, message);
  assert.ok(first.right <= second.left, message);
}

async function review(page, engine, width) {
  await visit(page, '/revisao?aba=auditoria');
  const empty = page.locator('#review-empty');
  assert.equal(await empty.locator('h2').innerText(), 'Nenhum alerta de auditoria');
  const next = empty.getByRole('link');
  await next.focus();
  assert.equal(await next.evaluate(el => getComputedStyle(el).outlineStyle), 'solid');
  await inspect(page, engine, width, 'review');
  if (phase === 'empty') {
    assert.equal(await next.innerText(), 'Voltar à biblioteca');
    await next.press('Enter');
    await page.waitForURL(u => u.pathname === '/');
    const search = page.locator('#library-search-input');
    await search.fill('Gravação ausente');
    await page.locator('#library-empty-clear').press('Enter');
    await page.locator('#library-empty-clear').waitFor({state: 'detached'});
    await page.waitForFunction(() => document.activeElement.id === 'library-search-input');
    assert.equal(await search.inputValue(), '');
    await page.goBack();
    await empty.waitFor();
    return;
  }

  assert.equal(await next.innerText(), 'Revisar 2 classificações');
  await next.press('Enter');
  await page.waitForURL(u => u.searchParams.get('aba') === 'classifications');
  const suggestion = page.locator('#review-decisions button[phx-click=toggle_select]').first();
  await suggestion.waitFor();
  await page.waitForFunction(() => document.activeElement.id === 'review-decisions');
  await suggestion.press('Enter');
  const selection = page.locator('#review-selection');
  await page.waitForFunction(() => /1\s+selecionada nesta fila/.test(document.getElementById('review-selection').innerText));
  await page.locator('nav a[href*="aba=renames"]').press('Enter');
  await empty.waitFor();
  assert.equal(await empty.locator('h2').innerText(), 'Nenhuma renomeação pendente');
  await next.press('Enter');
  await page.waitForURL(u => u.searchParams.get('aba') === 'classifications');
  assert.match(await selection.innerText(), /1\s+selecionada nesta fila/);
  if (width >= 3000) {
    const cards = page.locator('#review-decisions article');
    await assertSideBySide(cards, 'Wide queues place two independent decisions in the same row');
    const secondCard = cards.nth(1);
    const reject = secondCard.locator('button[phx-click=reject]');
    await reject.press('Enter');
    const heading = page.getByRole('heading', {name: 'Sugestões rejeitadas'});
    await heading.waitFor();
    const rejected = heading.locator('xpath=following-sibling::article[1]');
    const rejectedBox = await rejected.boundingBox();
    const headingBox = await heading.boundingBox();
    assert.ok(rejectedBox.y >= headingBox.y + headingBox.height - 1);
    const previousCard = heading.locator('xpath=preceding-sibling::article[1]');
    // Option-Tab includes links in WebKit's default macOS navigation mode.
    await previousCard.locator('button[phx-click=reject]').press(engine === 'webkit' ? 'Alt+Tab' : 'Tab');
    assert.ok(await rejected.evaluate(el => el.contains(document.activeElement)), 'Tab enters the rejected group in reading order');
    await rejected.locator('button[phx-click=reject]').press('Enter');
    await heading.waitFor({state: 'hidden'});
  }
  await inspect(page, engine, width, 'classifications');
  await page.goBack();
  await empty.waitFor();
  const headerTab = page.locator('nav a[href*="aba=classifications"]');
  await headerTab.press('Enter');
  await suggestion.waitFor();
  assert.ok(await headerTab.evaluate(el => el === document.activeElement), 'Normal tab navigation keeps its own focus');
}

async function duplicates(page, engine, width) {
  await visit(page, '/dedup');
  const region = page.locator('#duplicate-decisions');
  if (phase === 'empty') {
    const empty = region.locator('#dedup-empty');
    const recovery = empty.getByRole('link');
    const title = await empty.locator('h2').boundingBox();
    const link = await recovery.boundingBox();
    assert.ok(link.y >= title.y && link.y - title.y - title.height <= 12);
    assert.equal(await page.locator('button[phx-click=scan]').count(), 1);
    await recovery.focus();
    await inspect(page, engine, width, 'duplicates');
    await recovery.press('Enter');
    await page.waitForURL(u => u.pathname === '/resgate' && u.hash === '#quarentena');
    await page.goBack();
    await empty.waitFor();
    return;
  }

  const group = region.getByRole('article');
  const copies = group.getByRole('radio');
  assert.equal(await copies.count(), 2);
  if (width >= 3000) {
    await assertSideBySide(copies, 'Compare both keeper choices on one horizontal track');
  }
  const qualityFilter = group.getByRole('checkbox', {name: /Só diferenças/});
  const quality = group.locator('.copy-quality');
  assert.equal(await quality.getByText('Pasta', {exact: true}).count(), 2);
  await qualityFilter.press('Space');
  assert.ok(await qualityFilter.isChecked());
  assert.equal(await quality.locator('dt:visible').filter({hasText: /^Pasta$/}).count(), 0);
  assert.equal(await quality.locator('dt:visible').filter({hasText: /^Bitrate$/}).count(), 2);
  const alternate = group.locator('input[type=radio]:not(:checked)');
  const selectedId = await alternate.getAttribute('id');
  await alternate.press('Space');
  await page.waitForFunction(id => document.getElementById(id).checked, selectedId);
  assert.ok(await qualityFilter.isChecked(), 'Comparing a different keeper keeps the filter');
  assert.equal(await quality.locator('dt:visible').filter({hasText: /^Pasta$/}).count(), 0);
  await inspect(page, engine, width, 'duplicates');
  const resolve = group.locator('button[phx-click=resolve]');
  const prompt = page.waitForEvent('dialog').then(async dialog => {
    assert.match(dialog.message(), /mover 1 cópia para a quarentena/);
    await dialog.dismiss();
  });
  await Promise.all([prompt, resolve.press('Enter')]);
  await qualityFilter.press('Space');
  assert.equal(await quality.locator('dt:visible').filter({hasText: /^Pasta$/}).count(), 2);
  assert.ok(await group.isVisible());
  assert.ok(await page.locator('#' + selectedId).isChecked());
}

async function compareGroupSizes(page, engine, width) {
  await visit(page, '/dedup');
  for (const [title, count] of [['Sina', 2], ['Flor do sertão', 4], ['Luar do terreiro', 6]]) {
    const group = page.getByRole('article', {name: new RegExp(title)});
    const copies = group.locator('.duplicate-copy');
    assert.equal(await copies.count(), count);
    await copies.first().scrollIntoViewIfNeeded();
    const boxes = await copies.evaluateAll(nodes => nodes.map(node => {
      const { x, y, width, height } = node.getBoundingClientRect();
      return { x, y, width, height };
    }));
    const columns = boxes.filter(box => Math.abs(box.y - boxes[0].y) < 2).length;
    const groupWidth = (await group.boundingBox()).width;
    console.log(engine, width, count, 'copies', columns, 'columns', Math.round(groupWidth), 'px group');
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    if (process.env.BEATGRID_SCREENSHOTS && engine === 'chromium') {
      await page.screenshot({path: join(process.env.BEATGRID_SCREENSHOTS, 'compare-' + count + '-' + width + '.png')});
    }
    if (count === 2) assert.ok(groupWidth <= 1600, 'A pair should remain within reading reach');
    if (width === 1280) assert.equal(columns, 2, 'The notebook compares two paths side by side');
    if (width >= 3000 && count > 2) {
      assert.equal(columns, count === 4 ? 4 : 3, 'Four or six recordings form full comparison rows');
    }
    const chooser = copies.last().getByRole('radio');
    await chooser.press('Space');
    const id = await chooser.getAttribute('phx-value-track');
    const resolve = group.locator('button[phx-click="resolve"][phx-value-track="' + id + '"]');
    await resolve.waitFor();
    const path = await copies.last().locator('p.font-mono').innerText();
    if (count > 2) assert.ok((await group.locator('footer').innerText()).includes(path));
    const dialog = page.waitForEvent('dialog').then(async prompt => {
      assert.ok(prompt.message().includes(path), 'The confirmation names the copy chosen from this group');
      await prompt.dismiss();
    });
    await Promise.all([dialog, resolve.press('Enter')]);
  }
}

for (const engine of ['chromium', 'webkit']) {
  const browser = await browsers[engine].launch();
  try {
    for (const [width, height] of [[390, 844], [1280, 720], [3440, 1440]]) {
      const page = await browser.newPage({viewport: {width, height}, reducedMotion: 'reduce'});
      page.setDefaultTimeout(5000);
      const errors = [];
      page.on('pageerror', error => errors.push(error.message));
      if (phase === 'comparison') {
        await compareGroupSizes(page, engine, width);
      } else {
        await review(page, engine, width);
        await duplicates(page, engine, width);
      }
      assert.deepEqual(errors, []);
      console.log(engine, width, height, phase, 'review and duplicate queues passed');
      await page.close();
    }
  } finally {
    await browser.close();
  }
}
