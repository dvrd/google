#!/bin/sh
# ODIN selects the compiler; WEBTOOLS_SHARED or -collection:shared=DIR selects
# the shared collection that provides dependencies; remaining arguments apply
# to every test suite.
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
for package in . live_qualification; do
    bash "$root/tests/run.sh" --odin "${ODIN:-odin}" --package "$package" -- "$@"
done
# The controller forks real children while other cases hold flock guards: serial only.
exec bash "$root/tests/run.sh" --odin "${ODIN:-odin}" --package live_qualification/controller/tests -- \
    -define:ODIN_TEST_THREADS=1 "$@"
