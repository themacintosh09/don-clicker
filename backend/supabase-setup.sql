-- Don Counter backend (global counter + all-time leaderboard)
--
-- HOW TO USE: in Supabase, open "SQL Editor", paste this whole file, click "Run".
-- It is safe to run again later (for example after an update): it never deletes scores.
--
-- Anti-cheat lives here, on the server, so editing the web page can't get around it:
--   * Nobody can read or write the tables directly. The page can only call the five
--     functions at the bottom, and each one checks everything it is given.
--   * Clicks earn "credit" at most MAX_CPS per second (a fast human). A batch can only
--     spend the credit that has built up, so a script that claims a million clicks gets
--     the same few hundred a real fast tapper would. Extra clicks are thrown away.
--   * Each batch carries a number that must go up, so a copied request can't be replayed.
--   * Batches closer together than MIN_GAP seconds are refused.
--   * Each player can add at most DAY_CAP clicks per day (UTC).
--   * Each internet address has its own, bigger, speed limit and daily cap, and can only
--     start a few new players per hour, so making lots of fake players doesn't help.
--   * Power-ups: only the server decides when one appears (after 4 minutes of real tapping)
--     and which one (a weighted roll from the don_powerups table). Catching one needs the secret
--     ticket the server handed out, before it runs out. Each internet address can get at most
--     IP_SPAWNS_PER_HR per hour. Power-up clicks don't count toward the daily cap.
--       - Evil glasses: x5 taps, only paid during the server's own 15 second window, at most
--         MAX_CPS taps per second.
--       - Don Swarm: +10 per goblin, at most 15 goblins (150), paid once.
--       - Don Bomb: +300, paid once, only if 40 taps fit in the time since the catch and it
--         didn't take longer than the fuse.
--       - Double or Nothing: the pot is capped at MAX_CPS taps per second of the 10 second
--         window and uses up tap credit. The SERVER flips the coin.
--     Each one-shot power-up (swarm, bomb, double) can only be paid once, by don_finish.
--   * Names: 2 to 16 letters, numbers, spaces and . _ - ' only, no swear words, no repeats.

-- ---------- Tables ----------
create table if not exists public.don_players (
  id          uuid primary key,             -- random secret that only the player's browser knows
  name        text,
  clicks      bigint not null default 0,    -- leaderboard score
  credit      double precision not null default 0,
  last_seq    bigint not null default 0,
  last_at     timestamptz not null default now(),
  day         date not null default (now() at time zone 'utc')::date,
  day_clicks  integer not null default 0,
  name_at     timestamptz,
  ip          text,
  created_at  timestamptz not null default now()
);
create unique index if not exists don_players_name_key on public.don_players (lower(name)) where name is not null;
create index if not exists don_players_board on public.don_players (clicks desc) where name is not null;

create table if not exists public.don_total (
  id    integer primary key check (id = 1),
  total bigint not null default 0
);
insert into public.don_total (id, total) values (1, 0) on conflict (id) do nothing;

create table if not exists public.don_ips (
  ip           text primary key,
  credit       double precision not null default 0,
  last_at      timestamptz not null default now(),
  day          date not null default (now() at time zone 'utc')::date,
  day_clicks   bigint not null default 0,
  hour_start   timestamptz not null default now(),
  new_players  integer not null default 0
);

