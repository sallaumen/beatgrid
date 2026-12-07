// Run through genres_desk.exs: folder table, unfiled triage and folder detail on /generos.
// GENRES_SHOTS=/dir also writes a screenshot per viewport and state.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import path from 'node:path';

const { webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const shots = process.env.GENRES_SHOTS;

async function shot(page, name) {
  if (shots) await page.screenshot({ path: path.join(shots, name + '.png'), fullPage: true });
}

async function noSidewaysScroll(page, label) {
  const [content, viewport] = await page.evaluate(() => [
    document.documentElement.scrollWidth,
    document.documentElement.clientWidth,
  ]);
  assert(content <= viewport, `${label}: page scrolls sideways (${content} > ${viewport})`);
}

const browser = await webkit.launch();
try {
  for (const [width, height] of [[1280, 720], [1440, 900], [390, 844]]) {
    const size = width + '×' + height;
    const page = await browser.newPage({ viewport: { width, height } });
    await page.goto(process.argv[2] + '/generos');
    await page.locator('[data-phx-main].phx-connected').waitFor();

    // Unfiled tracks open first, with their counts and the one filled action.
    await page.getByText('24 sem pasta · 3 com sugestão · 21 nunca classificadas').waitFor();
    await page.getByRole('button', { name: 'Classificar 21 com IA' }).waitFor();
    await noSidewaysScroll(page, size + ' triage');
    await shot(page, `triage-${width}`);

    // Measurements are mono and inside the cockpit band.
    const count = page.locator('#genre-row-forro_roots td a').first();
    const style = await count.evaluate(el => {
      const s = getComputedStyle(el);
      return [s.fontFamily, parseFloat(s.fontSize)];
    });
    assert(/Plex Mono/.test(style[0]), 'folder count is not mono: ' + style[0]);
    assert(style[1] >= 10 && style[1] <= 13, 'folder count is ' + style[1] + 'px');

    // Picking tracks reveals the move bar; nothing moves until it is submitted.
    await page.getByLabel('Selecionar todas as faixas sem gênero').check();
    await page.getByRole('button', { name: 'Mover 24 faixas' }).waitFor();
    await shot(page, `triage-picked-${width}`);
    await page.getByRole('button', { name: 'Limpar seleção' }).click();

    // Arrow keys walk the rows and leave a visible mark; Enter opens the criterion.
    await page.locator('#genre-row-inbox-link').focus();
    await page.keyboard.press('ArrowDown');
    await page.locator('#genre-mpb').waitFor();
    assert.equal(await page.evaluate(() => document.activeElement.id), 'genre-row-mpb-link');
    await page.getByRole('button', { name: 'Conferir 3 faixas com IA' }).waitFor();
    await page.getByRole('link', { name: '2 sugestões de saída pendentes' }).waitFor();
    await noSidewaysScroll(page, size + ' folder');
    await shot(page, `folder-${width}`);

    await page.keyboard.press('ArrowDown');
    await page.keyboard.press('ArrowDown');
    await page.locator('#genre-forro_roots').waitFor();
    await page.keyboard.press('Enter');
    await page.locator('#description-forro_roots').waitFor();
    await page.waitForFunction(() => document.activeElement.id === 'description-forro_roots');
    await noSidewaysScroll(page, size + ' editor');
    await shot(page, `editor-${width}`);

    await page.close();
    console.log('webkit', size, 'triage, row keys, folder detail and editor passed');
  }
} finally {
  await browser.close();
}
