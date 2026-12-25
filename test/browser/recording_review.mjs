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

async function enterReviewFromIndex(page, name) {
  const index = new URL('/sets-online', route);
  await page.goto(index.href);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  const complete = page.getByRole('link', {name: /Xote no Mercado das Flores.*Abrir ficha/});
  await complete.waitFor();
  assert.equal(await page.locator('#recorded-mixes article').count(), 4);
  await page.locator('#recordings-review-filter').press('Enter');
  const mixId = new URL(route).pathname.split('/').at(-1);
  const review = page.locator('#review-recording-' + mixId);
  await page.waitForURL('**/sets-online?revisao=sem_titulo');
  await complete.waitFor({state: 'detached'});
  assert.equal(await page.locator('#recorded-mixes article').count(), 3);
  assert.match(await review.getAttribute('aria-label'), /^Revisar 2 faixas sem título/);
  assert.equal((await review.innerText()).trim(), '2');
  if (evidence) await page.screenshot({ path: join(evidence, name + '-queue.png') });

  await review.press('Enter');
  await page.waitForURL(route + '?revisao=sem_titulo');
  // The review link opens the list already filtered, with the first name field focused.
  const title = page.locator('[data-seg-name]').first();
  await page.waitForFunction(() => document.activeElement?.matches('[data-seg-name]'));
  assert.ok(await focused(title));
  assert.equal(await page.locator('[data-seg]').count(), 2);
  assert.equal(await page.locator('#mix-filter-sem_titulo').getAttribute('aria-current'), 'true');
  assert.ok(await page.locator('#mix-audio').evaluate(el => el.paused));
  assert.ok(await title.evaluate(el => {
    const r = el.getBoundingClientRect();
    return r.top >= 0 && r.bottom <= innerHeight;
  }));
  if (evidence) await page.screenshot({ path: join(evidence, name + '-first-title.png') });
  await page.locator('#mix-back-recordings').press('Enter');
  await page.waitForURL('**/sets-online?revisao=sem_titulo');
  await page.locator('#recordings-review-filter[aria-current=true]').waitFor();
}

async function findWantedTrack(page) {
  const input = page.locator('#mix-query');
  await input.fill('varanda');
  await page.waitForURL(url => url.searchParams.get('busca') === 'varanda');
  const first = page.locator('#recorded-mixes article').first();
  await input.press('ArrowDown');
  assert.ok(await focused(first.locator('a').first()));
  await page.keyboard.press('ArrowRight');
  assert.ok(await focused(first.locator('[id^=mix-situation-] a').first()));
  await page.keyboard.press('Enter');
  await page.locator('#mix-filter-biblioteca[aria-current=true]').waitFor();
  await page.locator('#mix-filter-all').press('Enter');
  await page.waitForURL(url => !url.searchParams.has('situacao'));
  await page.reload();
  await page.locator('[data-phx-main].phx-connected').waitFor();
  await page.locator('#mix-back-recordings').press('Enter');
  await page.locator('#recordings-review-filter[aria-current=true]').waitFor();
  assert.equal(await input.inputValue(), 'varanda');
  await input.press('ArrowDown');
  await page.keyboard.press('Escape');
  assert.ok(await focused(input));

  await page.locator('#recordings-wanted-tab').press('Enter');
  await page.locator('#wanted-scroll').waitFor();
  const query = page.locator('#mix-query');
  await query.fill('nenhuma-faixa-nesta-lista');
  await page.waitForURL(url => url.searchParams.get('q') === 'nenhuma-faixa-nesta-lista');
  await page.locator('#mix-search-clear').press('Enter');
  await page.waitForFunction(() => document.activeElement?.id === 'mix-query' &&
    document.activeElement.value === '');
  await query.fill('feira varanda');
  await page.waitForURL(url => url.searchParams.get('q') === 'feira varanda');
  await page.locator('#wanted-tracks section:nth-child(2)').waitFor({state: 'detached'});
  await query.press('ArrowDown');
  const rows = page.locator('#wanted-tracks li');
  assert.ok(await focused(rows.first().getByText('Ouvir no set')));
  await page.keyboard.press('ArrowDown');
  assert.ok(await focused(rows.nth(1).getByText('Ouvir no set')));
  await page.keyboard.press('ArrowRight');
  assert.ok(await focused(rows.nth(1).getByText('YouTube')));
  await page.keyboard.press('Escape');
  assert.ok(await focused(query));
}

