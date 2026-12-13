// Simulated cheaters against the Don Counter backend.
// Example: node backend/cheat-test.js https://YOUR-PROJECT.supabase.co sb_publishable_...
// Local test copy (PostgREST on port 3998, Postgres socket in /tmp/pgd): node backend/cheat-test.js http://localhost:3998 x local
// Power-ups only: add "powerups" at the end.
// Only run it against your own Don Counter database, before launch. It adds unnamed test players and a few
// thousand clicks to the global total; afterwards wipe them in the SQL Editor with:
//   truncate public.don_players, public.don_ips; update public.don_total set total = 0;
const LOCAL = process.argv[4] === 'local', ONLY_PU = process.argv.includes('powerups');
const BASE = (process.argv[2] || 'http://localhost:3998').replace(/\/$/, '') + (LOCAL ? '' : '/rest/v1');
const KEY = process.argv[3] || 'test';
const H = { apikey: KEY, 'Content-Type': 'application/json' };
let IP = '10.0.0.1';
// local copy only: change the clock-based state directly, so we don't have to tap for 3 to 6 real minutes
const sql = q => require('child_process').execSync(`psql -h /tmp/pgd -p 5499 -U postgres -qtA -c "${q}"`).toString().trim();
const rpc = (fn, a, extra = {}) => fetch(`${BASE}/rpc/${fn}`, { method: 'POST', headers: { ...H, ...(LOCAL ? { 'cf-connecting-ip': IP } : {}), ...extra }, body: JSON.stringify(a) }).then(async r => ({ status: r.status, body: await r.json().catch(() => null) }));
const raw = (path, method, body) => fetch(`${BASE}/${path}`, { method, headers: { ...H, Prefer: 'return=representation' }, body: body && JSON.stringify(body) }).then(async r => ({ status: r.status, body: await r.text() }));
const id = () => crypto.randomUUID();
const sleep = ms => new Promise(r => setTimeout(r, ms));
const results = [];
const report = (name, claimed, got, blocked, note = '') => { results.push({ name, claimed, got, blocked }); console.log(`${blocked ? 'BLOCKED' : 'LET THROUGH'} | ${name} | tried ${claimed}, counted ${got}${note ? ' | ' + note : ''}`); };
const score = async pid => (await rpc('don_board', { p_id: pid })).body.me?.clicks ?? 0;
const total = async () => (await rpc('don_board', {})).body.total;

