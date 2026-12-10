#!/usr/bin/env bash
# ==============================================================================
# Title:    Tests for bin/gpu-limit-watch.sh
# File:     tests/test_gpu_limit_watch.sh
# Author:   Sergio Farfan <sergio.farfan@gmail.com>
# Licence:  MIT
# Version:  1.0.2
# Created:  2026-12-10
# Updated:  2026-12-10
# Purpose:  every exit code, the limit read, list-first, retry classes, the lock,
#           --dry-run, and an interruptible sleep.
# ==============================================================================

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
W="$ROOT/bin/gpu-limit-watch.sh"
TEN=ocid1.tenancy.oc1..exampleuniqueid
SH=VM.GPU.A10.2

fresh() {
  new_case "$1"
  B="$STUB_DIR/b.json"; mkbody "$B" gpu-a "$SH"
  LOCKD="$STUB_DIR/tmp/gpu-hunter-locks/launch-gpu-a.lock"
}
# shellcheck disable=SC2046
go() { run "$W" --limit-name gpu-a10-count --body "$B" --tenancy "$TEN" --need 2 --interval 30 "$@"; }

fresh "limit below need: waits --interval, --max-checks -> 3, never lists or launches"
stub_seq limit 0 1 1
go --max-checks 3
t_rc 3; t_has "max checks (3) reached"; t_sleeps "30 30 "; t_calls limit 3; t_calls list 0; t_calls launch 0

fresh "limit reached: lists first, launches once -> 0"
stub_seq limit 0 2
go
t_rc 0; t_sleeps "30 "; t_eq "$(call_order)" "limit limit list launch " "order"; t_has "LAUNCHED gpu-a"
t_callhas "--from-json file://"; t_callno "file://$B"; t_callhas "--limit-name gpu-a10-count"; t_callhas "--service-name compute"
t_callhas "--compartment-id $TEN"; t_callno "--availability-domain"
if [ -d "$LOCKD" ]; then bad "lock left behind"; else ok; fi

fresh "free count above need launches"
stub_seq limit 8
go; t_rc 0; t_calls launch 1

fresh "held name is never launched twice -> 0"
stub_seq limit 4
stub_seq list "held:gpu-a=$SH"
go; t_rc 0; t_has "already held"; t_calls launch 0

fresh "a held name with another shape still counts as held"
stub_seq list "held:gpu-a=BM.GPU.A10.4"
stub_seq limit 4
go; t_rc 0; t_calls launch 0

fresh "limit error on launch: 60 s, list first, then launched"
stub_seq limit 4
stub_seq launch err:400:LimitExceeded ok
go
t_rc 0; t_sleeps "60 "; t_eq "$(call_order)" "limit list launch limit list launch " "list first on the next pass"

fresh "capacity, 429, 500, timeout on launch are retried"
stub_seq limit 4
stub_seq launch capacity err:429 err:500 net ok
go
t_rc 0; t_calls launch 5; t_sleeps "60 60 60 60 "

fresh "a launch that timed out but created the instance is not repeated"
stub_seq limit 4
stub_seq launch net
stub_seq list none "held:gpu-a=$SH"
go
t_rc 0; t_calls launch 1; t_has "already held"

fresh "other 4xx on launch stops -> 1"
stub_seq limit 4
stub_seq launch err:404:NotAuthorizedOrNotFound
go; t_rc 1; t_has "unexpected launch error"; t_calls launch 1

fresh "limit read 500 / timeout waits --interval and goes on"
stub_seq limit err:500 net 4
go; t_rc 0; t_sleeps "30 30 "

fresh "limit read 404 (limit without availability) stops -> 1"
stub_seq limit err:404
go; t_rc 1; t_has "may not support"; t_calls list 0

fresh "limit read returns a non-number: waits"
stub_seq limit junk 4
go; t_rc 0; t_has "not a number"; t_sleeps "30 "

fresh "list failure 500 waits 60 s; 401 stops"
stub_seq limit 4
stub_seq list err:500 none
go; t_rc 0; t_sleeps "60 "; t_calls launch 1
stub_seq list err:401
go; t_rc 1; t_has "instance list failed"

fresh "float availability (4.0) is read as 4"
stub_seq limit 4.0
go; t_rc 0

fresh "--ad is passed when set"
stub_seq limit 4
go --ad Uocm:EXAMPLE-AD-1; t_rc 0; t_callhas "--availability-domain Uocm:EXAMPLE-AD-1"

