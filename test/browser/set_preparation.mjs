// Started by set_preparation.exs with a disposable set in an SQL sandbox.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { observeDrag, checkDrag } from './order_drag.mjs';

const require = createRequire(import.meta.url);
const { chromium, webkit } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const base = process.env.BEATGRID_FIXTURE_URL;
const set = process.env.BEATGRID_FIXTURE_SET;
const other = process.env.BEATGRID_FIXTURE_OTHER_SET;
const track = process.env.BEATGRID_FIXTURE_TRACK;
const recording = process.env.BEATGRID_FIXTURE_RECORDING;
assert(base && set && other && track && recording, 'Run through the SQL sandbox fixture');

async function connected(page) {
  await page.locator('[data-phx-main].phx-connected').waitFor();
}

async function position(page, value) {
  const trigger = page.locator('#set-position-' + track);
  await trigger.press('Enter');
  const input = page.locator('#set-position-form input[type=number]');
  await input.waitFor();
  await page.waitForFunction(() => document.activeElement?.matches('#set-position-form input[type=number]'));
  await page.waitForFunction(() => {
    const form = document.getElementById('set-position-form');
    const rect = form.getBoundingClientRect();
    const pane = form.closest('#set-track-scroll').getBoundingClientRect();
    const visible = rect.top >= Math.max(0, pane.top) - 1 && rect.bottom <= Math.min(innerHeight, pane.bottom) + 1;
    return visible && [...form.querySelectorAll('button')].every(button => {
      const bounds = button.getBoundingClientRect();
      return button.contains(document.elementFromPoint(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2));
    });
  });
  await input.fill(String(value));
  return input;
}

async function moveAndCheck(page, value) {
  const input = await position(page, value);
  await input.press('Enter');
  await input.waitFor({ state: 'detached' });
  await page.waitForFunction(({ id, value }) => {
    const trigger = document.getElementById('set-position-' + id);
    const ordered = [...document.querySelectorAll('ol[aria-label="Ordem das faixas"] > li')];
    return ordered[value - 1]?.contains(trigger) && trigger === document.activeElement;
  }, { id: track, value });
  assert(await page.locator('#set-position-' + track).evaluate(button => {
    const rect = button.getBoundingClientRect();
    return button.contains(document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2));
  }), 'The moved track should remain visible and reachable');
}

async function dragTitles(page) {
  await page.goto(base + '/set/' + set);
  await connected(page);
  await observeDrag(page);
  const title = n => page.getByRole('link', { name: 'Passagem ' + n, exact: true });
  const row = n => page.locator('[data-set-row]').filter({ has: title(n) });
  const first = page.locator('li[data-position="1"] [data-set-row]');
  const dropBefore = (from, to) => row(from).locator('a[data-drag-title]').dragTo(row(to), {
    targetPosition: { x: 10, y: 3 }
  });
  // An unselected record moves alone, even with a multi-selection present.
  for (const n of [1, 2]) {
    await row(n).hover();
    await row(n).locator('input[data-select]').check();
  }
  await page.getByText('2 selecionadas', {exact: true}).waitFor();
  await dropBefore(3, 1);
  await checkDrag(page, 'Passagem 3', 'Faixa 03', 'Artista do ensaio');
  await first.filter({ has: title(3) }).waitFor();
  await dropBefore(2, 3);
  await checkDrag(page, 'Passagem 2', '2 faixas');
  await first.filter({ has: title(1) }).waitFor();
  await page.reload();
  await connected(page);
  assert.deepEqual((await page.locator('[data-set-row] a[data-drag-title]').allTextContents()).slice(0, 3).map(t => t.trim()),
    ['Passagem 1', 'Passagem 2', 'Passagem 3']);
  await first.locator('a[data-drag-title]').click();
  await page.waitForURL(url => url.pathname === '/track/' + track);
}

