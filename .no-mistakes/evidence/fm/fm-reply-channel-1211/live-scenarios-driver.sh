#!/usr/bin/env bash
# Live drive of the six reply-channel scenarios against a scratch parent home and
# a scratch local "remote" home. The ssh hop is a local stand-in that execs the
# real fm-remote-entrypoint.sh. Every other step is the real product command.
set -u
ROOT=$1
S=$(mktemp -d /tmp/fm-live-scratch.XXXXXX); S=$(cd "$S" && pwd -P)
PARENT=$S/parent REMOTE=$S/remote
ADAPTER=$ROOT/bin/fm-procevent-remote-reply.sh
LOG=$REMOTE/state/parent-replies.status MIRROR=$PARENT/state/head-gb.status
CURSOR=$PARENT/state/remote-replies/head-gb.cursor
RESULTS=$S/results.tsv; : > "$RESULTS"
mkdir -p "$PARENT/data" "$PARENT/state" "$REMOTE/state" "$S/bin"
. "$ROOT/bin/fm-remote-job-lib.sh"; . "$ROOT/bin/fm-classify-lib.sh"
WATCH_PID=
cleanup() {
  [ -z "$WATCH_PID" ] || { kill -TERM "$WATCH_PID" 2>/dev/null; wait "$WATCH_PID" 2>/dev/null; }
  for pf in "$S/remote-jobs/worker.pid"; do
    [ -f "$pf" ] && fm_remote_job_stop_worker_tree "$(cat "$pf")" || true
  done
  # Stop any watcher this script started in the scratch home (lock names its pid).
  for h in "$PARENT" "$S/watch-home"; do
    [ -f "$h/state/.watch.lock/pid" ] && kill -TERM "$(cat "$h/state/.watch.lock/pid")" 2>/dev/null || true
  done
  echo "scratch: $S (removed)"; rm -rf -- "$S"
}
trap cleanup EXIT
cat > "$PARENT/data/secondmates.md" <<EOF
- head-gb - GB ops (host: ops-vps; root: $ROOT; home: $REMOTE; scope: GB; projects: gb; added 2026-11-01)
EOF
printf 'head-gb\n' > "$REMOTE/.fm-secondmate-home"
printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' > "$REMOTE/.fm-secondmate-parent"
: > "$LOG"
cat > "$S/bin/ssh-standin" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do case "$1" in -o) shift 2;; --) shift; break;; *) exit 90;; esac; done
[ "${STANDIN_DOWN:-}" != 1 ] || exit 255
[ "$1" = ops-vps ] || exit 91; [ "$2" = fm-remote-entrypoint.sh ] || exit 92
shift 2; exec "$REAL_ENTRYPOINT" "$@"
SH
chmod +x "$S/bin/ssh-standin"
env_run() {
  FM_HOME="$PARENT" FM_ROOT_OVERRIDE="$ROOT" FM_PROCEVENT_CLAIM_ROOT="$S/claims" \
  FM_SSH_BIN="$S/bin/ssh-standin" REAL_ENTRYPOINT="$ROOT/bin/fm-remote-entrypoint.sh" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux FM_REMOTE_JOB_STATE_ROOT="$S/remote-jobs" \
  FM_REMOTE_REPLY_WAIT_SECONDS=0 "$@"
}
N=0
readch() { # one listener read + ingest through the real adapter
  N=$((N+1)); local o=$S/read.$N; SRC=0; ING=-
  env_run "$ADAPTER" source head-gb > "$o" 2> "$o.err" || SRC=$?
  if [ "$SRC" = 0 ]; then ING=0; env_run "$ADAPTER" ingest head-gb "$o" > "$o.ing" 2>&1 || ING=$?; fi
  echo "  \$ fm-procevent-remote-reply.sh source head-gb; ingest -> source_rc=$SRC ingest_rc=$ING $(grep -m1 '^status=' "$o" 2>/dev/null) $(grep -m1 '^reason=' "$o" 2>/dev/null)"
}
cnt() { grep -cFx -- "$1" "$MIRROR" || true; }
openk() { status_open_decisions "$MIRROR" | cut -f1 | tr '\n' ' '; }
off() { sed -n 's/^offset=//p' "$CURSOR"; }
verdict() { echo "  RESULT: $1 ($2)"; printf '%s\t%s\n' "$2" "$1" >> "$RESULTS"; }
RS=' [re-sent: this line changed on the remote after it was delivered]'

