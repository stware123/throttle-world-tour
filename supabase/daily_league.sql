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
