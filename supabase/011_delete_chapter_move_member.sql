-- Corporate: delete a chapter (typed-name confirm), move a member to another chapter.
-- A move keeps the old record (made inactive) so past months stay credited to the old chapter,
-- and adds a new record in the new chapter (linked by moved_from; not counted as a new member).

alter table public.members add column if not exists moved_from uuid references public.members(id) on delete set null;

create or replace function public.admin_delete_chapter(p_admin_pin text, p_slug text, p_confirm_name text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch public.chapters;
begin
  if not public._admin_ok(p_admin_pin) then return jsonb_build_object('error', 'Wrong corporate PIN.'); end if;
  select * into v_ch from public.chapters where slug = lower(trim(p_slug));
  if v_ch.id is null then return jsonb_build_object('error', 'No chapter with that code.'); end if;
  if lower(trim(coalesce(p_confirm_name, ''))) <> lower(trim(v_ch.name)) then
    return jsonb_build_object('error', 'The name you typed doesn''t match "' || v_ch.name || '". Nothing was deleted.');
  end if;
  delete from public.chapters where id = v_ch.id;
  return jsonb_build_object('ok', true, 'deleted', v_ch.name);
end $$;

create or replace function public.admin_move_member(p_admin_pin text, p_member uuid, p_to_slug text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_m public.members; v_to public.chapters; v_new uuid;
begin
  if not public._admin_ok(p_admin_pin) then return jsonb_build_object('error', 'Wrong corporate PIN.'); end if;
  select * into v_m from public.members where id = p_member;
  if v_m.id is null then return jsonb_build_object('error', 'Member not found.'); end if;
  select * into v_to from public.chapters where slug = lower(trim(p_to_slug));
  if v_to.id is null then return jsonb_build_object('error', 'Pick a chapter to move them to.'); end if;
  if v_to.id = v_m.chapter_id then return jsonb_build_object('error', 'They are already in ' || v_to.name || '.'); end if;
  if exists (select 1 from public.members where chapter_id = v_to.id and active and lower(name) = lower(v_m.name)) then
    return jsonb_build_object('error', v_m.name || ' is already an active member of ' || v_to.name || '.');
  end if;
  insert into public.members (chapter_id, name, company, active, moved_from)
  values (v_to.id, v_m.name, v_m.company, true, v_m.id) returning id into v_new;
  update public.members set active = false where id = v_m.id;
  return jsonb_build_object('ok', true, 'id', v_new, 'to', v_to.name);
end $$;

grant execute on function public.admin_delete_chapter(text, text, text) to anon;
grant execute on function public.admin_move_member(text, uuid, text) to anon;

-- Month summary: members who left (inactive or moved) still show for months they attended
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
    where m.chapter_id = p_chapter
      and (m.active or exists (select 1 from public.entries e2 where e2.member_id = m.id and e2.meeting_id in (select id from mts)))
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
                        and m.moved_from is null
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

-- Leaderboard: a moved-in member isn't a new member
create or replace function public._leaderboard(p_month date)
returns jsonb language sql stable security definer set search_path = public as $$
  with b as (select date_trunc('month', p_month)::date as s, (date_trunc('month', p_month) + interval '1 month')::date as e)
  select jsonb_build_object('month', (select s from b), 'chapters', coalesce((
    select jsonb_agg(jsonb_build_object(
      'slug', c.slug, 'name', c.name,
      'members', (select count(*) from public.members m where m.chapter_id = c.id and m.active),
      'meetings', (select count(*) from public.meetings mt, b where mt.chapter_id = c.id and mt.meeting_date >= b.s and mt.meeting_date < b.e
                     and exists (select 1 from public.entries e where e.meeting_id = mt.id)),
      'present', st.present, 'subs', st.subs, 'marked', st.marked,
      'referrals', st.referrals, 'outside_meetings', st.outside_meetings, 'member_visitors', st.member_visitors,
      'prospects', (select count(*) from public.visitors v join public.meetings mt on mt.id = v.meeting_id, b
                    where mt.chapter_id = c.id and mt.meeting_date >= b.s and mt.meeting_date < b.e and not v.tnt_member),
      'new_members', (select count(*) from public.members m, b where m.chapter_id = c.id and m.created_at >= b.s and m.created_at < b.e and m.moved_from is null
                        and m.created_at > (select min(created_at) from public.members where chapter_id = c.id) + interval '1 day'),
      'cousin_logged', (select count(*) from public.visitors v join public.meetings mt on mt.id = v.meeting_id, b
                        where mt.chapter_id <> c.id and mt.meeting_date >= b.s and mt.meeting_date < b.e
                          and v.tnt_member and lower(trim(v.member_chapter)) = lower(c.name)),
      'cousin_slips', st.cousin_slips,
      'winner', (select w.member_name from public.month_winners w, b where w.chapter_id = c.id and w.month = b.s)
    ) order by c.name)
    from public.chapters c,
    lateral (
      select count(*) filter (where e.status = 'present') as present,
             count(*) filter (where e.status = 'sub') as subs,
             count(*) as marked,
             coalesce(sum(e.referrals), 0) as referrals,
             coalesce(sum(e.outside_meetings), 0) as outside_meetings,
             coalesce(sum(e.visitors), 0) as member_visitors,
             coalesce(sum(e.cross_networked + e.subbed_other), 0) as cousin_slips
      from public.entries e join public.meetings mt on mt.id = e.meeting_id, b
      where mt.chapter_id = c.id and mt.meeting_date >= b.s and mt.meeting_date < b.e
    ) st), '[]'::jsonb));
$$;
revoke execute on function public._leaderboard(date) from public, anon, authenticated;

select 'Delete chapter, move member installed' as result;
