// Simulated cheaters against the Don Counter backend.
// Example: node backend/cheat-test.js https://YOUR-PROJECT.supabase.co sb_publishable_...
// Only run it against your own Don Counter database, before launch. It adds unnamed test players and a few
// thousand clicks to the global total; afterwards wipe them in the SQL Editor with:
//   truncate public.don_players, public.don_ips; update public.don_total set total = 0;
const BASE = (process.argv[2] || 'http://localhost:3998').replace(/\/$/, '') + '/rest/v1';
const KEY = process.argv[3] || 'test';
const H = { apikey: KEY, 'Content-Type': 'application/json' };
let IP = '10.0.0.1'; const LOCAL = process.argv[4] === 'local';
const rpc = (fn, a, extra = {}) => fetch(`${BASE}/rpc/${fn}`, { method: 'POST', headers: { ...H, ...(LOCAL ? { 'cf-connecting-ip': IP } : {}), ...extra }, body: JSON.stringify(a) }).then(async r => ({ status: r.status, body: await r.json().catch(() => null) }));
const raw = (path, method, body) => fetch(`${BASE}/${path}`, { method, headers: { ...H, Prefer: 'return=representation' }, body: body && JSON.stringify(body) }).then(async r => ({ status: r.status, body: await r.text() }));
const id = () => crypto.randomUUID();
const sleep = ms => new Promise(r => setTimeout(r, ms));
const results = [];
const report = (name, claimed, got, blocked, note = '') => { results.push({ name, claimed, got, blocked }); console.log(`${blocked ? 'BLOCKED' : 'LET THROUGH'} | ${name} | tried ${claimed}, counted ${got}${note ? ' | ' + note : ''}`); };
const score = async pid => (await rpc('don_board', { p_id: pid })).body.me?.clicks ?? 0;
const total = async () => (await rpc('don_board', {})).body.total;