-- Power-up state on each player (added later, so "if not exists" keeps this file safe to rerun)
alter table public.don_players add column if not exists pu_active    double precision not null default 0; -- seconds of real tapping since the last one appeared
alter table public.don_players add column if not exists pu_need      double precision not null default (180 + random() * 180);
alter table public.don_players add column if not exists pu_ticket    uuid;        -- secret for the one on screen now
alter table public.don_players add column if not exists pu_ticket_kind text;
alter table public.don_players add column if not exists pu_ticket_exp timestamptz;
alter table public.don_players add column if not exists pu_kind      text;        -- the power-up that is (or was last) running
alter table public.don_players add column if not exists pu_mult      integer not null default 1;
alter table public.don_players add column if not exists pu_start     timestamptz;
alter table public.don_players add column if not exists pu_end       timestamptz;
alter table public.don_players add column if not exists pu_taps      integer not null default 0;
alter table public.don_players add column if not exists bonus_clicks bigint not null default 0;
alter table public.don_players add column if not exists pu_done      boolean not null default true; -- one-shot reward already paid (or not owed)
-- update 0.6: a power-up every 4 minutes of tapping (it used to be a random 3 to 6)
alter table public.don_players alter column pu_need set default 240;
update public.don_players set pu_need = 240 where pu_need <> 240;
alter table public.don_ips add column if not exists pu_hour_start timestamptz not null default now();
alter table public.don_ips add column if not exists pu_spawns    integer not null default 0;

-- The power-ups that exist. Add a row here to add a new one (the page needs its picture and sounds too).
--   weight: how often it's picked compared to the others; mult: each tap is worth this many clicks;
--   secs: how long the boost lasts; float_secs: how long it floats on screen before it's gone.
create table if not exists public.don_powerups (
  kind       text primary key,
  weight     integer not null default 1 check (weight >= 0),
  mult       integer not null check (mult between 1 and 100),
  secs       integer not null check (secs between 1 and 120),
  float_secs integer not null check (float_secs between 2 and 60)
);
-- Running this file again resets these rows to the values here.
-- Odds (update 0.6): Swarm 40%, Double or Nothing 25%, Bomb 20%, Evil glasses 15%.
-- For swarm, bomb and double, mult is 1 (no boosted taps) and secs is how long the event lasts.
insert into public.don_powerups (kind, weight, mult, secs, float_secs) values
  ('evil-glasses',      15, 5, 15, 9),
  ('don-swarm',         40, 1, 10, 9),
  ('don-bomb',          20, 1,  6, 9),
  ('double-or-nothing', 25, 1, 10, 9)
  on conflict (kind) do update set weight = excluded.weight, mult = excluded.mult, secs = excluded.secs, float_secs = excluded.float_secs;

-- Lock the tables: row level security on with no policies means the public key can't touch them.
alter table public.don_players enable row level security;
alter table public.don_total   enable row level security;
alter table public.don_ips     enable row level security;
alter table public.don_powerups enable row level security;
revoke all on public.don_players, public.don_total, public.don_ips, public.don_powerups from public, anon, authenticated;

-- ---------- Helpers ----------
create or replace function public.don_client_ip() returns text
language plpgsql stable set search_path = public as $$
declare h json; ip text;
begin
  begin h := current_setting('request.headers', true)::json; exception when others then h := null; end;
  if h is null then return 'unknown'; end if;
  -- Cloudflare (in front of Supabase) sets cf-connecting-ip itself; the browser can't fake it.
  ip := nullif(trim(h->>'cf-connecting-ip'), '');
  if ip is null then
    -- otherwise the LAST address in x-forwarded-for is the one the proxy saw (the first can be faked)
    ip := nullif(trim(split_part(coalesce(h->>'x-forwarded-for', ''), ',', -1)), '');
  end if;
  return coalesce(left(ip, 64), 'unknown');
end $$;

create or replace function public.don_name_problem(p_name text) returns text
language plpgsql immutable set search_path = public as $$
declare
  n text := regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g');
  squashed text;
  tok text;
  -- banned anywhere inside the name
  bad_any text[] := array['fuck','shit','cunt','nigg','niga','faggot','fagot','bitch','whore','slut',
    'retard','porn','penis','vagina','pussy','dildo','hitler','kkk','molest','pedophil','jizz',
    'asshole','bastard','twat','boob','horny','nude','naked','blowjob','handjob','orgasm','testicle',
    'scrotum','clit','labia','milf','incest','cumshot','motherf','dickhead','cocksuck'];
  -- banned only as a whole word (they show up inside normal names, like "Cassidy" or "Grape")
  bad_word text[] := array['fuk','fuc','fuq','fck','phuk','sht','dick','dicks','cock','cocks','sex','sexy',
    'anus','semen','wank','wanker','rapist','nazi','nazis','pedo','tits','titty','ass','fag','cum','tit','rape','raped','hoe','hoes','anal','damn','crap','piss',
    'kys','gay','homo','spic','chink','kike','coon','wop','gook','tranny','negro','cumming','arse'];
