// For both engines in a disposable application: MIX_ENV=test mix run --no-start test/browser/notebook_viewports.exs
// Optional, read-only inspection of the running local application:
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
  { width: 3440, height: 1440 },
  { width: 375, height: 812 },
];
const destinations = [
  '/', '/importados', '/importados?origem=local', '/painel',
  '/revisao?aba=renames', '/revisao?aba=classifications', '/revisao?aba=auditoria',
  '/dedup', '/generos', '/resgate', '/set', '/grupos', '/vistoria', '/discotecagem', '/sets-online',
  '/jobs', '/manutencao', '/ajustes',
];

async function visit(page, path) {
  const response = await page.goto(new URL(path, base).href, { waitUntil: 'domcontentloaded' });
  if (response?.status() !== 200) throw new Error(`HTTP ${response?.status()}`);
  await page.locator('[data-phx-main].phx-connected').waitFor({ timeout: 15_000 });
  await page.evaluate(() => document.fonts.ready);
  const expected = new URL(path, base);
  if (new URL(page.url()).pathname !== expected.pathname) throw new Error(`Redirected to ${page.url()}`);
  if (expected.pathname === '/revisao' && expected.searchParams.has('aba')) {
    const tab = await page.locator('#review-decisions').getAttribute('data-tab');
    if (tab !== expected.searchParams.get('aba')) throw new Error(`Unexpected review queue: ${tab}`);
  }
  if (expected.pathname === '/importados') {
    const local = expected.searchParams.get('origem') === 'local';
    const title = page.locator(local ? '#local-import-title' : '#online-import-title');
    if (!await title.isVisible()) throw new Error(`Missing ${local ? 'local' : 'online'} imports workspace`);
  }
}

