#!/usr/bin/env bash
# Disposable test for 20261230120000_receipt_data_and_account_deletion.sql.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
: "${RECEIPT_DATA_DELETION_TEST_DATABASE_URL:?Set RECEIPT_DATA_DELETION_TEST_DATABASE_URL to a fresh disposable local PostgreSQL database named receipt_data_deletion_test}"

python3 - <<'PY'
import os
from urllib.parse import urlparse

url = urlparse(os.environ["RECEIPT_DATA_DELETION_TEST_DATABASE_URL"])
if url.hostname not in {"localhost", "127.0.0.1", "::1"}:
    raise SystemExit("Refusing SQL test: database host must be localhost or loopback.")
if url.path.lstrip("/") != "receipt_data_deletion_test":
    raise SystemExit("Refusing SQL test: database must be named receipt_data_deletion_test.")
PY

run_psql() {
  psql "$RECEIPT_DATA_DELETION_TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 "$@"
}

is_fresh="$(run_psql -Atqc "
  select pg_catalog.current_database() = 'receipt_data_deletion_test'
    and pg_catalog.to_regnamespace('auth') is null
    and pg_catalog.to_regclass('public.receipts') is null
    and not exists (
      select 1 from pg_catalog.pg_roles
      where rolname in ('anon', 'authenticated', 'service_role')
    )
")"
if [[ "$is_fresh" != "t" ]]; then
  echo "Refusing SQL test: database or cluster is not fresh and disposable." >&2
  exit 1
fi

run_psql -q -f supabase/tests/receipt_data_deletion/setup.sql
run_psql -q -f supabase/migrations/20261230120000_receipt_data_and_account_deletion.sql

# Exact security mode, empty search_path, and EXECUTE for authenticated only.
attributes="$(run_psql -Atqc "
  select pg_catalog.count(*) = 2 and pg_catalog.bool_and(
    p.prosecdef = (p.proname = 'delete_my_account')
    and 'search_path=\"\"' = any (p.proconfig)
    and pg_catalog.pg_get_userbyid(p.proowner) = 'postgres'
    and pg_catalog.has_function_privilege('authenticated', p.oid, 'EXECUTE')
    and not pg_catalog.has_function_privilege('anon', p.oid, 'EXECUTE')
    and not pg_catalog.has_function_privilege('service_role', p.oid, 'EXECUTE')
    and not exists (select 1 from pg_catalog.aclexplode(p.proacl) as acl where acl.grantee = 0)
  )
  from pg_catalog.pg_proc as p
  where p.pronamespace = 'public'::regnamespace
    and p.proname in ('delete_my_receipt_data', 'delete_my_account')
    and p.pronargs = 0
")"
if [[ "$attributes" != "t" ]]; then
  echo "RPC security attributes or execute grants are incorrect." >&2
  exit 1
fi

run_psql -q -f supabase/tests/receipt_data_deletion/test.sql >/dev/null
echo "PASS: receipt data and account deletion"
