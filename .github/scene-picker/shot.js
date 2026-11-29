// 2026-11-29 (Lino: «die Szenen-Auswahl unten ist so unbrauchbar auf dem iPhone») — Ist-Zustand belegen.
// Opens the iOS board embed (/embed/idea/<demo project>/…) of the test account claude-urltest in WebKit with
// iPhone 14 emulation (390×844) and takes screenshots of the bottom «Szenen» bar (BoardScenesBar):
//   1-asis.png      the board exactly as stored
//   2-scenes.png    the same board with three saved scenes injected into the GET answer only (like Lino's board:
//                   one scene over the whole board, two over parts) — every write to the board is blocked, nothing
//                   is saved. Plus crops of the bar and a JSON with the boxes of bar / zoom / toolbar (overlap check).
// Test content of the test account only (demo project «Alpenbahn»), no customer data.
const { webkit, devices } = require('playwright');
const fs = require('fs');

const PROJECT = 'c15ead5c-1d16-4f9b-ac97-547fb244e7a4';
const OUT = 'scene-picker';

async function boxes(page) {
  return page.evaluate(() => {
    const r = (sel) => {
      const el = document.querySelector(sel);
      if (!el) return null;
      const b = el.getBoundingClientRect();
      return { x: Math.round(b.x), y: Math.round(b.y), w: Math.round(b.width), h: Math.round(b.height) };
    };
    const bar = document.querySelector('[data-board-scenesbar] [data-board-ui]');
    const thumbs = [...document.querySelectorAll('[data-scene-id] svg')].map((s) => ({ w: Math.round(s.getBoundingClientRect().width), h: Math.round(s.getBoundingClientRect().height) }));
    const names = [...document.querySelectorAll('[data-scene-id]')].map((d) => d.textContent.trim());
    const toolbar = [...document.querySelectorAll('[data-board-ui]')].map((e) => e.getBoundingClientRect()).filter((b) => b.bottom > window.innerHeight - 80 && b.width > 250)[0];
    return {
      viewport: { w: innerWidth, h: innerHeight },
      scenesbar: bar ? (() => { const b = bar.getBoundingClientRect(); return { x: Math.round(b.x), y: Math.round(b.y), w: Math.round(b.width), h: Math.round(b.height) }; })() : null,
      zoom: r('[data-board-zoom]'),
      storybar: r('[data-board-storybar]'),
      toolbar: toolbar ? { x: Math.round(toolbar.x), y: Math.round(toolbar.y), w: Math.round(toolbar.width), h: Math.round(toolbar.height) } : null,
      thumbs,
      names,
      more_arrow: !!document.querySelector('[data-scenes-more]'),
    };
  });
}

(async () => {
  const secret = process.env.DEBUG_TICKET_SECRET || '';
  if (!secret) throw new Error('DEBUG_TICKET_SECRET missing');
  fs.mkdirSync(OUT, { recursive: true });
  const browser = await webkit.launch();
  const ctx = await browser.newContext({ ...devices['iPhone 14'] });
  let blocked = 0;
  await ctx.route(/\/ideas\/[^/]+\/board(\/uploads)?(\?|$)/, (route) => {
    if (route.request().method() !== 'GET') { blocked++; return route.abort(); }
    return route.continue();
  });
  const r = await fetch('https://subshot.ch/debug/test-ticket', { method: 'POST', headers: { 'X-Debug-Secret': secret } });
  if (r.status !== 200) throw new Error('ticket ' + r.status);
  const { ticket } = await r.json();
  const login = await ctx.newPage();
  await login.goto(`https://app.subshot.ch/embed/auth?ticket=${encodeURIComponent(ticket)}&next=/embed/warm`);
  await login.waitForURL((u) => u.pathname.startsWith('/embed/warm'), { timeout: 60000 });
  await login.waitForTimeout(2000);
  await login.close();

  const result = {};
  for (const variant of ['asis', 'scenes']) {
    const page = await ctx.newPage();
    if (variant === 'scenes') {
      await page.route(/\/ideas\/[^/]+\/board(\?|$)/, async (route) => {
        if (route.request().method() !== 'GET') { blocked++; return route.abort(); }
        const resp = await route.fetch();
        const body = await resp.json();
        const els = body.data?.elements ?? [];
        let x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity;
        for (const e of els) { x0 = Math.min(x0, e.x); y0 = Math.min(y0, e.y); x1 = Math.max(x1, e.x + e.w); y1 = Math.max(y1, e.y + e.h); }
        if (!isFinite(x0)) { x0 = 0; y0 = 0; x1 = 4000; y1 = 2500; }
        const W = x1 - x0, H = y1 - y0;
        body.data.views = [
          { id: 'sim-1', name: 'Storyboards', x: x0, y: y0, w: W, h: H },
          { id: 'sim-2', name: 'Locations', x: x0, y: y0, w: W / 2, h: H / 2 },
          { id: 'sim-3', name: 'Timetable', x: x0 + W / 2, y: y0 + H / 2, w: W / 2, h: H / 2 },
        ];
        return route.fulfill({ response: resp, json: body });
      });
    }
    await page.goto(`https://app.subshot.ch/embed/idea/${PROJECT}/first`, { waitUntil: 'domcontentloaded' });
    await page.waitForSelector('[data-board-zoom]', { timeout: 60000 }).catch(() => {});
    await page.waitForTimeout(8000);
    await page.screenshot({ path: `${OUT}/${variant === 'asis' ? '1-asis' : '2-scenes'}.png` });
    const b = await boxes(page);
    result[variant] = b;
    if (b.scenesbar) {
      const y = Math.max(0, Math.min(b.scenesbar.y, b.zoom?.y ?? 9999) - 12);
      await page.screenshot({ path: `${OUT}/${variant === 'asis' ? '1-asis' : '2-scenes'}-bar.png`, clip: { x: 0, y, width: b.viewport.w, height: b.viewport.h - y } });
    }
    console.log(variant, JSON.stringify(b));
    await page.close();
  }
  result.blocked_writes = blocked;
  fs.writeFileSync(`${OUT}/boxes.json`, JSON.stringify(result, null, 2));
  console.log('blocked board writes:', blocked);
  await browser.close();
})().catch((e) => { console.error(e); process.exit(1); });
