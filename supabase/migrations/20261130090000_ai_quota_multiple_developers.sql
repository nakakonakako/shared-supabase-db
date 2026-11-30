-- Let the developer exception cover up to two Supabase accounts.
-- ai_quota.settings.developer_user_id becomes developer_user_ids uuid[] (at
-- most two, no NULL elements) on the same locked singleton row, so claims and
-- admin changes stay serialized. The existing developer is carried over.
-- claim_ai_request exempts every listed account from the unknown-usage
-- breaker and daily limits for all kinds; emergency stop, concurrency limits
-- and the measured monthly cap still apply. The admin functions keep their
-- names and arguments: change_developer now accepts add, remove and clear,
-- and preview/audit report a fingerprint of the whole set.
begin;

do $guard$
begin
  if session_user is distinct from current_user or current_user <> 'postgres' then
    raise exception 'migration requires the postgres session user';
  end if;
  if not (select rolsuper from pg_catalog.pg_roles where rolname = current_user)
     and (pg_catalog.pg_has_role(current_user, 'ai_quota_owner', 'USAGE')
       or pg_catalog.pg_has_role(current_user, 'ai_quota_owner', 'SET')
       or pg_catalog.pg_has_role(current_user, 'ai_quota_admin_owner', 'USAGE')
       or pg_catalog.pg_has_role(current_user, 'ai_quota_admin_owner', 'SET')) then
    raise exception 'migration user must not already have effective owner access';
  end if;
  if exists (
    select 1 from pg_catalog.pg_auth_members m
    join pg_catalog.pg_roles granted on granted.oid = m.roleid
    join pg_catalog.pg_roles member on member.oid = m.member
    join pg_catalog.pg_roles grantor on grantor.oid = m.grantor
    where granted.rolname in ('ai_quota_owner', 'ai_quota_admin_owner')
      and member.rolname = current_user
      and grantor.rolname = current_user
  ) then
    raise exception 'migration must not replace an existing owner membership grant';
  end if;
end
$guard$;

-- 1. Settings: add the list, carry the current developer over, replace the
--    claim, then remove the single-account column.
grant ai_quota_owner to current_user with set true, inherit false;
set local role ai_quota_owner;

alter table ai_quota.settings
  add column developer_user_ids uuid[] not null default '{}',
  add constraint developer_user_ids_bounded check (
    pg_catalog.array_ndims(developer_user_ids) is null
    or (pg_catalog.array_ndims(developer_user_ids) = 1
      and pg_catalog.cardinality(developer_user_ids) <= 2
      and pg_catalog.array_position(developer_user_ids, null) is null)
  );

update ai_quota.settings
set developer_user_ids = case when developer_user_id is null then '{}'::uuid[]
  else array[developer_user_id] end
where id = 1;

-- claim_ai_request: unchanged from 20261129120000 except the membership test.
create or replace function ai_quota.claim_ai_request(
  p_request_id uuid,
  p_user_id uuid,
  p_kind text
)
returns table (
  outcome text,
  reject_reason text,
  request_id uuid,
  user_id uuid,
  kind text,
  status text,
  lease_expires_at timestamptz,
  started_at timestamptz
)
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_settings ai_quota.settings%rowtype;
  v_now timestamptz;
  v_jst_day date;
  v_jst_month date;
  v_existing ai_quota.requests%rowtype;
  v_per_user integer;
  v_global_limit integer;
  v_daily_user_count bigint;
  v_daily_global_count bigint;
  v_active_user_count bigint;
  v_active_global_count bigint;
  v_month_cost bigint;
  v_unknown_count bigint;
  v_developer boolean := false;
