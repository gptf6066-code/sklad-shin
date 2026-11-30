-- Чарх: база данных для синхронизации телефона и компьютера (Supabase / Postgres)
-- Роли: owner (владелец, только просмотр) и acc (бухгалтер, всё).
create extension if not exists pgcrypto with schema extensions;

create table if not exists public.charkh_users (
  uid  uuid primary key references auth.users(id) on delete cascade,
  role text not null check (role in ('owner','acc'))
);
create table if not exists public.charkh_conf (
  k text primary key,
  v text not null
);
create table if not exists public.charkh_records (
  kind text not null,
  id   text not null,
  data jsonb not null,
  updated_at timestamptz not null default now(),
  primary key (kind, id)
);
create table if not exists public.charkh_stock (
  pid text not null,
  wh  text not null,
  q int not null default 0,
  r int not null default 0,
  w int not null default 0,
  primary key (pid, wh)
);
create table if not exists public.charkh_notes (
  id text primary key,
  data jsonb not null,
  created_at timestamptz not null default now()
);

alter table public.charkh_users   enable row level security;
alter table public.charkh_conf    enable row level security;
alter table public.charkh_records enable row level security;
alter table public.charkh_stock   enable row level security;
alter table public.charkh_notes   enable row level security;

-- role of the signed-in user
create or replace function public.charkh_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.charkh_users where uid = auth.uid()
$$;
revoke all on function public.charkh_role() from public, anon;
grant execute on function public.charkh_role() to authenticated;

-- records: both read, only the bookkeeper writes
create policy charkh_records_read  on public.charkh_records for select to authenticated using (public.charkh_role() is not null);
create policy charkh_records_ins   on public.charkh_records for insert to authenticated with check (public.charkh_role() = 'acc');
create policy charkh_records_upd   on public.charkh_records for update to authenticated using (public.charkh_role() = 'acc') with check (public.charkh_role() = 'acc');
create policy charkh_records_del   on public.charkh_records for delete to authenticated using (public.charkh_role() = 'acc');
-- stock: read for both, changed only through charkh_stock_add
create policy charkh_stock_read    on public.charkh_stock for select to authenticated using (public.charkh_role() is not null);
-- notifications: the bookkeeper's device writes them, only the owner reads and deletes them
create policy charkh_notes_read    on public.charkh_notes for select to authenticated using (public.charkh_role() = 'owner');
create policy charkh_notes_ins     on public.charkh_notes for insert to authenticated with check (public.charkh_role() = 'acc');
create policy charkh_notes_del     on public.charkh_notes for delete to authenticated using (public.charkh_role() = 'owner');
create policy charkh_users_self    on public.charkh_users for select to authenticated using (uid = auth.uid());

-- are the two passwords already created?
create or replace function public.charkh_status() returns text
language sql stable security definer set search_path = public as $$
  select case when exists (select 1 from public.charkh_users) then 'ready' else 'empty' end
$$;
grant execute on function public.charkh_status() to anon, authenticated;

