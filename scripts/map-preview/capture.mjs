// Captures the default Google Maps view of Kirkon tapahtumat with today's
// event pins, as shown to users who have not yet consented to map loading.
// Usage: node capture.mjs <url> <out.png>
import { chromium } from 'playwright';

const [url = 'https://kirkontapahtumat.fi/test/', out = 'daily-map-preview.png'] =
  process.argv.slice(2);

const consent = {
  given: true,
  functionalBasic: true,
  spatial: true,
  userFeatures: false,
  analytics: false,
  mapProvider: 'google',
  routeProvider: 'valhalla',
};

const browser = await chromium.launch();
const context = await browser.newContext({
  viewport: { width: 1280, height: 800 },
  locale: 'fi-FI',
  timezoneId: 'Europe/Helsinki',
});
// Set consent before any page script runs, so Google Maps loads directly.
// Display preferences are per browser (kt_prefs_v1); the site default is
// markerCenter "icon", so pin the look we want here. Override with
// PREVIEW_PREFS='{"markerCenter":"icon"}' etc.
const prefs = process.env.PREVIEW_PREFS || JSON.stringify({ markerCenter: 'count' });
await context.addInitScript(([c, p]) => {
  try {
    localStorage.setItem('kt_consent_v1', c);
    localStorage.setItem('kt_prefs_v1', p);
  } catch {}
}, [JSON.stringify(consent), prefs]);

const page = await context.newPage();
await page.goto(url, { waitUntil: 'networkidle', timeout: 60_000 });
// Let the map canvas, tiles and markers settle.
await page.waitForTimeout(5_000);

// Hide anything that looks like an open search drawer. Selectors are a best
// guess; set PREVIEW_HIDE_SELECTORS (comma-separated) to override.
const hide = (process.env.PREVIEW_HIDE_SELECTORS ||
  '[data-drawer][open], .search-drawer, #search-drawer').split(',');
await page.evaluate((sels) => {
  for (const s of sels) {
    for (const el of document.querySelectorAll(s.trim())) el.style.display = 'none';
  }
}, hide);
await page.waitForTimeout(500);

await page.screenshot({ path: out, type: 'png' });
await browser.close();
console.log(`Saved ${out}`);
