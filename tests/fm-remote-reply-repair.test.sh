#!/usr/bin/env bash
# Remote reply channel repair: content re-synchronisation after the remote log
# changes under the cursor, the channel incident, and the daily cross-check.
# Every read goes through the real adapter, fm-on, the remote entrypoint, the
# remote job worker, and the real delta reader against a local "remote" home.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TMP_ROOT=$(fm_test_tmproot fm-remote-reply-repair)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
PARENT="$TMP_ROOT/parent"
REMOTE="$TMP_ROOT/remote"
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fake")
ADAPTER="$ROOT/bin/fm-procevent-remote-reply.sh"
LOG="$REMOTE/state/parent-replies.status"
MIRROR="$PARENT/state/ios.status"
CURSOR="$PARENT/state/remote-replies/ios.cursor"
RESENT=' [re-sent: this line changed on the remote after it was delivered]'
mkdir -p "$PARENT/data" "$PARENT/state" "$REMOTE/state"
# shellcheck source=bin/fm-remote-job-lib.sh
. "$ROOT/bin/fm-remote-job-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"
cleanup() {
  local worker_pid=''
  if [ -f "$TMP_ROOT/remote-jobs/worker.pid" ]; then
    worker_pid=$(cat "$TMP_ROOT/remote-jobs/worker.pid")
    fm_remote_job_stop_worker_tree "$worker_pid" || true
  fi
  fm_test_cleanup
  rm -rf -- "$TMP_ROOT"
}
trap cleanup EXIT

cat > "$PARENT/data/secondmates.md" <<EOF
- ios - iOS delivery (host: remote-mac; root: $ROOT; home: $REMOTE; scope: iOS work; projects: alpha; added 2026-08-02)
EOF
# The remote home is a remote-routed mate, so its own open-keys lister resolves
# state/parent-replies.status as its parent channel.
printf 'ios\n' > "$REMOTE/.fm-secondmate-home"
printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' > "$REMOTE/.fm-secondmate-parent"
: > "$LOG"

cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) exit 90 ;;
  esac
done
[ "${FM_REMOTE_REPLY_FAIL_READ:-}" != 1 ] || exit 255
host=$1
entry=$2
shift 2
[ "$host" = remote-mac ] || exit 91
[ "$entry" = fm-remote-entrypoint.sh ] || exit 92
exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
SH
chmod +x "$FAKEBIN/fake-ssh"

remote_env() {
  FM_HOME="$PARENT" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims" \
  FM_SSH_BIN="$FAKEBIN/fake-ssh" \
  FM_FAKE_REMOTE_ENTRYPOINT="$ROOT/bin/fm-remote-entrypoint.sh" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/remote-jobs" \
  FM_REMOTE_REPLY_WAIT_SECONDS=0 \
  FM_REMOTE_REPLY_CROSSCHECK_SYNC=1 \
  "$@"
}

# One listener read and, for a result, its ingest. Sets READ_RC (source exit)
# and INGEST_RC (ingest exit, empty when there was nothing to ingest).
READS=0
read_channel() {
  local out
  READS=$((READS + 1))
  out="$TMP_ROOT/read.$READS"
  READ_RC=0
  INGEST_RC=
  remote_env "$ADAPTER" source ios > "$out" 2> "$out.err" || READ_RC=$?
  if [ "$READ_RC" -eq 0 ]; then
    INGEST_RC=0
    remote_env "$ADAPTER" ingest ios "$out" > "$out.ingest" 2>&1 || INGEST_RC=$?
  fi
  LAST_READ=$out
}

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}
cursor_offset() { sed -n 's/^offset=//p' "$CURSOR"; }
cursor_hash() { sed -n 's/^prefix_sha256=//p' "$CURSOR"; }
log_bytes() { LC_ALL=C wc -c < "$LOG" | tr -d ' '; }
count_line() { grep -cFx -- "$1" "$MIRROR" || true; }
count_text() { grep -cF -- "$1" "$MIRROR" || true; }
open_keys() { status_open_decisions "$MIRROR" | cut -f1; }

