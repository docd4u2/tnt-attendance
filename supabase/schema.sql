-- TNT Attendance — database setup
-- Run ONCE on a fresh Supabase project (SQL Editor → New query → paste → Run).
-- The last result shows the starting PINs. Save them in LastPass.
--
-- Security model: the tables have row level security on and no policies,
-- so the public API key can't read or write them directly. Everything goes
-- through the functions below, and each one checks a chapter PIN (or the
-- owner PIN) first. Ten wrong PINs in 15 minutes locks that code for 15 minutes.

create extension if not exists pgcrypto with schema extensions;

-- ---------- Tables ----------

create table public.chapters (
  id uuid primary key default gen_random_uuid(),
  slug text unique not null check (slug = lower(slug)),
  name text not null,
  meeting_weekday int not null check (meeting_weekday between 0 and 6), -- 0 = Sunday
  pin_hash text not null,
  created_at timestamptz not null default now()
);

create table public.members (
  id uuid primary key default gen_random_uuid(),
  chapter_id uuid not null references public.chapters(id) on delete cascade,
  name text not null,
  company text,
  active boolean not null default true,
  created_at timestamptz not null default now()
);
create index on public.members (chapter_id);

create table public.meetings (
  id uuid primary key default gen_random_uuid(),
  chapter_id uuid not null references public.chapters(id) on delete cascade,
  meeting_date date not null,
  sixty_sec_winner uuid references public.members(id) on delete set null,
  updated_at timestamptz not null default now(),
  unique (chapter_id, meeting_date)
);

create table public.entries (
  meeting_id uuid not null references public.meetings(id) on delete cascade,
  member_id uuid not null references public.members(id) on delete cascade,
  status text not null check (status in ('present', 'sub', 'excused', 'absent')),
  sub_name text,
  outside_meetings int not null default 0 check (outside_meetings >= 0),
  cross_networked int not null default 0 check (cross_networked >= 0),
  visitors int not null default 0 check (visitors >= 0),
  sponsored int not null default 0 check (sponsored >= 0),
  training int not null default 0 check (training >= 0),
  referrals int not null default 0 check (referrals >= 0),
  primary key (meeting_id, member_id)
);

-- Points and flag rules. Change a value here and every chapter follows it.
create table public.settings (
  key text primary key,
  value numeric not null,
  label text not null
);

insert into public.settings (key, value, label) values
  ('pts_present',          1, 'Points: attended in person'),
  ('pts_outside_meeting',  2, 'Points: each outside meeting (1-to-1)'),
  ('pts_cross_network',    1, 'Points: visited / subbed at another chapter'),
  ('pts_training',         2, 'Points: TNT training'),
  ('pts_visitor',          5, 'Points: each visitor brought'),
  ('pts_sponsored',        5, 'Points: sponsored a new member'),
  ('pts_sixty_sec',        1, 'Points: 60-second winner'),
  ('pts_referral',         0, 'Points: each referral given (tracked, not scored)'),
  ('flag_unexcused',       2, 'Flag at this many unexcused absences'),
  ('flag_subs',            5, 'Flag at this many substitutes'),
  ('flag_window_months',   6, 'Months counted for absence/sub flags');

create table public.admin_auth (
  id int primary key default 1 check (id = 1),
  pin_hash text not null
);

create table public.auth_failures (
  id bigserial primary key,
  who text not null,
  at timestamptz not null default now()
);

alter table public.chapters      enable row level security;
alter table public.members       enable row level security;
alter table public.meetings      enable row level security;
alter table public.entries       enable row level security;
alter table public.settings      enable row level security;
alter table public.admin_auth    enable row level security;
alter table public.auth_failures enable row level security;

revoke all on all tables in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;

-- ---------- Internal helpers (not callable from the app) ----------

create or replace function public._too_many_failures(p_who text)
returns boolean language sql security definer set search_path = public as $$
  select count(*) >= 10 from public.auth_failures
  where who = p_who and at > now() - interval '15 minutes';
$$;

create or replace function public._auth(p_slug text, p_pin text)
returns uuid language plpgsql security definer set search_path = public, extensions as $$
declare
  v_slug text := lower(trim(coalesce(p_slug, '')));
  v_id uuid;
begin
  delete from public.auth_failures where at < now() - interval '1 day';
  if public._too_many_failures(v_slug) then
    return null;
  end if;
  select id into v_id from public.chapters
  where slug = v_slug and pin_hash = extensions.crypt(coalesce(p_pin, ''), pin_hash);
  if v_id is null then
    insert into public.auth_failures (who) values (v_slug);
  end if;
  return v_id;
