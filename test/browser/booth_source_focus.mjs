// Read-only browser gate for switching workspaces on the live DJ booth.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const engine = process.env.BEATGRID_BROWSER || 'chromium';
const browsers = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const url = new URL('/discotecagem', process.env.BEATGRID_URL || 'http://127.0.0.1:4003');
const browser = await browsers[engine].launch();

try {
  for (const [width, height] of [[1024, 768], [1512, 860], [3440, 1300]]) {
    const page = await browser.newPage({ viewport: { width, height }, reducedMotion: 'reduce' });
    page.setDefaultTimeout(5000);
    await page.goto(url.href);
    await page.locator('[data-phx-main].phx-connected').waitFor();
    const sources = page.locator('#dj-source-focus');
    const desk = page.locator('#dj-mix-focus');
    const query = page.locator('#dj-lib-query');
    const selected = page.locator('#dj-booth[data-source-focus=true]');
    const audio = await page.locator('#dj-audio-a').elementHandle();
    await sources.click();
    await selected.waitFor();
    assert.ok(await query.evaluate(el => el === document.activeElement));
    assert.ok(await page.locator('#dj-play-a').isVisible() && await page.locator('#dj-xfader').isVisible());
    assert.equal(await page.locator('#dj-jog-a').isVisible(), false);
    const libraryList = await page.locator('#dj-lib-list').boundingBox();
    const workspace = await page.locator('.dj-source-layout').boundingBox();
    assert.ok(libraryList.y + libraryList.height >= workspace.y + workspace.height - 2, 'The catalog takes the room under the condensed decks');
    assert.equal(await page.locator('#dj-padbank-a').isVisible(), false, 'Faixas puts the pads away');
    assert.ok(libraryList.width >= workspace.width - 4, 'An empty queue leaves the full width to the catalog');
    const queueTarget = page.locator('#dj-queue-title button');
    assert.ok(await queueTarget.isVisible(), 'The MIDI target remains available in the compact header');
    const libraryTarget = page.locator('#dj-library-title button');
    assert.equal(await libraryTarget.getAttribute('aria-pressed'), 'true', 'Browse starts on the catalog without a set');
    const header = await queueTarget.boundingBox();
    const searchBox = await query.boundingBox();
    assert.ok(header.x + header.width <= searchBox.x && header.y < searchBox.y + searchBox.height);
    const key = page.locator('#dj-lib-list li .dj-source-key').first();
    if (await key.count()) assert.ok(await key.isVisible());
    assert.deepEqual(await page.evaluate(() => [document.documentElement.scrollWidth, document.documentElement.scrollHeight]), [width, height]);

    const rows = page.locator('#dj-lib-list [data-dj-entry]');
    if (await rows.count() > 1) {
      const title = rows.nth(0).locator('.dj-source-identity a');
      const hint = query.locator('~ [aria-hidden=true]');
      assert.ok(await hint.isVisible(), 'The focused search shows its keyboard entry point');
      await query.press('Shift+ArrowDown');
      assert.ok(await query.evaluate(el => el === document.activeElement));
      await query.press('ArrowDown');
      assert.ok(await title.evaluate(el => el === document.activeElement), 'Down from search enters the catalog');
      assert.equal(await hint.isVisible(), false);
      const deckB = row => rows.nth(row).locator('button[phx-value-deck=b]');
      await deckB(0).focus();
      await page.keyboard.press('ArrowDown');
      assert.ok(await deckB(1).evaluate(el => el === document.activeElement), 'Vertical browse preserves the chosen deck column');
      assert.equal(await page.locator('#dj-audio-b').evaluate(el => el.currentSrc), '', 'Browsing the B column leaves the deck empty');
      await page.keyboard.press('ArrowUp');
      assert.ok(await deckB(0).evaluate(el => el === document.activeElement));
      await page.keyboard.press('ArrowUp');
      assert.ok(await query.evaluate(el => el === document.activeElement));
      const term = (await title.textContent()).trim();
      await query.fill(term);
      await query.press('ArrowDown');
      await page.waitForFunction(term => document.querySelector('#dj-lib-list').dataset.query === term &&
        document.activeElement === document.querySelector('#dj-lib-list .dj-source-identity a'), term);
    }
    await query.fill('zzz-sem-gravacao');
    await query.press('ArrowDown');
    assert.ok(await query.evaluate(el => el === document.activeElement), 'A pending search cannot enter stale results');
    await page.locator('#dj-lib-clear').waitFor();
    await desk.click();
    await page.keyboard.press('/');
    assert.equal(await query.inputValue(), 'zzz-sem-gravacao');
    await query.press('Escape');
    await page.locator('#dj-lib-clear').waitFor({ state: 'hidden' });
    assert.ok(await selected.isVisible());
    assert.equal(await query.inputValue(), '');
    await query.press('Escape');
    await selected.waitFor({ state: 'hidden' });
    assert.equal(await sources.getAttribute('aria-pressed'), 'false');
    assert.ok(await sources.evaluate(el => el === document.activeElement));
    assert.ok(await audio.evaluate(el => el === document.getElementById('dj-audio-a')));

    if (width === 3440) {
      // The same search stays mounted in Mesa, including on small screens
      // without a workspace switch. Escape must supersede the pending input.
      for (const size of [{width, height}, {width: 390, height: 844}]) {
        await page.setViewportSize(size);
        await query.fill('zzz-sem-gravacao');
        await page.locator('#dj-lib-list[data-query="zzz-sem-gravacao"]').waitFor({state: 'attached'});
        await query.fill('outra busca');
        await query.press('Escape');
        assert.equal(await query.inputValue(), '', 'Escape clears the focused search in Mesa');
        await page.locator('#dj-lib-list[data-query=""]').waitFor({state: 'attached'});
        await page.locator('#dj-lib-clear').waitFor({state: 'hidden'});
        assert.ok(await query.evaluate(el => el === document.activeElement));
        assert.equal(await sources.getAttribute('aria-pressed'), 'false');
      }
      await page.setViewportSize({width, height});
    }

    if (width === 1512) {
      const scratch = page.locator('#dj-details-scratch > summary');
      await scratch.press('Enter');
      await page.locator('#dj-scratch-pad').waitFor();
      await page.keyboard.press('/');
      await selected.waitFor();
      await page.keyboard.press('Escape');
      await selected.waitFor({ state: 'hidden' });
      assert.ok(await sources.evaluate(el => el === document.activeElement));
    }

    await sources.click();
    await page.evaluate(() => window.dispatchEvent(new CustomEvent('dj:midi', { detail: { type: 'focus', index: 4, pressed: true } })));
    await selected.waitFor({ state: 'hidden' });
    await page.locator('#dj-details-trans[open] .dj-tool-body').waitFor();
    await page.close();
    console.log(engine, width, height, 'source workspace, transport, search, focus and controller handoff passed');
  }
} finally {
  await browser.close();
}
