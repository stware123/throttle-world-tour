-- =====================================================================
-- Throttle: World Tour — online leaderboards, ghosts and live races
-- Paste this whole script into Supabase → SQL Editor → New query → Run.
-- Safe to run more than once.
-- =====================================================================

-- 1) Track list with real lap lengths (used to reject impossible times)
create table if not exists public.tt_tracks (
  id        text primary key,
  length_m  int  not null,
  laps      int  not null
);

insert into public.tt_tracks (id, length_m, laps) values
  ('wessex',2753,3),('kingsmoor',1895,3),('cotswold',3328,2),('sahara',3664,2),('lommel',2073,3),
  ('amalfi',3088,2),('forest',3055,2),('canyon',2206,3),('manx',4431,2),('outback',3934,2),
  ('alpine',3451,2),('arena',1142,4),('tokyo',3191,3),('snetterton',4778,2),('thruxton',3790,3),
  ('silverstone',5891,2),('donington',4020,3),('brands',3908,3),('oulton',4307,3),('knockhill',2050,4),
  ('assen',4542,2),('mugello',5245,2),('phillip',4448,3),('laguna',3602,3),('cadwell',3480,3),
  ('ulster',6000,2),('nw200',14436,2),('iomtt',60720,1),('losail',5380,3),
  ('castlecombe',2977,3),('pembrey',2343,3)
on conflict (id) do update set length_m = excluded.length_m, laps = excluded.laps;

-- 2) One row per rider name per track: their best total time and best-lap ghost.
--    Riders are identified by name (not case sensitive), so the same name on a
--    new phone or after a reinstall carries on with the same world times.
create table if not exists public.tt_times (
  id           bigint generated always as identity primary key,
  track        text not null references public.tt_tracks(id),
  player_id    uuid not null,
  name         text not null check (char_length(name) between 1 and 16),
  total_ms     int  not null,
  best_lap_ms  int  not null,
  ghost        text,
  ghost_ms     int,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

-- 2b) Upgrade from version 1 (one row per device) to one row per name. Safe to rerun.
alter table public.tt_times add column if not exists name_key text generated always as (lower(trim(name))) stored;
alter table public.tt_times add column if not exists cond text not null default 'dry';   -- dry / wet / snow boards
-- where the same name has several rows, move the fastest lap (and its ghost) onto the row with the best total
with r as (
  select id, track, name_key, cond,
         row_number() over (partition by track, name_key, cond order by total_ms, id)    as by_total,
         row_number() over (partition by track, name_key, cond order by best_lap_ms, id) as by_lap
  from public.tt_times),
pair as (
  select k.id as keep_id, l.id as lap_id from r k join r l on l.track = k.track and l.name_key = k.name_key and l.cond = k.cond
  where k.by_total = 1 and l.by_lap = 1 and k.id <> l.id)
update public.tt_times t set
  best_lap_ms = s.best_lap_ms,
  ghost    = case when s.ghost is not null then s.ghost    else t.ghost    end,
  ghost_ms = case when s.ghost is not null then s.ghost_ms else t.ghost_ms end
from pair, public.tt_times s
where t.id = pair.keep_id and s.id = pair.lap_id and s.best_lap_ms < t.best_lap_ms;
-- then drop the extra rows, keeping each name's best
delete from public.tt_times a using public.tt_times b
where a.track = b.track and a.name_key = b.name_key and a.cond = b.cond and (b.total_ms, b.id) < (a.total_ms, a.id);
alter table public.tt_times drop constraint if exists tt_times_track_player_id_key;
drop index if exists public.tt_times_track_name;
create unique index if not exists tt_times_track_name_cond on public.tt_times (track, name_key, cond);
-- 2c) Which bike (class and upgrades) set each time, shown on the boards
alter table public.tt_times add column if not exists bike text;       -- bike that set the best total time
alter table public.tt_times add column if not exists lap_bike text;   -- bike that set the best lap

create index if not exists tt_times_board on public.tt_times (track, total_ms);
create index if not exists tt_times_lap   on public.tt_times (track, best_lap_ms);

-- 1b) Times set on an older, shorter version of a course can't stand on the full-length one:
--      anything faster than a lap at 82 m/s average on the current length is cleared. Safe to rerun.
delete from public.tt_times t using public.tt_tracks k
where t.track = k.id and t.best_lap_ms < (k.length_m / 82.0 * 1000)::int;

