// Optional, read-only browser gate against the already running local application.
// Usage: PLAYWRIGHT_MODULE=/path/to/playwright node test/browser/notebook_viewports.mjs
import { createRequire } from 'node:module';
import { mkdir } from 'node:fs/promises';
import { join } from 'node:path';

const require = createRequire(import.meta.url);
const { chromium, webkit } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const engines = { chromium, webkit };
const engine = process.env.BEATGRID_BROWSER || 'chromium';
const base = process.env.BEATGRID_URL || 'http://127.0.0.1:4003';
const evidence = process.env.BEATGRID_EVIDENCE_DIR;
const viewports = [
  { width: 1024, height: 576 },
  { width: 1280, height: 720 },
  { width: 1280, height: 800 },
  { width: 1440, height: 900 },
  { width: 2560, height: 1080 },
  { width: 375, height: 812 },
];
const destinations = [
  '/', '/importados', '/importados?origem=local', '/painel',
  '/revisao?aba=renames', '/revisao?aba=classifications', '/revisao?aba=auditoria',
  '/dedup', '/generos', '/resgate', '/set', '/discotecagem', '/sets-online',
  '/jobs', '/manutencao', '/ajustes',
];

async function visit(page, path) {
  const response = await page.goto(new URL(path, base).href, { waitUntil: 'domcontentloaded' });
  if (response?.status() !== 200) throw new Error(`HTTP ${response?.status()}`);
  await page.locator('[data-phx-main].phx-connected').waitFor({ timeout: 15_000 });
  await page.evaluate(() => document.fonts.ready);
}

async function samplePaths(browser) {
  const page = await browser.newPage({ viewport: viewports[1] });
  const samples = [];
  const missing = [];
  try {
    for (const { route, prefix, label } of [
      { route: '/', prefix: '/track/', label: 'track detail' },
      { route: '/set', prefix: '/set/', label: 'set detail' },
      { route: '/sets-online', prefix: '/sets-online/', label: 'recording detail' },
    ]) {
      await visit(page, route);
      const link = page.locator(`main a[href^="${prefix}"]`).first();
      if (await link.count()) samples.push(await link.getAttribute('href'));
      else missing.push(label);
    }
  } finally {
    await page.close();
  }
  return { samples: [...new Set(samples)], missing };
}

async function dimensions(page) {
  return page.evaluate(() => {
    const root = document.documentElement;
    const main = document.querySelector('#workspace-content');
    const bounded = document.querySelector('.beatgrid-shell')?.dataset.workspace === 'viewport';
    if (!main) throw new Error('Missing workspace content');
    return {
      bounded,
      documentHeight: root.scrollHeight,
      documentWidth: root.scrollWidth,
      clientHeight: main.clientHeight,
      scrollHeight: main.scrollHeight,
    };
  });
}

// Browser geometry is the contract for the live transport and performance
// keys; utility classes are free to change as the deck layout adapts.
async function checkBoothControls(page) {
  return page.evaluate(() => {
    const errors = [];
    for (const deck of ['a', 'b']) {
      const controls = [
        [`dj-play-${deck}`, 44, 36],
        [`dj-cue-${deck}`, 32, 32],
        [`dj-sync-${deck}`, 32, 32],
        ...[1, 2, 3, 4].map(slot => [`dj-pad-${deck}-${slot}`, 24, 28]),
        ...[1, 2, 4, 8].map(beats => [`dj-loop-${deck}-${beats}`, 24, 24]),
      ];
      for (const [id, minWidth, minHeight] of controls) {
        const button = document.getElementById(id);
        if (!(button instanceof HTMLButtonElement)) {
          errors.push(`Missing booth button: ${id}`);
          continue;
        }
        const { width, height } = button.getBoundingClientRect();
        if (width + 0.5 < minWidth || height + 0.5 < minHeight) {
          errors.push(`${id} target ${Math.round(width)}×${Math.round(height)} is smaller than ${minWidth}×${minHeight}`);
        }
        if (!button.matches(':disabled') && button.tabIndex < 0) errors.push(`${id} is skipped by keyboard navigation`);
      }
      const icon = document.getElementById(`dj-playicon-${deck}`);
      if (!icon || getComputedStyle(icon).pointerEvents !== 'none') errors.push(`Deck ${deck} play icon intercepts pointer input`);
    }
    return errors;
  });
}

