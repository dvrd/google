#!/bin/sh
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/odin-library-tests.XXXXXX")
trap 'rm -rf "$work"' EXIT HUP INT TERM
has_shared=false
for flag do
    case "$flag" in -collection:shared=*) has_shared=true ;; esac
done
if [ "$has_shared" = false ]; then
    library_root=$root
    if [ -e "$root/.git" ]; then
        common=$(git -C "$root" rev-parse --git-common-dir)
        case $common in /*) ;; *) common=$root/$common ;; esac
        library_root=$(CDPATH='' cd -- "$(dirname -- "$common")" && pwd -P)
    fi
    set -- "-collection:shared=$(dirname -- "$library_root")" "$@"
fi
for package in tests tests/live_qualification tests/live_qualification/controller/tests; do
    "${ODIN:-odin}" test "$root/$package" -out:"$work/tests" "$@"
done
