// 2026-12-03 (Lino: «ja das muss IMMER live sein!!») — test setup for the iOS live-guest-ticks proof.
// Test account claude-urltest, demo project «Alpenbahn» only — no customer data, no project created or deleted.
//   setup:   counts the account's projects, adds a temporary section «Live-Test (CI)» with 2 scenes (only one is
//            ticked, so the «all scenes done → post-production» rule never fires) and 1 dialogue line, gets the
//            project's storyboard share link (idempotent), writes live.json + masks the link token.
//   cleanup: deletes every section named «Live-Test (CI)» (scenes and dialogue go with it), counts the projects
//            again and fails if the number changed.
const { chromium } = require('playwright');
const fs = require('fs');

const API = 'https://subshot.ch';
const PROJECT = 'c15ead5c-1d16-4f9b-ac97-547fb244e7a4';
const NAME = 'Live-Test (CI)';

let page;
async function call(method, p, body) {
  const t = await page.evaluate(async () => (window.Clerk && window.Clerk.session ? await window.Clerk.session.getToken() : null));
  if (!t) throw new Error('no session token');
  const r = await fetch(API + p, {
    method,
    headers: { Authorization: 'Bearer ' + t, ...(body ? { 'Content-Type': 'application/json' } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await r.text();
  if (!r.ok) throw new Error(`${method} ${p.replace(/[0-9a-f-]{36}/g, ':id')} → ${r.status} ${text.slice(0, 200)}`);
  return text ? JSON.parse(text) : null;
}

async function sections() {
  const d = await call('GET', `/projects/${PROJECT}`);
  return (d.sections || []).filter((s) => s.name === NAME);
}

(async () => {
  const mode = process.argv[2];
  const secret = process.env.DEBUG_TICKET_SECRET || '';
  if (!secret) throw new Error('DEBUG_TICKET_SECRET missing');
  const r = await fetch(API + '/debug/test-ticket', { method: 'POST', headers: { 'X-Debug-Secret': secret } });
  if (r.status !== 200) throw new Error('ticket ' + r.status);
  const { ticket } = await r.json();
  const browser = await chromium.launch();
  page = await (await browser.newContext()).newPage();
  await page.goto(`https://app.subshot.ch/embed/auth?ticket=${encodeURIComponent(ticket)}&next=/embed/warm`);
  await page.waitForURL((u) => u.pathname.startsWith('/embed/warm'), { timeout: 60000 });
  await page.waitForFunction(() => window.Clerk && window.Clerk.session, null, { timeout: 30000 });

  const projects = (await call('GET', '/projects')).length;
  if (mode === 'setup') {
    for (const s of await sections()) await call('DELETE', `/sections/${s.id}`); // leftovers of a failed run
    const sec = await call('POST', `/projects/${PROJECT}/sections`, { name: NAME, sort_order: 9990 });
    const a = await call('POST', `/projects/${PROJECT}/scenes`, { name: 'Live-Test A', color: '#8E8E93', section_id: sec.id, sort_order: 99990 });
    await call('POST', `/projects/${PROJECT}/scenes`, { name: 'Live-Test B', color: '#8E8E93', section_id: sec.id, sort_order: 99991 });
    const dlg = await call('POST', `/scenes/${a.id}/dialogues`, { text: 'Testzeile Live-Test', sort_order: 0 });
    const link = await call('POST', `/projects/${PROJECT}/share-link`, { kind: 'storyboard' });
    const share = link.url.replace(/[?#].*$/, '').split('/').filter(Boolean).pop();
    console.log(`::add-mask::${share}`);
    // the guest page must see the scene (not hidden), otherwise the guest endpoints answer 404
    const pr = await fetch(`${API}/share/${share}/scenes-preview`);
    const prev = await pr.json();
    if (!prev.scenes.some((s) => s.id === a.id)) throw new Error('scene not on the guest page');
    fs.writeFileSync('live.json', JSON.stringify({ project: PROJECT, share, section: sec.id, scene: a.id, dialogue: dlg.id, projects_before: projects }));
    fs.appendFileSync(process.env.GITHUB_ENV, `TEST_RUNNER_LIVE_PROJECT=${PROJECT}\nTEST_RUNNER_LIVE_SHARE=${share}\nTEST_RUNNER_LIVE_SCENE=${a.id}\nTEST_RUNNER_LIVE_DIALOGUE=${dlg.id}\n`);
    console.log(JSON.stringify({ setup: 'ok', projects_before: projects, section: sec.id.slice(0, 8), scene: a.id.slice(0, 8), dialogue: dlg.id.slice(0, 8) }));
  } else {
    let before = null;
    try { before = JSON.parse(fs.readFileSync('live.json', 'utf8')).projects_before; } catch {}
    const left = await sections();
    for (const s of left) await call('DELETE', `/sections/${s.id}`);
    const after = (await call('GET', '/projects')).length;
    const rest = (await sections()).length;
    console.log(JSON.stringify({ cleanup: 'ok', sections_deleted: left.length, sections_left: rest, projects_before: before, projects_after: after }));
    if (rest !== 0) throw new Error('test section still there');
    if (before !== null && before !== after) throw new Error(`project count changed ${before} → ${after}`);
  }
  await browser.close();
})().catch((e) => {
  console.error(String(e && e.message ? e.message : e));
  process.exit(1);
});