-- 3) Submission log for simple rate limiting
create table if not exists public.tt_submissions (
  player_id uuid not null,
  at        timestamptz not null default now()
);
create index if not exists tt_sub_player on public.tt_submissions (player_id, at);

-- 4) Lock the tables down: the game only talks to the functions below
alter table public.tt_tracks      enable row level security;
alter table public.tt_times       enable row level security;
alter table public.tt_submissions enable row level security;
drop policy if exists "tracks readable" on public.tt_tracks;
create policy "tracks readable" on public.tt_tracks for select using (true);


-- 4b) Rider names: each name belongs to the rider (device) who first used it, so no one else can take it
create table if not exists public.player_names (
  name_key   text primary key,
  name       text not null,
  player_id  uuid not null,
  created_at timestamptz not null default now()
);
alter table public.player_names enable row level security;
-- names already on the boards belong to whoever last posted under them
insert into public.player_names (name_key, name, player_id)
select distinct on (name_key) name_key, name, player_id from public.tt_times where player_id is not null
order by name_key, updated_at desc
on conflict (name_key) do nothing;

create or replace function public.tt_name_ok(p_name text, p_player uuid) returns void
language plpgsql security definer set search_path = public as $$
declare k text := lower(trim(p_name)); owner uuid;
begin
  select player_id into owner from player_names where name_key = k;
  if owner is null then
    insert into player_names (name_key, name, player_id) values (k, trim(p_name), p_player) on conflict (name_key) do nothing;
    select player_id into owner from player_names where name_key = k;
  end if;
  if owner <> p_player then raise exception 'name taken'; end if;
end $$;
revoke all on function public.tt_name_ok(text, uuid) from public;

-- Name codes: each name gets a private code (only a fingerprint of it is stored). Typing the code on
-- another phone moves the name, and the times under it, to that phone.
alter table public.player_names add column if not exists code_hash text;
alter table public.player_names add column if not exists fails int not null default 0;
alter table public.player_names add column if not exists fail_at timestamptz;

create or replace function public.tt_code_hash(k text, c text) returns text
language sql immutable as $$ select encode(sha256(convert_to(k || ':' || upper(replace(trim(c), '-', '')), 'UTF8')), 'hex') $$;

-- a fresh code, e.g. 7F3KQ-9C2XD (no 0/O or 1/I to mix up)
create or replace function public.tt_make_code() returns text
language plpgsql volatile as $$
declare a text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; h bytea := decode(replace(gen_random_uuid()::text, '-', ''), 'hex'); r text := ''; i int;
begin
  for i in 0..9 loop r := r || substr(a, (get_byte(h, i) % 32) + 1, 1); end loop;
  return substr(r, 1, 5) || '-' || substr(r, 6, 5);
end $$;

-- the owner gets a code: only when the name has none yet (p_new = false), or a replacement (p_new = true)
create or replace function public.tt_name_code(p_name text, p_player uuid, p_new boolean default false) returns json
language plpgsql security definer set search_path = public as $$
declare k text := lower(trim(p_name)); n record; c text;
begin
  select * into n from player_names where name_key = k;
  if not found or n.player_id <> p_player then return json_build_object('ok', false, 'owner', false); end if;
  if n.code_hash is not null and not p_new then return json_build_object('ok', true, 'has', true); end if;
  c := tt_make_code();
  update player_names set code_hash = tt_code_hash(k, c) where name_key = k;
  return json_build_object('ok', true, 'code', c);
end $$;
revoke all on function public.tt_name_code(text, uuid, boolean) from public;
grant execute on function public.tt_name_code(text, uuid, boolean) to anon, authenticated;

-- move a name to this phone with its code; ten wrong codes lock the name for an hour
create or replace function public.tt_recover_name(p_name text, p_code text, p_player uuid) returns json
language plpgsql security definer set search_path = public as $$
declare k text := lower(trim(p_name)); n record;
begin
  select * into n from player_names where name_key = k;
  if not found then return json_build_object('ok', false, 'unknown', true); end if;
  if n.fails >= 10 and n.fail_at > now() - interval '1 hour' then return json_build_object('ok', false, 'locked', true); end if;
  if n.code_hash is null or n.code_hash <> tt_code_hash(k, coalesce(p_code, '')) then
    update player_names set fails = case when fail_at > now() - interval '1 hour' then fails + 1 else 1 end, fail_at = now() where name_key = k;
    return json_build_object('ok', false, 'wrong', true);
  end if;
  update player_names set player_id = p_player, fails = 0, fail_at = null where name_key = k;
  update tt_times set player_id = p_player where name_key = k;
  return json_build_object('ok', true, 'name', n.name);
