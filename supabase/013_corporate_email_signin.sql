-- Corporate can sign in with a one-time code emailed to an approved address (no Corporate PIN to forget).
-- The Corporate PIN still works as a backup.

create table if not exists public.corporate_admins (
  email text primary key check (email = lower(email)),
  name text,
  added_at timestamptz not null default now()
);
alter table public.corporate_admins enable row level security;
revoke all on public.corporate_admins from anon, authenticated;

insert into public.corporate_admins (email, name) values
  ('gayleabbott.tnt@gmail.com', 'Gayle Abbott'),
  ('davin@personalsystems.com', 'Davin Emerson')
on conflict (email) do nothing;

-- Signed in by email (Supabase Auth) as an approved Corporate address?
create or replace function public._corporate_jwt_ok()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select exists (select 1 from public.corporate_admins a where a.email = lower(auth.jwt() ->> 'email'))
  ), false);
$$;
revoke execute on function public._corporate_jwt_ok() from public, anon, authenticated;

-- Every Corporate function goes through this check: a valid emailed sign-in, or the Corporate PIN.
create or replace function public._admin_ok(p_pin text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare v_ok boolean;
begin
  if coalesce(p_pin, '') = '' then
    return public._corporate_jwt_ok();
  end if;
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

-- Is this email set up for Corporate sign-in? (Used before sending a code.)
create or replace function public.corporate_email_ok(p_email text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.corporate_admins where email = lower(trim(coalesce(p_email, ''))));
$$;
grant execute on function public.corporate_email_ok(text) to anon;

-- Only approved Corporate emails can get an account (Auth "Before User Created" hook).
create or replace function public.hook_before_user_created(event jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.corporate_admins where email = lower(event -> 'user' ->> 'email')) then
    return '{}'::jsonb;
  end if;
  return jsonb_build_object('error', jsonb_build_object('http_code', 403, 'message', 'This email is not set up for TNT Corporate.'));
end $$;
revoke execute on function public.hook_before_user_created(jsonb) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'supabase_auth_admin') then
    execute 'grant usage on schema public to supabase_auth_admin';
    execute 'grant execute on function public.hook_before_user_created(jsonb) to supabase_auth_admin';
    execute 'grant select on public.corporate_admins to supabase_auth_admin';
  end if;
end $$;

-- People signed in by email call the same functions as everyone else
do $$
declare r record;
begin
  for r in
    select distinct p.oid::regprocedure as fn
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and has_function_privilege('anon', p.oid, 'execute')
      and p.proname not like '\_%' and p.proname <> 'hook_before_user_created'
  loop
    execute format('grant execute on function %s to authenticated', r.fn);
  end loop;
end $$;

select 'Corporate email sign-in installed' as result;
