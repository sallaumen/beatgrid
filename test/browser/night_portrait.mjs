// Start with night_portrait.exs: a set of five records, one of them without its file.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const { webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const [base, set] = process.argv.slice(2);
const browser = await webkit.launch();
try {
  for (const [width, height] of [[1280, 720], [3440, 1300]]) {
    const context = await browser.newContext({ viewport: { width, height }, acceptDownloads: true });
    const page = await context.newPage();
    page.setDefaultTimeout(15_000);
    // The app's player is a plain media element: nothing may reach a speaker.
    await page.addInitScript(() => {
      const play = HTMLMediaElement.prototype.play;
      HTMLMediaElement.prototype.play = function () { this.muted = true; return play.call(this); };
    });
    // The media changes state before the page that listens to it: wait for the page.
    const playButton = label => page.waitForFunction(
      text => document.querySelector('#night-play').innerText.trim() === text, label);
    const errors = [];
    page.on('pageerror', error => errors.push(String(error)));
    await page.goto(`${base}/set/${set}`);
    await page.locator('[data-phx-main].phx-connected').waitFor();
    await page.locator('#set-portrait').click();
    await page.waitForURL('**/retrato');

    // Every wave is read before the poster can be saved.
    const save = page.locator('#night-save');
    await page.waitForFunction(() => document.querySelector('#night-save')?.disabled === false);
    assert.equal(await page.locator('.rec').count(), 5);
    // Five records leave room for a name longer than its record: it takes a second line.
    assert.deepEqual(await page.locator('.rec b').evaluateAll(names => names
      .filter(el => el.scrollWidth > el.clientWidth + 1 || el.scrollHeight > el.clientHeight + 2).map(el => el.textContent)), []);
    assert.match(await page.locator('#night-stats').innerText(), /5 gravações .* 1 respiro .*1 não toca/);
    const drawn = await page.locator('#night-land').evaluate(canvas => {
      const { data } = canvas.getContext('2d').getImageData(0, 0, canvas.width, canvas.height);
      return data.some((value, index) => index % 4 === 3 && value > 0);
    });
    assert(drawn, 'the landscape must be painted');
    const over = await page.evaluate(() => [document.documentElement.scrollWidth - innerWidth, document.documentElement.scrollHeight - innerHeight]);
    assert(over.every(px => px <= 2), `the page must fit ${width}x${height}, over by ${over}`);

    // Keyboard: walk to the second record, ten seconds in, and play from there.
    await page.keyboard.press('ArrowRight');
    await page.keyboard.press('ArrowRight');
    assert.equal(await page.evaluate(() => document.activeElement.dataset.i), '1');
    await page.keyboard.press('Shift+ArrowRight');
    await page.keyboard.press('Enter');
    await page.waitForFunction(() => { const a = document.querySelector('#player-audio'); return !a.paused && a.currentTime >= 10; });
    await page.waitForFunction(() => document.querySelector('#night-now').innerText.includes('Xote do ensaio 2'));
    await playButton('Pausar');
    await page.keyboard.press('Space');
    await page.waitForFunction(() => document.querySelector('#player-audio').paused);
    await playButton('Tocar');

    // A record without its file says so and leaves the player alone.
    const src = await page.locator('#player-audio').getAttribute('src');
    await page.locator('.rec').nth(3).click();
    await page.locator('#night-toast').getByText('não tem arquivo que toque').waitFor();
    assert.equal(await page.locator('#player-audio').getAttribute('src'), src);

    // The Telão follows a booth in another window, names a request that is not in the set, and
    // this window starts no second sound meanwhile.
    const [first, , third] = await page.locator('.rec').evaluateAll(recs => recs.map(rec => rec.getAttribute('aria-label')));
    const booth = await context.newPage();
    await booth.goto(base + '/ajustes');
    const tell = message => booth.evaluate(message => {
      window.air ||= new BroadcastChannel('beatgrid:on-air');
      window.air.postMessage(message);
    }, message);
    const title = page.locator('#night-hall-title');
    await page.locator('#night-hall-open').click();
    await title.waitFor();
    const heard = JSON.parse(await page.locator('#night-portrait').getAttribute('data-night')).tracks;
    await tell({ track: heard[2].id, title: heard[2].title, artist: heard[2].artist, ms: heard[2].ms, at: 3 });
    await title.getByText(heard[2].title, { exact: true }).waitFor();
    assert(third.includes(heard[2].title) && !first.includes(heard[2].title));
    await tell({ track: '00000000-0000-4000-8000-000000000000', title: 'Pedido da pista', artist: 'Convidado', ms: 90_000, at: 1 });
    await title.getByText('Pedido da pista', { exact: true }).waitFor();
    // A washed screen lifts the black floor. Names and time retain
    // the same bright ink as the title, even on a rotated projector.
    await page.setViewportSize({width: 1080, height: 1920});
    assert.ok(await page.evaluate(() => {
      const style = id => getComputedStyle(document.querySelector("#night-hall-" + id));
      return ["artist", "clock"].every(id => style(id).color === style("title").color &&
        parseFloat(style(id).fontSize) >= 32);
    }));
    await page.setViewportSize({width, height});
    await page.keyboard.press('Escape');
    await title.waitFor({ state: 'hidden' });
    await page.locator('#night-reading').getByText('Acompanhando a cabine').waitFor();
    assert.equal(await page.locator('#night-play').isVisible(), false);
    await tell(null);
    await page.locator('#night-play').waitFor();
    await booth.close();

    // A plan by itself is never evidence of a broadcast. The review re-reads
    // local entries on each open, even with the portrait already mounted.
    const after = page.locator('#night-after-open');
    await after.click();
    assert.match(await page.locator('#night-after-empty').innerText(), /Discotecagem[\s\S]*navegador/);
    await page.keyboard.press('Escape');
    await page.evaluate(() => {
      const first = {id: 'a', title: 'Saída'}, second = {id: 'b', title: 'Chegada'};
      const other = {id: 'c', title: 'Pedido <b>da pista</b>'};
      const run = {
        at: 1, name: 'Ensaio', plan: [first, second],
        plays: [{...first, at: 1}, {...other, at: 2}],
        scores: [{at: 3, points: -4, where: 'Saída → Pedido', reason: 'Silêncio'}],
      };
      localStorage.setItem('beatgrid:after:v1:test', JSON.stringify(run));
      localStorage.setItem('beatgrid:after:v1:earlier', JSON.stringify({
        ...run, name: 'Baile de sexta no Galpão', at: 0,
      }));
    });
    await after.press('Enter');
    await page.locator('#night-after-review').getByText('Silêncio').waitFor();
    assert.equal((await page.locator('#night-after-diff').innerText()).trim(), 'Só mudanças');
    await page.locator('#night-after-jump').press('Enter');
    assert.equal(await page.evaluate(() => document.activeElement.id), 'night-after-missing');
    for (const narrow of [375, 320]) {
      await page.setViewportSize({width: narrow, height: 660});
      assert.ok(await page.locator('#night-after').evaluate(dialog => {
        const panes = [dialog, ...dialog.querySelectorAll('section')];
        const {left, right} = dialog.getBoundingClientRect();
        const controls = dialog.querySelectorAll('button, select, .after-label');
        return panes.every(pane => pane.scrollHeight <= pane.clientHeight + 1) &&
          dialog.querySelector('kbd').offsetWidth > 0 && dialog.scrollWidth === dialog.clientWidth &&
          [...controls].every(control => {
            const rect = control.getBoundingClientRect();
            return rect.left >= left && rect.right <= right;
          });
      }), `long option must not widen the dialog at ${narrow}px`);
    }
    const picker = page.locator('#night-after-select');
    await picker.selectOption({ index: 1 });
    assert.match(await page.locator('#night-after-count').innerText(), /Baile de sexta no Galpão/);
    await picker.selectOption({ index: 0 });
    await page.setViewportSize({width, height});
    await page.locator('#night-after-diff').press('Enter');
    assert.equal(await page.locator('#night-after-plays li:visible').count(), 1);
    assert.match(await page.locator('#night-after-plays').innerText(), /Pedido <b>da pista<\/b>/);
    assert.match(await page.locator('#night-after-missing').innerText(), /Chegada/);
    page.once('dialog', d => d.accept());
    await page.locator('#night-after-forget').click();
    await page.waitForFunction(() => document.querySelectorAll('#night-after-select option').length === 1);
    assert.match(await page.locator('#night-after-select option').innerText(), /Baile de sexta/);
    page.once('dialog', d => d.accept());
    await page.locator('#night-after-forget').click();
    await page.locator('#night-after-empty').waitFor();
    await page.keyboard.press('Escape');
    assert.equal(await page.evaluate(() => document.activeElement.id), 'night-after-open');

    const download = page.waitForEvent('download');
    await save.click();
    assert.equal((await download).suggestedFilename(), 'baile-de-sao-joao.png');
    const story = page.waitForEvent('download');
    await page.locator('#night-story').click();
    assert.equal((await story).suggestedFilename(), 'baile-de-sao-joao-story.png');
    assert.deepEqual(errors, []);
    await context.close();
    console.log('webkit', width, height, 'portrait drawn, played by keyboard, missing file and poster passed');
  }
} finally {
  await browser.close();
}