async function samplePaths(browser) {
  const page = await browser.newPage({ viewport: viewports[1] });
  const samples = [];
  const missing = [];
  try {
    for (const { route, prefix, label } of [
      { route: '/', prefix: '/track/', label: 'track detail' },
      { route: '/set', prefix: '/set/', label: 'set detail' },
      { route: '/grupos', prefix: '/grupos/', label: 'set group detail' },
      { route: '/sets-online', prefix: '/sets-online/', label: 'recording detail' },
    ]) {
      await visit(page, route);
      const link = page.locator(`main a[href^="${prefix}"]`).first();
      if (await link.count()) samples.push(await link.getAttribute('href'));
      else missing.push(label);
    }
    const set = samples.find((path) => path.startsWith('/set/'));
    if (set) samples.push(new URL(set, base).pathname + '/retrato');
    const group = samples.find(path => /^\/grupos\/[^/]+$/.test(path));
    if (group) samples.push(group + '/retrato');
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
  const errors = [];
  for (const deck of ['a', 'b']) {
    const bank = page.locator(`#dj-padbank-${deck}`);
    const originalMode = await bank.getByRole('tab', { selected: true }).getAttribute('data-pad-mode');

    const transport = [
      [`dj-play-${deck}`, 44, 36],
      [`dj-cue-${deck}`, 32, 32],
      [`dj-sync-${deck}`, 32, 32],
      [`dj-loophalf-${deck}`, 24, 24],
      [`dj-quickloop-${deck}`, 44, 24],
      [`dj-loopdouble-${deck}`, 24, 24],
    ];
    errors.push(...await checkButtonTargets(page, transport));
    const icon = page.locator(`#dj-playicon-${deck}`);
    if (!await icon.count() || await icon.evaluate(el => getComputedStyle(el).pointerEvents !== 'none')) {
      errors.push(`Deck ${deck} play icon intercepts pointer input`);
    }

    const modes = [
      ['cues', [1, 2, 3, 4].map(slot => [`dj-pad-${deck}-${slot}`, 24, 28])],
      ['loop', [1, 2, 4, 8].map(beats => [`dj-loop-${deck}-${beats}`, 24, 24])],
    ];
    for (const [mode, controls] of modes) {
      await bank.locator(`[data-pad-mode="${mode}"]`).click();
      errors.push(...await checkButtonTargets(page, controls));
    }
    await bank.locator(`[data-pad-mode="${originalMode}"]`).click();
  }
  return errors;
}

async function checkButtonTargets(page, controls) {
  return page.evaluate(targets => {
    const errors = [];
    for (const [id, minWidth, minHeight] of targets) {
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
    return errors;
  }, controls);
}

// Visible column positions distinguish a useful wide layout from a narrow panel
// surrounded by empty space. Compact workspaces expose one group at a time.
const groupedWorkspaces = {
  '/manutencao': { selector: '#maintenance-sections [data-maintenance-group]', groups: 4, columns: 2 },
};

// Ajustes keeps its three groups stacked in one reading column at every width.
async function checkSettingsColumn(page) {
  const leftEdges = await page.locator('#ajustes-workspace section[id^="ajustes-group-"]:visible')
    .evaluateAll(groups => groups.map(group => Math.round(group.getBoundingClientRect().left)));
  return leftEdges.length === 3 && new Set(leftEdges).size === 1 ? [] :
    [`Expected 3 stacked setting groups, found ${leftEdges.length} in ${new Set(leftEdges).size} columns`];
}

async function checkVisibleGroups(page, layout, wide) {
  const leftEdges = await page.locator(layout.selector + ':visible').evaluateAll(groups =>
    groups.map(group => group.getBoundingClientRect())
      .filter(rect => rect.top < innerHeight && rect.bottom > 0 && rect.left >= 0 && rect.right <= innerWidth + 1)
      .map(rect => Math.round(rect.left))
  );
  const visible = leftEdges.length, columns = new Set(leftEdges).size;
  const expectedGroups = wide ? layout.groups : 1;
  const expectedColumns = wide ? layout.columns : 1;
  return visible === expectedGroups && columns === expectedColumns ? [] :
    [`Expected ${expectedGroups} visible groups in ${expectedColumns} columns, found ${visible} in ${columns}`];
}

// The first grid is the table header. When the library is populated, its
// first recording must offer the same extra metadata as the header. Duration
// tells two takes apart at every desk width; the album waits for 1920px.
async function checkLibraryColumns(page, wide) {
  return page.locator('#library-rows').evaluate((list, wide) => {
    const errors = [];
    for (const row of [...list.querySelectorAll('.lib-grid')].slice(0, 2)) {
      for (const selector of ['.lib-release', '.lib-length']) {
        const bounds = row.querySelector(selector)?.getBoundingClientRect();
        const shown = Boolean(bounds?.width);
        const expected = wide || selector === '.lib-length';
        if (shown !== expected || (shown && bounds.right > list.getBoundingClientRect().right + 1)) {
          errors.push(`${selector} should be ${expected ? 'visible inside the library' : 'hidden'}`);
        }
      }
    }
    return errors;
  }, wide);
}

// A quiet library can share the desk with the guide. The recording ruler
// must fit its own column even when the filters and a keyboard wave are open.
async function checkLibraryGuide(page) {
  await page.locator('#find-view.phx-connected').waitFor({state: 'attached'});
  await page.locator('#library-filter-panel').waitFor({state: 'visible'});
  const sheet = page.locator('#whats-new');
  if (!await sheet.isVisible()) await page.locator('#guide-open').press('Enter');
  await sheet.waitFor({state: 'visible'});
  await page.locator('#library-rows').press('j');
  const wave = page.locator('[data-row][data-cursor="open"] .lib-wave');
  await wave.waitFor({state: 'visible'});
  const errors = await wave.evaluate(node => {
    const ruler = document.querySelector('.lib-ruler');
    const pane = document.getElementById('library-rows');
    const box = ruler.getBoundingClientRect();
    const errors = [];
    let left = box.left;
    for (const label of ruler.children) {
      const bounds = label.getBoundingClientRect();
      if (!bounds.width) continue;
      if (bounds.left < left - 1 || bounds.right > box.right + 1) errors.push('Overlapping minute or duration');
      left = bounds.right;
    }
    if (box.width < 80 || Math.abs(node.getBoundingClientRect().width - box.width) > 1) errors.push('Collapsed wave');
    if (pane.scrollWidth > pane.clientWidth + 1) errors.push('Library overflows beside guide');
    return errors;
  });
  await page.keyboard.press('Escape');
  await sheet.waitFor({state: 'hidden'});
  return errors;
}

async function checkPage(page, path, viewport) {
  const { width, height } = viewport;
  const errors = [];
  const collect = (error) => errors.push(error.message);
  page.on('pageerror', collect);
  try {
    await visit(page, path);
    // Leaving while the waves are read fails the reads under way.
    if (path.endsWith('/retrato')) await page.waitForFunction(() => document.querySelector('#night-name')?.textContent && !document.querySelector('#night-reading').textContent);
    const measure = await dimensions(page);
    const desk = width >= 1024 && height >= 576;
    if (measure.documentWidth > width + 2) errors.push('Horizontal document overflow');
    if (desk && !measure.bounded) errors.push('Missing bounded desktop workspace');
    if (desk && measure.documentHeight > height + 2) errors.push('Vertical document overflow');
    if (desk && measure.scrollHeight > measure.clientHeight + 2) errors.push('Clipped workspace content');
    if (desk && path === '/') errors.push(...await checkLibraryColumns(page, width >= 1920));
    if (path === '/' && width >= 1280 && process.env.BEATGRID_URL) errors.push(...await checkLibraryGuide(page));
    if (desk && groupedWorkspaces[path]) errors.push(...await checkVisibleGroups(page, groupedWorkspaces[path], width >= 1920));
    if (path === '/ajustes') errors.push(...await checkSettingsColumn(page));
    if (path === '/discotecagem') errors.push(...await checkBoothControls(page));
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
      const requiredLists = setId ? ['dj-lib-list', 'dj-queue-list'] : ['dj-lib-list'];
      if (!requiredLists.every(id => lists.some(list => list.id === id && list.height >= 44))) {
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
  const paths = [...destinations, ...samples];
  const checks = [];
  for (const viewport of viewports) {
    const page = await browser.newPage({ viewport });
    try {
      for (const path of paths) {
        checks.push(await checkPage(page, path, viewport));
      }
    } finally {
      await page.close();
    }
  }
  const shortBooth = await checkShortBooth(browser, samples);
  const failures = checks.filter(({ errors }) => errors.length);
  if (shortBooth.errors.length) failures.push(shortBooth);
  console.log(JSON.stringify({ engine, checks: checks.length, paths, shortBooth, missingSamples: missing, failures }, null, 2));
  if (failures.length || missing.length) process.exitCode = 1;
} finally {
  await browser.close();
}
