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
    // The status now says which search found nothing; the link follows that block.
    const title = await empty.getByRole('status').boundingBox();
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
  if (width >= 1280) {
    await assertSideBySide(group.locator('thead th[scope=col]'), 'Each copy is a column of the same table');
  }
  const qualityFilter = group.getByRole('checkbox', {name: /Só diferenças/});
  const rows = group.locator('tbody tr');
  const visibleRow = label => rows.locator('th:visible').evaluateAll((cells, text) => cells.filter(cell => cell.innerText.trim() === text).length, label);
  assert.ok(await qualityFilter.isChecked(), 'Equal rows start collapsed');
  assert.equal(await visibleRow('Pasta'), 0);
  assert.equal(await visibleRow('Bitrate'), 1);
  assert.equal(await visibleRow('Destino'), 1);
  assert.equal(await rows.filter({hasText: 'Bitrate'}).getByText('▲ melhor').count(), 1, 'The better bitrate says so in text');
  const alternate = group.locator('input[type=radio]:not(:checked)');
  const selectedId = await alternate.getAttribute('id');
  const digit = String(1 + await copies.evaluateAll((nodes, id) => nodes.findIndex(node => node.id === id), selectedId));
  await alternate.press('Space');
  await page.waitForFunction(id => document.getElementById(id).checked, selectedId);
  assert.ok(await qualityFilter.isChecked(), 'Comparing a different keeper keeps the filter');
  assert.equal(await visibleRow('Pasta'), 0);
  await inspect(page, engine, width, 'duplicates');

  const note = group.locator('td details');
  await note.locator('summary').press('Enter');
  assert.ok(await note.evaluate(el => el.open), 'Enter expands the full note');
  await note.locator('summary').press('Space');
  assert.ok(await note.evaluate(el => !el.open), 'Space closes the note without playing a copy');

  // The move is confirmed on the page, never by a browser dialog.
  page.on('dialog', () => assert.fail('Duplicatas must not open a native dialog'));
  const confirm = group.locator('[id^=dedup-confirm-]');
  // The server must have rendered the new keeper: a stale button is refused.
  const rendered = () => group.locator('button[data-dedup-primary][phx-value-track="' + selectedId.replace('keeper-', '') + '"]').waitFor();
  await rendered();
  await group.locator('button[data-dedup-primary]').press('Enter');
  await confirm.waitFor();
  assert.match(await confirm.innerText(), /Mover\s+1\s+cópia/);
  assert.match(await group.locator('button[data-dedup-primary]').innerText(), /Confirmar e mover 1/);
  await group.locator('button[data-dedup-cancel]').press('Enter');
  await confirm.waitFor({state: 'detached'});

  // Keyboard on the focused group: a digit picks the copy, Enter asks, Escape withdraws.
  await group.focus();
  assert.equal(await group.evaluate(el => getComputedStyle(el).outlineStyle), 'solid');
  const other = digit === '1' ? '2' : '1';
  await page.keyboard.press(other);
  await page.waitForFunction(id => !document.getElementById(id).checked, selectedId);
  await page.keyboard.press(digit);
  await page.waitForFunction(id => document.getElementById(id).checked, selectedId);
  assert.ok(await group.evaluate(el => el === document.activeElement), 'Choosing by digit keeps the group in focus');
  await rendered();
  await page.keyboard.press('Enter');
  await confirm.waitFor();
  await checkHeldKeys(group);
  await page.keyboard.press('Escape');
  await confirm.waitFor({state: 'detached'});

  await qualityFilter.press('Space');
  assert.equal(await visibleRow('Pasta'), 1);
  assert.ok(await group.isVisible());
  assert.ok(await page.locator('#' + selectedId).isChecked());
}

