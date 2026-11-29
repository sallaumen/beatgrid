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
  const failures = checks.filter(({ errors }) => errors.length);
  console.log(JSON.stringify({ engine, checks: checks.length, missingSamples: missing, failures }, null, 2));
  if (failures.length || missing.length) process.exitCode = 1;
} finally {
  await browser.close();
}
