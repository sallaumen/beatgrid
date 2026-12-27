// Start with library_keys.exs: sixty tracks, enough to scroll.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const { webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const base = process.argv[2];
const browser = await webkit.launch();
try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });
  page.setDefaultTimeout(15_000);
  const errors = [];
  page.on('pageerror', error => errors.push(String(error)));
  const connected = () => page.locator('[data-phx-main].phx-connected').waitFor();
  const cursor = () => page.locator('[data-row][data-cursor]').evaluate(row => {
    const pane = document.querySelector('#library-rows');
    const box = row.getBoundingClientRect(), view = pane.getBoundingClientRect();
    return { index: [...pane.querySelectorAll('[data-row]')].indexOf(row), seen: box.top >= view.top && box.bottom <= view.bottom + 1 };
  });
  await page.goto(base + '/');
  await connected();

  // J starts at the top of an untouched list and follows a scroll.
  await page.keyboard.press('j');
  assert.equal((await cursor()).index, 0);
  // A click moves the cursor to its row and the keys go on from there.
  await page.locator('[data-row]').nth(2).locator('.lib-length').click();
  assert.equal((await cursor()).index, 2);
  await page.keyboard.press('k');
  await page.keyboard.press('k');
  // The arrows walk ten seconds inside the record that plays, from its own row only.
  const skipped = await page.evaluate(() => {
    const audio = document.getElementById('player-audio');
    const [first, second] = [...document.querySelectorAll('[data-row]')].map(row => row.dataset.row);
    let at = 30;
    Object.defineProperties(audio, {currentTime: {configurable: true, get: () => at, set: to => { at = to; }}, duration: {configurable: true, value: 180}});
    const press = key => document.body.dispatchEvent(new KeyboardEvent('keydown', {key, bubbles: true, cancelable: true}));
    const src = Object.getOwnPropertyDescriptor(Element.prototype, 'getAttribute').value;
    const places = [];
    for (const playing of [first, second]) {
      audio.getAttribute = name => name === 'src' ? `/audio/${playing}` : src.call(audio, name);
      for (const key of ['ArrowRight', 'ArrowLeft', 'ArrowLeft']) { press(key); places.push(at); }
    }
    for (const own of ['currentTime', 'duration', 'getAttribute']) delete audio[own];
    return places;
  });
  assert.deepEqual(skipped, [40, 30, 20, 20, 20, 20]);
  const scrollTo = top => page.locator('#library-rows').evaluate((pane, y) => { pane.scrollTop = y; }, top);
  await scrollTo(1200);
  await page.keyboard.press('j');
  const after = await cursor();
  assert(after.index > 10 && after.seen, `J must go on from the screen, got ${JSON.stringify(after)}`);
  assert(await page.locator('#library-rows').evaluate(pane => pane.scrollTop > 1000), 'J must not throw the list back');
  await page.keyboard.press('j');
  assert.equal((await cursor()).index, after.index + 1);

  // Space previews the row under the cursor, not the button focused in the row before.
  await page.locator('[data-row]').nth(after.index + 1).locator('button').last().focus();
  await page.keyboard.press('j');
  assert.equal(await page.evaluate(() => document.activeElement === document.body), true);

  // A turn of the wheel before the delayed comparison wins over the old cursor.
  const reference = await page.locator('[data-row]').nth(29).getAttribute('data-row');
  const comparisons = [];
  const observe = socket => socket.on('framereceived', ({payload}) => {
    if (typeof payload === 'string' && payload.includes('library-seam-')) comparisons.push(payload.length);
  });
  page.on('websocket', observe);
  await page.goto(base + '/?view=mix&ref=' + reference + '&span=16&any_key=true');
  await connected();
  const mix = page.locator('#library-rows');
  comparisons.length = 0;
  await mix.focus();
  await mix.evaluate(pane => {
    pane.scrollTop = 0;
    pane.dispatchEvent(new KeyboardEvent('keydown', {key: 'j', bubbles: true}));
    pane.scrollTop = 900;
  });
  await page.waitForTimeout(420);
  assert.equal(await mix.locator('.lib-seam').count(), 0, 'a departed record must not open a comparison');
  assert(await mix.evaluate(pane => pane.scrollTop >= 880), 'an old reply must not take the DJ back');
  assert.equal(comparisons.length, 0);
  await scrollTo(0);
  await page.keyboard.press('j');
  await mix.locator('[data-cursor] .lib-seam').waitFor();
  page.off('websocket', observe);
  assert.equal(comparisons.length, 1);
  assert(comparisons[0] < 24000, 'a comparison should not resend every record');
  await page.keyboard.press('Escape');
  await mix.locator('.lib-seam').waitFor({state: 'detached'});

  // A comparison over the reference opens in sight, where the DJ asked for it.
  await page.goto(base + '/?view=mix&span=16&any_key=true');
  await connected();
  const asks = page.locator('#library-track-' + reference);
  await asks.hover();
  await asks.locator('.lib-refer').click();
  await page.locator('#library-reference').waitFor();
  await page.waitForTimeout(500);
  const highest = await mix.evaluate(pane => {
    const head = pane.querySelector('#library-table').firstElementChild.getBoundingClientRect().bottom;
    return [...pane.querySelectorAll('[data-row]')].find(row => row.getBoundingClientRect().top >= head).dataset.row;
  });
  assert.notEqual(highest, reference);
  await page.locator(`#library-track-${highest} button.lib-gap`).click();
  await page.locator('#library-seam-' + highest).waitFor();
  await page.waitForTimeout(300);
  assert(await mix.evaluate(pane => {
    const seam = pane.querySelector('.lib-seam').getBoundingClientRect(), box = pane.getBoundingClientRect();
    const head = pane.querySelector('#library-table').firstElementChild.getBoundingClientRect();
    return seam.top >= head.bottom - 1 && seam.bottom <= box.bottom + 1;
  }), 'the whole comparison stays in the list');
  await page.keyboard.press('Escape');
  await mix.locator('.lib-seam').waitFor({state: 'detached'});

  // Typing 140 digit by digit in Mixagem keeps the selection.
  await page.goto(base + '/?view=mix');
  await connected();
  await page.locator('[data-row] [data-select]').first().click();
  const selected = page.locator('#library-table.has-selection');
  await selected.waitFor();
  const fastest = page.locator('input[name="bpm_max"]');
  await fastest.click();
  await fastest.pressSequentially('140', { delay: 180 });
  await page.waitForURL(url => url.searchParams.get('bpm_max') === '140');
  await selected.waitFor();

  // S takes the row under the cursor to a set without the mouse, and the keys go on from there.
  await page.goto(base + '/');
  await connected();
  for (const key of ['j', 'j', 's']) await page.keyboard.press(key);
  await page.waitForFunction(() => document.activeElement?.closest('#batch-set'));
  await page.locator('#batch-set select').selectOption({ label: 'Sexta' });
  await page.locator('#batch-set button').press('Enter');
  await page.locator('#library-set-toast', { hasText: '1 faixa em “Sexta”.' }).waitFor();
  await page.keyboard.press('j');
  assert.equal((await cursor()).index, 2);

  // Cmd+K from any screen: loose words, then only the arrows and Enter until the song is in the
  // set. Enter is pressed before the answer to the last letter, as a hurried hand does.
  await page.goto(base + '/importados');
  await connected();
  const step = name => page.locator(`#find-root[data-step=${name}]`).waitFor({ state: 'attached' });
  const chosen = () => page.locator('#find [aria-selected=true] .find-label').textContent();
  await page.keyboard.press('Control+k');
  await page.locator('#find-option-0').waitFor();
  await page.keyboard.type('nordeste 31');
  await page.keyboard.press('Enter');
  await step('track');
  assert.equal(await page.locator('.find-track-title').textContent(), 'Xote 31');
  await page.keyboard.press('ArrowDown');
  await page.keyboard.press('Enter');
  await step('set');
  assert.equal(await chosen(), 'Sexta', 'Every step starts at its first option');
  await page.keyboard.press('Enter');
  await page.locator('.find-notice', { hasText: 'Entrou no fim de “Sexta”.' }).waitFor();
  await page.keyboard.press('Escape');
  await step('find');
  assert(await page.locator('#find').evaluate(dialog => dialog.open), 'Esc walks back before it closes');
  await page.keyboard.press('Escape');
  await page.waitForFunction(() => !document.querySelector('#find').open);

  // The open set goes to the booth from its own page, where T will start it.
  await page.goto(base + '/set');
  await connected();
  await page.locator('[id^=set-choice-]').first().press('Enter');
  await page.waitForURL(/\/set\/./);
  await page.keyboard.press('Control+k');
  await page.locator('#find-option-0', { hasText: 'Abrir “Sexta” na cabine' }).waitFor();
  await page.keyboard.press('Enter');
  await page.waitForURL(/\/discotecagem\?set=/);
  await page.getByText('T começa o set').first().waitFor();
  await page.goto(base + '/');
  await connected();

  // A dropped connection comes back in the same order.
  await page.locator('#library-sort-field').selectOption('bpm');
  await page.waitForURL(url => url.searchParams.get('sort') === 'bpm');
  const first = await page.locator('[data-row]').first().getAttribute('data-row');
  await page.evaluate(() => new Promise(done => window.liveSocket.disconnect(done)));
  await page.evaluate(() => window.liveSocket.connect());
  await connected();
  await page.waitForTimeout(800);
  assert.notEqual(new URL(page.url()).searchParams.get('dir'), 'desc');
  assert.equal(await page.locator('[data-row]').first().getAttribute('data-row'), first);
  assert.deepEqual(errors, []);
  console.log('webkit keys after a scroll, whole-number filters and order after a reconnect passed');
} finally {
  await browser.close();
}