end $$;

create or replace function public._admin_ok(p_pin text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare v_ok boolean;
begin
  if public._too_many_failures('#owner') then
    return false;
  end if;
  select exists (
    select 1 from public.admin_auth
    where pin_hash = extensions.crypt(coalesce(p_pin, ''), pin_hash)
  ) into v_ok;
  if not v_ok then
    insert into public.auth_failures (who) values ('#owner');
  end if;
  return v_ok;
end $$;

create or replace function public._setting(p_key text)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce((select value from public.settings where key = p_key), 0);
$$;

create or replace function public._settings_json()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_object_agg(key, jsonb_build_object('value', value, 'label', label)), '{}'::jsonb)
  from public.settings;
$$;

-- Members who have reached (or are one away from) the absence/sub limits.
create or replace function public._flags(p_chapter uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  with lim as (
    select public._setting('flag_unexcused') as max_abs,
           public._setting('flag_subs') as max_sub,
           (current_date - make_interval(months => public._setting('flag_window_months')::int))::date as since
  ),
  counts as (
    select m.id, m.name,
      count(*) filter (where e.status = 'absent') as unexcused,
      count(*) filter (where e.status = 'sub') as subs
    from public.members m
    join public.entries e on e.member_id = m.id
    join public.meetings mt on mt.id = e.meeting_id
    cross join lim
    where m.chapter_id = p_chapter and m.active and mt.meeting_date >= lim.since
    group by m.id, m.name
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'member_id', c.id, 'name', c.name,
      'unexcused', c.unexcused, 'subs', c.subs,
      'level', case when c.unexcused >= lim.max_abs or c.subs >= lim.max_sub then 'over' else 'near' end
    ) order by c.name), '[]'::jsonb)
  from counts c cross join lim
  where c.unexcused >= lim.max_abs - 1 or c.subs >= lim.max_sub - 1;
$$;

revoke execute on function public._too_many_failures(text) from public, anon, authenticated;
revoke execute on function public._auth(text, text) from public, anon, authenticated;
revoke execute on function public._admin_ok(text) from public, anon, authenticated;
revoke execute on function public._setting(text) from public, anon, authenticated;
revoke execute on function public._settings_json() from public, anon, authenticated;
revoke execute on function public._flags(uuid) from public, anon, authenticated;

-- ---------- App functions (chapter VP) ----------

create or replace function public.login(p_slug text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then
    return jsonb_build_object('error', 'Wrong chapter code or PIN. (Too many tries locks it for 15 minutes.)');
  end if;
  return (
    select jsonb_build_object(
      'chapter', jsonb_build_object('slug', c.slug, 'name', c.name, 'meeting_weekday', c.meeting_weekday),
      'members', coalesce((
        select jsonb_agg(jsonb_build_object('id', m.id, 'name', m.name, 'company', m.company, 'active', m.active) order by m.name)
        from public.members m where m.chapter_id = c.id), '[]'::jsonb),
      'settings', public._settings_json()
    )
    from public.chapters c where c.id = v_ch
  );
end $$;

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
        'training', e.training, 'referrals', e.referrals))
      from public.entries e where e.meeting_id = v_mt.id), '[]'::jsonb)
  );
end $$;

-- p_entries: [{member_id, status, sub_name, outside_meetings, cross_networked,
--              visitors, sponsored, training, referrals}, ...]
-- Members left out of the list are cleared for that meeting.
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
                              cross_networked, visitors, sponsored, training, referrals)
  select v_mt, (x->>'member_id')::uuid, x->>'status', nullif(trim(x->>'sub_name'), ''),
         coalesce((x->>'outside_meetings')::int, 0), coalesce((x->>'cross_networked')::int, 0),
         coalesce((x->>'visitors')::int, 0), coalesce((x->>'sponsored')::int, 0),
         coalesce((x->>'training')::int, 0), coalesce((x->>'referrals')::int, 0)
  from jsonb_array_elements(coalesce(p_entries, '[]'::jsonb)) x
  on conflict (meeting_id, member_id) do update set
    status = excluded.status, sub_name = excluded.sub_name,
    outside_meetings = excluded.outside_meetings, cross_networked = excluded.cross_networked,
    visitors = excluded.visitors, sponsored = excluded.sponsored,
    training = excluded.training, referrals = excluded.referrals;

  return jsonb_build_object('ok', true, 'saved', jsonb_array_length(coalesce(p_entries, '[]'::jsonb)));