end $$;
revoke all on function public.tt_recover_name(text, text, uuid) from public;
grant execute on function public.tt_recover_name(text, text, uuid) to anon, authenticated;

-- Claim a name when a rider picks it: {"ok": true, "code": "…"} for a new name, or {"ok": false, "taken": true}
create or replace function public.tt_claim_name(p_name text, p_player uuid) returns json
language plpgsql security definer set search_path = public as $$
declare v text := left(regexp_replace(trim(coalesce(p_name, '')), '[^[:print:]]', '', 'g'), 16);
begin
  if v = '' then return json_build_object('ok', false, 'empty', true); end if;
  perform public.tt_name_ok(v, p_player);
  return public.tt_name_code(v, p_player, false);
exception when others then
  if sqlerrm = 'name taken' then return json_build_object('ok', false, 'taken', true); end if;
  raise;
end $$;
revoke all on function public.tt_claim_name(text, uuid) from public;
grant execute on function public.tt_claim_name(text, uuid) to anon, authenticated;

-- 5) Submit a time trial result (validates it, keeps each player's best)
drop function if exists public.tt_submit(text, uuid, text, int, int, text, int);
drop function if exists public.tt_submit(text, uuid, text, int, int, text, int, text);
create or replace function public.tt_submit(
  p_track text, p_player uuid, p_name text,
  p_total_ms int, p_best_lap_ms int, p_ghost text, p_ghost_ms int, p_bike text default null, p_cond text default 'dry'
) returns json
language plpgsql security definer set search_path = public as $$
declare
  t record; v_min_lap int; v_name text; v_row public.tt_times; v_rank int; v_lap_rank int;
begin
  select * into t from tt_tracks where id = p_track;
  if not found then raise exception 'unknown track'; end if;
  -- nothing can average more than 82 m/s (about 183 mph) over a lap
  v_min_lap := (t.length_m / 82.0 * 1000)::int;
  if p_best_lap_ms < v_min_lap then raise exception 'lap time not possible'; end if;
  if p_total_ms < p_best_lap_ms * t.laps * 0.995 or p_total_ms > 3600000 then raise exception 'total time not possible'; end if;
  if p_ghost is not null and (char_length(p_ghost) > 400000 or p_ghost_ms is null or abs(p_ghost_ms - p_best_lap_ms) > 1500) then p_ghost := null; p_ghost_ms := null; end if;
  if (select count(*) from tt_submissions where player_id = p_player and at > now() - interval '10 minutes') >= 30 then
    raise exception 'too many submissions, try again in a few minutes';
  end if;
  insert into tt_submissions (player_id) values (p_player);

  v_name := left(regexp_replace(trim(coalesce(p_name, '')), '[^[:print:]]', '', 'g'), 16);
  if v_name = '' then v_name := 'Rider'; end if;
  perform public.tt_name_ok(v_name, p_player);   -- a name belongs to the first rider who used it
  -- dry / wet / snow boards, plus one board per day for the daily challenge (daily-YYYYMMDD)
  if p_cond is null or not (p_cond in ('dry', 'wet', 'snow') or p_cond ~ '^daily-[0-9]{8}$') then p_cond := 'dry'; end if;

  insert into tt_times (track, player_id, name, total_ms, best_lap_ms, ghost, ghost_ms, bike, lap_bike, cond)
  values (p_track, p_player, v_name, p_total_ms, p_best_lap_ms, p_ghost, p_ghost_ms, left(p_bike, 40), left(p_bike, 40), p_cond)
  on conflict (track, name_key, cond) do update set
    name        = excluded.name,
    player_id   = excluded.player_id,
    total_ms    = least(tt_times.total_ms, excluded.total_ms),
    bike        = case when excluded.total_ms < tt_times.total_ms then excluded.bike else tt_times.bike end,
    lap_bike    = case when excluded.best_lap_ms < tt_times.best_lap_ms then excluded.lap_bike else coalesce(tt_times.lap_bike, tt_times.bike) end,
    best_lap_ms = least(tt_times.best_lap_ms, excluded.best_lap_ms),
    ghost       = case when excluded.best_lap_ms < tt_times.best_lap_ms and excluded.ghost is not null then excluded.ghost else tt_times.ghost end,
    ghost_ms    = case when excluded.best_lap_ms < tt_times.best_lap_ms and excluded.ghost is not null then excluded.ghost_ms else tt_times.ghost_ms end,
    updated_at  = now()
  returning * into v_row;

  select 1 + count(*) into v_rank from tt_times where track = p_track and cond = p_cond and total_ms < v_row.total_ms;
  select 1 + count(*) into v_lap_rank from tt_times where track = p_track and cond = p_cond and best_lap_ms < v_row.best_lap_ms;
  return json_build_object('rank', v_rank, 'lap_rank', v_lap_rank, 'total_ms', v_row.total_ms, 'best_lap_ms', v_row.best_lap_ms);
end $$;

-- 6) Read a track's leaderboard (no ghost data, so it stays small)
drop function if exists public.tt_board(text, int);
drop function if exists public.tt_board(text, int, text);
create or replace function public.tt_board(p_track text, p_limit int default 20, p_cond text default 'dry')
returns table (id bigint, name text, total_ms int, best_lap_ms int, has_ghost boolean, updated_at timestamptz, player_id uuid, bike text, lap_bike text)
language sql stable security definer set search_path = public as $$
  select id, name, total_ms, best_lap_ms, ghost is not null, updated_at, player_id, bike, coalesce(lap_bike, bike)
  from tt_times where track = p_track and cond = coalesce(p_cond, 'dry')
  order by total_ms asc limit least(greatest(p_limit, 1), 50);
