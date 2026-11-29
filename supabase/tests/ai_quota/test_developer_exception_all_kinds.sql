\set ON_ERROR_STOP on
-- After 20261129120000: the developer exception covers ocr, chat, and
-- csv_estimate. Other users and all non-daily limits are unchanged.
BEGIN;
DO $test$
DECLARE
  dev uuid := 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  other_user uuid := 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
  kinds text[] := ARRAY['ocr', 'chat', 'csv_estimate'];
  k text;
  r record;
  counts record;
  request uuid;
  day_jst date := (clock_timestamp() AT TIME ZONE 'Asia/Tokyo')::date;
  i integer;
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint AS ct
    JOIN pg_catalog.pg_class AS c ON c.oid = ct.conrelid
    JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
    WHERE n.nspname = 'ai_quota' AND c.relname = 'requests'
      AND ct.conname = 'daily_limit_exempt_ocr_only'
  ) THEN
    RAISE EXCEPTION 'OCR-only exemption constraint still exists';
  END IF;

  DELETE FROM ai_quota.requests;
  UPDATE ai_quota.settings SET emergency_stop = false,
    unknown_usage_breaker_threshold = 1,
    ocr_daily_limit_per_user = 1, ocr_daily_limit_global = 1,
    chat_daily_limit_per_user = 1, chat_daily_limit_global = 1,
    csv_estimate_daily_limit_per_user = 1, csv_estimate_daily_limit_global = 1,
    concurrent_limit_per_user = 10, concurrent_limit_global = 10,
    monthly_cost_cap_micro_jpy = 800000000, developer_user_id = dev WHERE id = 1;

  -- Every kind skips the personal and global daily limits and is snapshotted.
  FOREACH k IN ARRAY kinds LOOP
    FOR i IN 1..3 LOOP
      SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev, k);
      IF r.outcome IS DISTINCT FROM 'granted' THEN RAISE EXCEPTION 'developer % rejected at %: %', k, i, r.reject_reason; END IF;
      IF NOT (SELECT daily_limit_exempt FROM ai_quota.requests WHERE request_id = r.request_id) THEN
        RAISE EXCEPTION 'developer % missing exemption snapshot', k;
      END IF;
      PERFORM ai_quota.finish_ai_request(r.request_id, true, true, 10, 10, 0);
    END LOOP;
    SELECT * INTO counts FROM ai_quota._count_daily(dev, k, day_jst);
    IF counts.user_count <> 0 OR counts.global_count <> 0 THEN RAISE EXCEPTION 'developer % consumed daily quota', k; END IF;
    -- Normal users keep their own limits and are not charged for developer use.
    SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), other_user, k);
    IF r.outcome IS DISTINCT FROM 'granted' THEN RAISE EXCEPTION 'developer % use consumed the normal global limit', k; END IF;
    IF (SELECT daily_limit_exempt FROM ai_quota.requests WHERE request_id = r.request_id) THEN RAISE EXCEPTION 'normal % request exempted', k; END IF;
    PERFORM ai_quota.finish_ai_request(r.request_id, true, true, 1, 1, 0);
    SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), other_user, k);
    IF r.reject_reason IS DISTINCT FROM 'daily_limit_user' THEN RAISE EXCEPTION 'normal % daily limit not enforced', k; END IF;
  END LOOP;

  -- Unknown usage trips the breaker for normal users, never for the developer.
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev, 'csv_estimate');
  PERFORM ai_quota.finish_ai_request(r.request_id, false, false, NULL, NULL, NULL);
  IF NOT EXISTS (SELECT 1 FROM ai_quota.requests WHERE request_id = r.request_id AND status = 'unknown_usage') THEN
    RAISE EXCEPTION 'developer unknown usage not recorded';
  END IF;
  FOREACH k IN ARRAY kinds LOOP
    SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), other_user, k);
    IF r.reject_reason IS DISTINCT FROM 'unknown_usage_breaker' THEN RAISE EXCEPTION 'normal % bypassed breaker', k; END IF;
    SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev, k);
    IF r.outcome IS DISTINCT FROM 'granted' THEN RAISE EXCEPTION 'developer % blocked by breaker', k; END IF;
    request := r.request_id;
    SELECT * INTO r FROM ai_quota.claim_ai_request(request, dev, k);
    IF r.outcome IS DISTINCT FROM 'idempotent' THEN RAISE EXCEPTION 'developer % idempotency changed', k; END IF;
    PERFORM ai_quota.finish_ai_request(request, true, true, 1, 1, 0);
  END LOOP;

  -- Concurrency, monthly cap, and emergency stop still apply to every kind.
  FOREACH k IN ARRAY ARRAY['chat', 'csv_estimate'] LOOP
    SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev, k);
    request := r.request_id;
    UPDATE ai_quota.settings SET concurrent_limit_per_user = 1 WHERE id = 1;
    SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev, k);
    IF r.reject_reason IS DISTINCT FROM 'concurrency_user' THEN RAISE EXCEPTION 'developer % bypassed concurrency', k; END IF;
    UPDATE ai_quota.settings SET concurrent_limit_per_user = 10 WHERE id = 1;
    PERFORM ai_quota.finish_ai_request(request, true, true, 1, 1, 0);
    UPDATE ai_quota.settings SET monthly_cost_cap_micro_jpy = 1 WHERE id = 1;
    SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev, k);
    IF r.reject_reason IS DISTINCT FROM 'monthly_cost_cap' THEN RAISE EXCEPTION 'developer % bypassed monthly cap', k; END IF;
    UPDATE ai_quota.settings SET monthly_cost_cap_micro_jpy = 800000000, emergency_stop = true WHERE id = 1;
    SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev, k);
    IF r.reject_reason IS DISTINCT FROM 'emergency_stop' THEN RAISE EXCEPTION 'developer % bypassed emergency stop', k; END IF;
    UPDATE ai_quota.settings SET emergency_stop = false WHERE id = 1;
  END LOOP;

  -- Disabling the exception restores normal checks; history keeps its snapshot.
  UPDATE ai_quota.settings SET developer_user_id = NULL WHERE id = 1;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev, 'chat');
  IF r.reject_reason IS DISTINCT FROM 'unknown_usage_breaker' THEN RAISE EXCEPTION 'disabled exception still bypasses breaker'; END IF;
  IF (SELECT count(*) FROM ai_quota.requests WHERE daily_limit_exempt AND kind IN ('chat', 'csv_estimate')) = 0 THEN
    RAISE EXCEPTION 'historical chat/csv exemption snapshots lost';
  END IF;

  IF pg_catalog.has_column_privilege('ai_quota_backend', 'ai_quota.requests', 'daily_limit_exempt', 'UPDATE')
    OR pg_catalog.has_column_privilege('ai_quota_backend', 'ai_quota.settings', 'developer_user_id', 'UPDATE') THEN
    RAISE EXCEPTION 'backend can modify exemption';
  END IF;
  FOR i IN 1..3 LOOP
    IF pg_catalog.has_function_privilege((ARRAY['anon','authenticated','service_role'])[i], 'ai_quota.claim_ai_request(uuid,uuid,text)', 'EXECUTE') THEN
      RAISE EXCEPTION 'client can call claim_ai_request';
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS: developer exception covers ocr, chat, and csv_estimate';
END
$test$;
ROLLBACK;
