-- ============================================================
-- SHZB Community — migration 014: "Best Event of the Month" vote
-- Run this once in the Supabase dashboard: SQL Editor -> New query -> paste -> Run
-- Run AFTER migration_013_celebrations.sql.
--
-- * During the last 7 days of each month (school time zone), every signed-in
--   user can vote for one event: any approved club event dated that month
--   that has already taken place. People can change their vote until voting
--   closes. Vote counts stay hidden until the month is over.
-- * The first time anyone opens the site in a new month, last month is
--   decided: the event(s) with the most votes win (ties share the title).
--   Leaders and members of the winning club get a pop-up.
-- * Admins get one notification with last month's results (Most Active Club
--   and Best Event) so they can post an announcement; the admin
--   Announcements page offers a pre-filled draft.
-- ============================================================

begin;

-- ---------- celebrations: new kind ----------

alter table public.celebrations drop constraint if exists celebrations_kind_check;
alter table public.celebrations add constraint celebrations_kind_check
  check (kind in ('post_points', 'club_of_month', 'club_approved', 'member_joined', 'event_of_month'));

-- ---------- tables ----------

create table if not exists public.event_votes (
  month date not null,                   -- first day of the month being voted on
  user_id uuid not null references public.profiles(id) on delete cascade,
  post_id uuid not null references public.club_posts(id) on delete cascade,
  voted_at timestamptz not null default now(),
  primary key (month, user_id)
);
create index if not exists event_votes_post_idx on public.event_votes (month, post_id);

-- each step of deciding a month runs exactly once
create table if not exists public.monthly_award_steps (
  month date not null,
  step text not null,
  done_at timestamptz not null default now(),
  primary key (month, step)
);

create table if not exists public.monthly_event_awards (
  month date not null,
  post_id uuid not null references public.club_posts(id) on delete cascade,
  club_id uuid not null references public.clubs(id) on delete cascade,
  title text not null,
  votes integer not null,
  primary key (month, post_id)
);

alter table public.event_votes enable row level security;
alter table public.monthly_award_steps enable row level security;
alter table public.monthly_event_awards enable row level security;

drop policy if exists "event_votes_select_own" on public.event_votes;
create policy "event_votes_select_own" on public.event_votes
  for select using (user_id = auth.uid());

drop policy if exists "monthly_event_awards_select_all" on public.monthly_event_awards;
create policy "monthly_event_awards_select_all" on public.monthly_event_awards
  for select using (auth.uid() is not null);

-- ---------- voting ----------

-- the current month's voting window
create or replace function public.event_vote_window(
  out month date, out opens_on date, out closes_on date, out is_open boolean)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_today date := public.school_today();
begin
  month := date_trunc('month', v_today)::date;
  closes_on := (month + interval '1 month')::date - 1;
  opens_on := closes_on - 6;
  is_open := v_today >= opens_on;
end;
$$;

-- What the homepage needs: the window, my vote, and (while open) the events.
create or replace function public.get_event_vote_state()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  w record;
  v_my uuid;
  v_candidates jsonb := '[]'::jsonb;
begin
  if auth.uid() is null then return null; end if;
  select * into w from public.event_vote_window();
  select post_id into v_my from public.event_votes where month = w.month and user_id = auth.uid();

  if w.is_open then
    select coalesce(jsonb_agg(jsonb_build_object(
             'post_id', p.id, 'title', p.title, 'event_date', p.event_date,
             'cover_url', p.cover_url, 'club_id', c.id, 'club_name', c.name,
             'club_category', c.category, 'club_logo_url', c.logo_url)
           order by p.event_date desc, p.title), '[]'::jsonb)
      into v_candidates
    from public.club_posts p
    join public.clubs c on c.id = p.club_id
    where p.kind = 'event' and p.status = 'approved' and c.status = 'approved'
      and p.event_date between w.month and public.school_today();
  end if;

  return jsonb_build_object(
    'month', w.month, 'opens_on', w.opens_on, 'closes_on', w.closes_on,
    'is_open', w.is_open, 'my_vote', v_my, 'candidates', v_candidates);
end;
$$;

