"""Fail-closed input and workflow checks for the quota administrator."""
import contextlib
import hashlib
import importlib.util
import io
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
spec = importlib.util.spec_from_file_location('quota_admin', ROOT / 'scripts/manage-ai-quota-developer.py')
admin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(admin)


USER_A = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
USER_B = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'


def member_fp(user_id):
    return hashlib.sha256(user_id.encode()).hexdigest()


def set_fp(*user_ids):
    """Same as ai_quota_admin.set_fingerprint: SHA-256 over sorted member fingerprints."""
    if not user_ids:
        return 'none'
    return hashlib.sha256(','.join(sorted(member_fp(u) for u in user_ids)).encode()).hexdigest()


def preview(*user_ids):
    return f"{set_fp(*user_ids)}|{len(user_ids)}|{','.join(sorted(member_fp(u) for u in user_ids))}"


class AdminInputTests(unittest.TestCase):
    def setUp(self):
        self.env = {'DB_TARGET': 'dev', 'ADMIN_OPERATION': 'add', 'ADMIN_USER_ID': USER_A,
                    'ADMIN_EXPECTED': 'none', 'GITHUB_ACTOR': 'reviewer', 'GITHUB_RUN_ID': '123'}

    def test_valid_add_remove_and_clear(self):
        self.assertEqual(admin.validated_inputs(self.env)[1], 'add')
        self.env.update(ADMIN_OPERATION='remove', ADMIN_EXPECTED=set_fp(USER_A))
        self.assertEqual(admin.validated_inputs(self.env)[1], 'remove')
        self.env.update(ADMIN_OPERATION='clear', ADMIN_USER_ID='', ADMIN_EXPECTED='a' * 64)
        self.assertEqual(admin.validated_inputs(self.env)[1], 'clear')

    def test_invalid_inputs_fail_closed(self):
        for changes in ({'ADMIN_USER_ID': 'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA'},
                        {'ADMIN_USER_ID': '00000000-0000-0000-0000-000000000000'},
                        {'ADMIN_USER_ID': ''},
                        {'ADMIN_OPERATION': 'remove', 'ADMIN_USER_ID': ''},
                        {'ADMIN_OPERATION': 'clear'},
                        {'ADMIN_OPERATION': 'set'},
                        {'ADMIN_EXPECTED': 'stale'}, {'DB_TARGET': 'other'},
                        {'GITHUB_RUN_ID': '0'}, {'ADMIN_AUDIT_RUN_ID': '123'}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                admin.validated_inputs({**self.env, **changes})

    def test_expected_fingerprint_is_optional_for_changes(self):
        self.env['ADMIN_EXPECTED'] = ''
        self.assertEqual(admin.validated_inputs(self.env)[3], '')
        self.env.update(ADMIN_OPERATION='clear', ADMIN_USER_ID='')
        self.assertEqual(admin.validated_inputs(self.env)[3], '')

    def test_preview_format_is_strict(self):
        self.assertEqual(admin.parse_preview(preview()), ('none', []))
        self.assertEqual(admin.parse_preview(preview(USER_A, USER_B))[1], sorted([member_fp(USER_A), member_fp(USER_B)]))
        fa, fb = sorted([member_fp(USER_A), member_fp(USER_B)])
        for bad in ('none', f"{set_fp(USER_A)}|2|{member_fp(USER_A)}", f"{'a' * 64}|3|{fa},{fb},{fa}",
                    f"{set_fp(USER_A, USER_B)}|2|{fb},{fa}", f"none|1|{fa}", f"{'a' * 64}|0|"):
            with self.subTest(bad=bad):
                self.assertIsNone(admin.parse_preview(bad))

    def run_main(self, outputs, expected='', **env_changes):
        """Run main() against scripted psql results: (returncode, stdout) per call."""
        env = {**self.env, 'ADMIN_EXPECTED': expected, **env_changes}
        results = [subprocess.CompletedProcess([], code, out + '\n', 'private database detail') for code, out in outputs]
        out, err = io.StringIO(), io.StringIO()
        with patch.dict(admin.os.environ, env, clear=True), patch.object(admin, 'validate_connection'), \
             patch.object(admin.shutil, 'which', return_value='psql'), \
             patch.object(admin.subprocess, 'run', side_effect=results) as run, \
             contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = admin.main()
        self.assertNotIn('private database detail', out.getvalue() + err.getvalue())
        self.assertNotIn(USER_A, out.getvalue() + err.getvalue())
        self.assertNotIn(USER_B, out.getvalue() + err.getvalue())
        return code, out.getvalue(), err.getvalue(), run.call_count

    def test_change_verifies_audit_and_current_set(self):
        before, after = set_fp(USER_B), set_fp(USER_A, USER_B)
        code, out, _, calls = self.run_main(
            [(0, f'{before}|{after}'), (0, f'add|reviewer|{before}|{after}'), (0, preview(USER_A, USER_B))])
        self.assertEqual((code, calls), (0, 3))
        self.assertIn('change committed', out)
        self.assertIn('verified: audit record for run 123', out)
        code, out, _, _ = self.run_main(
            [(0, f'{after}|{before}'), (0, f'remove|reviewer|{after}|{before}'), (0, preview(USER_B))],
            ADMIN_OPERATION='remove')
        self.assertEqual(code, 0)
        code, out, _, _ = self.run_main(
            [(0, f'{before}|none'), (0, f'clear|reviewer|{before}|none'), (0, preview())],
            ADMIN_OPERATION='clear', ADMIN_USER_ID='')
        self.assertEqual(code, 0)

    def test_failed_verification_reports_committed_change(self):
        after = set_fp(USER_A)
        audit = f'add|reviewer|none|{after}'
        for name, tail in (('missing audit', [(0, ''), (0, preview(USER_A))]),
                           ('other actor', [(0, f'add|someone|none|{after}'), (0, preview(USER_A))]),
                           ('value changed', [(0, audit), (0, preview())]),
                           ('account missing from set', [(0, f'add|reviewer|none|{set_fp(USER_B)}'), (0, preview(USER_B))]),
                           ('audit query failed', [(2, ''), (0, preview(USER_A))])):
            with self.subTest(name):
                code, out, err, _ = self.run_main([(0, f'none|{after}'), *tail])
                self.assertEqual(code, 2)
                self.assertIn('change committed', out)
                self.assertIn('committed but verification failed', err)
                self.assertNotIn('verified:', out)

    def test_rejected_or_mismatched_change_is_not_verified(self):
        after = set_fp(USER_A)
        for outputs, expected in (([(3, '')], ''), ([(0, f"{'a' * 64}|{after}")], 'none'),
                                  ([(0, f'{after}|{after}')], '')):
            with self.subTest(outputs=outputs):
                code, out, _, calls = self.run_main(outputs, expected)
                self.assertEqual((code, calls), (2, 1))
                self.assertNotIn('change committed', out)

    def test_audit_requires_run_id(self):
        env = {**self.env, 'ADMIN_OPERATION': 'audit', 'ADMIN_USER_ID': '', 'ADMIN_EXPECTED': ''}
        with self.assertRaises(ValueError):
            admin.validated_inputs(env)
        env['ADMIN_AUDIT_RUN_ID'] = '123'
        self.assertEqual(admin.validated_inputs(env)[-1], '123')

    def test_workflow_uses_protected_environment_and_dedicated_credentials(self):
        workflow = (ROOT / '.github/workflows/ai-quota-developer-admin.yml').read_text()
        for required in ('workflow_dispatch:', 'scripts/check-writer-environment.py',
                         'development-db-apply', 'production-db-apply',
                         'ai_quota_admin_login.', 'DEV_AI_QUOTA_ADMIN_PASSWORD',
                         'PROD_AI_QUOTA_ADMIN_PASSWORD', 'scripts/assert-latest-main.py',
                         'manage-ai-quota-developer.py | tee -a "$GITHUB_STEP_SUMMARY"'):
            self.assertIn(required, workflow)
        self.assertNotIn('DB_WRITER_ENABLED', workflow)
        self.assertNotIn('SUPABASE_DB_PASSWORD', workflow)


if __name__ == '__main__':
    unittest.main()