end $$;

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
  agg as (
    select m.id, m.name, m.company,
      count(*) filter (where e.status = 'present') as present,
      count(*) filter (where e.status = 'sub') as subs,
      count(*) filter (where e.status = 'excused') as excused,
      count(*) filter (where e.status = 'absent') as absent,
      coalesce(sum(e.outside_meetings), 0) as outside_meetings,
      coalesce(sum(e.cross_networked), 0) as cross_networked,
      coalesce(sum(e.visitors), 0) as visitors,
      coalesce(sum(e.sponsored), 0) as sponsored,
      coalesce(sum(e.training), 0) as training,
      coalesce(sum(e.referrals), 0) as referrals,
      (select count(*) from mts where mts.sixty_sec_winner = m.id) as sixty_sec_wins
    from public.members m
    left join public.entries e on e.member_id = m.id and e.meeting_id in (select id from mts)
    where m.chapter_id = p_chapter and m.active
    group by m.id, m.name, m.company
  ),
  scored as (
    select a.*,
      a.present * public._setting('pts_present')
      + a.outside_meetings * public._setting('pts_outside_meeting')
      + a.cross_networked * public._setting('pts_cross_network')
      + a.training * public._setting('pts_training')
      + a.visitors * public._setting('pts_visitor')
      + a.sponsored * public._setting('pts_sponsored')
      + a.sixty_sec_wins * public._setting('pts_sixty_sec')
      + a.referrals * public._setting('pts_referral') as points
    from agg a
  )
  select jsonb_build_object(
    'month', (select s from bounds),
    'meetings', (select coalesce(jsonb_agg(jsonb_build_object(
        'date', mts.meeting_date,
        'winner', (select name from public.members where id = mts.sixty_sec_winner))
        order by mts.meeting_date), '[]'::jsonb) from mts),
    'members', coalesce((select jsonb_agg(to_jsonb(s) order by s.points desc, s.name) from scored s), '[]'::jsonb),
    'flags', public._flags(p_chapter),
    'settings', public._settings_json()
  );
$$;
revoke execute on function public._month_summary(uuid, date) from public, anon, authenticated;