async function powerups() {
  IP = '10.0.1.1';
  const pid = id(); let seq = 0; let r;
  const sub = (clicks, boost = 0, s = ++seq) => rpc('don_submit', { p_id: pid, p_seq: s, p_clicks: clicks, p_boost: boost });
  r = await sub(20);

  // P1. Make one up
  r = await rpc('don_catch', { p_id: pid, p_ticket: id() });
  report('Catch evil glasses with a made-up ticket', '15s of x5', 0, !r.body.ok, r.body.reason);

  // P2. Claim boosted taps with no power-up
  await sleep(2100); r = await sub(0, 100);
  report('Claim 100 x5 taps with no glasses caught', 500, r.body.bonus, r.body.bonus === 0, `paid as ${r.body.accepted} normal taps`);

  // P3. Tap like a bot for 30 s: glasses must not show up early (they need 3 to 6 minutes of tapping)
  let spawns = 0; const t0 = Date.now();
  while (Date.now() - t0 < 30000) { await sleep(2100); r = await sub(40); if (r.body.spawn) spawns++; }
  report('Bot taps nonstop for 30s to make glasses appear', 'glasses', spawns, spawns === 0, `${spawns} appeared`);

  if (!LOCAL) return;
  // jump ahead: pretend this player has tapped for 6 minutes
  sql(`update don_players set pu_need = 0 where id = '${pid}'`);
  await sleep(2100); r = await sub(10); const spawn = r.body.spawn;
  sql(`update don_players set pu_ticket_kind = 'evil-glasses' where id = '${pid}'`); // the roll is random: test the glasses here
  console.log(`(after 6 minutes of tapping the glasses appeared: ${!!spawn}, kind ${spawn && spawn.kind}, floats ${spawn && spawn.float_secs}s)`);

  // P4. Another player steals the ticket
  const other = id(); await rpc('don_submit', { p_id: other, p_seq: 1, p_clicks: 5 });
  r = await rpc('don_catch', { p_id: other, p_ticket: spawn.ticket });
  report("Catch someone else's glasses with their ticket", '15s of x5', 0, !r.body.ok, r.body.reason);

  // P5. 30 catches at once with the real ticket
  const caughtAt = Date.now(); // the server's 15 seconds start a moment after this
  const cs = await Promise.all(Array.from({ length: 30 }, () => rpc('don_catch', { p_id: pid, p_ticket: spawn.ticket })));
  const oks = cs.filter(x => x.body.ok).length;
  report('Catch the same glasses 30 times at once', '30 power-ups', oks, oks === 1, `${oks} of 30 worked`);

  // P6. Claim 1,000 boosted taps the moment the glasses are caught
  await sleep(2100); r = await sub(0, 1000);
  const fast = r.body.boost; const el = (Date.now() - caughtAt) / 1000;
  report('Claim 1,000 x5 taps 2 seconds after catching', 5000, r.body.bonus, fast <= 20 * el + 10, `${fast} taps paid x5 after ${el.toFixed(2)}s (max is 20 per second + 10)`);

  // P7. Replay that boosted batch
  const b4 = await score(pid); r = await sub(0, 1000, seq);
  report('Replay the boosted request', 5000, (await score(pid)) - b4, !r.body.ok, r.body.reason);

  // P8. Daily cap: pretend the player already hit 49,990 today
  sql(`update don_players set day_clicks = 49990 where id = '${pid}'`);
  let normal = 0, boostTaps = 0, bonus = 0;
  while (Date.now() - caughtAt < 14000) { await sleep(2100); r = await sub(1000, 1000); normal += r.body.accepted; boostTaps += r.body.boost; bonus += r.body.bonus; }
  report('During x5, claim 1,000 normal + 1,000 x5 taps every 2s', 'unlimited', normal + bonus, boostTaps <= 20 * 15 + 10,
    `${boostTaps} x5 taps paid (${bonus} clicks, not limited by the daily cap); normal taps stopped at the cap: ${normal}`);
  console.log(`(clicks counted today toward the 50,000 cap: ${sql(`select day_clicks from don_players where id = '${pid}'`)})`);

  // P9. Keep claiming x5 after the 15 seconds are over
  await sleep(Math.max(2100, caughtAt + 16000 - Date.now()));
  sql(`update don_players set day_clicks = 0 where id = '${pid}'`);
  const used = +sql(`select pu_taps from don_players where id = '${pid}'`);
  r = await sub(0, 200);
  report('Claim x5 taps after the 15 seconds ran out', 1000, r.body.bonus, used + r.body.boost <= 310, `${r.body.boost} more x5 taps paid (window total ${used + r.body.boost} of max 310)`);

  // P10. Catch the same glasses again later
  r = await rpc('don_catch', { p_id: pid, p_ticket: spawn.ticket });
  report('Catch the same glasses a second time', '15s of x5', 0, !r.body.ok, r.body.reason);

  // P11. Catch glasses after they floated away
  sql(`update don_players set pu_need = 0 where id = '${pid}'`); await sleep(2100);
  r = await sub(10); const s2 = r.body.spawn;
  sql(`update don_players set pu_ticket_exp = now() - interval '1 second' where id = '${pid}'`);
  r = await rpc('don_catch', { p_id: pid, p_ticket: s2.ticket });
  report('Catch glasses after they already disappeared', '15s of x5', 0, !r.body.ok, r.body.reason);

  // P12. Farm glasses from one internet address
  IP = '10.0.1.2'; const farm = id(); let fs = 0, fseq = 0;
  await rpc('don_submit', { p_id: farm, p_seq: ++fseq, p_clicks: 5 });
  for (let i = 0; i < 60; i++) {
    sql(`update don_players set pu_need = 0, pu_ticket = null, last_at = now() - interval '3 seconds' where id = '${farm}'`);
    r = await rpc('don_submit', { p_id: farm, p_seq: ++fseq, p_clicks: 5 }); if (r.body.spawn) fs++;
  }
  report('Make glasses appear 60 times in an hour from one address', 60, fs, fs <= 40, `${fs} appeared (limit 40 per hour per address)`);

  // P13. The power-up list itself
  r = await raw('don_powerups?kind=eq.evil-glasses', 'PATCH', { mult: 100, secs: 120 }); report('Make the glasses x100 for 2 minutes by editing the table', '-', 0, r.status >= 400, `HTTP ${r.status}`);
  r = await raw('don_players?select=pu_ticket', 'GET'); report("Read everyone's glasses tickets", '-', 0, r.status >= 400, `HTTP ${r.status}`);
}