L1='done [at=1700000001]: first build verified'
L2='working [at=1700000002]: second step under test'
L3='needs-decision [key=ship-it] [at=1700000003]: ship the build?'
L4='done [at=1700000004]: today so far: 13 sends'
L4B='done [at=1700000004]: today so far: 11 sends (read back)'
L5='done [at=1700000005]: written after the edit'

test_trailing_edit_resyncs_by_content() {
  printf '%s\n' "$L1" "$L2" "$L3" > "$LOG"
  read_channel
  [ "$INGEST_RC" = 0 ] || fail "the first delivery did not ingest (rc ${INGEST_RC:-none}, read $READ_RC)"
  printf '%s\n' "$L4" >> "$LOG"
  read_channel
  [ "$INGEST_RC" = 0 ] || fail "the second delivery did not ingest"
  local before_edit
  before_edit=$(cursor_offset)
  [ "$before_edit" = "$(log_bytes)" ] || fail "the cursor did not reach the end of the log"
  # The remote mate corrects its last delivered line in place and keeps writing.
  printf '%s\n' "$L1" "$L2" "$L3" "$L4B" "$L5" > "$LOG"
  read_channel
  [ "$INGEST_RC" = 4 ] || fail "a prefix change was not re-synchronised (ingest rc ${INGEST_RC:-none}): $(cat "$LAST_READ.ingest")"
  assert_grep 'status=continuity-broken' "$LAST_READ" "the edited log was not reported as a continuity break"
  assert_grep 'blocked [key=remote-reply-continuity-ios]' "$MIRROR" "the break raised no incident"
  assert_contains "$(open_keys)" remote-reply-continuity-ios "the incident is not an open decision"
  assert_not_contains "$(status_own_open_decisions "$MIRROR")" remote-reply-continuity-ios \
    "the incident was counted as the mate's own decision"
  assert_equals "$(printf '%s\n' "$L1" "$L2" "$L3" | LC_ALL=C wc -c | tr -d ' ')" "$(cursor_offset)" \
    "the cursor did not move back to the last unchanged line"
  read_channel
  [ "$INGEST_RC" = 0 ] || fail "the re-read did not ingest: $(cat "$LAST_READ.ingest")"
  for line in "$L1" "$L2" "$L3" "$L4" "$L5"; do
    assert_equals 1 "$(count_line "$line")" "a line was lost or delivered twice: $line"
  done
  assert_equals 1 "$(count_line "$L4B$RESENT")" "the changed line was not delivered once marked as re-sent"
  assert_equals 0 "$(count_line "$L4B")" "the changed line was delivered without its re-sent mark"
  assert_grep 'resolved [key=remote-reply-continuity-ios]' "$MIRROR" "the incident did not close when the channel delivered again"
  assert_grep 're-sent 1 changed line(s), skipped 0 already-delivered line(s), delivered 1 new line(s)' "$MIRROR" \
    "the closing line does not report what the re-read did"
  assert_not_contains "$(open_keys)" remote-reply-continuity-ios "the incident stayed open after the channel delivered"
  assert_equals "$(log_bytes)" "$(cursor_offset)" "the cursor did not reach the end of the edited log"
  pass "a trailing in-place edit re-synchronises by content: nothing skipped, nothing twice, the changed line marked re-sent"
}

