// Read-only layout gate for the three columns: each deck over its pads, the mixer over
// the Passagem; the crates behind Faixas on a notebook and beside the bank on a wide screen.
// Use PLAYWRIGHT_MODULE to select the local browser install.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const engines = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const engine = process.env.BEATGRID_BROWSER || 'chromium';
const url = new URL('/discotecagem', process.env.BEATGRID_URL || 'http://127.0.0.1:4003');
const browser = await engines[engine].launch();

try {
  for (const [width, height] of [[1280, 800], [1512, 860], [2560, 1080], [3440, 1300]]) {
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
    for (const [top, bottom] of [['#dj-deck-a', '#dj-padbank-a'], ['#dj-mixer', '#dj-tools'], ['#dj-deck-b', '#dj-padbank-b']]) {
      const [upper, lower] = [await box(top), await box(bottom)];
      assert.ok(Math.abs(upper.x - lower.x) < 24 && lower.y >= upper.y + upper.height - 1, bottom + ' stands under ' + top);
    }
    const wide = width >= 2560;
    assert.equal(Boolean(library), wide, wide ? 'A wide booth keeps the crates open' : 'A notebook keeps the crates behind Faixas');
    if (width === 3440) {
      for (const panel of ['#dj-queue-panel', '#dj-library-panel']) {
        const first = page.locator(panel + ' [data-dj-entry]').first();
        if (await first.count()) {
          const header = page.locator(panel + ' .dj-source-legend');
          assert.ok(await header.isVisible(), 'A wide crate needs musical column headings during mixing');
          for (const [text, column] of [['BPM', '.dj-source-bpm'], ['Tom', '.dj-source-key'], ['Deck', '.dj-source-load']]) {
            const heading = await header.getByText(text, {exact: true}).boundingBox();
            const cell = await first.locator(column).boundingBox();
            assert.ok(heading && cell && Math.abs(heading.x - cell.x) < 1, text + ' must line up with its data');
          }
        }
      }
    }

    assert.ok(deckA.x < mixer.x && mixer.x < deckB.x, 'The mixer belongs between the two decks');
    if (width === 1280) {
      const transport = () => page.evaluate(() => window.__djEngine.snapshot().xfadePos);
      const crossfader = page.getByRole('slider', { name: 'Crossfader', exact: true });
      const center = page.getByRole('button', { name: 'Centralizar o crossfader' });
      const sendRight = page.getByRole('button', { name: 'Levar o crossfader até B' });
      await sendRight.press('Enter');
      assert.equal(await transport(), 1);
      assert.equal(await sendRight.getAttribute('aria-pressed'), 'true');
      await center.press('Space');
      assert.equal(await transport(), .5);
      await crossfader.press('ArrowRight');
      assert.equal(await transport(), .51);
      assert.equal(await crossfader.getAttribute('aria-valuetext'), '2% para B');
      assert.equal(await center.getAttribute('aria-pressed'), 'false');
      await center.focus();
      // A hardware step close to center must not light the center stop.
      await page.evaluate(() => window.__djEngine.setCrossfader(64 / 127));
      assert.equal(await center.getAttribute('aria-pressed'), 'false');
      assert.ok(await center.evaluate(el => document.activeElement === el));
      await center.press('Enter');
      const before = await transport();
      await page.locator('nav a[href="/jobs"]:visible').first().press('ArrowRight');
      assert.equal(await transport(), before, 'The navigation rail must not move the crossfader');
    }
    if (wide) {
      assert.ok(queue.x >= deckB.x + deckB.width - 1 && library.x >= queue.x + queue.width - 1, 'Fila and Biblioteca sit to the right of the bank');
      assert.ok(Math.abs(queue.y - wave.y) <= 2 && Math.abs(library.y - wave.y) <= 2, 'The crates use the full height');
      assert.ok(main.x + main.width - library.x - library.width < 40, 'The booth should use the full workspace');
    } else {
      await page.locator('#dj-source-focus').click();
      await page.locator('#dj-lib-query').waitFor();
    }
    for (const id of ['#dj-lib-list', '#dj-queue-list']) {
      const list = page.locator(id);
      if (await list.count()) assert.ok((await list.boundingBox()).height >= 88, id + ' should expose at least two rows');
    }
    if (!wide) await page.locator('#dj-mix-focus').click();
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
