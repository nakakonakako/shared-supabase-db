#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
source scripts/lib/ai-quota-test-db-url.sh
DB="$AI_QUOTA_TEST_DATABASE_URL"
# Only the explicitly opted-in dedicated loopback cluster is allowed.
[[ "$(psql "$DB" -X -Atqc "SELECT pg_catalog.to_regnamespace('ai_quota') IS NULL")" == t ]]
[[ "$(psql "$DB" -X -Atqc "SELECT count(*)=0 FROM pg_catalog.pg_roles WHERE rolname IN ('ai_quota_owner','ai_quota_backend','ai_quota_admin_owner','ai_quota_admin_login')")" == t ]]
psql "$DB" -X -v ON_ERROR_STOP=1 -f supabase/tests/ai_quota/setup.sql >/dev/null
psql "$DB" -X -v ON_ERROR_STOP=1 <<'SQL' >/dev/null
CREATE ROLE migration_preflight_reader NOLOGIN;
CREATE SCHEMA auth;
CREATE TABLE auth.users (id uuid primary key, confirmed_at timestamptz, last_sign_in_at timestamptz,
  is_anonymous boolean, deleted_at timestamptz, banned_until timestamptz);
ALTER TABLE auth.users ENABLE ROW LEVEL SECURITY;
COMMENT ON DATABASE ai_quota_test IS 'shared-supabase-db:target=dev;project_ref=irgahixsuvtopiwmtkku';
SQL
psql "$DB" -X -v ON_ERROR_STOP=1 -f supabase/migrations/20261014120000_s1_06_ai_quota_foundation.sql >/dev/null
psql "$DB" -X -v ON_ERROR_STOP=1 -f supabase/migrations/20261111100000_ai_quota_developer_exception.sql >/dev/null
psql "$DB" -X -v ON_ERROR_STOP=1 -f supabase/migrations/20261112100000_ai_quota_admin_operations.sql >/dev/null
psql "$DB" -X -v ON_ERROR_STOP=1 <<'SQL' >/dev/null
INSERT INTO supabase_migrations.schema_migrations(version) VALUES ('20261014120000'),('20261111100000'),('20261112100000');
GRANT USAGE ON SCHEMA supabase_migrations, ai_quota TO migration_preflight_reader;
GRANT SELECT (version) ON supabase_migrations.schema_migrations TO migration_preflight_reader;
GRANT SELECT (id) ON ai_quota.settings TO migration_preflight_reader;
INSERT INTO auth.users VALUES
('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',now(),now(),false,NULL,NULL),
('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',now(),now(),true,NULL,NULL),
('cccccccc-cccc-4ccc-8ccc-cccccccccccc',now(),now(),false,NULL,now()+interval '1 day'),
('dddddddd-dddd-4ddd-8ddd-dddddddddddd',NULL,NULL,false,NULL,NULL);
SQL
psql "$DB" -X -v ON_ERROR_STOP=1 -c 'SET ROLE migration_preflight_reader' -f supabase/diagnostics/verify_s1_06_ai_quota_integrity.sql >/dev/null
psql "$DB" -X -v ON_ERROR_STOP=1 -c 'SET ROLE migration_preflight_reader' -f supabase/diagnostics/verify_ai_quota_admin_integrity.sql >/dev/null
ADMIN_DB="${DB/postgresql:\/\/postgres@/postgresql:\/\/ai_quota_admin_login@}"
[[ "$ADMIN_DB" != "$DB" ]]
admin() { psql "$ADMIN_DB" -X -w -q -A -t -v ON_ERROR_STOP=1 -c "$1"; }
expect_denied() { if admin "$1" >/dev/null 2>&1; then echo 'Expected operation to fail' >&2; exit 1; fi; }
[[ "$(admin "SELECT ai_quota_admin.preview_developer('dev')")" == none ]]
expect_denied "SELECT ai_quota_admin.preview_developer('production')"
expect_denied "SELECT * FROM ai_quota.settings"
expect_denied "SELECT * FROM ai_quota_admin.operation_log"
expect_denied "SELECT ai_quota_auth_probe.is_valid_user('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa')"
for bad in bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb cccccccc-cccc-4ccc-8ccc-cccccccccccc dddddddd-dddd-4ddd-8ddd-dddddddddddd eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee; do
  expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','set','none','$bad','tester',101)"
