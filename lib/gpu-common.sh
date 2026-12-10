#!/usr/bin/env bash
# ==============================================================================
# Title:    Shared helpers for the oci-gpu-hunter tools
# File:     lib/gpu-common.sh
# Author:   Sergio Farfan <sergio.farfan@gmail.com>
# Licence:  MIT
# Version:  1.0.2
# Created:  2026-12-10
# Updated:  2026-12-10
# Purpose:  sourced by bin/*.sh. Calls the OCI CLI through OCI_BIN (default "oci"),
#           reads launch bodies, classifies errors, locks per instance name,
#           interruptible sleep, alerts.
# Env:      OCI_BIN (CLI to call), GPU_SLEEP (sleep command), GPU_CLOCK (epoch
#           clock), GPU_ALERT_CMD (alert command), GPU_NO_PYTHON (force the
#           grep fallback for bodies): the last four exist for tests.
# Locks:    one directory per instance name in $TMPDIR/gpu-hunter-locks/, shared by
#           gpu-grab.sh and gpu-limit-watch.sh. A stale lock (dead pid) is taken over
#           by rename; two copies starting in the same instant on one stale lock
#           can still, rarely, both start (best effort, documented).
# Bash:     written for bash 3.2 (macOS) and bash 5: no associative arrays.
# 1.0.1:    review r1: body parsing (F1), shared per-name locks (F2), stdout and
#           stderr kept apart (F4), net-error classification (F5), --no-retry on
#           launch (F7), validated body copies and EPERM (nits).
# ==============================================================================

# shellcheck shell=bash
# shellcheck disable=SC2034  # variables set here are read by the scripts that source this file

GPU_OCI="${OCI_BIN:-oci}"
GPU_SLEEP="${GPU_SLEEP:-sleep}"
OCI_ARGS=()
QUIET=0
GPU_LOCKS=()
NAP_PID=""
RUNDIR=""
OCI_OUT=""; OCI_ERR=""; OCI_ALL=""; OCI_RC=0
B_NAME=""; B_SHAPE=""; B_CMP=""; B_AD=""

ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
log() { echo "$(ts) $*"; }
epoch() { if [ -n "${GPU_CLOCK:-}" ]; then "$GPU_CLOCK" +%s; else date +%s; fi; }
die_usage() { echo "$*" >&2; exit 2; }
is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; return 0; }
is_pos() { is_uint "$1" && [ "$1" -gt 0 ]; }
# a token: letters, digits, dot, underscore, dash; never starts with a dash (it would read as an option)
is_token() { case "$1" in ''|-*|*[!A-Za-z0-9._-]*) return 1 ;; esac; return 0; }

# need_oci: the CLI named by OCI_BIN must exist.
need_oci() {
  command -v "$GPU_OCI" >/dev/null 2>&1 || die_usage "OCI CLI not found: $GPU_OCI (install it, or set OCI_BIN)"
}

# set_oci_args <profile> <region>: global CLI options, only when a value is set.
set_oci_args() {
  OCI_ARGS=()
  if [ -n "${1:-}" ]; then OCI_ARGS+=(--profile "$1"); fi
  if [ -n "${2:-}" ]; then OCI_ARGS+=(--region "$2"); fi
}

# oci_run <args>: the CLI with the global options first (its own retries stay on).
oci_run() { "$GPU_OCI" ${OCI_ARGS[@]+"${OCI_ARGS[@]}"} "$@"; }
# oci_launch <args>: the same with --no-retry, a global option. A launch has no
# retry token, so the CLI must never re-send one by itself: these tools are the
# retry layer and they list before every new launch.
oci_launch() { "$GPU_OCI" ${OCI_ARGS[@]+"${OCI_ARGS[@]}"} --no-retry "$@"; }

tmp_base() {
  local b="${TMPDIR:-}"
  [ -n "$b" ] || b=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)
  [ -n "$b" ] || b="${HOME:-.}"
  echo "${b%/}"
}
# init_rundir: a private scratch directory (stderr captures, validated body copies)
init_rundir() {
  RUNDIR=$(mktemp -d "$(tmp_base)/gpu-hunter-run.XXXXXX") || die_usage "cannot create a scratch directory under $(tmp_base)"
}

# capture <runner> <args>: stdout in OCI_OUT, stderr in OCI_ERR, status in OCI_RC.
# OCI_ALL (stderr then stdout) is what error classification reads; use it only
# when OCI_RC is not 0, so a warning on stderr never spoils a good value.
capture() {
  local runner="$1"; shift
  OCI_OUT=$("$runner" "$@" 2>"$RUNDIR/err"); OCI_RC=$?
  OCI_ERR=$(cat "$RUNDIR/err")
  OCI_ALL="$OCI_ERR
$OCI_OUT"
  return 0
}