begin
  if length(n) < 2 then return 'Name needs at least 2 characters'; end if;
  if length(n) > 16 then return 'Name can be at most 16 characters'; end if;
  if n !~ '^[A-Za-z0-9 ._''-]+$' then return 'Use letters, numbers and spaces only'; end if;
  if n !~ '[A-Za-z0-9]' then return 'Name needs a letter or number'; end if;
  -- undo leetspeak, drop everything that isn't a letter: "F.u_c-k" and "fvck" style tricks
  squashed := translate(lower(n), '0134578@$!|', 'oieastbasil');
  squashed := replace(squashed, 'vv', 'w');
  squashed := regexp_replace(squashed, 'ph', 'f', 'g');
  squashed := regexp_replace(squashed, '[^a-z]', '', 'g');
  if squashed ~ ('(' || array_to_string(bad_any, '|') || ')')
     or regexp_replace(squashed, '(.)\1+', '\1', 'g') ~ ('(' || array_to_string(bad_any, '|') || ')')
     or regexp_replace(squashed, 'v', 'u', 'g') ~ ('(' || array_to_string(bad_any, '|') || ')') then
    return 'Please pick a different name';
  end if;
  if squashed = any(bad_word) then return 'Please pick a different name'; end if;
  foreach tok in array regexp_split_to_array(lower(n), '[^a-z0-9@$!|]+') loop
    tok := regexp_replace(translate(tok, '0134578@$!|', 'oieastbasil'), '[^a-z]', '', 'g');
    if tok = any(bad_word) or regexp_replace(tok, '(.)\1+', '\1', 'g') = any(bad_word) then
      return 'Please pick a different name';
    end if;
  end loop;
  return null;
end $$;

-- ---------- What the web page can call ----------

-- Send a batch of clicks. Returns how many were accepted, the player's score and the global total.
-- p_boost is how many of the taps happened during a power-up (the page counts them separately).
-- When the player has tapped long enough, the answer also carries a power-up to show ("spawn").
drop function if exists public.don_submit(uuid, bigint, integer);
create or replace function public.don_submit(p_id uuid, p_seq bigint, p_clicks integer, p_boost integer default 0)
returns json
language plpgsql security definer set search_path = public as $$
declare
  -- ---- limits (change these numbers to tune) ----
  MAX_CPS       constant double precision := 20;     -- clicks per second a player can earn
  BUCKET_SECS   constant double precision := 30;     -- credit can save up for at most this long
  START_SECS    constant double precision := 8;      -- credit a brand new player starts with
  MIN_GAP       constant double precision := 2;      -- seconds between batches
  MAX_BATCH     constant integer := 1000;            -- biggest batch we even look at
  DAY_CAP       constant integer := 50000;           -- per player per day
  IP_CPS        constant double precision := 150;    -- per internet address (schools share one)
  IP_DAY_CAP    constant bigint := 400000;
  IP_NEW_PER_HR constant integer := 20;              -- new players per address per hour
  PU_MIN_SECS   constant double precision := 240;    -- a power-up appears after 4 minutes of tapping
  PU_MAX_SECS   constant double precision := 240;
  PU_SECS_PER_TAP constant double precision := 2;    -- each tap counts as at most 2 seconds of "tapping"
  PU_LATE_SECS  constant double precision := 120;    -- boosted taps may arrive this late (batches, bad signal)
  PU_SLACK_TAPS constant integer := 10;              -- small allowance for clock differences
  PU_GRACE_SECS constant double precision := 20;     -- extra time to catch one (slow phones, Rare Don playing)
  IP_SPAWNS_PER_HR constant integer := 40;           -- power-ups per address per hour
  -- -----------------------------------------------
  v_now timestamptz := clock_timestamp();
  v_today date := (v_now at time zone 'utc')::date;
  v_ip text := public.don_client_ip();
  p public.don_players%rowtype;
  a public.don_ips%rowtype;
  v_new boolean := false;
  v_gap double precision;
  v_take integer;
  v_total bigint;
  v_clicks integer;
  v_boost integer := 0;
  v_room double precision;
  v_bonus bigint := 0;
  v_spawn json := null;
  k public.don_powerups%rowtype;