async function reorderFromRow(page) {
  await page.goto(base + '/set/' + set);
  await connected(page);
  const row = page.locator('#set-track-' + track);
  const position = row.locator('#set-position-' + track);
  // The bare arrows enter the list from the page, walk the records and leave the order alone.
  await page.evaluate(() => document.activeElement.blur());
  await page.keyboard.press('ArrowDown');
  assert.equal(await page.evaluate(() => document.activeElement.id), 'set-position-' + track);
  await page.keyboard.press('ArrowDown');
  assert.equal(await page.evaluate(() => document.activeElement.closest('li').dataset.position), '2');
  await page.keyboard.press('ArrowUp');
  assert.equal(await page.evaluate(() => document.activeElement.id), 'set-position-' + track);
  assert.equal(await row.getAttribute('data-position'), '1');

  // Previewing even a distant gap makes no write. Escape restores the source.
  const aimed = page.locator('.set-place [data-aim]');
  const order = () => page.locator('#set-track-scroll li[data-track]').evaluateAll(rows => rows.map(r => r.dataset.track));
  const before = await order();
  await position.press('m');
  await aimed.waitFor();
  await page.keyboard.press('End');
  assert.equal(await aimed.getAttribute('data-place'), '38');
  await page.keyboard.press('Escape');
  assert.deepEqual(await order(), before);
  assert(await position.evaluate(el => el === document.activeElement));

  await position.press('m');
  await aimed.waitFor();
  await page.keyboard.press('Alt+ArrowDown');
  assert.equal(await aimed.getAttribute('data-place'), '2');
  await page.keyboard.press('Enter');
  await page.locator('#set-undo-remove').waitFor();
  assert.equal((await order())[1], track);
  await page.locator('#set-undo-remove').click();
  await page.locator('#set-track-' + track + '[data-position="1"]').waitFor();
  assert.deepEqual(await order(), before);

  // The notice that offers to undo never covers the record that just landed.
  for (const place of [38, 20]) {
    await position.press('m');
    await aimed.waitFor();
    if (place === 38) await page.keyboard.press('End');
    else for (let n = 1; n < place; n++) await page.keyboard.press('Alt+ArrowDown');
    const target = await aimed.getAttribute('data-place');
    assert.equal(target, String(place));
    await page.keyboard.press('Enter');
    await page.locator('#set-undo-remove').waitFor();
    await page.waitForFunction(id => document.activeElement?.id === 'set-position-' + id, track);
    assert.equal(await row.getAttribute('data-position'), target);
    assert(await row.locator('[data-set-row]').evaluate(el => {
      const {x, width, top, bottom} = el.getBoundingClientRect();
      return [top + 3, bottom - 3].every(y => el.contains(document.elementFromPoint(x + width / 2, y)));
    }), 'The whole row must be in view after landing on ' + target);
    await page.locator('#set-undo-remove').click();
    await page.locator('#set-track-' + track + '[data-position="1"]').waitFor();
  }
  await position.focus();

  await page.keyboard.press('Alt+ArrowDown');
  await page.waitForFunction(id => document.getElementById('set-track-' + id).dataset.position === '2', track);
  await page.waitForFunction(id => document.activeElement?.id === 'set-position-' + id, track);

  await page.keyboard.press('Alt+End');
  await page.waitForFunction(id => document.getElementById('set-track-' + id).dataset.position === '38', track);
  await page.waitForFunction(id => document.activeElement?.id === 'set-position-' + id, track);
  const title = row.getByRole('link', { name: 'Passagem 1', exact: true });
  for (const control of [position, title]) {
    assert(await control.evaluate(el => {
      const rect = el.getBoundingClientRect();
      return el.contains(document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2));
    }), 'Title and position must remain visible at the destination');
  }
  const pane = page.locator('#set-track-scroll');
  assert(await pane.evaluate(el => el.scrollTop > 0 && document.scrollingElement.scrollTop === 0));

  await page.keyboard.press('Enter');
  const input = page.locator('#set-position-form input[type=number]');
  await input.waitFor();
  await input.fill('1');
  await input.press('Enter');
  await input.waitFor({ state: 'detached' });
  assert.equal(await row.getAttribute('data-position'), '1');
  assert(await position.evaluate(el => el === document.activeElement));
}