test_same_size_mid_file_edit() {
  local l2b
  # Same length as L2, so the log size does not change at all.
  l2b='working [at=1700000002]: second step under TEST'
  [ "${#l2b}" -eq "${#L2}" ] || fail "fixture: the edit must keep the line length"
  printf '%s\n' "$L1" "$l2b" "$L3" "$L4B" "$L5" > "$LOG"
  read_channel
  [ "$INGEST_RC" = 4 ] || fail "a same-size edit was not re-synchronised (ingest rc ${INGEST_RC:-none})"
  assert_equals 0 "$(cursor_offset)" "an edit in the first line block did not resume from the log start"
  read_channel
  [ "$INGEST_RC" = 0 ] || fail "the re-read after the same-size edit did not ingest"
  assert_equals 1 "$(count_line "$l2b$RESENT")" "the edited middle line was not re-sent once"
  for line in "$L1" "$L2" "$L3" "$L4" "$L5" "$L4B$RESENT"; do
    assert_equals 1 "$(count_line "$line")" "the same-size re-read duplicated or lost a line: $line"
  done
  assert_grep 're-sent 1 changed line(s), skipped 4 already-delivered line(s), delivered 0 new line(s)' "$MIRROR" \
    "the same-size closing line does not report the re-read"
  assert_not_contains "$(open_keys)" remote-reply-continuity-ios "the same-size incident stayed open"
  pass "a same-size edit in the middle of the log re-sends only the changed line"
}

test_unreachable_remote_keeps_the_break_for_retry() {
  local broken_offset broken_hash l6 incidents_before
  l6='done [at=1700000006]: after a transport failure'
  broken_offset=$(cursor_offset)
  broken_hash=$(cursor_hash)
  printf '%s\n' "$L1" "$L2" "$L3" "$L4B" "$L5" "$l6" > "$LOG"
  # An edit plus an append: the prefix changes and the log grows.
  sed 's/first build verified/first build VERIFIED/' "$LOG" > "$LOG.new" && mv "$LOG.new" "$LOG"
  remote_env "$ADAPTER" source ios > "$TMP_ROOT/break.result" || fail "the break read failed"
  incidents_before=$(count_text 'blocked [key=remote-reply-continuity-ios]')
  local rc=0
  FM_REMOTE_REPLY_FAIL_READ=1 remote_env "$ADAPTER" ingest ios "$TMP_ROOT/break.result" > "$TMP_ROOT/break.fail" 2>&1 || rc=$?
  [ "$rc" -ne 0 ] && [ "$rc" -ne 4 ] || fail "a re-sync the remote could not answer reported success (rc $rc)"
  rc=0
  assert_equals "$((incidents_before + 1))" "$(count_text 'blocked [key=remote-reply-continuity-ios]')" \
    "the incident was not raised before the remote answered"
  assert_equals "$broken_offset" "$(cursor_offset)" "a failed re-sync moved the cursor"
  assert_equals "$broken_hash" "$(cursor_hash)" "a failed re-sync changed the cursor hash"
  remote_env "$ADAPTER" ingest ios "$TMP_ROOT/break.result" > "$TMP_ROOT/break.retry" 2>&1 || rc=$?
  [ "$rc" -eq 4 ] || fail "the retried re-sync did not complete (rc $rc): $(cat "$TMP_ROOT/break.retry")"
  assert_equals "$((incidents_before + 1))" "$(count_text 'blocked [key=remote-reply-continuity-ios]')" \
    "the retry raised the same incident twice"
  # Replaying the same break after the repair only re-arms; it changes nothing.
  rc=0
  remote_env "$ADAPTER" ingest ios "$TMP_ROOT/break.result" > "$TMP_ROOT/break.replay" 2>&1 || rc=$?
  [ "$rc" -eq 4 ] || fail "a replayed repaired break was not accepted (rc $rc)"
  read_channel
  [ "$INGEST_RC" = 0 ] || fail "the re-read after the retried re-sync did not ingest"
  assert_equals 1 "$(count_line "$l6")" "the line written after the edit was not delivered once"
  assert_equals 1 "$(count_line 'done [at=1700000001]: first build VERIFIED'"$RESENT")" \
    "the edited first line was not re-sent"
  assert_not_contains "$(open_keys)" remote-reply-continuity-ios "the retried incident stayed open"
  pass "an unreachable remote during re-sync keeps the broken cursor and the retry completes once"
}

