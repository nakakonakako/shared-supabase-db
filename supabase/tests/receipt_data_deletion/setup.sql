\set ON_ERROR_STOP on

create role anon nologin;
create role authenticated nologin;
create role service_role nologin;

create schema auth;
create table auth.users (id uuid primary key);
create table auth.identities (
  id uuid primary key,
  user_id uuid not null references auth.users(id) on delete cascade
);
alter table auth.users enable row level security;
create function auth.uid()
returns uuid
language sql
stable
set search_path = ''
as $$
  select nullif(pg_catalog.current_setting('request.jwt.claim.sub', true), '')::uuid
$$;

-- Same keys as production: receipt tables do not cascade from auth.users.
create table public.receipts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id),
  unique (user_id, id)
);
create table public.receipt_items (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id),
  receipt_id uuid not null,
  unique (user_id, id),
  foreign key (user_id, receipt_id) references public.receipts(user_id, id) on delete cascade
);
create table public.csv_transactions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id)
);
create table public.csv_presets (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id)
);
create table public.chat_messages (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id)
);
create table public.price_folders (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  unique (user_id, id)
);
create table public.price_records (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  folder_id uuid not null,
  receipt_item_id uuid,
  foreign key (user_id, folder_id) references public.price_folders(user_id, id) on delete cascade,
  foreign key (user_id, receipt_item_id) references public.receipt_items(user_id, id)
    on delete set null (receipt_item_id)
);
create table public.price_memo_items (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  folder_id uuid not null,
  foreign key (user_id, folder_id) references public.price_folders(user_id, id) on delete cascade
);
create table public.price_stores (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade
);

-- No foreign key to auth.users, as in production.
create schema ai_quota;
create table ai_quota.requests (user_id uuid not null);

do $rls$
declare
  v_table text;
begin
  foreach v_table in array array[
    'receipts', 'receipt_items', 'csv_transactions', 'csv_presets', 'chat_messages',
    'price_folders', 'price_records', 'price_memo_items', 'price_stores'
  ] loop
    execute pg_catalog.format('alter table public.%I enable row level security', v_table);
    execute pg_catalog.format(
      'create policy owner_all on public.%I for all to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id)',
      v_table
    );
    execute pg_catalog.format('grant select, insert, update, delete on public.%I to authenticated', v_table);
  end loop;
end
$rls$;

grant usage on schema auth, public to anon, authenticated;
grant execute on function auth.uid() to anon, authenticated;
