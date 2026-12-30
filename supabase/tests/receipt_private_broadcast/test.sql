\set ON_ERROR_STOP on

begin;

insert into auth.users (id) values
  ('11111111-1111-4111-8111-111111111111'),
  ('22222222-2222-4222-8222-222222222222');

create temporary table seen (id bigint not null);
insert into seen values (0);

-- Events sent since the previous call, as sorted "table operation user" lines.
create function pg_temp.take_events()
returns text[]
language plpgsql
as $function$
declare
  v_events text[];
begin
  select coalesce(array_agg(line order by line), '{}') into v_events
  from (
    select pg_catalog.format('%s %s %s', payload ->> 'table', payload ->> 'operation',
      pg_catalog.left(pg_catalog.split_part(topic, ':', 3), 1)) as line
    from realtime.messages
    where id > (select id from seen) and topic like 'receipt-manager:%'
  ) as sent;
  update seen set id = (select coalesce(max(id), 0) from realtime.messages);
  return v_events;
end
$function$;

create function pg_temp.expect(p_label text, p_expected text[])
returns void
language plpgsql
as $function$
declare
  v_actual text[] := pg_temp.take_events();
begin
  if v_actual is distinct from p_expected then
    raise exception '%: expected %, got %', p_label, p_expected, v_actual;
  end if;
end
$function$;

do $migration_security$
declare
  v_function oid := 'public.broadcast_receipt_invalidation()'::regprocedure;
begin
  if not exists (
    select 1 from pg_catalog.pg_proc
    where oid = v_function
      and prosecdef
      and 'search_path=""' = any (proconfig)
      and pg_catalog.pg_get_userbyid(proowner) = 'postgres'
      and not exists (
        select 1 from pg_catalog.aclexplode(proacl) as acl
        where acl.grantee <> proowner
      )
      and proacl is not null
  ) then
    raise exception 'trigger function security attributes or execute grants are incorrect';
  end if;
  if (select array_agg(policyname::text || '/' || cmd || '/' || roles::text order by policyname)
      from pg_catalog.pg_policies where schemaname = 'realtime' and tablename = 'messages')
    is distinct from array[
      'price-memo users can receive own private broadcasts/SELECT/{authenticated}',
      'receipt-manager users can receive own private broadcasts/SELECT/{authenticated}'
    ] then
    raise exception 'unexpected realtime.messages policies';
  end if;
  if (select count(*) from pg_catalog.pg_trigger
      where tgfoid = v_function and not tgisinternal and tgenabled = 'O') <> 15 then
    raise exception 'expected three triggers on each of the five receipt tables';
  end if;
end
$migration_security$;

-- Ordinary writes by a signed-in user notify that user once per statement.
select pg_catalog.set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', true);
set local role authenticated;
insert into public.receipts (id, user_id)
values ('10000000-0000-4000-8000-000000000001', '11111111-1111-4111-8111-111111111111');
insert into public.receipt_items (user_id, receipt_id)
select '11111111-1111-4111-8111-111111111111', '10000000-0000-4000-8000-000000000001'
from generate_series(1, 20);
insert into public.csv_transactions (user_id)
select '11111111-1111-4111-8111-111111111111' from generate_series(1, 500);
insert into public.csv_presets (user_id) values ('11111111-1111-4111-8111-111111111111');
insert into public.chat_messages (user_id) values ('11111111-1111-4111-8111-111111111111');
reset role;
select pg_temp.expect('insert', array[
  'chat_messages INSERT 1', 'csv_presets INSERT 1', 'csv_transactions INSERT 1',
  'receipt_items INSERT 1', 'receipts INSERT 1'
]);

set local role authenticated;
update public.receipts set user_id = user_id;
update public.receipt_items set user_id = user_id;
update public.csv_transactions set user_id = user_id;
update public.csv_presets set user_id = user_id;
update public.chat_messages set user_id = user_id;
reset role;
select pg_temp.expect('update', array[
  'chat_messages UPDATE 1', 'csv_presets UPDATE 1', 'csv_transactions UPDATE 1',
  'receipt_items UPDATE 1', 'receipts UPDATE 1'
]);

-- Statements that touch no row stay silent, also when RLS hides the row.
select pg_catalog.set_config('request.jwt.claim.sub', '22222222-2222-4222-8222-222222222222', true);
set local role authenticated;
update public.receipts set user_id = user_id;
delete from public.receipts where id = '10000000-0000-4000-8000-000000000001';
reset role;
select pg_temp.expect('no rows', '{}');

-- Deleting a receipt also reports its items through the cascade.
select pg_catalog.set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', true);
set local role authenticated;
delete from public.receipts where id = '10000000-0000-4000-8000-000000000001';
reset role;
select pg_temp.expect('cascade', array['receipt_items DELETE 1', 'receipts DELETE 1']);

-- Topic, privacy and payload never contain anything beyond table and operation.
do $event_payloads$
begin
  if exists (
    select 1 from realtime.messages
    where topic <> 'receipt-manager:user:11111111-1111-4111-8111-111111111111'
      or extension <> 'broadcast'
      or event <> 'receipt-manager-change'
      or not is_private
      or payload <> jsonb_build_object('table', payload ->> 'table', 'operation', payload ->> 'operation')
  ) then
    raise exception 'an event has an invalid topic, privacy, name or non-minimal payload';
  end if;