test_rearm_never_reuses_a_broken_cursor() {
  local good_offset good_hash broken_offset broken_hash
  good_offset=$(cursor_offset)
  good_hash=$(cursor_hash)
  # Break the channel and repair it, which records the broken cursor.
  sed 's/second step under test/second step under REVIEW/' "$LOG" > "$LOG.new" && mv "$LOG.new" "$LOG"
  read_channel
  [ "$INGEST_RC" = 4 ] || fail "the break before the re-arm check was not repaired"
  broken_offset=$good_offset
  broken_hash=$good_hash
  read_channel
  [ "$INGEST_RC" = 0 ] || fail "the re-read before the re-arm check did not ingest"
  # Someone puts the known-broken cursor back, as the hand repair once did.
  printf 'schema=fm-remote-reply-cursor.v1\noffset=%s\nprefix_sha256=%s\n' "$broken_offset" "$broken_hash" > "$CURSOR"
  local rc=0
  FM_REMOTE_REPLY_FAIL_READ=1 remote_env "$ADAPTER" arm ios > "$TMP_ROOT/arm-unreachable" 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a re-arm of a known-broken cursor succeeded while the remote was unreachable"
  assert_grep 'known broken' "$TMP_ROOT/arm-unreachable" "the refused re-arm did not say why"
  assert_absent "$PARENT/state/procevent/remote-reply-ios.source" "a known-broken cursor was registered"
  remote_env "$ADAPTER" arm ios > "$TMP_ROOT/arm" 2>&1 || fail "the re-arm did not re-synchronise: $(cat "$TMP_ROOT/arm")"
  assert_present "$PARENT/state/procevent/remote-reply-ios.source" "the re-synchronised cursor was not registered"
  [ "$(cursor_offset):$(cursor_hash)" != "$broken_offset:$broken_hash" ] \
    || fail "the re-arm registered the known-broken cursor"
  read_channel
  [ "$INGEST_RC" = 0 ] || [ "$READ_RC" = 75 ] || fail "the read after the re-arm failed"
  for line in "$L1" "$L2" "$L3" "$L4" "$L5"; do
    assert_equals 1 "$(count_line "$line")" "the re-arm repair duplicated a line: $line"
  done
  assert_equals 1 "$(count_line 'working [at=1700000002]: second step under REVIEW'"$RESENT")" \
    "the line edited before the re-arm was not re-sent once"
  # Leave no registration behind for the later tests, which read directly.
  rm -f "$PARENT/state/procevent/remote-reply-ios.source"
  pass "a re-arm never registers a cursor the reader reported broken"
}

test_line_past_the_bound_stays_stopped() {
  local tail_line rc=0 incidents
  # A complete line that can never fit in one read: the prefix is intact, so
  # there is nothing to re-synchronise to and the incident stays open.
  tail_line=$(head -c 70000 /dev/zero | tr '\0' 'x')
  printf 'done [at=1700000009]: %s\n' "$tail_line" >> "$LOG"
  read_channel
  [ "$INGEST_RC" = 3 ] || fail "an over-long line was not escalated (ingest rc ${INGEST_RC:-none}, read $READ_RC)"
  assert_grep 'cannot read past this line and stays stopped until firstmate acts' "$MIRROR" \
    "the over-long line incident does not say it needs firstmate"
  assert_contains "$(open_keys)" remote-reply-continuity-ios "the over-long line incident is not open"
  incidents=$(count_text 'blocked [key=remote-reply-continuity-ios]')
  remote_env "$ADAPTER" ingest ios "$LAST_READ" > /dev/null 2>&1 || rc=$?
  [ "$rc" -eq 3 ] || fail "a replayed over-long line returned rc $rc"
  assert_equals "$incidents" "$(count_text 'blocked [key=remote-reply-continuity-ios]')" \
    "a replayed over-long line raised the incident again"
  # The mate withdraws the line. The delivered prefix is unchanged, so the next
  # read continues from the same cursor and closes the incident.
  head -n 6 "$LOG" > "$LOG.new" && mv "$LOG.new" "$LOG"
  printf '%s\n' 'done [at=1700000010]: the long line was withdrawn' >> "$LOG"
  read_channel
  [ "$INGEST_RC" = 0 ] || fail "the read after the withdrawn line did not ingest (ingest rc ${INGEST_RC:-none}, read $READ_RC)"
  assert_equals 1 "$(count_line 'done [at=1700000010]: the long line was withdrawn')" \
    "the line after the withdrawn one was not delivered once"
  assert_not_contains "$(open_keys)" remote-reply-continuity-ios "the incident stayed open after the channel delivered"
  pass "an over-long line stops the channel with an open incident until the log is readable again"
}

