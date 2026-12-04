// 2026-12-04 (Lino: «werde ausgeloggt, sobald ich das Handy sperre») — does the WEB session survive a phone-like
// background on mobile Safari? Test account only (ticket sign-in), read-only: WebKit with iPhone 14 emulation,
// sign in, open the project list, then the tab goes to the background (visibilitychange hidden, a second tab in
// front) for 150 s — longer than a Clerk token lives (60 s) — and comes back. Checked: Clerk session still active,
// a fresh token works on GET /me, the project list loads without a sign-in page. Project count before/after.
const { webkit, devices } = require('playwright');

const API = 'https://subshot.ch';

async function apiStatus(page, path) {
  return page.evaluate(async ([api, p]) => {
    const t = window.Clerk && window.Clerk.session ? await window.Clerk.session.getToken() : null;
    if (!t) return { status: 'no-token' };
    const r = await fetch(api + p, { headers: { Authorization: 'Bearer ' + t } });
    let n = null;
    try { const j = await r.json(); n = Array.isArray(j) ? j.length : null; } catch {}
    return { status: r.status, count: n };
  }, [API, path]);
}

(async () => {
  const secret = process.env.DEBUG_TICKET_SECRET || '';
  if (!secret) throw new Error('DEBUG_TICKET_SECRET missing');
  const r = await fetch(API + '/debug/test-ticket', { method: 'POST', headers: { 'X-Debug-Secret': secret } });
  if (r.status !== 200) throw new Error('ticket ' + r.status);
  const { ticket } = await r.json();
  const browser = await webkit.launch();
  const ctx = await browser.newContext({ ...devices['iPhone 14'] });
  const page = await ctx.newPage();
  await page.goto(`https://app.subshot.ch/embed/auth?ticket=${encodeURIComponent(ticket)}&next=/projects`);
  await page.waitForURL((u) => u.pathname.startsWith('/projects'), { timeout: 60000 });
  await page.waitForFunction(() => window.Clerk && window.Clerk.session, null, { timeout: 30000 });
  const sid = await page.evaluate(() => window.Clerk.session.id.slice(0, 10));
  // the app's failure mode, against the real API: a token taken now, used after it expired (phone locked) → 401;
  // a fresh token right after → 200 (what the iOS fix does once on a 401)
  const oldToken = await page.evaluate(async () => await window.Clerk.session.getToken());
  const expMs = JSON.parse(Buffer.from(oldToken.split('.')[1], 'base64url').toString()).exp * 1000;
  await new Promise((res) => setTimeout(res, Math.max(0, expMs - Date.now()) + 5000));
  const stale = (await fetch(API + '/me', { headers: { Authorization: 'Bearer ' + oldToken } })).status;
  const freshTok = await page.evaluate(async () => await window.Clerk.session.getToken({ skipCache: true }));
  const fresh = (await fetch(API + '/me', { headers: { Authorization: 'Bearer ' + freshTok } })).status;
  console.log('EXPIRED_TOKEN ' + JSON.stringify({ token_lifetime_s: Math.round((expMs - Date.now()) / 1000), expired_token_status: stale, fresh_token_status: fresh }));
  const before = await apiStatus(page, '/projects');

  // background: hidden + another tab in front, 150 s
  await page.evaluate(() => {
    Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'hidden' });
    Object.defineProperty(document, 'hidden', { configurable: true, get: () => true });
    document.dispatchEvent(new Event('visibilitychange'));
    window.dispatchEvent(new Event('pagehide'));
  });
  const other = await ctx.newPage();
  await other.goto('about:blank');
  await new Promise((res) => setTimeout(res, 150000));
  await other.close();
  await page.bringToFront();
  await page.evaluate(() => {
    Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'visible' });
    Object.defineProperty(document, 'hidden', { configurable: true, get: () => false });
    document.dispatchEvent(new Event('visibilitychange'));
    window.dispatchEvent(new Event('pageshow'));
  });
  await page.waitForTimeout(3000);
  const sessionAfter = await page.evaluate(() => (window.Clerk && window.Clerk.session ? { status: window.Clerk.session.status, sid: window.Clerk.session.id.slice(0, 10) } : null));
  const me = await apiStatus(page, '/me');
  await page.reload();
  await page.waitForTimeout(4000);
  const url = new URL(page.url()).pathname;
  const after = await apiStatus(page, '/projects');
  const result = { sid_before: sid, session_after_background: sessionAfter, me_after: me.status, path_after_reload: url, projects_before: before, projects_after: after };
  console.log('WEB_SESSION ' + JSON.stringify(result));
  await browser.close();
  const ok = sessionAfter && sessionAfter.status === 'active' && sessionAfter.sid === sid && me.status === 200 && url.startsWith('/projects') && before.count === after.count;
  if (!ok) process.exit(1);
})().catch((e) => {
  console.error(String(e && e.message ? e.message : e));
  process.exit(1);
});