// Update 0.6: Don Swarm, Don Bomb and Double or Nothing (local copy only: it fast-forwards the clock)
async function oneShots() {
  if (!LOCAL) return;
  IP = '10.0.2.1';
  const pid = id(); let seq = 0, r;
  const sub = (clicks, boost = 0) => rpc('don_submit', { p_id: pid, p_seq: ++seq, p_clicks: clicks, p_boost: boost });
  const fin = (n, flip = false) => rpc('don_finish', { p_id: pid, p_n: n, p_flip: flip });
  // hand this player a power-up of one kind and catch it; "ago" pretends the catch was that many seconds ago
  const get = async (kind, ago = 0) => {
    sql(`update don_players set pu_need = 0, pu_ticket = null, pu_end = null, last_at = now() - interval '3 seconds' where id = '${pid}'; update don_ips set pu_spawns = 0 where ip = '${IP}'`);
    r = await sub(5); const sp = r.body.spawn;
    sql(`update don_players set pu_ticket_kind = '${kind}' where id = '${pid}'`);
    r = await rpc('don_catch', { p_id: pid, p_ticket: sp.ticket });
    if (ago) sql(`update don_players set pu_start = pu_start - interval '${ago} seconds', pu_end = pu_end - interval '${ago} seconds' where id = '${pid}'`);
    return r.body;
  };
  await sub(20);

  r = await fin(15); report('Claim a swarm reward without catching anything', 150, r.body.bonus || 0, !r.body.ok, r.body.reason);

  // spawn odds: the server's weighted roll over 4,000 tries
  const odds = sql(`select string_agg(kind || ' ' || round(100.0 * c / 4000) || '%', ', ' order by kind) from (select kind, count(*) c from generate_series(1, 4000) g, lateral (select kind from don_powerups where weight > 0 and g > 0 order by -ln(1 - random()) / weight limit 1) t group by kind) u`);
  console.log(`(spawn roll over 4,000 tries: ${odds})`);

  // Swarm
  let c = await get('don-swarm'); console.log(`(swarm caught: ${c.ok}, lasts ${c.secs}s)`);
  r = await fin(1000); report('Claim 1,000 goblins in a swarm', 10000, r.body.bonus, r.body.bonus <= 150, `paid ${r.body.bonus} (max 150)`);
  r = await fin(15); report('Claim the same swarm a second time', 150, r.body.bonus || 0, !r.body.ok, r.body.reason);
  c = await get('don-swarm'); await sleep(2100);
  r = await sub(0, 200); report('Send x5 boosted taps during a swarm', 1000, r.body.bonus, r.body.bonus === 0, `paid as ${r.body.accepted} normal taps`);
  r = await fin(-5); report('Claim minus 5 goblins', '-', 0, !r.body.ok, r.body.reason);
  c = await get('don-swarm', 60); r = await fin(15); report('Claim a swarm a minute after it ended', 150, r.body.bonus || 0, !r.body.ok, r.body.reason);

  // Bomb
  c = await get('don-bomb'); r = await fin(40);
  report('Defuse the bomb instantly (40 taps in 0 seconds)', 300, r.body.bonus, r.body.bonus === 0, 'nobody taps 40 times that fast');
  c = await get('don-bomb', 3); r = await fin(39); report('Defuse the bomb with 39 taps', 300, r.body.bonus, r.body.bonus === 0, '');
  c = await get('don-bomb', 15); r = await fin(40); report('Defuse the bomb 15 seconds after the 6 second fuse', 300, r.body.bonus, r.body.bonus === 0, '');
  c = await get('don-bomb', 3); r = await fin(40); console.log(`(real player: 40 taps in 3 seconds pays ${r.body.bonus})`);
  r = await fin(40); report('Get paid for the same bomb twice', 300, r.body.bonus || 0, !r.body.ok, r.body.reason);

  // Double or Nothing
  c = await get('double-or-nothing', 10); r = await fin(100000, false);
  report('Bank a 100,000 tap pot', 100000, r.body.bonus, r.body.bonus <= 210, `paid ${r.body.bonus} (max 20 taps/s for 10s + 10)`);
  c = await get('double-or-nothing', 2); r = await fin(200, false);
  report('Bank a 200 tap pot 2 seconds into the 10', 200, r.body.bonus, r.body.bonus <= 50, `paid ${r.body.bonus}`);
  c = await get('double-or-nothing', 10); r = await fin(100, true); r2 = await fin(100, true);
  report('Flip, then flip again after losing (or winning)', '-', r2.body.bonus || 0, !r2.body.ok, r2.body.reason);
  let wins = 0, flips = 0;
  for (let i = 0; i < 40; i++) {
    c = await get('double-or-nothing', 10); r = await fin(50, true); flips++; if (r.body.won) wins++;
    if (r.body.won && r.body.bonus !== 2 * r.body.n) console.log('WRONG doubled amount', r.body);
  }
  report('Server-side flip is fair (not always a win)', '-', wins, wins > 5 && wins < 35, `${wins} wins in ${flips} flips`);
  c = await get('double-or-nothing', 10);
  r = await rpc('don_finish', { p_id: pid, p_n: 50, p_flip: true, p_won: true });
  report('Tell the server "I won the flip"', 100, r.body?.bonus || 0, r.status >= 400, `HTTP ${r.status} (there is no way to pick the result)`);
}
let r2;

(async () => {
  if (ONLY_PU) { await powerups(); await oneShots(); return summary(); }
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

  await powerups();
  await oneShots();
  summary();
})();
function summary() {
  const bad = results.filter(x => !x.blocked);
  console.log(`\n${results.length - bad.length} of ${results.length} cheat attempts blocked or clamped.`);
  if (bad.length) console.log('Got through:', bad.map(x => x.name));
}
