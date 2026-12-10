#!/usr/bin/env bash
# ==============================================================================
# Title:    gpu-grab: launch GPU instances until every named one is live
# File:     bin/gpu-grab.sh
# Author:   Sergio Farfan <sergio.farfan@gmail.com>
# Licence:  MIT
# Version:  1.0.2
# Created:  2026-12-10
# Updated:  2026-12-10
# Purpose:  MUTATES: launches billable instances. Takes one or more launch bodies
#           (JSON for "oci compute instance launch --from-json"), each with a
#           unique displayName, all in one compartment. The goal is that every
#           named instance is live. Each try:
#             1. list the live instances of the compartment (not TERMINATED or
#                TERMINATING) FIRST;
#             2. a name already held is skipped;
#             3. launch each missing body, in order, until one reports
#                "Out of host capacity"; then wait for the next try.
# Retries:  "Out of host capacity", HTTP 429 and 5xx, and timeouts or connection
#           errors (no HTTP status) up to --max-net-errors tries in a row. After a
#           retried launch error the next try waits at least 60 s and lists first, so an
#           instance that call did create counts as held and is never launched
#           twice. Any other 4xx stops (exit 1), and so does any error without an HTTP
#           status that is not a timeout or connection error (bad profile, bad config).
#           The launch call runs with the CLI global option --no-retry: the installed CLI
#           has no retry-token option for "compute instance launch", so the CLI must not
#           re-send a launch by itself; list-first is the idempotence guard. Reads keep
#           the CLI retries.
# Bodies:   each body is copied first, then the copy is parsed with python3 -I and
#           launched. Without a working python3 the tool refuses to run (exit 2). Only top-level keys count, so
#           createVnicDetails.displayName is never taken for the instance name.
# Locks:    one lock per displayName in $TMPDIR/gpu-hunter-locks/, shared with
#           gpu-limit-watch.sh, so two runs that name the same instance exclude each other.
# Usage:    gpu-grab.sh --body FILE [--body FILE ...] [--interval MIN] [--max-tries N]
#                       [--max-net-errors N] [--dry-run] [--profile P] [--region R] [--quiet]
#           --body FILE         launch body (repeatable)
#           --interval MIN      minutes between try starts (default 3)
#           --max-tries N       stop after N tries (0 = no limit)
#           --max-net-errors N  stop after N tries in a row ending in a timeout or connection
#                               error (default 12, 0 = no limit)
#           --dry-run           ONE pass: list, print what would be launched, exit 0; any
#                               error on that pass exits 1; no lock
#           --profile, --region passed to the CLI (else OCI_CLI_PROFILE and OCI_CLI_REGION)
#           --quiet             no alerts
# Exit:     0 goal met (or dry run done), 1 non-retryable error or --max-net-errors,
#           2 bad arguments or bodies, 3 --max-tries reached, 4 a name held twice or
#           held with a different shape than its body, 5 another copy runs.
# ==============================================================================

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../lib/gpu-common.sh
. "$HERE/../lib/gpu-common.sh"
usage() { sed -n '/^# Usage:/,/^# ====/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'; }

BODIES=(); INTERVAL=3; MAXTRIES=0; MAXNET=12; DRY=0
PROFILE="${OCI_CLI_PROFILE:-}"; REGION="${OCI_CLI_REGION:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --body)           [ $# -ge 2 ] || die_usage "--body needs a file"; BODIES+=("$2"); shift ;;
    --interval)       { [ $# -ge 2 ] && is_pos "$2"; } || die_usage "--interval needs a whole number of minutes (1 or more)"; INTERVAL="$2"; shift ;;
    --max-tries)      { [ $# -ge 2 ] && is_uint "$2"; } || die_usage "--max-tries needs a number"; MAXTRIES="$2"; shift ;;
    --max-net-errors) { [ $# -ge 2 ] && is_uint "$2"; } || die_usage "--max-net-errors needs a number"; MAXNET="$2"; shift ;;
    --profile)        [ $# -ge 2 ] || die_usage "--profile needs a value"; PROFILE="$2"; shift ;;
    --region)         [ $# -ge 2 ] || die_usage "--region needs a value"; REGION="$2"; shift ;;
    --dry-run)        DRY=1 ;;
    --quiet)          QUIET=1 ;;
    -h|--help)        usage; exit 0 ;;
    *)                die_usage "unknown option: $1 (see --help)" ;;
  esac
  shift