$$;

-- 7) Fetch one rider's best-lap ghost to race against
create or replace function public.tt_ghost(p_id bigint)
returns table (name text, ghost text, ghost_ms int, track text)
language sql stable security definer set search_path = public as $$
  select name, ghost, ghost_ms, track from tt_times where id = p_id;
$$;

-- 7b) A rider's own world best on a track, looked up by name (works on any device)
drop function if exists public.tt_mine(text, text);
create or replace function public.tt_mine(p_track text, p_name text, p_cond text default 'dry')
returns table (total_ms int, best_lap_ms int, rank int, has_ghost boolean)
language sql stable security definer set search_path = public as $$
  select t.total_ms, t.best_lap_ms,
         (select 1 + count(*) from tt_times x where x.track = t.track and x.cond = t.cond and x.total_ms < t.total_ms)::int,
         t.ghost is not null
  from tt_times t where t.track = p_track and t.cond = coalesce(p_cond, 'dry') and t.name_key = lower(trim(p_name)) limit 1;
$$;

-- 8) Fastest lap holder with a ghost, per track
drop function if exists public.tt_record_ghost(text);
drop function if exists public.tt_record_ghost(text, text);
create or replace function public.tt_record_ghost(p_track text, p_cond text default 'dry')
returns table (id bigint, name text, best_lap_ms int, bike text)
language sql stable security definer set search_path = public as $$
  select id, name, best_lap_ms, coalesce(lap_bike, bike) from tt_times where track = p_track and cond = coalesce(p_cond, 'dry') and ghost is not null order by best_lap_ms asc limit 1;
$$;

revoke all on function public.tt_submit(text, uuid, text, int, int, text, int, text, text) from public;
grant execute on function public.tt_submit(text, uuid, text, int, int, text, int, text, text) to anon, authenticated;
grant execute on function public.tt_board(text, int, text) to anon, authenticated;
grant execute on function public.tt_ghost(bigint)          to anon, authenticated;
grant execute on function public.tt_record_ghost(text, text) to anon, authenticated;
grant execute on function public.tt_mine(text, text, text) to anon, authenticated;

-- Live races use Supabase Realtime "broadcast" and "presence" channels.
-- Nothing to create here. Just make sure Realtime is enabled for the project and
-- that Realtime Settings does NOT have "Private channels only" switched on.

-- 9) What this database supports (the game checks before posting daily challenge times)
create or replace function public.tt_caps() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('daily', true, 'version', 3);
$$;
grant execute on function public.tt_caps() to anon, authenticated;


