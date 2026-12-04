-- ============================================================
-- SHZB Community — migration 013: celebration pop-ups
-- Run this once in the Supabase dashboard: SQL Editor -> New query -> paste -> Run
-- Run AFTER migrations 006, 010 and 011.
--
-- 1. When a club post is approved, every current leader of that club gets a
--    "congratulations, +N points" pop-up the next time they open the site.
-- 2. "Most Active Club of the Month": the first time anyone opens the site in
--    a new month, the previous month's top club(s) on the leaderboard are
--    decided, and their leaders and members get a congratulations pop-up
--    (and a normal notification). Ties share the title; a month where no
--    club scored any points has no winner.
-- 3. When an admin approves a student's club request, the new leader (and
--    the student who requested it, if different) gets a pop-up.
-- 4. When a leader accepts a student's application, that student gets a
--    "welcome to the club" pop-up.
--
-- Pop-ups live in their own table (celebrations) so they don't clutter the
-- notification list. Each one is shown once per person.
-- ============================================================

begin;

-- ---------- tables ----------

create table if not exists public.celebrations (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  kind text not null check (kind in ('post_points', 'club_of_month', 'club_approved', 'member_joined')),
  club_id uuid references public.clubs(id) on delete cascade,
  ref_key text not null,                 -- post / club / application id, or 'YYYY-MM' for monthly awards
  title text not null,
  body text not null default '',
  points integer not null default 0,
  data jsonb not null default '{}'::jsonb,
  seen_at timestamptz,
  created_at timestamptz not null default now(),
  unique (user_id, kind, ref_key)
);
create index if not exists celebrations_user_unseen_idx
  on public.celebrations (user_id, created_at) where seen_at is null;

-- one row per month once that month has been decided (even with no winner)
create table if not exists public.monthly_award_runs (
  month date primary key,                -- first day of the month
  decided_at timestamptz not null default now()
);

create table if not exists public.monthly_awards (
  month date not null references public.monthly_award_runs(month) on delete cascade,
  club_id uuid not null references public.clubs(id) on delete cascade,
  score integer not null,
  primary key (month, club_id)
);

alter table public.celebrations enable row level security;
alter table public.monthly_award_runs enable row level security;
alter table public.monthly_awards enable row level security;

drop policy if exists "celebrations_select_own" on public.celebrations;
create policy "celebrations_select_own" on public.celebrations
  for select using (user_id = auth.uid());

drop policy if exists "monthly_awards_select_all" on public.monthly_awards;
create policy "monthly_awards_select_all" on public.monthly_awards
  for select using (auth.uid() is not null);

-- ---------- scores for any date range (same rules as club_leaderboard) ----------

create or replace function public.club_scores_between(p_from date, p_to date)
returns table (club_id uuid, name text, score integer)
language sql
stable
security definer
set search_path = public
as $$
  with stats as (
    select
      c.id, c.name,
      (select count(*) from public.club_posts p
        where p.club_id = c.id and p.kind = 'event' and p.status = 'approved'
          and p.event_date < public.school_today()
          and p.event_date between p_from and p_to)::int as events_count,
      (select count(*) from public.club_posts p
        where p.club_id = c.id and p.kind in ('announcement', 'event', 'event_result') and p.status = 'approved'
          and (p.published_at at time zone 'Asia/Ulaanbaatar')::date between p_from and p_to)::int as posts_count,
      (select count(*) from public.club_achievements a
        where a.club_id = c.id and a.status = 'approved'
          and a.achieved_on between p_from and p_to)::int as achievements_count
    from public.clubs c
    where c.status = 'approved'
  )
  select id, name, events_count * 3 + posts_count + achievements_count * 5
  from stats;
$$;

-- ---------- 1. post approved -> pop-up for the club's leaders ----------

create or replace function public.celebrate_post_approved()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_club public.clubs;
  v_points integer := 1;
  v_bonus integer := 0;
  v_what text;
  v_body text;
