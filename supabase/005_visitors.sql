-- Visitor log: name, business, category, phone, email for each visitor at a meeting.
create table if not exists public.visitors (
  id uuid primary key default gen_random_uuid(),
  meeting_id uuid not null references public.meetings(id) on delete cascade,
  name text not null,
  business text,
  category text,
  phone text,
  email text,
  created_at timestamptz not null default now()
);
create index if not exists visitors_meeting_idx on public.visitors(meeting_id);
alter table public.visitors enable row level security;
revoke all on public.visitors from anon, authenticated;

create or replace function public._visitor_json(v public.visitors)
returns jsonb language sql immutable as $$
  select jsonb_build_object('name', v.name, 'business', v.business, 'category', v.category, 'phone', v.phone, 'email', v.email);
$$;
revoke execute on function public._visitor_json(public.visitors) from public, anon, authenticated;

-- Replace the visitor list for one meeting (the meeting must be saved first).
create or replace function public.save_visitors(p_slug text, p_pin text, p_date date, p_visitors jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid; v_mt uuid;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then
    return jsonb_build_object('error', 'Wrong chapter code or PIN.');
  end if;
  select id into v_mt from public.meetings where chapter_id = v_ch and meeting_date = p_date;
  if v_mt is null then
    return jsonb_build_object('error', 'Save the meeting first.');
  end if;
  delete from public.visitors where meeting_id = v_mt;
  insert into public.visitors (meeting_id, name, business, category, phone, email)
  select v_mt, left(trim(x->>'name'), 120), nullif(left(trim(x->>'business'), 160), ''), nullif(left(trim(x->>'category'), 120), ''),
         nullif(left(trim(x->>'phone'), 40), ''), nullif(left(trim(x->>'email'), 160), '')
  from jsonb_array_elements(coalesce(p_visitors, '[]'::jsonb)) x
  where coalesce(trim(x->>'name'), '') <> '';
  return jsonb_build_object('ok', true);
end $$;

-- Visitors for one meeting
create or replace function public.get_visitors(p_slug text, p_pin text, p_date date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then
    return jsonb_build_object('error', 'Wrong chapter code or PIN.');
  end if;
  return jsonb_build_object('visitors', coalesce((
    select jsonb_agg(public._visitor_json(v) order by v.created_at, v.name)
    from public.visitors v join public.meetings mt on mt.id = v.meeting_id
    where mt.chapter_id = v_ch and mt.meeting_date = p_date), '[]'::jsonb));
end $$;

-- Visitors in a month for a chapter (used by the Month tab, VP and Corporate)
create or replace function public._month_visitors(p_chapter uuid, p_month date)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(public._visitor_json(v) || jsonb_build_object('date', mt.meeting_date) order by mt.meeting_date, v.created_at), '[]'::jsonb)
  from public.visitors v join public.meetings mt on mt.id = v.meeting_id
  where mt.chapter_id = p_chapter
    and mt.meeting_date >= date_trunc('month', p_month)::date
    and mt.meeting_date < (date_trunc('month', p_month) + interval '1 month')::date;
$$;
revoke execute on function public._month_visitors(uuid, date) from public, anon, authenticated;

create or replace function public.month_visitors(p_slug text, p_pin text, p_month date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then
    return jsonb_build_object('error', 'Wrong chapter code or PIN.');
  end if;
  return jsonb_build_object('visitors', public._month_visitors(v_ch, p_month));
end $$;

create or replace function public.admin_month_visitors(p_admin_pin text, p_slug text, p_month date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid;
begin
  if not public._admin_ok(p_admin_pin) then
    return jsonb_build_object('error', 'Wrong corporate PIN.');
  end if;
  select id into v_ch from public.chapters where slug = lower(trim(p_slug));
  return jsonb_build_object('visitors', public._month_visitors(v_ch, p_month));
end $$;

-- Every visitor from every chapter, newest first (Corporate export)
create or replace function public.admin_all_visitors(p_admin_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public._admin_ok(p_admin_pin) then
    return jsonb_build_object('error', 'Wrong corporate PIN.');
  end if;
  return jsonb_build_object('visitors', coalesce((
    select jsonb_agg(public._visitor_json(v) || jsonb_build_object('date', mt.meeting_date, 'chapter', c.name)
                     order by mt.meeting_date desc, c.name, v.name)
    from public.visitors v join public.meetings mt on mt.id = v.meeting_id join public.chapters c on c.id = mt.chapter_id), '[]'::jsonb));
end $$;

grant execute on function public.save_visitors(text, text, date, jsonb) to anon;
grant execute on function public.get_visitors(text, text, date) to anon;
grant execute on function public.month_visitors(text, text, date) to anon;
grant execute on function public.admin_month_visitors(text, text, date) to anon;
grant execute on function public.admin_all_visitors(text) to anon;

select 'Visitor log installed' as result;