fresh "lock held by a live process -> 5"
mkdir -p "$LOCKD"; echo $$ > "$LOCKD/pid"
go; t_rc 5; t_has "another copy runs"; t_calls limit 0
fresh "stale lock is taken over"
"$TEST_BASH" -c 'exit 0' & dead=$!; wait "$dead"
mkdir -p "$LOCKD"; echo "$dead" > "$LOCKD/pid"
stub_seq limit 4
go; t_rc 0

fresh "--dry-run, limit reached: reads, lists, never launches, no lock"
mkdir -p "$LOCKD"; echo $$ > "$LOCKD/pid"
stub_seq limit 4
go --dry-run; t_rc 0; t_has "would launch it"; t_calls launch 0; t_calls list 1
fresh "--dry-run, limit not reached: one check, exit 0"
stub_seq limit 0
go --dry-run; t_rc 0; t_has "would keep waiting"; t_calls list 0; t_sleeps ""
fresh "--dry-run, name held"
stub_seq limit 4
stub_seq list "held:gpu-a=$SH"
go --dry-run; t_rc 0; t_has "already held"; t_calls launch 0

fresh "TERM during the sleep: exits 130 at once, lock removed"
stub_seq limit 0
STUB_SLEEP_BLOCK=1 "$TEST_BASH" "$W" --limit-name gpu-a10-count --body "$B" --tenancy "$TEN" --need 2 --interval 30 > "$STUB_DIR/bg.out" 2>&1 &
pid=$!
n=0; while [ ! -s "$STUB_DIR/sleeps.log" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
kill -TERM "$pid"; wait "$pid"; RC=$?; OUT=$(cat "$STUB_DIR/bg.out")
t_rc 130
if [ -d "$LOCKD" ]; then bad "lock left behind"; else ok; fi

fresh "OCI_TENANCY from the environment; profile and region only when set"
stub_seq limit 4
OCI_TENANCY=$TEN run "$W" --limit-name gpu-a10-count --body "$B"
t_rc 0; t_callno "--profile"; t_callno "--region"
stub_seq limit 4
OCI_TENANCY=$TEN OCI_CLI_PROFILE=P2 OCI_CLI_REGION=us-example-2 run "$W" --limit-name gpu-a10-count --body "$B"
t_callhas "--profile P2 --region us-example-2"

fresh "--quiet: no alerts; default alerts"
stub_seq limit 4
go --quiet; t_eq "$(cat "$STUB_DIR/alerts.log")" "" "no alerts"
go; t_has "LAUNCHED"
if [ -s "$STUB_DIR/alerts.log" ]; then ok; else bad "no alert logged"; fi


fresh "F1: createVnicDetails.displayName first: read correctly"
printf '{\n  "createVnicDetails": {"displayName": "gpu-a-vnic"},\n  "compartmentId": "ocid1.compartment.oc1..exampleuniqueid",\n  "displayName": "gpu-a",\n  "shape": "%s"\n}\n' "$SH" > "$STUB_DIR/v.json"
stub_seq limit 4
stub_seq launch net
stub_seq list none "held:gpu-a=$SH"
run "$W" --limit-name gpu-a10-count --body "$STUB_DIR/v.json" --tenancy "$TEN"
t_rc 0; t_calls launch 1; t_has "already held"

fresh "F9: no working python3: the watch refuses to run (rc 2), calls nothing"
GPU_NO_PYTHON=1 run "$W" --limit-name x --body "$B" --tenancy "$TEN"
t_rc 2; t_has "python3 is required"; t_has "Command Line Tools"; t_calls limit 0; t_calls list 0; t_calls launch 0
GPU_NO_PYTHON=1 run "$W" --limit-name x --body "$B" --tenancy "$TEN" --dry-run; t_rc 2

fresh "F2: shares the lock folder with gpu-grab (a grab lock stops the watch)"
mkdir -p "$LOCKD"; echo $$ > "$LOCKD/pid"
stub_seq limit 4
go; t_rc 5
fresh "F2: a running grab on the same name excludes the watch"
stub_seq launch capacity
STUB_SLEEP_BLOCK=1 "$TEST_BASH" "$ROOT/bin/gpu-grab.sh" --body "$B" --interval 1 > "$STUB_DIR/bg.out" 2>&1 &
pid=$!
n=0; while [ ! -s "$STUB_DIR/sleeps.log" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
stub_seq limit 4
go; t_rc 5
kill -TERM "$pid"; wait "$pid"

fresh "F3: after a timed-out launch the next pass lists before reading the limit"
stub_seq limit 1 0
stub_seq launch net
stub_seq list none "held:gpu-a=$SH"
run "$W" --limit-name gpu-a10-count --body "$B" --tenancy "$TEN" --need 1 --interval 30
t_rc 0; t_has "already held"; t_calls launch 1; t_calls limit 1; t_eq "$(call_order)" "limit list launch list " "list first"
fresh "F3: after a 5xx launch the same"
stub_seq limit 1 0
stub_seq launch err:503
stub_seq list none "held:gpu-a=$SH"
run "$W" --limit-name gpu-a10-count --body "$B" --tenancy "$TEN" --need 1 --interval 30
t_rc 0; t_calls launch 1; t_calls limit 1
fresh "F3: a doubtful launch, instance not there: the limit is read and the launch repeated"
stub_seq limit 1 1 1
stub_seq launch net ok
run "$W" --limit-name gpu-a10-count --body "$B" --tenancy "$TEN" --need 1 --interval 30
t_rc 0; t_calls launch 2; t_eq "$(call_order)" "limit list launch list limit launch " "order"

fresh "F4: a warning on stderr does not spoil the limit read or the list"
stub_seq limit 4
STUB_WARN=1 go; t_rc 0; t_has "LAUNCHED"
fresh "F4: the stderr text is shown when the read fails"
stub_seq limit err:404
go; t_rc 1; t_has "stub error 404"

fresh "F5: an error without a status that is not a timeout stops (limit read)"
stub_seq limit fatal
go; t_rc 1; t_calls limit 1; t_sleeps ""; t_has "profile was not found"
fresh "F5: list and launch too"
stub_seq limit 4
stub_seq list fatal
go; t_rc 1; t_calls launch 0
fresh "F5: launch"
stub_seq limit 4
stub_seq launch fatal
go; t_rc 1; t_calls launch 1
fresh "F5: timeouts in a row stop at --max-net-errors (limit read)"
stub_seq limit net
go --max-net-errors 3; t_rc 1; t_calls limit 3; t_has "3 timeouts or connection errors in a row"
fresh "F5: a good read resets the streak"
stub_seq limit net 0 net 0 net 4
go --max-net-errors 2 --max-checks 10; t_rc 0
fresh "F5: --max-net-errors 0 means no limit"
stub_seq limit net
go --max-net-errors 0 --max-checks 15; t_rc 3

fresh "F6: --dry-run: limit read 500 exits 1"
stub_seq limit err:500
go --dry-run; t_rc 1; t_calls limit 1; t_sleeps ""
fresh "F6: --dry-run: timeout exits 1"
stub_seq limit net
go --dry-run; t_rc 1
fresh "F6: --dry-run: list error exits 1"
stub_seq limit 4
stub_seq list err:500
go --dry-run; t_rc 1; t_calls launch 0
fresh "F6: --dry-run: not a number exits 1"
stub_seq limit junk
go --dry-run; t_rc 1

fresh "F7: launch runs with --no-retry, reads do not"
stub_seq limit 4
go; t_rc 0; t_kcall_has launch "--no-retry"; t_kcall_no list "--no-retry"; t_kcall_no limit "--no-retry"

fresh "bad arguments -> 2"
run "$W"; t_rc 2; t_has "--limit-name is required"
run "$W" --limit-name x; t_rc 2; t_has "--body is required"
run "$W" --limit-name x --body "$B"; t_rc 2; t_has "--tenancy"
run "$W" --limit-name x --body "$STUB_DIR/missing.json" --tenancy "$TEN"; t_rc 2; t_has "not found"
run "$W" --limit-name x --body "$B" --tenancy "$TEN" --need 0; t_rc 2
run "$W" --limit-name x --body "$B" --tenancy "$TEN" --interval 0; t_rc 2
run "$W" --limit-name x --body "$B" --tenancy "$TEN" --max-checks x; t_rc 2
run "$W" --limit-name x --body "$B" --tenancy "$TEN" --bogus; t_rc 2
run "$W" --limit-name 'a b' --body "$B" --tenancy "$TEN"; t_rc 2
printf '{"shape":"%s","compartmentId":"x"}\n' "$SH" > "$STUB_DIR/n.json"
run "$W" --limit-name x --body "$STUB_DIR/n.json" --tenancy "$TEN"; t_rc 2; t_has "displayName"
OCI_BIN="$SCRATCH/does-not-exist" run "$W" --limit-name x --body "$B" --tenancy "$TEN"; t_rc 2; t_has "OCI CLI not found"
run "$W" --help; t_rc 0; t_has "Usage:"
t_calls launch 0

summary
