#!/usr/bin/env python3
"""Run the protected developer-exception operation through its dedicated DB role."""
from __future__ import annotations

import os
import hashlib
import re
import shutil
import subprocess
import sys
import uuid

from db_target_identity import EXPECTED_PROJECT_REFS

HOST = re.compile(r"^aws-[0-9]+-[a-z0-9-]+\.pooler\.supabase\.com$")
SHA = re.compile(r"^[0-9a-f]{40}$")
UNSUPPORTED_LIBPQ_OVERRIDES = (
    "PGHOSTADDR", "PGSERVICE", "PGSERVICEFILE", "PGPASSFILE", "PGOPTIONS",
    "PGTARGETSESSIONATTRS", "PGREQUIRESSL",
)

FINGERPRINT = re.compile(r"(?:none|[0-9a-f]{64})\Z")
MEMBER = re.compile(r"[0-9a-f]{64}\Z")
CHANGES = {"add", "remove", "clear"}
MEMBER_CHANGES = {"add", "remove"}
MAX_DEVELOPERS = 2
ACTOR = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]{0,38}\Z")


def validated_inputs(env: dict[str, str]) -> tuple[str, str, str, str, str, str, str]:
    target = env.get("DB_TARGET", "")
    operation = env.get("ADMIN_OPERATION", "")
    new_id = env.get("ADMIN_USER_ID", "")
    expected = env.get("ADMIN_EXPECTED", "")
    actor = env.get("GITHUB_ACTOR", "")
    run_id = env.get("GITHUB_RUN_ID", "")
    audit_run_id = env.get("ADMIN_AUDIT_RUN_ID", "")
    if target not in EXPECTED_PROJECT_REFS or operation not in {"preview", "audit"} | CHANGES:
        raise ValueError("invalid target or operation")
    if operation in MEMBER_CHANGES:
        try:
            parsed = uuid.UUID(new_id)
        except (ValueError, AttributeError):
            raise ValueError("invalid user ID") from None
        if str(parsed) != new_id or parsed.int == 0:
            raise ValueError("invalid user ID")
    elif new_id:
        raise ValueError("user ID must be empty for preview, clear and audit")
    if operation in {"preview", "audit"}:
        if expected:
            raise ValueError("expected fingerprint must be empty for preview")
    elif expected and not FINGERPRINT.fullmatch(expected):
        raise ValueError("invalid expected fingerprint")
    if not ACTOR.fullmatch(actor) or not re.fullmatch(r"[1-9][0-9]{0,17}", run_id):
        raise ValueError("invalid audit context")
    if operation == "audit":
        if not re.fullmatch(r"[1-9][0-9]{0,17}", audit_run_id):
            raise ValueError("audit run ID is required")
    elif audit_run_id:
        raise ValueError("audit run ID is only valid for audit")
    return target, operation, new_id, expected, actor, run_id, audit_run_id


def validate_connection(env: dict[str, str], target: str) -> None:
    ref = EXPECTED_PROJECT_REFS[target]
    expected_env = "development-db-apply" if target == "dev" else "production-db-apply"
    host = env.get("DB_POOLER_HOST", "")
    valid = (
        env.get("GITHUB_REF") == "refs/heads/main"
        and bool(SHA.fullmatch(env.get("GITHUB_SHA", "")))
        and env.get("DB_ENVIRONMENT") == expected_env
        and env.get("DB_PROJECT_REF") == ref
        and bool(HOST.fullmatch(host))
        and env.get("PGHOST") == host
        and env.get("PGPORT") == "5432"
        and env.get("PGDATABASE") == "postgres"
        and env.get("PGUSER") == f"ai_quota_admin_login.{ref}"
        and env.get("PGSSLMODE") == "require"
        and env.get("PGCONNECT_TIMEOUT") == "10"
        and bool(env.get("PGPASSWORD"))
        and not any(env.get(key) for key in UNSUPPORTED_LIBPQ_OVERRIDES)
    )
    if not valid:
        raise ValueError("unsafe or mismatched admin DB configuration")


PREVIEW_SQL = "BEGIN TRANSACTION READ ONLY; SET LOCAL statement_timeout='15s'; SELECT ai_quota_admin.preview_developer(:'target'); COMMIT;\n"
AUDIT_SQL = ("BEGIN TRANSACTION READ ONLY; SET LOCAL statement_timeout='15s'; "
             "SELECT operation || '|' || actor || '|' || before_fingerprint || '|' || after_fingerprint "
             "FROM ai_quota_admin.audit_developer(:'target', :'audit_run_id'::bigint); COMMIT;\n")
# Without a reviewed set fingerprint, the current one (first preview field) is read in the same statement.
# change_developer still locks the row and rejects the change if it differs by then.
CHANGE_SQL = ("BEGIN; SET LOCAL lock_timeout='3s'; SET LOCAL statement_timeout='15s'; "
              "SELECT old_fingerprint || '|' || new_fingerprint FROM ai_quota_admin.change_developer("
              ":'target', :'op', COALESCE(NULLIF(:'expected',''), "
              "pg_catalog.split_part(ai_quota_admin.preview_developer(:'target'), '|', 1)), "
              "NULLIF(:'user_id','')::uuid, :'actor', :'run_id'::bigint); COMMIT;\n")