async function checkPage(page, path, viewport) {
  const { width, height } = viewport;
  const errors = [];
  const collect = (error) => errors.push(error.message);
  page.on('pageerror', collect);
  try {
    await visit(page, path);
    const measure = await dimensions(page);
    const desk = width >= 1024 && height >= 576;
    if (measure.documentWidth > width + 2) errors.push('Horizontal document overflow');
    if (desk && !measure.bounded) errors.push('Missing bounded desktop workspace');
    if (desk && measure.documentHeight > height + 2) errors.push('Vertical document overflow');
    if (desk && measure.scrollHeight > measure.clientHeight + 2) errors.push('Clipped workspace content');
    if (path === "/discotecagem") errors.push(...await checkBoothControls(page));
    if (evidence) {
      const name = path.replace(/[^a-z0-9]+/gi, '_');
      await page.screenshot({ path: join(evidence, `${engine}-${width}x${height}-${name}.png`) });
    }
    return { path, viewport, ...measure, errors };
  } catch (error) {
    return { path, viewport, errors: [...errors, error.message] };
  } finally {
    page.off('pageerror', collect);
  }
}

// Exercise the short-workspace disclosure with and without the CSS player
// reserve in this private browser page. No audio or library mutations.
async function checkShortBooth(browser, samples) {
  const viewport = viewports[0];
  const page = await browser.newPage({ viewport });
  const errors = [];
  page.on('pageerror', (error) => errors.push(error.message));
  const sampleSet = samples.find((path) => path.startsWith('/set/'));
  const setId = sampleSet && new URL(sampleSet, base).pathname.split('/').at(-1);
  const path = setId ? `/discotecagem?set=${encodeURIComponent(setId)}` : '/discotecagem';
  const states = [];
  try {
    await visit(page, path);
    for (const reserve of [false, true]) {
      if (reserve) await page.locator('#player-bar').evaluate((bar) => bar.classList.remove('hidden'));
      const toggle = page.locator('#dj-workspace-expand');
      await toggle.waitFor({ state: 'visible' });
      if (await toggle.getAttribute('aria-expanded') !== 'false') throw new Error('Dock should start collapsed');
      await toggle.focus();
      await page.keyboard.press('Enter');
      await page.waitForFunction(() => document.querySelector('#dj-workspace-expand')?.getAttribute('aria-expanded') === 'true');
      const lists = await page.evaluate(() => ['dj-lib-list', 'dj-queue-list'].flatMap((id) => {
        const list = document.getElementById(id);
        return list ? [{ id, height: list.clientHeight, content: list.scrollHeight }] : [];
      }));
      if (!lists.some(({ id }) => id === 'dj-lib-list') || lists.some(({ height }) => height < 44)) {
        errors.push('Expanded short booth does not provide a usable list viewport');
      }
      const expanded = await dimensions(page);
      if (expanded.documentHeight > viewport.height + 2 || expanded.documentWidth > viewport.width + 2 || expanded.scrollHeight > expanded.clientHeight + 2) {
        errors.push('Expanded short booth overflows the workspace');
      }
      states.push({ reserve, lists, ...expanded });
      if (evidence) await page.screenshot({ path: join(evidence, `${engine}-short-booth-expanded-${reserve}.png`) });
      const close = page.locator('#dj-workspace-collapse');
      await close.focus();
      await page.keyboard.press('Enter');
      await page.waitForFunction(() => document.querySelector('#dj-workspace-expand')?.getAttribute('aria-expanded') === 'false');
      if (!(await toggle.evaluate((element) => element === document.activeElement))) errors.push('Dock close did not restore focus');
    }
  } catch (error) {
    errors.push(error.message);
  } finally {
    await page.close();
  }
  return { path, viewport, states, errors };
}

if (!engines[engine]) throw new Error(`Unknown browser: ${engine}`);
if (evidence) await mkdir(evidence, { recursive: true });
const browser = await engines[engine].launch({ headless: true });
try {
  const { samples, missing } = await samplePaths(browser);
  const checks = [];
  for (const viewport of viewports) {
    const page = await browser.newPage({ viewport });
    try {
      for (const path of [...destinations, ...samples]) {
        checks.push(await checkPage(page, path, viewport));
      }
    } finally {
      await page.close();
    }
  }
  const shortBooth = await checkShortBooth(browser, samples);
  const failures = checks.filter(({ errors }) => errors.length);
  if (shortBooth.errors.length) failures.push(shortBooth);
  console.log(JSON.stringify({ engine, checks: checks.length, shortBooth, missingSamples: missing, failures }, null, 2));
  if (failures.length || missing.length) process.exitCode = 1;
} finally {
  await browser.close();
}
