#!/usr/bin/env bash
# Disposable test for 20261230130000_receipt_and_statement_include_in_totals.sql.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$repo_root"
: "${RECEIPT_TOTALS_SCHEMA_TEST_DATABASE_URL:?Set RECEIPT_TOTALS_SCHEMA_TEST_DATABASE_URL to a fresh disposable PostgreSQL 17 receipt_totals_schema_test database}"

mapfile -t pg_config < <(python3 - <<'PY'
import os
from urllib.parse import urlparse

target = urlparse(os.environ["RECEIPT_TOTALS_SCHEMA_TEST_DATABASE_URL"])
if target.hostname not in {"localhost", "127.0.0.1", "::1"}:
    raise SystemExit("Refusing receipt-totals schema test: host must be localhost or loopback")
if target.path.lstrip("/") != "receipt_totals_schema_test" or target.username != "postgres":
    raise SystemExit("Refusing receipt-totals schema test: use the disposable receipt_totals_schema_test database as postgres")
for value in (target.hostname or "", str(target.port or 5432), target.path.lstrip("/"), target.username or "", target.password or ""):
    print(value)
PY
)
export PGHOST="${pg_config[0]}" PGPORT="${pg_config[1]}" PGDATABASE="${pg_config[2]}"
export PGUSER="${pg_config[3]}" PGPASSWORD="${pg_config[4]}" PGSSLMODE=disable PGCONNECT_TIMEOUT=5

database_name="$(psql -X -w -v ON_ERROR_STOP=1 -Atqc 'SELECT current_database()')"
server_version="$(psql -X -w -v ON_ERROR_STOP=1 -Atqc 'SHOW server_version_num')"
if [[ "$database_name" != receipt_totals_schema_test || "$server_version" -lt 170000 || "$server_version" -ge 180000 ]]; then
  echo "Refusing receipt-totals schema test: expected the dedicated PostgreSQL 17 database." >&2
  exit 1
fi
fresh="$(psql -X -w -v ON_ERROR_STOP=1 -Atqc "
  SELECT pg_catalog.to_regnamespace('auth') IS NULL
    AND pg_catalog.to_regclass('public.receipts') IS NULL
    AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname IN ('anon', 'authenticated'))
")"
if [[ "$fresh" != t ]]; then
  echo "Refusing receipt-totals schema test: database is not fresh and disposable." >&2
  exit 1
fi

# The parts of receipts / csv_transactions that receipt-manager relies on.
psql -X -w -v ON_ERROR_STOP=1 -q <<'SQL'
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE SCHEMA auth;
CREATE TABLE auth.users (id uuid PRIMARY KEY);
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULL::uuid $$;

CREATE TABLE public.receipts (
  id uuid PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  date date NOT NULL,
  store_name text NOT NULL,
  total_amount integer NOT NULL,
  payment_method text,
  created_at timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT receipts_user_id_id_key UNIQUE (user_id, id)
);
CREATE TABLE public.csv_transactions (
  id uuid PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  date date NOT NULL,
  store text NOT NULL,
  price integer NOT NULL,
  created_at timestamp with time zone NOT NULL DEFAULT now()
);
ALTER TABLE public.receipts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.csv_transactions ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Users can view own receipts" ON public.receipts FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "Users can view own csv_transactions" ON public.csv_transactions FOR SELECT USING (auth.uid() = user_id);
REVOKE ALL ON TABLE public.receipts, public.csv_transactions FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.receipts, public.csv_transactions TO authenticated;

INSERT INTO auth.users (id) VALUES ('00000000-0000-4000-8000-000000000001');
INSERT INTO public.receipts (id, user_id, date, store_name, total_amount, payment_method) VALUES
  ('10000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000001', '2026-11-01', 'Cash store', 500, 'cash'),
  ('10000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-000000000001', '2026-11-02', 'Card store', 900, 'cashless');
INSERT INTO public.csv_transactions (id, user_id, date, store, price) VALUES
  ('20000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000001', '2026-11-03', 'Card store', 900);
SQL

psql -X -w -v ON_ERROR_STOP=1 -q -f supabase/migrations/20261230130000_receipt_and_statement_include_in_totals.sql