-- 10) Save a single lap the moment it is a record (so a world lap record counts even if the run
--     is not finished). Only the best lap and its ghost change; a rider with no full run yet gets
--     a placeholder total (one hour) that the game shows as "no finished run".
create or replace function public.tt_submit_lap(
  p_track text, p_player uuid, p_name text, p_best_lap_ms int, p_ghost text, p_ghost_ms int, p_bike text default null, p_cond text default 'dry'
) returns json
language plpgsql security definer set search_path = public as $$
declare
  t record; v_name text; v_row public.tt_times; v_lap_rank int;
begin
  select * into t from tt_tracks where id = p_track;
  if not found then raise exception 'unknown track'; end if;
  if p_best_lap_ms < (t.length_m / 82.0 * 1000)::int then raise exception 'lap time not possible'; end if;
  if p_ghost is not null and (char_length(p_ghost) > 400000 or p_ghost_ms is null or abs(p_ghost_ms - p_best_lap_ms) > 1500) then p_ghost := null; p_ghost_ms := null; end if;
  if (select count(*) from tt_submissions where player_id = p_player and at > now() - interval '10 minutes') >= 30 then
    raise exception 'too many submissions, try again in a few minutes';
  end if;
  insert into tt_submissions (player_id) values (p_player);
  v_name := left(regexp_replace(trim(coalesce(p_name, '')), '[^[:print:]]', '', 'g'), 16);
  if v_name = '' then v_name := 'Rider'; end if;
  perform public.tt_name_ok(v_name, p_player);
  if p_cond is null or p_cond not in ('dry', 'wet', 'snow') then p_cond := 'dry'; end if;

  insert into tt_times (track, player_id, name, total_ms, best_lap_ms, ghost, ghost_ms, bike, lap_bike, cond)
  values (p_track, p_player, v_name, 3600000, p_best_lap_ms, p_ghost, p_ghost_ms, left(p_bike, 40), left(p_bike, 40), p_cond)
  on conflict (track, name_key, cond) do update set
    name        = excluded.name,
    player_id   = excluded.player_id,
    lap_bike    = case when excluded.best_lap_ms < tt_times.best_lap_ms then excluded.lap_bike else coalesce(tt_times.lap_bike, tt_times.bike) end,
    best_lap_ms = least(tt_times.best_lap_ms, excluded.best_lap_ms),
    ghost       = case when excluded.best_lap_ms < tt_times.best_lap_ms and excluded.ghost is not null then excluded.ghost else tt_times.ghost end,
    ghost_ms    = case when excluded.best_lap_ms < tt_times.best_lap_ms and excluded.ghost is not null then excluded.ghost_ms else tt_times.ghost_ms end,
    updated_at  = case when excluded.best_lap_ms < tt_times.best_lap_ms then now() else tt_times.updated_at end
  returning * into v_row;

  select 1 + count(*) into v_lap_rank from tt_times where track = p_track and cond = p_cond and best_lap_ms < v_row.best_lap_ms;
  return json_build_object('lap_rank', v_lap_rank, 'best_lap_ms', v_row.best_lap_ms);
end $$;
revoke all on function public.tt_submit_lap(text, uuid, text, int, text, int, text, text) from public;
grant execute on function public.tt_submit_lap(text, uuid, text, int, text, int, text, text) to anon, authenticated;
create or replace function public.tt_caps() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('daily', true, 'lap', true, 'names', true, 'codes', true, 'version', 6);
$$;

-- 11) Daily challenge board with streaks: today's riders by race time or by best lap, each with how many
--     days in a row they have ridden the daily challenge (today included)
create index if not exists tt_times_name_cond on public.tt_times (name_key, cond);
create or replace function public.tt_daily_board(p_track text, p_key text, p_sort text default 'total', p_limit int default 10)
returns table (name text, total_ms int, best_lap_ms int, bike text, streak int)
language plpgsql stable security definer set search_path = public as $$
declare r record; d date; n int;
begin
  if p_key !~ '^daily-[0-9]{8}$' then return; end if;
  for r in
    select t.name, t.name_key, t.total_ms, t.best_lap_ms, coalesce(t.bike, t.lap_bike) as bike from tt_times t
    where t.track = p_track and t.cond = p_key
    order by case when p_sort = 'lap' then t.best_lap_ms else t.total_ms end, t.updated_at
    limit least(greatest(coalesce(p_limit, 10), 1), 50)
  loop
    n := 1; d := to_date(substr(p_key, 7), 'YYYYMMDD') - 1;
    while n < 366 and exists (select 1 from tt_times x where x.name_key = r.name_key and x.cond = 'daily-' || to_char(d, 'YYYYMMDD')) loop
      n := n + 1; d := d - 1;
    end loop;
    name := r.name; total_ms := r.total_ms; best_lap_ms := r.best_lap_ms; bike := r.bike; streak := n;
    return next;
  end loop;
