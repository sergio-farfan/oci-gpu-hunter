#!/usr/bin/env bash
# ==============================================================================
# Title:    gpu-limit-watch: launch once a service limit is raised
# File:     bin/gpu-limit-watch.sh
# Author:   Sergio Farfan <sergio.farfan@gmail.com>
# Licence:  MIT
# Version:  1.0.2
# Created:  2026-12-10
# Updated:  2026-12-10
# Purpose:  MUTATES: launches one billable instance. Polls the free count of a
#           service limit; once it reaches --need, lists the live instances and
#           launches the body only when no live instance holds its displayName.
# Limit:    uses "limits resource-availability get" (field data.available): it is
#           limit minus usage in the compartment, which is what a launch needs.
#           "limits value list" returns the limit value only, not what is left.
#           Not every limit supports it (the API answers 404): that stops the run.
# Retries:  limit, host capacity, HTTP 429, 5xx and timeout or connection errors on
#           the launch wait 60 s and go round again. After a launch that may have
#           reached OCI (5xx, timeout) the next pass lists FIRST, before it reads the
#           limit, and exits 0 when the name is held: the launch consumed free count,
#           so the limit alone would never show it. Any other launch error stops
#           (exit 1). Limit reads and lists that fail with 429, 5xx or a timeout wait
#           (--interval, or 60 s); any other error, including one without an HTTP status
#           that is not a timeout or connection error (bad profile, bad config), stops.
#           --max-net-errors bounds timeouts and connection errors in a row.
#           The launch call runs with the CLI global option --no-retry (the CLI has no
#           retry-token option for launch, so it must not re-send one by itself).
#           The body is copied, then the copy is parsed with python3 -I and launched;
#           without a working python3 the tool refuses to run (exit 2).
# Locks:    one lock per displayName in $TMPDIR/gpu-hunter-locks/, shared with gpu-grab.sh.
# Usage:    gpu-limit-watch.sh --limit-name NAME --body FILE --tenancy OCID
#                              [--need N] [--ad AD] [--service-name compute]
#                              [--interval S] [--max-checks N] [--max-net-errors N]
#                              [--dry-run] [--profile P] [--region R] [--quiet]
#           --limit-name N  limit to poll, e.g. gpu-a10-count (required)
#           --body FILE     launch body (required)
#           --tenancy OCID  tenancy OCID for the limit read; or set OCI_TENANCY
#           --need N        free count that triggers the launch (default 1)
#           --ad AD         availability domain, for AD-scoped limits
#           --interval S    seconds between checks (default 120)
#           --max-checks N  stop after N checks (0 = no limit)
#           --max-net-errors N  stop after N timeouts or connection errors in a row
#                           (default 12, 0 = no limit)
#           --dry-run       ONE check: read the limit and the list, say what would
#                           happen, exit 0; any error on that pass exits 1; no lock;
#                           never launches
# Exit:     0 launched, already held, or dry run done; 1 unexpected error;
#           2 bad arguments or body; 3 --max-checks reached; 5 another copy runs.
# ==============================================================================

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../lib/gpu-common.sh
. "$HERE/../lib/gpu-common.sh"
usage() { sed -n '/^# Usage:/,/^# ====/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'; }

