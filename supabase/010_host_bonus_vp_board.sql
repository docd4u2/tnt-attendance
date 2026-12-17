-- Gayle's answers (Dec 17): Visitor Host login per chapter, VPs can see the leaderboard, new-member bonus (scored in the app).

alter table public.chapters add column if not exists host_pin_hash text;

-- Visitor Host PIN check (separate from the VP PIN)
create or replace function public._host_auth(p_slug text, p_pin text)
returns uuid language plpgsql security definer set search_path = public, extensions as $$
declare v_slug text := lower(trim(coalesce(p_slug, ''))); v_id uuid;
begin
  if public._too_many_failures(v_slug) then return null; end if;
  select id into v_id from public.chapters
  where slug = v_slug and host_pin_hash is not null and host_pin_hash = extensions.crypt(coalesce(p_pin, ''), host_pin_hash);
  if v_id is null then insert into public.auth_failures (who) values (v_slug); end if;
  return v_id;
end $$;
revoke execute on function public._host_auth(text, text) from public, anon, authenticated;

-- Login now tells the app whether this is the VP or the Visitor Host
create or replace function public.login(p_slug text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_slug text := lower(trim(coalesce(p_slug, ''))); v_ch uuid; v_role text;
begin
  delete from public.auth_failures where at < now() - interval '1 day';
  if public._too_many_failures(v_slug) then
    return jsonb_build_object('error', 'Wrong chapter code or PIN. (Too many tries locks it for 15 minutes.)');
  end if;
  select id into v_ch from public.chapters where slug = v_slug and pin_hash = extensions.crypt(coalesce(p_pin, ''), pin_hash);
  if v_ch is not null then v_role := 'vp';
  else
    select id into v_ch from public.chapters
    where slug = v_slug and host_pin_hash is not null and host_pin_hash = extensions.crypt(coalesce(p_pin, ''), host_pin_hash);
    if v_ch is not null then v_role := 'host'; end if;
  end if;
  if v_ch is null then
    insert into public.auth_failures (who) values (v_slug);
    return jsonb_build_object('error', 'Wrong chapter code or PIN. (Too many tries locks it for 15 minutes.)');
  end if;
  return (
    select jsonb_build_object(
      'role', v_role,
      'chapter', jsonb_build_object('slug', c.slug, 'name', c.name, 'meeting_weekday', c.meeting_weekday, 'has_host_pin', c.host_pin_hash is not null),
      'members', coalesce((
        select jsonb_agg(jsonb_build_object('id', m.id, 'name', m.name, 'company', m.company, 'active', m.active) order by m.name)
        from public.members m where m.chapter_id = c.id), '[]'::jsonb),
      'settings', public._settings_json()
    )
    from public.chapters c where c.id = v_ch
  );
end $$;

-- Shared visitor writer
create or replace function public._replace_visitors(p_meeting uuid, p_visitors jsonb)
returns void language sql security definer set search_path = public as $$
  delete from public.visitors where meeting_id = p_meeting;
  insert into public.visitors (meeting_id, name, tnt_member, member_chapter, subbing_for, business, category, phone, email)
  select p_meeting, left(trim(x->>'name'), 120), m,
         case when m then nullif(left(trim(x->>'member_chapter'), 120), '') end,
         nullif(left(trim(x->>'subbing_for'), 120), ''),
         case when not m then nullif(left(trim(x->>'business'), 160), '') end,
         case when not m then nullif(left(trim(x->>'category'), 120), '') end,
         case when not m then nullif(left(trim(x->>'phone'), 40), '') end,
         case when not m then nullif(left(trim(x->>'email'), 160), '') end
  from jsonb_array_elements(coalesce(p_visitors, '[]'::jsonb)) x,
       lateral (select coalesce((x->>'tnt_member')::boolean, false) as m) t
  where coalesce(trim(x->>'name'), '') <> '';
$$;
revoke execute on function public._replace_visitors(uuid, jsonb) from public, anon, authenticated;

create or replace function public.save_visitors(p_slug text, p_pin text, p_date date, p_visitors jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid; v_mt uuid;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then return jsonb_build_object('error', 'Wrong chapter code or PIN.'); end if;
  select id into v_mt from public.meetings where chapter_id = v_ch and meeting_date = p_date;
  if v_mt is null then return jsonb_build_object('error', 'Save the meeting first.'); end if;
  perform public._replace_visitors(v_mt, p_visitors);
  return jsonb_build_object('ok', true);
end $$;

-- Visitor Host: read and save visitors only
create or replace function public.host_get_visitors(p_slug text, p_pin text, p_date date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid;
begin
  v_ch := public._host_auth(p_slug, p_pin);
  if v_ch is null then return jsonb_build_object('error', 'Wrong chapter code or PIN.'); end if;
  return jsonb_build_object(
    'visitors', coalesce((
      select jsonb_agg(public._visitor_json(v) order by v.created_at, v.name)
      from public.visitors v join public.meetings mt on mt.id = v.meeting_id
      where mt.chapter_id = v_ch and mt.meeting_date = p_date), '[]'::jsonb),
    'chapters', coalesce((select jsonb_agg(name order by name) from public.chapters where id <> v_ch), '[]'::jsonb));
end $$;

create or replace function public.host_save_visitors(p_slug text, p_pin text, p_date date, p_visitors jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid; v_mt uuid;
begin
  v_ch := public._host_auth(p_slug, p_pin);
  if v_ch is null then return jsonb_build_object('error', 'Wrong chapter code or PIN.'); end if;
  if p_date is null or p_date > current_date + 1 then
    return jsonb_build_object('error', 'That meeting date is in the future.');
  end if;
  insert into public.meetings (chapter_id, meeting_date) values (v_ch, p_date)
  on conflict (chapter_id, meeting_date) do nothing;
  select id into v_mt from public.meetings where chapter_id = v_ch and meeting_date = p_date;
  perform public._replace_visitors(v_mt, p_visitors);
  -- A visitor subbing for a member marks that member Sub (unless the VP already marked them something else)
  insert into public.entries (meeting_id, member_id, status, sub_name)
  select v_mt, m.id, 'sub', left(trim(x->>'name'), 120)
  from jsonb_array_elements(coalesce(p_visitors, '[]'::jsonb)) x
  join public.members m on m.chapter_id = v_ch and m.name = trim(x->>'subbing_for')
  where coalesce(trim(x->>'name'), '') <> ''
  on conflict (meeting_id, member_id) do update set sub_name = excluded.sub_name
  where public.entries.status = 'sub';
  return jsonb_build_object('ok', true);
end $$;

-- Set the Visitor Host PIN: Corporate or the chapter's VP
create or replace function public.admin_set_host_pin(p_admin_pin text, p_slug text, p_new_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
begin
  if not public._admin_ok(p_admin_pin) then return jsonb_build_object('error', 'Wrong corporate PIN.'); end if;
  if p_new_pin is null or length(trim(p_new_pin)) < 4 then return jsonb_build_object('error', 'The Visitor Host PIN needs at least 4 digits.'); end if;
  update public.chapters set host_pin_hash = extensions.crypt(trim(p_new_pin), extensions.gen_salt('bf'))
  where slug = lower(trim(p_slug)) and pin_hash <> extensions.crypt(trim(p_new_pin), pin_hash);
  if not found then return jsonb_build_object('error', 'Use a PIN that is different from the VP PIN.'); end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.set_host_pin(p_slug text, p_pin text, p_new_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_ch uuid;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then return jsonb_build_object('error', 'Wrong chapter code or PIN.'); end if;
  if p_new_pin is null or length(trim(p_new_pin)) < 4 then return jsonb_build_object('error', 'The Visitor Host PIN needs at least 4 digits.'); end if;
  if trim(p_new_pin) = p_pin then return jsonb_build_object('error', 'Use a PIN that is different from your VP PIN.'); end if;
  update public.chapters set host_pin_hash = extensions.crypt(trim(p_new_pin), extensions.gen_salt('bf')) where id = v_ch;
  return jsonb_build_object('ok', true);
end $$;

-- Leaderboard numbers, shared by Corporate and VPs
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
      'new_members', (select count(*) from public.members m, b where m.chapter_id = c.id and m.created_at >= b.s and m.created_at < b.e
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

create or replace function public.admin_leaderboard(p_admin_pin text, p_month date)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public._admin_ok(p_admin_pin) then return jsonb_build_object('error', 'Wrong corporate PIN.'); end if;
  return public._leaderboard(p_month);
end $$;

create or replace function public.chapter_leaderboard(p_slug text, p_pin text, p_month date)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if public._auth(p_slug, p_pin) is null then return jsonb_build_object('error', 'Wrong chapter code or PIN.'); end if;
  return public._leaderboard(p_month);
end $$;

grant execute on function public.host_get_visitors(text, text, date) to anon;
grant execute on function public.host_save_visitors(text, text, date, jsonb) to anon;
grant execute on function public.admin_set_host_pin(text, text, text) to anon;
grant execute on function public.set_host_pin(text, text, text) to anon;
grant execute on function public.chapter_leaderboard(text, text, date) to anon;

select 'Visitor Host, VP leaderboard installed' as result;
