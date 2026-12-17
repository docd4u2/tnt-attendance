-- Non-member subs: a visitor who isn't in TNT can also be "subbing for" a member.
-- Same as 006's save_visitors, except subbing_for is kept for every visitor.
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
         nullif(left(trim(x->>'subbing_for'), 120), ''),
         case when not m then nullif(left(trim(x->>'business'), 160), '') end,
         case when not m then nullif(left(trim(x->>'category'), 120), '') end,
         case when not m then nullif(left(trim(x->>'phone'), 40), '') end,
         case when not m then nullif(left(trim(x->>'email'), 160), '') end
  from jsonb_array_elements(coalesce(p_visitors, '[]'::jsonb)) x,
       lateral (select coalesce((x->>'tnt_member')::boolean, false) as m) t
  where coalesce(trim(x->>'name'), '') <> '';
  return jsonb_build_object('ok', true);
end $$;

select 'Non-member subs installed' as result;