LIMIT=""; BODY=""; TEN="${OCI_TENANCY:-}"; NEED=1; AD=""; SERVICE="compute"
INTERVAL=120; MAXCHECKS=0; MAXNET=12; DRY=0
PROFILE="${OCI_CLI_PROFILE:-}"; REGION="${OCI_CLI_REGION:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --limit-name)   [ $# -ge 2 ] || die_usage "--limit-name needs a value"; LIMIT="$2"; shift ;;
    --body)         [ $# -ge 2 ] || die_usage "--body needs a file"; BODY="$2"; shift ;;
    --tenancy)      [ $# -ge 2 ] || die_usage "--tenancy needs a value"; TEN="$2"; shift ;;
    --need)         { [ $# -ge 2 ] && is_pos "$2"; } || die_usage "--need needs a whole number (1 or more)"; NEED="$2"; shift ;;
    --ad)           [ $# -ge 2 ] || die_usage "--ad needs a value"; AD="$2"; shift ;;
    --service-name) [ $# -ge 2 ] || die_usage "--service-name needs a value"; SERVICE="$2"; shift ;;
    --interval)     { [ $# -ge 2 ] && is_pos "$2"; } || die_usage "--interval needs a whole number of seconds (1 or more)"; INTERVAL="$2"; shift ;;
    --max-checks)   { [ $# -ge 2 ] && is_uint "$2"; } || die_usage "--max-checks needs a number"; MAXCHECKS="$2"; shift ;;
    --max-net-errors) { [ $# -ge 2 ] && is_uint "$2"; } || die_usage "--max-net-errors needs a number"; MAXNET="$2"; shift ;;
    --profile)      [ $# -ge 2 ] || die_usage "--profile needs a value"; PROFILE="$2"; shift ;;
    --region)       [ $# -ge 2 ] || die_usage "--region needs a value"; REGION="$2"; shift ;;
    --dry-run)      DRY=1 ;;
    --quiet)        QUIET=1 ;;
    -h|--help)      usage; exit 0 ;;
    *)              die_usage "unknown option: $1 (see --help)" ;;
  esac
  shift
done
is_token "$LIMIT" || die_usage "--limit-name is required ([A-Za-z0-9._-])"
is_token "$SERVICE" || die_usage "bad --service-name: $SERVICE"
[ -n "$BODY" ] || die_usage "--body is required"
[ -n "$TEN" ] || die_usage "--tenancy (or OCI_TENANCY) is required"
need_oci
init_rundir
install_traps
BODY=$(abs_path "$BODY") || exit 2
COPY=$(snapshot_body "$BODY" 0) || exit 2
read_body "$COPY" "$BODY" || exit 2
NAME="$B_NAME"; SHAPE="$B_SHAPE"; CMP="$B_CMP"
set_oci_args "$PROFILE" "$REGION"
ADARGS=(); if [ -n "$AD" ]; then ADARGS=(--availability-domain "$AD"); fi
if [ "$DRY" = 0 ]; then acquire_locks "$NAME" || exit 5; fi

# again <seconds>: stop at --max-checks, else sleep
again() {
  if [ "$MAXCHECKS" -gt 0 ] && [ "$n" -ge "$MAXCHECKS" ]; then log "max checks ($MAXCHECKS) reached"; exit 3; fi
  nap "$1"
}
# net_error <text>: count a timeout or connection error; stop at --max-net-errors
net_error() {
  netfail=$((netfail + 1)); neterr=1
  if [ "$MAXNET" -gt 0 ] && [ "$netfail" -ge "$MAXNET" ]; then
    log "check $n: $netfail timeouts or connection errors in a row, stopping"; echo "$1" | tail -5
    if [ "$doubt" = 1 ]; then log "a launch of $NAME may have reached OCI: list instances named $NAME before restarting"; fi
    alert "gpu-limit-watch stopped" "$netfail errors in a row"; exit 1
  fi
}
# read_failed <what> <wait>: handle a failed read (OCI_ALL); returns after the wait for a
# transient error, exits 1 for anything else (and for any error in a dry run)
read_failed() {
  local all="$OCI_ALL"
  if [ "$DRY" = 1 ]; then log "DRY RUN: $1 failed: $(err_brief "$all")"; exit 1; fi
  if is_retryable "$all"; then
    log "check $n $1 failed (HTTP $(http_status "$all")), retryable: $(err_brief "$all")"; again "$2"; return 0
  fi
  if no_status_net "$all"; then
    net_error "$all"; log "check $n $1 failed (timeout or connection error, $netfail in a row), retryable: $(err_brief "$all")"; again "$2"; return 0
  fi
  log "check $n $1 failed, stopping: $(err_brief "$all")"; echo "$all" | tail -5
  if [ "$1" = "limit read" ]; then log "this limit may not support resource-availability, or the arguments are wrong"; fi
  alert "gpu-limit-watch stopped" "$1 failed"; exit 1
}

log "start: limit=$LIMIT need=$NEED name=$NAME interval=${INTERVAL}s max_checks=$MAXCHECKS max_net_errors=$MAXNET dry_run=$DRY"
n=0; doubt=0; netfail=0; neterr=0
while :; do
  n=$((n + 1))
  if [ "$neterr" = 0 ]; then netfail=0; fi
  neterr=0
  have_list=0
  if [ "$doubt" = 1 ]; then   # a launch may have reached OCI: look before reading the limit
    list_live "$CMP"
    if [ "$OCI_RC" -ne 0 ]; then read_failed "instance list" 60; continue; fi
    LIST="$OCI_OUT"; have_list=1
    if [ "$(held_count "$LIST" "$NAME")" -gt 0 ]; then
      log "GOAL MET already held: $(held_line "$LIST" "$NAME")"; alert "gpu-limit-watch goal met" "$NAME is held"; exit 0
    fi
    doubt=0
  fi
  capture oci_run limits resource-availability get --service-name "$SERVICE" --limit-name "$LIMIT" \
      --compartment-id "$TEN" ${ADARGS[@]+"${ADARGS[@]}"} --query 'data.available' --raw-output
  if [ "$OCI_RC" -ne 0 ]; then read_failed "limit read" "$INTERVAL"; continue; fi
  v=$(printf '%s' "$OCI_OUT" | tr -d ' \r\n'); v="${v%.0}"
  if ! is_uint "$v"; then
    log "check $n limit read returned '$v', not a number"
    if [ "$DRY" = 1 ]; then exit 1; fi
    again "$INTERVAL"; continue
  fi
  if [ "$v" -lt "$NEED" ]; then
    log "check $n $LIMIT free $v, need $NEED: waiting"
    if [ "$DRY" = 1 ]; then log "DRY RUN: would keep waiting"; exit 0; fi
    again "$INTERVAL"; continue
  fi
  if [ "$have_list" = 0 ]; then
    list_live "$CMP"
    if [ "$OCI_RC" -ne 0 ]; then read_failed "instance list" 60; continue; fi
    LIST="$OCI_OUT"
  fi
  if [ "$(held_count "$LIST" "$NAME")" -gt 0 ]; then
    log "GOAL MET already held: $(held_line "$LIST" "$NAME")"; alert "gpu-limit-watch goal met" "$NAME is held"; exit 0
  fi
  if [ "$DRY" = 1 ]; then
    log "DRY RUN: $LIMIT free $v, no live $NAME, would launch it ($SHAPE) from $BODY"; exit 0
  fi
  log "check $n $LIMIT free $v, launching $NAME"
  capture oci_launch compute instance launch --from-json "file://$COPY" --query 'data.id' --raw-output
  if [ "$OCI_RC" -eq 0 ]; then
    log "LAUNCHED $NAME $OCI_OUT"; alert "gpu-limit-watch launched" "$NAME $OCI_OUT"; exit 0
  fi
  out="$OCI_ALL"
  log "launch refused: $(err_code "$out") $(err_brief "$out")"
  if is_capacity "$out" || is_limit "$out"; then again 60; continue; fi   # definite refusal: nothing was created
  if is_retryable "$out"; then doubt=1; again 60; continue; fi            # may have reached OCI: list first
  if no_status_net "$out"; then doubt=1; net_error "$out"; again 60; continue; fi
  log "stopped: unexpected launch error"; echo "$out" | tail -20
  alert "gpu-limit-watch stopped" "unexpected launch error"; exit 1
done