begin
  if p_request_id is null or p_user_id is null or p_kind is null then
    raise exception using errcode = '22023', message = 'request id, user id, and kind are required';
  end if;
  if p_kind not in ('ocr', 'chat', 'csv_estimate') then
    raise exception using errcode = '22023', message = 'invalid ai request kind';
  end if;

  select s.* into v_settings
  from ai_quota.settings as s
  where s.id = 1
  for update;

  if not found then
    raise exception using errcode = 'P0001', message = 'ai quota settings missing';
  end if;

  v_now := pg_catalog.clock_timestamp();
  v_developer := p_user_id = any(v_settings.developer_user_ids);
  select b.jst_day, b.jst_month
    into v_jst_day, v_jst_month
  from ai_quota._jst_bounds(v_now) as b;

  select r.* into v_existing
  from ai_quota.requests as r
  where r.request_id = p_request_id;

  if found then
    if v_existing.user_id is distinct from p_user_id
       or v_existing.kind is distinct from p_kind then
      outcome := 'rejected';
      reject_reason := 'idempotency_conflict';
      request_id := v_existing.request_id;
      user_id := v_existing.user_id;
      kind := v_existing.kind;
      status := v_existing.status;
      lease_expires_at := v_existing.lease_expires_at;
      started_at := v_existing.started_at;
      return next;
      return;
    end if;

    outcome := 'idempotent';
    reject_reason := null;
    request_id := v_existing.request_id;
    user_id := v_existing.user_id;
    kind := v_existing.kind;
    status := v_existing.status;
    lease_expires_at := v_existing.lease_expires_at;
    started_at := v_existing.started_at;
    return next;
    return;
  end if;

  if v_settings.emergency_stop then
    outcome := 'rejected';
    reject_reason := 'emergency_stop';
    return next;
    return;
  end if;

  -- Expired workers may have consumed tokens before crashing. Record them as
  -- unknown. unknown_at is the lease expiry, so a lease that expired on an
  -- earlier JST day does not count toward today's breaker.
  update ai_quota.requests as r
  set status = 'unknown_usage',
      usage_available = false,
      input_tokens = null,
      output_tokens = null,
      thought_tokens = null,
      total_tokens = null,
      estimated_cost_micro_jpy = null,
      finished_at = v_now,
      unknown_at = r.lease_expires_at
  where r.status = 'active'
    and r.lease_expires_at <= v_now;

  v_unknown_count := ai_quota._unknown_usage_count(v_jst_day);
  if v_unknown_count >= v_settings.unknown_usage_breaker_threshold
     and not coalesce(v_developer, false) then
    outcome := 'rejected';
    reject_reason := 'unknown_usage_breaker';
    return next;
    return;
  end if;

  if not coalesce(v_developer, false) then
    select l.per_user, l.global_limit
      into v_per_user, v_global_limit
    from ai_quota._daily_limits(v_settings, p_kind) as l;

    select c.user_count, c.global_count
      into v_daily_user_count, v_daily_global_count
    from ai_quota._count_daily(p_user_id, p_kind, v_jst_day) as c;

    if v_daily_user_count >= v_per_user then
      outcome := 'rejected';
      reject_reason := 'daily_limit_user';
      return next;
      return;
    end if;

    if v_daily_global_count >= v_global_limit then
      outcome := 'rejected';
      reject_reason := 'daily_limit_global';
      return next;
      return;
    end if;
  end if;

  select a.user_active, a.global_active
    into v_active_user_count, v_active_global_count
  from ai_quota._count_active_leases(p_user_id, v_now) as a;

  if v_active_user_count >= v_settings.concurrent_limit_per_user then
    outcome := 'rejected';
    reject_reason := 'concurrency_user';
    return next;
    return;
  end if;

  if v_active_global_count >= v_settings.concurrent_limit_global then
    outcome := 'rejected';
    reject_reason := 'concurrency_global';
    return next;
    return;
  end if;

  v_month_cost := ai_quota._measured_month_cost_micro_jpy(v_jst_month);
  if v_month_cost >= v_settings.monthly_cost_cap_micro_jpy then
    outcome := 'rejected';
    reject_reason := 'monthly_cost_cap';
    return next;
    return;
  end if;

  insert into ai_quota.requests as r (
    request_id,
    user_id,
    kind,
    started_at,
    jst_day,
    jst_month,
    daily_limit_exempt,
    status,
    lease_expires_at,
    snapshot_model_id,
    snapshot_input_price_usd_per_million,
    snapshot_output_price_usd_per_million,
    snapshot_thought_price_usd_per_million,
    snapshot_fx_jpy_per_usd
  ) values (
    p_request_id,
    p_user_id,
    p_kind,
    v_now,
    v_jst_day,
    v_jst_month,
    coalesce(v_developer, false),
    'active',
    v_now + pg_catalog.make_interval(secs => v_settings.lease_duration_seconds),
    v_settings.model_id,
    v_settings.input_price_usd_per_million,
    v_settings.output_price_usd_per_million,
    v_settings.thought_price_usd_per_million,
    v_settings.fx_jpy_per_usd
  )
  returning r.* into v_existing;

  outcome := 'granted';
  reject_reason := null;
  request_id := v_existing.request_id;
  user_id := v_existing.user_id;
  kind := v_existing.kind;
  status := v_existing.status;
  lease_expires_at := v_existing.lease_expires_at;
  started_at := v_existing.started_at;
  return next;
end;
$function$;

