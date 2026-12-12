#!/usr/bin/env bash
# Live drive of the parent-side remote reply channel against a scratch parent
# FM_HOME and a scratch local "remote" home. Only the ssh hop is a stand-in; it
# execs the real bin/fm-remote-entrypoint.sh. Usage: live-drive.sh <repo-root>
set -u
ROOT=$1
S=$(mktemp -d /tmp/fm-live-reply.XXXXXX)
PARENT=$S/parent; REMOTE=$S/remote
LOG=$REMOTE/state/parent-replies.status
MIRROR=$PARENT/state/head-gb.status
CURSOR=$PARENT/state/remote-replies/head-gb.cursor
ADAPTER=$ROOT/bin/fm-procevent-remote-reply.sh
RESENT=' [re-sent: this line changed on the remote after it was delivered]'
mkdir -p "$PARENT/data" "$PARENT/state" "$REMOTE/state" "$S/bin"
. "$ROOT/bin/fm-remote-job-lib.sh"
. "$ROOT/bin/fm-classify-lib.sh"
cleanup() {
  [ -f "$S/remote-jobs/worker.pid" ] && fm_remote_job_stop_worker_tree "$(cat "$S/remote-jobs/worker.pid")" 2>/dev/null
  rm -rf -- "$S"
}
trap cleanup EXIT
echo "scratch root: $S (parent=$PARENT remote=$REMOTE)"
cat > "$PARENT/data/secondmates.md" <<M
- head-gb - GB head (host: ops-vps-standin; root: $ROOT; home: $REMOTE; scope: GB; projects: gb; added 2026-11-01)
M
printf 'head-gb\n' > "$REMOTE/.fm-secondmate-home"
printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' > "$REMOTE/.fm-secondmate-parent"
cat > "$S/bin/ssh-standin" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do case "$1" in -o) shift 2;; --) shift; break;; *) exit 90;; esac; done
[ "${STANDIN_UNREACHABLE:-}" != 1 ] || exit 255
[ "$1" = ops-vps-standin ] || exit 91; [ "$2" = fm-remote-entrypoint.sh ] || exit 92
shift 2; exec "$STANDIN_ENTRY" "$@"
SH
chmod +x "$S/bin/ssh-standin"
E() {
  env -u NO_MISTAKES_GATE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
    FM_HOME="$PARENT" FM_ROOT_OVERRIDE="$ROOT" FM_PROCEVENT_CLAIM_ROOT="$S/claims" \
    FM_SSH_BIN="$S/bin/ssh-standin" STANDIN_ENTRY="$ROOT/bin/fm-remote-entrypoint.sh" \
    FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux FM_REMOTE_JOB_STATE_ROOT="$S/remote-jobs" \
    FM_REMOTE_REPLY_WAIT_SECONDS=0 "$@"
}
N=0
readch() { # source + ingest, prints rc and result head
  N=$((N+1)); local o=$S/r.$N; RRC=0; IRC=-
  E "$ADAPTER" source head-gb > "$o" 2>"$o.err" || RRC=$?
  if [ "$RRC" = 0 ]; then IRC=0; E "$ADAPTER" ingest head-gb "$o" > "$o.i" 2>&1 || IRC=$?; fi
  echo "  [read $N] source rc=$RRC ingest rc=$IRC  $(grep -m1 '^status=' "$o" 2>/dev/null) $(grep -m1 '^reason=' "$o" 2>/dev/null)"
}
cnt() { grep -cFx -- "$1" "$MIRROR" 2>/dev/null || echo 0; }
cntt() { grep -cF -- "$1" "$MIRROR" 2>/dev/null || echo 0; }
openk() { status_open_decisions "$MIRROR" 2>/dev/null | cut -f1 | tr '\n' ' '; }
off() { sed -n 's/^offset=//p' "$CURSOR"; }
RES=()
verdict() { RES+=("$1=$2"); echo "==> SCENARIO $1: $2"; }

