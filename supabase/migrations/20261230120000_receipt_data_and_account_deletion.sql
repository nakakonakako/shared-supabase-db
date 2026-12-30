-- Let an authenticated user remove their own receipt-manager data, or their
-- whole account. The account is shared with price-memo, so deleting it also
-- removes the price-memo data through the existing ON DELETE CASCADE keys.
-- ai_quota.requests is kept on purpose: usage and cost limits depend on it.

begin;

set local lock_timeout = '5s';
set local statement_timeout = '30s';

do $preflight$
begin
  if current_user <> 'postgres' then
    raise exception 'account deletion migration requires the postgres role';
  end if;
  if not exists (
    select 1 from pg_catalog.pg_roles
    where rolname = current_user and (rolsuper or rolbypassrls)
  ) then
    raise exception 'account deletion requires an RLS-bypassing owner';
  end if;
  if not pg_catalog.has_table_privilege(current_user, 'auth.users', 'DELETE') then
    raise exception 'account deletion requires DELETE on auth.users';
  end if;
end
$preflight$;

create function public.delete_my_receipt_data()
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

  delete from public.csv_presets as p
  where p.user_id = v_user_id;

  delete from public.chat_messages as m
  where m.user_id = v_user_id;
end
$function$;

-- SECURITY DEFINER because authenticated has no access to auth.users. It takes
-- no argument, so a caller can only ever delete the account in their own token.
create function public.delete_my_account()
returns void
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user_id uuid := auth.uid();
begin
  if v_user_id is null then
    raise exception using errcode = '28000', message = 'authentication required';
  end if;

  -- The receipt tables reference auth.users without ON DELETE CASCADE.
  perform public.delete_my_receipt_data();

  delete from auth.users as u
  where u.id = v_user_id;
end
$function$;

revoke all on function public.delete_my_receipt_data() from public, anon, service_role;
revoke all on function public.delete_my_account() from public, anon, service_role;
grant execute on function public.delete_my_receipt_data() to authenticated;
grant execute on function public.delete_my_account() to authenticated;

notify pgrst, 'reload schema';

commit;
