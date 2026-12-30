#!/usr/bin/env bash
# Disposable test for 20261230200000_receipt_store_categories.sql.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
: "${RECEIPT_STORE_CATEGORIES_TEST_DATABASE_URL:?Set RECEIPT_STORE_CATEGORIES_TEST_DATABASE_URL to a fresh disposable local PostgreSQL database named receipt_store_categories_test}"

python3 - <<'PY'
import os
from urllib.parse import urlparse

url = urlparse(os.environ["RECEIPT_STORE_CATEGORIES_TEST_DATABASE_URL"])
if url.hostname not in {"localhost", "127.0.0.1", "::1"}:
    raise SystemExit("Refusing SQL test: database host must be localhost or loopback.")
if url.path.lstrip("/") != "receipt_store_categories_test":
    raise SystemExit("Refusing SQL test: database must be named receipt_store_categories_test.")
PY

run_psql() {
  psql "$RECEIPT_STORE_CATEGORIES_TEST_DATABASE_URL" -X -v ON_ERROR_STOP=1 "$@"
}

is_fresh="$(run_psql -Atqc "
  select pg_catalog.current_database() = 'receipt_store_categories_test'
    and pg_catalog.to_regnamespace('auth') is null
    and pg_catalog.to_regnamespace('realtime') is null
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
run_psql -q -f supabase/tests/receipt_private_broadcast/setup.sql
# Same order as the hosted history, so that both apps' policies coexist.
run_psql -q -f supabase/migrations/20261018120000_price_memo_private_broadcast.sql
run_psql -q -f supabase/migrations/20261230120000_receipt_data_and_account_deletion.sql
run_psql -q -f supabase/migrations/20261230180000_receipt_private_broadcast.sql
# Hosted default privileges give the API roles CRUD on new tables.
run_psql -qc "alter default privileges for role postgres in schema public
  grant select, insert, update, delete on tables to anon, authenticated, service_role"
run_psql -q -f supabase/migrations/20261230200000_receipt_store_categories.sql

run_psql -q -f supabase/tests/receipt_store_categories/test.sql >/dev/null
echo "PASS: receipt store categories"
