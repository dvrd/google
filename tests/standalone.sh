#!/usr/bin/env bash
set -euo pipefail
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
compiler=${ODIN:-odin}
while (($#)); do
    case $1 in
        --odin) compiler=$2; shift 2 ;;
        *) printf 'Unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
done
work=$(mktemp -d "${TMPDIR:-/tmp}/google-standalone.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
mkdir "$work/shared" "$work/consumer"
for package in google files surf http ascii websocket async; do
    mkdir "$work/shared/$package"
    tar -C "$root/$package" --exclude=.git --exclude=__pycache__ --exclude='*.pyc' -cf - . |
        tar -C "$work/shared/$package" -xf -
done
cat > "$work/consumer/main.odin" <<'ODIN'
package main
import google "shared:google"
main :: proc() {
    credentials: google.Credentials
    assert(google.credentials_refresh_token(&credentials, "fixture-client", "fixture-secret", "fixture-refresh").kind == .None)
    google.credentials_clear(&credentials)
    assert(credentials.kind == .Unconfigured)
}
ODIN
shared="-collection:shared=$work/shared"
"$compiler" build "$work/consumer" -thread-count:1 -warnings-as-errors "$shared" -out:"$work/consumer.bin"
"$work/consumer.bin"
"$compiler" test "$work/shared/google/tests" -thread-count:1 -warnings-as-errors "$shared" \
    -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$work/tests.bin"
printf '%s\n' 'Clean vendored Google consumer and offline fixtures passed.'