begin
  if p_id is null or p_seq is null or p_clicks is null or p_boost is null then
    return json_build_object('ok', false, 'reason', 'bad_request');
  end if;
  if p_clicks < 0 or p_clicks > MAX_BATCH or p_boost < 0 or p_boost > MAX_BATCH or p_clicks + p_boost < 1
     or p_seq < 1 or p_seq > 1000000000000 then
    return json_build_object('ok', false, 'reason', 'bad_request');
  end if;
  v_clicks := p_clicks;

  -- the address's own budget
  insert into public.don_ips (ip, credit, last_at) values (v_ip, IP_CPS * START_SECS, v_now)
    on conflict (ip) do nothing;
  select * into a from public.don_ips where ip = v_ip for update;
  if v_now - a.hour_start > interval '1 hour' then a.hour_start := v_now; a.new_players := 0; end if;
  if a.day <> v_today then a.day := v_today; a.day_clicks := 0; end if;
  a.credit := least(IP_CPS * BUCKET_SECS,
                    a.credit + IP_CPS * greatest(0, extract(epoch from v_now - a.last_at)));
  a.last_at := v_now;

  -- the player
  select * into p from public.don_players where id = p_id for update;
  if not found then
    if a.new_players >= IP_NEW_PER_HR then
      update public.don_ips set credit = a.credit, last_at = a.last_at, hour_start = a.hour_start,
        day = a.day, day_clicks = a.day_clicks where ip = v_ip;
      return json_build_object('ok', false, 'reason', 'too_many_players');
    end if;
    insert into public.don_players (id, credit, last_at, ip, last_seq, day)
      values (p_id, MAX_CPS * START_SECS, v_now - make_interval(secs => MIN_GAP), v_ip, 0, v_today)
      on conflict (id) do nothing;
    select * into p from public.don_players where id = p_id for update;
    a.new_players := a.new_players + 1;
    v_new := true;
  end if;

  if p_seq <= p.last_seq then
    update public.don_ips set credit = a.credit, last_at = a.last_at, hour_start = a.hour_start,
      new_players = a.new_players, day = a.day, day_clicks = a.day_clicks where ip = v_ip;
    return json_build_object('ok', false, 'reason', 'replay', 'clicks', p.clicks);
  end if;

  v_gap := extract(epoch from v_now - p.last_at);
  if not v_new and v_gap < MIN_GAP then
    update public.don_ips set credit = a.credit, last_at = a.last_at, hour_start = a.hour_start,
      new_players = a.new_players, day = a.day, day_clicks = a.day_clicks where ip = v_ip;
    return json_build_object('ok', false, 'reason', 'too_fast', 'retry_in', ceil(MIN_GAP - v_gap));
  end if;

  if p.day <> v_today then p.day := v_today; p.day_clicks := 0; end if;
  p.credit := least(MAX_CPS * BUCKET_SECS, p.credit + MAX_CPS * greatest(0, v_gap));

  -- boosted taps: only inside the server's own power-up window, at most MAX_CPS per second of it.
  -- They still use up tap speed credit, but not the daily caps.
  if p_boost > 0 then
    if p.pu_start is not null and p.pu_mult > 1 and v_now <= p.pu_end + make_interval(secs => PU_LATE_SECS) then
      v_room := MAX_CPS * greatest(0, extract(epoch from least(v_now, p.pu_end) - p.pu_start)) + PU_SLACK_TAPS - p.pu_taps;
      v_boost := greatest(0, least(p_boost::double precision, floor(v_room), floor(p.credit), floor(a.credit)))::integer;
    end if;
    -- boosted taps that don't fit are treated as ordinary taps
    v_clicks := least(MAX_BATCH, v_clicks + (p_boost - v_boost));
    p.credit := p.credit - v_boost; a.credit := a.credit - v_boost;
    v_bonus := v_boost::bigint * p.pu_mult;
  end if;

  v_take := least(v_clicks::double precision, floor(p.credit), floor(a.credit),
                  DAY_CAP - p.day_clicks, IP_DAY_CAP - a.day_clicks)::integer;
  v_take := greatest(v_take, 0);

  -- power-ups: count real tapping time; when enough has built up, hand out a secret ticket
  if a.pu_hour_start is null or v_now - a.pu_hour_start > interval '1 hour' then a.pu_hour_start := v_now; a.pu_spawns := 0; end if;
  if v_take + v_boost > 0 and (p.pu_end is null or v_now > p.pu_end) then
    p.pu_active := p.pu_active + least(greatest(0, v_gap), (v_take + v_boost) * PU_SECS_PER_TAP, 10);
    if p.pu_active >= p.pu_need and (p.pu_ticket is null or v_now > p.pu_ticket_exp)
       and a.pu_spawns < IP_SPAWNS_PER_HR then
      select * into k from public.don_powerups where weight > 0
        order by -ln(1 - random()) / weight limit 1;   -- weighted random pick
      if found then
        p.pu_ticket := gen_random_uuid(); p.pu_ticket_kind := k.kind;
        p.pu_ticket_exp := v_now + make_interval(secs => k.float_secs + PU_GRACE_SECS);
        p.pu_active := 0; p.pu_need := PU_MIN_SECS + random() * (PU_MAX_SECS - PU_MIN_SECS);
        a.pu_spawns := a.pu_spawns + 1;
        v_spawn := json_build_object('ticket', p.pu_ticket, 'kind', k.kind, 'float_secs', k.float_secs);
      end if;
    end if;
  end if;

  update public.don_players set
      clicks = clicks + v_take + v_bonus, credit = p.credit - v_take, last_seq = p_seq, last_at = v_now,
      day = p.day, day_clicks = p.day_clicks + v_take,
      pu_taps = pu_taps + v_boost, bonus_clicks = bonus_clicks + v_bonus,
      pu_active = p.pu_active, pu_need = p.pu_need,
      pu_ticket = p.pu_ticket, pu_ticket_kind = p.pu_ticket_kind, pu_ticket_exp = p.pu_ticket_exp
    where id = p_id;
  update public.don_ips set
      credit = a.credit - v_take, last_at = a.last_at, hour_start = a.hour_start,
      new_players = a.new_players, day = a.day, day_clicks = a.day_clicks + v_take,
      pu_hour_start = a.pu_hour_start, pu_spawns = a.pu_spawns
    where ip = v_ip;
  update public.don_total set total = total + v_take + v_bonus where id = 1 returning total into v_total;

  return json_build_object('ok', true, 'accepted', v_take, 'boost', v_boost, 'bonus', v_bonus,
    'clicks', p.clicks + v_take + v_bonus, 'total', v_total, 'spawn', v_spawn);