test_stall_raises_and_clears_the_incident() {
  local before
  # A quiet read records progress; then nothing completes for longer than the bound.
  read_channel
  [ "$READ_RC" = 75 ] || fail "the quiet read before the stall check did not close empty (rc $READ_RC)"
  remote_env "$ADAPTER" crosscheck ios > /dev/null 2>&1 || true
  sleep 2
  FM_REMOTE_REPLY_STALL_SECONDS=1 remote_env "$ADAPTER" health > "$TMP_ROOT/health" 2>&1 \
    || fail "health failed: $(cat "$TMP_ROOT/health")"
  assert_grep 'remote reply channel for ios stalled: no completed read' "$MIRROR" "a stalled channel raised no incident"
  assert_contains "$(open_keys)" remote-reply-continuity-ios "the stall incident is not an open decision"
  before=$(count_text 'stalled: no completed read')
  FM_REMOTE_REPLY_STALL_SECONDS=1 remote_env "$ADAPTER" health > /dev/null 2>&1 || fail "the second health check failed"
  assert_equals "$before" "$(count_text 'stalled: no completed read')" "a second health check repeated the stall incident"
  read_channel
  [ "$READ_RC" = 75 ] || fail "the read that ends the stall did not complete (rc $READ_RC)"
  assert_grep 'remote reply channel for ios delivers again' "$MIRROR" \
    "a completed read did not close the stall incident"
  assert_not_contains "$(open_keys)" remote-reply-continuity-ios "the stall incident stayed open after a completed read"
  FM_REMOTE_REPLY_STALL_SECONDS=600 remote_env "$ADAPTER" health > /dev/null 2>&1 || fail "the healthy check failed"
  assert_equals "$before" "$(count_text 'stalled: no completed read')" "a healthy channel raised a stall incident"
  pass "a stalled channel opens one incident at once and a completed read closes it"
}

