#!/usr/bin/env python3
"""Plan-first, finite Google sandbox qualification using only the native Odin SDK.

No resource creation, sharing changes, account discovery, mutation retry or key
printing. The private manifest authorizes one dedicated folder/spreadsheet pair.
"""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import selectors
import signal
import stat
import subprocess
import sys
import tempfile
import time

MAX_JSON = 16384
MAX_OUTPUT = 8192
TOTAL_SECONDS = 180
NATIVE_SECONDS = 90
ID = re.compile(r'[A-Za-z0-9_-]{8,200}')
RUN_ID = re.compile(r'[0-9a-f]{32}')
SCOPE_KEYS = {'schema', 'credential_file', 'spreadsheet_id', 'drive_folder_id', 'allow_write'}
RESULT_KEYS = {'schema', 'ok', 'reason', 'provider_kind', 'provider_status',
               'write_effect', 'cells', 'requests', 'token_exchanges', 'trust_kind'}
REASONS = {'None', 'Invalid_Arguments', 'Invalid_Scope', 'Credential_Error',
           'Request_Limit', 'Provider_Error', 'Resource_Mismatch', 'Foreign_Cell',
           'Write_Disabled', 'Response_Mismatch', 'Trust_Root_Error'}
PROVIDER_KINDS = {'None', 'Invalid_Config', 'Invalid_Credentials', 'Invalid_Private_Key',
                  'Invalid_Time', 'Invalid_Range', 'Invalid_Request', 'Invalid_Response',
                  'Allocation_Failed', 'Signing_Failed', 'Read_Failed', 'HTTP_Failed',
                  'Unauthorized', 'Forbidden', 'Rate_Limited', 'API_Failed'}
TRUST_KINDS = {'None', 'Invalid_State', 'Read_Failed', 'Bundle_Oversized', 'Invalid_PEM',
               'Invalid_Certificate', 'No_Certificates', 'Certificate_Limit', 'Allocation_Failed'}


class Failure(Exception): pass


def strict_json(data):
    def pairs(items):
        value = {}
        for key, item in items:
            if key in value: raise Failure('DUPLICATE_JSON_KEY')
            value[key] = item
        return value
    return json.loads(data, object_pairs_hook=pairs,
                      parse_constant=lambda _: (_ for _ in ()).throw(Failure('INVALID_JSON')))


def private_file(fd):
    value = os.fstat(fd)
    if (not stat.S_ISREG(value.st_mode) or value.st_uid != os.geteuid() or
            stat.S_IMODE(value.st_mode) != 0o600 or value.st_nlink != 1):
        raise Failure('PRIVATE_FILE_REQUIRED')