end $$;

-- Catch a power-up. Needs the secret ticket from don_submit, before it runs out.
-- Starts the boost window on the server; the boosted taps are paid by don_submit.
create or replace function public.don_catch(p_id uuid, p_ticket uuid)
returns json
language plpgsql security definer set search_path = public as $$
declare
  v_now timestamptz := clock_timestamp();
  p public.don_players%rowtype;
  k public.don_powerups%rowtype;
begin
  if p_id is null or p_ticket is null then return json_build_object('ok', false, 'reason', 'bad_request'); end if;
  select * into p from public.don_players where id = p_id for update;
  if not found or p.pu_ticket is null or p.pu_ticket <> p_ticket then
    return json_build_object('ok', false, 'reason', 'no_powerup');
  end if;
  if v_now > p.pu_ticket_exp then
    update public.don_players set pu_ticket = null where id = p_id;
    return json_build_object('ok', false, 'reason', 'too_late');
  end if;
  select * into k from public.don_powerups where kind = p.pu_ticket_kind;
  if not found then
    update public.don_players set pu_ticket = null where id = p_id;
    return json_build_object('ok', false, 'reason', 'no_powerup');
  end if;
  update public.don_players set pu_ticket = null, pu_kind = k.kind, pu_mult = k.mult,
      pu_start = v_now, pu_end = v_now + make_interval(secs => k.secs), pu_taps = 0,
      pu_done = (k.kind not in ('don-swarm', 'don-bomb', 'double-or-nothing'))
    where id = p_id;
  return json_build_object('ok', true, 'kind', k.kind, 'mult', k.mult, 'secs', k.secs);
