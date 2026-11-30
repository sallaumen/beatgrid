// Read-only layout gate. Use PLAYWRIGHT_MODULE to select the local browser install.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const engines = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const engine = process.env.BEATGRID_BROWSER || 'chromium';
const url = new URL('/discotecagem', process.env.BEATGRID_URL || 'http://127.0.0.1:4003');
const browser = await engines[engine].launch();

try {
  for (const [width, height] of [[1280, 720], [1920, 1080], [2560, 1080]]) {
    const page = await browser.newPage({ viewport: { width, height }, reducedMotion: 'reduce' });
    await page.goto(url.href);
    await page.locator('[data-phx-main].phx-connected').waitFor();
    const set = await page.locator('#dj-set-picker option').evaluateAll(options => options.find(o => o.value)?.value);
    if (set) {
      const picker = page.locator('#dj-set-picker select');
      await picker.focus();
      await picker.selectOption(set);
      await page.waitForURL(u => u.searchParams.get('set') === set);
      assert.ok(await picker.evaluate(el => el === document.activeElement), 'Choosing a set from the keyboard keeps focus in the picker');
      const blend = await page.locator('#dj-xfader').inputValue();
      await page.keyboard.press('ArrowRight');
      assert.equal(await page.locator('#dj-xfader').inputValue(), blend, 'Browsing set names must not move the crossfader');
      // Native selects may move to another option with Right. Restore the test set.
      await picker.selectOption(set);
      await page.waitForURL(u => u.searchParams.get('set') === set);
    }

    const box = selector => page.locator(selector).boundingBox();
    const [queue, deckA, mixer, deckB, library, wave, main] = await Promise.all(
      ['#dj-queue-panel', '#dj-deck-a', '#dj-mixer', '#dj-deck-b', '#dj-library-panel', '#dj-waves', 'main'].map(box)
    );
    assert.ok(library, 'The library must have its own visible workspace');
    assert.ok(deckA.x < mixer.x && mixer.x < deckB.x, 'The mixer belongs between the two decks');
    if (width === 1280) {
      assert.ok(queue.y >= deckA.y + deckA.height - 1 && library.y === queue.y, 'Both sources should be below the transport');
    } else {
      assert.ok(queue.x + queue.width <= deckA.x + 1 && library.x >= deckB.x + deckB.width - 1, 'The two crates should flank the instruments');
      assert.ok(Math.abs(queue.y - wave.y) <= 2 && Math.abs(library.y - wave.y) <= 2, 'The outer crates should use the full height');
      assert.ok(queue.x - main.x < 40 && main.x + main.width - library.x - library.width < 40, 'The booth should use the full workspace');
    }
    for (const id of ['#dj-lib-list', '#dj-queue-list']) {
      const list = page.locator(id);
      if (await list.count()) assert.ok((await list.boundingBox()).height >= 88, id + ' should expose at least two rows');
    }
    if (set) {
      const checkSet = page.locator('#dj-preflight-toggle');
      await checkSet.press('Enter');
      const close = page.locator('#dj-preflight button');
      await close.waitFor();
      await page.waitForFunction(() => document.querySelector('#dj-preflight')?.contains(document.activeElement));
      await page.keyboard.press('Escape');
      await close.waitFor({ state: 'hidden' });
      assert.ok(await checkSet.evaluate(el => el === document.activeElement), 'Return focus to the set check');
    }
    const toggle = page.locator('[data-nav-toggle]:visible');
    await toggle.click();
    await page.waitForFunction(() => ['a', 'b'].every(d => {
      const canvas = document.getElementById('dj-wave-' + d);
      return canvas.width === Math.floor(canvas.clientWidth * devicePixelRatio);
    }));
    assert.deepEqual(await page.evaluate(() => [document.documentElement.scrollWidth, document.documentElement.scrollHeight]), [width, height]);
    console.log(engine, width + '×' + height, 'decks, crates and wave resolution passed');
    await page.close();
  }
} finally {
  await browser.close();
}
