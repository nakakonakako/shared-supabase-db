\set ON_ERROR_STOP on
-- After 20261130090000: up to two developer accounts share the exception.
BEGIN;
DO $test$
DECLARE
  dev_a uuid := 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  dev_b uuid := 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
  other_user uuid := 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
  kinds text[] := ARRAY['ocr', 'chat', 'csv_estimate'];
  k text;
  d uuid;
  r record;
  counts record;
  day_jst date := (clock_timestamp() AT TIME ZONE 'Asia/Tokyo')::date;
  i integer;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_attribute
    WHERE attrelid = 'ai_quota.settings'::regclass AND attname = 'developer_user_id' AND NOT attisdropped) THEN
    RAISE EXCEPTION 'single-account column still exists';
  END IF;

  -- The cap and element checks are enforced by the table itself.
  BEGIN
    UPDATE ai_quota.settings SET developer_user_ids = ARRAY[dev_a, dev_b, other_user] WHERE id = 1;
    RAISE EXCEPTION 'three developers accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE ai_quota.settings SET developer_user_ids = ARRAY[dev_a, NULL] WHERE id = 1;
    RAISE EXCEPTION 'NULL developer accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE ai_quota.settings SET developer_user_ids = ARRAY[ARRAY[dev_a], ARRAY[dev_b]] WHERE id = 1;
    RAISE EXCEPTION 'two-dimensional developer list accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  DELETE FROM ai_quota.requests;
  UPDATE ai_quota.settings SET emergency_stop = false,
    unknown_usage_breaker_threshold = 1,
    ocr_daily_limit_per_user = 1, ocr_daily_limit_global = 1,
    chat_daily_limit_per_user = 1, chat_daily_limit_global = 1,
    csv_estimate_daily_limit_per_user = 1, csv_estimate_daily_limit_global = 1,
    concurrent_limit_per_user = 10, concurrent_limit_global = 10,
    monthly_cost_cap_micro_jpy = 800000000, developer_user_ids = ARRAY[dev_a, dev_b] WHERE id = 1;

  -- Both developers skip the daily limits for every kind.
  FOREACH d IN ARRAY ARRAY[dev_a, dev_b] LOOP
    FOREACH k IN ARRAY kinds LOOP
      FOR i IN 1..2 LOOP
        SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), d, k);
        IF r.outcome IS DISTINCT FROM 'granted' THEN RAISE EXCEPTION 'developer % % rejected: %', d, k, r.reject_reason; END IF;
        IF NOT (SELECT daily_limit_exempt FROM ai_quota.requests WHERE request_id = r.request_id) THEN
          RAISE EXCEPTION 'developer % % missing exemption snapshot', d, k;
        END IF;
        PERFORM ai_quota.finish_ai_request(r.request_id, true, true, 1, 1, 0);
      END LOOP;
      SELECT * INTO counts FROM ai_quota._count_daily(d, k, day_jst);
      IF counts.user_count <> 0 OR counts.global_count <> 0 THEN RAISE EXCEPTION 'developer % consumed % quota', d, k; END IF;
    END LOOP;
  END LOOP;

  -- A non-member is limited as before.
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), other_user, 'chat');
  IF r.outcome IS DISTINCT FROM 'granted' OR (SELECT daily_limit_exempt FROM ai_quota.requests WHERE request_id = r.request_id) THEN
    RAISE EXCEPTION 'non-member treated as developer';
  END IF;
  PERFORM ai_quota.finish_ai_request(r.request_id, true, true, 1, 1, 0);
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), other_user, 'chat');
  IF r.reject_reason IS DISTINCT FROM 'daily_limit_user' THEN RAISE EXCEPTION 'non-member daily limit not enforced'; END IF;

  -- Unknown usage stops the non-member but not either developer.
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev_b, 'csv_estimate');
  PERFORM ai_quota.finish_ai_request(r.request_id, false, false, NULL, NULL, NULL);
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), other_user, 'ocr');
  IF r.reject_reason IS DISTINCT FROM 'unknown_usage_breaker' THEN RAISE EXCEPTION 'non-member bypassed breaker'; END IF;
  FOREACH d IN ARRAY ARRAY[dev_a, dev_b] LOOP
    SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), d, 'chat');
    IF r.outcome IS DISTINCT FROM 'granted' THEN RAISE EXCEPTION 'developer % blocked by breaker', d; END IF;
    PERFORM ai_quota.finish_ai_request(r.request_id, true, true, 1, 1, 0);
  END LOOP;

  -- Emergency stop and the monthly cap still apply to developers.
  UPDATE ai_quota.settings SET emergency_stop = true WHERE id = 1;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev_b, 'ocr');
  IF r.reject_reason IS DISTINCT FROM 'emergency_stop' THEN RAISE EXCEPTION 'developer bypassed emergency stop'; END IF;
  UPDATE ai_quota.settings SET emergency_stop = false, monthly_cost_cap_micro_jpy = 1 WHERE id = 1;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev_a, 'chat');
  IF r.reject_reason IS DISTINCT FROM 'monthly_cost_cap' THEN RAISE EXCEPTION 'developer bypassed monthly cap'; END IF;
  UPDATE ai_quota.settings SET monthly_cost_cap_micro_jpy = 800000000 WHERE id = 1;

  -- Removing one developer restores normal checks for that account only;
  -- earlier exemption snapshots are kept.
  UPDATE ai_quota.settings SET developer_user_ids = ARRAY[dev_a] WHERE id = 1;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev_b, 'ocr');
  IF r.reject_reason IS DISTINCT FROM 'unknown_usage_breaker' THEN RAISE EXCEPTION 'removed developer still exempt'; END IF;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev_a, 'ocr');
  IF r.outcome IS DISTINCT FROM 'granted' THEN RAISE EXCEPTION 'remaining developer lost exemption'; END IF;
  PERFORM ai_quota.finish_ai_request(r.request_id, true, true, 1, 1, 0);
  IF (SELECT count(*) FROM ai_quota.requests WHERE user_id = dev_b AND daily_limit_exempt) = 0 THEN
    RAISE EXCEPTION 'historical exemption snapshots lost';
  END IF;
  UPDATE ai_quota.settings SET developer_user_ids = '{}' WHERE id = 1;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev_a, 'ocr');
  IF r.reject_reason IS DISTINCT FROM 'unknown_usage_breaker' THEN RAISE EXCEPTION 'cleared list still exempts'; END IF;

  FOR i IN 1..4 LOOP
    IF pg_catalog.has_column_privilege((ARRAY['anon','authenticated','service_role','ai_quota_backend'])[i],
        'ai_quota.settings', 'developer_user_ids', 'UPDATE')
      OR pg_catalog.has_column_privilege((ARRAY['anon','authenticated','service_role','ai_quota_backend'])[i],
        'ai_quota.settings', 'developer_user_ids', 'SELECT') THEN
      RAISE EXCEPTION 'developer list exposed';
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS: up to two developers share the exception';
END
$test$;
ROLLBACK;
