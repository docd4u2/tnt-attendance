-- Leaderboard v2: adds cousin visits (logged by host chapters, or members' slips). Ranking and points are worked out in the app.
create or replace function public.admin_leaderboard(p_admin_pin text, p_month date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_s date := date_trunc('month', p_month)::date; v_e date := (date_trunc('month', p_month) + interval '1 month')::date;
begin
  if not public._admin_ok(p_admin_pin) then
    return jsonb_build_object('error', 'Wrong corporate PIN.');
  end if;
  return jsonb_build_object('month', v_s, 'chapters', coalesce((
    select jsonb_agg(jsonb_build_object(
      'slug', c.slug, 'name', c.name,
      'members', (select count(*) from public.members m where m.chapter_id = c.id and m.active),
      'meetings', (select count(*) from public.meetings mt where mt.chapter_id = c.id and mt.meeting_date >= v_s and mt.meeting_date < v_e),
      'present', st.present, 'subs', st.subs, 'marked', st.marked,
      'referrals', st.referrals, 'outside_meetings', st.outside_meetings, 'member_visitors', st.member_visitors,
      'prospects', (select count(*) from public.visitors v join public.meetings mt on mt.id = v.meeting_id
                    where mt.chapter_id = c.id and mt.meeting_date >= v_s and mt.meeting_date < v_e and not v.tnt_member),
      'new_members', (select count(*) from public.members m where m.chapter_id = c.id and m.created_at >= v_s and m.created_at < v_e
                        and m.created_at > (select min(created_at) from public.members where chapter_id = c.id) + interval '1 day'),
      'cousin_logged', (select count(*) from public.visitors v join public.meetings mt on mt.id = v.meeting_id
                        where mt.chapter_id <> c.id and mt.meeting_date >= v_s and mt.meeting_date < v_e
                          and v.tnt_member and lower(trim(v.member_chapter)) = lower(c.name)),
      'cousin_slips', st.cousin_slips,
      'winner', (select w.member_name from public.month_winners w where w.chapter_id = c.id and w.month = v_s)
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
      from public.entries e join public.meetings mt on mt.id = e.meeting_id
      where mt.chapter_id = c.id and mt.meeting_date >= v_s and mt.meeting_date < v_e
    ) st), '[]'::jsonb));
end $$;

grant execute on function public.admin_leaderboard(text, date) to anon;

select 'Leaderboard cousin visits installed' as result;
