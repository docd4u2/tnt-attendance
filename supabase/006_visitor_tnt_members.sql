-- Visitors who are TNT members from another chapter: their chapter and who they subbed for.
alter table public.visitors add column if not exists tnt_member boolean not null default false;
alter table public.visitors add column if not exists member_chapter text;
alter table public.visitors add column if not exists subbing_for text;

create or replace function public._visitor_json(v public.visitors)
returns jsonb language sql immutable as $$
  select jsonb_build_object('name', v.name, 'business', v.business, 'category', v.category, 'phone', v.phone, 'email', v.email,
    'tnt_member', v.tnt_member, 'member_chapter', v.member_chapter, 'subbing_for', v.subbing_for);
$$;
revoke execute on function public._visitor_json(public.visitors) from public, anon, authenticated;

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
  insert into public.visitors (meeting_id, name, tnt_member, member_chapter, subbing_for, business, category, phone, email)
  select v_mt, left(trim(x->>'name'), 120), m,
         case when m then nullif(left(trim(x->>'member_chapter'), 120), '') end,
         case when m then nullif(left(trim(x->>'subbing_for'), 120), '') end,
         case when not m then nullif(left(trim(x->>'business'), 160), '') end,
         case when not m then nullif(left(trim(x->>'category'), 120), '') end,
         case when not m then nullif(left(trim(x->>'phone'), 40), '') end,
         case when not m then nullif(left(trim(x->>'email'), 160), '') end
  from jsonb_array_elements(coalesce(p_visitors, '[]'::jsonb)) x,
       lateral (select coalesce((x->>'tnt_member')::boolean, false) as m) t
  where coalesce(trim(x->>'name'), '') <> '';
  return jsonb_build_object('ok', true);
end $$;

-- Chapter names for the "Their chapter" list
create or replace function public.get_visitors(p_slug text, p_pin text, p_date date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid;
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then
    return jsonb_build_object('error', 'Wrong chapter code or PIN.');
  end if;
  return jsonb_build_object(
    'visitors', coalesce((
      select jsonb_agg(public._visitor_json(v) order by v.created_at, v.name)
      from public.visitors v join public.meetings mt on mt.id = v.meeting_id
      where mt.chapter_id = v_ch and mt.meeting_date = p_date), '[]'::jsonb),
    'chapters', coalesce((select jsonb_agg(name order by name) from public.chapters where id <> v_ch), '[]'::jsonb));
end $$;

select 'Visitor TNT-member fields installed' as result;
