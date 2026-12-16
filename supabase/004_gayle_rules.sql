-- Gayle's VP rules (Dec 2026): Member of the Month is a raffle.
-- Each week a member earns 1 entry for each of these that happened:
--   attended own chapter, visited another chapter, attended a TNT social,
--   subbed at another chapter, had 1+ outside meeting, corporate training/workshop,
--   had a visitor attend, sponsored a new member, 60-second winner.
-- Referrals and outside-meeting counts are still tracked for the chapter board (4 outside meetings required monthly).
-- Adds: socials and subbing-elsewhere fields, monthly chapter goals, and a recorded raffle draw.
-- Safe to run on the live database: existing attendance is kept.

alter table public.entries add column if not exists social int not null default 0 check (social >= 0);
alter table public.entries add column if not exists subbed_other int not null default 0 check (subbed_other >= 0);

create table if not exists public.chapter_goals (
  chapter_id uuid not null references public.chapters(id) on delete cascade,
  month date not null,
  referrals int not null default 0,
  new_members int not null default 0,
  outside_meetings int not null default 0,
  visitors int not null default 0,
  primary key (chapter_id, month)
);

create table if not exists public.month_winners (
  chapter_id uuid not null references public.chapters(id) on delete cascade,
  month date not null,
  member_id uuid references public.members(id) on delete set null,
  member_name text not null,
  entries int not null,
  total_entries int not null,
  drawn_at timestamptz not null default now(),
  primary key (chapter_id, month)
);

alter table public.chapter_goals enable row level security;
alter table public.month_winners enable row level security;
revoke all on public.chapter_goals, public.month_winners from anon, authenticated;

delete from public.settings where key like 'pts_%';
insert into public.settings (key, value, label) values
  ('outside_meetings_required', 4, 'Outside meetings required each month')
on conflict (key) do nothing;

