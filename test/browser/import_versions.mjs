import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { join } from 'node:path';
import test from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';

const { chromium, webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const base = process.argv[2];
const audio = readFileSync(new URL('../support/fixtures/sample.mp3', import.meta.url)).toString('base64');
const player = {
  contentType: 'text/html; charset=utf-8',
  // WebKit drops the charset of a fulfilled frame response and reads the page as windows-1252.
  // Muted: the check reads the media clock, and nothing reaches the speakers.
  body: `<meta charset="utf-8"><audio src="data:audio/mpeg;base64,${audio}" loop muted></audio>
    <button onclick="document.querySelector('audio').play()">Ouvir áudio de teste</button>`,
};
// Let the server finish the new review while the first form is still on screen.
async function confirmReplacedReview(browser) {
  const page = await browser.newPage();
  const secondTitle = 'Faixa exclusiva da segunda lista';
  const secondReady = Promise.withResolvers();
  let holdPatches = false;
  const pending = [];
  let client;
  await page.routeWebSocket('**/live/websocket*', route => {
    client = route;
    const server = route.connectToServer();
    server.onMessage(message => {
      if (!holdPatches) return route.send(message);
      pending.push(message);
      if (message.toString().includes(secondTitle)) secondReady.resolve(true);
    });
  });

  await page.goto(new URL('/importados', base).href);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  const links = page.getByLabel('Link do Spotify ou do YouTube');
  const preview = page.getByRole('button', { name: 'Conferir músicas' });
  const submit = page.getByRole('button', { name: 'Baixar 1 faixa' });
  await links.fill('https://www.youtube.com/playlist?list=PLfirst');
  await preview.click();
  await page.locator('#video-preview-ccccccccccc').getByRole('checkbox').check();
  await submit.waitFor();

  const source = page.locator('details:has(#link-preview)');
  if (!await source.evaluate(details => details.open)) await source.locator('summary').click();
  holdPatches = true;
  await links.fill('https://www.youtube.com/playlist?list=PLsecond');
  await preview.click();
  assert.ok(await Promise.race([secondReady.promise, delay(10000, false, { ref: false })]),
    'The server should produce the second playlist before the first form is submitted');
  assert.match(await page.locator('#confirm-downloads').innerText(), /Primeira lista/);
  await submit.click();
  holdPatches = false;
  for (const message of pending) client.send(message);

  const freshTrack = page.locator('#video-preview-ddddddddddd');
  const batch = page.locator('#download-activity[data-batch]');
  const confirmFresh = async () => {
    await freshTrack.getByRole('checkbox').check();
    await submit.click();
  };
  // A stale submission can open a batch while the new checkbox is being clicked.
  await Promise.race([confirmFresh(), batch.waitFor()]);
  await batch.waitFor();
  assert.equal(await batch.locator('#download-rows li').count(), 1);
  assert.match(await batch.locator('#download-rows').innerText(), /Faixa exclusiva da segunda lista/);
  await page.close();
}

// After a playlist becomes a set, closing its receipt hands back an empty, focused link field.
async function closeSetReceipt(browser, first) {
  const page = await browser.newPage();
  await page.goto(new URL('/importados', base).href);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  const links = page.getByLabel('Link do Spotify ou do YouTube');
  await links.fill('https://open.spotify.com/playlist/' + first);
  await page.getByRole('button', { name: 'Conferir músicas' }).click();
  const missing = page.locator('#spotify-filters [phx-value-filter=missing]');
  await missing.press('Enter');
  const prepare = page.locator('#prepare-playlist-set');
  await prepare.press('Enter');
  await page.locator('#playlist-set-versions').waitFor();
  await page.waitForFunction(() => document.activeElement?.id === 'back-to-playlist');
  await page.keyboard.press('Enter');
  await page.waitForFunction(() => document.activeElement?.id === 'prepare-playlist-set');
  assert.equal(await missing.getAttribute('aria-pressed'), 'true');
  assert.equal(await page.locator('#spotify-tracks li').count(), 1);
  await page.keyboard.press('Enter');

  const versions = page.locator('#set-version-0');
  const alternate = page.locator('#set-alternative-0');
  await versions.selectOption('link');
  await versions.focus();
  await page.keyboard.press('Tab');
  assert.ok(await alternate.evaluate(el => el === document.activeElement && el.required));
  assert.ok(await alternate.evaluate(el => {
    const field = el.getBoundingClientRect();
    const clip = el.form.getBoundingClientRect();
    const css = getComputedStyle(el);
    const ring = parseFloat(css.outlineOffset) + parseFloat(css.outlineWidth);
    return field.left - clip.left >= ring && clip.right - field.right >= ring;
  }), 'The scrollable review leaves the focus ring visible');
  await alternate.fill('https://youtu.be/aaaaaaaaaaa');
  await versions.selectOption('eeeeeeeeeee');
  assert.ok(await alternate.isHidden());
  assert.ok(await alternate.isDisabled());
  await page.getByRole('button', { name: 'Criar set e baixar as que faltam' }).click();
  const receipt = page.locator('#playlist-set-receipt');
  await receipt.getByText('Set do baile').waitFor();
  if (process.env.BEATGRID_IMPORT_EVIDENCE) {
    await page.screenshot({ path: join(process.env.BEATGRID_IMPORT_EVIDENCE, 'set-receipt.png') });
  }

  await receipt.getByRole('button', { name: 'Importar outra playlist' }).press('Enter');
  await receipt.waitFor({ state: 'detached' });
  await page.waitForURL(url => url.pathname === '/importados' && url.search === '');
  await page.waitForFunction(() => document.activeElement?.id === 'import-urls');
  assert.equal(await links.inputValue(), '');
  assert.ok(await links.isVisible());

  await page.keyboard.type('https://open.spotify.com/playlist/3rr0JHZ3xzT6YNlVAWIr74');
  await page.getByRole('button', { name: 'Conferir músicas' }).click();
  await page.locator('#online-import-title', { hasText: 'Segundo baile' }).waitFor();
  await page.getByRole('button', { name: 'Montar set da playlist' }).waitFor();
  if (process.env.BEATGRID_IMPORT_EVIDENCE) {
    await page.screenshot({ path: join(process.env.BEATGRID_IMPORT_EVIDENCE, 'next-playlist.png') });
  }
  await page.close();
}

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    if (process.argv[3] === 'replaced-review') {
      await test(engine.name() + ' ignores a submission from the previous playlist', () => confirmReplacedReview(browser));
      continue;
    }
    if (process.argv[3] === 'next-playlist') {
      const first = engine === webkit ? '2qq0JHZ3xzT6YNlVAWIr7W' : '2qq0JHZ3xzT6YNlVAWIr7C';
      await test(engine.name() + ' closes a set receipt for the next playlist', () => closeSetReceipt(browser, first));
      continue;
    }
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
      const switchAudition = viewport.width === 3440;
      if (switchAudition) {
        await second.getByRole('button').press('Enter');
        await page.locator('#audition-player-aaaaaaaaaaa').waitFor({ state: 'detached' });
      }
      await pendingFirst.fulfill(player);

      // Checking a recording for download leaves the explicit audition alone.
      const audibleId = switchAudition ? 'bbbbbbbbbbb' : 'aaaaaaaaaaa';
      const audibleTitle = switchAudition ? 'estúdio' : 'ao vivo';
      const playerId = '#audition-player-' + audibleId;
      assert.ok((await page.locator('#audition-heading').innerText()).includes(audibleTitle));
      assert.ok((await page.locator(playerId).getAttribute('title')).includes(audibleTitle));
      await page.frameLocator(playerId).getByRole('button', { name: 'Ouvir áudio de teste' }).click();
      const childFrames = page.frames().filter(frame => frame.parentFrame());
      assert.deepEqual(childFrames.map(frame => new URL(frame.url()).pathname), ['/embed/' + audibleId]);
      await childFrames[0].waitForFunction(() => {
        const audio = document.querySelector('audio');
        return !audio.paused && audio.currentTime > 0;
      });
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
      if (process.env.BEATGRID_IMPORT_EVIDENCE) {
        await page.screenshot({ path: join(process.env.BEATGRID_IMPORT_EVIDENCE, engine.name() + '-' + viewport.width + '.png') });
      }
      if (switchAudition) {
        await page.locator('#audition-panel').getByRole('button', { name: 'Fechar prévia' }).press('Enter');
        await page.locator(playerId).waitFor({ state: 'detached' });
        assert.equal(await page.evaluate(() => document.activeElement.id), 'audition-' + audibleId);
      }
      await page.getByRole('button', { name: 'Baixar 1 faixa' }).dblclick();
      await page.locator('#download-activity[data-batch] h2', { hasText: 'Lote de downloads' }).waitFor();
      assert.equal(await page.locator('#audition-panel iframe').count(), 0);
      assert.equal(await page.locator('#download-rows li').count(), 1);
      assert.match(await page.locator('#download-rows').innerText(), /estúdio/);
      assert.doesNotMatch(await page.locator('#download-rows').innerText(), /ao vivo/);
      assert.deepEqual(players, switchAudition ? ['/embed/aaaaaaaaaaa', '/embed/bbbbbbbbbbb'] : ['/embed/aaaaaaaaaaa']);
      await page.close();
      console.log(engine.name(), viewport.width, 'playing:', audibleTitle, 'double confirmation, one studio download');
    }
  } finally {
    await browser.close();
  }
}
