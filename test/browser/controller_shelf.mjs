// The controller's semantic MIDI events must reveal the surface it is navigating.
// No hardware, audio, or library changes are required.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const engines = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const engine = process.env.BEATGRID_BROWSER || 'chromium';
const url = new URL('/discotecagem', process.env.BEATGRID_URL || 'http://127.0.0.1:4003');
const browser = await engines[engine].launch({ headless: true });

try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 600 }, reducedMotion: 'reduce' });
  await page.goto(url.href);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  const set = await page.locator('#dj-set-picker option').evaluateAll(options => options.find(o => o.value)?.value);
  if (set) {
    await page.goto(new URL('?set=' + encodeURIComponent(set), url).href);
    await page.locator('[data-phx-main].phx-connected').waitFor();
  }

  const toggle = page.locator('#dj-workspace-expand');
  const dock = page.locator('#dj-workspace-dock');
  const midi = detail => page.evaluate(detail => window.dispatchEvent(new CustomEvent('dj:midi', { detail })), detail);
  const collapsed = async () => {
    assert.equal(await toggle.getAttribute('aria-expanded'), 'false');
    assert.equal(await dock.isVisible(), false);
  };
  const openedWithoutFocus = async label => {
    assert.equal(await toggle.getAttribute('aria-expanded'), 'true', label + ' should reveal the shelf');
    assert.equal(await dock.isVisible(), true);
    assert.equal(await toggle.evaluate(el => el === document.activeElement), true, 'Controller navigation must not steal keyboard focus');
  };
  const close = async () => {
    await page.locator('#dj-workspace-collapse').click();
    await collapsed();
    await toggle.focus();
  };
  const rail = tab => page.locator('#dj-console[data-rail-tab=' + tab + ']').waitFor();

  await toggle.waitFor({ state: 'visible' });
  await toggle.focus();
  await collapsed();
  await midi({ type: 'focus', index: 1, pressed: false });
  await collapsed();
  await midi({ type: 'crossfader', value: 0.5 }); // ordinary transport, decks remain empty
  await collapsed();
  await midi({ type: 'focus', index: 3, pressed: true }); // FX live on the deck, no shelf
  await midi({ type: 'browse', delta: -1 }); // focus the left deck
  await collapsed();

  await midi({ type: 'browse', delta: 0 });
  await collapsed();
  const visible = selector => page.locator(selector).evaluate(el => el.checkVisibility({ visibilityProperty: true, opacityProperty: true }));
  for (const idle of ['#dj-filter-response-a', '#dj-filter-response-b', '#dj-echo-light']) {
    assert.equal(await visible(idle), false, `${idle} stays quiet until there is something to read`);
  }
  await midi({ type: 'level', deck: 'a', value: 0.5 }); // the knob takes the filter where the screen has it
  await midi({ type: 'level', deck: 'a', value: 0.8 });
  const filters = () => page.evaluate(() => ['a', 'b'].map(id => window.__djEngine.deckMix(id).filter));
  assert.deepEqual(await filters(), [0.6, 0], 'A stationary encoder must keep the filter on deck A');
  await midi({ type: 'browse', delta: 1 });
  await midi({ type: 'level', deck: 'a', value: 0.5 });
  await midi({ type: 'level', deck: 'a', value: 0.3 });
  assert.deepEqual(await filters(), [0.6, -0.4], 'Turning right must still address deck B');
  for (const [deck, label] of [['a', 'Corta graves'], ['b', 'Corta agudos']]) {
    assert.equal(await page.locator(`#dj-filter-response-${deck} [data-filter-label]`).textContent(), label);
    assert.match(await page.locator(`#dj-filter-${deck}`).getAttribute('aria-valuetext'), new RegExp(label));
  }

  const filterB = page.locator('#dj-filter-b');
  await filterB.press('0');
  assert.deepEqual(await filters(), [0.6, 0], 'Zero centers only the focused filter');
  assert.equal(await filterB.getAttribute('aria-valuetext'), 'Filtro aberto');
  assert.deepEqual([await visible('#dj-filter-response-a'), await visible('#dj-filter-response-b')], [true, false]);
  await toggle.focus();

  // Pick the library with a controller focus pad; then resume browse from the
  // same focus section after the DJ explicitly closed the shelf.
  await midi({ type: 'focus', index: 1, pressed: true });
  await rail('biblioteca');
  await openedWithoutFocus('Library focus');
  await close();
  await midi({ type: 'browse', delta: 0 });
  await collapsed();
  await midi({ type: 'browse', delta: 1 });
  await openedWithoutFocus('Library browse');
  await close();

  await midi({ type: 'browse_press', pressed: true });
  await rail('fila');
  await openedWithoutFocus('Switch to queue');
  await close();

  // The transition bank is a disclosure within the shelf. Re-entering it with
  // a focus pad or browsing its controls must show that actual surface.
  await midi({ type: 'focus', index: 4, pressed: true });
  await openedWithoutFocus('Transition focus');
  await page.locator('#dj-details-trans[open] .dj-tool-body').waitFor({ state: 'visible' });
  await close();
  await midi({ type: 'browse', delta: 1 });
  await openedWithoutFocus('Transition browse');
  await page.locator('#dj-details-trans[open] .dj-tool-body').waitFor({ state: 'visible' });
  await close();

  await page.setViewportSize({ width: 1280, height: 720 });
  await toggle.waitFor({ state: 'hidden' });
  await midi({ type: 'focus', index: 1, pressed: true });
  await rail('biblioteca');
  assert.equal(await toggle.getAttribute('aria-expanded'), 'false', 'Notebook layout must not remember a hidden disclosure as open');

  console.log(engine, 'controller focus/browse reveals short shelf; transport, FX and release do not; keyboard focus preserved');
  await page.close();
} finally {
  await browser.close();
}