async function reorder(page) {
  await page.goto(base + '/set/' + set);
  await connected(page);
  const before = await page.locator('ol[aria-label="Ordem das faixas"] > li').evaluateAll(rows => rows.map(row => row.id));
  assert.equal(before.length, 38);
  const input = await position(page, 39);
  assert.equal(await input.evaluate(field => field.validity.rangeOverflow), true);
  await input.press('Enter');
  assert(await input.isVisible());
  await input.fill('20');
  await input.press('Escape');
  await input.waitFor({ state: 'detached' });
  await page.waitForFunction(id => document.activeElement?.id === 'set-position-' + id, track);
  const observer = await page.context().newPage();
  try {
    await observer.goto(page.url());
    await connected(observer);
    await moveAndCheck(page, 35);
    await observer.waitForFunction(id =>
      document.getElementById('set-track-' + id)?.dataset.position === '35', track);
  } finally {
    await observer.close();
  }
  await page.reload();
  await connected(page);
  const after = await page.locator('ol[aria-label="Ordem das faixas"] > li').evaluateAll(rows => rows.map(row => row.id));
  assert.deepEqual(after, [...before.slice(1, 35), before[0], ...before.slice(35)]);
  await moveAndCheck(page, 1);
}

async function mergeSets(page) {
  await page.goto(base + '/set/' + set);
  await connected(page);
  const tools = page.locator('#set-tools-' + set);
  const edit = tools.locator('summary');
  assert.equal((await edit.innerText()).trim(), 'Mais');
  await edit.press('Enter');
  await tools.getByRole('button', { name: 'Ajustar ordem' }).press('Enter');
  await page.waitForFunction(id => document.activeElement?.id === 'set-position-' + id, track);

  await tools.getByLabel('Agrupar com outro set').selectOption(other);
  const action = tools.getByRole('button', { name: 'Mesclar em novo set' });
  await action.press('Enter');
  await page.waitForURL(url => url.pathname.startsWith('/set/') && url.pathname !== '/set/' + set);
  await page.getByText('Sets agrupados. Você está editando a mescla.').waitFor();
  const entries = page.locator('ol[aria-label="Ordem das faixas"] > li');
  assert.equal(await entries.count(), 39);
  assert.equal(await entries.getByText('Fecho da segunda noite', { exact: true }).count(), 1);
  assert.equal(await entries.getByText('Passagem 2', { exact: true }).count(), 1);
  assert.equal(await page.locator('#set-title-input').inputValue(), 'Ensaio de montagem + Segundo ensaio');
}

async function browseSetList(page) {
  await page.goto(base + '/set');
  await connected(page);
  const close = page.getByRole('button', { name: 'Recolher lista de sets' });
  if (!await close.isVisible()) return;
  const open = page.getByRole('button', { name: 'Mostrar lista de sets' });
  await close.press('Enter');
  await open.waitFor();
  assert(await open.evaluate(el => el === document.activeElement), 'The collapsed list must keep keyboard focus on its opener');
  await open.press('Enter');
  await close.waitFor();
  assert(await close.evaluate(el => el === document.activeElement), 'The reopened list must keep its toggle focused');
}

async function locatePassage(page) {
  await page.goto(base + '/set/' + set);
  await connected(page);
  const choice = page.getByRole('combobox', { name: 'Escolher passagem' });
  const lastRow = page.locator('ol[aria-label="Ordem das faixas"] > li').last();
  const trackId = (await lastRow.getAttribute('id')).slice('set-track-'.length);
  const search = page.getByRole('searchbox', { name: 'Buscar no roteiro' });
  if (await search.isVisible()) {
    await search.fill('ensaio passagem 38');
    const results = page.locator('#set-running-order [data-route-track]:visible');
    assert.equal(await results.count(), 1);
    assert.equal(await results.first().getAttribute('data-route-track'), trackId);
    await search.press('ArrowDown');
    await results.first().press('Enter');
  } else {
    await choice.selectOption(trackId);
    await page.getByRole('button', { name: 'Ir à passagem escolhida' }).press('Enter');
  }
  assert.equal(await page.locator('#set-passage-strip [data-selected]').getAttribute('data-track'), trackId);
  const connect = lastRow.getByRole('button', { name: 'Conectar', exact: true });
  const technique = lastRow.getByRole('combobox', { name: /Transição para/ });
  const focused = locator => locator.evaluate(el => el === document.activeElement);
  assert(await focused(connect), 'Jumping must focus the chosen passage');
  await connect.press('Enter');
  await technique.waitFor();
  assert(await focused(technique), 'Connecting must hand the keyboard to the technique');
  await lastRow.getByRole('button', { name: 'Desconectar transição' }).press('Enter');
  await connect.waitFor();
  assert(await focused(connect), 'Disconnecting must restore the sequential passage control');
  const another = page.locator('ol[aria-label="Ordem das faixas"] > li').nth(1).locator('[data-passage-target]');
  await another.focus();
  const focusedTrack = await another.evaluate(el => el.closest('[data-passage-controls]').dataset.passageControls);
  if (await search.isVisible()) {
    await search.focus();
    await search.press('Escape');
    const current = page.locator('#set-running-order [aria-current="true"]');
    assert.equal(await current.getAttribute('data-route-track'), focusedTrack);
    assert(await focused(current), 'Clearing the search must return to the last edited track');
  } else {
    assert.equal(await choice.inputValue(), focusedTrack);
  }
  // A bar of the arc is a pointer shortcut to its track.
  await page.locator('#set-index-tick-' + trackId).click();
  assert.equal(await page.locator('#set-passage-strip [data-selected]').getAttribute('data-track'), trackId);
  assert(await focused(connect), 'A bar of the arc must lead to its passage');
}

