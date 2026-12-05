#!/usr/bin/env bash
# scenA.sh <root> <n-waiters> <label>: inside a fresh PID namespace, hold the
# lab home's lease-command lock, start N real fm-send.sh relays (distinct tasks),
# count processes spawned during a 10 s window via ns_last_pid.
set -u
ROOT=$1 N=$2 LABEL=$3
WT=/root/.no-mistakes/worktrees/7f0ec18181b6/01M93ZAQE1P3GHNNJY4PJ5EWQ2
tasks=(); for i in $(seq 1 "$N"); do tasks+=("t$i"); done
. /tmp/fmtest-scripts/setup.sh "${tasks[@]}"
export -n FM_GATE_REFUSE_BYPASS 2>/dev/null; unset NO_MISTAKES_GATE FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
# holder: takes the home-wide lease-command lock and keeps it
STATE="$LAB/state" bash -c '. "$1/bin/fm-lease-lib.sh"; fm_lease_lock_helpers; fm_lock_acquire_wait "$STATE/.fm-lease-command.lock"; echo held > "$STATE/../holder-ready"; sleep 120' _ "$ROOT" &
HOLDER=$!
while [ ! -e "$LAB/holder-ready" ]; do sleep 0.1; done
pids=()
for t in "${tasks[@]}"; do
  FM_HOME="$LAB" "$ROOT/bin/fm-send.sh" "$t" "relay to $t" >"$LAB/send-$t.out" 2>&1 &
  pids+=($!)
done
sleep 15   # let every relay reach the guard wait
alive=0; for p in "${pids[@]}"; do kill -0 "$p" 2>/dev/null && alive=$((alive+1)); done
owners0=$(ls -d "$LAB"/state/.fm-lease-command.lock.owner.* 2>/dev/null | wc -l)
p0=$(cat /proc/sys/kernel/ns_last_pid); t0=$(date +%s.%N)
sleep 10
p1=$(cat /proc/sys/kernel/ns_last_pid); t1=$(date +%s.%N)
rate=$(awk -v a="$p0" -v b="$p1" -v s="$t0" -v e="$t1" 'BEGIN{printf "%.0f", (b-a)/(e-s)}')
echo "[$LABEL] relays waiting on lock: $alive/$N ; processes spawned in 10 s: $((p1-p0)) ; rate: ${rate}/s ; owner dirs during wait: $owners0"
# release holder; relays must all finish
kill "$HOLDER"; wait "$HOLDER" 2>/dev/null
STATE="$LAB/state" bash -c '. "$1/bin/fm-lease-lib.sh"; fm_lease_lock_helpers; fm_lock_release "$STATE/.fm-lease-command.lock"' _ "$ROOT" 2>/dev/null
rm -rf "$LAB/state/.fm-lease-command.lock" 2>/dev/null
start=$SECONDS; rcs=""
for p in "${pids[@]}"; do wait "$p"; rcs="$rcs$?"; done
ok=$(grep -l "durably recorded" "$LAB"/send-*.out | wc -l)
owners=$(ls -d "$LAB"/state/.fm-lease-command.lock.owner.* 2>/dev/null | wc -l)
markers=$(ls "$LAB"/state/.fm-lease-guard.* 2>/dev/null | wc -l)
echo "[$LABEL] after holder release: all relays exited in $((SECONDS-start)) s ; exit codes: $rcs ; relays that recorded their steer: $ok/$N ; leftover owner dirs: $owners ; leftover guard markers: $markers"
tmux kill-server; rm -rf "$LAB"
