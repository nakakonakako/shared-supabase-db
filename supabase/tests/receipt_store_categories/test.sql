\set ON_ERROR_STOP on

begin;

insert into auth.users (id) values
  ('11111111-1111-4111-8111-111111111111'),
  ('22222222-2222-4222-8222-222222222222');

do $catalog$
declare
  v_table oid := 'public.receipt_store_categories'::regclass;
  v_role text;
  v_privilege text;
begin
  if not (select relrowsecurity from pg_catalog.pg_class where oid = v_table)
    or (select count(*) from pg_catalog.pg_policies
        where schemaname = 'public' and tablename = 'receipt_store_categories') <> 1 then
    raise exception 'RLS or the owner policy is missing';
  end if;
  foreach v_role in array array['anon', 'authenticated', 'service_role'] loop
    foreach v_privilege in array array[
      'SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN'
    ] loop
      if pg_catalog.has_table_privilege(v_role, v_table, v_privilege) is distinct from
        (v_role = 'authenticated' and v_privilege in ('SELECT', 'INSERT', 'UPDATE', 'DELETE')) then
        raise exception 'unexpected % privilege for %', v_privilege, v_role;
      end if;
    end loop;
  end loop;
  if (select count(*) from pg_catalog.pg_trigger
      where tgrelid = v_table and not tgisinternal and tgenabled = 'O'
        and tgfoid = 'public.broadcast_receipt_invalidation()'::regprocedure) <> 3 then
    raise exception 'expected three Broadcast triggers';
  end if;
  -- Replacing the function must not widen who can call it.
  if pg_catalog.has_function_privilege('anon', 'public.delete_my_receipt_data()', 'EXECUTE')
    or pg_catalog.has_function_privilege('service_role', 'public.delete_my_receipt_data()', 'EXECUTE')
    or not pg_catalog.has_function_privilege('authenticated', 'public.delete_my_receipt_data()', 'EXECUTE')
    or (select prosecdef from pg_catalog.pg_proc where oid = 'public.delete_my_receipt_data()'::regprocedure) then
    raise exception 'delete_my_receipt_data() security changed';
  end if;
end
$catalog$;

-- User 1 saves AI answers, one of them undecided, and one manual choice.
select pg_catalog.set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', true);
set local role authenticated;
insert into public.receipt_store_categories (store_name, main_category, is_manual) values
  ('あおば電力', '水道・光熱', false),
  ('ネット通販', null, false),
  ('つばめ鉄道', '交通・通信', true);

do $own_rows$
begin
  if (select count(*) from public.receipt_store_categories
      where user_id = '11111111-1111-4111-8111-111111111111') <> 3 then
    raise exception 'rows were not saved for the signed-in user';
  end if;
  -- How the app saves AI answers: a store that already has a row is left alone.
  insert into public.receipt_store_categories (store_name, main_category)
  values ('つばめ鉄道', '食費'), ('ネット通販', '食費'), ('みなと水道', '水道・光熱')
  on conflict (user_id, store_name) do nothing;
  if (select main_category from public.receipt_store_categories where store_name = 'つばめ鉄道') <> '交通・通信'
    or (select main_category from public.receipt_store_categories where store_name = 'ネット通販') is not null
    or (select count(*) from public.receipt_store_categories) <> 4 then
    raise exception 'an AI answer replaced an existing row';
  end if;
  begin
    insert into public.receipt_store_categories (store_name) values ('');
    raise exception 'empty store name accepted';
  exception when check_violation then null;
  end;
  begin
    insert into public.receipt_store_categories (store_name) values (pg_catalog.repeat('店', 201));
    raise exception 'overlong store name accepted';
  exception when check_violation then null;
  end;
  insert into public.receipt_store_categories (store_name) values (pg_catalog.repeat('店', 200));
  delete from public.receipt_store_categories where store_name = pg_catalog.repeat('店', 200);
  begin
    insert into public.receipt_store_categories (user_id, store_name)
    values ('22222222-2222-4222-8222-222222222222', '他人の行');
    raise exception 'a row for another user was accepted';
  exception when insufficient_privilege then null;
  end;
  begin
    update public.receipt_store_categories set user_id = '22222222-2222-4222-8222-222222222222';
    raise exception 'rows were handed to another user';
  exception when insufficient_privilege then null;
  end;
end
$own_rows$;

-- User 2 sees and changes nothing of user 1, and may use the same store name.
select pg_catalog.set_config('request.jwt.claim.sub', '22222222-2222-4222-8222-222222222222', true);
do $other_user$
begin
  update public.receipt_store_categories set main_category = '食費';
  if found or exists (select 1 from public.receipt_store_categories) then
    raise exception 'another user''s rows are visible or writable';
  end if;
  delete from public.receipt_store_categories;
  if found then raise exception 'another user''s rows were deleted'; end if;
  insert into public.receipt_store_categories (store_name, main_category) values ('あおば電力', '住居・家具');
end
$other_user$;
reset role;

set local role anon;
do $anonymous$
begin
  perform 1 from public.receipt_store_categories;
  raise exception 'anon can read store categories';
exception when insufficient_privilege then null;
end
$anonymous$;
reset role;

-- One event per statement, to the owner only, without the store or category.
delete from realtime.messages;
select pg_catalog.set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', true);
set local role authenticated;
insert into public.receipt_store_categories (store_name) select 'store ' || n from generate_series(1, 100) as n;
update public.receipt_store_categories set main_category = '食費', is_manual = true where store_name = 'ネット通販';
delete from public.receipt_store_categories where store_name = 'store 1';
reset role;
do $events$
begin
  if (select array_agg(payload order by id) from realtime.messages) is distinct from array[
      '{"table": "receipt_store_categories", "operation": "INSERT"}',
      '{"table": "receipt_store_categories", "operation": "UPDATE"}',
      '{"table": "receipt_store_categories", "operation": "DELETE"}'
    ]::jsonb[]
    or exists (select 1 from realtime.messages
      where topic <> 'receipt-manager:user:11111111-1111-4111-8111-111111111111' or not is_private) then
    raise exception 'unexpected Broadcast events';
  end if;
end
$events$;

-- "Delete all data" removes the caller's rows only; account deletion the rest.
set local role authenticated;
select public.delete_my_receipt_data();
reset role;
do $data_deletion$
begin
  if exists (select 1 from public.receipt_store_categories where user_id = '11111111-1111-4111-8111-111111111111')
    or (select count(*) from public.receipt_store_categories) <> 1 then
    raise exception 'data deletion removed the wrong store categories';
  end if;
end
$data_deletion$;
select pg_catalog.set_config('request.jwt.claim.sub', '22222222-2222-4222-8222-222222222222', true);
set local role authenticated;
select public.delete_my_account();
reset role;
do $account_deletion$
begin
  if exists (select 1 from public.receipt_store_categories)
    or exists (select 1 from auth.users where id = '22222222-2222-4222-8222-222222222222') then
    raise exception 'account deletion left data behind';
  end if;
end
$account_deletion$;

rollback;
