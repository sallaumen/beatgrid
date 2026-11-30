import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { join } from 'node:path';

const { chromium, webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const [, , url, data] = process.argv;
const cases = JSON.parse(data);
const evidence = process.env.BEATGRID_IMPORT_EVIDENCE;

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    for (const viewport of [{width: 1280, height: 720}, {width: 3440, height: 1440}]) {
      const page = await browser.newPage({ viewport });
      const { batch, targets } = cases.shift();
      // Choose a control immediately after the batch announces itself. A delayed
      // mount focus must not reclaim it before the DJ presses Enter.
      await page.addInitScript(() => {
        document.addEventListener('focusin', function enterBatch(event) {
          if (!event.target.matches('h2[id^="batch-title-"]')) return;
          document.removeEventListener('focusin', enterBatch);
          queueMicrotask(() => {
            document.getElementById('download-filter-stopped').focus();
            requestAnimationFrame(() => requestAnimationFrame(() => requestAnimationFrame(() => {
              window.batchEntryFocus = document.activeElement.id;
            })));
          });
        });
      });
      await page.goto(new URL('/importados?lote=' + batch, url).href);
      await page.locator('[data-phx-main].phx-connected').waitFor();
      const stopped = page.locator('#download-filter-stopped');
      for (let entry = 0; entry < 2; entry++) {
        if (entry) await page.reload();
        await page.waitForFunction(() => window.batchEntryFocus !== undefined);
        assert.equal(await page.evaluate(() => window.batchEntryFocus), 'download-filter-stopped',
          'The batch heading must not steal focus back from the chosen filter');
      }
      await stopped.press('Enter');
      await page.locator('#download-filter-stopped[aria-pressed=true]').waitFor();
      const first = page.locator('#retry-download-' + targets[0]);
      assert.equal(await first.getAttribute('aria-label'), 'Tentar novamente o download de Vem morena');
      assert.match(await page.locator('#download-job-' + targets[0]).innerText(), /403/);
      await first.focus();
      assert.ok(await first.evaluate(el => {
        const r = el.getBoundingClientRect();
        return el.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2));
      }));
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth && document.documentElement.scrollHeight <= innerHeight));
      if (evidence) await page.screenshot({ path: join(evidence, engine.name() + '-' + viewport.width + '-retry.png') });

      for (const id of targets) {
        const movedOn = id === targets.at(-1);
        if (movedOn) {
          await page.evaluate(() => {
            document.addEventListener('click', () => requestAnimationFrame(() => {
              document.getElementById('download-queue-link').focus();
              window.focusedAnotherControl = true;
            }), { once: true });
          });
        }
        await page.locator('#retry-download-' + id).press('Enter');
        await page.locator('#download-job-' + id).waitFor({state: 'detached'});
        if (movedOn) {
          await page.waitForFunction(() => window.focusedAnotherControl);
          await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
          assert.equal(await page.evaluate(() => document.activeElement.id), 'download-queue-link');
        } else {
          assert.ok(await stopped.evaluate(el => document.activeElement === el));
        }
      }
      await page.getByText('Nenhum download interrompido neste lote.').waitFor();
      await page.locator('#download-filter-pending').press('Enter');
      for (const id of targets) {
        assert.match(await page.locator('#download-job-' + id).innerText(), /Na fila/);
      }
      await page.close();
      console.log(engine.name(), viewport.width + '×' + viewport.height, 'scoped retries and keyboard focus passed');
    }
  } finally {
    await browser.close();
  }
}
