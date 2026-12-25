// Start with night_portrait.exs: a set of five records, one of them without its file.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const { webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const [base, set] = process.argv.slice(2);
const browser = await webkit.launch();
try {
  for (const [width, height] of [[1280, 720], [3440, 1300]]) {
    const page = await browser.newPage({ viewport: { width, height }, acceptDownloads: true });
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

    const download = page.waitForEvent('download');
    await save.click();
    assert.equal((await download).suggestedFilename(), 'baile-de-sao-joao.png');
    assert.deepEqual(errors, []);
    await page.close();
    console.log('webkit', width, height, 'portrait drawn, played by keyboard, missing file and poster passed');
  }
} finally {
  await browser.close();
}
