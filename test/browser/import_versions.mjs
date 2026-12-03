import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { join } from 'node:path';

const { chromium, webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const base = process.argv[2];
const audio = readFileSync(new URL('../support/fixtures/sample.mp3', import.meta.url)).toString('base64');
const player = {
  contentType: 'text/html; charset=utf-8',
  body: `<audio src="data:audio/mpeg;base64,${audio}" loop></audio>
    <button onclick="document.querySelector('audio').play()">Ouvir áudio de teste</button>`,
};
for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    for (const viewport of [{ width: 1280, height: 720 }, { width: 3440, height: 1440 }]) {
      const page = await browser.newPage({ viewport });
      const players = [];
      let holdFirst;
      const firstRequest = new Promise(resolve => { holdFirst = resolve; });
      await page.route('https://www.youtube-nocookie.com/embed/**', route => {
        const path = new URL(route.request().url()).pathname;
        players.push(path);
        if (path === '/embed/aaaaaaaaaaa') {
          holdFirst(route);
          return;
        }
        return route.fulfill(player);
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
      assert.equal(await page.getByRole('button', { name: 'Baixar 0 faixas' }).isDisabled(), true);
      const pendingFirst = await firstRequest;
      await second.getByRole('checkbox').check();
      await second.getByRole('button').press('Enter');
      await page.locator('#audition-player-aaaaaaaaaaa').waitFor({ state: 'detached' });
      await page.locator('#audition-player-bbbbbbbbbbb').waitFor();
      await pendingFirst.fulfill(player);
      const currentPlayer = page.frameLocator('#audition-player-bbbbbbbbbbb');
      await currentPlayer.getByRole('button', { name: 'Ouvir áudio de teste' }).click();
      const frame = page.frames().find(frame => new URL(frame.url()).pathname === '/embed/bbbbbbbbbbb');
      await frame.waitForFunction(() => {
        const audio = document.querySelector('audio');
        return !audio.paused && audio.currentTime > 0;
      });
      assert.deepEqual(page.frames().filter(frame => frame.parentFrame()).map(frame => new URL(frame.url()).pathname), ['/embed/bbbbbbbbbbb']);
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
      if (process.env.BEATGRID_IMPORT_EVIDENCE) {
        await page.screenshot({ path: join(process.env.BEATGRID_IMPORT_EVIDENCE, engine.name() + '-' + viewport.width + '.png') });
      }
      await page.locator('#audition-panel').getByRole('button', { name: 'Fechar prévia' }).press('Enter');
      await page.locator('#audition-player-bbbbbbbbbbb').waitFor({ state: 'detached' });
      assert.equal(await page.evaluate(() => document.activeElement.id), 'audition-bbbbbbbbbbb');
      await page.getByRole('button', { name: 'Baixar 1 faixa' }).dblclick();
      await page.locator('#download-activity[data-batch] h2', { hasText: 'Lote de downloads' }).waitFor();
      assert.equal(await page.locator('#download-rows li').count(), 1);
      assert.match(await page.locator('#download-rows').innerText(), /estúdio/);
      assert.doesNotMatch(await page.locator('#download-rows').innerText(), /ao vivo/);
      assert.deepEqual(players, ['/embed/aaaaaaaaaaa', '/embed/bbbbbbbbbbb']);
      await page.close();
      console.log(engine.name(), viewport.width, 'late A discarded, B playing, double confirmation, one studio download');
    }
  } finally {
    await browser.close();
  }
}