end $$;

-- Finish a one-shot power-up and get paid. Can only be paid once per catch.
--   Don Swarm: p_n = goblins tapped. Don Bomb: p_n = taps on Don during the fuse (a win needs 40).
--   Double or Nothing: p_n = taps in the pot, p_flip = true to flip, false to bank. The server flips.
create or replace function public.don_finish(p_id uuid, p_n integer, p_flip boolean default false)
returns json
language plpgsql security definer set search_path = public as $$
declare
  MAX_CPS        constant double precision := 20;   -- same tap speed limit as don_submit
  BUCKET_SECS    constant double precision := 30;   -- same as don_submit
  SWARM_EACH     constant integer := 10;            -- per goblin
  SWARM_MAX      constant integer := 15;            -- goblins in a swarm
  BOMB_TAPS      constant integer := 40;            -- taps to defuse
  BOMB_BONUS     constant integer := 300;
  BOMB_LATE_SECS constant double precision := 4;    -- network delay allowed after the fuse runs out
  POT_SLACK      constant integer := 10;            -- small allowance for clock differences
  CHOICE_SECS    constant double precision := 5;    -- Double or Nothing: time to pick bank or flip
  FINISH_LATE    constant double precision := 30;   -- how long after the event ends it can still be paid
  v_now timestamptz := clock_timestamp();
  p public.don_players%rowtype;
  v_secs double precision;
  v_len double precision;
  v_n integer := 0;
  v_bonus bigint := 0;
  v_won boolean := null;
  v_total bigint;
begin
  if p_id is null or p_n is null or p_flip is null or p_n < 0 or p_n > 100000 then
    return json_build_object('ok', false, 'reason', 'bad_request');
  end if;
  select * into p from public.don_players where id = p_id for update;
  if not found or p.pu_done or p.pu_start is null
     or p.pu_kind not in ('don-swarm', 'don-bomb', 'double-or-nothing') then
    return json_build_object('ok', false, 'reason', 'nothing_to_finish');
  end if;
  v_secs := extract(epoch from v_now - p.pu_start);           -- time since the catch
  v_len  := extract(epoch from p.pu_end - p.pu_start);        -- how long the event lasts
  if v_secs > v_len + CHOICE_SECS + FINISH_LATE then
    update public.don_players set pu_done = true where id = p_id;
    return json_build_object('ok', false, 'reason', 'too_late');
  end if;

  if p.pu_kind = 'don-swarm' then
    v_n := least(p_n, SWARM_MAX);
    v_bonus := v_n * SWARM_EACH;
  elsif p.pu_kind = 'don-bomb' then
    -- 40 taps take at least 2 seconds at the fastest human speed, and it has to beat the fuse
    v_n := p_n;
    if p_n >= BOMB_TAPS and v_secs >= BOMB_TAPS / MAX_CPS and v_secs <= v_len + BOMB_LATE_SECS then
      v_bonus := BOMB_BONUS;
    end if;
  else
    -- the pot: at most MAX_CPS taps per second of the window, and it spends tap credit
    -- (pot taps aren't sent as normal taps, so this is the only place they're paid)
    -- (credit refills first, the same way don_submit does it)
    p.credit := least(MAX_CPS * BUCKET_SECS, p.credit + MAX_CPS * greatest(0, extract(epoch from v_now - p.last_at)));
    p.last_at := v_now;
    v_n := greatest(0, least(p_n::double precision, floor(MAX_CPS * least(v_secs, v_len)) + POT_SLACK, floor(p.credit)))::integer;
    p.credit := p.credit - v_n;
    if p_flip then
      v_won := random() < 0.5;
      v_bonus := case when v_won then v_n * 2 else 0 end;
    else
      v_bonus := v_n;
    end if;
  end if;

  update public.don_players set pu_done = true, credit = p.credit, last_at = p.last_at,
      clicks = clicks + v_bonus, bonus_clicks = bonus_clicks + v_bonus
    where id = p_id;
  update public.don_total set total = total + v_bonus where id = 1 returning total into v_total;
  return json_build_object('ok', true, 'kind', p.pu_kind, 'bonus', v_bonus, 'won', v_won, 'n', v_n,
    'clicks', p.clicks + v_bonus, 'total', v_total);
