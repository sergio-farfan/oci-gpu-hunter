#!/usr/bin/env bash
# ==============================================================================
# Title:    Tests for bin/gpu-grab.sh
# File:     tests/test_gpu_grab.sh
# Author:   Sergio Farfan <sergio.farfan@gmail.com>
# Licence:  MIT
# Version:  1.0.2
# Created:  2026-12-10
# Updated:  2026-12-10
# Purpose:  every exit code, retry classes, list-first idempotence, the 60 s wait,
#           the lock, --dry-run, pass-through of profile and region.
# ==============================================================================

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
G="$ROOT/bin/gpu-grab.sh"
A1=VM.GPU.A10.1
A2=VM.GPU.A10.2

fresh() { # <name>: new case with two bodies b1 (gpu-a, A10.1) and b2 (gpu-b, A10.2)
  new_case "$1"
  B1="$STUB_DIR/b1.json"; B2="$STUB_DIR/b2.json"
  mkbody "$B1" gpu-a "$A1"; mkbody "$B2" gpu-b "$A2"
}
ARGS() { echo --body "$B1" --body "$B2" --interval 1; }
# shellcheck disable=SC2046
go() { run "$G" $(ARGS) "$@"; }

fresh "both held already -> 0, no launch"
stub_seq list "held:gpu-a=$A1,gpu-b=$A2"
go; t_rc 0; t_has "GOAL MET"; t_calls launch 0; t_calls list 1

fresh "launches both in order -> 0"
go; t_rc 0; t_calls launch 2; t_eq "$(call_order)" "list launch launch " "order"
t_eq "$(grep '^BODY' "$STUB_DIR/calls.log" | tr '\n' ' ')" "BODY gpu-a BODY gpu-b " "bodies in order"
t_callhas "--from-json file://"; t_callno "file://$B1"
t_eq "$(cut -d'|' -f1 "$STUB_DIR/alerts.log" | sort -u | tr '\n' ' ')" "gpu-grab goal met gpu-grab launched " "alerts"

fresh "one held: only the other is launched"
stub_seq list "held:gpu-a=$A1"
go; t_rc 0; t_calls launch 1; t_eq "$(grep '^BODY' "$STUB_DIR/calls.log")" "BODY gpu-b" "only body 2"

fresh "live-state filter is part of the list call"
go; t_callhas "TERMINATED"; t_callhas "TERMINATING"; t_callhas "--compartment-id ocid1.compartment.oc1..exampleuniqueid"

fresh "single body works"
run "$G" --body "$B1" --interval 1
t_rc 0; t_calls launch 1

fresh "capacity: stop launching this try, wait the interval, try again"
stub_seq launch capacity capacity ok ok
STUB_CLOCK_STEP=55 go
t_rc 0; t_calls launch 4; t_calls list 3
t_eq "$(call_order)" "list launch list launch list launch launch " "order"
t_sleeps "5 5 "

fresh "capacity everywhere: --max-tries -> 3"
stub_seq launch capacity
go --max-tries 2
t_rc 3; t_has "gave up after 2 tries"; t_calls launch 2; t_calls list 2

fresh "HTTP 429 on launch: waits at least 60 s, lists first"
stub_seq launch err:429 ok ok
stub_seq list none "held:gpu-a=$A1" "held:gpu-a=$A1"
STUB_CLOCK_STEP=55 go
t_rc 0; t_calls launch 2; t_sleeps "60 "; t_eq "$(call_order)" "list launch list launch " "list first"

fresh "HTTP 500 and 503 on launch are retried"
stub_seq launch err:500 err:503 ok ok
STUB_CLOCK_STEP=55 go
t_rc 0; t_sleeps "60 60 "; t_calls launch 4

fresh "launch timeout (no status): retried, a held name is never launched twice"
stub_seq launch net ok
stub_seq list none "held:gpu-a=$A1"
STUB_CLOCK_STEP=55 run "$G" --body "$B1" --interval 1
t_rc 0; t_calls launch 1; t_sleeps "60 "; t_has "timeout or connection error"; t_has "listed first after a retried launch"

fresh "retried launch that did create the instance: other body still launched once"
stub_seq launch net ok
stub_seq list none "held:gpu-a=$A1"
STUB_CLOCK_STEP=55 go
t_rc 0; t_calls launch 2; t_eq "$(grep '^BODY' "$STUB_DIR/calls.log" | tr '\n' ' ')" "BODY gpu-b " "gpu-a launched once (no BODY, it timed out), gpu-b once"

fresh "no-status errors: --max-net-errors stops -> 1"
stub_seq launch net
go --max-net-errors 3
t_rc 1; t_calls launch 3; t_has "3 tries in a row"; t_has "may have reached OCI"

fresh "--max-net-errors 0 means no limit (ends on --max-tries)"
stub_seq launch net
go --max-net-errors 0 --max-tries 4
t_rc 3; t_calls launch 4

fresh "a success resets the no-status streak"
stub_seq launch net capacity net capacity net
go --max-net-errors 2 --max-tries 5
t_rc 3; t_calls launch 5

