// Optional read-only audit of visible text on flat backgrounds, not an exhaustive
// accessibility checker. Uses the locally available Playwright, as do the viewport
// and motion checks. Run with a representative real library/set/recording.
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const base = process.env.BEATGRID_URL || 'http://127.0.0.1:4003';
const viewports = [{ width: 1280, height: 720 }, { width: 375, height: 812 }];
const paths = ['/', '/importados', '/importados?origem=local', '/painel',
  '/revisao?aba=renames', '/revisao?aba=classifications', '/revisao?aba=auditoria',
  '/dedup', '/generos', '/resgate', '/set', '/vistoria', '/discotecagem', '/sets-online',
  '/jobs', '/manutencao', '/ajustes'];

async function visit(page, path) {
  const response = await page.goto(new URL(path, base).href, { waitUntil: 'domcontentloaded' });
  if (response?.status() !== 200) throw new Error(`${path}: HTTP ${response?.status()}`);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  await page.evaluate(() => document.fonts.ready);
}

// Browser-side calculation: composite the actual backgrounds from root to text.
// Excludes image/gradient surfaces, hidden/clipped and disabled elements, animated
// opacity, native select contents and decorative SVG/canvas. Canvas normalizes
// computed CSS colors, including translucent color-mix values.
function inspectVisibleText() {
  const canvas = document.createElement('canvas');
  canvas.width = canvas.height = 1;
  const context = canvas.getContext('2d', { willReadFrequently: true });
  const colors = new Map();
  function rgba(color) {
    if (!colors.has(color)) {
      context.clearRect(0, 0, 1, 1);
      context.fillStyle = 'transparent';
      context.fillStyle = color;
      context.fillRect(0, 0, 1, 1);
      const [r, g, b, a] = context.getImageData(0, 0, 1, 1).data;
      colors.set(color, [r, g, b, a / 255]);
    }
    return colors.get(color);
  }
  function blend(foreground, background) {
    return [0, 1, 2].map((i) => foreground[i] * foreground[3] + background[i] * (1 - foreground[3])).concat(1);
  }
  function luminance(color) {
    const channels = color.slice(0, 3).map((v) => {
      const c = v / 255;
      return c <= .04045 ? c / 12.92 : ((c + .055) / 1.055) ** 2.4;
    });
    return channels[0] * .2126 + channels[1] * .7152 + channels[2] * .0722;
  }
  function visible(element, bounds) {
    if (bounds.width < 2 || bounds.height < 2 || bounds.bottom <= 0 || bounds.top >= innerHeight || bounds.right <= 0 || bounds.left >= innerWidth) return false;
    const closed = element.closest('details:not([open])');
    if (closed && element.closest('summary')?.parentElement !== closed) return false;
    for (let parent = element; parent; parent = parent.parentElement) {
      const style = getComputedStyle(parent);
      if (parent.hidden || style.visibility === 'hidden' || style.display === 'none' || Number(style.opacity) < .98) return false;
      if (parent !== element && /(auto|scroll|hidden|clip)/.test(style.overflowY)) {
        const box = parent.getBoundingClientRect();
        if (bounds.bottom <= box.top || bounds.top >= box.bottom) return false;
      }
    }
    return true;
  }

  const main = document.querySelector('#workspace-content');
  const walker = document.createTreeWalker(main, NodeFilter.SHOW_TEXT);
  const low = [];
  let checked = 0;
  while (walker.nextNode()) {
    const node = walker.currentNode;
    const text = node.textContent.trim();
    const element = node.parentElement;
    if (!text || !element || element.closest('[disabled],[aria-disabled=true],svg,script,style,textarea,select,option')) continue;
    const range = document.createRange();
    range.selectNode(node);
    if (!visible(element, range.getBoundingClientRect())) continue;
    const styles = [];
    for (let current = element; current; current = current.parentElement) styles.unshift(getComputedStyle(current));
    if (styles.some((style) => style.backgroundImage !== 'none')) continue;
    const background = styles.reduce((bg, style) => blend(rgba(style.backgroundColor), bg), [11, 12, 16, 1]);
    const style = getComputedStyle(element);
    const foreground = blend(rgba(style.color), background);
    const a = luminance(foreground), b = luminance(background);
    const ratio = (Math.max(a, b) + .05) / (Math.min(a, b) + .05);
    const size = parseFloat(style.fontSize), weight = parseInt(style.fontWeight);
    const minimum = size >= 24 || (size >= 18.67 && weight >= 700) ? 3 : 4.5;
    checked++;
    // 8-bit canvas color quantization can shift a ratio by a few hundredths.
    if (ratio + .03 < minimum) low.push({ text: text.slice(0, 90), id: element.id, classes: String(element.className), color: style.color, background: background.slice(0, 3).map(Math.round), ratio: +ratio.toFixed(2), minimum });
  }
  return { checked, low };
}

const browser = await chromium.launch({ headless: true });
try {
  const discovery = await browser.newPage({ viewport: viewports[0], reducedMotion: 'reduce' });
  const missing = [];
  for (const [route, prefix, label] of [['/', '/track/', 'track'], ['/set', '/set/', 'set'], ['/sets-online', '/sets-online/', 'recording']]) {
    await visit(discovery, route);
    const sample = discovery.locator(`main a[href^="${prefix}"]`).first();
    if (await sample.count()) paths.push(await sample.getAttribute('href'));
    else missing.push(label);
  }
  await discovery.close();
  const checks = [];
  for (const viewport of viewports) {
    const page = await browser.newPage({ viewport, reducedMotion: 'reduce' });
    for (const path of paths) {
      const errors = [];
      const listener = (error) => errors.push(error.message);
      page.on('pageerror', listener);
      try {
        await visit(page, path);
        checks.push({ path, viewport, ...await page.evaluate(inspectVisibleText), errors });
      } catch (error) {
        checks.push({ path, viewport, checked: 0, low: [], errors: [...errors, error.message] });
      } finally {
        page.off('pageerror', listener);
      }
    }
    await page.close();
  }
  const findings = checks.filter((check) => check.low.length || check.errors.length);
  console.log(JSON.stringify({ states: checks.length, eligibleTexts: checks.reduce((sum, check) => sum + check.checked, 0), missing, findings }, null, 2));
  if (findings.length || missing.length) process.exitCode = 1;
} finally {
  await browser.close();
}