def read_path(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        private_file(fd)
        if os.fstat(fd).st_size > MAX_JSON: raise Failure('JSON_TOO_LARGE')
        data = os.read(fd, MAX_JSON+1)
        if len(data) > MAX_JSON: raise Failure('JSON_TOO_LARGE')
        return data
    finally: os.close(fd)


def manifest(path):
    if not path.is_absolute(): raise Failure('ABSOLUTE_PATH_REQUIRED')
    data = read_path(path)
    value = strict_json(data)
    if not isinstance(value, dict) or set(value) != SCOPE_KEYS:
        raise Failure('SCOPE_SCHEMA_INVALID')
    if type(value['schema']) is not int or value['schema'] != 1 or type(value['allow_write']) is not bool:
        raise Failure('SCOPE_SCHEMA_INVALID')
    for name in ('spreadsheet_id', 'drive_folder_id'):
        item = value[name]
        if not isinstance(item, str) or not ID.fullmatch(item) or 'replace' in item.lower():
            raise Failure('RESOURCE_ID_INVALID')
    if value['spreadsheet_id'] == value['drive_folder_id']: raise Failure('RESOURCE_IDS_MUST_DIFFER')
    credential = value['credential_file']
    if (not isinstance(credential, str) or not Path(credential).is_absolute() or
            len(credential) > 4096 or any(ord(c) < 32 for c in credential) or '..' in Path(credential).parts):
        raise Failure('CREDENTIAL_PATH_INVALID')
    return value, hashlib.sha256(data).hexdigest()


def atomic(directory, name, value):
    encoded = json.dumps(value, sort_keys=True, separators=(',', ':')).encode()
    if len(encoded) > MAX_JSON: raise Failure('STATE_TOO_LARGE')
    fd, temporary = tempfile.mkstemp(prefix='.qualification-', dir=directory)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(encoded); stream.flush(); os.fsync(stream.fileno())
        os.replace(temporary, directory/name)
        owner = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
        try: os.fsync(owner)
        finally: os.close(owner)
    finally: Path(temporary).unlink(missing_ok=True)


@contextlib.contextmanager
def locked(path):
    if not path.is_absolute(): raise Failure('ABSOLUTE_PATH_REQUIRED')
    path.mkdir(mode=0o700, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise Failure('PRIVATE_DIRECTORY_REQUIRED')
    fd = os.open(path/'owner.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        private_file(fd); fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally: os.close(fd)


def binary_hash(path):
    if not path.is_absolute(): raise Failure('ABSOLUTE_BINARY_REQUIRED')
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or not os.access(path, os.X_OK) or
                info.st_size > 128 << 20 or info.st_mode & 0o022):
            raise Failure('EXECUTABLE_REQUIRED')
        with os.fdopen(os.dup(fd), 'rb') as stream:
            return hashlib.file_digest(stream, 'sha256').hexdigest()
    finally: os.close(fd)


def load_state(directory):
    return strict_json(read_path(directory/'state.json'))


def receipt(directory, state, reason=None):
    value = {key: state[key] for key in ('run_id', 'scope_sha256', 'binary_sha256', 'phase')}
    value.update(schema=1, qualified=state['phase'] in ('READ_ONLY_QUALIFIED', 'COMPLETE'),
                 account_data_logged=False)
    if reason: value['reason'] = reason
    if state.get('last_result'): value['last_result'] = state['last_result']
    for name in ('write_result', 'cleanup_result'):
        if name in state: value[name] = state[name]
    atomic(directory, 'receipt.json', value)
    return value


def prepare(args):
    scope, digest = manifest(args.scope)
    binary = binary_hash(args.binary)
    with locked(args.state_dir):
        if (args.state_dir/'state.json').exists(): raise Failure('RUN_ALREADY_EXISTS')
        state = {'schema': 1, 'run_id': secrets.token_hex(16), 'scope_sha256': digest,
                 'binary_sha256': binary, 'binary': str(args.binary),
                 'phase': 'PREPARED', 'allow_write': scope['allow_write']}
        atomic(args.state_dir, 'state.json', state)
        return receipt(args.state_dir, state)


def stop(child):
    try: os.killpg(child.pid, signal.SIGKILL)
    except ProcessLookupError: pass
    child.wait(timeout=5)


def native(args, state, action, deadline):
    deadline = min(deadline, time.monotonic()+NATIVE_SECONDS)
    if binary_hash(Path(state['binary'])) != state['binary_sha256']:
        raise Failure('BINARY_CHANGED')
    # Native also rechecks this digest before parsing/loading credentials.
    if manifest(args.scope)[1] != state['scope_sha256']: raise Failure('SCOPE_CHANGED')
    argv = [state['binary'], '--scope', str(args.scope), '--run-id', state['run_id'],
            '--action', action, '--scope-sha256', state['scope_sha256']]
    env = {key: os.environ[key] for key in ('PATH', 'LANG', 'LC_ALL', 'TZ', 'TMPDIR') if key in os.environ}
    child = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, env=env, start_new_session=True)
    output = bytearray(); selector = selectors.DefaultSelector()
    selector.register(child.stdout, selectors.EVENT_READ)
    try:
        while selector.get_map():
            remaining = deadline-time.monotonic()
            if remaining <= 0: raise Failure('NATIVE_DEADLINE')
            for key, _ in selector.select(min(remaining, 1)):
                chunk = os.read(key.fd, 4096)
                if not chunk: selector.unregister(child.stdout); continue
                output.extend(chunk)
                if len(output) > MAX_OUTPUT: raise Failure('NATIVE_OUTPUT_LIMIT')
        code = child.wait(timeout=max(0.01, deadline-time.monotonic()))
        value = strict_json(output)
        if not isinstance(value, dict) or set(value) != RESULT_KEYS:
            raise Failure('NATIVE_RESULT_INVALID')
        if type(value['ok']) is not bool or code not in (0, 2) or value['ok'] != (code == 0):
            raise Failure('NATIVE_RESULT_INVALID')
        if value['reason'] not in REASONS or value['cells'] not in ('Unverified', 'Empty', 'Owned', 'Foreign'):
            raise Failure('NATIVE_RESULT_INVALID')
        if value['write_effect'] not in ('Unknown', 'Not_Sent', 'Response_Received'):
            raise Failure('NATIVE_RESULT_INVALID')
        if value['provider_kind'] not in PROVIDER_KINDS: raise Failure('NATIVE_RESULT_INVALID')
        if value['trust_kind'] not in TRUST_KINDS: raise Failure('NATIVE_RESULT_INVALID')
        for name in ('schema', 'provider_status', 'requests', 'token_exchanges'):
            if type(value[name]) is not int: raise Failure('NATIVE_RESULT_INVALID')
        if value['schema'] != 1 or not 0 <= value['requests'] <= 24 or not 0 <= value['token_exchanges'] <= 24:
            raise Failure('NATIVE_RESULT_INVALID')
        if not 0 <= value['provider_status'] <= 599: raise Failure('NATIVE_RESULT_INVALID')
        return value
    finally:
        selector.close(); stop(child); child.stdout.close()


def save_phase(args, state, phase, result=None):
    state['phase'] = phase
    if phase.endswith('_INTENT') and result is None: state.pop('last_result', None)
    if result is not None: state['last_result'] = result
    atomic(args.state_dir, 'state.json', state)


def perform(args, state, action, phase, success_phase, deadline, launcher):
    save_phase(args, state, phase)
    try: result = launcher(args, state, action, deadline)
    except (Failure, OSError, ValueError, TypeError, subprocess.SubprocessError):
        return receipt(args.state_dir, state, 'NATIVE_OUTCOME_UNKNOWN')
    if action in ('write', 'cleanup'): state[action+'_result'] = result
    if not result['ok']:
        save_phase(args, state, phase, result)
        return receipt(args.state_dir, state, 'NATIVE_ACTION_FAILED')
    expected = 'Owned' if action == 'write' else 'Empty' if action == 'cleanup' else None
    if result['cells'] not in ('Empty', 'Owned') or expected is not None and result['cells'] != expected:
        save_phase(args, state, phase, result)
        return receipt(args.state_dir, state, 'NATIVE_EVIDENCE_INVALID')
    save_phase(args, state, success_phase, result)
    return None


def run(args, launcher=native):
    if not args.live: raise Failure('LIVE_OPT_IN_REQUIRED')
    scope, digest = manifest(args.scope)
    # Metadata check only: the native SDK alone opens the credential content.
    fd = os.open(scope['credential_file'], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try: private_file(fd)
    finally: os.close(fd)
    with locked(args.state_dir):
        state = load_state(args.state_dir)
        if (state['scope_sha256'] != digest or state['allow_write'] is not scope['allow_write'] or
                binary_hash(Path(state['binary'])) != state['binary_sha256'] or
                not RUN_ID.fullmatch(state['run_id'])): raise Failure('RUN_BINDING_MISMATCH')
        deadline = time.monotonic()+TOTAL_SECONDS
        if args.command == 'reconcile': return reconcile(args, state, deadline, launcher)
        if args.command == 'cleanup':
            if state['phase'] != 'WRITTEN': raise Failure('NO_OWNED_CLEANUP')
            failed = perform(args, state, 'cleanup', 'CLEANUP_INTENT', 'COMPLETE', deadline, launcher)
            return failed or receipt(args.state_dir, state)
        if state['phase'] != 'PREPARED': raise Failure('RUN_REQUIRES_REVIEW')
        failed = perform(args, state, 'read', 'READ_INTENT', 'READ_VERIFIED', deadline, launcher)
        if failed: return failed
        if not scope['allow_write']:
            save_phase(args, state, 'READ_ONLY_QUALIFIED')
            return receipt(args.state_dir, state)
        failed = perform(args, state, 'write', 'WRITE_INTENT', 'WRITTEN', deadline, launcher)
        if failed: return failed
        failed = perform(args, state, 'cleanup', 'CLEANUP_INTENT', 'COMPLETE', deadline, launcher)
        return failed or receipt(args.state_dir, state)


def reconcile(args, state, deadline, launcher):
    phase = state['phase']
    if phase not in ('WRITE_INTENT', 'CLEANUP_INTENT', 'WRITTEN'):
        raise Failure('NO_RECONCILABLE_INTENT')
    result = launcher(args, state, 'reconcile', deadline)
    if result['ok']:
        if phase in ('WRITE_INTENT', 'WRITTEN') and result['cells'] == 'Owned':
            save_phase(args, state, 'WRITTEN', result)
        elif phase == 'CLEANUP_INTENT' and result['cells'] == 'Empty':
            save_phase(args, state, 'COMPLETE', result)
    return receipt(args.state_dir, state, 'READ_ONLY_RECONCILIATION')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('plan', 'run', 'reconcile', 'cleanup', 'status'))
    parser.add_argument('--scope', type=Path)
    parser.add_argument('--binary', type=Path)
    parser.add_argument('--state-dir', type=Path, required=True)
    parser.add_argument('--live', action='store_true')
    args = parser.parse_args()
    try:
        if args.command == 'status':
            with locked(args.state_dir): result = receipt(args.state_dir, load_state(args.state_dir))
        elif args.scope is None: raise Failure('SCOPE_REQUIRED')
        elif args.command == 'plan':
            if args.binary is None: raise Failure('BINARY_REQUIRED')
            result = prepare(args)
        else: result = run(args)
        print(json.dumps(result, separators=(',', ':')))
        return 0 if result['phase'] in ('PREPARED', 'READ_ONLY_QUALIFIED', 'COMPLETE', 'WRITTEN') else 2
    except (Failure, OSError, ValueError, TypeError, KeyError, RecursionError, subprocess.SubprocessError):
        print('{"schema":1,"phase":"FAILED","reason":"QUALIFICATION_GUARD_FAILED"}')
        return 2


if __name__ == '__main__': sys.exit(main())