async function chooseTransition(page) {
  await page.goto(base + '/set/' + set);
  await connected(page);
  const row = page.locator('ol[aria-label="Ordem das faixas"] > li').nth(1);
  const connect = row.locator('button[phx-click="connect_pair"]');
  const newlyConnected = await connect.isVisible();
  // The picker renders for the passage the DJ opened; connecting opens it.
  const open = async () => {
    const closed = row.locator('button[phx-click="open_passage"][aria-expanded="false"]');
    if (await closed.count()) await closed.press('Enter');
  };
  if (newlyConnected) await connect.press('Enter');
  else await open();
  const technique = row.getByRole('combobox', { name: /Transição para/ });
  await technique.waitFor();
  const original = await technique.inputValue();
  assert.equal(await technique.locator('option').count(), 13);
  await technique.press('Space');
  await page.keyboard.press('Escape');
  assert.equal(await technique.inputValue(), original);
  assert(await technique.evaluate(el => el === document.activeElement));
  const alternative = original === 'echo' ? ['f', 'fade'] : ['e', 'echo'];
  await technique.press(alternative[0]);
  await row.locator('option[value="' + alternative[1] + '"][selected]').waitFor({ state: 'attached' });
  assert(await technique.evaluate(el => el === document.activeElement));
  await page.reload();
  await connected(page);
  await open();
  assert.equal(await technique.inputValue(), alternative[1]);
  if (newlyConnected) {
    await row.locator('button[phx-click="disconnect_pair"]').press('Enter');
    await connect.waitFor();
  } else {
    await technique.selectOption(original);
    await row.locator('option[value="' + original + '"][selected]').waitFor({ state: 'attached' });
  }
}

async function locateCatalogRecording(page) {
  await page.goto(base + '/set/' + set);
  await connected(page);
  const search = page.locator('#track-search-input');
  // A wide desk opens the search by itself once connected. This control only ever
  // opens it; the panel's own toggle would close it when it loses that race.
  await page.locator('#set-find-track').press('Enter');
  await search.fill('Passagem 38');
  const action = page.locator('#search-results button[aria-controls]');
  await action.waitFor();
  const target = await action.getAttribute('aria-controls');
  // The DJ can choose the search field again before the next paint.
  // The initial locate must reach its target once and respect that choice.
  await page.locator('#' + target).evaluate(button => {
    button.addEventListener('focus', () => {
      queueMicrotask(() => document.getElementById('track-search-input').focus());
    }, {once: true});
  });
  await action.press('Enter');
  await page.evaluate(() => new Promise(resolve => {
    requestAnimationFrame(() => requestAnimationFrame(() => requestAnimationFrame(resolve)));
  }));
  assert.equal(await search.evaluate(input => input === document.activeElement), true);
  assert.equal(await search.inputValue(), 'Passagem 38');
}

async function compareAtWideDesk(page) {
  await page.goto(base + '/set/' + set);
  await connected(page);
  await page.locator('#set-panel-toggle-plan').press('Enter');
  const styles = page.locator('#set-panel-plan fieldset > div > label');
  await styles.first().waitFor();
  const [first, second] = await Promise.all([styles.nth(0).boundingBox(), styles.nth(1).boundingBox()]);
  assert.ok(Math.abs(first.y - second.y) < 2 && second.x > first.x, 'Compare two planning styles side by side');
  assert.equal(await page.locator('#set-track-scroll').evaluate(el => el.clientHeight > 0), true);

  await page.goto(base + '/sets-online/' + recording);
  await connected(page);
  const overview = page.locator('#mix-study-overview');
  const [heading, stats] = await Promise.all([overview.locator('header').boundingBox(), overview.locator('dl').boundingBox()]);
  assert.ok(stats.x >= heading.x + heading.width && stats.y < heading.y + heading.height,
    'The recording identity and its figures share the header on a wide desk');
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth &&
    document.documentElement.scrollHeight <= innerHeight));
}