done
N=${#BODIES[@]}
[ "$N" -ge 1 ] || die_usage "at least one --body is required"
need_oci
init_rundir
install_traps
NAMES=(); SHAPES=(); PATHS=(); COPIES=(); CMP=""
k=0
while [ "$k" -lt "$N" ]; do
  p=$(abs_path "${BODIES[$k]}") || exit 2
  COPY=$(snapshot_body "$p" "$k") || exit 2
  read_body "$COPY" "$p" || exit 2
  if [ -n "$CMP" ] && [ "$B_CMP" != "$CMP" ]; then die_usage "all bodies must name the same compartment ($p differs)"; fi
  j=0
  while [ "$j" -lt "$k" ]; do
    [ "${NAMES[$j]}" != "$B_NAME" ] || die_usage "two bodies carry the displayName $B_NAME"
    j=$((j + 1))
  done
  CMP="$B_CMP"; NAMES+=("$B_NAME"); SHAPES+=("$B_SHAPE"); PATHS+=("$p")
  COPIES+=("$COPY")
  k=$((k + 1))
done
set_oci_args "$PROFILE" "$REGION"
if [ "$DRY" = 0 ]; then
  acquire_locks "${NAMES[@]}" || exit 5
fi

# one classification per launch_one call: 0 launched, 10 no capacity, 11 retryable, 12 refused
launch_one() { # <index>
  local idx="$1" lbl
  lbl="${NAMES[$idx]} ${SHAPES[$idx]}"
  capture oci_launch compute instance launch --from-json "file://${COPIES[$idx]}" --query 'data.id' --raw-output
  if [ "$OCI_RC" -eq 0 ]; then
    log "try $try LAUNCHED $lbl $OCI_OUT"; alert "gpu-grab launched" "try $try: $lbl"; return 0
  fi
  LOUT="$OCI_ALL"
  log "try $try $lbl $(err_brief "$LOUT")"
  if is_capacity "$LOUT"; then return 10; fi
  if is_retryable "$LOUT"; then
    retried_launch=$try
    log "try $try: $lbl launch HTTP $(http_status "$LOUT") $(err_code "$LOUT"), retryable: the next try waits and lists first"
    return 11
  fi
  if no_status_net "$LOUT"; then
    retried_launch=$try; net_error "$LOUT"
    log "try $try: $lbl launch timeout or connection error ($netfail in a row), retryable: the request may have reached OCI, the next try lists first"
    return 11
  fi
  return 12
}

# net_error <text>: count a try that ended in a timeout or connection error; stop at the limit
net_error() {
  netfail=$((netfail + 1)); neterr=1
  if [ "$MAXNET" -gt 0 ] && [ "$netfail" -ge "$MAXNET" ]; then
    log "try $try: $netfail tries in a row ended in a timeout or connection error, stopping"
    echo "$1" | tail -5
    if [ "$retried_launch" -gt 0 ]; then log "the launch of try $retried_launch may have reached OCI: list instances named ${NAMES[*]} before restarting"; fi
    alert "gpu-grab stopped" "try $try: $netfail tries in a row without an answer"
    exit 1
  fi
  return 0
}

# pause <min seconds>: stop at --max-tries, else sleep what is left of the interval, at least <min>
pause() {
  local w
  if [ "$MAXTRIES" -gt 0 ] && [ "$try" -ge "$MAXTRIES" ]; then
    log "gave up after $try tries"
    if [ "$retried_launch" = "$try" ]; then log "the launch of try $try ended in a retryable error and may have reached OCI; list instances named ${NAMES[*]} before restarting"; fi
    exit 3
  fi
  w=$((INTERVAL * 60 - ($(epoch) - t0)))
  if [ "$w" -lt "${1:-0}" ]; then w="${1:-0}"; fi
  if [ "$w" -gt 0 ]; then nap "$w"; fi
  return 0
}

log "start: interval=${INTERVAL}m max_tries=$MAXTRIES max_net_errors=$MAXNET dry_run=$DRY goal: ${NAMES[*]}"
try=0; retried_launch=0; netfail=0; neterr=0
while :; do
  try=$((try + 1)); t0=$(epoch)
  if [ "$neterr" = 0 ]; then netfail=0; fi
  neterr=0
  list_live "$CMP"
  if [ "$OCI_RC" -ne 0 ]; then
    LERR="$OCI_ALL"
    if [ "$DRY" = 1 ]; then log "DRY RUN: instance list failed: $(err_brief "$LERR")"; exit 1; fi
    if is_retryable "$LERR"; then
      log "try $try: instance list HTTP $(http_status "$LERR") $(err_code "$LERR"), retryable: no launch this try"; pause 0; continue
    fi
    if no_status_net "$LERR"; then
      net_error "$LERR"
      log "try $try: instance list timeout or connection error ($netfail in a row) $(err_brief "$LERR"), retryable: no launch this try"; pause 0; continue
    fi
    log "try $try: instance list failed, stopping: $(err_brief "$LERR")"; echo "$LERR" | tail -5
    alert "gpu-grab stopped" "try $try: instance list failed"
    exit 1
  fi
  LIST="$OCI_OUT"
  HELD=(); k=0
  while [ "$k" -lt "$N" ]; do
    c=$(held_count "$LIST" "${NAMES[$k]}")
    sh=$(held_shape "$LIST" "${NAMES[$k]}")
    if [ "$c" -gt 1 ]; then
      log "try $try: $c live instances named ${NAMES[$k]}: terminate the extra one by hand, stopping"
      alert "gpu-grab stopped" "${NAMES[$k]} is held twice"; exit 4
    fi
    if [ -n "$sh" ] && [ "$sh" != "${SHAPES[$k]}" ]; then
      log "try $try: ${NAMES[$k]} is held as $sh, its body asks for ${SHAPES[$k]}, stopping"
      alert "gpu-grab stopped" "${NAMES[$k]} held with another shape"; exit 4
    fi
    HELD+=("$sh")
    k=$((k + 1))
  done
  if [ "$retried_launch" -gt 0 ] && [ "$retried_launch" -eq $((try - 1)) ]; then
    log "try $try: listed first after a retried launch (try $retried_launch)"
  fi
  missing=0; k=0
  while [ "$k" -lt "$N" ]; do [ -n "${HELD[$k]}" ] || missing=$((missing + 1)); k=$((k + 1)); done
  if [ "$missing" = 0 ]; then
    k=0; while [ "$k" -lt "$N" ]; do log "held: $(held_line "$LIST" "${NAMES[$k]}")"; k=$((k + 1)); done
    log "try $try GOAL MET: all $N held"; alert "gpu-grab goal met" "all $N instances held"; exit 0
  fi
  if [ "$DRY" = 1 ]; then
    k=0
    while [ "$k" -lt "$N" ]; do
      if [ -z "${HELD[$k]}" ]; then log "DRY RUN: would launch ${NAMES[$k]} (${SHAPES[$k]}) from ${PATHS[$k]}"
      else log "DRY RUN: held already: $(held_line "$LIST" "${NAMES[$k]}")"; fi
      k=$((k + 1))
    done
    exit 0
  fi
  next=0; k=0
  while [ "$k" -lt "$N" ]; do
    if [ -z "${HELD[$k]}" ]; then
      launch_one "$k"; r=$?
      case $r in
        0)  HELD[k]="${SHAPES[$k]}"; missing=$((missing - 1)) ;;
        10) break ;;
        11) next=1; break ;;
        12) log "non-retryable error, stopping"; echo "$LOUT" | tail -20
            alert "gpu-grab stopped" "try $try: non-retryable error"; exit 1 ;;
      esac
    fi
    k=$((k + 1))
  done
  if [ "$next" = 1 ]; then pause 60; continue; fi
  if [ "$missing" = 0 ]; then
    log "try $try GOAL MET: all $N launched or held"; alert "gpu-grab goal met" "all $N instances held"; exit 0
  fi
  pause 0
done