def member_fingerprint(user_id: str) -> str:
    return hashlib.sha256(user_id.encode("ascii")).hexdigest()


def parse_preview(output: str) -> tuple[str, list[str]] | None:
    """Parse '<set fingerprint>|<count>|<member fingerprints>'."""
    parts = output.split("|")
    if len(parts) != 3 or not FINGERPRINT.fullmatch(parts[0]) or not re.fullmatch(r"[0-9]", parts[1]):
        return None
    members = parts[2].split(",") if parts[2] else []
    count = int(parts[1])
    if (count != len(members) or count > MAX_DEVELOPERS or not all(MEMBER.fullmatch(m) for m in members)
            or members != sorted(set(members)) or (count == 0) != (parts[0] == "none")):
        return None
    return parts[0], members


def run_sql(psql: str, env: dict[str, str], variables: dict[str, str], sql: str) -> subprocess.CompletedProcess[str] | None:
    args = [psql, "-X", "-w", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1"]
    for key, value in variables.items():
        args.extend(["-v", f"{key}={value}"])
    try:
        return subprocess.run(args, input=sql, capture_output=True, text=True, timeout=30, check=False, env=env)
    except (OSError, subprocess.SubprocessError, UnicodeError):
        return None


def verify_change(psql: str, env: dict[str, str], variables: dict[str, str], before: str, after: str) -> bool:
    """Read back the audit record of this run and the current value after COMMIT."""
    audit = run_sql(psql, env, {**variables, "audit_run_id": variables["run_id"]}, AUDIT_SQL)
    current = run_sql(psql, env, variables, PREVIEW_SQL)
    if audit is None or current is None or audit.returncode != 0 or current.returncode != 0:
        return False
    parsed = parse_preview(current.stdout.strip())
    if parsed is None or parsed[0] != after:
        return False
    members = parsed[1]
    op = variables["op"]
    if op == "add" and member_fingerprint(variables["user_id"]) not in members:
        return False
    if op == "remove" and member_fingerprint(variables["user_id"]) in members:
        return False
    if op == "clear" and members:
        return False
    return audit.stdout.strip() == "|".join((op, variables["actor"], before, after))


def main() -> int:
    env = dict(os.environ)
    try:
        target, op, new_id, expected, actor, run_id, audit_run_id = validated_inputs(env)
        if env.get("ADMIN_PREFLIGHT") != "1":
            validate_connection(env, target)
    except ValueError as exc:
        print(f"admin operation: {exc}", file=sys.stderr)
        return 2
    if env.get("ADMIN_PREFLIGHT") == "1":
        account = member_fingerprint(new_id) if new_id else "not applicable"
        reviewed = expected or ("current set, read in the approved job" if op in CHANGES else "not applicable")
        print(f"Target: {target}; operation: {op}; expected set: {reviewed}; account: {account}; audit run: {audit_run_id or 'not applicable'}; run: {run_id}")
        return 0
    psql = shutil.which("psql")
    if not psql:
        print("admin operation: psql unavailable", file=sys.stderr)
        return 2
    variables = {"target": target, "op": op, "user_id": new_id, "expected": expected, "actor": actor, "run_id": run_id, "audit_run_id": audit_run_id}
    sql = PREVIEW_SQL if op == "preview" else AUDIT_SQL if op == "audit" else CHANGE_SQL
    result = run_sql(psql, env, variables, sql)
    if result is None:
        print("admin operation: execution failed or outcome unknown; do not retry without review", file=sys.stderr)
        return 2
    if result.returncode != 0:
        print("admin operation: rejected or outcome unknown; inspect state before any retry", file=sys.stderr)
        return 2
    output = result.stdout.strip()
    parts = output.split("|")
    preview = parse_preview(output) if op == "preview" else None
    if (op == "preview" and preview is None) or (
        op == "audit" and (len(parts) != 4 or parts[0] not in {"set", "clear", "add", "remove"}
                           or not ACTOR.fullmatch(parts[1])
                           or not all(FINGERPRINT.fullmatch(p) for p in parts[2:]))
    ) or (
        op in CHANGES and (len(parts) != 2 or not all(FINGERPRINT.fullmatch(p) for p in parts)
                           or (expected and parts[0] != expected) or parts[0] == parts[1]
                           or (op == "clear" and parts[1] != "none"))
    ):
        print("admin operation: unexpected result; inspect state before any retry", file=sys.stderr)
        return 2
    if op == "preview":
        assert preview is not None
        print(f"current set fingerprint: {preview[0]}; accounts: {len(preview[1])}; "
              f"account fingerprints: {', '.join(preview[1]) or 'none'}")
    elif op == "audit":
        print(f"audit run: {audit_run_id}; operation: {parts[0]}; actor: {parts[1]}; before: {parts[2]}; after: {parts[3]}")
    else:
        print(f"change committed; before set fingerprint: {parts[0]}; after set fingerprint: {parts[1]}; run: {run_id}", flush=True)
        if not verify_change(psql, env, variables, parts[0], parts[1]):
            print("admin operation: change was committed but verification failed; do not retry; "
                  "run audit with this run ID and preview", file=sys.stderr)
            return 2
        print(f"verified: audit record for run {run_id} (actor: {actor}) and current value match")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