echo "== S1: remote rewrites an old line, then writes 30 replies"
printf '%s\n' 'done [at=1763942400]: Nov summary report=data/reports/nov24.md' 'working [at=1763942401]: chasing refunds' > "$LOG"
readch; echo "  mirror after first read:"; sed 's/^/    /' "$MIRROR"
sed -i 's/chasing refunds/chasing refunds (corrected)/' "$LOG"
for i in $(seq -w 1 30); do printf 'done [at=17654%s]: reply %s\n' "$i" "$i" >> "$LOG"; done
readch; S1A=$ING
echo "  incident: $(grep -F 'blocked [key=remote-reply-continuity-head-gb]' "$MIRROR")"
readch; S1B=$ING
ok=1; for i in $(seq -w 1 30); do [ "$(cnt "done [at=17654$i]: reply $i")" = 1 ] || ok=0; done
rs=$(cnt "working [at=1763942401]: chasing refunds (corrected)$RS")
echo "  30 replies each mirrored exactly once: $ok; changed line re-sent once: $rs; cursor=$(off) log_bytes=$(wc -c < "$LOG")"
echo "  closing: $(grep -F 'resolved [key=remote-reply-continuity-head-gb]' "$MIRROR")"
[ "$S1A" = 4 ] && [ "$S1B" = 0 ] && [ "$ok" = 1 ] && [ "$rs" = 1 ] && verdict pass S1 || verdict fail S1

echo "== S3: a break opens one blocked incident line; a later delivery closes it"
b=$(grep -cF 'blocked [key=remote-reply-continuity-head-gb]' "$MIRROR"); r=$(grep -cF 'resolved [key=remote-reply-continuity-head-gb]' "$MIRROR")
echo "  blocked lines=$b resolved lines=$r open keys after delivery: [$(openk)]"
[ "$b" = 1 ] && [ "$r" = 1 ] && ! openk | grep -q continuity && verdict pass S3 || verdict fail S3

echo "== S2: operator puts the known-broken cursor back and re-arms"
broken_off=$(sed -n 's/^offset=//p' "$S/read.1" 2>/dev/null); cp "$CURSOR" "$S/good.cursor"
# the broken cursor = the cursor recorded before the S1 break (offset after read 1)
bo=$(awk '/^offset=/{print substr($0,8)}' "$S/good.cursor")
first_len=$(head -n 2 "$LOG" | sed 's/ (corrected)//' | wc -c)
bh=$(printf '%s\n' 'done [at=1763942400]: Nov summary report=data/reports/nov24.md' 'working [at=1763942401]: chasing refunds' | sha256sum | awk '{print $1}')
printf 'schema=fm-remote-reply-cursor.v1\noffset=%s\nprefix_sha256=%s\n' "$first_len" "$bh" > "$CURSOR"
echo "  cursor put back to broken offset=$first_len"
rc=0; STANDIN_DOWN=1 env_run "$ADAPTER" arm head-gb > "$S/arm1" 2>&1 || rc=$?
echo "  \$ arm head-gb (remote unreachable) -> rc=$rc: $(cat "$S/arm1")"
rc2=0; env_run "$ADAPTER" arm head-gb > "$S/arm2" 2>&1 || rc2=$?
echo "  \$ arm head-gb (remote reachable) -> rc=$rc2: $(tr '\n' ' ' < "$S/arm2")"
echo "  cursor now offset=$(off) (broken was $first_len)"
readch
dups=$(sort "$MIRROR" | uniq -d | grep -v 'key=remote-reply' | wc -l)
echo "  lines mirrored more than once: $dups"
rm -f "$PARENT/state/procevent/remote-reply-head-gb.source"
[ "$rc" != 0 ] && [ "$rc2" = 0 ] && [ "$(off)" != "$first_len" ] && [ "$dups" = 0 ] && verdict pass S2 || verdict fail S2

echo "== S4: no completed read for longer than the default stall bound (600 s)"
readch   # a completed read first: the re-arm's re-sync incident closes, so no incident is open
echo "  open keys before the stall: [$(openk)]"
old=$(( $(date +%s) - 3600 ))
env_run "$ADAPTER" crosscheck head-gb >/dev/null 2>&1 || true   # baseline so health starts no cross-check
printf 'progress_epoch=%s\n' "$old" > "$PARENT/state/remote-replies/head-gb.progress"
printf "caught_up_epoch=%s\n" "$old" > "$PARENT/state/remote-replies/head-gb.caught-up"; touch -d "@$old" "$PARENT/state/remote-replies/head-gb.caught-up"
touch -d "@$old" "$CURSOR"
env_run "$ADAPTER" health > "$S/h1" 2>&1; echo "  \$ health -> rc=$?"
env_run "$ADAPTER" health > "$S/h2" 2>&1; echo "  \$ health (again) -> rc=$?"
st=$(grep -cF 'stalled: no completed read' "$MIRROR"); echo "  stall incident lines: $st"; grep -F 'stalled: no completed read' "$MIRROR" | sed 's/^/    /'
echo "  open keys: [$(openk)]"
so=$(openk)
readch; echo "  after a completed read: $(grep -F 'delivers again' "$MIRROR" | tail -n1)"
echo "  open keys after the read: [$(openk)]"
h_ok=0; [ "$st" = 1 ] && case "$so" in *continuity*) true;; *) false;; esac && ! openk | grep -q continuity && h_ok=1
echo "  -- real fm-watch.sh cycle with FM_HOME=scratch watch home, remote unreachable"
W=$S/watch-home; mkdir -p "$W/data" "$W/state/procevent" "$W/state/remote-replies"
cp "$PARENT/data/secondmates.md" "$W/data/"
printf 'schema=fm-remote-reply-cursor.v1\noffset=0\nprefix_sha256=%s\n' "$(sha256sum /dev/null | awk '{print $1}')" > "$W/state/remote-replies/head-gb.cursor"
touch -d "@$old" "$W/state/remote-replies/head-gb.cursor"
printf 'progress_epoch=%s\n' "$old" > "$W/state/remote-replies/head-gb.progress"
printf 'checked_epoch=%s\nattempt_epoch=%s\n' "$(date +%s)" "$(date +%s)" > "$W/state/remote-replies/head-gb.crosscheck"
FM_HOME="$W" FM_ROOT_OVERRIDE="$ROOT" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_SSH_BIN="$S/bin/ssh-standin" STANDIN_DOWN=1 \
  "$ROOT/bin/fm-watch.sh" > "$S/watch.out" 2>&1 & WATCH_PID=$!