test_daily_crosscheck_reports_keys_never_seen() {
  local now old line rc=0
  now=$(date +%s)
  old=$((now - 7200))
  # Keys that reach the remote log but never the parent: the listener does not read them.
  printf '%s\n' \
    "needs-action [key=lost-act] [at=$old]: renew the certificate" \
    "blocked [key=lost-block] [at=$old]: waiting on DNS" \
    "ios needs-decision key=named-lost at=$old: refund or not?" \
    "needs-decision [key=gone] [at=$old]: asked then answered" \
    "resolved [key=gone] [at=$old]: answered on the remote" \
    "needs-decision [key=fresh-one] [at=$now]: asked a moment ago" \
    >> "$LOG"
  remote_env "$ADAPTER" crosscheck ios > "$TMP_ROOT/cc1" 2>&1 || fail "the cross-check failed: $(cat "$TMP_ROOT/cc1")"
  line=$(grep -F 'blocked [key=remote-reply-crosscheck-ios]' "$MIRROR" | tail -n 1)
  [ -n "$line" ] || fail "the cross-check did not report keys the parent never saw"
  assert_contains "$line" 'found 3 open key(s)' "the cross-check miscounted the missing keys"
  assert_contains "$line" 'lost-act (needs-action)' "the cross-check missed a needs-action key"
  assert_contains "$line" 'lost-block (blocked)' "the cross-check missed a blocked key"
  assert_contains "$line" 'named-lost (needs-decision)' "the cross-check missed a key in the named form"
  assert_not_contains "$line" 'ship-it' "the cross-check reported a key the parent saw"
  assert_not_contains "$line" 'gone' "the cross-check reported a resolved key"
  assert_not_contains "$line" 'fresh-one' "the cross-check reported a key still inside the delivery grace"
  assert_contains "$(open_keys)" remote-reply-crosscheck-ios "the cross-check finding is not an open decision"
  assert_not_contains "$(status_own_open_decisions "$MIRROR")" remote-reply-crosscheck-ios \
    "the cross-check finding was counted as the mate's own decision"
  remote_env "$ADAPTER" crosscheck ios > /dev/null 2>&1 || fail "the repeated cross-check failed"
  assert_equals 1 "$(count_text 'blocked [key=remote-reply-crosscheck-ios]')" "an unchanged finding was reported twice"
  # The parent receives the lines; the next check is clean and closes the finding.
  read_channel
  [ "$INGEST_RC" = 0 ] || fail "the delivery of the missing keys did not ingest"
  remote_env "$ADAPTER" crosscheck ios > "$TMP_ROOT/cc2" 2>&1 || fail "the clean cross-check failed"
  assert_grep 'resolved [key=remote-reply-crosscheck-ios]' "$MIRROR" "a clean cross-check did not close the finding"
  assert_not_contains "$(open_keys)" remote-reply-crosscheck-ios "the finding stayed open after a clean check"
  # An unreachable remote is noted once per episode and opens no decision.
  rc=0
  FM_REMOTE_REPLY_FAIL_READ=1 remote_env "$ADAPTER" crosscheck ios > "$TMP_ROOT/cc-fail" 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a cross-check that could not reach the remote reported success"
  FM_REMOTE_REPLY_FAIL_READ=1 remote_env "$ADAPTER" crosscheck ios >> "$TMP_ROOT/cc-fail" 2>&1 || true
  assert_equals 1 "$(count_text 'daily reply-channel cross-check for ios could not run')" \
    "an unreachable remote was not noted exactly once in one episode: $(cat "$TMP_ROOT/cc-fail")"
  pass "the daily cross-check reports open remote keys the parent never saw and closes when they arrive"
}

test_crosscheck_reports_a_lost_reopening() {
  local first second line
  first=$(($(date +%s) - 7200))
  second=$((first + 60))
  remote_env "$ADAPTER" crosscheck ios > /dev/null 2>&1 || fail "the baseline cross-check failed"
  printf '%s\n' "blocked [key=deploy] [at=$first]: waiting on the deploy window" >> "$LOG"
  read_channel
  [ "$INGEST_RC" = 0 ] || fail "the first opening did not ingest"
  printf '%s\n' "resolved [key=deploy] [at=$first]: deployed" >> "$LOG"
  read_channel
  [ "$INGEST_RC" = 0 ] || fail "the resolution did not ingest"
  # The re-opening reaches the remote log but not the parent.
  printf '%s\n' "blocked [key=deploy] [at=$second]: the deploy failed again" >> "$LOG"
  remote_env "$ADAPTER" crosscheck ios > "$TMP_ROOT/cc-reopen" 2>&1 \
    || fail "the cross-check failed: $(cat "$TMP_ROOT/cc-reopen")"
  line=$(grep -F 'blocked [key=remote-reply-crosscheck-ios]' "$MIRROR" | tail -n 1)
  assert_contains "$line" 'deploy (blocked)' "the cross-check missed a lost re-opening of a key the parent saw before"
  assert_contains "$(open_keys)" remote-reply-crosscheck-ios "the lost re-opening opened no finding"
  read_channel
  [ "$INGEST_RC" = 0 ] || fail "the re-opening did not ingest"
  remote_env "$ADAPTER" crosscheck ios > "$TMP_ROOT/cc-reopen2" 2>&1 \
    || fail "the clean cross-check failed: $(cat "$TMP_ROOT/cc-reopen2")"
  assert_not_contains "$(open_keys)" remote-reply-crosscheck-ios "the finding stayed open after the re-opening arrived"
  pass "the cross-check reports a lost re-opening of a key and clears when it arrives"
}

