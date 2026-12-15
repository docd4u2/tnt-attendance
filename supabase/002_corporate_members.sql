-- Corporate (owner) member management. Run once after schema.sql.

create or replace function public.admin_chapter_members(p_admin_pin text, p_slug text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid;
begin
  if not public._admin_ok(p_admin_pin) then
    return jsonb_build_object('error', 'Wrong corporate PIN.');
  end if;
  select id into v_ch from public.chapters where slug = lower(trim(p_slug));
  if v_ch is null then
    return jsonb_build_object('error', 'No chapter with that code.');
  end if;
  return jsonb_build_object('members', coalesce((
    select jsonb_agg(jsonb_build_object('id', m.id, 'name', m.name, 'company', m.company, 'active', m.active) order by m.name)
    from public.members m where m.chapter_id = v_ch), '[]'::jsonb));
end $$;

create or replace function public.admin_add_member(p_admin_pin text, p_slug text, p_name text, p_company text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ch uuid; v_id uuid;
begin
  if not public._admin_ok(p_admin_pin) then
    return jsonb_build_object('error', 'Wrong corporate PIN.');
  end if;
  select id into v_ch from public.chapters where slug = lower(trim(p_slug));
  if v_ch is null then
    return jsonb_build_object('error', 'No chapter with that code.');
  end if;
  if coalesce(trim(p_name), '') = '' then
    return jsonb_build_object('error', 'Enter a name.');
  end if;
  insert into public.members (chapter_id, name, company)
  values (v_ch, trim(p_name), nullif(trim(p_company), ''))
  returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;

create or replace function public.admin_update_member(p_admin_pin text, p_member uuid, p_name text, p_company text, p_active boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public._admin_ok(p_admin_pin) then
    return jsonb_build_object('error', 'Wrong corporate PIN.');
  end if;
  update public.members set
    name = coalesce(nullif(trim(p_name), ''), name),
    company = case when p_company is null then company else nullif(trim(p_company), '') end,
    active = coalesce(p_active, active)
  where id = p_member;
  if not found then
    return jsonb_build_object('error', 'Member not found.');
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- Deletes the member and all their attendance entries (60-second wins are cleared).
create or replace function public.admin_delete_member(p_admin_pin text, p_member uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public._admin_ok(p_admin_pin) then
    return jsonb_build_object('error', 'Wrong corporate PIN.');
  end if;
  delete from public.members where id = p_member;
  if not found then
    return jsonb_build_object('error', 'Member not found.');
  end if;
  return jsonb_build_object('ok', true);
end $$;

grant execute on function public.admin_chapter_members(text, text) to anon;
grant execute on function public.admin_add_member(text, text, text, text) to anon;
grant execute on function public.admin_update_member(text, uuid, text, text, boolean) to anon;
grant execute on function public.admin_delete_member(text, uuid) to anon;

select 'corporate member functions installed' as result;
