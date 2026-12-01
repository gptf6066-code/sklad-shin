-- Чарх v1.11: третья роль «Продавец» (sel): только новые продажи сегодняшним числом и просмотр остатков.
alter table public.charkh_users drop constraint if exists charkh_users_role_check;
alter table public.charkh_users add constraint charkh_users_role_check check (role in ('owner','acc','sel'));

-- today in Tajikistan (the app uses the device date; one day of slack each side)
create or replace function public.charkh_today_ok(p_date text) returns boolean
language sql stable as $$
  select p_date ~ '^\d{4}-\d{2}-\d{2}$'
     and p_date::date between (now() at time zone 'Asia/Dushanbe')::date - 1 and (now() at time zone 'Asia/Dushanbe')::date + 1
$$;

-- what a seller may add
create or replace function public.charkh_sel_ins(p_kind text, p_data jsonb) returns boolean
language sql stable as $$
  select case p_kind
    when 'doc'     then p_data->>'type' = 'sale' and public.charkh_today_ok(p_data->>'date')
    when 'cash'    then p_data->>'dir' = 'in' and coalesce(p_data->>'docId','') <> '' and public.charkh_today_ok(p_data->>'date')
    when 'partner' then true
    when 'meta'    then true
    else false end
$$;

drop policy if exists charkh_records_ins on public.charkh_records;
drop policy if exists charkh_records_upd on public.charkh_records;
create policy charkh_records_ins on public.charkh_records for insert to authenticated
  with check (public.charkh_role() = 'acc' or (public.charkh_role() = 'sel' and public.charkh_sel_ins(kind, data)));
create policy charkh_records_upd on public.charkh_records for update to authenticated
  using (public.charkh_role() in ('acc','sel'))
  with check (public.charkh_role() = 'acc' or (public.charkh_role() = 'sel' and kind in ('doc','cash','partner','meta')));

-- seller updates: settings stay as they are (only document counters may grow); old records are never changed
create or replace function public.charkh_sel_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare k text; seq jsonb;
begin
  if public.charkh_role() is distinct from 'sel' then return new; end if;
  if new.kind = 'meta' then
    seq := coalesce(old.data->'seq', '{}'::jsonb);
    for k in select jsonb_object_keys(coalesce(new.data->'seq', '{}'::jsonb)) loop
      if coalesce((new.data->'seq'->>k)::numeric, 0) > coalesce((seq->>k)::numeric, 0) then
        seq := jsonb_set(seq, array[k], new.data->'seq'->k);
      end if;
    end loop;
    new.data := jsonb_set(old.data, '{seq}', seq);
    return new;
  end if;
  if new.kind = 'doc' and old.data->>'type' = 'sale' and public.charkh_today_ok(old.data->>'date')
     and new.data->>'type' = 'sale' and public.charkh_today_ok(new.data->>'date') then return new; end if;
  if new.kind = 'cash' and old.data->>'dir' = 'in' and public.charkh_today_ok(old.data->>'date')
     and public.charkh_sel_ins('cash', new.data) then return new; end if;
  return null;  -- keep the old record, silently
end $$;
drop trigger if exists charkh_sel_guard on public.charkh_records;
create trigger charkh_sel_guard before update on public.charkh_records for each row execute function public.charkh_sel_guard();

-- notifications: the seller's device also writes them
drop policy if exists charkh_notes_ins on public.charkh_notes;
create policy charkh_notes_ins on public.charkh_notes for insert to authenticated with check (public.charkh_role() in ('acc','sel'));

-- stock: the seller can only take tyres out (a sale)
create or replace function public.charkh_stock_add(p_rows jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare x jsonb; me text := public.charkh_role();
begin
  if me is null or me not in ('acc','sel') then raise exception 'forbidden'; end if;
  for x in select * from jsonb_array_elements(p_rows) loop
    if me = 'sel' and (coalesce((x->>'dq')::int,0) > 0 or coalesce((x->>'dr')::int,0) <> 0 or coalesce((x->>'dw')::int,0) <> 0) then continue; end if;
    insert into public.charkh_stock (pid, wh, q, r, w)
    values (x->>'pid', x->>'wh', coalesce((x->>'dq')::int,0), coalesce((x->>'dr')::int,0), coalesce((x->>'dw')::int,0))
    on conflict (pid, wh) do update set q = charkh_stock.q + excluded.q, r = charkh_stock.r + excluded.r, w = charkh_stock.w + excluded.w;
  end loop;
end $$;

-- passwords: owner and bookkeeper set the seller's; the seller account is created the first time
create or replace function public.charkh_set_password(p_role text, p_pw text, p_old text) returns void
language plpgsql security definer set search_path = public, extensions, auth as $$
declare me text := public.charkh_role(); target uuid;
begin
  if me is null then raise exception 'not signed in'; end if;
  if p_role not in ('owner','acc','sel') then raise exception 'bad role'; end if;
  if p_role <> me and not (me = 'owner' or (me = 'acc' and p_role = 'sel')) then raise exception 'forbidden'; end if;
  if length(p_pw) < 6 then raise exception 'password too short'; end if;
  if p_role = me and not exists (select 1 from auth.users where id = auth.uid() and encrypted_password = extensions.crypt(p_old, encrypted_password)) then
    raise exception 'old password is wrong';
  end if;
  select uid into target from public.charkh_users where role = p_role limit 1;
  if target is null then
    if p_role <> 'sel' then raise exception 'no such user'; end if;
    perform public.charkh_mkuser('sel@charkh.app', p_pw, 'sel');
    return;
  end if;
  update auth.users set encrypted_password = extensions.crypt(p_pw, extensions.gen_salt('bf')), updated_at = now() where id = target;
end $$;
revoke all on function public.charkh_set_password(text, text, text) from public, anon;
grant execute on function public.charkh_set_password(text, text, text) to authenticated;