begin
  if new.status <> 'approved' then return new; end if;
  if tg_op = 'UPDATE' and old.status = 'approved' then return new; end if;

  select * into v_club from public.clubs where id = new.club_id;
  if not found then return new; end if;

  v_what := case new.kind
    when 'event' then 'event'
    when 'event_result' then 'event results'
    else 'announcement' end;

  if new.kind = 'event' then
    if new.event_date < public.school_today() then
      v_points := 4;  -- 1 for the post + 3 because the event already took place
    else
      v_bonus := 3;   -- earned once the event date has passed
    end if;
  end if;

  v_body := format('Your %s "%s" is now live on the site. That''s +%s %s for %s!',
    v_what, new.title, v_points, case when v_points = 1 then 'point' else 'points' end, v_club.name);
  if v_bonus > 0 then
    v_body := v_body || format(' Another +%s points arrive once the event takes place.', v_bonus);
  end if;

  insert into public.celebrations (user_id, kind, club_id, ref_key, title, body, points, data)
  select l.user_id, 'post_points', new.club_id, new.id::text,
         'Post approved!', v_body, v_points,
         jsonb_build_object('club_name', v_club.name, 'post_title', new.title,
                            'post_kind', new.kind, 'bonus_points', v_bonus)
  from public.club_leaders l
  where l.club_id = new.club_id and l.ended_at is null
  on conflict (user_id, kind, ref_key) do nothing;

  return new;
end;
$$;

drop trigger if exists club_posts_celebrate on public.club_posts;
create trigger club_posts_celebrate
  after insert or update of status on public.club_posts
  for each row execute function public.celebrate_post_approved();

-- ---------- 3. club request approved -> pop-up for its new leader / founder ----------

create or replace function public.celebrate_club_approved()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_leader uuid;
begin
  if new.status <> 'approved' or old.status <> 'pending' then return new; end if;
  v_leader := coalesce(new.proposed_leader_id, new.created_by);

  if v_leader is not null then
    insert into public.celebrations (user_id, kind, club_id, ref_key, title, body, data)
    values (v_leader, 'club_approved', new.id, new.id::text,
      'Your club is approved!',
      format('"%s" is now an official club and you are its leader. Open the Leader Dashboard to set up your recruitment form and start bringing in members!', new.name),
      jsonb_build_object('club_name', new.name, 'role', 'leader'))
    on conflict (user_id, kind, ref_key) do nothing;
  end if;

  if new.created_by is not null and new.created_by is distinct from v_leader then
    insert into public.celebrations (user_id, kind, club_id, ref_key, title, body, data)
    values (new.created_by, 'club_approved', new.id, new.id::text,
      'Your club is approved!',
      format('"%s" is now an official club. Thank you for starting it — %s will lead it.', new.name, public.person_name(v_leader)),
      jsonb_build_object('club_name', new.name, 'role', 'founder'))
    on conflict (user_id, kind, ref_key) do nothing;
  end if;

  return new;
end;
$$;

drop trigger if exists clubs_celebrate_approved on public.clubs;
create trigger clubs_celebrate_approved
  after update of status on public.clubs
  for each row execute function public.celebrate_club_approved();

-- ---------- 4. application accepted -> welcome pop-up for the new member ----------

create or replace function public.celebrate_member_joined()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_club public.clubs;
begin
  if new.status <> 'accepted' or old.status = 'accepted' then return new; end if;
  select * into v_club from public.clubs where id = new.club_id;
  if not found then return new; end if;

  insert into public.celebrations (user_id, kind, club_id, ref_key, title, body, data)
  values (new.user_id, 'member_joined', new.club_id, new.id::text,
    format('Welcome to %s!', v_club.name),
    format('Your application was accepted — you are now a member of %s. Get involved, join the events, and help your club climb the leaderboard!', v_club.name),
    jsonb_build_object('club_name', v_club.name))
  on conflict (user_id, kind, ref_key) do nothing;

  return new;
end;
$$;

drop trigger if exists applications_celebrate_accepted on public.applications;
create trigger applications_celebrate_accepted
  after update of status on public.applications
  for each row execute function public.celebrate_member_joined();

-- ---------- 2. most active club of last month ----------

-- Decides the previous month (school time zone) if it hasn't been decided yet.
-- Safe to call any number of times, from any number of visitors at once.
create or replace function public.ensure_monthly_award()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_this_month date := date_trunc('month', public.school_today())::date;
  v_month date := (v_this_month - interval '1 month')::date;
  v_month_end date := v_this_month - 1;
  v_label text := to_char(v_month, 'FMMonth YYYY');
  v_key text := to_char(v_month, 'YYYY-MM');
  v_top integer;
  v_inserted date;
  v_win record;