-- get_meeting / save_meeting now carry social and subbed_other
create or replace function public.get_meeting(p_slug text, p_pin text, p_date date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid; v_mt public.meetings;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then
    return jsonb_build_object('error', 'Wrong chapter code or PIN.');
  end if;
  select * into v_mt from public.meetings where chapter_id = v_ch and meeting_date = p_date;
  if v_mt.id is null then
    return jsonb_build_object('exists', false, 'winner', null, 'entries', '[]'::jsonb);
  end if;
  return jsonb_build_object(
    'exists', true,
    'winner', v_mt.sixty_sec_winner,
    'updated_at', v_mt.updated_at,
    'entries', coalesce((
      select jsonb_agg(jsonb_build_object(
        'member_id', e.member_id, 'status', e.status, 'sub_name', e.sub_name,
        'outside_meetings', e.outside_meetings, 'cross_networked', e.cross_networked,
        'visitors', e.visitors, 'sponsored', e.sponsored,
        'training', e.training, 'referrals', e.referrals,
        'social', e.social, 'subbed_other', e.subbed_other))
      from public.entries e where e.meeting_id = v_mt.id), '[]'::jsonb)
  );
end $$;

create or replace function public.save_meeting(p_slug text, p_pin text, p_date date, p_winner uuid, p_entries jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid; v_mt uuid; v_bad int;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then
    return jsonb_build_object('error', 'Wrong chapter code or PIN.');
  end if;
  if p_date is null or p_date > current_date + 1 then
    return jsonb_build_object('error', 'That meeting date is in the future.');
  end if;

  select count(*) into v_bad
  from jsonb_array_elements(coalesce(p_entries, '[]'::jsonb)) x
  where not exists (select 1 from public.members m
                    where m.id = (x->>'member_id')::uuid and m.chapter_id = v_ch);
  if v_bad > 0 or (p_winner is not null and not exists (
      select 1 from public.members where id = p_winner and chapter_id = v_ch)) then
    return jsonb_build_object('error', 'A member on this list is not in this chapter. Refresh and try again.');
  end if;

  insert into public.meetings (chapter_id, meeting_date, sixty_sec_winner)
  values (v_ch, p_date, p_winner)
  on conflict (chapter_id, meeting_date)
  do update set sixty_sec_winner = excluded.sixty_sec_winner, updated_at = now()
  returning id into v_mt;

  delete from public.entries e
  where e.meeting_id = v_mt
    and e.member_id not in (
      select (x->>'member_id')::uuid from jsonb_array_elements(coalesce(p_entries, '[]'::jsonb)) x);

  insert into public.entries (meeting_id, member_id, status, sub_name, outside_meetings,
                              cross_networked, visitors, sponsored, training, referrals, social, subbed_other)
  select v_mt, (x->>'member_id')::uuid, x->>'status', nullif(trim(x->>'sub_name'), ''),
         coalesce((x->>'outside_meetings')::int, 0), coalesce((x->>'cross_networked')::int, 0),
         coalesce((x->>'visitors')::int, 0), coalesce((x->>'sponsored')::int, 0),
         coalesce((x->>'training')::int, 0), coalesce((x->>'referrals')::int, 0),
         coalesce((x->>'social')::int, 0), coalesce((x->>'subbed_other')::int, 0)
  from jsonb_array_elements(coalesce(p_entries, '[]'::jsonb)) x
  on conflict (meeting_id, member_id) do update set
    status = excluded.status, sub_name = excluded.sub_name,
    outside_meetings = excluded.outside_meetings, cross_networked = excluded.cross_networked,
    visitors = excluded.visitors, sponsored = excluded.sponsored,
    training = excluded.training, referrals = excluded.referrals,
    social = excluded.social, subbed_other = excluded.subbed_other;

  return jsonb_build_object('ok', true, 'saved', jsonb_array_length(coalesce(p_entries, '[]'::jsonb)));
end $$;

-- Month summary: raffle entries per member, board totals vs goals, the recorded winner.
create or replace function public._month_summary(p_chapter uuid, p_month date)
returns jsonb language sql stable security definer set search_path = public as $$
  with bounds as (
    select date_trunc('month', p_month)::date as s,
           (date_trunc('month', p_month) + interval '1 month')::date as e
  ),
  mts as (
    select mt.* from public.meetings mt, bounds b
    where mt.chapter_id = p_chapter and mt.meeting_date >= b.s and mt.meeting_date < b.e
  ),
  per_week as (
    select e.member_id,
      (case when e.status = 'present' then 1 else 0 end)
      + (case when e.cross_networked > 0 then 1 else 0 end)
      + (case when e.social > 0 then 1 else 0 end)
      + (case when e.subbed_other > 0 then 1 else 0 end)
      + (case when e.outside_meetings > 0 then 1 else 0 end)
      + (case when e.training > 0 then 1 else 0 end)
      + (case when e.visitors > 0 then 1 else 0 end)
      + (case when e.sponsored > 0 then 1 else 0 end) as n
    from public.entries e where e.meeting_id in (select id from mts)
  ),
  agg as (
    select m.id, m.name, m.company,
      count(e.member_id) filter (where e.status = 'present') as present,
      count(e.member_id) filter (where e.status = 'sub') as subs,
      count(e.member_id) filter (where e.status = 'excused') as excused,
      count(e.member_id) filter (where e.status = 'absent') as absent,
      coalesce(sum(e.outside_meetings), 0) as outside_meetings,
      coalesce(sum(e.cross_networked), 0) as cross_networked,
      coalesce(sum(e.social), 0) as social,
      coalesce(sum(e.subbed_other), 0) as subbed_other,
      coalesce(sum(e.visitors), 0) as visitors,
      coalesce(sum(e.sponsored), 0) as sponsored,
      coalesce(sum(e.training), 0) as training,
      coalesce(sum(e.referrals), 0) as referrals,
      (select count(*) from mts where mts.sixty_sec_winner = m.id) as sixty_sec_wins,
      (select coalesce(sum(n), 0) from per_week w where w.member_id = m.id) as base_entries
    from public.members m
    left join public.entries e on e.member_id = m.id and e.meeting_id in (select id from mts)
    where m.chapter_id = p_chapter and m.active
    group by m.id, m.name, m.company
  ),
  scored as (
    select a.*, (a.base_entries + a.sixty_sec_wins)::int as points from agg a
  )
  select jsonb_build_object(
    'month', (select s from bounds),
    'meetings', (select coalesce(jsonb_agg(jsonb_build_object(
        'date', mts.meeting_date,
        'winner', (select name from public.members where id = mts.sixty_sec_winner))
        order by mts.meeting_date), '[]'::jsonb) from mts),
    'members', coalesce((select jsonb_agg(to_jsonb(s) - 'base_entries' order by s.points desc, s.name) from scored s), '[]'::jsonb),
    'board', jsonb_build_object(
      'referrals', (select coalesce(sum(referrals), 0) from agg),
      'outside_meetings', (select coalesce(sum(outside_meetings), 0) from agg),
      'visitors', (select coalesce(sum(visitors), 0) from agg),
      'new_members', (select count(*) from public.members m, bounds b
                      where m.chapter_id = p_chapter and m.created_at >= b.s and m.created_at < b.e
                        and m.created_at > (select min(created_at) from public.members where chapter_id = p_chapter) + interval '1 day')),
    'goals', (select to_jsonb(g) - 'chapter_id' - 'month' from public.chapter_goals g, bounds b
              where g.chapter_id = p_chapter and g.month = b.s),
    'drawn', (select jsonb_build_object('name', w.member_name, 'entries', w.entries, 'total', w.total_entries, 'drawn_at', w.drawn_at)
              from public.month_winners w, bounds b where w.chapter_id = p_chapter and w.month = b.s),
    'flags', public._flags(p_chapter),
    'settings', public._settings_json()
  );
$$;
revoke execute on function public._month_summary(uuid, date) from public, anon, authenticated;

create or replace function public.set_goals(p_slug text, p_pin text, p_month date,
  p_referrals int, p_new_members int, p_outside_meetings int, p_visitors int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then
    return jsonb_build_object('error', 'Wrong chapter code or PIN.');
  end if;
  insert into public.chapter_goals (chapter_id, month, referrals, new_members, outside_meetings, visitors)
  values (v_ch, date_trunc('month', p_month)::date, greatest(coalesce(p_referrals, 0), 0), greatest(coalesce(p_new_members, 0), 0),
          greatest(coalesce(p_outside_meetings, 0), 0), greatest(coalesce(p_visitors, 0), 0))
  on conflict (chapter_id, month) do update set
    referrals = excluded.referrals, new_members = excluded.new_members,
    outside_meetings = excluded.outside_meetings, visitors = excluded.visitors;
  return jsonb_build_object('ok', true);
end $$;

-- The raffle: one weighted random draw per chapter per month, recorded so it can't be quietly redrawn.
create or replace function public.draw_member_of_month(p_slug text, p_pin text, p_month date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid; v_month date := date_trunc('month', p_month)::date; v_sum jsonb;
  v_total int; v_pick int; v_run int := 0; r jsonb; v_existing public.month_winners;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then
    return jsonb_build_object('error', 'Wrong chapter code or PIN.');
  end if;
  select * into v_existing from public.month_winners where chapter_id = v_ch and month = v_month;
  if v_existing.chapter_id is not null then
    return jsonb_build_object('error', 'Member of the Month for this month was already drawn: ' || v_existing.member_name || '.');
  end if;
  v_sum := public._month_summary(v_ch, v_month);
  select coalesce(sum((x->>'points')::int), 0) into v_total from jsonb_array_elements(v_sum->'members') x;
  if v_total = 0 then
    return jsonb_build_object('error', 'No one has any entries this month yet.');
  end if;
  v_pick := 1 + floor(random() * v_total)::int;
  for r in select x from jsonb_array_elements(v_sum->'members') x loop
    v_run := v_run + (r->>'points')::int;
    if v_run >= v_pick then
      insert into public.month_winners (chapter_id, month, member_id, member_name, entries, total_entries)
      values (v_ch, v_month, (r->>'id')::uuid, r->>'name', (r->>'points')::int, v_total);
      return jsonb_build_object('ok', true, 'name', r->>'name', 'entries', (r->>'points')::int, 'total', v_total);
    end if;
  end loop;
  return jsonb_build_object('error', 'Draw failed. Try again.');
end $$;

-- Corporate can clear a draw (for a mistake) so the chapter can draw again.
create or replace function public.admin_clear_draw(p_admin_pin text, p_slug text, p_month date)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public._admin_ok(p_admin_pin) then
    return jsonb_build_object('error', 'Wrong corporate PIN.');
  end if;
  delete from public.month_winners
  where month = date_trunc('month', p_month)::date
    and chapter_id = (select id from public.chapters where slug = lower(trim(p_slug)));
  return jsonb_build_object('ok', true);
end $$;

-- Overview also shows each chapter's Member of the Month for the current and previous month.
create or replace function public.admin_overview(p_admin_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public._admin_ok(p_admin_pin) then
    return jsonb_build_object('error', 'Wrong corporate PIN. (Too many tries locks it for 15 minutes.)');
  end if;
  return jsonb_build_object(
    'chapters', coalesce((
      select jsonb_agg(jsonb_build_object(
        'slug', c.slug, 'name', c.name, 'meeting_weekday', c.meeting_weekday,
        'active_members', (select count(*) from public.members m where m.chapter_id = c.id and m.active),
        'last_meeting', (select max(meeting_date) from public.meetings mt where mt.chapter_id = c.id),
        'flags', public._flags(c.id),
        'winners', coalesce((select jsonb_agg(jsonb_build_object('month', w.month, 'name', w.member_name) order by w.month desc)
                    from public.month_winners w where w.chapter_id = c.id
                      and w.month >= (date_trunc('month', current_date) - interval '1 month')::date), '[]'::jsonb)
      ) order by c.name)
      from public.chapters c), '[]'::jsonb),
    'settings', public._settings_json()
  );
end $$;

grant execute on function public.set_goals(text, text, date, int, int, int, int) to anon;
grant execute on function public.draw_member_of_month(text, text, date) to anon;
grant execute on function public.admin_clear_draw(text, text, date) to anon;

select 'Gayle rules installed' as result;
