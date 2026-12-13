// Global Don Counter + all-time leaderboard.
// Talks to a free Supabase database. All the cheat checks happen there (backend/supabase-setup.sql);
// this file only batches clicks and shows the results.
(() => {
  // Fill these two in from Supabase (Connect button, or Settings > API Keys). Both are safe to be public.
  const SUPABASE_URL = 'https://qwjpjiqnepccquilecwn.supabase.co';
  const SUPABASE_KEY = 'sb_publishable_ndmcvbKkAClkzPJe8r-Zvw_lPWyZkmz';
  if (!SUPABASE_URL || !SUPABASE_KEY) return; // not set up yet: the page works exactly as before

  const SEND_EVERY_MS = 8000;   // clicks are saved up and sent in one batch this often
  const BOARD_EVERY_MS = 30000; // how often the global count refreshes when you aren't tapping
  const MAX_BATCH = 1000;

  const $ = id => document.getElementById(id);
  const store = {
    get(k, d) { try { const v = localStorage.getItem(k); return v === null ? d : JSON.parse(v); } catch (e) { return d; } },
    set(k, v) { try { localStorage.setItem(k, JSON.stringify(v)); } catch (e) {} }
  };
  const newId = () => (crypto.randomUUID ? crypto.randomUUID()
    : '10000000-1000-4000-8000-100000000000'.replace(/[018]/g, c => (c ^ crypto.getRandomValues(new Uint8Array(1))[0] & 15 >> c / 4).toString(16)));

  let pid = store.get('don-player', null);
  if (!pid) { pid = newId(); store.set('don-player', pid); }
  let seq = store.get('don-seq', 0);
  let pending = store.get('don-pending', 0);
  let pendingBoost = store.get('don-pending-boost', 0); // taps made during a power-up (the server checks them)
  let inflight = store.get('don-inflight', null); // {seq, n, b}: a batch that may not have arrived yet
  let serverTotal = null, myClicks = null, myName = store.get('don-name', ''), sending = false, nextTry = 0;
  let wantName = store.get('don-name-want', ''); // picked on the name screen, not yet saved on the server

  function rpc(fn, args, keepalive) {
    return fetch(SUPABASE_URL.replace(/\/$/, '') + '/rest/v1/rpc/' + fn, {
      method: 'POST', keepalive: !!keepalive,
      headers: { 'apikey': SUPABASE_KEY, 'Content-Type': 'application/json' },
      body: JSON.stringify(args)
    }).then(r => { if (!r.ok) throw new Error('HTTP ' + r.status); return r.json(); });
  }

  // ---------- global counter ----------
  const globalEl = $('global'), gcount = $('gcount');
  function showTotal() {
    if (serverTotal === null) return;
    const mult = window.donBoostMult || 5;
    const mine = pending + (inflight ? inflight.n : 0) + (pendingBoost + (inflight && inflight.b || 0)) * mult;
    gcount.textContent = (serverTotal + mine).toLocaleString();
    globalEl.hidden = false;
  }

  window.donOnlineAdd = boosted => {
    if (boosted) { pendingBoost++; store.set('don-pending-boost', pendingBoost); }
    else { pending++; store.set('don-pending', pending); }
    showTotal();
    if (wantName && !inflight) { nextTry = 0; send(); } // first tap: create the player now so the name can be saved
  };

  // ---------- name screen: everyone picks a name before they can tap ----------
  const gate = $('gate'), gateForm = $('gate-form'), gateInput = $('gate-name'), gateMsg = $('gate-msg');
  window.donNeedsName = () => !myName && !wantName;
  function openGate(text) {
    gateMsg.textContent = text || '';
    gateInput.value = wantName || '';
    gate.hidden = false;
    setTimeout(() => { try { gateInput.focus(); } catch (e) {} }, 50);
  }
  function checkName(raw) {
    const name = raw.replace(/\s+/g, ' ').trim();
    if (name.length < 2 || name.length > 16) return [null, 'Use 2 to 16 characters.'];
    if (!/^[A-Za-z0-9 ._'-]+$/.test(name) || !/[A-Za-z0-9]/.test(name)) return [null, 'Use letters, numbers and spaces only.'];
    return [name, null];
  }
  let claiming = false;
  // Save the picked name on the server. A brand-new player only exists there after their first batch of taps,
  // so until then this waits and is tried again after the next batch.
  function claimName() {
    if (claiming || !wantName) return Promise.resolve();
    claiming = true;
    return rpc('don_set_name', { p_id: pid, p_name: wantName }).then(res => {
      if (res.ok) {
        myName = res.name; wantName = ''; store.set('don-name', myName); store.set('don-name-want', '');
      } else if (!/^Tap Don|^Wait a few/.test(res.reason)) {
        // taken or not allowed: lock Don and ask again
        wantName = ''; store.set('don-name-want', '');
        openGate(res.reason + '. Pick another name.');
      }
    }).catch(() => {}).finally(() => { claiming = false; });
  }
  gateForm.addEventListener('submit', e => {
    e.preventDefault();
    const [name, problem] = checkName(gateInput.value);
    if (!name) { gateMsg.textContent = problem; return; }
    wantName = name; store.set('don-name-want', name);
    gate.hidden = true; gateInput.blur();
    nextTry = 0;
    send().then(claimName); // returning players without a name already exist on the server: saved right away
  });
  if (!myName && !wantName) openGate();

  function send(keepalive) {
    if (sending || Date.now() < nextTry) return Promise.resolve();
    if (!inflight) {
      if (pending < 1 && pendingBoost < 1) return Promise.resolve();
      const n = Math.min(pending, MAX_BATCH), b = Math.min(pendingBoost, MAX_BATCH);
      seq++; inflight = { seq, n, b }; pending -= n; pendingBoost -= b;
      store.set('don-seq', seq); store.set('don-inflight', inflight); store.set('don-pending', pending); store.set('don-pending-boost', pendingBoost);
    }
    sending = true;
    const batch = inflight;
    return rpc('don_submit', { p_id: pid, p_seq: batch.seq, p_clicks: batch.n, p_boost: batch.b || 0 }, keepalive).then(res => {
      if (res.ok || res.reason === 'replay' || res.reason === 'bad_request' || res.reason === 'too_many_players') {
        inflight = null; store.set('don-inflight', null);
        if (res.ok) {
          serverTotal = res.total; myClicks = res.clicks; if (wantName) claimName();
          if (res.spawn && window.donSpawn) window.donSpawn(res.spawn); // time for a power-up
        }
      } else if (res.reason === 'too_fast') {
        nextTry = Date.now() + 1000 * (res.retry_in || 2);
      }
    }).catch(() => { nextTry = Date.now() + 5000; }) // offline: keep the batch, try again later
      .finally(() => { sending = false; showTotal(); });
  }

  // catching a power-up: the server checks the secret ticket and starts the boost window
  window.donCatch = ticket => rpc('don_catch', { p_id: pid, p_ticket: ticket });
  // swarm, bomb and double or nothing: the server checks what you did and pays it once (it also flips the coin)
  window.donFinish = (n, flip) => rpc('don_finish', { p_id: pid, p_n: n, p_flip: !!flip }).then(res => {
    if (res && res.ok) { serverTotal = res.total; myClicks = res.clicks; showTotal(); }
    return res;
  });

  // ---------- leaderboard ----------
  const lb = $('lb'), list = $('lb-list'), me = $('lb-me');
  lb.hidden = false;

  function loadBoard() {
    return rpc('don_board', { p_id: pid }).then(res => {
      serverTotal = res.total; showTotal();
      list.textContent = '';
      res.top.slice(0, 5).forEach((row, i) => {
        const li = document.createElement('li');
        const nm = document.createElement('span'); nm.className = 'n'; nm.textContent = (i + 1) + '. ' + row.name;
        const ct = document.createElement('span'); ct.className = 'c'; ct.textContent = Number(row.clicks).toLocaleString();
        li.append(nm, ct);
        if (myName && row.name.toLowerCase() === myName.toLowerCase()) li.className = 'me';
        list.appendChild(li);
      });
      if (!res.top.length) { const li = document.createElement('li'); li.className = 'empty'; li.textContent = 'No one yet. Be the first!'; list.appendChild(li); }
      if (res.me && res.me.name) {
        me.textContent = 'You: #' + res.me.rank + ' with ' + Number(res.me.clicks).toLocaleString() + ' clicks';
      } else {
        me.textContent = 'Tap Don to get on the board.';
      }
    }).catch(() => { if (lb.open) me.textContent = "Couldn't load the leaderboard. Try again soon."; });
  }

  lb.addEventListener('toggle', () => { if (lb.open) send().then(loadBoard); });
  // close the dropdown when tapping anywhere else
  document.addEventListener('pointerdown', e => { if (lb.open && !lb.contains(e.target)) lb.open = false; });

  // ---------- timers ----------
  setInterval(() => { if (!document.hidden) send(); }, SEND_EVERY_MS);
  setInterval(() => { if (!document.hidden && !pending && !inflight) loadBoard(); }, BOARD_EVERY_MS);
  const flushNow = () => { nextTry = 0; send(true); };
  document.addEventListener('visibilitychange', () => { if (document.hidden) flushNow(); else loadBoard(); });
  window.addEventListener('pagehide', flushNow);
  send().then(loadBoard);
})();
