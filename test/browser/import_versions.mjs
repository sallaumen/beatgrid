import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { join } from 'node:path';

const { chromium, webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const base = process.argv[2];
for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    for (const viewport of [{ width: 1280, height: 720 }, { width: 3440, height: 1440 }]) {
      const page = await browser.newPage({ viewport });
      const players = [];
      await page.route('https://www.youtube-nocookie.com/embed/**', route => {
        players.push(new URL(route.request().url()).pathname);
        return route.fulfill({ contentType: 'text/html', body: '<body style="margin:0;background:#111418;color:#eee;font:16px system-ui;display:grid;place-items:center">Player de teste</body>'  });
      });
      await page.goto(new URL('/importados', base).href);
      await page.locator('[data-phx-main].phx-connected').waitFor();
      await page.getByLabel('Link do Spotify ou do YouTube').fill('https://open.spotify.com/track/4uLU6hMCjMI75M1A2tKUQC');
      await page.getByRole('button', { name: 'Conferir músicas' }).press('Enter');
      const first = page.locator('#video-preview-aaaaaaaaaaa');
      await first.waitFor();
      assert.match(await first.innerText(), /Trio Oficial/);
      assert.match(await first.innerText(), /03:18/);
      assert.equal(await first.getByRole('link').getAttribute('href'), 'https://www.youtube.com/watch?v=aaaaaaaaaaa');
      assert.deepEqual(players, []);
      const audition = first.getByRole('button');
      await audition.press('Enter');
      await page.locator('#audition-player-aaaaaaaaaaa').waitFor();
      const box = await page.locator('#audition-player-aaaaaaaaaaa').boundingBox();
      assert.ok(box.width >= 200 && box.height >= 200);
      const second = page.locator('#video-preview-bbbbbbbbbbb');
      await second.getByRole('button').press('Enter');
      await page.locator('#audition-player-aaaaaaaaaaa').waitFor({ state: 'detached' });
      await page.locator('#audition-player-bbbbbbbbbbb').waitFor();
      await page.waitForFunction(() => document.querySelector('#audition-player-bbbbbbbbbbb')?.contentWindow != null);
      assert.equal(await page.getByRole('button', { name: 'Baixar 0 faixas' }).isDisabled(), true);
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
      if (process.env.BEATGRID_IMPORT_EVIDENCE) {
        await page.screenshot({ path: join(process.env.BEATGRID_IMPORT_EVIDENCE, engine.name() + '-' + viewport.width + '.png') });
      }
      await page.locator('#audition-panel').getByRole('button', { name: 'Fechar prévia' }).press('Enter');
      await page.locator('#audition-player-bbbbbbbbbbb').waitFor({ state: 'detached' });
      assert.equal(await page.evaluate(() => document.activeElement.id), 'audition-bbbbbbbbbbb');
      await second.getByRole('checkbox').check();
      await page.getByRole('button', { name: 'Baixar 1 faixa' }).press('Enter');
      await page.locator('#download-activity[data-batch] h2', { hasText: 'Lote de downloads' }).waitFor();
      assert.match(await page.locator('#download-rows').innerText(), /estúdio/);
      assert.doesNotMatch(await page.locator('#download-rows').innerText(), /ao vivo/);
      assert.deepEqual(players, ['/embed/aaaaaaaaaaa', '/embed/bbbbbbbbbbb']);
      await page.close();
      console.log(engine.name(), viewport.width, 'track, candidate metadata, keyboard audition and confirmed batch passed');
    }
  } finally {
    await browser.close();
  }
}
