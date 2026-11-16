#!/bin/bash
set -euo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
odin=${ODIN:-odin}
args=()
while (($#)); do
    case $1 in
        --odin) (($#>=2)) || exit 2; odin=$2; shift 2 ;;
        *) args+=("$1"); shift ;;
    esac
done
work=$(mktemp -d "${TMPDIR:-/tmp}/google-qualification-tool.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' HUP TERM
"$odin" build "$here/controller/cmd" -thread-count:1 -vet -warnings-as-errors "-out:$work/controller"
if [[ ${args[0]:-} == test && ${#args[@]} == 1 ]]; then
    "$odin" test "$here/controller/tests" -thread-count:1 -vet -warnings-as-errors \
        -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true "-out:$work/tests"
    "$here/controller/tests/cli.sh" "$work/controller"
    exit
fi
"$work/controller" "${args[@]}"
