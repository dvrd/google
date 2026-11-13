"""Offline controls only: private synthetic manifests and fake native processes."""
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import types
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location('google_qualification', Path(__file__).with_name('run.py'))
R = importlib.util.module_from_spec(SPEC); SPEC.loader.exec_module(R)


def outcome(ok=True, cells='Empty', effect='Response_Received'):
    return {'schema': 1, 'ok': ok, 'reason': 'None' if ok else 'Provider_Error',
            'provider_kind': 'None' if ok else 'HTTP_Failed', 'provider_status': 200 if ok else 0,
            'write_effect': effect, 'cells': cells, 'requests': 6, 'token_exchanges': 2,
            'trust_kind': 'None'}


class Tests(unittest.TestCase):
    def write(self, path, value):
        path.write_text(json.dumps(value)); path.chmod(0o600)

    def fixture(self, directory, write=False, executable=None):
        root = Path(directory)
        credential = root/'credential.json'; credential.write_text('fake-private-material'); credential.chmod(0o600)
        scope = root/'scope.json'
        self.write(scope, {'schema': 1, 'credential_file': str(credential),
            'spreadsheet_id': 'fixture_spreadsheet', 'drive_folder_id': 'fixture_folder',
            'allow_write': write})
        binary = root/'probe'
        binary.write_text(executable or '#!/bin/sh\nexit 0\n'); binary.chmod(0o700)
        return types.SimpleNamespace(scope=scope, binary=binary, state_dir=root/'state',
                                     command='run', live=True), credential

    def test_plan_does_not_open_credentials_or_run_native(self):
        with tempfile.TemporaryDirectory() as tmp:
            args, credential = self.fixture(tmp); credential.unlink()
            with mock.patch.object(R.subprocess, 'Popen', side_effect=AssertionError('no child')):
                result = R.prepare(args)
            self.assertEqual(result['phase'], 'PREPARED')
            self.assertFalse(result['qualified'])
            self.assertEqual((args.state_dir/'state.json').stat().st_mode & 0o777, 0o600)

    def test_strict_private_scope_rejects_unknown_keys_duplicates_and_placeholders(self):
        with tempfile.TemporaryDirectory() as tmp:
            args, _ = self.fixture(tmp)
            initial = json.loads(args.scope.read_text())
            for value in ({**initial, 'endpoint': 'https://evil.invalid'},
                          {**initial, 'allow_write': 1},
                          {**initial, 'spreadsheet_id': 'REPLACE_WITH_ID'},
                          {**initial, 'drive_folder_id': initial['spreadsheet_id']},
                          {**initial, 'credential_file': '../private.json'}):
                self.write(args.scope, value)
                with self.assertRaises(R.Failure): R.manifest(args.scope)
            args.scope.write_text('{"schema":1,"schema":1}'); args.scope.chmod(0o600)
            with self.assertRaises(R.Failure): R.manifest(args.scope)
            self.write(args.scope, initial); args.scope.chmod(0o644)
            with self.assertRaises(R.Failure): R.manifest(args.scope)

    def test_readonly_run_completes_without_any_write_action(self):
        with tempfile.TemporaryDirectory() as tmp:
            args, _ = self.fixture(tmp); R.prepare(args); actions = []
            def launch(args, state, action, deadline):
                actions.append(action); return outcome()
            result = R.run(args, launch)
            self.assertEqual(actions, ['read'])
            self.assertEqual(result['phase'], 'READ_ONLY_QUALIFIED')
            self.assertTrue(result['qualified'])

    def test_write_intent_precedes_call_and_cleanup_only_after_owned_write(self):
        with tempfile.TemporaryDirectory() as tmp:
            args, _ = self.fixture(tmp, True); R.prepare(args); actions = []
            def launch(args, state, action, deadline):
                durable = R.load_state(args.state_dir)
                self.assertEqual(durable['phase'], {'read': 'READ_INTENT', 'write': 'WRITE_INTENT',
                                                   'cleanup': 'CLEANUP_INTENT'}[action])
                actions.append(action)
                return outcome(cells='Owned' if action == 'write' else 'Empty')
            result = R.run(args, launch)
            self.assertEqual(actions, ['read', 'write', 'cleanup'])
            self.assertEqual(result['phase'], 'COMPLETE')

    def test_ambiguous_write_stops_then_reconciles_without_resend(self):
        with tempfile.TemporaryDirectory() as tmp:
            args, _ = self.fixture(tmp, True); R.prepare(args); actions = []
            def launch(args, state, action, deadline):
                actions.append(action)
                if action == 'write': return outcome(False, effect='Unknown')
                return outcome(cells='Owned' if action == 'reconcile' else 'Empty')
            result = R.run(args, launch)
            self.assertEqual(result['phase'], 'WRITE_INTENT')
            self.assertFalse(result['qualified'])
            with self.assertRaisesRegex(R.Failure, 'REQUIRES_REVIEW'): R.run(args, launch)
            args.command = 'reconcile'; reconciled = R.run(args, launch)
            self.assertEqual(reconciled['phase'], 'WRITTEN')
            args.command = 'cleanup'; cleared = R.run(args, launch)
            self.assertEqual(cleared['phase'], 'COMPLETE')
            self.assertEqual(actions.count('write'), 1)
            self.assertEqual(actions, ['read', 'write', 'reconcile', 'cleanup'])

    def test_crashed_launcher_preserves_unknown_intent_and_redacts_exception(self):
        with tempfile.TemporaryDirectory() as tmp:
            args, _ = self.fixture(tmp, True); R.prepare(args)
            def launch(args, state, action, deadline):
                if action == 'write': raise R.Failure('fake-private-material')
                return outcome()
            result = R.run(args, launch)
            self.assertEqual(result['phase'], 'WRITE_INTENT')
            self.assertNotIn('fake-private-material', json.dumps(result))
            self.assertNotIn('last_result', result)

    def test_scope_binary_live_opt_in_and_singleton_are_bound(self):
        with tempfile.TemporaryDirectory() as tmp:
            args, _ = self.fixture(tmp); R.prepare(args)
            args.live = False
            with self.assertRaisesRegex(R.Failure, 'LIVE_OPT_IN'): R.run(args)
            args.live = True
            with R.locked(args.state_dir):
                with self.assertRaises(BlockingIOError): R.run(args)
            args.binary.write_text('#!/bin/sh\nexit 1\n')
            with self.assertRaisesRegex(R.Failure, 'BINDING_MISMATCH'): R.run(args)

    def test_unknown_cleanup_needs_read_only_evidence_and_foreign_cells_stay_unknown(self):
        with tempfile.TemporaryDirectory() as tmp:
            args, _ = self.fixture(tmp, True); R.prepare(args)
            def launch(args, state, action, deadline):
                if action == 'cleanup': return outcome(False, effect='Unknown')
                return outcome(cells='Owned' if action == 'write' else 'Empty')
            result = R.run(args, launch)
            self.assertEqual(result['phase'], 'CLEANUP_INTENT')
            args.command = 'reconcile'
            result = R.run(args, lambda *_: outcome(False, cells='Foreign'))
            self.assertEqual(result['phase'], 'CLEANUP_INTENT')
            result = R.run(args, lambda *_: outcome(cells='Empty'))
            self.assertEqual(result['phase'], 'COMPLETE')

    def test_real_fake_process_output_limit_and_secret_text_are_not_persisted(self):
        with tempfile.TemporaryDirectory() as tmp:
            script = '#!'+sys.executable+'\nimport sys\nsys.stdout.write("fake-private-material"*2000)\n'
            args, _ = self.fixture(tmp, True, script); R.prepare(args)
            result = R.run(args)
            self.assertEqual(result['phase'], 'READ_INTENT')
            self.assertFalse(result['qualified'])
            self.assertNotIn('fake-private-material', (args.state_dir/'receipt.json').read_text())

    def test_scope_change_and_symlinks_are_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            args, _ = self.fixture(tmp); R.prepare(args)
            value = json.loads(args.scope.read_text()); value['spreadsheet_id'] = 'changed_fixture_sheet'
            self.write(args.scope, value)
            with self.assertRaisesRegex(R.Failure, 'BINDING_MISMATCH'): R.run(args)
            alias = Path(tmp)/'alias.json'; alias.symlink_to(args.scope)
            with self.assertRaises(OSError): R.manifest(alias)

    def test_false_success_without_owned_write_cannot_start_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            args, _ = self.fixture(tmp, True); R.prepare(args); actions = []
            def launch(args, state, action, deadline):
                actions.append(action); return outcome(cells='Empty')
            result = R.run(args, launch)
            self.assertEqual(result['phase'], 'WRITE_INTENT')
            self.assertEqual(result['reason'], 'NATIVE_EVIDENCE_INVALID')
            self.assertEqual(actions, ['read', 'write'])

    def test_real_stalled_child_is_stopped_at_the_outer_deadline(self):
        with tempfile.TemporaryDirectory() as tmp:
            script = '#!'+sys.executable+'\nimport time\ntime.sleep(10)\n'
            args, _ = self.fixture(tmp, False, script); R.prepare(args)
            started = time.monotonic()
            with self.assertRaisesRegex(R.Failure, 'NATIVE_DEADLINE'):
                R.native(args, R.load_state(args.state_dir), 'read', started+0.15)
            self.assertLess(time.monotonic()-started, 2)

    def test_acknowledged_write_is_retained_when_readback_or_cleanup_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            args, _ = self.fixture(tmp, True); R.prepare(args)
            def readback_failure(args, state, action, deadline):
                if action == 'write': return outcome(False, cells='Unverified')
                return outcome()
            result = R.run(args, readback_failure)
            self.assertEqual(result['phase'], 'WRITE_INTENT')
            self.assertEqual(result['write_result']['write_effect'], 'Response_Received')
            self.assertEqual(result['write_result']['cells'], 'Unverified')
            self.assertFalse(result['qualified'])
        with tempfile.TemporaryDirectory() as tmp:
            args, _ = self.fixture(tmp, True); R.prepare(args)
            def cleanup_failure(args, state, action, deadline):
                if action == 'cleanup': return outcome(False, cells='Unverified', effect='Not_Sent')
                return outcome(cells='Owned' if action == 'write' else 'Empty')
            result = R.run(args, cleanup_failure)
            self.assertEqual(result['phase'], 'CLEANUP_INTENT')
            self.assertEqual(result['write_result']['write_effect'], 'Response_Received')
            self.assertEqual(result['cleanup_result']['write_effect'], 'Not_Sent')
            self.assertFalse(result['qualified'])

    def test_typed_trust_failure_is_retained_but_unrecognized_text_is_redacted(self):
        for kind in ('Read_Failed', 'fake_private_trust_material'):
            with tempfile.TemporaryDirectory() as tmp:
                value = outcome(False, cells='Unverified', effect='Not_Sent')
                value.update(reason='Trust_Root_Error', provider_kind='None', trust_kind=kind,
                             requests=0, token_exchanges=0)
                script = '#!'+sys.executable+'\nimport sys\nprint('+repr(json.dumps(value))+')\nsys.exit(2)\n'
                args, _ = self.fixture(tmp, False, script); R.prepare(args)
                result = R.run(args)
                self.assertEqual(result['phase'], 'READ_INTENT')
                self.assertFalse(result['qualified'])
                if kind == 'Read_Failed':
                    self.assertEqual(result['last_result']['trust_kind'], 'Read_Failed')
                    self.assertEqual(result['last_result']['write_effect'], 'Not_Sent')
                else:
                    self.assertNotIn(kind, (args.state_dir/'receipt.json').read_text())


if __name__ == '__main__': unittest.main()