echo; echo "################ S1: old line rewritten on the remote, then 30 replies"
OLD='done [at=1700800000]: weekly report=data/reports/2026-11-24.md filed'
for i in 1 2 3; do printf 'working [at=17008000%02d]: early step %s\n' "$i" "$i"; done > "$LOG"
printf '%s\n' "$OLD" >> "$LOG"
printf 'working [at=1700800100]: later step\n' >> "$LOG"
mkdir -p "$REMOTE/data/reports"; printf '# weekly\n' > "$REMOTE/data/reports/2026-11-24.md"
readch; echo "  cursor offset after first delivery: $(off) of $(wc -c < "$LOG") bytes"
echo "  mirror copy of the report line:"; grep -F 'weekly report' "$MIRROR" | sed 's/^/    /'
BROKEN=$(off)
# Remote rewrites the old line (report path text changes) and writes 30 replies.
sed -i 's#weekly report=data/reports/2026-11-24.md filed#weekly report=data/reports/2026-11-24-v2.md filed#' "$LOG"
cp "$REMOTE/data/reports/2026-11-24.md" "$REMOTE/data/reports/2026-11-24-v2.md"
for i in $(seq 1 30); do printf 'done [at=%d]: reply %02d after the rewrite\n' $((1700900000+i)) "$i" >> "$LOG"; done
readch; S1_BREAK_IRC=$IRC
echo "  cursor offset after re-sync: $(off) (broken cursor was $BROKEN)"
echo "  incident lines now: $(cntt 'blocked [key=remote-reply-continuity-head-gb]'); open keys: $(openk)"
readch
ok=1; for i in $(seq 1 30); do c=$(cntt "$(printf 'reply %02d after the rewrite' "$i")"); [ "$c" = 1 ] || { ok=0; echo "  reply $i count=$c"; }; done
echo "  each of 30 replies mirrored exactly once: $ok"
echo "  re-sent lines:"; grep -F 're-sent:' "$MIRROR" | sed 's/^/    /'
for l in 'working [at=1700800001]: early step 1' 'working [at=1700800100]: later step'; do echo "  count('$l')=$(cnt "$l")"; done
echo "  cursor offset $(off) == log bytes $(wc -c < "$LOG")"
RS=$(cntt 're-sent:')
[ "$S1_BREAK_IRC" = 4 ] && [ "$ok" = 1 ] && [ "$RS" = 1 ] && [ "$(off)" = "$(wc -c < "$LOG"|tr -d ' ')" ] \
  && [ "$(cnt 'working [at=1700800100]: later step')" = 1 ] && verdict S1 pass || verdict S1 fail

echo; echo "################ S2: operator puts the known-broken cursor back and re-arms"
GOOD_OFF=$(off); GOOD_HASH=$(sed -n 's/^prefix_sha256=//p' "$CURSOR")
sed -i 's/early step 2/early step TWO/' "$LOG"
readch; [ "$IRC" = 4 ] || echo "  (expected repair rc 4)"
readch
echo "  hand-restoring broken cursor offset=$GOOD_OFF"
printf 'schema=fm-remote-reply-cursor.v1\noffset=%s\nprefix_sha256=%s\n' "$GOOD_OFF" "$GOOD_HASH" > "$CURSOR"
rc=0; STANDIN_UNREACHABLE=1 E "$ADAPTER" arm head-gb > "$S/arm1" 2>&1 || rc=$?
echo "  arm with remote unreachable: rc=$rc; output:"; sed 's/^/    /' "$S/arm1"
reg1=$( [ -e "$PARENT/state/procevent/remote-reply-head-gb.source" ] && echo yes || echo no); echo "  registered after refused arm: $reg1"
rc2=0; E "$ADAPTER" arm head-gb > "$S/arm2" 2>&1 || rc2=$?
echo "  arm with remote reachable: rc=$rc2; output:"; sed 's/^/    /' "$S/arm2"
echo "  registered: $( [ -e "$PARENT/state/procevent/remote-reply-head-gb.source" ] && echo yes || echo no); cursor now offset=$(off) (broken was $GOOD_OFF)"
NEWC="$(off):$(sed -n 's/^prefix_sha256=//p' "$CURSOR")"
readch
dup=0; for i in $(seq 1 30); do c=$(cntt "$(printf 'reply %02d after the rewrite' "$i")"); [ "$c" = 1 ] || dup=1; done
for l in 'working [at=1700800001]: early step 1' 'working [at=1700800003]: early step 3' 'working [at=1700800100]: later step'; do [ "$(cnt "$l")" = 1 ] || dup=1; done
echo "  any line mirrored twice or lost: $dup; re-sent TWO line count: $(cnt "working [at=1700800002]: early step TWO$RESENT")"
rm -f "$PARENT/state/procevent/remote-reply-head-gb.source"
[ "$rc" != 0 ] && [ "$reg1" = no ] && [ "$rc2" = 0 ] && [ "$NEWC" != "$GOOD_OFF:$GOOD_HASH" ] && [ "$dup" = 0 ] \
  && [ "$(cnt "working [at=1700800002]: early step TWO$RESENT")" = 1 ] && verdict S2 pass || verdict S2 fail