begin
  insert into public.monthly_award_runs (month) values (v_month)
  on conflict (month) do nothing
  returning month into v_inserted;
  if v_inserted is null then return; end if;  -- already decided

  select max(s.score) into v_top from public.club_scores_between(v_month, v_month_end) s;
  if coalesce(v_top, 0) <= 0 then return; end if;

  for v_win in
    select s.club_id, s.name, s.score from public.club_scores_between(v_month, v_month_end) s
    where s.score = v_top
  loop
    insert into public.monthly_awards (month, club_id, score) values (v_month, v_win.club_id, v_win.score);

    -- leaders
    insert into public.celebrations (user_id, kind, club_id, ref_key, title, body, points, data)
    select l.user_id, 'club_of_month', v_win.club_id, v_key,
           format('Most Active Club of %s!', to_char(v_month, 'FMMonth')),
           format('You led %s to the top of the leaderboard in %s with %s points. Amazing work — your hard work inspired the whole school!',
                  v_win.name, v_label, v_win.score),
           v_win.score,
           jsonb_build_object('club_name', v_win.name, 'month', v_month, 'role', 'leader')
    from public.club_leaders l
    where l.club_id = v_win.club_id and l.ended_at is null
    on conflict (user_id, kind, ref_key) do nothing;

    -- members (leaders already got theirs above)
    insert into public.celebrations (user_id, kind, club_id, ref_key, title, body, points, data)
    select m.user_id, 'club_of_month', v_win.club_id, v_key,
           format('Most Active Club of %s!', to_char(v_month, 'FMMonth')),
           format('Your club %s was the most active club in %s with %s points. Congratulations — you helped make it happen!',
                  v_win.name, v_label, v_win.score),
           v_win.score,
           jsonb_build_object('club_name', v_win.name, 'month', v_month, 'role', 'member')
    from public.club_members m
    where m.club_id = v_win.club_id and m.status = 'approved'
    on conflict (user_id, kind, ref_key) do nothing;

    perform public.notify_club_leaders(v_win.club_id,
      format('%s is the Most Active Club of %s', v_win.name, v_label),
      format('Your club finished first on the leaderboard with %s points. Congratulations!', v_win.score),
      '#/club/' || v_win.club_id);
    perform public.notify_club_members(v_win.club_id,
      format('%s is the Most Active Club of %s', v_win.name, v_label),
      format('Your club finished first on the leaderboard with %s points. Congratulations!', v_win.score),
      '#/club/' || v_win.club_id);
  end loop;
end;
$$;

-- ---------- client RPCs ----------

-- Called when someone opens the site: decides last month if needed, then
-- returns this person's pop-ups that haven't been shown yet (last 45 days).
create or replace function public.get_my_celebrations()
returns setof public.celebrations
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then return; end if;
  perform public.ensure_monthly_award();
  return query
    select * from public.celebrations
    where user_id = auth.uid() and seen_at is null
      and created_at > now() - interval '45 days'
    order by created_at;
end;
$$;

create or replace function public.mark_celebrations_seen(p_ids uuid[])
returns void
language sql
security definer
set search_path = public
as $$
  update public.celebrations set seen_at = now()
  where user_id = auth.uid() and seen_at is null and id = any(p_ids);
$$;

revoke execute on function public.club_scores_between(date, date) from public, anon, authenticated;
revoke execute on function public.celebrate_post_approved() from public, anon, authenticated;
revoke execute on function public.ensure_monthly_award() from public, anon, authenticated;
revoke execute on function public.celebrate_club_approved() from public, anon, authenticated;
revoke execute on function public.celebrate_member_joined() from public, anon, authenticated;
revoke execute on function public.get_my_celebrations() from public, anon;
revoke execute on function public.mark_celebrations_seen(uuid[]) from public, anon;
grant execute on function public.get_my_celebrations() to authenticated;
grant execute on function public.mark_celebrations_seen(uuid[]) to authenticated;

commit;
