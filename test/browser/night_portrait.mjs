// Start with night_portrait.exs: a set of five records, one of them without its file.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const { webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const [base, set] = process.argv.slice(2);
const browser = await webkit.launch();
const painted = page => page.locator('#night-land').evaluate(canvas => {
  const { data } = canvas.getContext('2d').getImageData(0, 0, canvas.width, canvas.height);
  return data.some((value, index) => index % 4 === 3 && value > 0);
});
try {
  // With no internet the pages open in the app's own typefaces and ask nobody outside.
  {
    const context = await browser.newContext({ viewport: { width: 1280, height: 720 } });
    const page = await context.newPage();
    page.setDefaultTimeout(15_000);
    const outside = [];
    await page.route(url => url.origin !== new URL(base).origin, route => { outside.push(route.request().url()); });
    for (const path of ['/discotecagem', `/set/${set}/retrato`]) {
      await page.goto(base + path, { waitUntil: 'commit' });
      await page.locator('[data-phx-main].phx-connected').waitFor();
      await page.waitForFunction(() => ['Space Grotesk', 'IBM Plex Mono'].every(family =>
        [...document.fonts].some(face => face.family.includes(family) && face.status === 'loaded')));
      assert.deepEqual(await page.evaluate(() => [...document.fonts].filter(face => face.status === 'error').map(face => face.family)), []);
    }
    assert.deepEqual(outside, []);
    await context.close();
    console.log('webkit booth and portrait open in their own typefaces with no internet');
  }
  for (const [width, height] of [[1280, 720], [1280, 800], [3440, 1300]]) {
    const context = await browser.newContext({ viewport: { width, height } });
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
    await page.addInitScript(() => {
      if (sessionStorage.seeded) return;
      sessionStorage.seeded = localStorage['beatgrid:after:v1:old'] = localStorage['beatgrid:kept'] = '{}';
    });
    const errors = [];
    page.on('pageerror', error => errors.push(String(error)));
    await page.goto(`${base}/set/${set}`);
    await page.locator('[data-phx-main].phx-connected').waitFor();
    await page.locator('#set-portrait').click();
    await page.waitForURL('**/retrato');

    // The page is ready once every wave is read.
    await page.waitForFunction(() => document.querySelector('#night-name')?.textContent && !document.querySelector('#night-reading').textContent);
    assert.equal(await page.locator('.rec').count(), 5);
    // Five records leave room for a name longer than its record: it takes a second line.
    assert.deepEqual(await page.locator('.rec b').evaluateAll(names => names
      .filter(el => el.scrollWidth > el.clientWidth + 1 || el.scrollHeight > el.clientHeight + 2).map(el => el.textContent)), []);
    assert.match(await page.locator('#night-stats').innerText(), /5 gravações .* 1 respiro .*1 não toca/);
    // Under each name, its hour and nothing else; the foot names the folder colours only.
    for (const hour of await page.locator('.rec small').allInnerTexts()) assert.match(hour, /^\d\d:\d\d( não toca)?$/);
    assert.deepEqual(await page.locator('#night-portrait footer li').allInnerTexts(), await page.locator('#night-folders li').allInnerTexts());
    assert(await painted(page), 'the waves must be painted');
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

    // With the player over the window's foot, a tip still ends inside the portrait.
    await page.keyboard.press('ArrowRight');
    await page.locator('#night-tip.show').waitFor();
    assert(await page.evaluate(() => document.querySelector('#night-tip').getBoundingClientRect().bottom
      <= document.querySelector('#night-portrait').getBoundingClientRect().bottom), 'the player hides the tip');
    assert.match(await page.locator('#night-tip').innerText(), /LUFS\s*−14,0/i);

    // A record without its file says so and leaves the player alone.
    const src = await page.locator('#player-audio').getAttribute('src');
    await page.locator('.rec').nth(3).click();
    await page.locator('#night-toast').getByText('não tem arquivo que toque').waitFor();
    assert.equal(await page.locator('#player-audio').getAttribute('src'), src);

    // With a booth playing in another window the portrait follows it, and starts no second sound.
    const booth = await context.newPage();
    await booth.goto(base + '/ajustes');
    const tell = message => booth.evaluate(message => {
      window.air ||= new BroadcastChannel('beatgrid:on-air');
      window.air.postMessage(message);
    }, message);
    const heard = JSON.parse(await page.locator('#night-portrait').getAttribute('data-night')).tracks;
    await tell({ track: heard[2].id, at: 3 });
    await page.locator('#night-now').getByText(heard[2].title, { exact: true }).waitFor();
    await page.locator('#night-reading').getByText('Acompanhando a cabine').waitFor();
    assert.equal(await page.locator('#night-play').isVisible(), false);
    await page.locator('.rec').nth(0).click();
    await page.locator('#night-toast').getByText('A cabine está tocando').waitFor();
    assert.equal(await page.locator('#player-audio').evaluate(audio => audio.paused), true);
    await tell(null);
    await page.locator('#night-play').waitFor();
    await booth.close();

    // What an earlier version kept of past nights is gone, and nothing else is.
    assert.deepEqual(await page.evaluate(() => Object.keys(localStorage).filter(key => key.startsWith('beatgrid:after') || key === 'beatgrid:kept')), ['beatgrid:kept']);

    assert.deepEqual(errors, []);
    await context.close();
    console.log('webkit', width, height, 'portrait drawn, played by keyboard, missing file and booth followed');
  }
} finally {
  await browser.close();
}