echo; echo "################ S3: a break opens ONE blocked incident line; a later delivery closes it"
B0=$(cntt 'blocked [key=remote-reply-continuity-head-gb]'); R0=$(cntt 'resolved [key=remote-reply-continuity-head-gb]')
sed -i 's/later step/later STEP/' "$LOG"
readch; B1=$(cntt 'blocked [key=remote-reply-continuity-head-gb]')
echo "  after break: blocked lines $B0 -> $B1; open keys: $(openk)"
grep -F 'blocked [key=remote-reply-continuity-head-gb]' "$MIRROR" | tail -1 | sed 's/^/    /'
OPEN_AFTER_BREAK=$(openk)
rc=0; E "$ADAPTER" ingest head-gb "$S/r.$N" > /dev/null 2>&1 || rc=$?   # replay same break
B1b=$(cntt 'blocked [key=remote-reply-continuity-head-gb]'); echo "  replayed break ingest rc=$rc; blocked lines still $B1b"
readch; R1=$(cntt 'resolved [key=remote-reply-continuity-head-gb]')
echo "  after delivery: resolved lines $R0 -> $R1; open keys: '$(openk)'"
grep -F 'resolved [key=remote-reply-continuity-head-gb]' "$MIRROR" | tail -1 | sed 's/^/    /'
[ "$B1" = $((B0+1)) ] && [ "$B1b" = "$B1" ] && [ "$R1" = $((R0+1)) ] && case "$OPEN_AFTER_BREAK" in *remote-reply-continuity-head-gb*) true;; *) false;; esac \
  && case "$(openk)" in *remote-reply-continuity-head-gb*) false;; *) true;; esac && verdict S3 pass || verdict S3 fail

echo; echo "################ S4a: health check on a channel with no completed read past the stall bound"
readch   # a quiet completed read
sleep 2
FM_REMOTE_REPLY_STALL_SECONDS=1 FM_REMOTE_REPLY_CROSSCHECK_SECONDS=999999 E "$ADAPTER" health > "$S/h1" 2>&1; echo "  health rc=$?"
ST1=$(cntt 'stalled: no completed read'); echo "  stall incident lines: $ST1"; grep -F 'stalled' "$MIRROR" | tail -1 | sed 's/^/    /'
FM_REMOTE_REPLY_STALL_SECONDS=1 FM_REMOTE_REPLY_CROSSCHECK_SECONDS=999999 E "$ADAPTER" health > /dev/null 2>&1
ST2=$(cntt 'stalled: no completed read'); echo "  after a second health: $ST2"
readch; echo "  after a completed read, open keys: '$(openk)'"; grep -F 'delivers again' "$MIRROR" | tail -1 | sed 's/^/    /'
[ "$ST1" = 1 ] && [ "$ST2" = 1 ] && case "$(openk)" in *continuity*) false;; *) true;; esac && verdict S4a pass || verdict S4a fail

echo; echo "################ S4b: one real fm-watch.sh cycle on a scratch home with a stalled channel"
W=$S/watch-home; mkdir -p "$W/data" "$W/state/procevent" "$W/state/remote-replies"
cp "$PARENT/data/secondmates.md" "$W/data/"
printf 'schema=fm-remote-reply-cursor.v1\noffset=0\nprefix_sha256=%s\n' "$(sha256sum /dev/null | cut -d' ' -f1)" > "$W/state/remote-replies/head-gb.cursor"
sleep 2
env -u NO_MISTAKES_GATE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE FM_HOME="$W" FM_ROOT_OVERRIDE="$ROOT" FM_POLL=1 FM_SIGNAL_GRACE=1 \
  FM_REMOTE_REPLY_STALL_SECONDS=1 FM_SSH_BIN="$S/bin/ssh-standin" STANDIN_UNREACHABLE=1 \
  "$ROOT/bin/fm-watch.sh" > "$S/watch.out" 2>&1 &