test_health_runs_a_due_crosscheck() {
  local old
  old=$(($(date +%s) - 7200))
  remote_env "$ADAPTER" crosscheck ios > /dev/null 2>&1 || fail "the baseline cross-check failed"
  printf '%s\n' "blocked [key=lost-later] [at=$old]: lost after the last check" >> "$LOG"
  # Not due yet: health starts no check.
  remote_env "$ADAPTER" health > /dev/null 2>&1 || fail "health failed"
  assert_no_grep 'lost-later' "$MIRROR" "health ran a cross-check that was not due"
  sleep 2
  FM_REMOTE_REPLY_CROSSCHECK_SECONDS=1 FM_REMOTE_REPLY_CROSSCHECK_RETRY_SECONDS=1 \
    remote_env "$ADAPTER" health > /dev/null 2>&1 || fail "health with a due cross-check failed"
  assert_grep 'lost-later (blocked)' "$MIRROR" "health did not run the due cross-check"
  pass "the watcher's health check runs the cross-check when it is due"
}

test_retirement_closes_open_findings() {
  # The finding from the previous test is open. Retirement closes it with the
  # channel rather than leaving it open forever.
  assert_contains "$(open_keys)" remote-reply-crosscheck-ios "fixture: no open finding before retirement"
  remote_env "$ADAPTER" retire ios > "$TMP_ROOT/retire" 2>&1 || fail "retirement failed: $(cat "$TMP_ROOT/retire")"
  assert_grep 'remote reply channel for ios was retired' "$MIRROR" \
    "retirement left the cross-check finding open"
  assert_not_contains "$(open_keys)" remote-reply-crosscheck-ios "the finding stayed open after retirement"
  pass "retirement closes open channel findings"
}

# The real watcher cycle runs the health check, so a stalled channel becomes an
# incident line in the mate's status stream and the same cycle wakes the
# supervisor on it, rather than leaving only a routine stale note.
test_watcher_cycle_wakes_on_a_stalled_channel() {
  local home="$TMP_ROOT/watch-home" out="$TMP_ROOT/watch.out" pid
  mkdir -p "$home/data" "$home/state/procevent" "$home/state/remote-replies"
  cp "$PARENT/data/secondmates.md" "$home/data/secondmates.md"
  printf 'schema=fm-remote-reply-cursor.v1\noffset=0\nprefix_sha256=%s\n' "$(sha256_file /dev/null)" \
    > "$home/state/remote-replies/ios.cursor"
  fm_test_track_watcher_state "$home/state"
  sleep 2
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_REMOTE_REPLY_STALL_SECONDS=1 \
    FM_REMOTE_REPLY_CROSSCHECK_SYNC=1 FM_SSH_BIN="$FAKEBIN/fake-ssh" FM_REMOTE_REPLY_FAIL_READ=1 \
    "$ROOT/bin/fm-watch.sh" > "$out" 2>&1 &
  pid=$!
  for _ in $(seq 1 300); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "the watcher did not wake on the stalled channel: $(cat "$out")"
  fi
  wait "$pid" 2>/dev/null || true
  assert_grep 'remote reply channel for ios stalled' "$home/state/ios.status" \
    "the watcher cycle raised no stall incident"
  assert_grep "signal: $home/state/ios.status" "$out" "the watcher did not wake on the incident line"
  pass "the watcher cycle raises the stall incident and wakes on it"
}

fm_test_run \
  test_trailing_edit_resyncs_by_content \
  test_same_size_mid_file_edit \
  test_unreachable_remote_keeps_the_break_for_retry \
  test_rearm_never_reuses_a_broken_cursor \
  test_line_past_the_bound_stays_stopped \
  test_stall_raises_and_clears_the_incident \
  test_daily_crosscheck_reports_keys_never_seen \
  test_crosscheck_reports_a_lost_reopening \
  test_health_runs_a_due_crosscheck \
  test_retirement_closes_open_findings \
  test_watcher_cycle_wakes_on_a_stalled_channel
