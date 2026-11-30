// Start with review_batch.exs to use an isolated, rollback-only batch.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { join } from 'node:path';

const { chromium, webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const [base, rename, move] = process.argv.slice(2);

for (const [engine, browserType] of Object.entries({ chromium, webkit })) {
  const browser = await browserType.launch();
  try {
    for (const [width, height] of [[1280, 720], [3440, 1440]]) {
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
      await summary.press('Enter');
      const changes = preview.getByRole('listitem');
      assert.equal(await changes.count(), 2);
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
      assert.equal(await page.locator('button[phx-click="apply"]').isDisabled(), true);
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
