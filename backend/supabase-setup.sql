-- Don Counter backend (global counter + all-time leaderboard)
--
-- HOW TO USE: in Supabase, open "SQL Editor", paste this whole file, click "Run".
-- It is safe to run again later (for example after an update): it never deletes scores.
--
-- Anti-cheat lives here, on the server, so editing the web page can't get around it:
--   * Nobody can read or write the tables directly. The page can only call the three
--     functions at the bottom, and each one checks everything it is given.
--   * Clicks earn "credit" at most MAX_CPS per second (a fast human). A batch can only
--     spend the credit that has built up, so a script that claims a million clicks gets
--     the same few hundred a real fast tapper would. Extra clicks are thrown away.
--   * Each batch carries a number that must go up, so a copied request can't be replayed.
--   * Batches closer together than MIN_GAP seconds are refused.
--   * Each player can add at most DAY_CAP clicks per day (UTC).
--   * Each internet address has its own, bigger, speed limit and daily cap, and can only
--     start a few new players per hour, so making lots of fake players doesn't help.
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

-- Lock the tables: row level security on with no policies means the public key can't touch them.
alter table public.don_players enable row level security;
alter table public.don_total   enable row level security;
alter table public.don_ips     enable row level security;
revoke all on public.don_players, public.don_total, public.don_ips from public, anon, authenticated;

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
create or replace function public.don_submit(p_id uuid, p_seq bigint, p_clicks integer)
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
begin
  if p_id is null or p_seq is null or p_clicks is null then
    return json_build_object('ok', false, 'reason', 'bad_request');
  end if;
  if p_clicks < 1 or p_clicks > MAX_BATCH or p_seq < 1 or p_seq > 1000000000000 then
    return json_build_object('ok', false, 'reason', 'bad_request');
  end if;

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

  v_take := least(p_clicks::double precision, floor(p.credit), floor(a.credit),
                  DAY_CAP - p.day_clicks, IP_DAY_CAP - a.day_clicks)::integer;
  v_take := greatest(v_take, 0);

  update public.don_players set
      clicks = clicks + v_take, credit = p.credit - v_take, last_seq = p_seq, last_at = v_now,
      day = p.day, day_clicks = p.day_clicks + v_take
    where id = p_id;
  update public.don_ips set
      credit = a.credit - v_take, last_at = a.last_at, hour_start = a.hour_start,
      new_players = a.new_players, day = a.day, day_clicks = a.day_clicks + v_take
    where ip = v_ip;
  update public.don_total set total = total + v_take where id = 1 returning total into v_total;

  return json_build_object('ok', true, 'accepted', v_take, 'clicks', p.clicks + v_take, 'total', v_total);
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

-- Only these three functions are open to the public key.
revoke all on function public.don_submit(uuid, bigint, integer) from public;
revoke all on function public.don_set_name(uuid, text) from public;
revoke all on function public.don_board(uuid) from public;
revoke all on function public.don_client_ip() from public, anon, authenticated;
revoke all on function public.don_name_problem(text) from public, anon, authenticated;
grant execute on function public.don_submit(uuid, bigint, integer) to anon, authenticated;
grant execute on function public.don_set_name(uuid, text) to anon, authenticated;
grant execute on function public.don_board(uuid) to anon, authenticated;
