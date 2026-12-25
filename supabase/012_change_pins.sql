-- Change your own PIN from inside the app: VPs change the chapter PIN, Corporate changes the Corporate PIN.

create or replace function public.change_vp_pin(p_slug text, p_pin text, p_new_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_ch uuid; v_new text := trim(coalesce(p_new_pin, ''));
begin
  v_ch := public._auth(p_slug, p_pin);
  if v_ch is null then return jsonb_build_object('error', 'Your current PIN is wrong.'); end if;
  if v_new !~ '^[0-9]{4,12}$' then return jsonb_build_object('error', 'The new PIN needs 4 to 12 digits.'); end if;
  if v_new = p_pin then return jsonb_build_object('error', 'The new PIN is the same as the old one.'); end if;
  if exists (select 1 from public.chapters where id = v_ch and host_pin_hash is not null and host_pin_hash = extensions.crypt(v_new, host_pin_hash)) then
    return jsonb_build_object('error', 'Use a PIN that is different from the Visitor Host PIN.');
  end if;
  update public.chapters set pin_hash = extensions.crypt(v_new, extensions.gen_salt('bf')) where id = v_ch;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_change_pin(p_admin_pin text, p_new_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_new text := trim(coalesce(p_new_pin, ''));
begin
  if not public._admin_ok(p_admin_pin) then return jsonb_build_object('error', 'Your current Corporate PIN is wrong.'); end if;
  if v_new !~ '^[0-9]{4,12}$' then return jsonb_build_object('error', 'The new PIN needs 4 to 12 digits.'); end if;
  update public.admin_auth set pin_hash = extensions.crypt(v_new, extensions.gen_salt('bf')) where id = 1;
  return jsonb_build_object('ok', true);
end $$;

grant execute on function public.change_vp_pin(text, text, text) to anon;
grant execute on function public.admin_change_pin(text, text) to anon;

select 'Change PIN installed' as result;
