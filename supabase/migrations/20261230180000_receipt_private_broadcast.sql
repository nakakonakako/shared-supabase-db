-- Tell a user's other open receipt-manager screens which of their tables
-- changed, so that they reload only then. Events carry the table name and the
-- operation, never row contents. Statement-level triggers send one event per
-- user for a bulk CSV import instead of one per row.

begin;

set local lock_timeout = '5s';
set local statement_timeout = '30s';

do $preflight$
begin
  if pg_catalog.to_regprocedure('realtime.send(jsonb,text,text,boolean)') is null
    or pg_catalog.to_regprocedure('realtime.topic()') is null
    or pg_catalog.to_regprocedure('auth.uid()') is null then
    raise exception 'receipt Broadcast requires realtime.send, realtime.topic() and auth.uid()';
  end if;

  if not coalesce((
    select relrowsecurity
    from pg_catalog.pg_class
    where oid = pg_catalog.to_regclass('realtime.messages')
  ), false) then
    raise exception 'receipt Broadcast requires RLS on realtime.messages';
  end if;

  if not pg_catalog.has_function_privilege(
    'postgres',
    'realtime.send(jsonb,text,text,boolean)',
    'EXECUTE'
  ) then
    raise exception 'postgres cannot execute realtime.send(jsonb,text,text,boolean)';
  end if;

  -- Policies are combined with OR, so an unknown one could widen access.
  if exists (
    select 1
    from pg_catalog.pg_policies
    where schemaname = 'realtime'
      and tablename = 'messages'
      and policyname <> 'price-memo users can receive own private broadcasts'
  ) then
    raise exception 'receipt Broadcast requires review of existing realtime.messages policies';
  end if;
end
$preflight$;

create policy "receipt-manager users can receive own private broadcasts"
  on realtime.messages
  for select
  to authenticated
  using (
    extension = 'broadcast'
    and auth.uid() is not null
    and realtime.topic() = 'receipt-manager:user:' || auth.uid()::text
  );

-- SECURITY DEFINER because authenticated must not be able to send events.
create function public.broadcast_receipt_invalidation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user_ids uuid[];
  v_user_id uuid;
begin
  -- Each transition table exists only for the operations that have it.
  if tg_op = 'INSERT' then
    v_user_ids := array(select distinct n.user_id from new_rows as n);
  elsif tg_op = 'DELETE' then
    v_user_ids := array(select distinct o.user_id from old_rows as o);
  else
    v_user_ids := array(
      select o.user_id from old_rows as o
      union
      select n.user_id from new_rows as n
    );
  end if;

  foreach v_user_id in array v_user_ids loop
    -- A failed notification must never fail the user's own write.
    begin
      perform realtime.send(
        pg_catalog.jsonb_build_object(
          'table', tg_table_name,
          'operation', tg_op
        ),
        'receipt-manager-change',
        'receipt-manager:user:' || v_user_id::text,
        true
      );
    exception when others then
      raise warning 'receipt Broadcast failed for %.% operation % (SQLSTATE %)',
        tg_table_schema, tg_table_name, tg_op, sqlstate;
    end;
  end loop;

  return null;
end
$function$;

alter function public.broadcast_receipt_invalidation() owner to postgres;
revoke all on function public.broadcast_receipt_invalidation()
  from public, anon, authenticated, service_role;

-- Transition tables need a separate trigger for each operation.
do $triggers$
declare
  v_table text;
begin
  foreach v_table in array array[
    'receipts', 'receipt_items', 'csv_transactions', 'csv_presets', 'chat_messages'
  ] loop
    execute pg_catalog.format(
      'create trigger receipt_broadcast_insert after insert on public.%I
         referencing new table as new_rows
         for each statement execute function public.broadcast_receipt_invalidation()',
      v_table
    );
    execute pg_catalog.format(
      'create trigger receipt_broadcast_update after update on public.%I
         referencing old table as old_rows new table as new_rows
         for each statement execute function public.broadcast_receipt_invalidation()',
      v_table
    );
    execute pg_catalog.format(
      'create trigger receipt_broadcast_delete after delete on public.%I
         referencing old table as old_rows
         for each statement execute function public.broadcast_receipt_invalidation()',
      v_table
    );
  end loop;
end
$triggers$;

commit;
