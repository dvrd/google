#!/usr/bin/env python3
"""Verify the documented dependency closure without application-private helpers."""
import argparse
import pathlib
import shutil
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--odin', required=True, help='Compiler with its matching standard library')
args = parser.parse_args()
compiler = str(pathlib.Path(args.odin).resolve())
source = pathlib.Path(__file__).resolve().parents[2]
packages = ('google', 'files', 'surf', 'http', 'ascii', 'websocket', 'async')
with tempfile.TemporaryDirectory(prefix='google-standalone-') as directory:
    project = pathlib.Path(directory)
    collection = project / 'shared'
    collection.mkdir()
    for name in packages:
        shutil.copytree(source / name, collection / name,
                        ignore=shutil.ignore_patterns('.git', '__pycache__'))
    consumer = project / 'consumer'
    consumer.mkdir()
    (consumer / 'main.odin').write_text('''package main
import google "shared:google"
main :: proc() {
    credentials: google.Credentials
    assert(google.credentials_refresh_token(&credentials, "fixture-client", "fixture-secret", "fixture-refresh").kind == .None)
    google.credentials_clear(&credentials)
    assert(credentials.kind == .Unconfigured)
}
''')
    shared = '-collection:shared=' + str(collection)
    binary = project / 'consumer.bin'
    subprocess.run([compiler, 'build', str(consumer), '-thread-count:1',
                    '-warnings-as-errors', shared, '-out:' + str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
    subprocess.run([compiler, 'test', str(collection / 'google/tests'),
                    '-thread-count:1', '-warnings-as-errors', shared,
                    '-define:ODIN_TEST_THREADS=1',
                    '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
                    '-out:' + str(project / 'google-tests.bin')], check=True)
print('Clean vendored Google consumer and offline fixtures passed.')