create or replace function public.cast_event_vote(p_post uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_me public.profiles;
  w record;
begin
  v_me := public.require_active_profile();
  select * into w from public.event_vote_window();
  if not w.is_open then
    raise exception 'Voting for the best event opens on %.', to_char(w.opens_on, 'FMMonth FMDD');
  end if;
  if not exists (
    select 1 from public.club_posts p join public.clubs c on c.id = p.club_id
    where p.id = p_post and p.kind = 'event' and p.status = 'approved' and c.status = 'approved'
      and p.event_date between w.month and public.school_today()
  ) then
    raise exception 'You can only vote for an event that took place this month.';
  end if;

  insert into public.event_votes (month, user_id, post_id)
  values (w.month, v_me.id, p_post)
  on conflict (month, user_id) do update set post_id = excluded.post_id, voted_at = now();
end;
$$;

-- ---------- deciding last month (replaces the 013 version) ----------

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
  v_mon text := to_char(v_month, 'FMMonth');
  v_key text := to_char(v_month, 'YYYY-MM');
  v_top integer;
  v_inserted date;
  v_step text;
  v_win record;
  v_clubs text;
  v_events text;
  v_body text;
begin
  -- ===== 1. Most Active Club =====
  insert into public.monthly_award_runs (month) values (v_month)
  on conflict (month) do nothing
  returning month into v_inserted;

  if v_inserted is not null then
    select max(s.score) into v_top from public.club_scores_between(v_month, v_month_end) s;
    if coalesce(v_top, 0) > 0 then
      for v_win in
        select s.club_id, s.name, s.score from public.club_scores_between(v_month, v_month_end) s
        where s.score = v_top
      loop
        insert into public.monthly_awards (month, club_id, score) values (v_month, v_win.club_id, v_win.score);

        insert into public.celebrations (user_id, kind, club_id, ref_key, title, body, points, data)
        select l.user_id, 'club_of_month', v_win.club_id, v_key,
               format('Most Active Club of %s!', v_mon),
               format('You led %s to the top of the leaderboard in %s with %s points. Amazing work — your hard work inspired the whole school!',
                      v_win.name, v_label, v_win.score),
               v_win.score,
               jsonb_build_object('club_name', v_win.name, 'month', v_month, 'role', 'leader')
        from public.club_leaders l
        where l.club_id = v_win.club_id and l.ended_at is null
        on conflict (user_id, kind, ref_key) do nothing;

        insert into public.celebrations (user_id, kind, club_id, ref_key, title, body, points, data)
        select m.user_id, 'club_of_month', v_win.club_id, v_key,
               format('Most Active Club of %s!', v_mon),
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
    end if;
  end if;

  -- ===== 2. Best Event (by votes) =====
  insert into public.monthly_award_steps (month, step) values (v_month, 'best_event')
  on conflict do nothing
  returning step into v_step;

  if v_step is not null then
    with tally as (
      select v.post_id, count(*)::int as votes
      from public.event_votes v
      join public.club_posts p on p.id = v.post_id and p.status = 'approved'
      join public.clubs c on c.id = p.club_id and c.status = 'approved'
      where v.month = v_month
      group by v.post_id
    )
    select max(votes) into v_top from tally;

    if coalesce(v_top, 0) > 0 then
      for v_win in
        select p.id as post_id, p.title, c.id as club_id, c.name as club_name, t.votes
        from (
          select v.post_id, count(*)::int as votes
          from public.event_votes v
          where v.month = v_month
          group by v.post_id
        ) t
        join public.club_posts p on p.id = t.post_id and p.status = 'approved'
        join public.clubs c on c.id = p.club_id and c.status = 'approved'
        where t.votes = v_top
      loop
        insert into public.monthly_event_awards (month, post_id, club_id, title, votes)
        values (v_month, v_win.post_id, v_win.club_id, v_win.title, v_win.votes);

        insert into public.celebrations (user_id, kind, club_id, ref_key, title, body, points, data)
        select l.user_id, 'event_of_month', v_win.club_id, v_key || ':' || v_win.post_id,
               format('Best Event of %s!', v_mon),
               format('"%s" was voted the best event of %s by the school community with %s %s. Fantastic job organising it — everyone noticed!',
                      v_win.title, v_label, v_win.votes, case when v_win.votes = 1 then 'vote' else 'votes' end),
               v_win.votes,
               jsonb_build_object('club_name', v_win.club_name, 'post_title', v_win.title,
                                  'month', v_month, 'role', 'leader')
        from public.club_leaders l
        where l.club_id = v_win.club_id and l.ended_at is null
        on conflict (user_id, kind, ref_key) do nothing;

        insert into public.celebrations (user_id, kind, club_id, ref_key, title, body, points, data)
        select m.user_id, 'event_of_month', v_win.club_id, v_key || ':' || v_win.post_id,
               format('Best Event of %s!', v_mon),
               format('Your club''s event "%s" was voted the best event of %s with %s %s. Congratulations — you helped make it happen!',
                      v_win.title, v_label, v_win.votes, case when v_win.votes = 1 then 'vote' else 'votes' end),
               v_win.votes,
               jsonb_build_object('club_name', v_win.club_name, 'post_title', v_win.title,
                                  'month', v_month, 'role', 'member')
        from public.club_members m
        where m.club_id = v_win.club_id and m.status = 'approved'
        on conflict (user_id, kind, ref_key) do nothing;

        perform public.notify_club_leaders(v_win.club_id,
          format('"%s" is the Best Event of %s', v_win.title, v_label),
          format('The school voted your event the best of the month (%s %s). Congratulations!', v_win.votes, case when v_win.votes = 1 then 'vote' else 'votes' end),
          '#/club/' || v_win.club_id || '/history');
        perform public.notify_club_members(v_win.club_id,
          format('"%s" is the Best Event of %s', v_win.title, v_label),
          format('The school voted your club''s event the best of the month (%s %s). Congratulations!', v_win.votes, case when v_win.votes = 1 then 'vote' else 'votes' end),
          '#/club/' || v_win.club_id || '/history');
      end loop;
    end if;
  end if;

  -- ===== 3. Tell the admins, so they can announce the winners =====
  insert into public.monthly_award_steps (month, step) values (v_month, 'admin_notice')
  on conflict do nothing
  returning step into v_step;

  if v_step is not null then
    select string_agg(format('%s (%s points)', c.name, a.score), ', ' order by c.name)
      into v_clubs
    from public.monthly_awards a join public.clubs c on c.id = a.club_id
    where a.month = v_month;

    select string_agg(format('"%s" by %s (%s %s)', e.title, c.name, e.votes,
                              case when e.votes = 1 then 'vote' else 'votes' end), ', ' order by e.title)
      into v_events
    from public.monthly_event_awards e join public.clubs c on c.id = e.club_id
    where e.month = v_month;

    if v_clubs is not null or v_events is not null then
      v_body := format('Most Active Club: %s. Best Event: %s. Post an announcement to congratulate them!',
        coalesce(v_clubs, 'none'), coalesce(v_events, 'no votes this month'));
      perform public.notify_admins(format('%s winners are in', v_label), v_body, '/admin.html#announcements');
    end if;
  end if;
end;
$$;

-- Last month's winners (for the homepage and the admin announcement draft).
create or replace function public.get_monthly_results()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_month date := (date_trunc('month', public.school_today()) - interval '1 month')::date;
begin
  if auth.uid() is null then return null; end if;
  perform public.ensure_monthly_award();
  return jsonb_build_object(
    'month', v_month,
    'clubs', coalesce((
      select jsonb_agg(jsonb_build_object('club_id', c.id, 'name', c.name, 'category', c.category,
                                          'logo_url', c.logo_url, 'score', a.score) order by c.name)
      from public.monthly_awards a join public.clubs c on c.id = a.club_id
      where a.month = v_month), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(jsonb_build_object('post_id', e.post_id, 'title', e.title, 'votes', e.votes,
                                          'club_id', c.id, 'club_name', c.name,
                                          'cover_url', p.cover_url) order by e.title)
      from public.monthly_event_awards e
      join public.clubs c on c.id = e.club_id
      left join public.club_posts p on p.id = e.post_id
      where e.month = v_month), '[]'::jsonb));
end;
$$;

revoke execute on function public.event_vote_window() from public, anon, authenticated;
revoke execute on function public.ensure_monthly_award() from public, anon, authenticated;
revoke execute on function public.get_event_vote_state() from public, anon;
revoke execute on function public.cast_event_vote(uuid) from public, anon;
revoke execute on function public.get_monthly_results() from public, anon;
grant execute on function public.get_event_vote_state() to authenticated;
grant execute on function public.cast_event_vote(uuid) to authenticated;
grant execute on function public.get_monthly_results() to authenticated;

commit;