for _ in $(seq 1 300); do kill -0 "$WATCH_PID" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$WATCH_PID" 2>/dev/null; then echo "  watcher did not exit within 30 s"; kill -TERM "$WATCH_PID"; fi
wait "$WATCH_PID" 2>/dev/null; WATCH_PID=
echo "  watcher output:"; sed 's/^/    /' "$S/watch.out"
echo "  watch-home status:"; sed 's/^/    /' "$W/state/head-gb.status" 2>/dev/null
w_ok=0; grep -q 'stalled' "$W/state/head-gb.status" 2>/dev/null && grep -qF "signal: $W/state/head-gb.status" "$S/watch.out" && w_ok=1
echo "  health ok=$h_ok watcher ok=$w_ok"
[ "$h_ok" = 1 ] && [ "$w_ok" = 1 ] && verdict pass S4 || verdict fail S4

echo "== S5: daily cross-check finds a remote open key that never reached the parent"
old=$(( $(date +%s) - 7200 ))
printf '%s\n' "needs-decision [key=refund-policy] [at=$old]: refund or not?" >> "$LOG"
env_run "$ADAPTER" crosscheck head-gb > "$S/cc1" 2>&1; echo "  \$ crosscheck head-gb -> rc=$?"
f=$(grep -F 'blocked [key=remote-reply-crosscheck-head-gb]' "$MIRROR" | tail -n1); echo "  finding: $f"
echo "  open keys: [$(openk)]"
readch
env_run "$ADAPTER" crosscheck head-gb > "$S/cc2" 2>&1; echo "  \$ crosscheck head-gb -> rc=$?"
c=$(grep -F 'resolved [key=remote-reply-crosscheck-head-gb]' "$MIRROR" | tail -n1); echo "  closing: $c"
echo "  open keys: [$(openk)]"
case "$f" in *refund-policy*) [ -n "$c" ] && ! openk | grep -q crosscheck && verdict pass S5 || verdict fail S5;; *) verdict fail S5;; esac

echo "== S6 (adversarial): open, deliver, resolve, re-open with a new stamp; the re-opening is lost"
first=$(( $(date +%s) - 7200 )); second=$((first+60))
printf '%s\n' "blocked [key=deploy] [at=$first]: waiting on the deploy window" >> "$LOG"; readch
printf '%s\n' "resolved [key=deploy] [at=$first]: deployed" >> "$LOG"; readch
printf '%s\n' "blocked [key=deploy] [at=$second]: the deploy failed again" >> "$LOG"
echo "  remote re-opened deploy at=$second; parent has key=deploy lines: $(grep -c 'key=deploy' "$MIRROR")"
env_run "$ADAPTER" crosscheck head-gb > "$S/cc3" 2>&1; echo "  \$ crosscheck head-gb -> rc=$?"
f=$(grep -F 'blocked [key=remote-reply-crosscheck-head-gb]' "$MIRROR" | tail -n1); echo "  finding: $f"
readch
env_run "$ADAPTER" crosscheck head-gb > "$S/cc4" 2>&1; echo "  \$ crosscheck head-gb -> rc=$?"
echo "  closing: $(grep -F 'resolved [key=remote-reply-crosscheck-head-gb]' "$MIRROR" | tail -n1)"
echo "  open keys: [$(openk)]"
case "$f" in *'deploy (blocked)'*) ! openk | grep -q crosscheck && verdict pass S6 || verdict fail S6;; *) verdict fail S6;; esac

echo "== final parent mirror (state/head-gb.status)"; sed 's/^/    /' "$MIRROR"
echo "== results"; cat "$RESULTS"
