#!/usr/bin/env bash
# ==============================================================================
# Title:    Test harness for oci-gpu-hunter
# File:     tests/lib.sh
# Author:   Sergio Farfan <sergio.farfan@gmail.com>
# Licence:  MIT
# Version:  1.0.1
# Created:  2026-12-10
# Updated:  2026-12-10
# Purpose:  sourced by the test_*.sh files. Runs the tools under TEST_BASH (default
#           /bin/bash) with a restricted PATH, the OCI stub as OCI_BIN, and stubbed
#           sleep, clock and alerts. Refuses to run if a program named "oci" is on
#           that PATH. Everything is offline.
# ==============================================================================

# shellcheck shell=bash
set -u
TEST_BASH="${TEST_BASH:-/bin/bash}"
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC2034  # used by the test files that source this one
ROOT="$(cd "$TESTS_DIR/.." && pwd)"
[ -n "${TMPDIR:-}" ] || TMPDIR=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || echo "$HOME")
SCRATCH=$(mktemp -d "${TMPDIR%/}/gpu-hunter-test.XXXXXX") || exit 3
trap 'rm -rf "$SCRATCH"' EXIT

# restricted PATH: links to the few tools the scripts need, and the bash under test
mkdir -p "$SCRATCH/bin"
for t in grep sed tr cut head tail cat date mkdir rm rmdir kill wc sort uniq awk dirname basename env sleep od getconf chmod cp mv mktemp python3; do
  p=$(command -v "$t" 2>/dev/null)
  case "$p" in /*) ln -s "$p" "$SCRATCH/bin/$t" ;; esac
done
ln -s "$(command -v "$TEST_BASH")" "$SCRATCH/bin/bash"
# TEST_EXTRA_PATH adds directories (used by test_preflight.sh to prove the guard fires)
export PATH="$SCRATCH/bin${TEST_EXTRA_PATH:+:$TEST_EXTRA_PATH}"
if command -v oci >/dev/null 2>&1; then
  echo "refusing to run: an executable named oci is on the test PATH ($(command -v oci))" >&2
  exit 3
fi

PASS=0; FAIL=0; CASE=""
new_case() { # <name>
  CASE="$1"
  STUB_DIR="$SCRATCH/case"; rm -rf "$STUB_DIR"; mkdir -p "$STUB_DIR/tmp"
  : > "$STUB_DIR/calls.log"; : > "$STUB_DIR/sleeps.log"; : > "$STUB_DIR/alerts.log"
  export STUB_DIR TMPDIR="$STUB_DIR/tmp"
  export OCI_BIN="$TESTS_DIR/oci-stub" GPU_SLEEP="$TESTS_DIR/sleep-stub"
  export GPU_CLOCK="$TESTS_DIR/clock-stub" GPU_ALERT_CMD="$TESTS_DIR/alert-stub"
  export STUB_CLOCK_STEP=0 STUB_SLEEP_BLOCK=0 STUB_WARN=0
  unset GPU_NO_PYTHON
  unset OCI_CLI_PROFILE OCI_CLI_REGION OCI_TENANCY
}
stub_seq() { local kind="$1"; shift; printf '%s\n' "$@" > "$STUB_DIR/$kind.seq"; }
run() { OUT=$("$TEST_BASH" "$@" 2>&1); RC=$?; }
ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); echo "not ok - $CASE: $1"; echo "    rc=${RC:-?}"; echo "$OUT" | tail -12 | sed 's/^/    | /'; }
t_rc() { if [ "$RC" = "$1" ]; then ok; else bad "exit $RC, wanted $1"; fi; }
t_has() { if echo "$OUT" | grep -qF -- "$1"; then ok; else bad "output lacks: $1"; fi; }
t_no() { if echo "$OUT" | grep -qF -- "$1"; then bad "output has: $1"; else ok; fi; }
t_eq() { if [ "$1" = "$2" ]; then ok; else bad "got '$1', wanted '$2': $3"; fi; }
calls() { grep -c "^CALL $1 " "$STUB_DIR/calls.log"; }
t_calls() { t_eq "$(calls "$1")" "$2" "calls of $1"; }
call_order() { awk '$1=="CALL"{printf "%s ", $2}' "$STUB_DIR/calls.log"; }
sleeps() { tr '\n' ' ' < "$STUB_DIR/sleeps.log"; }
t_sleeps() { t_eq "$(sleeps)" "$1" "sleeps"; }
t_callhas() { if grep -qF -- "$1" "$STUB_DIR/calls.log"; then ok; else bad "calls.log lacks: $1"; fi; }
t_kcall_has() { if grep "^CALL $1 " "$STUB_DIR/calls.log" | grep -qF -- "$2"; then ok; else bad "no $1 call has: $2"; fi; }
t_kcall_no() { if grep "^CALL $1 " "$STUB_DIR/calls.log" | grep -qF -- "$2"; then bad "a $1 call has: $2"; else ok; fi; }
t_callno() { if grep -qF -- "$1" "$STUB_DIR/calls.log"; then bad "calls.log has: $1"; else ok; fi; }
mkbody() { # <file> <name> <shape> [compartment]
  printf '{\n  "compartmentId": "%s",\n  "availabilityDomain": "Uocm:EXAMPLE-AD-1",\n  "displayName": "%s",\n  "shape": "%s"\n}\n' \
    "${4:-ocid1.compartment.oc1..exampleuniqueid}" "$2" "$3" > "$1"
}
summary() {
  echo "RESULT passed=$PASS failed=$FAIL"
  [ "$FAIL" = 0 ]
}