async function review(page, name) {
  await page.goto(route);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  await page.evaluate(() => document.fonts.ready);
  const pending = page.locator('#mix-filter-sem_titulo');
  const cues = page.locator('[data-segment-marker]');
  const rows = page.locator('[data-seg]');
  const target = rows.nth(7);
  const audio = page.locator('#mix-audio');

  assert.match(await pending.innerText(), /Sem título\s+2/);
  assert.equal(await cues.count(), 24);

  // The keys the page names work on arrival, before anything has the focus.
  assert.equal(await page.evaluate(() => document.activeElement.tagName), 'BODY');
  await page.keyboard.press('+');
  assert.equal(await page.locator('[data-wave-zoom="0"]').getAttribute('aria-pressed'), 'false');
  assert.ok(await focused(page.locator('[data-recording-wave]')));
  await page.keyboard.press('0');
  assert.equal(await page.locator('[data-wave-zoom="0"]').getAttribute('aria-pressed'), 'true');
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

  // A draft on the preceding segment must survive the following row's merge.
  const previous = rows.nth(3);
  const next = rows.nth(4);
  await previous.locator('summary').press('Enter');
  const draft = previous.locator('input[name=title]');
  const saved = await draft.inputValue();
  await draft.fill('Revisão em andamento');
  await next.locator('summary').press('Enter');
  await next.locator('button[phx-click=merge_segment]').press('Enter');
  assert.ok(await focused(draft));
  assert.equal(await draft.inputValue(), 'Revisão em andamento');
  assert.ok(await previous.locator('[data-merge-warning]').isVisible());
  await draft.fill(saved);
  await previous.locator('summary').press('Enter');
  await next.locator('summary').press('Enter');

  const wave = page.locator('[data-recording-wave]');
  await wave.focus();
  await wave.press('v');
  await page.waitForFunction(() => Number(document.querySelector('#mix-audio').dataset.positionMs) >= 35000);
  await wave.press('+');
  assert.equal(await page.locator('[data-wave-zoom="60000"]').getAttribute('aria-pressed'), 'true');
  await wave.press('0');
  assert.equal(await page.locator('[data-wave-zoom="0"]').getAttribute('aria-pressed'), 'true');
  await wave.press('Shift+ArrowRight');
  await wave.press('s');
  await page.locator('#mix-split-confirm').waitFor();
  await page.locator('[phx-click=cancel_split]').click();
  const typing = target.locator('[data-seg-name]');
  await typing.fill('');
  await typing.press('v');
  assert.equal(await typing.inputValue(), 'v');
  await typing.fill('');

  // Paused until here. Leaving the name field must not move the row away from the click.
  assert.ok(await audio.evaluate(player => player.paused));
  await target.locator('[data-seg-play]').click();
  await page.waitForFunction(() => {
    const player = document.getElementById('mix-audio');
    return !player.paused && (Number(player.dataset.positionMs) / 1000) >= 35 && (Number(player.dataset.positionMs) / 1000) < 40;
  });
  await audio.evaluate(player => player.pause());
  const time = await audio.evaluate(player => (Number(player.dataset.positionMs) / 1000));
  // Naming is one line in the row. Focusing it leaves the paused player alone.
  const field = target.locator('[data-seg-name]');
  await field.focus();
  await page.waitForFunction(() => document.getElementById('mix-review-progress').textContent === 'revisando 1 de 2');
  assert.ok(await audio.evaluate(player => player.paused));
  assert.ok(Math.abs(time - await audio.evaluate(player => (Number(player.dataset.positionMs) / 1000))) < 0.2);
  if (evidence) await page.screenshot({ path: join(evidence, name + '-review.png') });

  // Enter saves and takes focus and the paused player to the next untitled track.
  await field.fill('Sivuca - Resfulego');
  await field.press('Enter');
  await page.waitForFunction(() => /Sem título\s+1/.test(document.getElementById('mix-filter-sem_titulo').innerText));
  assert.ok(await focused(rows.nth(20).locator('[data-seg-name]')));
  assert.equal(await cues.nth(20).evaluate(el => el.tabIndex === 0 && el.getAttribute('aria-current') === 'location'), true);
  assert.ok(await audio.evaluate(player => player.paused && Math.abs((Number(player.dataset.positionMs) / 1000) - 100) < 0.5));
  await page.reload();
  await page.locator('[data-phx-main].phx-connected').waitFor();
  assert.match(await target.locator('summary').innerText(), /Resfulego/);
  if (evidence) await page.screenshot({ path: join(evidence, name + '-timeline.png') });

  // Restore the sole changed field for the next viewport in the shared scenario.
  await target.locator('summary').click();
  await target.locator('input[name=title]').fill('');
  await target.locator('button[type=submit]').click();
  await page.waitForFunction(() => /Sem título\s+2/.test(document.getElementById('mix-filter-sem_titulo').innerText));
}

