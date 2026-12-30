\set ON_ERROR_STOP on

-- Run after receipt_data_deletion/setup.sql, which creates Auth and the tables.
create schema realtime;
create table realtime.messages (
  id bigint generated always as identity primary key,
  topic text not null,
  extension text not null,
  event text not null,
  payload jsonb not null,
  is_private boolean not null
);
alter table realtime.messages enable row level security;
create function realtime.topic()
returns text
language sql
stable
set search_path = ''
as $$
  select nullif(pg_catalog.current_setting('realtime.topic', true), '')
$$;
create function realtime.send(jsonb, text, text, boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $function$
begin
  if pg_catalog.current_setting('realtime.test_fail_send', true) = 'on' then
    raise exception 'intentional isolated send failure';
  end if;
  insert into realtime.messages (payload, event, topic, is_private, extension)
  values ($1, $2, $3, $4, 'broadcast');
end
$function$;

grant usage on schema realtime to anon, authenticated;
grant execute on function realtime.topic() to anon, authenticated;
grant select, insert on realtime.messages to anon, authenticated;