create or replace function public.month_summary(p_slug text, p_pin text, p_month date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then
    return jsonb_build_object('error', 'Wrong chapter code or PIN.');
  end if;
  return public._month_summary(v_ch, p_month);
end $$;

create or replace function public.add_member(p_slug text, p_pin text, p_name text, p_company text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid; v_id uuid;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then
    return jsonb_build_object('error', 'Wrong chapter code or PIN.');
  end if;
  if coalesce(trim(p_name), '') = '' then
    return jsonb_build_object('error', 'Enter a name.');
  end if;
  insert into public.members (chapter_id, name, company)
  values (v_ch, trim(p_name), nullif(trim(p_company), ''))
  returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;

create or replace function public.update_member(p_slug text, p_pin text, p_member uuid, p_name text, p_company text, p_active boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then
    return jsonb_build_object('error', 'Wrong chapter code or PIN.');
  end if;
  update public.members set
    name = coalesce(nullif(trim(p_name), ''), name),
    company = case when p_company is null then company else nullif(trim(p_company), '') end,
    active = coalesce(p_active, active)
  where id = p_member and chapter_id = v_ch;
  if not found then
    return jsonb_build_object('error', 'Member not found in this chapter.');
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- ---------- Owner (Gale) functions ----------

create or replace function public.admin_overview(p_admin_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public._admin_ok(p_admin_pin) then
    return jsonb_build_object('error', 'Wrong owner PIN. (Too many tries locks it for 15 minutes.)');
  end if;
  return jsonb_build_object(
    'chapters', coalesce((
      select jsonb_agg(jsonb_build_object(
        'slug', c.slug, 'name', c.name, 'meeting_weekday', c.meeting_weekday,
        'active_members', (select count(*) from public.members m where m.chapter_id = c.id and m.active),
        'last_meeting', (select max(meeting_date) from public.meetings mt where mt.chapter_id = c.id),
        'flags', public._flags(c.id)
      ) order by c.name)
      from public.chapters c), '[]'::jsonb),
    'settings', public._settings_json()
  );
end $$;

create or replace function public.admin_month_summary(p_admin_pin text, p_slug text, p_month date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid;
begin
  if not public._admin_ok(p_admin_pin) then
    return jsonb_build_object('error', 'Wrong owner PIN.');
  end if;
  select id into v_ch from public.chapters where slug = lower(trim(p_slug));
  if v_ch is null then
    return jsonb_build_object('error', 'No chapter with that code.');
  end if;
  return public._month_summary(v_ch, p_month);
end $$;

create or replace function public.admin_save_chapter(p_admin_pin text, p_slug text, p_name text, p_weekday int, p_new_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_slug text := lower(regexp_replace(trim(coalesce(p_slug, '')), '[^a-zA-Z0-9-]', '', 'g'));
begin
  if not public._admin_ok(p_admin_pin) then
    return jsonb_build_object('error', 'Wrong owner PIN.');
  end if;
  if v_slug = '' or coalesce(trim(p_name), '') = '' then
    return jsonb_build_object('error', 'Enter a chapter name and code.');
  end if;
  if p_new_pin is not null and length(p_new_pin) < 4 then
    return jsonb_build_object('error', 'PIN must be at least 4 digits.');
  end if;
  if exists (select 1 from public.chapters where slug = v_slug) then
    update public.chapters set
      name = trim(p_name),
      meeting_weekday = coalesce(p_weekday, meeting_weekday),
      pin_hash = case when p_new_pin is null then pin_hash
                      else extensions.crypt(p_new_pin, extensions.gen_salt('bf')) end
    where slug = v_slug;
    return jsonb_build_object('ok', true, 'created', false, 'slug', v_slug);
  end if;
  if p_new_pin is null or p_weekday is null then
    return jsonb_build_object('error', 'A new chapter needs a meeting day and a PIN.');
  end if;
  insert into public.chapters (slug, name, meeting_weekday, pin_hash)
  values (v_slug, trim(p_name), p_weekday, extensions.crypt(p_new_pin, extensions.gen_salt('bf')));
  return jsonb_build_object('ok', true, 'created', true, 'slug', v_slug);
end $$;

grant execute on function public.login(text, text) to anon;
grant execute on function public.get_meeting(text, text, date) to anon;
grant execute on function public.save_meeting(text, text, date, uuid, jsonb) to anon;
grant execute on function public.month_summary(text, text, date) to anon;
grant execute on function public.add_member(text, text, text, text) to anon;
grant execute on function public.update_member(text, text, uuid, text, text, boolean) to anon;
grant execute on function public.admin_overview(text) to anon;
grant execute on function public.admin_month_summary(text, text, date) to anon;
grant execute on function public.admin_save_chapter(text, text, text, int, text) to anon;

-- ---------- Starting data: Trailblazers (roster per Gale, 12/10/26) ----------

create temp table _new_pins (what text, pin text);

do $$
declare
  v_vp text := lpad(floor(random() * 1000000)::int::text, 6, '0');
  v_owner text := lpad(floor(random() * 1000000)::int::text, 6, '0');
  v_ch uuid;
begin
  insert into public.chapters (slug, name, meeting_weekday, pin_hash)
  values ('trailblazers', 'TNT Trailblazers', 3, extensions.crypt(v_vp, extensions.gen_salt('bf')))
  returning id into v_ch;

  insert into public.admin_auth (id, pin_hash)
  values (1, extensions.crypt(v_owner, extensions.gen_salt('bf')));

  insert into public.members (chapter_id, name, company) values
    (v_ch, 'Andrew Rodgers', 'Drying Tech Knoxville'),
    (v_ch, 'Carli Whaley', 'Wallace Real Estate'),
    (v_ch, 'Chris Taylor', 'Rescue Roofing'),
    (v_ch, 'Davin Emerson', 'Personal Systems'),
    (v_ch, 'Greg Morris', 'Selke Solutions'),
    (v_ch, 'Heather Hebert', 'Maker Building Company'),
    (v_ch, 'Jordan Washam', 'Mortgage Investors Group'),
    (v_ch, 'Natalie Walz', 'Real Estate Solutions Commercial'),
    (v_ch, 'Scott Marion', 'Capital Choice Financial'),
    (v_ch, 'Stephen Lyle', 'Selke Solutions'),
    (v_ch, 'Tyler Mascia', 'Shelter Insurance'),
    (v_ch, 'Tyler Newman', null);

  insert into _new_pins values
    ('Trailblazers chapter code', 'trailblazers'),
    ('Trailblazers VP PIN', v_vp),
    ('Owner (Gale) PIN', v_owner);
end $$;

select * from _new_pins;