# Error classification on the CLI error text (ServiceError block, one key per line).
http_status() { echo "$1" | grep -E '^[[:space:]]*"status": [0-9]{3},?[[:space:]]*$' | head -1 | grep -oE '[0-9]{3}'; }
err_code() { echo "$1" | grep -oE '"code": "[^"]*"' | head -1; }
err_msg() { echo "$1" | grep -oE '"message": "[^"]*"' | head -1; }
# err_brief <text>: the message when there is one, else the first 300 characters
err_brief() {
  local m; m=$(err_msg "$1")
  if [ -n "$m" ]; then echo "$m"; else echo "$1" | tr '\n' ' ' | tr -s ' ' | cut -c1-300; fi
}
is_capacity() { echo "$1" | grep -q 'Out of host capacity'; }
is_limit() { echo "$1" | grep -q 'LimitExceeded'; }
is_retryable() { # HTTP 429 or 5xx
  local s; s=$(http_status "$1")
  [ -n "$s" ] && { [ "$s" = 429 ] || [ "${s:0:1}" = 5 ]; }
}
# no_status_net: no HTTP status AND text that looks like a timeout or connection
# error. Anything else without a status (bad profile, missing config, a malformed
# body) is a client error that no retry will fix.
no_status_net() {
  [ -z "$(http_status "$1")" ] || return 1
  echo "$1" | grep -qiE 'RequestException|timed out|timeout|connection (error|refused|reset|aborted)|ConnectionError|Max retries exceeded|Name or service not known|nodename nor servname|Temporary failure in name resolution|Remote end closed'
}

# json_str <file> <key>: first string value of "key" (used only after read_body has
# checked that the key appears once).
json_str() {
  grep -oE "\"$2\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$1" | head -1 | sed -e 's/^[^:]*:[[:space:]]*"//' -e 's/"$//'
}

abs_path() {
  [ -f "$1" ] || { echo "launch body not found: $1" >&2; return 2; }
  echo "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
}

# need_python: the launchers parse launch bodies as JSON and refuse to run without a
# working python3 (fail closed: a grep cannot tell a top-level displayName from a
# nested one). GPU_NO_PYTHON=1 is the test switch that proves the refusal.
need_python() {
  if [ -n "${GPU_NO_PYTHON:-}" ] || ! python3 -I -c 'import json' >/dev/null 2>&1; then
    die_usage "python3 is required to read launch bodies and none works here (macOS: /usr/bin/python3 is a shim that asks for the Command Line Tools; run xcode-select --install or install python3, then retry)"
  fi
}

