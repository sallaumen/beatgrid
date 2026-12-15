// Render test audio through the booth's own worklet and inspect the resulting score in its actual panels.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFile } from 'node:fs/promises';
import { METER_PROCESSOR } from '../../assets/js/dj/passage_meter.js';

const require = createRequire(import.meta.url);
const engines = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const base = process.env.BEATGRID_FIXTURE_URL || process.env.BEATGRID_URL;
assert.ok(base, 'Start through the SQL sandbox in passage_feedback.exs');
const url = new URL('/discotecagem', base);
const browser = await engines[process.env.BEATGRID_BROWSER || 'chromium'].launch();
try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === url.origin ? route.continue() : route.abort());
  for (const module of ['pulse', 'passage_score', 'passage_score_view', 'passage_comparison']) {
    const body = await readFile(new URL('../../assets/js/dj/' + module + '.js', import.meta.url), 'utf8');
    await page.route('**/__score-test/' + module + '.js', route => route.fulfill({ contentType: 'text/javascript', body }));
  }
  await page.goto(url.href);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  await page.evaluate(async processor => {
    const { scorePassage } = await import('/__score-test/passage_score.js');
    const { mountPassageScore } = await import('/__score-test/passage_score_view.js');
    const { mountPassageComparison } = await import('/__score-test/passage_comparison.js');
    const view = mountPassageScore(document.querySelector('#dj-rehearsal-score'));
    const program = mountPassageScore(document.querySelector('#dj-program-score'), document.querySelector('#dj-passage-glance'));
    const practice = mountPassageComparison(view, [], () => 'cut', () => 'Corte');
    const pair = {from: 'a', to: 'b', fromLoad: 1, toLoad: 1};
    let lastResult;
    window.resetProgram = () => program.clear();
    window.showProgram = () => program.show(lastResult, {reference: {pair: 'Corte · Trecho de teste'}});
    window.measureFixture = async (entryGain, silent) => {
      const deck = {rate: 1, vinyl: false, filter: 0, tone: 0, level: 1};
      const mix = {out: deck, into: {...deck, level: entryGain}};
      practice.bind(pair, {exit: 4, inStart: 0, lead: 4, blend: 0, duration: 8, mix}, 120);
      const take = practice.begin('cut');
      const rate = 24000, duration = 8;
      const ctx = new OfflineAudioContext(1, duration * rate, rate);
      const src = URL.createObjectURL(new Blob([processor], { type: 'text/javascript' }));
      try { await ctx.audioWorklet.addModule(src); } finally { URL.revokeObjectURL(src); }
      const buffer = ctx.createBuffer(1, duration * rate, rate);
      const samples = buffer.getChannelData(0);
      for (let i = 0; i < samples.length; i++) {
        const t = i / rate, beat = (t + 0.42) % 0.5;
        const bed = 0.035 * Math.sin(2 * Math.PI * 150 * t);
        const kick = 0.52 * Math.exp(-beat * 22) * Math.sin(2 * Math.PI * 110 * beat);
        samples[i] = silent ? 0 : (bed + kick) * (t < 4 ? 1 : entryGain);
      }
      const player = ctx.createBufferSource();
      player.buffer = buffer;
      const meter = new AudioWorkletNode(ctx, 'beatgrid-passage-meter', {
        numberOfInputs: 1, numberOfOutputs: 0, processorOptions: { start: 0, end: duration }
      });
      const message = new Promise(resolve => { meter.port.onmessage = e => resolve(e.data); });
      player.connect(meter);
      player.connect(ctx.destination);
      player.start();
      const [packet] = await Promise.all([message, ctx.startRendering()]);
      const frames = Array.from(packet.truePeaks, (truePeak, i) => ({
        rms: packet.frames[i * 3], peak: packet.frames[i * 3 + 1], onset: packet.frames[i * 3 + 2], truePeak
      }));
      const result = scorePassage({ frames, frameSeconds: packet.frameSeconds, changeAt: 4, overlap: 0, kind: 'cut', bpm: 120 });
      lastResult = result;
      take.finish(result);
      return { score: result.score, summary: result.summary, frames: frames.length };
    };
  }, METER_PROCESSOR);
  const trigger = page.locator('#dj-details-trans > summary'), glance = page.locator('#dj-passage-glance');
  const panel = page.locator('#dj-rehearsal-score'), marker = panel.locator('[data-score-mark]');
  for (const [width, height, motion] of [[1280, 720, 'reduce'], [3440, 1440, 'no-preference']]) {
    await page.setViewportSize({ width, height });
    await page.emulateMedia({ reducedMotion: motion });
    await page.evaluate(() => window.resetProgram());
    if (!(await trigger.evaluate(el => el.parentElement.open))) await trigger.press('Enter');
    await page.locator('#dj-rehearsal > button').press('Enter');
    await page.locator('#dj-rehearse-dialog[open]').waitFor();
    const clean = await page.evaluate(() => window.measureFixture(1, false));
    assert.ok(clean.score >= 90 && clean.frames >= 790, JSON.stringify(clean));
    assert.ok(await glance.isHidden(), 'a private take cannot replace the room report');
    assert.equal(await marker.evaluate(el => el.style.left), clean.score + '%');
    const digitMotion = await panel.locator('[data-score-digit]').first().evaluate(el => getComputedStyle(el).animationName);
    assert.equal(digitMotion, motion === 'reduce' ? 'none' : 'passage-score-arrive');
    const lower = await page.evaluate(() => window.measureFixture(0.15, false));
    assert.ok(lower.score < clean.score && /abaixo/.test(lower.summary), JSON.stringify(lower));
    assert.ok((await panel.locator('[data-score-delta]').textContent()).includes('pontos abaixo'));
    assert.ok((await panel.locator('[data-score-practice]').textContent()).includes('níveis'));
    assert.equal(await marker.evaluate(el => el.style.left), lower.score + '%');
    const higher = await page.evaluate(() => window.measureFixture(1, false));
    assert.ok(higher.score > lower.score);
    assert.ok((await panel.locator('[data-score-delta]').textContent()).includes('pontos acima'));
    const silence = await page.evaluate(() => window.measureFixture(1, true));
    assert.equal(silence.score, null);
    assert.ok(await panel.locator('[data-score-ruler]').isHidden());
    assert.ok(await panel.locator('[data-score-delta]').isHidden());
    await page.keyboard.press('Escape');
    if (width === 1280) await trigger.press('Escape');
    await page.evaluate(() => window.showProgram());
    assert.ok(await glance.isVisible());
    assert.equal(await glance.textContent(), 'Última · Sem nota');
    console.log(width, height, motion, [clean, lower, higher, silence]);
  }
} finally { await browser.close(); }