async function replaceCutBeforeSubmittingTheOldDraft(page, engine) {
  const openers = page.locator('#mix-segments button[phx-click="open_recorte"]');
  const firstId = await openers.nth(0).getAttribute('id');
  const secondId = await openers.nth(1).getAttribute('id');
  await openers.nth(0).click();
  await page.locator('#recorte-editor[data-origin-id="' + firstId + '"]').waitFor();

  // An old form's submit acknowledgement can move focus back onto Save in the new
  // draft. Try both actions while the old form is still on screen.
  const submitting = await page.evaluate(id => {
    document.getElementById(id).click();
    const form = document.getElementById('recorte-form');
    form.requestSubmit();
    return form.classList.contains('phx-submit-loading');
  }, secondId);
  assert.equal(submitting, false, 'the superseded form must not start a submit');
  const editor = page.locator('#recorte-editor[data-origin-id="' + secondId + '"]');
  await editor.locator('#recorte-title:focus').waitFor();
  await page.keyboard.press(engine === 'webkit' && process.platform === 'darwin' ? 'Alt+Tab' : 'Tab');
  assert.ok(await focused(editor.locator('#recorte-close')));
  const exact = editor.locator('button[phx-value-mode="exact"]');
  await exact.press('Enter');
  await editor.locator('button[phx-value-mode="exact"][aria-pressed="true"]').waitFor();
  await page.waitForFunction(() => document.querySelector('#recorte-player')?.duration > 0);
  await editor.locator('#recorte-close').press('Enter');
  await editor.waitFor({ state: 'detached' });
}

async function requestDjDivisionDuringTrackAnalysis(page, engine) {
  const tools = page.locator('#mix-analysis-tools');
  await tools.locator('summary').press('Enter');
  const basic = tools.getByRole('button', { name: 'Reanalisar faixas', exact: true });
  await basic.press(engine === 'webkit' && process.platform === 'darwin' ? 'Alt+Tab' : 'Tab');
  const full = tools.getByRole('button', { name: 'Reanalisar faixas e DJs' });
  assert.ok(await focused(full));
  page.once('dialog', dialog => dialog.accept());
  await page.keyboard.press('Enter');
  await page.locator('#flash-info').getByText(/Quando terminar, clique em Reanalisar faixas e DJs/).waitFor();
  assert.ok(await tools.evaluate(el => el.open));
  assert.ok(await focused(full));
}

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    for (const viewport of [{ width: 1280, height: 720 }, { width: 3440, height: 1440 }]) {
      const name = engine.name() + '-' + viewport.width;
      const page = await browser.newPage({ viewport });
      await enterReviewFromIndex(page, name);
      await findWantedTrack(page);
      await review(page, name);
      await requestDjDivisionDuringTrackAnalysis(page, engine.name());
      await replaceCutBeforeSubmittingTheOldDraft(page, engine.name());
      console.log(name + ' passed');
      await page.close();
    }
  } finally {
    await browser.close();
  }
}