done
[[ "$(admin "SELECT changed FROM ai_quota_admin.change_developer('dev','set','none','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','tester',102)")" == t ]]
FINGERPRINT="$(printf '%s' 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa' | sha256sum | cut -d' ' -f1)"
[[ "$(admin "SELECT ai_quota_admin.preview_developer('dev')")" == "$FINGERPRINT" ]]
[[ "$(admin "SELECT operation || ':' || actor FROM ai_quota_admin.audit_developer('dev',102)")" == set:tester ]]
expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','clear','none',NULL,'tester',103)"
expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','clear','$FINGERPRINT',NULL,'tester',102)"
[[ "$(admin "SELECT changed FROM ai_quota_admin.change_developer('dev','clear','$FINGERPRINT',NULL,'tester',104)")" == t ]]
[[ "$(admin "SELECT ai_quota_admin.preview_developer('dev')")" == none ]]
[[ "$(psql "$DB" -X -Atqc 'SELECT count(*) FROM ai_quota_admin.operation_log')" == 2 ]]
# End to end through the script: one invocation changes, audits and re-reads the value.
script_run() {  # operation user_id expected run_id
  ADMIN_DB_URL="$ADMIN_DB" ADMIN_OPERATION="$1" ADMIN_USER_ID="$2" ADMIN_EXPECTED="$3" GITHUB_RUN_ID="$4" \
    GITHUB_ACTOR=tester DB_TARGET=dev python3 - <<'PY'
import importlib.util, os, sys
from pathlib import Path
from urllib.parse import urlparse
sys.path.insert(0, 'scripts')
spec = importlib.util.spec_from_file_location('admin', Path('scripts/manage-ai-quota-developer.py'))
admin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(admin)
url = urlparse(os.environ['ADMIN_DB_URL'])
os.environ.update(PGHOST=url.hostname, PGPORT=str(url.port or 5432), PGUSER=url.username, PGDATABASE=url.path.lstrip('/'))
admin.validate_connection = lambda env, target: None  # hosted-only guard; this cluster is disposable
raise SystemExit(admin.main())
PY
}
# The management script targets the list operations added by 20261130090000;
# it is exercised end to end after that migration below.
USER_A=aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa
echo 'PASS: bounded admin role, account checks, audit, identity, stale/replay and Reader diagnostics'

# --- 20261130090000: up to two developers ---------------------------------
USER_F=ffffffff-ffff-4fff-8fff-ffffffffffff
USER_G=99999999-9999-4999-8999-999999999999
psql "$DB" -X -v ON_ERROR_STOP=1 -q -c "INSERT INTO auth.users VALUES ('$USER_F',now(),now(),false,NULL,NULL),('$USER_G',now(),now(),false,NULL,NULL)"
# Start from one developer set with the old function, so the carry-over is exercised.
[[ "$(admin "SELECT changed FROM ai_quota_admin.change_developer('dev','set','none','$USER_A','tester',108)")" == t ]]
for m in 20261123180000_ai_quota_gemini_3_8_flash_settings 20261129120000_ai_quota_developer_exception_all_kinds 20261130090000_ai_quota_multiple_developers; do
  psql "$DB" -X -v ON_ERROR_STOP=1 -f "supabase/migrations/$m.sql" >/dev/null
done
psql "$DB" -X -v ON_ERROR_STOP=1 -q -c "INSERT INTO supabase_migrations.schema_migrations(version) VALUES ('20261123180000'),('20261129120000'),('20261130090000')"
psql "$DB" -X -v ON_ERROR_STOP=1 -c 'SET ROLE migration_preflight_reader' -f supabase/diagnostics/verify_s1_06_ai_quota_integrity.sql >/dev/null
psql "$DB" -X -v ON_ERROR_STOP=1 -c 'SET ROLE migration_preflight_reader' -f supabase/diagnostics/verify_ai_quota_admin_integrity.sql >/dev/null
[[ "$(psql "$DB" -X -Atqc 'SELECT developer_user_ids::text FROM ai_quota.settings WHERE id=1')" == "{$USER_A}" ]]
[[ "$(psql "$DB" -X -Atqc "SELECT count(*) FROM pg_catalog.pg_attribute WHERE attrelid='ai_quota.settings'::regclass AND attname='developer_user_id' AND NOT attisdropped")" == 0 ]]
psql "$DB" -X -v ON_ERROR_STOP=1 -f supabase/tests/ai_quota/test_multiple_developers.sql >/dev/null

fp() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
set_fp() {  # member UUIDs -> set fingerprint
  local fps; fps="$(for u in "$@"; do fp "$u"; done | sort | paste -sd, -)"
  printf '%s' "$fps" | sha256sum | cut -d' ' -f1
}
FP_A="$(fp "$USER_A")"; FP_F="$(fp "$USER_F")"
SET_A="$(set_fp "$USER_A")"; SET_AF="$(set_fp "$USER_A" "$USER_F")"; SET_F="$(set_fp "$USER_F")"
[[ "$SET_A" != "$FP_A" ]]
[[ "$(admin "SELECT ai_quota_admin.preview_developer('dev')")" == "$SET_A|1|$FP_A" ]]
# The single-account operation is gone; ineligible, duplicate and stale requests fail.
expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','set','$SET_A','$USER_F','tester',110)"
for bad in bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb cccccccc-cccc-4ccc-8ccc-cccccccccccc dddddddd-dddd-4ddd-8ddd-dddddddddddd eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee; do
  expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','add','$SET_A','$bad','tester',111)"
