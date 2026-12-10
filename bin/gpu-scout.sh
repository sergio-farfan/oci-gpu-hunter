#!/usr/bin/env bash
# ==============================================================================
# Title:    gpu-scout: read-only GPU capacity scout for OCI
# File:     bin/gpu-scout.sh
# Author:   Sergio Farfan <sergio.farfan@gmail.com>
# Licence:  MIT
# Version:  1.0.1
# Created:  2026-12-10
# Updated:  2026-12-10
# Purpose:  For one availability domain and a list of shapes, asks the compute
#           capacity report whether host capacity exists (it reserves nothing and
#           launches nothing) and, optionally, reads how much of a service limit
#           is still free. Prints a Markdown table and one status line.
# Usage:    gpu-scout.sh --ad AD [--tenancy OCID] [--shapes "S1 S2 ..."]
#                        [--limit-name NAME] [--limit-scope ad|region] [--service-name compute]
#                        [--log FILE] [--loop MIN] [--max-runs N]
#                        [--profile P] [--region R] [--quiet]
#           --ad AD         availability domain name (required)
#           --tenancy OCID  tenancy (root compartment) OCID; or set OCI_TENANCY.
#                           The capacity report only accepts the root compartment.
#           --shapes LIST   space separated (default "VM.GPU.A10.1 VM.GPU.A10.2 BM.GPU.A10.4")
#           --limit-name N  also read the free count of this limit, e.g. gpu-a10-count
#           --limit-scope S ad (default) or region: whether the limit is availability-domain
#                           scoped. An AD-scoped limit needs the AD, a regional one must
#                           not get it (the API answers 400): use region for those.
#           --log FILE      append one key=value line per run
#           --loop MIN      repeat every MIN minutes, stop at the first AVAILABLE
#           --max-runs N    stop after N runs (0 = no limit); for scripts and tests
#           --profile, --region  passed to the CLI (else OCI_CLI_PROFILE and OCI_CLI_REGION)
#           --quiet         no alert on AVAILABLE
# Alert:    macOS notification, else notify-send, else the terminal bell.
# Exit:     0 nothing available, 10 something AVAILABLE (wins over degraded),
#           1 degraded (a call failed; shown as ERR_<rc>), 2 bad arguments.
#           With --loop only AVAILABLE ends the loop (degraded runs are repeated).
# ==============================================================================

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../lib/gpu-common.sh
. "$HERE/../lib/gpu-common.sh"
usage() { sed -n '/^# Usage:/,/^# ====/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'; }

AD=""; TEN="${OCI_TENANCY:-}"; SHAPES="VM.GPU.A10.1 VM.GPU.A10.2 BM.GPU.A10.4"
LIMIT=""; LSCOPE="ad"; SERVICE="compute"; LOGF=""; LOOP=""; MAXRUNS=0
PROFILE="${OCI_CLI_PROFILE:-}"; REGION="${OCI_CLI_REGION:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --ad)           [ $# -ge 2 ] || die_usage "--ad needs a value"; AD="$2"; shift ;;
    --tenancy)      [ $# -ge 2 ] || die_usage "--tenancy needs a value"; TEN="$2"; shift ;;
    --shapes)       [ $# -ge 2 ] || die_usage "--shapes needs a value"; SHAPES="$2"; shift ;;
    --limit-name)   [ $# -ge 2 ] || die_usage "--limit-name needs a value"; LIMIT="$2"; shift ;;
    --limit-scope)  [ $# -ge 2 ] || die_usage "--limit-scope needs ad or region"; LSCOPE="$2"; shift ;;
    --service-name) [ $# -ge 2 ] || die_usage "--service-name needs a value"; SERVICE="$2"; shift ;;
    --log)          [ $# -ge 2 ] || die_usage "--log needs a file"; LOGF="$2"; shift ;;
    --loop)         { [ $# -ge 2 ] && is_pos "$2"; } || die_usage "--loop needs a whole number of minutes (1 or more)"; LOOP="$2"; shift ;;
    --max-runs)     { [ $# -ge 2 ] && is_uint "$2"; } || die_usage "--max-runs needs a number"; MAXRUNS="$2"; shift ;;
    --profile)      [ $# -ge 2 ] || die_usage "--profile needs a value"; PROFILE="$2"; shift ;;
    --region)       [ $# -ge 2 ] || die_usage "--region needs a value"; REGION="$2"; shift ;;
    --quiet)        QUIET=1 ;;
    -h|--help)      usage; exit 0 ;;
    *)              die_usage "unknown option: $1 (see --help)" ;;
  esac
  shift
