-- receipt-manager: remember one spending category per store name on card
-- statements. The app applies it when reading, so statement rows are never
-- rewritten and a choice covers past and future imports alike.

begin;

set local lock_timeout = '5s';
set local statement_timeout = '30s';

do $preflight$
begin
  if pg_catalog.to_regprocedure('public.broadcast_receipt_invalidation()') is null
    or pg_catalog.to_regprocedure('public.delete_my_receipt_data()') is null then
    raise exception 'store categories require the receipt Broadcast and data deletion functions';
  end if;
end
$preflight$;

create table public.receipt_store_categories (
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  store_name text not null,
  main_category text,
  is_manual boolean not null default false,
  created_at timestamptz not null default pg_catalog.now(),
  constraint receipt_store_categories_pkey primary key (user_id, store_name),
  constraint receipt_store_categories_store_name_length
    check (pg_catalog.char_length(store_name) between 1 and 200)
);

comment on column public.receipt_store_categories.store_name is
  'Store name as normalized by receipt-manager, matched against csv_transactions.store';
comment on column public.receipt_store_categories.main_category is
  'NULL = deliberately uncategorized (the AI could not tell, or the user chose so), so it is not asked again';
comment on column public.receipt_store_categories.is_manual is
  'true = chosen by the user; the app never replaces it with an AI answer';

alter table public.receipt_store_categories enable row level security;

create policy "Users can manage their own store categories"
  on public.receipt_store_categories
  for all
  to authenticated
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id);

revoke all on table public.receipt_store_categories
  from public, anon, authenticated, service_role;
grant select, insert, update, delete on table public.receipt_store_categories to authenticated;

create trigger receipt_broadcast_insert after insert on public.receipt_store_categories
  referencing new table as new_rows
  for each statement execute function public.broadcast_receipt_invalidation();
create trigger receipt_broadcast_update after update on public.receipt_store_categories
  referencing old table as old_rows new table as new_rows
  for each statement execute function public.broadcast_receipt_invalidation();
create trigger receipt_broadcast_delete after delete on public.receipt_store_categories
  referencing old table as old_rows
  for each statement execute function public.broadcast_receipt_invalidation();

-- Unchanged from 20261230120000 except the store categories. CREATE OR REPLACE
-- keeps the existing owner and EXECUTE grants; delete_my_account() calls it.
create or replace function public.delete_my_receipt_data()
returns void
language plpgsql
security invoker
set search_path = ''
as $function$
declare
  v_user_id uuid := auth.uid();
begin
  if v_user_id is null then
    raise exception using errcode = '28000', message = 'authentication required';
  end if;

  delete from public.receipt_items as i
  where i.user_id = v_user_id;

  delete from public.receipts as r
  where r.user_id = v_user_id;

  delete from public.csv_transactions as t
  where t.user_id = v_user_id;

  delete from public.receipt_store_categories as c
  where c.user_id = v_user_id;

  delete from public.csv_presets as p
  where p.user_id = v_user_id;

  delete from public.chat_messages as m
  where m.user_id = v_user_id;
end
$function$;

notify pgrst, 'reload schema';

commit;
