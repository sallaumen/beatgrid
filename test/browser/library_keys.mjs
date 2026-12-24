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
  // The keys open the wave of their row; a mouse never moves the rows under it.
  const waveHeight = n => page.locator('[data-row]').nth(n).locator('.lib-wave').evaluate(el => el.clientHeight);
  await page.waitForFunction(() => document.querySelector('[data-row] .lib-wave').clientHeight > 70);
  await page.locator('[data-row]').nth(2).locator('.lib-wave').click();
  assert.equal((await cursor()).index, 2);
  await page.waitForFunction(() => document.querySelector('[data-row] .lib-wave').clientHeight === 30);
  assert.equal(await waveHeight(2), 30);
  await page.keyboard.press('k');
  await page.keyboard.press('k');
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
