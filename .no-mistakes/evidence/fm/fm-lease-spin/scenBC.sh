#!/usr/bin/env bash
# scenBC.sh <root> <label>
set -u
ROOT=$1 LABEL=$2
. /tmp/fmtest-scripts/setup.sh t1 t2
unset NO_MISTAKES_GATE FM_ROOT_OVERRIDE FM_STATE_OVERRIDE
printf "%s\n" "$$" > "$LAB/state/.lock"
# A long guarded mutation of task t1 by the main actor (a slow steer).
PI_CODING_AGENT=true FM_HOME="$LAB" STATE="$LAB/state" bash -c '. "$1/bin/fm-lease-lib.sh"; fm_lease_guard t1 "slow steer"; trap fm_lease_guard_release EXIT; : > "$STATE/../g-ready"; while [ ! -e "$STATE/../g-release" ]; do sleep 0.1; done' _ "$ROOT" &
G=$!; while [ ! -e "$LAB/g-ready" ]; do sleep 0.1; done
echo "[$LABEL] lease-command lock held during t1 guarded mutation: $([ -e "$LAB/state/.fm-lease-command.lock" ] && echo yes || echo no); guard markers: $(cd "$LAB/state"; ls .fm-lease-guard.* 2>/dev/null | sed 's/[0-9]*$/<pid>/' | tr '\n' ' ')"
timed() { local s=$SECONDS lim=$1; shift; "$@" >"$LAB/out.$$" 2>&1 & local p=$!; while kill -0 $p 2>/dev/null && [ $((SECONDS-s)) -lt $lim ]; do sleep 0.2; done; if kill -0 $p 2>/dev/null; then echo "STILL BLOCKED after ${lim}s"; echo $p > "$LAB/blocked.pid"; else wait $p; echo "finished rc=$? in $((SECONDS-s))s"; fi; }
echo "[$LABEL] B1 real fm-send to OTHER task t2: $(timed 25 env FM_HOME="$LAB" "$ROOT/bin/fm-send.sh" t2 "steer t2")"
echo "[$LABEL] B2 real fm-send to SAME task t1, same actor: $(timed 25 env FM_HOME="$LAB" "$ROOT/bin/fm-send.sh" t1 "steer t1")"
echo "[$LABEL] C1 branch actor claims OTHER task t2: $(timed 10 env PI_CODING_AGENT=true FM_HOME="$LAB" FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID=$$ "$ROOT/bin/fm-lease.sh" claim t2 --actor branch)"
rm -f "$LAB/blocked.pid"
# Adversarial: branch actor claims SAME task t1 while main's guarded mutation runs.
env PI_CODING_AGENT=true FM_HOME="$LAB" FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID=$$ "$ROOT/bin/fm-lease.sh" claim t1 --actor branch >"$LAB/c2.out" 2>&1 &
C=$!; sleep 3
echo "[$LABEL] C2 branch claim of SAME task t1 during main's guarded mutation, after 3 s: $(kill -0 $C 2>/dev/null && echo 'waiting (no lease written)' || echo 'EXITED'); lease file: $([ -e "$LAB/state/.lease-t1" ] && echo present || echo absent)"
: > "$LAB/g-release"; wait $G
s=$SECONDS; wait $C; rc=$?
echo "[$LABEL] C2 after main's guard released: claim rc=$rc in $((SECONDS-s))s; lease file: $([ -e "$LAB/state/.lease-t1" ] && sed -n 1p "$LAB/state/.lease-t1" | cut -c1-40 || echo absent)"
echo "[$LABEL] C3 main fm-send to t1 now leased to branch: $(env FM_HOME="$LAB" "$ROOT/bin/fm-send.sh" t1 "steer" 2>&1 | grep -o 'steer (fm-send) refused[^,]*' ; echo rc=${PIPESTATUS[0]})"
for f in "$LAB"/blocked.pid; do [ -f "$f" ] && kill "$(cat "$f")" 2>/dev/null; done
pkill -f "$LAB" 2>/dev/null; tmux kill-server; rm -rf "$LAB"