// Intercept clicks before LiveView can act, including on a failing run.
async function checkHeldKeys(group) {
  const events = await group.evaluate(root => {
    const unexpected = [];
    const block = event => {
      unexpected.push(event.target.getAttribute('phx-click'));
      event.stopImmediatePropagation();
      event.preventDefault();
    };
    root.addEventListener('click', block, true);
    try {
      for (const [target, key] of [[root, 'Enter'], [root, 'm'], [root.querySelector('[data-dedup-primary]'), 'Enter']]) {
        const event = new KeyboardEvent('keydown', {key, repeat: true, bubbles: true, cancelable: true});
        if (target.dispatchEvent(event)) unexpected.push('native ' + key);
      }
      return unexpected;
    } finally {
      root.removeEventListener('click', block, true);
    }
  });
  assert.deepEqual(events, [], 'Holding a key cannot confirm a move or dismiss the next group');
}

async function compareGroupSizes(page, engine, width) {
  await visit(page, '/dedup');
  page.on('dialog', () => assert.fail('Duplicatas must not open a native dialog'));
  for (const [title, count] of [['Sina', 2], ['Flor do sertão', 4], ['Luar do terreiro', 6]]) {
    const group = page.getByRole('article', {name: new RegExp(title)});
    const copies = group.locator('thead th[scope=col]');
    assert.equal(await copies.count(), count);
    await copies.first().scrollIntoViewIfNeeded();
    const boxes = await copies.evaluateAll(nodes => nodes.map(node => {
      const { x, y, width, height } = node.getBoundingClientRect();
      return { x, y, width, height };
    }));
    const columns = boxes.filter(box => Math.abs(box.y - boxes[0].y) < 2).length;
    const groupWidth = (await group.boundingBox()).width;
    console.log(engine, width, count, 'copies', columns, 'columns', Math.round(groupWidth), 'px group');
    assert.equal(columns, count, 'Every copy is a column of one comparison row');
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'Wide groups scroll inside the card, not the page');
    if (process.env.BEATGRID_SCREENSHOTS && engine === 'chromium') {
      await page.screenshot({path: join(process.env.BEATGRID_SCREENSHOTS, 'compare-' + count + '-' + width + '.png')});
    }
    if (count === 2) assert.ok(groupWidth <= 1600, 'A pair should remain within reading reach');
    // The attribute names stay in sight while the copies scroll sideways.
    const label = group.locator('tbody th[scope=row]').first();
    await group.focus();
    await page.keyboard.press(String(count));
    const chosen = copies.last();
    await chosen.locator('input[type=radio]:checked').waitFor({state: 'attached'});
    const visible = await chosen.evaluate(th => {
      const view = th.closest('table').parentElement.getBoundingClientRect();
      const col = th.getBoundingClientRect();
      return col.left >= view.left - 1 && col.right <= view.right + 1;
    });
    assert.ok(visible, 'The number key reveals the chosen copy without manual scrolling');
    assert.ok((await label.boundingBox()).x >= (await group.boundingBox()).x - 1, 'The attribute column stays fixed');
    const chooser = copies.last().getByRole('radio');
    await chooser.press('Space');
    const id = await chooser.getAttribute('phx-value-track');
    const resolve = group.locator('button[phx-click="resolve"][phx-value-track="' + id + '"]');
    await resolve.waitFor();
    const path = await copies.last().getByRole('link').innerText();
    assert.ok((await group.locator('footer').innerText()).includes(path));
    await resolve.press('Enter');
    const confirm = group.locator('[id^=dedup-confirm-]');
    await confirm.waitFor();
    assert.ok((await confirm.innerText()).includes(path), 'The confirmation names the copy chosen from this group');
    await group.locator('button[data-dedup-cancel]').press('Enter');
    await confirm.waitFor({state: 'detached'});
  }
  // J and K walk the groups; the focused one is where the other keys act.
  const groups = page.locator('[data-dedup-group]');
  await groups.first().focus();
  await page.keyboard.press('j');
  assert.ok(await groups.nth(1).evaluate(el => el === document.activeElement), 'J focuses the next group');
  await page.keyboard.press('k');
  assert.ok(await groups.first().evaluate(el => el === document.activeElement), 'K focuses the previous group');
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
