// Run through library_batch_move.exs to use the disposable library and manual job queue.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const { chromium, webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');

async function confirmMove(page, engine) {
  await page.goto(process.argv[2]);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  await page.getByRole('button', { name: 'Selecionar', exact: true }).press('Enter');
  for (const title of ['Xote do terreiro', 'Feira de mangaio']) {
    await page.getByRole('button', { name: 'Selecionar ' + title, exact: true }).press('Enter');
  }

  const folder = page.getByLabel('Pasta de destino');
  const move = page.getByRole('button', { name: 'Mover 2 faixas' });
  await folder.selectOption('forro');
  await folder.selectOption('baiao');
  await folder.selectOption('');
  await move.press('Enter');
  assert(await folder.evaluate(el => el.validity.valueMissing && el === document.activeElement));
  assert.equal(await page.locator('[phx-click=toggle_select][aria-pressed=true]').count(), 2);

  await folder.selectOption('forro');
  await folder.focus();
  // macOS WebKit uses Option+Tab for the full native keyboard traversal.
  await folder.press(engine === 'webkit' && process.platform === 'darwin' ? 'Alt+Tab' : 'Tab');
  assert(await move.evaluate(el => el === document.activeElement));
  await page.keyboard.press('Enter');
  await page.getByText('Movimentação solicitada · 2 faixas').waitFor();
  await page.locator('#batch-move').waitFor({ state: 'detached' });
  await page.waitForFunction(() => document.activeElement.id === 'library-selection-done');
}

for (const [engine, type] of Object.entries({ chromium, webkit })) {
  const browser = await type.launch();
  try {
    for (const [width, height] of [[1280, 720], [3440, 1440]]) {
      const page = await browser.newPage({ viewport: { width, height } });
      await confirmMove(page, engine);
      await page.close();
      console.log(engine, width + '×' + height, 'batch destination, explicit submit and return focus passed');
    }
  } finally {
    await browser.close();
  }
}
