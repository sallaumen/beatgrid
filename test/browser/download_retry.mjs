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
      await page.goto(new URL('/importados?lote=' + batch, url).href);
      await page.locator('[data-phx-main].phx-connected').waitFor();
      const stopped = page.locator('#download-filter-stopped');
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
        await page.locator('#retry-download-' + id).press('Enter');
        await page.locator('#download-job-' + id).waitFor({state: 'detached'});
        assert.ok(await stopped.evaluate(el => document.activeElement === el));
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