state="$(psql -X -w -v ON_ERROR_STOP=1 -Atqc "
  SELECT
    -- Existing rows are untouched and NULL (automatic).
    (SELECT count(*) = 2 AND bool_and(include_in_totals IS NULL) FROM public.receipts)
    AND (SELECT count(*) = 1 AND bool_and(include_in_totals IS NULL) FROM public.csv_transactions)
    -- Nullable, no default.
    AND (SELECT a.atttypid = 'boolean'::regtype AND NOT a.attnotnull AND NOT a.atthasdef
         FROM pg_catalog.pg_attribute a WHERE a.attrelid = 'public.receipts'::regclass AND a.attname = 'include_in_totals')
    AND (SELECT a.atttypid = 'boolean'::regtype AND NOT a.attnotnull AND NOT a.atthasdef
         FROM pg_catalog.pg_attribute a WHERE a.attrelid = 'public.csv_transactions'::regclass AND a.attname = 'include_in_totals')
    AND pg_catalog.col_description('public.receipts'::regclass,
          (SELECT attnum FROM pg_catalog.pg_attribute WHERE attrelid = 'public.receipts'::regclass AND attname = 'include_in_totals')) IS NOT NULL
    AND pg_catalog.col_description('public.csv_transactions'::regclass,
          (SELECT attnum FROM pg_catalog.pg_attribute WHERE attrelid = 'public.csv_transactions'::regclass AND attname = 'include_in_totals')) IS NOT NULL
    -- RLS, policies and grants unchanged; the new columns are covered by table grants.
    AND (SELECT bool_and(relrowsecurity) FROM pg_catalog.pg_class WHERE oid IN ('public.receipts'::regclass, 'public.csv_transactions'::regclass))
    AND (SELECT count(*) = 2 FROM pg_catalog.pg_policy WHERE polrelid IN ('public.receipts'::regclass, 'public.csv_transactions'::regclass))
    AND pg_catalog.has_column_privilege('authenticated', 'public.receipts', 'include_in_totals', 'UPDATE')
    AND pg_catalog.has_column_privilege('authenticated', 'public.csv_transactions', 'include_in_totals', 'UPDATE')
    AND NOT pg_catalog.has_column_privilege('anon', 'public.receipts', 'include_in_totals', 'SELECT')
    AND NOT pg_catalog.has_column_privilege('anon', 'public.csv_transactions', 'include_in_totals', 'SELECT')
")"
[[ "$state" == t ]] || { echo "Column shape, existing rows, RLS or grants are not as expected." >&2; exit 1; }

psql -X -w -v ON_ERROR_STOP=1 -q <<'SQL'
UPDATE public.receipts SET include_in_totals = true WHERE id = '10000000-0000-4000-8000-000000000002';
UPDATE public.receipts SET include_in_totals = NULL WHERE id = '10000000-0000-4000-8000-000000000002';
UPDATE public.csv_transactions SET include_in_totals = false WHERE id = '20000000-0000-4000-8000-000000000001';
UPDATE public.csv_transactions SET include_in_totals = NULL WHERE id = '20000000-0000-4000-8000-000000000001';
-- The running app inserts without the new columns.
INSERT INTO public.csv_transactions (id, user_id, date, store, price) VALUES
  ('20000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-000000000001', '2026-11-04', 'Cafe', 450);
SQL

python3 - <<'PY'
import json
import os

from scripts.db_contract import validate_contract, verify_catalog

# receipt-manager's next contract (1.2.0) lists the new columns.
contract = validate_contract({
    "format_version": 1,
    "app_id": "receipt-manager",
    "contract_version": "1.2.0",
    "capabilities": {
        "tables": [
            {
                "schema": "public", "name": "receipts", "relation_kind": "table",
                "columns": [
                    {"name": "id", "type": "uuid", "nullable": False},
                    {"name": "payment_method", "type": "text", "nullable": True},
                    {"name": "include_in_totals", "type": "boolean", "nullable": True},
                ],
                "constraints": [{"kind": "primary_key", "columns": ["id"]}],
                "rls": {"enabled": True, "forced": False, "policies": [
                    {"name": "Users can view own receipts", "command": "SELECT", "roles": ["public"]}]},
                "privileges": [{"role": "authenticated", "allow": ["SELECT", "INSERT", "UPDATE", "DELETE"],
                                "deny": ["TRUNCATE", "REFERENCES", "TRIGGER", "MAINTAIN"]}],
            },
            {
                "schema": "public", "name": "csv_transactions", "relation_kind": "table",
                "columns": [
                    {"name": "id", "type": "uuid", "nullable": False},
                    {"name": "include_in_totals", "type": "boolean", "nullable": True},
                ],
                "constraints": [{"kind": "primary_key", "columns": ["id"]}],
                "rls": {"enabled": True, "forced": False, "policies": [
                    {"name": "Users can view own csv_transactions", "command": "SELECT", "roles": ["public"]}]},
                "privileges": [{"role": "authenticated", "allow": ["SELECT", "INSERT", "UPDATE", "DELETE"],
                                "deny": ["TRUNCATE", "REFERENCES", "TRIGGER", "MAINTAIN"]}],
            },
        ],
        "functions": [],
        "auth": {"foreign_keys": [], "functions": []},
    },
})
results = verify_catalog(contract, env=os.environ.copy())
failed = [result.label for result in results if not result.passed]
if failed:
    raise SystemExit(f"receipt-manager 1.2.0 contract fragment failed: {json.dumps(failed, ensure_ascii=False)}")
print(f"PASS: receipt-manager 1.2.0 contract fragment ({len(results)} catalog assertions)")
PY

echo 'PASS: include_in_totals on receipts and csv_transactions is a nullable addition that keeps rows, RLS and grants'
