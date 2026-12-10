#!/usr/bin/env bash
# ==============================================================================
# Title:    Tests for the harness preflight
# File:     tests/test_preflight.sh
# Author:   Sergio Farfan <sergio.farfan@gmail.com>
# Licence:  MIT
# Version:  1.0.1
# Created:  2026-12-10
# Updated:  2026-12-10
# Purpose:  the guard that refuses to run when an executable named oci is on the
#           test PATH must fire. TEST_EXTRA_PATH puts a directory on that PATH.
# ==============================================================================

HERE="$(cd "$(dirname "$0")" && pwd)"
B="${TEST_BASH:-/bin/bash}"
PASS=0; FAIL=0
real_oci=$(command -v oci 2>/dev/null)
if [ -z "$real_oci" ]; then
  echo "skip: no oci on this machine to build the case (guard not exercised)"
  echo "RESULT passed=0 failed=0"; exit 0
fi
out=$(TEST_EXTRA_PATH="$(dirname "$real_oci")" "$B" "$HERE/lib.sh" 2>&1); rc=$?
if [ "$rc" = 3 ] && echo "$out" | grep -q "refusing to run"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "not ok - guard did not fire (rc=$rc)"; fi
out=$("$B" "$HERE/lib.sh" 2>&1); rc=$?
if [ "$rc" = 0 ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "not ok - clean PATH refused (rc=$rc): $out"; fi
echo "RESULT passed=$PASS failed=$FAIL"
[ "$FAIL" = 0 ]
