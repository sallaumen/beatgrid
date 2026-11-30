// Run through recording_review.exs so every edit rolls back with the sandbox.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { join } from 'node:path';

const require = createRequire(import.meta.url);
const { chromium, webkit } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const route = process.argv[2];
assert.ok(route && /^http:\/\/localhost:\d+\/sets-online\//.test(route), 'Expected fixture URL');
const evidence = process.env.BEATGRID_RECORDING_EVIDENCE;
const focused = locator => locator.evaluate(el => el === document.activeElement);

async function review(page, name) {
  await page.goto(route);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  await page.evaluate(() => document.fonts.ready);
  const next = page.locator('#mix-review-next');
  const cues = page.locator('[data-segment-marker]');
  const rows = page.locator('[data-seg]');
  const target = rows.nth(7);
  const audio = page.locator('#mix-audio');

  assert.match(await next.innerText(), /Revisar 2 faixas sem título/);
  assert.equal(await cues.count(), 24);
  assert.equal(await cues.evaluateAll(items => items.filter(el => el.tabIndex === 0).length), 1);
  await cues.first().focus();
  await page.keyboard.press('End');
  await page.keyboard.press('Tab');
  await page.keyboard.press('Shift+Tab');
  assert.ok(await focused(cues.last()));
  await page.keyboard.press('ArrowLeft');
  await page.keyboard.press('Enter');
  assert.ok(await focused(rows.nth(22).locator('summary')));
  assert.ok(await page.evaluate(() => document.documentElement.scrollHeight <= innerHeight &&
    document.documentElement.scrollWidth <= innerWidth));

  await target.locator('[data-seg-play]').click();
  await page.waitForFunction(() => {
    const player = document.getElementById('mix-audio');
    return !player.paused && player.currentTime >= 35 && player.currentTime < 40;
  });
  await audio.evaluate(player => player.pause());
  const time = await audio.evaluate(player => player.currentTime);
  await next.focus();
  await page.keyboard.press('Enter');
  assert.ok(await focused(target.locator('summary')));
  await page.keyboard.press('Tab');
  assert.ok(await focused(target.locator('input[name=artist]')));
  assert.ok(await audio.evaluate(player => player.paused));
  assert.ok(Math.abs(time - await audio.evaluate(player => player.currentTime)) < 0.2);
  if (evidence) await page.screenshot({ path: join(evidence, name + '-review.png') });

  await target.locator('input[name=title]').fill('Resfulego');
  await target.locator('button[type=submit]').press('Enter');
  await page.getByRole('link', { name: 'Revisar 1 faixa sem título' }).waitFor();
  assert.equal(await cues.nth(7).evaluate(el => el.tabIndex === 0 && el.getAttribute('aria-current') === 'location'), true);
  await next.focus();
  await page.keyboard.press('Enter');
  assert.ok(await focused(rows.nth(20).locator('summary')));
  await page.reload();
  await page.locator('[data-phx-main].phx-connected').waitFor();
  assert.match(await target.locator('summary').innerText(), /Resfulego/);
  if (evidence) await page.screenshot({ path: join(evidence, name + '-timeline.png') });

  // Restore the sole changed field for the next viewport in the shared scenario.
  await target.locator('summary').click();
  await target.locator('input[name=title]').fill('');
  await target.locator('button[type=submit]').click();
  await page.getByRole('link', { name: 'Revisar 2 faixas sem título' }).waitFor();
}

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    for (const viewport of [{ width: 1280, height: 720 }, { width: 3440, height: 1440 }]) {
      const name = engine.name() + '-' + viewport.width;
      const page = await browser.newPage({ viewport });
      await review(page, name);
      console.log(name + ' passed');
      await page.close();
    }
  } finally {
    await browser.close();
  }
}