end
$event_payloads$;

-- One statement for several users, and an owner change, reach everyone involved.
insert into public.csv_transactions (user_id) values
  ('11111111-1111-4111-8111-111111111111'), ('22222222-2222-4222-8222-222222222222');
select pg_temp.expect('several users', array['csv_transactions INSERT 1', 'csv_transactions INSERT 2']);
update public.csv_presets set user_id = '22222222-2222-4222-8222-222222222222';
select pg_temp.expect('owner change', array['csv_presets UPDATE 1', 'csv_presets UPDATE 2']);

-- price-memo keeps its own topic, and neither app's events reach the other's.
insert into public.price_stores (user_id) values ('11111111-1111-4111-8111-111111111111');
select pg_temp.expect('price-memo write', '{}');
insert into realtime.messages (topic, extension, event, payload, is_private)
values ('receipt-manager:user:11111111-1111-4111-8111-111111111111', 'presence', 'unrelated', '{}', true);

create function pg_temp.can_receive(p_topic text)
returns boolean
language plpgsql
as $function$
begin
  perform pg_catalog.set_config('realtime.topic', p_topic, true);
  return exists (select 1 from realtime.messages where extension = 'broadcast');
end
$function$;

set local role authenticated;
do $receive$
begin
  if not pg_temp.can_receive('receipt-manager:user:11111111-1111-4111-8111-111111111111')
    or not pg_temp.can_receive('price-memo:user:11111111-1111-4111-8111-111111111111') then
    raise exception 'a user cannot receive their own topic';
  end if;
  if pg_temp.can_receive('receipt-manager:user:22222222-2222-4222-8222-222222222222')
    or pg_temp.can_receive('receipt-manager:user:')
    or pg_temp.can_receive('receipt-manager:user:%') then
    raise exception 'a user can receive a topic that is not theirs';
  end if;
  perform pg_catalog.set_config('realtime.topic', 'receipt-manager:user:11111111-1111-4111-8111-111111111111', true);
  if exists (select 1 from realtime.messages where extension <> 'broadcast') then
    raise exception 'the policy exposes another Realtime extension';
  end if;
  begin
    insert into realtime.messages (topic, extension, event, payload, is_private)
    values ('receipt-manager:user:11111111-1111-4111-8111-111111111111', 'broadcast', 'forged', '{}', true);
    raise exception 'authenticated client unexpectedly sent a Broadcast';
  exception when insufficient_privilege then
    null;
  end;
end
$receive$;
select pg_catalog.set_config('request.jwt.claim.sub', '', true);
do $signed_out$
begin
  if pg_temp.can_receive('receipt-manager:user:11111111-1111-4111-8111-111111111111')
    or pg_temp.can_receive('receipt-manager:user:') then
    raise exception 'a request without a user can receive events';
  end if;
end
$signed_out$;
reset role;
set local role anon;
select pg_catalog.set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', true);
do $anonymous$
begin
  if pg_temp.can_receive('receipt-manager:user:11111111-1111-4111-8111-111111111111') then
    raise exception 'anon can receive a private Broadcast';
  end if;
end
$anonymous$;
reset role;

-- A failing notification does not fail the write.
select pg_temp.take_events();
select pg_catalog.set_config('realtime.test_fail_send', 'on', true);
set local role authenticated;
insert into public.receipts (id, user_id)
values ('10000000-0000-4000-8000-000000000002', '11111111-1111-4111-8111-111111111111');
reset role;
select pg_catalog.set_config('realtime.test_fail_send', '', true);
do $send_failure$
begin
  if not exists (select 1 from public.receipts where id = '10000000-0000-4000-8000-000000000002') then
    raise exception 'ordinary write failed when Broadcast delivery failed';
  end if;
end
$send_failure$;
select pg_temp.expect('failed send', '{}');

-- A rolled back write sends nothing.
do $rollback_probe$
begin
  insert into public.receipts (user_id) values ('11111111-1111-4111-8111-111111111111');
  raise exception 'rollback probe';
exception when others then
  if sqlerrm <> 'rollback probe' then raise; end if;
end
$rollback_probe$;
select pg_temp.expect('rollback', '{}');

-- Deleting all data, then the whole account, still works and notifies.
set local role authenticated;
select public.delete_my_receipt_data();
reset role;
select pg_temp.expect('delete all data', array[
  'chat_messages DELETE 1', 'csv_transactions DELETE 1', 'receipts DELETE 1'
]);
set local role authenticated;
insert into public.receipts (user_id) values ('11111111-1111-4111-8111-111111111111');
select public.delete_my_account();
reset role;
do $account$
begin
  if exists (select 1 from auth.users where id = '11111111-1111-4111-8111-111111111111')
    or not exists (select 1 from auth.users where id = '22222222-2222-4222-8222-222222222222') then
    raise exception 'account deletion removed the wrong accounts';
  end if;
end
$account$;

rollback;