WP=$!
for _ in $(seq 1 300); do kill -0 $WP 2>/dev/null || break; sleep 0.1; done
if kill -0 $WP 2>/dev/null; then kill -TERM $WP; WOKE=no; else WOKE=yes; fi; wait $WP 2>/dev/null
[ -f "$W/state/.watch.lock/pid" ] && echo "  (watch lock left: $(cat "$W/state/.watch.lock/pid"))"
echo "  watcher exited by itself (woke): $WOKE; watcher output:"; sed 's/^/    /' "$S/watch.out"
echo "  incident in scratch status:"; grep -F stalled "$W/state/head-gb.status" | sed 's/^/    /'
[ "$WOKE" = yes ] && grep -qF "signal: $W/state/head-gb.status" "$S/watch.out" && [ "$(grep -cF 'stalled: no completed read' "$W/state/head-gb.status")" = 1 ] \
  && verdict S4b pass || verdict S4b fail

echo; echo "################ S5: daily cross-check finds an open remote key the parent never received"
now=$(date +%s); old=$((now-7200))
E "$ADAPTER" crosscheck head-gb > /dev/null 2>&1
printf '%s\n' "needs-decision [key=refund-policy] [at=$old]: refund or not?" "head-gb needs-decision key=named-lost at=$old: named form" >> "$LOG"
rc=0; E "$ADAPTER" crosscheck head-gb > "$S/cc1" 2>&1 || rc=$?
echo "  crosscheck rc=$rc"; L=$(grep -F 'blocked [key=remote-reply-crosscheck-head-gb]' "$MIRROR" | tail -1); echo "    $L"
E "$ADAPTER" crosscheck head-gb > /dev/null 2>&1; F1=$(cntt 'blocked [key=remote-reply-crosscheck-head-gb]'); echo "  findings after repeat check: $F1"
readch
E "$ADAPTER" crosscheck head-gb > "$S/cc2" 2>&1; echo "  after delivery: open keys '$(openk)'"
grep -F 'resolved [key=remote-reply-crosscheck-head-gb]' "$MIRROR" | tail -1 | sed 's/^/    /'
case "$L" in *refund-policy*named-lost*|*named-lost*refund-policy*) a=1;; *) a=0;; esac
[ "$a" = 1 ] && [ "$F1" = 1 ] && case "$(openk)" in *crosscheck*) false;; *) true;; esac && verdict S5 pass || verdict S5 fail

echo; echo "################ S6 (adversarial): key opened, delivered, resolved, re-opened with new stamp; re-opening lost"
first=$(($(date +%s)-7200)); second=$((first+60))
E "$ADAPTER" crosscheck head-gb > /dev/null 2>&1
F0=$(cntt 'blocked [key=remote-reply-crosscheck-head-gb]')
printf '%s\n' "blocked [key=deploy] [at=$first]: waiting on the deploy window" >> "$LOG"; readch
printf '%s\n' "resolved [key=deploy] [at=$first]: deployed" >> "$LOG"; readch
printf '%s\n' "blocked [key=deploy] [at=$second]: the deploy failed again" >> "$LOG"
echo "  parent already carries key=deploy lines: $(cntt 'key=deploy')"
E "$ADAPTER" crosscheck head-gb > "$S/cc3" 2>&1; echo "  crosscheck rc=$?"
L=$(grep -F 'blocked [key=remote-reply-crosscheck-head-gb]' "$MIRROR" | tail -1); echo "    $L"
O1=$(openk)
readch
E "$ADAPTER" crosscheck head-gb > /dev/null 2>&1; echo "  after the re-opening arrives: open keys '$(openk)'"
case "$L" in *'deploy (blocked)'*) a=1;; *) a=0;; esac
[ "$a" = 1 ] && [ "$(cntt 'blocked [key=remote-reply-crosscheck-head-gb]')" -gt "$F0" ] && case "$O1" in *crosscheck*) true;; *) false;; esac \
  && case "$(openk)" in *crosscheck*) false;; *) true;; esac && verdict S6 pass || verdict S6 fail

echo; echo "################ final parent mirror (state/head-gb.status), channel lines only"
grep -E 'remote-reply-|re-sent' "$MIRROR" | sed 's/^/  /'
echo; echo "RESULTS: ${RES[*]}"
