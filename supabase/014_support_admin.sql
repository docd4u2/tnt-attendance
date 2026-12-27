-- Personal Systems support can also sign in to Corporate by emailed code.
insert into public.corporate_admins (email, name) values ('support@personalsystems.com', 'Personal Systems Support') on conflict (email) do nothing;
