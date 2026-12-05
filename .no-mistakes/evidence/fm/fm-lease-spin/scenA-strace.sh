#!/usr/bin/env bash
set -u
ROOT=$1
. /tmp/fmtest-scripts/setup.sh t1 t2
unset NO_MISTAKES_GATE FM_ROOT_OVERRIDE FM_STATE_OVERRIDE
STATE="$LAB/state" bash -c '. "$1/bin/fm-lease-lib.sh"; fm_lease_lock_helpers; fm_lock_acquire_wait "$STATE/.fm-lease-command.lock"; : > "$STATE/../ready"; sleep 120' _ "$ROOT" &
H=$!; while [ ! -e "$LAB/ready" ]; do sleep 0.1; done
FM_HOME="$LAB" "$ROOT/bin/fm-send.sh" t1 "x" >/dev/null 2>&1 & P=$!
sleep 12
echo "process tree of the waiting relay:"; ps -o pid,ppid,etimes,cmd --ppid $P; 
timeout 10 strace -f -qq -p $P -e trace=execve,clone,clone3,vfork -s 200 -o "$LAB/st" ; 
echo "execs in 10 s: $(grep -c execve "$LAB/st")  forks in 10 s: $(grep -cE 'clone|vfork' "$LAB/st")"
grep execve "$LAB/st" | sed -E 's/^[0-9]+ +//' | cut -c1-200 | sort | uniq -c | sort -rn | head
kill $H $P; tmux kill-server; rm -rf "$LAB"
