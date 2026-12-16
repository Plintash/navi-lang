#!/bin/sh
# Runs tools/test.sh in each of the runtime modes given (CI's jobs each run
# one or two, in parallel; NAVI_STD set by the caller):
#   plain       as is
#
#   tools/ci_tests.sh path/to/navi mode...
set -e
navi=${1:?usage: tools/ci_tests.sh path/to/navi mode...}
shift
cd "$(dirname "$0")/.."
for m in "$@"; do
  echo "=== tests, $m"
  case $m in
  plain) tools/test.sh "$navi" ;;
  *)
    echo "tools/ci_tests.sh: no mode $m" >&2
    exit 2
    ;;
  esac
done
