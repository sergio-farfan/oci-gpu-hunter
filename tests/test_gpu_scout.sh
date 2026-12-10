#!/usr/bin/env bash
# ==============================================================================
# Title:    Tests for bin/gpu-scout.sh
# File:     tests/test_gpu_scout.sh
# Author:   Sergio Farfan <sergio.farfan@gmail.com>
# Licence:  MIT
# Version:  1.0.1
# Created:  2026-12-10
# Updated:  2026-12-10
# Purpose:  every exit code, the table, the log, the loop, alerts, read-only.
# ==============================================================================

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
S="$ROOT/bin/gpu-scout.sh"
TEN=ocid1.tenancy.oc1..exampleuniqueid
AD=Uocm:EXAMPLE-AD-1

new_case "nothing available -> 0"
run "$S" --ad "$AD" --tenancy "$TEN"
t_rc 0; t_has "| Shape | Capacity |"; t_has "| VM.GPU.A10.1 | OUT_OF_HOST_CAPACITY |"
t_has "| BM.GPU.A10.4 | OUT_OF_HOST_CAPACITY |"; t_has "limit_free=n/a status=ok"
t_calls report 3; t_calls limit 0; t_eq "$(cat "$STUB_DIR/alerts.log")" "" "no alert"

new_case "something available -> 10 and alert"
stub_seq report OUT_OF_HOST_CAPACITY AVAILABLE OUT_OF_HOST_CAPACITY
run "$S" --ad "$AD" --tenancy "$TEN"
t_rc 10; t_has "| VM.GPU.A10.2 | AVAILABLE |"; t_has "status=ok"
t_eq "$(cut -d'|' -f1 "$STUB_DIR/alerts.log")" "GPU capacity AVAILABLE" "alert title"

new_case "--quiet suppresses the alert"
stub_seq report AVAILABLE
run "$S" --ad "$AD" --tenancy "$TEN" --quiet
t_rc 10; t_eq "$(cat "$STUB_DIR/alerts.log")" "" "no alert"

new_case "alert falls back to the bell when nothing else exists"
stub_seq report AVAILABLE
OUT=$(GPU_ALERT_CMD="" "$TEST_BASH" "$S" --ad "$AD" --tenancy "$TEN" 2>&1 >/dev/null); RC=$?
t_rc 10
if [ "$(printf '%s' "$OUT" | od -An -c | tr -d ' ')" = '\a' ]; then ok; else bad "no bell on stderr: $(printf '%s' "$OUT" | od -An -c)"; fi

new_case "failed call -> ERR_<rc>, degraded, 1"
stub_seq report err:500 OUT_OF_HOST_CAPACITY net
run "$S" --ad "$AD" --tenancy "$TEN"
t_rc 1; t_has "| VM.GPU.A10.1 | ERR_1 |"; t_has "| BM.GPU.A10.4 | ERR_1 |"; t_has "status=degraded"

new_case "unexpected value -> ERR_0 degraded"
stub_seq report junk
run "$S" --ad "$AD" --tenancy "$TEN"
t_rc 1; t_has "ERR_0"

new_case "AVAILABLE wins over degraded"
stub_seq report err:500 AVAILABLE
run "$S" --ad "$AD" --tenancy "$TEN"
t_rc 10; t_has "status=degraded"

new_case "custom shapes and the request body"
run "$S" --ad "$AD" --tenancy "$TEN" --shapes "VM.GPU.A10.1 BM.GPU.A10.4"
t_rc 0; t_calls report 2; t_has "| BM.GPU.A10.4 |"; t_no "VM.GPU.A10.2"
t_callhas '[{"instanceShape":"VM.GPU.A10.1"}]'; t_callhas "--compartment-id $TEN"; t_callhas "--availability-domain $AD"

new_case "limit read"
stub_seq limit 3
run "$S" --ad "$AD" --tenancy "$TEN" --limit-name gpu-a10-count
t_rc 0; t_has "limit_free=3 status=ok"; t_calls limit 1; t_callhas "--limit-name gpu-a10-count"

new_case "F8: --limit-scope region: no availability domain on the limit read; ad (default) passes it"
stub_seq limit 2
run "$S" --ad "$AD" --tenancy "$TEN" --limit-name gpu-x --limit-scope region --shapes VM.GPU.A10.1
t_rc 0; t_has "limit_free=2"; t_kcall_no limit "--availability-domain"; t_kcall_has report "--availability-domain $AD"
run "$S" --ad "$AD" --tenancy "$TEN" --limit-name gpu-x --shapes VM.GPU.A10.1
t_kcall_has limit "--availability-domain $AD"
run "$S" --ad "$AD" --tenancy "$TEN" --limit-scope bogus; t_rc 2