fresh "list errors: 500 skips the launch, no status counts, both retried"
stub_seq list err:500 net none
go
t_rc 0; t_eq "$(call_order)" "list list list launch launch " "no launch while the list fails"

fresh "list error without status: --max-net-errors"
stub_seq list net
go --max-net-errors 2
t_rc 1; t_calls launch 0; t_calls list 2

fresh "other 4xx on launch stops -> 1"
stub_seq launch err:400:LimitExceeded
go; t_rc 1; t_has "non-retryable"; t_calls launch 1
fresh "404 on launch stops"
stub_seq launch err:404:NotAuthorizedOrNotFound
go; t_rc 1
fresh "401 on list stops"
stub_seq list err:401:NotAuthenticated
go; t_rc 1; t_has "instance list failed"; t_calls launch 0

fresh "a name held twice -> 4"
stub_seq list "held:gpu-a=$A1,gpu-a=$A1"
go; t_rc 4; t_calls launch 0; t_has "terminate the extra one"
fresh "held with another shape -> 4"
stub_seq list "held:gpu-a=BM.GPU.A10.4"
go; t_rc 4; t_calls launch 0; t_has "held as BM.GPU.A10.4"

fresh "lock held by a live process -> 5"
mkdir -p "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock"; echo $$ > "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock/pid"
go; t_rc 5; t_has "another copy runs"; t_calls list 0
fresh "lock directory without a pid -> 5"
mkdir -p "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock"
go; t_rc 5; t_has "no usable pid"
fresh "stale lock (dead pid) is taken over; lock removed at exit"
"$TEST_BASH" -c 'exit 0' & dead=$!; wait "$dead"
mkdir -p "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock"; echo "$dead" > "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock/pid"
go; t_rc 0
if [ -d "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock" ]; then bad "lock left behind"; else ok; fi
fresh "lock removed after an error exit too"
stub_seq launch err:400
go; t_rc 1
if [ -d "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock" ]; then bad "lock left behind"; else ok; fi

fresh "--dry-run: lists, never launches, no lock"
mkdir -p "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock"; echo $$ > "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock/pid"
stub_seq list "held:gpu-a=$A1"
go --dry-run
t_rc 0; t_calls launch 0; t_calls list 1; t_has "would launch gpu-b ($A2)"; t_has "held already: gpu-a"
fresh "--dry-run with everything held"
stub_seq list "held:gpu-a=$A1,gpu-b=$A2"
go --dry-run; t_rc 0; t_has "GOAL MET"; t_calls launch 0
fresh "--dry-run list failure stops"
stub_seq list err:401
go --dry-run; t_rc 1; t_calls launch 0

fresh "--quiet: no alerts"
go --quiet; t_rc 0; t_eq "$(cat "$STUB_DIR/alerts.log")" "" "no alerts"

fresh "profile and region: only when set"
go; t_callno "--profile"; t_callno "--region"
go --profile P1 --region us-example-1; t_callhas "--profile P1 --region us-example-1"
OCI_CLI_PROFILE=P2 OCI_CLI_REGION=us-example-2 go; t_callhas "--profile P2 --region us-example-2"


fresh "F1: createVnicDetails.displayName listed first: a timed-out launch is not repeated"
printf '{\n  "createVnicDetails": {"displayName": "gpu-a-vnic", "subnetId": "x"},\n  "compartmentId": "ocid1.compartment.oc1..exampleuniqueid",\n  "displayName": "gpu-a",\n  "shape": "%s"\n}\n' "$A1" > "$STUB_DIR/v.json"
stub_seq launch net ok
stub_seq list none "held:gpu-a=$A1"
STUB_CLOCK_STEP=55 run "$G" --body "$STUB_DIR/v.json" --interval 1
t_rc 0; t_calls launch 1; t_has "listed first after a retried launch"; t_has "GOAL MET"
fresh "F9: no working python3: the grab refuses to run (rc 2), calls nothing"
GPU_NO_PYTHON=1 run "$G" --body "$B1" --interval 1
t_rc 2; t_has "python3 is required"; t_has "Command Line Tools"; t_calls list 0; t_calls launch 0
fresh "F9: the same with a body whose only displayName is nested"
printf '{"createVnicDetails":{"displayName":"gpu-a-vnic"},"compartmentId":"x","shape":"%s"}\n' "$A1" > "$STUB_DIR/v2.json"
GPU_NO_PYTHON=1 run "$G" --body "$STUB_DIR/v2.json" --dry-run
t_rc 2; t_calls list 0
fresh "F1: the only displayName is the VNIC one: refused"
printf '{"createVnicDetails":{"displayName":"gpu-a-vnic"},"compartmentId":"x","shape":"%s"}\n' "$A1" > "$STUB_DIR/v2.json"
run "$G" --body "$STUB_DIR/v2.json"; t_rc 2; t_has "displayName"; t_calls launch 0
fresh "F1: a duplicate top-level key is refused"
printf '{"displayName":"a","displayName":"b","compartmentId":"x","shape":"%s"}\n' "$A1" > "$STUB_DIR/v3.json"
run "$G" --body "$STUB_DIR/v3.json"; t_rc 2; t_calls launch 0
fresh "N4: the copy is what is parsed and launched (original edited afterwards changes nothing)"
go; t_rc 0; t_callno "file://$B1"
fresh "N5: python stderr is shown on failure, apart from the parsed lines"
printf '{"displayName": \n' > "$STUB_DIR/v5.json"
run "$G" --body "$STUB_DIR/v5.json"; t_rc 2; t_has "not valid JSON"
fresh "F1: invalid JSON is refused"
printf '{"displayName": \n' > "$STUB_DIR/v4.json"
run "$G" --body "$STUB_DIR/v4.json"; t_rc 2; t_has "cannot read it"