end $$;
grant execute on function public.tt_daily_board(text, text, text, int) to anon, authenticated;

-- a rider's own daily streak (also counts a run in progress: yesterday's streak carries until they ride today)
create or replace function public.tt_daily_streak(p_name text, p_key text) returns int
language plpgsql stable security definer set search_path = public as $$
declare k text := lower(trim(p_name)); d date := to_date(substr(p_key, 7), 'YYYYMMDD'); n int := 0;
begin
  if not exists (select 1 from tt_times where name_key = k and cond = p_key) then d := d - 1; end if;
  while n < 366 and exists (select 1 from tt_times where name_key = k and cond = 'daily-' || to_char(d, 'YYYYMMDD')) loop
    n := n + 1; d := d - 1;
  end loop;
  return n;
end $$;
grant execute on function public.tt_daily_streak(text, text) to anon, authenticated;
-- 12) Daily challenge league: who won each of the last few days, and a wins table.
--     A day's winner is the quickest full race time that day (lap-only entries don't count).
--     Today is still being ridden, so it shows who is leading and doesn't count as a win yet.
--     Safe to run more than once.
create index if not exists tt_times_cond_total on public.tt_times (cond, total_ms);

create or replace function public.tt_daily_league(p_days int default 7)
returns json
language plpgsql stable security definer set search_path = public as $$
declare
  n int := least(greatest(coalesce(p_days, 7), 1), 31);
  today text := 'daily-' || to_char((now() at time zone 'utc')::date, 'YYYYMMDD');
  since text := 'daily-' || to_char((now() at time zone 'utc')::date - (n - 1), 'YYYYMMDD');
  days json; tbl json;
begin
  -- one row per day, newest first: the day's track, its winner (or leader, today), their time, and how many rode it
  select coalesce(json_agg(x order by x.day desc), '[]'::json) into days from (
    select to_char(d, 'YYYY-MM-DD') as day,
           (('daily-' || to_char(d, 'YYYYMMDD')) = today) as today,
           w.track, w.name, w.total_ms,
           (select count(*) from tt_times c where c.cond = 'daily-' || to_char(d, 'YYYYMMDD')) as riders
    from generate_series((now() at time zone 'utc')::date - (n - 1), (now() at time zone 'utc')::date, interval '1 day') as g(d)
    left join lateral (
      select t.track, t.name, t.total_ms from tt_times t
      where t.cond = 'daily-' || to_char(g.d, 'YYYYMMDD') and t.total_ms < 3600000
      order by t.total_ms, t.updated_at limit 1
    ) w on true
  ) x;

  -- the wins table: every finished day's winner, counted all-time and over the window, plus days ridden in the window
  with winners as (
    select distinct on (t.cond) t.cond, t.name_key from tt_times t
    where t.cond like 'daily-%' and t.cond < today and t.total_ms < 3600000
    order by t.cond, t.total_ms, t.updated_at
  ), names as (
    select distinct on (t.name_key) t.name_key, t.name from tt_times t where t.cond like 'daily-%' order by t.name_key, t.updated_at desc
  ), rows as (
    select nm.name,
           (select count(*) from winners w where w.name_key = nm.name_key) as wins,
           (select count(*) from winners w where w.name_key = nm.name_key and w.cond >= since) as week_wins,
           (select count(distinct t.cond) from tt_times t where t.name_key = nm.name_key and t.cond >= since and t.cond like 'daily-%') as played
    from names nm
  )
  select coalesce(json_agg(r order by r.week_wins desc, r.wins desc, r.played desc, r.name), '[]'::json) into tbl
  from (select * from rows where played > 0 or wins > 0 order by week_wins desc, wins desc, played desc limit 25) r;

  return json_build_object('days', days, 'table', tbl);
end $$;
grant execute on function public.tt_daily_league(int) to anon, authenticated;
-- 13) The three night rides use the same courses as their daytime twins (same length and laps), so online times can be saved for them.
insert into public.tt_tracks (id, length_m, laps)
select t.id || '-night', t.length_m, t.laps from public.tt_tracks t where t.id in ('kingsmoor', 'forest', 'sahara')
on conflict (id) do nothing;