new_case "limit read fails -> degraded"
stub_seq limit err:404
run "$S" --ad "$AD" --tenancy "$TEN" --limit-name gpu-a10-count
t_rc 1; t_has "limit_free=ERR_1 status=degraded"

new_case "OCI_TENANCY from the environment"
OCI_TENANCY=$TEN run "$S" --ad "$AD"
t_rc 0; t_callhas "--compartment-id $TEN"

new_case "read-only: no launch, no list"
stub_seq report AVAILABLE
run "$S" --ad "$AD" --tenancy "$TEN" --limit-name x
t_calls launch 0; t_calls list 0

new_case "log file: one key=value line per run"
stub_seq report AVAILABLE OUT_OF_HOST_CAPACITY AVAILABLE
run "$S" --ad "$AD" --tenancy "$TEN" --log "$STUB_DIR/scout.log" --shapes "VM.GPU.A10.1"
t_rc 10
run "$S" --ad "$AD" --tenancy "$TEN" --log "$STUB_DIR/scout.log" --shapes "VM.GPU.A10.1"
t_eq "$(wc -l < "$STUB_DIR/scout.log" | tr -d ' ')" 2 "two lines appended"
t_eq "$(head -1 "$STUB_DIR/scout.log" | grep -c 'VM.GPU.A10.1=AVAILABLE limit_free=n/a status=ok')" 1 "line content"

new_case "--loop stops at the first AVAILABLE"
stub_seq report OUT_OF_HOST_CAPACITY OUT_OF_HOST_CAPACITY OUT_OF_HOST_CAPACITY OUT_OF_HOST_CAPACITY AVAILABLE
run "$S" --ad "$AD" --tenancy "$TEN" --shapes "VM.GPU.A10.1 VM.GPU.A10.2" --loop 10
t_rc 10; t_calls report 6; t_sleeps "600 600 "

new_case "--loop repeats a degraded run; --max-runs ends it"
stub_seq report err:500 OUT_OF_HOST_CAPACITY
run "$S" --ad "$AD" --tenancy "$TEN" --shapes "VM.GPU.A10.1" --loop 5 --max-runs 3
t_rc 0; t_calls report 3; t_sleeps "300 300 "

new_case "--max-runs ends on a degraded run with 1"
stub_seq report err:500
run "$S" --ad "$AD" --tenancy "$TEN" --shapes "VM.GPU.A10.1" --loop 5 --max-runs 2
t_rc 1

new_case "profile and region pass through only when set"
run "$S" --ad "$AD" --tenancy "$TEN" --shapes VM.GPU.A10.1
t_callno "--profile"; t_callno "--region"
run "$S" --ad "$AD" --tenancy "$TEN" --shapes VM.GPU.A10.1 --profile P1 --region us-example-1
t_callhas "--profile P1 --region us-example-1"
OCI_CLI_PROFILE=P2 OCI_CLI_REGION=us-example-2 run "$S" --ad "$AD" --tenancy "$TEN" --shapes VM.GPU.A10.1
t_callhas "--profile P2 --region us-example-2"

new_case "bad arguments -> 2"
run "$S" --tenancy "$TEN"; t_rc 2; t_has "--ad is required"
run "$S" --ad "$AD"; t_rc 2; t_has "--tenancy"
run "$S" --ad "$AD" --tenancy "$TEN" --loop 0; t_rc 2
run "$S" --ad "$AD" --tenancy "$TEN" --loop abc; t_rc 2
run "$S" --ad "$AD" --tenancy "$TEN" --max-runs x; t_rc 2
run "$S" --ad "$AD" --tenancy "$TEN" --shapes 'a;b'; t_rc 2
run "$S" --ad "$AD" --tenancy "$TEN" --bogus; t_rc 2
run "$S" --ad; t_rc 2
run "$S" --help; t_rc 0; t_has "Usage:"
OCI_BIN="$SCRATCH/does-not-exist" run "$S" --ad "$AD" --tenancy "$TEN"; t_rc 2; t_has "OCI CLI not found"
t_calls report 0

summary
