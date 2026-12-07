// Run through set_running_order_focus.exs on the isolated test library.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import test from 'node:test';

const { chromium, webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const fixture = JSON.parse(process.argv[2]);

for (const [engine, type] of Object.entries({ chromium, webkit })) {
  test(engine + ' keeps keyboard focus when a remote edit removes the running order', async t => {
    const browser = await type.launch();
    t.after(() => browser.close());

    for (const focus of ['inside', 'outside']) {
      await t.test(focus + ' the running order', async t => {
        const context = await browser.newContext({ viewport: { width: 3440, height: 1440 } });
        t.after(() => context.close());
        const editor = await context.newPage();
        const reader = await context.newPage();
        const setId = fixture.sets[engine + '-' + focus];
        for (const page of [editor, reader]) {
          await page.goto(new URL('/set/' + setId, fixture.url).href);
          await page.locator('[data-phx-main].phx-connected').waitFor();
        }

        const before = focus === 'inside' ? 'set-index-track-' + fixture.opening : 'set-panel-toggle-plan';
        const after = focus === 'inside' ? 'set-position-' + fixture.opening : before;
        await reader.locator('#' + before).focus();
        assert.equal(await reader.evaluate(() => document.activeElement.id), before);

        const closing = editor.locator('#set-track-' + fixture.closing);
        await closing.getByRole('button', { name: /Mais ações/ }).press('Enter');
        await closing.getByRole('button', { name: /Remover do set/ }).press('Enter');
        await reader.locator('#set-passage-map').waitFor({ state: 'detached' });
        await reader.waitForFunction(id => document.activeElement?.id === id, after, { timeout: 4000 });
      });
    }
  });
}
