-- Add the AI request kind 'store_category' (receipt-manager sorts new card
-- statement stores into spending categories). It gets its own daily limits, and
-- because it runs in the background its own per-user concurrency slot, so chat
-- and receipt scanning are not rejected meanwhile. The global concurrency
-- limit, breaker, emergency stop and monthly cost cap still cover every kind.
begin;

set local lock_timeout = '5s';

do $guard$
begin
  if session_user is distinct from current_user then
    raise exception 'migration requires the session user';
  end if;
  if not (select rolsuper from pg_catalog.pg_roles where rolname = current_user)
     and (pg_catalog.pg_has_role(current_user, 'ai_quota_owner', 'USAGE')
       or pg_catalog.pg_has_role(current_user, 'ai_quota_owner', 'SET')) then
    raise exception 'migration user must not already have effective owner access';
  end if;
  if exists (
    select 1 from pg_catalog.pg_auth_members m
    join pg_catalog.pg_roles granted on granted.oid = m.roleid
    join pg_catalog.pg_roles member on member.oid = m.member
    join pg_catalog.pg_roles grantor on grantor.oid = m.grantor
    where granted.rolname = 'ai_quota_owner' and member.rolname = current_user
      and grantor.rolname = current_user
  ) then
    raise exception 'migration must not replace an existing owner membership grant';
  end if;
end
$guard$;

grant ai_quota_owner to current_user with set true, inherit false;
set local role ai_quota_owner;

alter table ai_quota.settings
  add column store_category_daily_limit_per_user integer not null default 20,
  add column store_category_daily_limit_global integer not null default 50,
  add constraint store_category_daily_limits_positive check (
    store_category_daily_limit_per_user > 0
    and store_category_daily_limit_global > 0
  );

alter table ai_quota.requests
  drop constraint requests_kind_valid,
  add constraint requests_kind_valid check (
    kind in ('ocr', 'chat', 'csv_estimate', 'store_category')
  );

create or replace function ai_quota._daily_limits(
  p_settings ai_quota.settings,
  p_kind text,
  out per_user integer,
  out global_limit integer
)
returns record
language plpgsql
immutable
set search_path = ''
as $function$
begin
  case p_kind
    when 'ocr' then
      per_user := p_settings.ocr_daily_limit_per_user;
      global_limit := p_settings.ocr_daily_limit_global;
    when 'chat' then
      per_user := p_settings.chat_daily_limit_per_user;
      global_limit := p_settings.chat_daily_limit_global;
    when 'csv_estimate' then
      per_user := p_settings.csv_estimate_daily_limit_per_user;
      global_limit := p_settings.csv_estimate_daily_limit_global;
    when 'store_category' then
      per_user := p_settings.store_category_daily_limit_per_user;
      global_limit := p_settings.store_category_daily_limit_global;
    else
      raise exception using errcode = '22023', message = 'invalid ai request kind';
  end case;
end;
$function$;

-- claim_ai_request: unchanged from 20261130090000 except the new kind and the
-- per-user concurrency count.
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
  if p_kind not in ('ocr', 'chat', 'csv_estimate', 'store_category') then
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

  select a.global_active
    into v_active_global_count
  from ai_quota._count_active_leases(p_user_id, v_now) as a;

  -- Store categorization runs in the background, so it and the requests the
  -- user is waiting for each have their own per-user limit.
  select pg_catalog.count(*)
    into v_active_user_count
  from ai_quota.requests as r
  where r.user_id = p_user_id
    and r.status = 'active'
    and r.lease_expires_at > v_now
    and (r.kind = 'store_category') = (p_kind = 'store_category');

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

reset role;
revoke ai_quota_owner from current_user;

do $guard$
begin
  if exists (
    select 1 from pg_catalog.pg_auth_members m
    join pg_catalog.pg_roles granted on granted.oid = m.roleid
    join pg_catalog.pg_roles member on member.oid = m.member
    where granted.rolname = 'ai_quota_owner' and member.rolname = current_user
      and (m.set_option or m.inherit_option)
  ) then
    raise exception 'migration user retains effective ai_quota_owner access';
  end if;
end
$guard$;
commit;
