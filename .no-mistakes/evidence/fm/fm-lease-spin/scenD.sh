#!/usr/bin/env bash
set -u
ROOT=$1 LABEL=$2
set --; . /tmp/fmtest-scripts/setup.sh
unset NO_MISTAKES_GATE FM_ROOT_OVERRIDE FM_STATE_OVERRIDE
S="$LAB/state"
dead=999999; while kill -0 $dead 2>/dev/null; do dead=$((dead+1)); done
for i in $(seq 1 300); do d="$S/.fm-lease-command.lock.owner.dead$i"; mkdir "$d"; echo $dead > "$d/pid"; done
for i in $(seq 1 50); do d="$S/.fm-lease-command.lock.owner.nopid$i"; mkdir "$d"; touch -d '2026-11-25' "$d"; done
# an owner dir whose recorded process is alive (with its real start time)
sleep 120 & L=$!
d="$S/.fm-lease-command.lock.owner.live"; mkdir "$d"; echo $L > "$d/pid"
STATE="$S" bash -c '. "$1/bin/fm-lease-lib.sh"; fm_lease_lock_helpers; fm_pid_start_time "$2"' _ "$ROOT" "$L" > "$d/pid-start" 2>/dev/null || rm -f "$d/pid-start"
before=$(ls -d "$S"/.fm-lease-command.lock.owner.* | wc -l)
s=$SECONDS; FM_HOME="$LAB" "$ROOT/bin/fm-lease.sh" sweep; rc=$?
after=$(ls -d "$S"/.fm-lease-command.lock.owner.* 2>/dev/null | wc -l)
echo "[$LABEL] owner dirs before sweep: $before (300 with dead pid, 50 with no pid dated 25 Nov, 1 with a live pid) ; sweep rc=$rc in $((SECONDS-s))s ; after sweep: $after ; live-pid owner dir kept: $([ -d "$d" ] && echo yes || echo no)"
kill $L; tmux kill-server; rm -rf "$LAB"