end $$;

-- Pick or change your leaderboard name.
create or replace function public.don_set_name(p_id uuid, p_name text)
returns json
language plpgsql security definer set search_path = public as $$
declare
  v_name text := regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g');
  v_problem text := public.don_name_problem(p_name);
  p public.don_players%rowtype;
begin
  if p_id is null then return json_build_object('ok', false, 'reason', 'bad_request'); end if;
  if v_problem is not null then return json_build_object('ok', false, 'reason', v_problem); end if;
  select * into p from public.don_players where id = p_id for update;
  if not found then
    return json_build_object('ok', false, 'reason', 'Tap Don a few times first, then save your name');
  end if;
  if p.name_at is not null and clock_timestamp() - p.name_at < interval '10 seconds' then
    return json_build_object('ok', false, 'reason', 'Wait a few seconds before changing your name again');
  end if;
  begin
    update public.don_players set name = v_name, name_at = clock_timestamp() where id = p_id;
  exception when unique_violation then
    return json_build_object('ok', false, 'reason', 'That name is taken');
  end;
  return json_build_object('ok', true, 'name', v_name);
end $$;

-- The global total, the top 50 and (if you pass your id) your own rank.
create or replace function public.don_board(p_id uuid default null)
returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'total', (select total from public.don_total where id = 1),
    'top', coalesce((select json_agg(json_build_object('name', name, 'clicks', clicks) order by clicks desc, created_at)
                     from (select name, clicks, created_at from public.don_players
                           where name is not null and clicks > 0
                           order by clicks desc, created_at limit 50) t), '[]'::json),
    'me', (select json_build_object('name', p.name, 'clicks', p.clicks,
                    'rank', case when p.name is null then null else
                      (select count(*) + 1 from public.don_players o
                        where o.name is not null and (o.clicks > p.clicks or (o.clicks = p.clicks and o.created_at < p.created_at))) end)
           from public.don_players p where p.id = p_id)
  );
$$;

-- Only these five functions are open to the public key.
revoke all on function public.don_submit(uuid, bigint, integer, integer) from public;
revoke all on function public.don_catch(uuid, uuid) from public;
revoke all on function public.don_finish(uuid, integer, boolean) from public;
revoke all on function public.don_set_name(uuid, text) from public;
revoke all on function public.don_board(uuid) from public;
revoke all on function public.don_client_ip() from public, anon, authenticated;
revoke all on function public.don_name_problem(text) from public, anon, authenticated;
grant execute on function public.don_submit(uuid, bigint, integer, integer) to anon, authenticated;
grant execute on function public.don_catch(uuid, uuid) to anon, authenticated;
grant execute on function public.don_finish(uuid, integer, boolean) to anon, authenticated;
grant execute on function public.don_set_name(uuid, text) to anon, authenticated;
grant execute on function public.don_board(uuid) to anon, authenticated;