(async () => {
  // 1. One giant forged batch
  let p = id(); let r = await rpc('don_submit', { p_id: p, p_seq: 1, p_clicks: 1000000 });
  report('Send 1,000,000 clicks in one request', 1000000, await score(p), r.body?.ok === false, r.body?.reason);
  r = await rpc('don_submit', { p_id: p, p_seq: 2, p_clicks: 1000 });
  report('Send the max batch (1,000) as a brand-new player', 1000, r.body.accepted, r.body.accepted < 1000, 'credit clamps it');

  // 2. Weird values
  for (const [label, v] of [['negative clicks', -500], ['zero clicks', 0], ['decimal clicks', 2.5], ['text instead of a number', 'lots'], ['huge number', 9e18]]) {
    const q = id(); r = await rpc('don_submit', { p_id: q, p_seq: 1, p_clicks: v });
    report(`Send ${label}`, String(v), await score(q), !(r.body && r.body.ok), r.body?.reason || r.body?.message || r.status);
  }

  // 3. Replay the same request
  p = id(); await rpc('don_submit', { p_id: p, p_seq: 1, p_clicks: 100 }); await sleep(2100);
  const before = await score(p); let added = 0;
  for (let i = 0; i < 10; i++) { r = await rpc('don_submit', { p_id: p, p_seq: 1, p_clicks: 100 }); added += r.body.accepted || 0; }
  report('Replay a saved request 10 times', 1000, (await score(p)) - before, added === 0, r.body.reason);

  // 4. Race: 30 copies of one request at the same moment
  p = id(); const rs = await Promise.all(Array.from({ length: 30 }, () => rpc('don_submit', { p_id: p, p_seq: 1, p_clicks: 100 })));
  report('Fire 30 copies of a request at once', 3000, await score(p), (await score(p)) <= 100, `${rs.filter(x => x.body?.ok).length} of 30 accepted`);

  // 5. Write to the database directly
  r = await raw('don_players', 'POST', { id: id(), name: 'Hacker', clicks: 999999999 }); report('Insert a fake player straight into the table', 999999999, 0, r.status >= 400, `HTTP ${r.status}`);
  r = await raw('don_players?clicks=gte.0', 'PATCH', { clicks: 999999999 }); report('Edit everyone\'s score in the table', 999999999, 0, r.status >= 400, `HTTP ${r.status}`);
  r = await raw('don_total?id=eq.1', 'PATCH', { total: 999999999 }); report('Edit the global total directly', 999999999, 0, r.status >= 400, `HTTP ${r.status}`);
  r = await raw('don_players?select=id,name', 'GET'); report('Read other players\' secret ids', 'all', 0, r.status >= 400, `HTTP ${r.status}`);
  r = await raw('don_players', 'DELETE'); report('Delete the leaderboard', 'all rows', 0, r.status >= 400, `HTTP ${r.status}`);
  r = await rpc('don_name_problem', { p_name: 'x' }); report('Call the hidden helper functions', '-', 0, r.status >= 400, `HTTP ${r.status}`);
  const board = (await rpc('don_board', {})).body; report('Leaderboard leaks player ids', '-', 0, !JSON.stringify(board).match(/[0-9a-f]{8}-[0-9a-f]{4}-/), '');

  // 6. Autoclicker bot: claims 1,000 clicks every 2 s for 30 s (= 500 per second)
  p = id(); let claimed = 0, seq = 0; const t0 = Date.now();
  while (Date.now() - t0 < 30000) { r = await rpc('don_submit', { p_id: p, p_seq: ++seq, p_clicks: 1000 }); claimed += 1000; await sleep(2000); }
  const secs = (Date.now() - t0) / 1000; const got = await score(p);
  report(`Bot claiming 500 clicks/sec for ${secs.toFixed(0)}s`, claimed, got, got < claimed / 5, `${(got / secs).toFixed(1)}/sec counted (head start included)`);

  // 7. Spam requests as fast as possible
  p = id(); await rpc('don_submit', { p_id: p, p_seq: 1, p_clicks: 1 }); let fast = 0, tooFast = 0; seq = 1;
  for (let i = 0; i < 50; i++) { r = await rpc('don_submit', { p_id: p, p_seq: ++seq, p_clicks: 1000 }); if (r.body.reason === 'too_fast') tooFast++; else fast++; }
  report('Spam 50 requests back to back', 50000, await score(p), tooFast >= 48, `${tooFast} refused as too fast`);

  IP = '10.0.0.8';
  // 8. Make lots of fake players from one connection
  let made = 0, refused = 0; const t1 = await total();
  for (let i = 0; i < 40; i++) { r = await rpc('don_submit', { p_id: id(), p_seq: 1, p_clicks: 1000 }); if (r.body.ok) made++; else if (r.body.reason === 'too_many_players') refused++; }
  report('Create 40 fake players to pump the global counter', 40000, (await total()) - t1, refused > 0, `${made} allowed, ${refused} refused (limit is per hour, earlier tests used some)`);

  // 9. Names
  IP = '10.0.0.9';
  p = id(); await rpc('don_submit', { p_id: p, p_seq: 1, p_clicks: 5 });
  const names = ['F.U.C.K', 'fvck', 'sh1t', 'Phuck You', 'b1tch', 'n1gga', 'Big Ass', 'a$$', 'xX Dick Xx', 'Nazi', '<script>', 'a', 'ThisNameIsWayTooLong', '   ', 'Don‮evil', 'zalgó́'];
  for (const n of names) { r = await rpc('don_set_name', { p_id: p, p_name: n }); report(`Name "${n}"`, '-', 0, !r.body.ok, r.body.reason); if (r.body.ok) await sleep(10500); }
  if (LOCAL) { // these set real names, so only on a local test copy
  const okNames = ['Cassidy', 'Hancock', 'Essex', 'Glass', 'Grape', 'Nazir', 'Therapist', 'Don 4 Life', 'Peacock', 'Dickens'];
  for (const n of okNames) { const q = id(); await rpc('don_submit', { p_id: q, p_seq: 1, p_clicks: 1 }); r = await rpc('don_set_name', { p_id: q, p_name: n }); console.log(`${r.body.ok ? 'ALLOWED (good)' : 'WRONGLY BLOCKED'} | Normal name "${n}"${r.body.ok ? '' : ' | ' + r.body.reason}`); }
  // steal a name
  r = await rpc('don_set_name', { p_id: p, p_name: 'cassidy' }); report('Take a name someone else already has', '-', 0, !r.body.ok, r.body.reason);
  }
  r = await rpc('don_set_name', { p_id: id(), p_name: 'NoClicks' }); report('Join the board without ever clicking', '-', 0, !r.body.ok, r.body.reason);

  const bad = results.filter(x => !x.blocked);
  console.log(`\n${results.length - bad.length} of ${results.length} cheat attempts blocked or clamped.`);
  if (bad.length) console.log('Got through:', bad.map(x => x.name));
})();
