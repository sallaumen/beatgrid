// Run through library_row_marks.exs to use the disposable library.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const { webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const shots = process.env.LIBRARY_SHOTS;

async function open(page) {
  await page.goto(process.argv[2]);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  const rows = page.locator('[data-row]');
  assert.equal(await rows.count(), 4);
  return rows;
}

async function layout(page, width) {
  const rows = await open(page);

  if (shots) await page.screenshot({ path: `${shots}/library-${width}-start.png` });
  // Dense rows that fit their pane, with the title keeping its floor.
  const layout = await page.evaluate(() => {
    const pane = document.getElementById('library-rows');
    const row = document.querySelector('[data-row]');
    const title = row.querySelector('a[data-library-return]').parentElement.parentElement;
    return {
      overflow: pane.scrollWidth - pane.clientWidth,
      // A title may still take its second line where the column is at its floor.
      height: Math.min(...Array.from(document.querySelectorAll('[data-row]'), el => el.getBoundingClientRect().height)),
      heights: Array.from(document.querySelectorAll('[data-row]'), el => Math.round(el.getBoundingClientRect().height)),
      title: title.getBoundingClientRect().width,
      length: getComputedStyle(row.querySelector('.lib-length')).display,
      box: getComputedStyle(row.querySelector('.lib-check')).opacity,
      stateFont: getComputedStyle(row.querySelector('[data-problem]')).fontSize,
      chips: Array.from(row.querySelectorAll('[data-problem]')).filter(el => el.getClientRects().length).length,
    };
  });
  assert(layout.overflow <= 0, `rows overflow by ${layout.overflow}px at ${width}`);
  console.log(width, 'row heights', layout.heights.join(' '), 'title', Math.round(layout.title));
  assert(layout.height <= 42, `the shortest row is ${layout.height}px tall at ${width}`);
  assert(layout.title >= 160, `title is ${layout.title}px wide at ${width}`);
  assert.equal(layout.length, 'block');
  assert.equal(layout.box, '0');
  assert.equal(layout.stateFont, '10px');
  // Beside the open filter panel the list is wide enough for two chips from 1520px.
  assert.equal(layout.chips, width < 1520 ? 1 : 2);

  // The artistless track sorts last and says so.
  await rows.last().getByText('sem artista').waitFor();
}

// A phone row has no state column: the gravest problem still shows, on its own line.
async function phone(page) {
  await open(page);
  const seen = await page.evaluate(() => {
    const pane = document.getElementById('library-rows');
    const rows = Array.from(document.querySelectorAll('[data-row]'));
    const shown = row => Array.from(row.querySelectorAll('[data-problem]')).filter(el => el.getClientRects().length);
    return {
      overflow: pane.scrollWidth - pane.clientWidth,
      flagged: rows.filter(row => row.querySelector('[data-problem]')).length,
      marked: rows.filter(row => shown(row).length === 1).length,
      clipped: rows.flatMap(shown).filter(el => el.getBoundingClientRect().right > pane.getBoundingClientRect().right).length,
    };
  });
  assert(seen.overflow <= 0, `phone rows overflow by ${seen.overflow}px`);
  assert(seen.flagged > 0, 'the fixture has no flagged track');
  assert.equal(seen.marked, seen.flagged);
  assert.equal(seen.clipped, 0);
  if (shots) await page.screenshot({ path: `${shots}/library-390.png` });
}

// The marks change the fixture, so they run once.
async function marks(page, width) {
  const rows = await open(page);

  // J/K move a visible cursor; a digit rates that row; typing in search does not.
  await page.locator('#library-rows').focus();
  await page.keyboard.press('j');
  const cursor = page.locator('[data-row][data-cursor]');
  await cursor.getByText('Feira de mangaio').waitFor();
  assert.equal(await cursor.locator('.lib-check').evaluate(el => getComputedStyle(el).opacity), '1');
  await page.keyboard.press('7');
  await cursor.getByRole('button', { name: 'Nota 7 de Feira de mangaio. Mudar.' }).waitFor();
  assert.equal(await page.locator('[data-row][data-cursor]').count(), 1);

  await page.locator('#library-search-input').focus();
  await page.keyboard.type('j3');
  await page.locator('#library-empty-filtered').waitFor();
  await page.locator('#library-search-input').fill('');
  await rows.nth(3).waitFor();
  await page.locator('#library-rows').focus();
  // The cursor outlives the empty result and the score did not change.
  await cursor.getByRole('button', { name: 'Nota 7 de Feira de mangaio. Mudar.' }).waitFor();

  // D toggles the defect mark off; G confirms the candidate two rows down.
  await page.keyboard.press('d');
  await cursor.getByTitle('Tag com defeito').waitFor({ state: 'detached' });
  for (const key of ['j', 'j', 'k', 'j']) await page.keyboard.press(key);
  await cursor.getByText('Xote do terreiro').waitFor();
  await page.keyboard.press('g');
  await cursor.getByRole('button', { name: /^Ouro\. Tirar o selo/ }).waitFor();

  // X selects the cursor row; Shift+click takes the range; the bar offers the fixes.
  await page.keyboard.press('x');
  await page.getByText('1 selecionada', { exact: true }).waitFor();
  await rows.nth(2).locator('[data-select]').click();
  await page.locator('#library-batch-bar').waitFor({ state: 'detached' });
  await rows.nth(0).locator('[data-select]').click();
  await rows.nth(2).locator('[data-select]').click({ modifiers: ['Shift'] });
  await page.getByText('3 selecionadas', { exact: true }).waitFor();
  await page.getByRole('button', { name: /^Detectar marcadores 3$/ }).waitFor();
  if (shots) await page.screenshot({ path: `${shots}/library-${width}.png` });

  // T opens the tag field on the cursor row and Escape gives the keys back.
  await page.getByRole('button', { name: 'Limpar seleção' }).click();
  await page.locator('#library-rows').focus();
  await page.keyboard.press('t');
  await page.getByLabel('Nova tag').waitFor();
  await page.keyboard.type('pico');
  await page.keyboard.press('Enter');
  await cursor.getByTitle('Tag pico').waitFor();
}

const browser = await webkit.launch();
try {
  for (const [width, height] of [[1024, 768], [1280, 800], [1440, 900], [1600, 1000]]) {
    const page = await browser.newPage({ viewport: { width, height } });
    await layout(page, width);
    await page.close();
    console.log(width + '×' + height, 'dense rows passed');
  }
  const narrow = await browser.newPage({ viewport: { width: 390, height: 844 } });
  await phone(narrow);
  await narrow.close();
  console.log('390×844 health marks passed');
  const page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
  await marks(page, 1280);
  await page.close();
  console.log('keyboard marks and range selection passed');
} finally {
  await browser.close();
}
