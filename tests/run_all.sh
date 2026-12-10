#!/usr/bin/env bash
# ==============================================================================
# Title:    Run every test file under every available bash
# File:     tests/run_all.sh
# Author:   Sergio Farfan <sergio.farfan@gmail.com>
# Licence:  MIT
# Version:  1.0.0
# Created:  2026-12-10
# Updated:  2026-12-10
# Usage:    tests/run_all.sh        (bash 3.2 at /bin/bash and bash 5 at /opt/homebrew/bin/bash
#           or /usr/local/bin/bash are used when present; set BASHES="/a/bash /b/bash" to choose)
# Exit:     0 all passed, 1 a failure, 3 a preflight refusal
# ==============================================================================

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
BASHES="${BASHES:-}"
if [ -z "$BASHES" ]; then
  for b in /bin/bash /opt/homebrew/bin/bash /usr/local/bin/bash; do [ -x "$b" ] && BASHES="$BASHES $b"; done
fi
total_fail=0
RUND=$(mktemp -d "${TMPDIR:-/tmp}/gpu-hunter-runall.XXXXXX") || exit 3
trap 'rm -rf "$RUND"' EXIT
# every (bash, test file) pair runs in parallel: each makes its own scratch dir
for b in $BASHES; do
  for t in "$HERE"/test_*.sh; do
    key="$(echo "$b" | tr '/' '_')-$(basename "$t")"
    ( TEST_BASH="$b" "$b" "$t" > "$RUND/$key.out" 2>&1; echo $? > "$RUND/$key.rc" ) &
  done
done
wait
for b in $BASHES; do
  # shellcheck disable=SC2016  # the single quotes are meant: the inner bash expands it
  ver=$("$b" -c 'echo "$BASH_VERSION"')
  for t in "$HERE"/test_*.sh; do
    key="$(echo "$b" | tr '/' '_')-$(basename "$t")"
    rc=$(cat "$RUND/$key.rc"); res=$(grep '^RESULT ' "$RUND/$key.out" | tail -1)
    printf '%-24s bash %-8s %s\n' "$(basename "$t")" "$ver" "${res:-no result (exit $rc)}"
    if [ "$rc" != 0 ]; then total_fail=1; grep -v '^RESULT ' "$RUND/$key.out" | head -40; fi
  done
done
if command -v shellcheck >/dev/null 2>&1; then
  if (cd "$HERE/.." && shellcheck -x bin/*.sh lib/*.sh tests/*.sh tests/*-stub); then echo "shellcheck: clean"; else echo "shellcheck: findings"; total_fail=1; fi
else
  echo "shellcheck: not installed, skipped"
fi
[ "$total_fail" = 0 ] && echo "ALL PASSED" || echo "FAILED"
exit "$total_fail"
