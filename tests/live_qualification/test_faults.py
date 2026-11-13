"""Qualification-state fault controls; no provider or credential is contacted."""
import tempfile
import unittest
import test_runner as existing

R = existing.R


class FaultControls(unittest.TestCase):
    def test_denial_expiry_and_throttle_during_read_never_start_mutation_or_retry(self):
        for kind, status in [('Unauthorized', 401), ('Forbidden', 403), ('Rate_Limited', 429)]:
            with self.subTest(status=status), tempfile.TemporaryDirectory() as temporary:
                args, _ = existing.Tests().fixture(temporary, True)
                R.prepare(args)
                calls = []
                failure = {**existing.outcome(False, 'Unverified', 'Not_Sent'),
                           'provider_kind': kind, 'provider_status': status}
                def launch(args, state, action, deadline):
                    self.assertEqual(R.load_state(args.state_dir)['phase'], 'READ_INTENT')
                    calls.append(action)
                    return failure
                result = R.run(args, launch)
                self.assertEqual(calls, ['read'])
                self.assertEqual(result['phase'], 'READ_INTENT')
                self.assertFalse(result['qualified'])
                with self.assertRaisesRegex(R.Failure, 'REQUIRES_REVIEW'):
                    R.run(args, launch)
                args.command = 'cleanup'
                with self.assertRaisesRegex(R.Failure, 'NO_OWNED_CLEANUP'):
                    R.run(args, launch)
                self.assertEqual(calls, ['read'])
                self.assertNotIn('fake-private-material', (args.state_dir/'state.json').read_text())

    def test_acknowledged_write_denial_or_throttle_retains_original_intent_without_replay(self):
        for kind, status in [('Forbidden', 403), ('Rate_Limited', 429)]:
            with self.subTest(status=status), tempfile.TemporaryDirectory() as temporary:
                args, _ = existing.Tests().fixture(temporary, True)
                R.prepare(args)
                original = R.load_state(args.state_dir)['run_id']
                calls = []
                def launch(args, state, action, deadline):
                    calls.append(action)
                    if action == 'write':
                        return {**existing.outcome(False, 'Unverified'),
                                'provider_kind': kind, 'provider_status': status}
                    return existing.outcome()
                result = R.run(args, launch)
                self.assertEqual(result['phase'], 'WRITE_INTENT')
                self.assertEqual(result['write_result']['write_effect'], 'Response_Received')
                self.assertFalse(result['qualified'])
                with self.assertRaisesRegex(R.Failure, 'REQUIRES_REVIEW'):
                    R.run(args, launch)
                args.command = 'reconcile'
                reconciled = R.run(args, launch)
                self.assertEqual(reconciled['phase'], 'WRITE_INTENT')
                self.assertEqual(R.load_state(args.state_dir)['run_id'], original)
                self.assertEqual(calls, ['read', 'write', 'reconcile'])
