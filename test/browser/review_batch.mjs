// Start with review_batch.exs to use an isolated, rollback-only batch.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { join } from 'node:path';

const { chromium, webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const [base, rename, move] = process.argv.slice(2);

// Editar and Reavaliar wait for the hand: a mouse over the row or the keyboard in it.
// A screen that takes touch keeps them in sight, mouse or not.
async function checkRowActions(browser, engine) {
  for (const hasTouch of [false, true]) {
    const context = await browser.newContext({ viewport: { width: 1280, height: 800 }, hasTouch, reducedMotion: 'reduce' });
    const page = await context.newPage();
    await page.goto(base + '/revisao?aba=renames');
    await page.locator('[data-phx-main].phx-connected').waitFor();
    const row = page.locator('#review-decisions article').first();
    const edit = row.getByRole('button', { name: /^Editar/ });
    const seen = () => edit.evaluate(el => Number(getComputedStyle(el.closest('.review-more')).opacity));
    const touch = await page.evaluate(() => matchMedia('(any-pointer: coarse)').matches);
    await page.mouse.move(2, 2);
    assert.equal(await seen(), touch ? 1 : 0, engine + ' touch ' + touch + ': the row at rest');
    if (!touch) {
      await row.hover();
      assert.equal(await seen(), 1, 'The mouse over the row shows its actions');
      await page.mouse.move(2, 2);
      await row.getByRole('checkbox').focus();
      await page.keyboard.press(engine === 'webkit' ? 'Alt+Tab' : 'Tab');
      assert.equal(await seen(), 1, 'The keyboard in the row shows its actions');
    }
    console.log(engine, 'row actions passed,', touch ? 'touch screen' : 'mouse and keyboard');
    await context.close();
  }
}

for (const [engine, browserType] of Object.entries({ chromium, webkit })) {
  const browser = await browserType.launch();
  try {
    await checkRowActions(browser, engine);
    for (const [width, height] of [[1280, 720], [1280, 800], [1440, 900], [3440, 1440]]) {
      const page = await browser.newPage({ viewport: { width, height } });
      await page.goto(base + '/revisao?aba=renames');
      await page.locator('[data-phx-main].phx-connected').waitFor();
      const mark = id => page.locator('button[phx-click="toggle_select"][phx-value-id="' + id + '"]');
      await mark(rename).press('Enter');
      await page.getByRole('button', {name: 'Aplicar 1 no disco'}).waitFor();
      await page.locator('nav a[href*="aba=classifications"]').press('Enter');
      await mark(move).press('Enter');
      await page.getByRole('button', {name: 'Aplicar 2 no disco'}).waitFor();

      const summary = page.locator('#review-batch-summary');
      const preview = page.locator('#review-batch-preview');
      const place = () => page.locator('#review-decisions article').first().boundingBox();
      const before = await place();
      await summary.press('Enter');
      const changes = preview.getByRole('listitem');
      assert.equal(await changes.count(), 2);
      assert.deepEqual(await place(), before, 'The batch opens over the list, which keeps its place');
      const apply = page.locator('button[phx-click="apply"]');
      const reachable = () => apply.evaluate(el => {
        const { x, y, width, height } = el.getBoundingClientRect();
        return el.contains(document.elementFromPoint(x + width / 2, y + height / 2));
      });
      assert.ok(await reachable(), 'The open batch leaves the apply button in reach');
      // Focus walks out of the panel, and Escape closes it from the inside.
      await changes.last().getByRole('button').focus();
      const next = engine === 'webkit' ? 'Alt+Tab' : 'Tab';
      await page.keyboard.press(next);
      assert.ok(await preview.evaluate(el => !el.contains(document.activeElement)), 'The batch does not trap the focus');
      await changes.first().getByRole('button').focus();
      await page.keyboard.press('Escape');
      assert.ok(await preview.evaluate(el => !el.open), 'Escape closes the batch');
      assert.equal(await page.evaluate(() => document.activeElement.id), 'review-batch-summary');
      // The mouse closes it by clicking anywhere else.
      await summary.click();
      assert.ok(await preview.evaluate(el => el.open));
      await page.locator('h1').click();
      await page.waitForFunction(() => !document.getElementById('review-batch-preview').open);
      await summary.press('Enter');
      assert.match(await changes.nth(0).innerText(), /Renomear para/);
      assert.match(await changes.nth(1).innerText(), /Mover para a pasta\s+MPB/);
      assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
      if (process.env.BEATGRID_SCREENSHOTS) {
        await page.screenshot({path: join(process.env.BEATGRID_SCREENSHOTS, 'batch-' + engine + '-' + width + '.png')});
      }

      await changes.first().getByRole('button').press('Enter');
      await page.getByRole('button', {name: 'Aplicar 1 no disco'}).waitFor();
      assert(await preview.evaluate(el => el.open));
      await page.waitForFunction(() => document.activeElement.id === 'review-batch-summary');
      await changes.first().getByRole('button').press('Enter');
      await preview.waitFor({state: 'detached'});
      await page.waitForFunction(() => document.activeElement.id === 'review-decisions');
      assert.equal(await apply.count(), 0, 'Nothing marked, nothing to apply');
      // A DJ can move to another control while the last removal is being acknowledged.
      await mark(move).press('Enter');
      await summary.press('Enter');
      await changes.first().getByRole('button').evaluate(button => {
        button.focus();
        button.click();
        document.querySelector('nav a[href*="aba=renames"]').focus();
      });
      await preview.waitFor({state: 'detached'});
      await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      assert.ok(await page.locator('nav a[href*="aba=renames"]').evaluate(tab => tab === document.activeElement),
        'A completed removal should preserve focus if the DJ has moved on');
      await page.close();
      console.log(engine, width, height, 'mixed batch names, removal, empty selection and focus passed');
    }
  } finally {
    await browser.close();
  }
}
