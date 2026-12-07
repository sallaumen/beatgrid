// Start with rescue.exs: a ghost track, its quarantined twin, a sync-conflict copy and a small quarantine.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { join } from 'node:path';

const { webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const [base, ghost, twin, orphan] = process.argv.slice(2);
const shots = process.env.BEATGRID_SCREENSHOTS;
const px = (page, selector) => page.locator(selector).first().evaluate(el => getComputedStyle(el).fontSize);

const browser = await webkit.launch();
try {
  for (const [width, height] of [[1440, 900], [390, 844]]) {
    const page = await browser.newPage({ viewport: { width, height } });
    const errors = [];
    page.on('pageerror', error => errors.push(String(error)));
    page.on('console', message => message.type() === 'error' && errors.push(message.text()));

    await page.goto(base + '/resgate');
    await page.locator('[data-phx-main].phx-connected').waitFor();
    const fits = () => page.evaluate(() => document.documentElement.scrollWidth <= innerWidth);
    assert(await fits(), 'the page must not scroll sideways at ' + width);

    // Cockpit-Type and Mono-Data, measured where the browser computes them.
    assert.equal(await px(page, '#arquivos-danificados h2'), '18px');
    assert.equal(await px(page, '#arquivo-' + ghost + ' [data-candidate] p.font-mono'), '11px');
    assert.match(await page.locator('#veredito').innerText(), /1\s+faixa não toca/);
    assert.equal(await page.locator('[data-nav-count="resgate"]').count(), 1);
    assert.equal(await page.locator('audio[autoplay]').count(), 0);
    if (shots) await page.screenshot({ path: join(shots, 'rescue-' + width + '.png'), fullPage: true });

    // Arming a restore moves focus to the confirmation and Escape backs out.
    const arm = page.locator('#arquivo-' + twin + ' button[phx-click="arm"]');
    await arm.focus();
    await arm.press('Enter');
    const confirm = page.locator('#armed-' + twin + ' button[phx-click="unquarantine"]');
    await confirm.waitFor();
    await page.waitForFunction(id => document.activeElement?.closest('#armed-' + id), twin);
    const ring = await confirm.evaluate(el => getComputedStyle(el).outlineStyle + ' ' + getComputedStyle(el).boxShadow);
    assert.notEqual(ring, 'none none', 'the focused confirmation needs a visible mark');
    assert(await fits());
    if (shots) await page.screenshot({ path: join(shots, 'rescue-armed-' + width + '.png'), fullPage: true });
    await page.keyboard.press('Escape');
    await confirm.waitFor({ state: 'detached' });

    // A copy without origin: pick the folder, read the preview, cancel.
    await page.locator('#folder-' + orphan).selectOption('Forró Roots');
    await page.locator('#restore-to-' + orphan + ' button[type="submit"]').press('Enter');
    await page.locator('#armed-' + orphan).getByText('Forró Roots/FESTA DE ADEUS.mp3').waitFor();
    await page.keyboard.press('Escape');

    // Selection brings the batch bar; clearing takes it away.
    await page.locator('#select-visible').click();
    await page.locator('#quarantine-batch').getByRole('button', { name: /Restaurar 4/ }).waitFor();
    assert(await fits());
    if (shots) await page.screenshot({ path: join(shots, 'rescue-batch-' + width + '.png'), fullPage: true });
    await page.getByRole('button', { name: 'Limpar seleção' }).click();
    await page.locator('#quarantine-batch').waitFor({ state: 'detached' });

    if (width === 390) {
      // Last pass only: adopt the quarantined copy and see the result stay with its undo.
      await page.locator('#arquivo-' + ghost + ' [data-candidate="quarantine"] button[phx-click="adopt"]').click();
      await page.locator('#resolvida-' + ghost).getByText('Consertada').waitFor();
      await page.locator('[data-nav-count="resgate"]').waitFor({ state: 'detached' });
      assert.match(await page.locator('#veredito').innerText(), /Biblioteca íntegra/);
      if (shots) await page.screenshot({ path: join(shots, 'rescue-resolved-' + width + '.png'), fullPage: true });
      await page.locator('#resolvida-' + ghost).getByRole('button', { name: /Desfazer/ }).click();
      await page.locator('#arquivo-' + ghost).waitFor();
    }

    assert.deepEqual(errors, []);
    await page.close();
    console.log('webkit', width, height, 'rescue verdict, armed restore, folder choice, batch bar passed');
  }
} finally {
  await browser.close();
}
