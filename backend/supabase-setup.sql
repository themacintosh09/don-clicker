-- Don Counter backend (global counter + all-time leaderboard)
--
-- HOW TO USE: in Supabase, open "SQL Editor", paste this whole file, click "Run".
-- It is safe to run again later (for example after an update): it never deletes scores.
--
-- Anti-cheat lives here, on the server, so editing the web page can't get around it:
--   * Nobody can read or write the tables directly. The page can only call the four
--     functions at the bottom, and each one checks everything it is given.
--   * Clicks earn "credit" at most MAX_CPS per second (a fast human). A batch can only
--     spend the credit that has built up, so a script that claims a million clicks gets
--     the same few hundred a real fast tapper would. Extra clicks are thrown away.
--   * Each batch carries a number that must go up, so a copied request can't be replayed.
--   * Batches closer together than MIN_GAP seconds are refused.
--   * Each player can add at most DAY_CAP clicks per day (UTC).
--   * Each internet address has its own, bigger, speed limit and daily cap, and can only
--     start a few new players per hour, so making lots of fake players doesn't help.
--   * Power-ups (evil glasses): only the server decides when one appears, based on how long
--     you've really been tapping (3 to 6 minutes). Catching one needs the secret ticket the
--     server handed out, before it runs out. Boosted taps are only paid during the server's own
--     15 second window, at most MAX_CPS taps per second, and the window's clicks don't count
--     toward the daily cap. Each internet address can get at most IP_SPAWNS_PER_HR per hour.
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
insert into public.don_powerups (kind, weight, mult, secs, float_secs) values ('evil-glasses', 1, 5, 15, 9)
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
  PU_MIN_SECS   constant double precision := 180;    -- power-ups appear after 3 to 6 minutes of tapping
  PU_MAX_SECS   constant double precision := 360;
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
    if p.pu_start is not null and v_now <= p.pu_end + make_interval(secs => PU_LATE_SECS) then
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
      pu_start = v_now, pu_end = v_now + make_interval(secs => k.secs), pu_taps = 0
    where id = p_id;
  return json_build_object('ok', true, 'kind', k.kind, 'mult', k.mult, 'secs', k.secs);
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

-- Only these four functions are open to the public key.
revoke all on function public.don_submit(uuid, bigint, integer, integer) from public;
revoke all on function public.don_catch(uuid, uuid) from public;
revoke all on function public.don_set_name(uuid, text) from public;
revoke all on function public.don_board(uuid) from public;
revoke all on function public.don_client_ip() from public, anon, authenticated;
revoke all on function public.don_name_problem(text) from public, anon, authenticated;
grant execute on function public.don_submit(uuid, bigint, integer, integer) to anon, authenticated;
grant execute on function public.don_catch(uuid, uuid) to anon, authenticated;
grant execute on function public.don_set_name(uuid, text) to anon, authenticated;
grant execute on function public.don_board(uuid) to anon, authenticated;