fresh "F2: a lock on any name of the run refuses the run, and frees the others"
mkdir -p "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-b.lock"; echo $$ > "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-b.lock/pid"
go; t_rc 5; t_calls list 0
if [ -d "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock" ]; then bad "gpu-a lock left behind"; else ok; fi
fresh "F2: a lock taken by the limit-watch (same shared folder) stops the grab"
mkdir -p "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock"; echo $$ > "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock/pid"
run "$G" --body "$B1" --interval 1; t_rc 5
fresh "F2: a running grab holds a lock per name (second grab on one of them -> 5)"
stub_seq launch capacity
STUB_SLEEP_BLOCK=1 "$TEST_BASH" "$G" --body "$B1" --body "$B2" --interval 1 > "$STUB_DIR/bg.out" 2>&1 &
pid=$!
n=0; while [ ! -s "$STUB_DIR/sleeps.log" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
run "$G" --body "$B2" --interval 1; t_rc 5
kill -TERM "$pid"; wait "$pid"
if [ -d "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-b.lock" ]; then bad "lock left behind"; else ok; fi
fresh "nit: a pid owned by someone else (EPERM) counts as alive"
mkdir -p "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock"; echo 1 > "$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock/pid"
go; t_rc 5

fresh "F4: a warning on stderr does not spoil a good list or launch"
STUB_WARN=1 go; t_rc 0; t_calls launch 2; t_has "LAUNCHED gpu-a"
fresh "F4: an error text on stderr is shown in the failure message"
stub_seq launch err:404:NotAuthorizedOrNotFound
go; t_rc 1; t_has "stub error 404"

fresh "F5: an error without a status that is not a timeout stops at once"
stub_seq list fatal
go; t_rc 1; t_calls list 1; t_sleeps ""; t_has "profile was not found"
fresh "F5: the same on launch"
stub_seq launch fatal
go; t_rc 1; t_calls launch 1; t_sleeps ""

fresh "F6: --dry-run is one pass: a retryable list error exits 1"
stub_seq list err:500
go --dry-run --max-tries 5; t_rc 1; t_calls list 1; t_sleeps ""
fresh "F6: --dry-run, timeout on the list: 1"
stub_seq list net
go --dry-run; t_rc 1; t_calls list 1; t_calls launch 0

fresh "F7: launch runs with --no-retry, reads do not"
go; t_rc 0; t_kcall_has launch "--no-retry"; t_kcall_no list "--no-retry"

fresh "nit: launches use a validated copy, not the original file"
go; t_callno "file://$B1"; t_callno "file://$B2"

fresh "bad arguments -> 2"
run "$G"; t_rc 2; t_has "--body is required"
run "$G" --body "$STUB_DIR/missing.json"; t_rc 2; t_has "not found"
run "$G" --body "$B1" --interval 0; t_rc 2
run "$G" --body "$B1" --interval x; t_rc 2
run "$G" --body "$B1" --max-tries x; t_rc 2
run "$G" --body "$B1" --max-net-errors -1; t_rc 2
run "$G" --body "$B1" --bogus; t_rc 2
run "$G" --body; t_rc 2
run "$G" --body "$B1" --body "$B1"; t_rc 2; t_has "two bodies carry"
mkbody "$STUB_DIR/c.json" gpu-c "$A1" ocid1.compartment.oc1..otheruniqueid
run "$G" --body "$B1" --body "$STUB_DIR/c.json"; t_rc 2; t_has "same compartment"
printf '{"shape":"%s","compartmentId":"x"}\n' "$A1" > "$STUB_DIR/n.json"
run "$G" --body "$STUB_DIR/n.json"; t_rc 2; t_has "displayName"
printf '{"displayName":"n","compartmentId":"x"}\n' > "$STUB_DIR/s.json"
run "$G" --body "$STUB_DIR/s.json"; t_rc 2; t_has "shape"
printf '{"displayName":"n","shape":"%s"}\n' "$A1" > "$STUB_DIR/cp.json"
run "$G" --body "$STUB_DIR/cp.json"; t_rc 2; t_has "compartmentId"
OCI_BIN="$SCRATCH/does-not-exist" run "$G" --body "$B1"; t_rc 2; t_has "OCI CLI not found"
run "$G" --help; t_rc 0; t_has "Usage:"
t_calls launch 0

summary
