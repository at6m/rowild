-- One-off manual SQL. Do NOT add to supabase/migrations and do NOT run via supabase db push.
--
-- Part 1: reroll the weekly race leaderboards for completed races 2 and 3 from the
--         settled game history, using the same points and prize rules as
--         public.apply_rorisk_wager() and public.ensure_rorisk_race().
-- Part 2: extend the active race by exactly 7 days.
--
-- Run by hand in the Supabase SQL editor.
-- To reroll only one race, change the id list in step 1 to (2) or (3).

begin;

-- ---------------------------------------------------------------- Part 1
create temporary table _reroll_races as
select id, starts_at, ends_at, prize_pool
from public.rorisk_races
where id in (2, 3)
  and status = 'completed';

create temporary table _reroll_events as
-- battles: every real player in a completed battle
select r.id as race_id,
       nullif(p->>'user_uuid', '')::uuid as user_uuid,
       b.currency,
       coalesce((p->>'wager_amount')::bigint, 0) as wager,
       coalesce(b.completed_at, b.updated_at) as ts
from public.rorisk_battles b
join _reroll_races r
  on coalesce(b.completed_at, b.updated_at) >= r.starts_at
 and coalesce(b.completed_at, b.updated_at) <  r.ends_at
cross join lateral jsonb_array_elements(coalesce(b.players, '[]'::jsonb)) p
where b.state = 'completed'
  and not coalesce((p->>'is_bot')::boolean, false)

union all
-- blackjack
select r.id, g.user_uuid, g.currency, g.wager_amount,
       coalesce(g.completed_at, g.updated_at)
from public.rorisk_blackjack_games g
join _reroll_races r
  on coalesce(g.completed_at, g.updated_at) >= r.starts_at
 and coalesce(g.completed_at, g.updated_at) <  r.ends_at
where g.state = 'completed'

union all
-- cases
select r.id, c.user_uuid, c.currency, c.wager_amount,
       coalesce(c.completed_at, c.created_at)
from public.rorisk_case_openings c
join _reroll_races r
  on coalesce(c.completed_at, c.created_at) >= r.starts_at
 and coalesce(c.completed_at, c.created_at) <  r.ends_at
where c.status = 'completed'

union all
-- coinflip: creator and opponent both get points
select r.id, c.creator_uuid, c.currency, c.amount,
       coalesce(c.completed_at, c.updated_at)
from public.rorisk_coinflip_games c
join _reroll_races r
  on coalesce(c.completed_at, c.updated_at) >= r.starts_at
 and coalesce(c.completed_at, c.updated_at) <  r.ends_at
where c.state = 'completed'

union all
select r.id, c.opponent_uuid, c.currency, c.amount,
       coalesce(c.completed_at, c.updated_at)
from public.rorisk_coinflip_games c
join _reroll_races r
  on coalesce(c.completed_at, c.updated_at) >= r.starts_at
 and coalesce(c.completed_at, c.updated_at) <  r.ends_at
where c.state = 'completed'
  and c.opponent_uuid is not null

union all
-- dice (settled on insert)
select r.id, d.user_uuid, d.currency, d.bet_amount, d.created_at
from public.rorisk_dice_games d
join _reroll_races r
  on d.created_at >= r.starts_at
 and d.created_at <  r.ends_at

union all
-- mines
select r.id, m.user_uuid, m.currency, m.bet_amount,
       coalesce(m.completed_at, m.updated_at)
from public.rorisk_mines_games m
join _reroll_races r
  on coalesce(m.completed_at, m.updated_at) >= r.starts_at
 and coalesce(m.completed_at, m.updated_at) <  r.ends_at
where m.state = 'completed'

union all
-- roulette: one row per bet in the bets array
select r.id,
       nullif(bt->>'user_uuid', '')::uuid,
       case when bt->>'currency' = 'coins' then 'coins' else 'rocoins' end,
       coalesce((bt->>'amount')::bigint, 0),
       coalesce(g.completed_at, g.updated_at)
from public.rorisk_roulette_games g
join _reroll_races r
  on coalesce(g.completed_at, g.updated_at) >= r.starts_at
 and coalesce(g.completed_at, g.updated_at) <  r.ends_at
cross join lateral jsonb_array_elements(coalesce(g.bets, '[]'::jsonb)) bt
where g.state = 'COMPLETE'

union all
-- upgrader (settled on insert)
select r.id, u.user_uuid, u.currency, u.bet_amount, u.created_at
from public.rorisk_upgrader_games u
join _reroll_races r
  on u.created_at >= r.starts_at
 and u.created_at <  r.ends_at;

create temporary table _reroll_points as
select e.race_id,
       e.user_uuid,
       sum(greatest(1, floor((case when e.currency = 'coins' then e.wager * 5 else e.wager end)::numeric / 1000)))::bigint as points,
       max(e.ts) as last_event_at
from _reroll_events e
join public.rorisk_users us on us.uuid = e.user_uuid
where e.user_uuid is not null
  and e.wager > 0
group by e.race_id, e.user_uuid;

-- remove the old, unclaimed entries for these races (claimed entries stay)
delete from public.rorisk_race_entries e
using _reroll_races r
where e.race_id = r.id
  and e.claimed = false;

-- insert the rebuilt entries
insert into public.rorisk_race_entries (race_id, user_uuid, points, prize, claimed, updated_at)
select p.race_id, p.user_uuid, p.points, 0, false, p.last_event_at
from _reroll_points p
where not exists (
  select 1
  from public.rorisk_race_entries e
  where e.race_id = p.race_id
    and e.user_uuid = p.user_uuid
);

-- prizes: same split as ensure_rorisk_race() (50 / 30 / 20 percent to top 3)
with ranked as (
  select e.race_id,
         e.user_uuid,
         row_number() over (
           partition by e.race_id
           order by e.points desc, e.updated_at asc, e.user_uuid
         ) as place
  from public.rorisk_race_entries e
  join _reroll_races r on r.id = e.race_id
  where e.points > 0
)
update public.rorisk_race_entries e
set prize = case
      when e.claimed then e.prize
      when ranked.place = 1 then floor(r.prize_pool * 0.5)::bigint
      when ranked.place = 2 then floor(r.prize_pool * 0.3)::bigint
      when ranked.place = 3 then floor(r.prize_pool * 0.2)::bigint
      else 0
    end
from ranked
join _reroll_races r on r.id = ranked.race_id
where e.race_id = ranked.race_id
  and e.user_uuid = ranked.user_uuid;

drop table _reroll_points;
drop table _reroll_events;
drop table _reroll_races;

-- ---------------------------------------------------------------- Part 2
-- Extend the race that is active right now by exactly 7 days.
-- Same one-off as supabase/migrations/20261115000000_extend_current_race_by_one_week.sql.
-- Future races stay 14 days (ensure_rorisk_race is not changed).
update public.rorisk_races
set ends_at = ends_at + interval '7 days'
where status = 'active'
  and ends_at > now();

commit;