-- The admin owner may read and change only the list.
revoke select (developer_user_id), update (developer_user_id) on ai_quota.settings from ai_quota_admin_owner;
alter table ai_quota.settings drop column developer_user_id;
grant select (developer_user_ids), update (developer_user_ids) on ai_quota.settings to ai_quota_admin_owner;

reset role;
revoke ai_quota_owner from current_user;

-- 2. Admin path: audit rows keep one row per run and record the whole set.
grant ai_quota_admin_owner to current_user with set true, inherit false;
set local role ai_quota_admin_owner;

alter table ai_quota_admin.operation_log
  add column before_user_ids uuid[],
  add column after_user_ids uuid[],
  drop constraint operation_log_operation_check,
  drop constraint operation_log_check,
  add constraint operation_log_operation_check
    check (operation in ('set', 'clear', 'add', 'remove')),
  add constraint operation_log_check check (
    -- Rows written before this migration (single account).
    (before_user_ids is null and after_user_ids is null and (
      (operation = 'set' and new_user_id is not null)
      or (operation = 'clear' and new_user_id is null)))
    -- Rows written by the list operations.
    or (before_user_ids is not null and after_user_ids is not null and (
      (operation = 'add' and new_user_id is not null and old_user_id is null)
      or (operation = 'remove' and old_user_id is not null and new_user_id is null)
      or (operation = 'clear' and old_user_id is null and new_user_id is null)))
  );

-- Fingerprint of a set: SHA-256 over the sorted member fingerprints, or
-- 'none' when empty. It differs from a single member's fingerprint.
create function ai_quota_admin.set_fingerprint(p_ids uuid[])
returns text language sql immutable set search_path = ''
as $function$
  select case when p_ids is null or pg_catalog.cardinality(p_ids) = 0 then 'none'
    else pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
      (select pg_catalog.string_agg(ai_quota_admin.fingerprint(m), ',' order by ai_quota_admin.fingerprint(m))
       from pg_catalog.unnest(p_ids) as m), 'UTF8')), 'hex') end;
$function$;
revoke all on function ai_quota_admin.set_fingerprint(uuid[]) from public, anon, authenticated, service_role, ai_quota_backend, ai_quota_admin_login;

-- Preview: '<set fingerprint>|<count>|<member fingerprints, sorted, comma separated>'.
-- Only fingerprints are exposed; stored account IDs never reach logs.
create or replace function ai_quota_admin.preview_developer(p_target text)
returns text language plpgsql security definer set search_path = ''
as $function$
declare expected text; actual text; v_ids uuid[];
begin
  if session_user <> 'ai_quota_admin_login' then raise exception 'invalid admin login'; end if;
  expected := case p_target
    when 'dev' then 'shared-supabase-db:target=dev;project_ref=irgahixsuvtopiwmtkku'
    when 'production' then 'shared-supabase-db:target=production;project_ref=fsrbddgyysssqzyullrc'
    else null end;
  select pg_catalog.shobj_description(d.oid, 'pg_database') into actual
    from pg_catalog.pg_database d where d.datname=pg_catalog.current_database();
  if expected is null or actual is distinct from expected then raise exception 'database identity mismatch'; end if;
  select s.developer_user_ids into v_ids from ai_quota.settings s where s.id=1;
  if not found then raise exception 'settings unavailable'; end if;
  return ai_quota_admin.set_fingerprint(v_ids) || '|' || pg_catalog.cardinality(v_ids)::text || '|'
    || coalesce((select pg_catalog.string_agg(ai_quota_admin.fingerprint(m), ',' order by ai_quota_admin.fingerprint(m))
       from pg_catalog.unnest(v_ids) as m), '');
end
$function$;

-- Audit reports set fingerprints for list rows and member fingerprints for
-- rows written before this migration.
create or replace function ai_quota_admin.audit_developer(p_target text, p_run_id bigint)
returns table (operation text, actor text, before_fingerprint text, after_fingerprint text, occurred_at timestamptz)
language plpgsql security definer set search_path = ''
as $function$
declare expected text; actual text;
begin
  if session_user <> 'ai_quota_admin_login' then raise exception 'invalid admin login'; end if;
  expected := case p_target
    when 'dev' then 'shared-supabase-db:target=dev;project_ref=irgahixsuvtopiwmtkku'
    when 'production' then 'shared-supabase-db:target=production;project_ref=fsrbddgyysssqzyullrc'
    else null end;
  select pg_catalog.shobj_description(d.oid, 'pg_database') into actual
    from pg_catalog.pg_database d where d.datname=pg_catalog.current_database();
  if expected is null or actual is distinct from expected then raise exception 'database identity mismatch'; end if;
  return query select a.operation, a.github_actor,
    case when a.before_user_ids is null then ai_quota_admin.fingerprint(a.old_user_id)
      else ai_quota_admin.set_fingerprint(a.before_user_ids) end,
    case when a.after_user_ids is null then ai_quota_admin.fingerprint(a.new_user_id)
      else ai_quota_admin.set_fingerprint(a.after_user_ids) end,
    a.occurred_at
    from ai_quota_admin.operation_log a where a.github_run_id=p_run_id and a.target=p_target;