async function clearRecordingSearch(page) {
  await page.goto(base + '/sets-online');
  await connected(page);
  const query = page.getByRole('searchbox', { name: 'Buscar gravações por título ou DJ' });
  await query.fill('nenhuma-gravacao-de-teste');
  await page.getByRole('status').filter({ hasText: 'Nenhuma gravação corresponde' }).waitFor();
  await page.getByRole('button', { name: 'Limpar busca de gravações' }).press('Enter');
  await page.locator('#recorded-mix-' + recording).waitFor();
  await page.waitForFunction(() => document.activeElement?.id === 'mix-query' && document.activeElement.value === '');
}

async function editRecordingTitle(page, newTitle) {
  await page.goto(base + '/sets-online/' + recording);
  await connected(page);
  // A titled track is corrected in its row editor, opened from the title.
  const editor = page.locator('[data-seg] details').first();
  const summary = editor.locator('summary');
  const title = editor.getByLabel('Título', { exact: true });
  await summary.press('Enter');
  await title.fill('a'.repeat(256));
  await title.press('Enter');
  await page.getByRole('alert').filter({ hasText: 'até 255 caracteres' }).waitFor();
  assert.equal(await title.inputValue(), 'a'.repeat(256));

  await title.fill(newTitle);
  await title.press('Enter');
  await page.waitForFunction(expected => {
    const editor = document.querySelector('[data-seg] details');
    const summary = editor.querySelector('summary');
    return !editor.open && summary === document.activeElement && summary.textContent.includes(expected);
  }, newTitle);
}

// An untitled track is named in its row: "Artista - Título", then Enter.
async function nameRecordingTrack(page, title) {
  await page.goto(base + '/sets-online/' + recording);
  await connected(page);
  const row = page.locator('[data-seg]').nth(1);
  const field = row.getByRole('textbox', { name: /^Nome da faixa 02/ });
  assert.match(await page.locator('#mix-filter-sem_titulo').innerText(), /Sem título\s+1/);
  await field.focus();
  await page.waitForFunction(() => document.getElementById('mix-review-progress').textContent === 'revisando 1 de 1');

  // A refused name stays in the field, ready to be corrected.
  await field.fill('a'.repeat(256));
  await field.press('Enter');
  await page.getByRole('alert').filter({ hasText: 'até 255 caracteres' }).waitFor();
  assert.equal(await field.inputValue(), 'a'.repeat(256));
  assert.match(await row.innerText(), /Sem título/);

  await field.fill('Trio do ensaio - ' + title);
  await field.press('Enter');
  await field.waitFor({ state: 'detached' });
  await page.locator('#mix-review-complete').waitFor();
  const text = await row.innerText();
  assert.ok(text.includes(title) && text.includes('Trio do ensaio'), 'The row shows the title and the artist typed in one line');
  assert.match(text, /Fora da biblioteca/);
  // Nothing is left to review, so focus returns to the list heading.
  await page.waitForFunction(() => document.activeElement?.id === 'mix-tracklist-heading');
  await page.reload();
  await connected(page);
  assert.ok((await row.locator('summary').innerText()).includes(title), 'The name survives a reload');

  // Leave the track untitled again for the next viewport.
  await row.locator('summary').press('Enter');
  await row.getByLabel('Título', { exact: true }).fill('');
  await row.getByLabel('Artista', { exact: true }).fill('');
  await row.getByRole('button', { name: 'Salvar artista e título' }).press('Enter');
  await row.getByRole('textbox', { name: /^Nome da faixa 02/ }).waitFor();
}

async function chooseSet(page, id) {
  const compact = page.locator('#compact-set-id');
  if (await compact.isVisible()) await compact.selectOption(id);
  else await page.locator('#set-list-scroll a[href^="/set/' + id + '?"]').first().click();
  await page.waitForURL(url => url.pathname === '/set/' + id);
}