done
[ -n "$AD" ] || die_usage "--ad is required"
[ -n "$TEN" ] || die_usage "--tenancy (or OCI_TENANCY) is required: the capacity report needs the root compartment"
[ -n "$SHAPES" ] || die_usage "--shapes is empty"
for s in $SHAPES; do is_token "$s" || die_usage "bad shape name: $s"; done
if [ -n "$LIMIT" ]; then is_token "$LIMIT" || die_usage "bad --limit-name: $LIMIT"; fi
case "$LSCOPE" in ad|region) ;; *) die_usage "--limit-scope must be ad or region" ;; esac
is_token "$SERVICE" || die_usage "bad --service-name: $SERVICE"
LADARGS=(); if [ "$LSCOPE" = ad ]; then LADARGS=(--availability-domain "$AD"); fi
need_oci
set_oci_args "$PROFILE" "$REGION"
OCI_ARGS+=(--connection-timeout 10 --read-timeout 60 --max-retries 1)

# val <regex> <oci args>: prints the value, or ERR_<rc> when the call failed or
# the value does not match. stderr stays on the terminal, never in the log.
val() {
  local re="$1" out rc; shift
  out="$(oci_run "$@" --raw-output)"; rc=$?
  if [ "$rc" -ne 0 ] || ! [[ "$out" =~ $re ]]; then echo "ERR_$rc"; else echo "$out"; fi
}

# run_once sets RUN_RC: 10 something AVAILABLE, 1 degraded, 0 nothing available.
run_once() {
  local s cap lim now degraded=0 avail=0 line status
  now=$(ts)
  line="time=$now ad=$AD"
  echo "| Shape | Capacity |"
  echo "|---|---|"
  for s in $SHAPES; do
    cap=$(val '^[A-Za-z0-9_]+$' compute compute-capacity-report create --compartment-id "$TEN" \
          --availability-domain "$AD" --shape-availabilities "[{\"instanceShape\":\"$s\"}]" \
          --query 'data."shape-availabilities"[0]."availability-status"')
    case "$cap" in ERR_*) degraded=1 ;; AVAILABLE) avail=1 ;; esac
    echo "| $s | $cap |"
    line="$line $s=$cap"
  done
  if [ -n "$LIMIT" ]; then
    lim=$(val '^[0-9]+([.][0-9]+)?$' limits resource-availability get --compartment-id "$TEN" \
          --service-name "$SERVICE" --limit-name "$LIMIT" ${LADARGS[@]+"${LADARGS[@]}"} \
          --query 'data.available')
    case "$lim" in ERR_*) degraded=1 ;; esac
  else
    lim="n/a"
  fi
  status=ok; [ "$degraded" = 1 ] && status=degraded
  line="$line limit_free=$lim status=$status"
  echo
  echo "$now limit_free=$lim status=$status"
  if [ -n "$LOGF" ]; then echo "$line" >> "$LOGF"; fi
  RUN_RC=0
  [ "$degraded" = 1 ] && RUN_RC=1
  [ "$avail" = 1 ] && RUN_RC=10
  return 0
}

install_traps
runs=0
while :; do
  run_once
  runs=$((runs + 1))
  if [ "$RUN_RC" = 10 ]; then
    alert "GPU capacity AVAILABLE" "$AD: see the gpu-scout table"
    exit 10
  fi
  [ -n "$LOOP" ] || exit "$RUN_RC"
  if [ "$MAXRUNS" -gt 0 ] && [ "$runs" -ge "$MAXRUNS" ]; then exit "$RUN_RC"; fi
  echo "next run in $LOOP min"
  nap $((LOOP * 60))
done