end
$function$;

-- add: an eligible account not yet listed, while fewer than two are listed.
-- remove: a listed account (eligibility is not checked, so a deleted account
-- can still be removed). clear: remove every account (emergency revoke).
-- p_expected is the reviewed set fingerprint.
create or replace function ai_quota_admin.change_developer(
  p_target text, p_operation text, p_expected text, p_new uuid, p_actor text, p_run_id bigint
)
returns table (changed boolean, old_fingerprint text, new_fingerprint text)
language plpgsql
security definer
set search_path = ''
set lock_timeout = '3s'
as $function$
declare
  v_expected_marker text;
  v_actual_marker text;
  v_before uuid[];
  v_target_ids uuid[];
  v_after uuid[];
begin
  if session_user <> 'ai_quota_admin_login' then
    raise exception 'invalid admin login';
  end if;
  v_expected_marker := case p_target
    when 'dev' then 'shared-supabase-db:target=dev;project_ref=irgahixsuvtopiwmtkku'
    when 'production' then 'shared-supabase-db:target=production;project_ref=fsrbddgyysssqzyullrc'
    else null end;
  if v_expected_marker is null then raise exception 'invalid target'; end if;
  select pg_catalog.shobj_description(d.oid, 'pg_database') into v_actual_marker
    from pg_catalog.pg_database d where d.datname = pg_catalog.current_database();
  if v_actual_marker is distinct from v_expected_marker then raise exception 'database identity mismatch'; end if;
  if p_run_id is null or p_run_id <= 0 or p_actor is null or p_actor !~ '^[A-Za-z0-9][A-Za-z0-9-]{0,38}$' then
    raise exception 'invalid audit metadata';
  end if;
  if p_operation is null or p_operation not in ('add','remove','clear')
     or (p_operation in ('add','remove') and p_new is null) or (p_operation='clear' and p_new is not null) then
    raise exception 'invalid operation';
  end if;
  select s.developer_user_ids into v_before from ai_quota.settings s where s.id=1 for update;
  if not found then raise exception 'settings unavailable'; end if;
  if ai_quota_admin.set_fingerprint(v_before) is distinct from p_expected then raise exception 'settings changed since review'; end if;
  if p_operation = 'add' then
    if p_new = any(v_before) then raise exception 'account is already listed'; end if;
    if pg_catalog.cardinality(v_before) >= 2 then raise exception 'developer limit reached'; end if;
    if not ai_quota_auth_probe.is_valid_user(p_new) then
      raise exception 'account is unavailable or not eligible';
    end if;
    v_target_ids := v_before || p_new;
  elsif p_operation = 'remove' then
    if not (p_new = any(v_before)) then raise exception 'account is not listed'; end if;
    v_target_ids := pg_catalog.array_remove(v_before, p_new);
  else
    if pg_catalog.cardinality(v_before) = 0 then raise exception 'no change requested'; end if;
    v_target_ids := '{}'::uuid[];
  end if;
  update ai_quota.settings set developer_user_ids=v_target_ids where id=1 returning developer_user_ids into v_after;
  if v_after is distinct from v_target_ids then raise exception 'post-update mismatch'; end if;
  insert into ai_quota_admin.operation_log
    (github_run_id,target,operation,old_user_id,new_user_id,before_user_ids,after_user_ids,github_actor)
    values (p_run_id,p_target,p_operation,
      case when p_operation='remove' then p_new end,
      case when p_operation='add' then p_new end,
      v_before,v_after,p_actor);
  return query select true, ai_quota_admin.set_fingerprint(v_before), ai_quota_admin.set_fingerprint(v_after);
end
$function$;

reset role;
revoke ai_quota_admin_owner from current_user;

do $guard$
begin
  if exists (
    select 1 from pg_catalog.pg_auth_members m
    join pg_catalog.pg_roles granted on granted.oid = m.roleid
    join pg_catalog.pg_roles member on member.oid = m.member
    where granted.rolname in ('ai_quota_owner', 'ai_quota_admin_owner') and member.rolname = current_user
      and (m.set_option or m.inherit_option)
  ) then
    raise exception 'migration user retains effective owner access';
  end if;
end
$guard$;
commit;