-- internal: create a sign-in account
create or replace function public.charkh_mkuser(p_email text, p_pw text, p_role text) returns uuid
language plpgsql security definer set search_path = public, extensions, auth as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
                          raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
                          confirmation_token, recovery_token, email_change_token_new, email_change)
  values ('00000000-0000-0000-0000-000000000000', v, 'authenticated', 'authenticated', p_email,
          extensions.crypt(p_pw, extensions.gen_salt('bf')), now(),
          '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, now(), now(), '', '', '', '');
  insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (gen_random_uuid(), v, v::text, jsonb_build_object('sub', v::text, 'email', p_email, 'email_verified', true), 'email', now(), now(), now());
  insert into public.charkh_users (uid, role) values (v, p_role);
  return v;
end $$;
revoke all on function public.charkh_mkuser(text, text, text) from public, anon, authenticated;

-- first start: the app creates both passwords (only once)
create or replace function public.charkh_setup(p_owner text, p_acc text, p_rec text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if exists (select 1 from public.charkh_users) then raise exception 'already set up'; end if;
  if length(p_owner) < 6 or length(p_acc) < 6 then raise exception 'password too short'; end if;
  if p_owner = p_acc then raise exception 'passwords must differ'; end if;
  perform public.charkh_mkuser('owner@charkh.app', p_owner, 'owner');
  perform public.charkh_mkuser('buh@charkh.app', p_acc, 'acc');
  insert into public.charkh_conf (k, v) values ('rec', encode(extensions.digest('rec:' || upper(p_rec), 'sha256'), 'hex'))
  on conflict (k) do update set v = excluded.v;
end $$;
grant execute on function public.charkh_setup(text, text, text) to anon, authenticated;

-- change a password: own (with the old one) or, for the owner, the bookkeeper's
create or replace function public.charkh_set_password(p_role text, p_pw text, p_old text) returns void
language plpgsql security definer set search_path = public, extensions, auth as $$
declare me text := public.charkh_role(); target uuid;
begin
  if me is null then raise exception 'not signed in'; end if;
  if p_role not in ('owner','acc') then raise exception 'bad role'; end if;
  if p_role <> me and me <> 'owner' then raise exception 'forbidden'; end if;
  if length(p_pw) < 6 then raise exception 'password too short'; end if;
  if p_role = me and not exists (select 1 from auth.users where id = auth.uid() and encrypted_password = extensions.crypt(p_old, encrypted_password)) then
    raise exception 'old password is wrong';
  end if;
  select uid into target from public.charkh_users where role = p_role limit 1;
  update auth.users set encrypted_password = extensions.crypt(p_pw, extensions.gen_salt('bf')), updated_at = now() where id = target;
end $$;
revoke all on function public.charkh_set_password(text, text, text) from public, anon;
grant execute on function public.charkh_set_password(text, text, text) to authenticated;

-- forgotten owner password: the recovery code shown at the first start
create or replace function public.charkh_reset_owner(p_code text, p_pw text) returns void
language plpgsql security definer set search_path = public, extensions, auth as $$
declare target uuid;
begin
  if length(p_pw) < 6 then raise exception 'password too short'; end if;
  if not exists (select 1 from public.charkh_conf where k = 'rec' and v = encode(extensions.digest('rec:' || upper(p_code), 'sha256'), 'hex')) then
    perform pg_sleep(1); raise exception 'bad code';
  end if;
  select uid into target from public.charkh_users where role = 'owner' limit 1;
  update auth.users set encrypted_password = extensions.crypt(p_pw, extensions.gen_salt('bf')), updated_at = now() where id = target;
end $$;
grant execute on function public.charkh_reset_owner(text, text) to anon, authenticated;

-- stock is changed by adding the difference, so two sales at the same time are both counted
create or replace function public.charkh_stock_add(p_rows jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare x jsonb;
begin
  if public.charkh_role() is distinct from 'acc' then raise exception 'forbidden'; end if;
  for x in select * from jsonb_array_elements(p_rows) loop
    insert into public.charkh_stock (pid, wh, q, r, w)
    values (x->>'pid', x->>'wh', coalesce((x->>'dq')::int,0), coalesce((x->>'dr')::int,0), coalesce((x->>'dw')::int,0))
    on conflict (pid, wh) do update set q = charkh_stock.q + excluded.q, r = charkh_stock.r + excluded.r, w = charkh_stock.w + excluded.w;
  end loop;
end $$;
revoke all on function public.charkh_stock_add(jsonb) from public, anon;
grant execute on function public.charkh_stock_add(jsonb) to authenticated;

-- live updates between devices
alter table public.charkh_records replica identity full;
alter table public.charkh_stock   replica identity full;
alter table public.charkh_notes   replica identity full;
do $$ begin
  begin alter publication supabase_realtime add table public.charkh_records; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.charkh_stock;   exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.charkh_notes;   exception when duplicate_object then null; end;
end $$;