# read_body <file> [label]: sets B_NAME B_SHAPE B_CMP B_AD from the TOP-LEVEL keys, or
# refuses (return 2, reason on stderr). The file is parsed as JSON with python3 -I,
# so createVnicDetails.displayName can never be mistaken for the instance name, and
# a duplicate key is refused. The python3 stderr is kept apart from the parsed lines
# and shown on failure.
read_body() {
  local f="$1" lbl="${2:-$1}" out
  need_python
  out=$(python3 -I -c '
import json, sys
def hook(pairs):
    keys = [k for k, _ in pairs]
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate key in an object")
    return dict(pairs)
try:
    with open(sys.argv[1]) as fh:
        d = json.load(fh, object_pairs_hook=hook)
except Exception as e:
    sys.stderr.write("not valid JSON: %s\n" % e)
    sys.exit(3)
if not isinstance(d, dict):
    sys.stderr.write("the top level is not an object\n")
    sys.exit(3)
for k in ("displayName", "shape", "compartmentId", "availabilityDomain"):
    v = d.get(k, "")
    if not isinstance(v, str) or "\n" in v:
        v = ""
    print(v)
' "$f" 2>"$RUNDIR/pyerr") || { echo "body $lbl: cannot read it ($(tr '\n' ' ' < "$RUNDIR/pyerr" | cut -c1-300))" >&2; return 2; }
  B_NAME=$(printf '%s\n' "$out" | sed -n 1p); B_SHAPE=$(printf '%s\n' "$out" | sed -n 2p)
  B_CMP=$(printf '%s\n' "$out" | sed -n 3p); B_AD=$(printf '%s\n' "$out" | sed -n 4p)
  is_token "$B_NAME" || { echo "body $lbl: top-level displayName missing or not [A-Za-z0-9._-]: '$B_NAME'" >&2; return 2; }
  is_token "$B_SHAPE" || { echo "body $lbl: top-level shape missing or not [A-Za-z0-9._-]: '$B_SHAPE'" >&2; return 2; }
  is_token "$B_CMP" || { echo "body $lbl: top-level compartmentId missing or not [A-Za-z0-9._-]: '$B_CMP'" >&2; return 2; }
  return 0
}
# snapshot_body <file> <index>: copy the body into RUNDIR and print the path. The copy
# is parsed (read_body) and launched, so a later edit of the original changes nothing.
snapshot_body() { cp "$1" "$RUNDIR/body-$2.json" && echo "$RUNDIR/body-$2.json"; }

# list_live <compartment>: stdout lines "name|shape|id" (JSON strings) of instances
# that are not TERMINATED or TERMINATING; sets OCI_OUT, OCI_ERR, OCI_ALL, OCI_RC.
list_live() {
  local q="'"
  capture oci_run compute instance list --compartment-id "$1" --all --output json \
    --query "data[?\"lifecycle-state\"!=${q}TERMINATED${q} && \"lifecycle-state\"!=${q}TERMINATING${q}].join(${q}|${q}, [\"display-name\", shape, id])"
}
# held_count <list output> <name>, held_shape, held_line
held_count() { echo "$1" | grep -cF "\"$2|"; }
held_shape() { echo "$1" | grep -F "\"$2|" | head -1 | tr -d ' ",' | cut -d'|' -f2; }
held_line() { echo "$1" | grep -F "\"$2|" | head -1 | tr -d ' ",' | tr '|' ' '; }

# pid_alive <pid>: signal 0 works, or fails with "not permitted" (alive, other owner)
pid_alive() {
  local e
  e=$(kill -0 "$1" 2>&1) && return 0
  case "$e" in *ermitted*) return 0 ;; esac
  return 1
}
# lock_one <name>: directory $TMPDIR/gpu-hunter-locks/launch-<name>.lock holding the pid.
# 0 taken, 5 another copy holds it.
lock_one() {
  local root dir pid stale
  root="$(tmp_base)/gpu-hunter-locks"; mkdir -p "$root" 2>/dev/null
  dir="$root/launch-$1.lock"
  if ! mkdir "$dir" 2>/dev/null; then
    pid=$(cat "$dir/pid" 2>/dev/null)
    if ! is_pos "${pid:-}"; then echo "lock $dir has no usable pid; if no copy runs, remove that directory" >&2; return 5; fi
    if pid_alive "$pid"; then echo "another copy runs (lock $dir, pid $pid)" >&2; return 5; fi
    # stale: take it over by rename, then check that we moved the lock we judged stale
    stale="$dir.stale.$$"
    if mv "$dir" "$stale" 2>/dev/null; then
      if [ "$(cat "$stale/pid" 2>/dev/null)" != "$pid" ]; then
        [ -e "$dir" ] || mv "$stale" "$dir" 2>/dev/null   # put a fresh foreign lock back
        echo "lock $dir changed hands while being taken over" >&2; return 5
      fi
      rm -rf "$stale"
    fi
    mkdir "$dir" 2>/dev/null || { echo "cannot take lock $dir" >&2; return 5; }
  fi
  echo $$ > "$dir/pid"
  GPU_LOCKS+=("$dir")
  return 0
}
# acquire_locks <name>...: every name or none; 0 taken, 5 another copy holds one
acquire_locks() {
  local n rc
  for n in "$@"; do
    lock_one "$n"; rc=$?
    if [ "$rc" -ne 0 ]; then release_locks; return "$rc"; fi
  done
  return 0
}
release_locks() {
  local d
  for d in ${GPU_LOCKS[@]+"${GPU_LOCKS[@]}"}; do rm -rf "$d"; done
  GPU_LOCKS=()
}
cleanup() {
  release_locks
  if [ -n "$RUNDIR" ]; then rm -rf "$RUNDIR"; RUNDIR=""; fi
}

# nap <seconds>: sleep in the background and wait, so a signal ends it at once.
nap() {
  "$GPU_SLEEP" "$1" &
  NAP_PID=$!
  wait "$NAP_PID" 2>/dev/null
  NAP_PID=""
  return 0
}
nap_kill() { if [ -n "$NAP_PID" ]; then kill "$NAP_PID" 2>/dev/null; fi; }
install_traps() {
  trap 'cleanup' EXIT
  trap 'nap_kill; exit 130' INT TERM
}

# alert <title> <message>: GPU_ALERT_CMD, else macOS notification, notify-send, bell.
alert() {
  [ "$QUIET" = 1 ] && return 0
  local t m
  if [ -n "${GPU_ALERT_CMD:-}" ]; then "$GPU_ALERT_CMD" "$1" "$2" >/dev/null 2>&1 || true; return 0; fi
  # shellcheck disable=SC1003  # tr deletes a double quote and a backslash
  t=$(printf '%s' "$1" | tr -d '"\\')
  # shellcheck disable=SC1003
  m=$(printf '%s' "$2" | tr -d '"\\')
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"$m\" with title \"$t\" sound name \"Sosumi\"" >/dev/null 2>&1 || true
  elif command -v notify-send >/dev/null 2>&1; then
    notify-send "$t" "$m" >/dev/null 2>&1 || true
  else
    printf '\a' >&2
  fi
  return 0
}