async function returnToCrate(page) {
  const filter = '/?bpm_min=80&dir=desc&sort=bpm';
  await page.goto(base + filter);
  await connected(page);
  const link = page.locator('#library-title-' + track);
  const source = new URL(await link.getAttribute('href'), base);
  await link.click();
  // The DJ reads what the track combines with, then proposes it; the sheet reopens there.
  await page.locator('a[href="#track-next"]:visible').first().click();
  await page.locator('#track-use-in-set').click();
  const proposal = page.locator('#set-proposed-track');
  await proposal.waitFor();

  await chooseSet(page, other);
  await chooseSet(page, set);

  await page.reload();
  await connected(page);
  await proposal.getByRole('link', { name: 'Voltar à ficha' }).click();
  await page.waitForURL(url => url.pathname === source.pathname && url.hash === '#track-next');
  await connected(page);
  assert.equal(new URL(page.url()).searchParams.get('library'), source.searchParams.get('library'));
  await page.locator('#track-return').click();
  await page.waitForFunction(id => document.activeElement?.id === 'library-title-' + id, track);
  const crate = new URL(page.url());
  for (const [key, value] of new URL(filter, base).searchParams) assert.equal(crate.searchParams.get(key), value);
}

async function returnToSetRow(page) {
  await page.goto(base + '/set/' + set);
  await connected(page);
  const row = page.locator('#set-track-scroll li[data-track]').last();
  const id = await row.getAttribute('data-track');
  for (const back of [() => page.locator('#track-return').click(), () => page.goBack()]) {
    await page.locator(`#set-track-${id} a[href^="/track/"]`).first().click();
    await page.waitForURL('**/track/**');
    await connected(page);
    await back();
    await page.waitForFunction(id => document.activeElement?.id === 'set-position-' + id, id);
    await connected(page);
  }
}

async function returnToBookmark(page) {
  await page.goto(base + '/track/' + track);
  await connected(page);
  await page.locator('#track-use-in-set').click();
  await page.locator('#set-proposed-track').waitFor();
  await chooseSet(page, other);
  await page.locator('#set-proposed-track').getByRole('link', { name: 'Voltar à ficha' }).click();
  await connected(page);
  assert.equal(await page.locator('#track-return').getAttribute('href'), '/');
}

// BEATGRID_BROWSER=webkit runs one engine (CI installs WebKit only).
const engines = Object.entries({ chromium, webkit }).filter(([name]) => name === (process.env.BEATGRID_BROWSER || name));
assert(engines.length, 'Unknown browser: ' + process.env.BEATGRID_BROWSER);
for (const [name, engine] of engines) {
  const browser = await engine.launch();
  try {
    for (const [width, height] of [[1440, 900], [1280, 720], [3440, 1440], [1024, 576], [375, 812]]) {
      const context = await browser.newContext({ viewport: { width, height } });
      const page = await context.newPage();
      page.setDefaultTimeout(8000);
      const errors = [];
      page.on('pageerror', error => errors.push(error.message));
      if (width === 1440) await dragTitles(page);
      if (width === 1440 || width === 3440) await reorderFromRow(page);
      if (width === 3440) await compareAtWideDesk(page);
      if (width === 1280 || width === 3440) await mergeSets(page);
      await browseSetList(page);
      await chooseTransition(page);
      await locatePassage(page);
      await locateCatalogRecording(page);
      await clearRecordingSearch(page);
      await reorder(page);
      await returnToCrate(page);
      await returnToSetRow(page);
      await returnToBookmark(page);
      await editRecordingTitle(page, name + " " + width);
      await nameRecordingTrack(page, 'Xote ' + name + ' ' + width);
      assert(await page.locator('#player-audio').evaluate(audio => audio.paused));
      assert.deepEqual(errors, []);
      await context.close();
      console.log(name, width + '×' + height, 'set picker, passage map and focus, transition selection, position, return, recording search, title editing and one-line naming passed');
    }
    // A finger has no hover: what waits for the mouse on the desk is there from the start.
    const deck = await browser.newContext({ viewport: { width: 1280, height: 800 }, hasTouch: true });
    const page = await deck.newPage();
    await page.goto(base + '/set/' + set);
    await connected(page);
    for (const control of ['#set-trio-1 button', 'input[data-select]']) {
      assert.equal(await page.locator(control).first().evaluate(el => getComputedStyle(el).opacity), '1', control + ' by touch');
    }
    await deck.close();
  } finally {
    await browser.close();
  }
}
