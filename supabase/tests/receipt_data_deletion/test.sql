\set ON_ERROR_STOP on

begin;

-- One row per table for a user; price_records points at the receipt item.
create function public.seed_user(p_user uuid)
returns void
language plpgsql
as $$
declare
  v_receipt uuid;
  v_item uuid;
  v_folder uuid;
begin
  insert into auth.users (id) values (p_user);
  insert into auth.identities (id, user_id) values (gen_random_uuid(), p_user);
  insert into public.receipts (user_id) values (p_user) returning id into v_receipt;
  insert into public.receipt_items (user_id, receipt_id) values (p_user, v_receipt) returning id into v_item;
  insert into public.csv_transactions (user_id) values (p_user);
  insert into public.csv_presets (user_id) values (p_user);
  insert into public.chat_messages (user_id) values (p_user);
  insert into public.price_folders (user_id) values (p_user) returning id into v_folder;
  insert into public.price_records (user_id, folder_id, receipt_item_id) values (p_user, v_folder, v_item);
  insert into public.price_memo_items (user_id, folder_id) values (p_user, v_folder);
  insert into public.price_stores (user_id) values (p_user);
  insert into ai_quota.requests (user_id) values (p_user);
end
$$;

-- Fails unless the user has exactly these row counts:
-- receipt-manager tables, price-memo tables, Auth rows, AI usage rows.
create function public.assert_rows(p_label text, p_user uuid, p_receipt int, p_price int, p_auth int, p_usage int)
returns void
language plpgsql
as $$
declare
  v_table text;
  v_count int;
begin
  foreach v_table in array array['receipts', 'receipt_items', 'csv_transactions', 'csv_presets', 'chat_messages'] loop
    execute format('select count(*) from public.%I where user_id = $1', v_table) into v_count using p_user;
    if v_count <> p_receipt then raise exception '%: % has % rows', p_label, v_table, v_count; end if;
  end loop;
  foreach v_table in array array['price_folders', 'price_records', 'price_memo_items', 'price_stores'] loop
    execute format('select count(*) from public.%I where user_id = $1', v_table) into v_count using p_user;
    if v_count <> p_price then raise exception '%: % has % rows', p_label, v_table, v_count; end if;
  end loop;
  if (select count(*) from auth.users where id = p_user) <> p_auth
    or (select count(*) from auth.identities where user_id = p_user) <> p_auth then
    raise exception '%: unexpected Auth rows', p_label;
  end if;
  if (select count(*) from ai_quota.requests where user_id = p_user) <> p_usage then
    raise exception '%: unexpected AI usage rows', p_label;
  end if;
end
$$;

create function public.fail_delete()
returns trigger
language plpgsql
as $$
begin
  raise exception 'intentional rollback probe';
end
$$;

select public.seed_user('11111111-1111-4111-8111-111111111111');
select public.seed_user('22222222-2222-4222-8222-222222222222');

-- anon has no EXECUTE; authenticated without auth.uid() is rejected inside.
select pg_catalog.set_config('request.jwt.claim.sub', '', true);
set local role anon;
do $$
begin
  begin
    perform public.delete_my_receipt_data();
    raise exception 'anonymous data deletion succeeded';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.delete_my_account();
    raise exception 'anonymous account deletion succeeded';
  exception when insufficient_privilege then null;
  end;
end
$$;
reset role;
set local role authenticated;
do $$
begin
  begin
    perform public.delete_my_receipt_data();
    raise exception 'data deletion without identity succeeded';
  exception when sqlstate '28000' then null;
  end;
  begin
    perform public.delete_my_account();
    raise exception 'account deletion without identity succeeded';
  exception when sqlstate '28000' then null;
  end;
end
$$;
reset role;

select pg_catalog.set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', true);

-- The caller still cannot reach auth.users directly.
set local role authenticated;
do $$
begin
  begin
    delete from auth.users;
    raise exception 'direct auth.users deletion succeeded';
  exception when insufficient_privilege then null;
  end;
end
$$;
reset role;

-- A failure in the last step must undo every earlier delete.
create trigger fail_chat before delete on public.chat_messages
for each row execute function public.fail_delete();
create trigger fail_user before delete on auth.users
for each row execute function public.fail_delete();
set local role authenticated;
do $$
begin
  begin
    perform public.delete_my_receipt_data();
    raise exception 'data failure probe succeeded';
  exception when raise_exception then
    if sqlerrm <> 'intentional rollback probe' then raise; end if;
  end;
end
$$;
reset role;
select public.assert_rows('data rollback', '11111111-1111-4111-8111-111111111111', 1, 1, 1, 1);
drop trigger fail_chat on public.chat_messages;
set local role authenticated;
do $$
begin
  begin
    perform public.delete_my_account();
    raise exception 'account failure probe succeeded';
  exception when raise_exception then
    if sqlerrm <> 'intentional rollback probe' then raise; end if;
  end;
end
$$;
reset role;
select public.assert_rows('account rollback', '11111111-1111-4111-8111-111111111111', 1, 1, 1, 1);
drop trigger fail_user on auth.users;

-- Data deletion: only the caller's receipt-manager rows; repeat is a no-op.
set local role authenticated;
select public.delete_my_receipt_data();
select public.delete_my_receipt_data();
reset role;
select public.assert_rows('data deletion', '11111111-1111-4111-8111-111111111111', 0, 1, 1, 1);
select public.assert_rows('other user after data deletion', '22222222-2222-4222-8222-222222222222', 1, 1, 1, 1);
do $$
begin
  if (select receipt_item_id from public.price_records where user_id = '11111111-1111-4111-8111-111111111111') is not null then
    raise exception 'price record still points at a deleted receipt item';
  end if;
end
$$;

-- Account deletion with receipt data still present: everything but AI usage.
select pg_catalog.set_config('request.jwt.claim.sub', '22222222-2222-4222-8222-222222222222', true);
set local role authenticated;
select public.delete_my_account();
select public.delete_my_account();
reset role;
select public.assert_rows('account deletion', '22222222-2222-4222-8222-222222222222', 0, 0, 0, 1);
select public.assert_rows('other user after account deletion', '11111111-1111-4111-8111-111111111111', 0, 1, 1, 1);

rollback;
