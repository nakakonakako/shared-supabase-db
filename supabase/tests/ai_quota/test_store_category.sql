\set ON_ERROR_STOP on
-- After 20261230201000: background store categorization has its own daily
-- limits and per-user slot; every other limit covers all kinds together.
BEGIN;
DO $test$
DECLARE
  dev uuid := 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  u1 uuid := 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
  u2 uuid := 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
  sorting uuid;
  chatting uuid;
  s ai_quota.settings%ROWTYPE;
  r record;
BEGIN
  SELECT * INTO s FROM ai_quota.settings WHERE id = 1;
  IF s.store_category_daily_limit_per_user <> 20 OR s.store_category_daily_limit_global <> 50 THEN
    RAISE EXCEPTION 'unexpected default store_category limits';
  END IF;
  BEGIN
    UPDATE ai_quota.settings SET store_category_daily_limit_per_user = 0 WHERE id = 1;
    RAISE EXCEPTION 'a zero limit was accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  DELETE FROM ai_quota.requests;
  UPDATE ai_quota.settings SET emergency_stop = false, unknown_usage_breaker_threshold = 3,
    ocr_daily_limit_per_user = 20, ocr_daily_limit_global = 50,
    chat_daily_limit_per_user = 20, chat_daily_limit_global = 50,
    csv_estimate_daily_limit_per_user = 5, csv_estimate_daily_limit_global = 20,
    store_category_daily_limit_per_user = 2, store_category_daily_limit_global = 3,
    concurrent_limit_per_user = 1, concurrent_limit_global = 3,
    monthly_cost_cap_micro_jpy = 800000000, developer_user_ids = ARRAY[dev] WHERE id = 1;

  -- Chat works while stores are being sorted, but neither runs twice.
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), u1, 'store_category');
  IF r.outcome <> 'granted' OR r.kind <> 'store_category' THEN RAISE EXCEPTION 'sorting rejected: %', r.reject_reason; END IF;
  sorting := r.request_id;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), u1, 'chat');
  IF r.outcome <> 'granted' THEN RAISE EXCEPTION 'chat rejected while sorting: %', r.reject_reason; END IF;
  chatting := r.request_id;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), u1, 'store_category');
  IF r.reject_reason IS DISTINCT FROM 'concurrency_user' THEN RAISE EXCEPTION 'two sortings at once: %', r; END IF;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), u1, 'ocr');
  IF r.reject_reason IS DISTINCT FROM 'concurrency_user' THEN RAISE EXCEPTION 'chat and ocr at once: %', r; END IF;

  -- The global limit counts sorting too.
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), u2, 'ocr');
  IF r.outcome <> 'granted' THEN RAISE EXCEPTION 'third request rejected: %', r.reject_reason; END IF;
  PERFORM 1 FROM ai_quota.requests WHERE status = 'active' HAVING count(*) = 3;
  IF NOT FOUND THEN RAISE EXCEPTION 'expected three active requests'; END IF;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), u2, 'store_category');
  IF r.reject_reason IS DISTINCT FROM 'concurrency_global' THEN RAISE EXCEPTION 'global concurrency ignored: %', r; END IF;

  -- Daily limits: per user, then global; other kinds are unaffected.
  PERFORM ai_quota.finish_ai_request(sorting, true, true, 1, 1, 0);
  PERFORM ai_quota.finish_ai_request(chatting, true, true, 1, 1, 0);
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), u1, 'store_category');
  PERFORM ai_quota.finish_ai_request(r.request_id, true, true, 1, 1, 0);
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), u1, 'store_category');
  IF r.reject_reason IS DISTINCT FROM 'daily_limit_user' THEN RAISE EXCEPTION 'user daily limit ignored: %', r; END IF;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), u2, 'store_category');
  PERFORM ai_quota.finish_ai_request(r.request_id, true, true, 1, 1, 0);
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), u2, 'store_category');
  IF r.reject_reason IS DISTINCT FROM 'daily_limit_global' THEN RAISE EXCEPTION 'global daily limit ignored: %', r; END IF;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), u1, 'chat');
  IF r.outcome <> 'granted' THEN RAISE EXCEPTION 'chat used the sorting limit: %', r.reject_reason; END IF;
  PERFORM ai_quota.finish_ai_request(r.request_id, true, true, 1, 1, 0);

  -- Developers skip the daily limit; the cost cap and emergency stop still apply.
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev, 'store_category');
  IF r.outcome <> 'granted' THEN RAISE EXCEPTION 'developer rejected: %', r.reject_reason; END IF;
  PERFORM ai_quota.finish_ai_request(r.request_id, true, true, 1, 1, 0);
  UPDATE ai_quota.settings SET monthly_cost_cap_micro_jpy = 0 WHERE id = 1;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev, 'store_category');
  IF r.reject_reason IS DISTINCT FROM 'monthly_cost_cap' THEN RAISE EXCEPTION 'cost cap ignored: %', r; END IF;
  UPDATE ai_quota.settings SET emergency_stop = true WHERE id = 1;
  SELECT * INTO r FROM ai_quota.claim_ai_request(gen_random_uuid(), dev, 'store_category');
  IF r.reject_reason IS DISTINCT FROM 'emergency_stop' THEN RAISE EXCEPTION 'emergency stop ignored: %', r; END IF;

  BEGIN
    PERFORM ai_quota.claim_ai_request(gen_random_uuid(), u1, 'other');
    RAISE EXCEPTION 'unknown kind accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
END
$test$;
ROLLBACK;