done
expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','add','$SET_A','$USER_A','tester',112)"
expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','add','$FP_A','$USER_F','tester',113)"
expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','add','$SET_A',NULL,'tester',114)"
expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','clear','$SET_A','$USER_A','tester',115)"
[[ "$(admin "SELECT old_fingerprint || '|' || new_fingerprint FROM ai_quota_admin.change_developer('dev','add','$SET_A','$USER_F','tester',116)")" == "$SET_A|$SET_AF" ]]
expected_members="$(printf '%s\n' "$FP_A" "$FP_F" | sort | paste -sd, -)"
[[ "$(admin "SELECT ai_quota_admin.preview_developer('dev')")" == "$SET_AF|2|$expected_members" ]]
[[ "$(admin "SELECT operation || '|' || actor || '|' || before_fingerprint || '|' || after_fingerprint FROM ai_quota_admin.audit_developer('dev',116)")" == "add|tester|$SET_A|$SET_AF" ]]
# Cap of two; replayed run IDs and unlisted removals fail.
expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','add','$SET_AF','$USER_G','tester',117)"
expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','remove','$SET_AF','$USER_G','tester',118)"
expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','remove','$SET_AF','$USER_A','tester',116)"
expect_denied "SELECT * FROM ai_quota_admin.change_developer('production','remove','$SET_AF','$USER_A','tester',119)"
# A banned account that is listed can still be removed.
psql "$DB" -X -v ON_ERROR_STOP=1 -q -c "UPDATE auth.users SET banned_until = now() + interval '1 day' WHERE id = '$USER_A'"
[[ "$(admin "SELECT new_fingerprint FROM ai_quota_admin.change_developer('dev','remove','$SET_AF','$USER_A','tester',120)")" == "$SET_F" ]]
psql "$DB" -X -v ON_ERROR_STOP=1 -q -c "UPDATE auth.users SET banned_until = NULL WHERE id = '$USER_A'"
[[ "$(admin "SELECT ai_quota_admin.preview_developer('dev')")" == "$SET_F|1|$FP_F" ]]
[[ "$(admin "SELECT operation || ':' || actor FROM ai_quota_admin.audit_developer('dev',102)")" == set:tester ]]
[[ "$(admin "SELECT after_fingerprint FROM ai_quota_admin.audit_developer('dev',102)")" == "$FINGERPRINT" ]]
[[ "$(admin "SELECT new_fingerprint FROM ai_quota_admin.change_developer('dev','clear','$SET_F',NULL,'tester',121)")" == none ]]
expect_denied "SELECT * FROM ai_quota_admin.change_developer('dev','clear','none',NULL,'tester',122)"
[[ "$(admin "SELECT ai_quota_admin.preview_developer('dev')")" == "none|0|" ]]
expect_denied "SELECT * FROM ai_quota.settings"
expect_denied "SELECT ai_quota_admin.set_fingerprint(ARRAY['$USER_A']::uuid[])"
# End to end through the script: one invocation changes, audits and re-reads the set.
script_run add "$USER_A" '' 123 | grep -q '^verified: audit record for run 123'
script_run add "$USER_F" "$SET_A" 124 | grep -q '^verified: audit record for run 124'
if script_run add "$USER_G" '' 125 >/dev/null 2>&1; then echo 'Expected the cap to stop a third account' >&2; exit 1; fi
if script_run remove "$USER_A" "$SET_A" 126 >/dev/null 2>&1; then echo 'Expected stale set fingerprint to fail' >&2; exit 1; fi
script_run preview '' '' 127 | grep -q "^current set fingerprint: $SET_AF; accounts: 2;"
script_run remove "$USER_A" '' 128 | grep -q '^verified: audit record for run 128'
script_run clear '' '' 129 | grep -q '^verified: audit record for run 129'
[[ "$(admin "SELECT ai_quota_admin.preview_developer('dev')")" == "none|0|" ]]
psql "$DB" -X -v ON_ERROR_STOP=1 -c 'SET ROLE migration_preflight_reader' -f supabase/diagnostics/verify_ai_quota_admin_integrity.sql >/dev/null
echo 'PASS: up to two developers, add/remove/clear, set fingerprints, carry-over, cap, legacy audit and script verification'

# --- 20261230201000: the 'store_category' kind ------------------------------
psql "$DB" -X -v ON_ERROR_STOP=1 -f supabase/migrations/20261230201000_ai_quota_store_category.sql >/dev/null
psql "$DB" -X -v ON_ERROR_STOP=1 -q -c "INSERT INTO supabase_migrations.schema_migrations(version) VALUES ('20261230201000')"
psql "$DB" -X -v ON_ERROR_STOP=1 -c 'SET ROLE migration_preflight_reader' -f supabase/diagnostics/verify_s1_06_ai_quota_integrity.sql >/dev/null
psql "$DB" -X -v ON_ERROR_STOP=1 -c 'SET ROLE migration_preflight_reader' -f supabase/diagnostics/verify_ai_quota_admin_integrity.sql >/dev/null
# The replaced claim still behaves the same for the existing kinds.
psql "$DB" -X -v ON_ERROR_STOP=1 -f supabase/tests/ai_quota/test_multiple_developers.sql >/dev/null
psql "$DB" -X -v ON_ERROR_STOP=1 -f supabase/tests/ai_quota/test_store_category.sql >/dev/null
echo 'PASS: store_category kind, its limits and its own concurrency slot'
