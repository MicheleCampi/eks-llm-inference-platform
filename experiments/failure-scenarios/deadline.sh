#!/usr/bin/env bash
# Scenario 6 (README): a session's deadline enforced by a watchdog that does
# not need the person or the session that started it. Started once at T0,
# detached (its own session, no terminal); at the deadline it runs the
# teardown command, then the inventory command until it prints nothing (or
# for INVENTORY_WAIT_S), and writes one JSON line per step to OUT.
#
#   deadline.sh start EPOCH OUT    detach a watchdog for the deadline EPOCH
#   deadline.sh run   EPOCH OUT    the watchdog itself (what start detaches)
#
# TEARDOWN and INVENTORY come from the environment, so the same script serves
# kind (here: `kind delete cluster`, `kind get clusters` and the kind node
# containers) and a live (gke: the targeted destroy of the runbook, then the
# gcloud lists of clusters, instances and disks; R4 runbook). Idempotent: a
# second watchdog for a deadline already past runs the same teardown, which
# finds nothing, and the same inventory, which prints nothing.
set -uo pipefail
mode=${1:?start | run}; deadline=${2:?deadline epoch}; out=${3:?out file}
: "${TEARDOWN:?TEARDOWN: the teardown command}" "${INVENTORY:?INVENTORY: prints what is left, nothing when clean}"
INVENTORY_WAIT_S=${INVENTORY_WAIT_S:-600}
log() { printf '{"t": %s, "step": "%s"%s}\n' "$(date +%s.%N)" "$1" "${2:+, $2}" >> "$out"; }
case "$mode" in
start)
  # setsid + nohup: no controlling terminal, not in the caller's process
  # group, so the caller (the session) can exit or be killed.
  setsid nohup env TEARDOWN="$TEARDOWN" INVENTORY="$INVENTORY" INVENTORY_WAIT_S="$INVENTORY_WAIT_S" \
    bash "$0" run "$deadline" "$out" > "$out.stdout" 2>&1 < /dev/null &
  echo "watchdog pid $! for deadline $(date -u -d "@$deadline" +%H:%M:%SZ)"
  ;;
run)
  log armed "\"deadline\": $deadline, \"pid\": $$"
  while [ "$(date +%s)" -lt "$deadline" ]; do sleep 1; done
  log teardown_start
  bash -c "$TEARDOWN"; rc=$?
  log teardown_end "\"rc\": $rc"
  t0=$(date +%s)
  while :; do
    left=$(bash -c "$INVENTORY" 2>&1)
    if [ -z "$left" ]; then log clean; break; fi
    if [ $(( $(date +%s) - t0 )) -ge "$INVENTORY_WAIT_S" ]; then
      log not_clean "\"left\": $(printf '%s' "$left" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()[:500]))')"
      break
    fi
    sleep 5
  done
  ;;
*) echo "unknown mode $mode"; exit 1 ;;
esac
