#!/usr/bin/env bash
# fm-task-inbox-lib.sh - the per-task steering inbox: durable records plus a
# constant doorbell.
#
# ONE owner of the steering-inbox contract: the record format, sequence
# allocation, the idempotent re-enqueue dedup, the handled/ acknowledgement,
# the self-describing doorbell line, and the watcher's re-ring ladder policy.
# bin/fm-send.sh writes and rings locally, the host-local remote steer leg
# (bin/fm-remote-secondmate-control.sh cmd_send) writes idempotently and rings
# on the remote host, bin/fm-watch.sh polls and re-rings, and the brief
# scaffold (bin/fm-brief.sh) tells the worker how to read and acknowledge;
# none of them restates the format.
#
# Design (captain-adopted, data/fm-send-reliability-reframe-s1/report.md): the
# payload moves to the filesystem, which is reliable; the backend endpoint carries
# only a short constant doorbell line. While the endpoint remains available, that
# line does not need to be reliable because ringing it again is free. A
# duplicated doorbell is a no-op by construction (the worker finds the inbox
# empty or already handled), and a swallowed doorbell is detected by the
# absence of the worker's acknowledgement and re-rung on a bounded schedule.
# A positively dead or missing endpoint bypasses that schedule without being
# submitted to, and its unhandled record surfaces through the ordinary stale wake
# into stuck-crewmate-recovery.
#
# Layout under <state-dir>:
#   <task>.inbox/NNN.msg       one durable steer, numeric sequence, atomic rename
#   <task>.inbox/handled/      the worker's `mv` here IS the acknowledgement
#   <task>.inbox/.seq.lock     serializes sequence allocation across writers
#                              (the session and the away daemon)
#   <task>.inbox/.ring-state   watcher re-ring ladder: "<msg>\t<count>\t<epoch>"
#   <task>.inbox/.busy-state   consecutive busy deferrals: "<msg>\t<count>\t<since-epoch>"
#   <task>.inbox/.escalated    oldest-message name already surfaced as stale,
#                              so later polls suppress another escalation
#   <task>.inbox/.retry-ring   name of a fire-and-forget record still owed its
#                              one retry ring (fm_task_inbox_mark_retry)
#   <task>.inbox/.ring.lock    held by the one committed-first ring in flight
#   <task>.inbox/.ring-wanted  a writer coalesced into that ring and needs one
#                              more ring after it (fm_task_inbox_ring_bounded)
#
# Record format (fm_task_inbox_write / fm_task_inbox_body):
#   schema=fm-task-inbox.v1
#   at=<utc timestamp>
#   body-terminator=1          present on records written with a synthetic final newline
#   delivery=fire-and-forget   present only when the re-ring ladder must ignore it
#                              (it still gets one retry ring; see below)
#   --
#   <exact message text; newlines are legal; a marked secondmate request keeps
#    its from-firstmate marker and corr token verbatim in this body>
#
# Sequence numbers are never reused within a task: allocation scans both the
# inbox root and handled/, so a message is processed at most once per worker
# lifetime even if every doorbell is duplicated. Concurrent writers serialize
# on .seq.lock; the worst racing outcome is ordering, never loss.
#
# Re-ring ladder (fm_task_inbox_due_action): an unhandled message older than
# FM_TASK_INBOX_GRACE_SECS is due one delivery attempt per grace period; an
# attempt may ring or be skipped to protect another draft in a proven pending
# composer; an unsubmitted copy of this doorbell, whole or truncated, is
# submitted or replaced (fm_task_inbox_ring). After
# FM_TASK_INBOX_RING_MAX attempts without an acknowledgement it escalates. The
# caller owns the busy and recovery-grade endpoint checks: due actions deferred
# by the caller's delivery guard consume a separate durable consecutive-poll budget,
# FM_TASK_INBOX_BUSY_MAX. At that bound the same escalation path surfaces a
# stuck-busy reason without submission. With config/task-inbox-busy-bound present,
# the watcher instead waits for BUSY_TURN_MAX_SECS since the first consecutive
# busy-deferred due check; the reason includes elapsed seconds and deferral count.
# An allowed due check or acknowledgement resets both the count and start time.
# Legacy two-field busy records start their time bound on the next busy check.
# fm-busy-lib.sh owns the backend-specific delivery guard.
# Fire-and-forget retries remain outside escalation. A positively
# dead or missing endpoint skips delivery and the ladder and escalates directly.
# This library owns the schedule, durable budgets, and escalation marker.
# If delivery-attempt or busy-deferral bookkeeping fails while the record remains unhandled,
# the caller surfaces that failure instead of retrying silently; a concurrently
# removed inbox is a quiet no-op. Escalation deliberately queues the wake before
# writing the deduplication marker: normal polls surface a message once, while a
# crash or marker failure may produce a rare duplicate rather than silently lose
# a wake.
#
# Retry ring (fm_task_inbox_mark_retry): only while config/wait-no-turns is
# present. A fire-and-forget record never enters the ladder, but when
# fm-send's ring at enqueue did not land
# (fm_task_inbox_ring returned 1 or 2) it marks the record, and one grace later
# the due action is `retry`: once the worker has no open decision of its own,
# the watcher rings once more and spends the mark
# whatever the result, so the record never rings a third time and never
# escalates. A waiting worker does not poll its inbox (bin/fm-brief.sh), so
# without this retry the record could sit unread until a checkpoint. A pending ordinary record's
# ladder rings the same inbox, so the retry waits behind it, and an
# acknowledged record drops its mark. The remote steer leg has no watcher
# ladder and owes no retry.
#
# Committed-first ring (fm_task_inbox_ring_bounded): fm-send and the remote
# send leg ring a record they have just committed through this, not through a
# bare fm_task_inbox_ring, because a ring can block for minutes on a loaded
# backend while the record is already the delivery. The first attempt runs in a child
# process bounded by FM_TASK_INBOX_RING_WAIT_SECS; the writer then returns.
# A record whose first attempt did not ring - skipped, unreached, or still
# running at the bound - gets a detached follow-up ringer in its own process
# group that retries after each FM_TASK_INBOX_RING_BACKOFF delay, each attempt
# bounded the same way, and stops at the first ring that lands, at an exited
# endpoint, or once the inbox holds no unhandled record. This holds for
# ordinary and fire-and-forget records alike. For an ordinary record the
# watcher's re-ring ladder above stays the backstop after that; a
# fire-and-forget record has only the retry ring above as a further backstop.
# Rings for one inbox coalesce: the doorbell names the whole inbox, so a writer
# that finds a ring in flight (.ring.lock) leaves .ring-wanted and returns, and
# the holder rings once more after it releases. A remote writer rings in
# detached mode: it runs no inline attempt and starts the follow-up ringer
# detached at once with an immediate first round, so its leg returns right
# after the commit. Its parent sees the leg's stdout only when the remote job completes,
# which is then immediately after the commit; the leg still announces the
# commit (fm_task_inbox_announce_committed) so a transport lost after that
# cannot make the committed record look lost.
#
# Inbox names containing bytes outside printable ASCII are unsupported. The
# doorbell refuses them rather than sending terminal control bytes to a pane.
#
# fm_task_inbox_ring requires bin/fm-backend.sh's dispatch (sourced below) and
# bin/fm-busy-lib.sh's classifier (sourced on first use); the other helpers are
# dependency-light. Sourced by bin/fm-send.sh, bin/fm-watch.sh, and tests. No
# side effects on source beyond its sourced libraries.
#
# Tunables (env):
#   FM_TASK_INBOX_GRACE_SECS   default 90; delivery-attempt grace and spacing
#   FM_TASK_INBOX_RING_MAX     default 3; delivery attempts before escalation
#   FM_TASK_INBOX_SETTLE_SECS  default 0.5; pause before each composer read-back
#   FM_TASK_INBOX_BUSY_MAX     default 2; consecutive busy-deferred due polls before escalation
#   FM_TASK_INBOX_RING_WAIT_SECS  default 15; bound on one committed-first ring attempt
#   FM_TASK_INBOX_RING_BACKOFF    default "5 15 30"; follow-up ringer delays in seconds

_FM_TASK_INBOX_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Both dependencies are canonical lint roots in their own right. Keep them as
# analysis boundaries here so ShellCheck's external-source traversal does not
# recursively duplicate the full backend graph for every inbox consumer.
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-backend.sh"

FM_TASK_INBOX_SCHEMA='fm-task-inbox.v1'
FM_TASK_INBOX_GRACE_DEFAULT=90
FM_TASK_INBOX_RING_MAX_DEFAULT=3
FM_TASK_INBOX_SETTLE_DEFAULT=0.5
FM_TASK_INBOX_BUSY_MAX_DEFAULT=2
FM_TASK_INBOX_LOCK_WAIT_DEFAULT=5
FM_TASK_INBOX_RING_WAIT_DEFAULT=15
FM_TASK_INBOX_RING_BACKOFF_DEFAULT='5 15 30'
# Wanted-driven rounds one follow-up ringer may run before it stops; a burst
# longer than this is left to the watcher's ladder.
FM_TASK_INBOX_RING_ROUNDS=4
# The stdout line a remote writer prints once its record is committed.
FM_TASK_INBOX_COMMITTED_MARK='fm-task-inbox-committed'
# Non-space characters a composer piece of our doorbell needs before it is
# claimed as ours, verified Enters for a held doorbell, and Ctrl-U presses for
# a held piece of one. Constants: no caller has a reason to vary them.
FM_TASK_INBOX_FRAGMENT_MIN=24
FM_TASK_INBOX_SUBMIT_TRIES=3
FM_TASK_INBOX_CLEAR_PRESSES=12

fm_task_inbox_grace_secs() {
  local g=${FM_TASK_INBOX_GRACE_SECS:-$FM_TASK_INBOX_GRACE_DEFAULT}
  case "$g" in ''|*[!0-9]*) g=$FM_TASK_INBOX_GRACE_DEFAULT ;; esac
  printf '%s' "$g"
}

# Seconds to let a composer settle before reading it back. Fractional, and
# validated like every other knob here: a value that is not a plain decimal
# would make the `sleep` fail, and this library degrades instead of aborting
# the watcher that calls the ring bare under `set -e`.
fm_task_inbox_settle_secs() {
  local s=${FM_TASK_INBOX_SETTLE_SECS:-$FM_TASK_INBOX_SETTLE_DEFAULT}
  case "$s" in ''|.|*[!0-9.]*|*.*.*) s=$FM_TASK_INBOX_SETTLE_DEFAULT ;; esac
  printf '%s' "$s"
}

fm_task_inbox_ring_max() {
  local m=${FM_TASK_INBOX_RING_MAX:-$FM_TASK_INBOX_RING_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_RING_MAX_DEFAULT ;; esac
  printf '%s' "$m"
}

fm_task_inbox_busy_max() {
  local m=${FM_TASK_INBOX_BUSY_MAX:-$FM_TASK_INBOX_BUSY_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT ;; esac
  # Check the length before numeric comparison so oversized input cannot overflow.
  if [ "${#m}" -gt 9 ] || [ "$m" -eq 0 ]; then
    m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT
  fi
  printf '%s' "$m"
}

# Persist before returning "<count> <since-epoch>", so a fresh watcher continues
# the same bounded wait. A removed or acknowledged record is a quiet no-op.
fm_task_inbox_record_busy() {  # <state-dir> <task-id> <record-path>
  local dir base previous count since now
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  { IFS=$(printf '\t') read -r previous count since < "$dir/.busy-state"; } 2>/dev/null || true
  [ "${previous:-}" = "$base" ] || { count=0; since=; }
  case "${count:-}" in ''|*[!0-9]*) count=0; since= ;; esac
  [ -f "$3" ] || { printf '0 0'; return 0; }
  now=$(date +%s)
  case "${since:-}" in ''|*[!0-9]*) since=$now ;; esac
  if [ "${#since}" -gt 10 ] || [ "$since" -eq 0 ] || [ "$since" -gt "$now" ]; then
    since=$now
  fi
  since=$((10#$since))
  count=$((count + 1))
  if ! { printf '%s\t%s\t%s\n' "$base" "$count" "$since" > "$dir/.busy-state"; } 2>/dev/null; then
    [ -f "$3" ] || { printf '0 0'; return 0; }
    return 1
  fi
  printf '%s %s' "$count" "$since"
}

fm_task_inbox_clear_busy() {  # <state-dir> <task-id>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  rm -f "$dir/.busy-state" 2>/dev/null
}

fm_task_inbox_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox' "$1" "$2"
}

# Serializes a local inbox enqueue with parking the same task.
fm_task_inbox_delivery_lock_path() {  # <state-dir> <task-id>
  printf '%s/.%s.inbox-delivery.lock' "$1" "$2"
}

fm_task_inbox_handled_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox/handled' "$1" "$2"
}

# Numeric sequence of one record basename, or fail for a non-record name.
fm_task_inbox_seq_of() {  # <basename>
  local n=${1%.msg}
  [ "$n" != "$1" ] || return 1
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$((10#$n))"
}

# Next unused sequence, scanning the inbox root AND handled/ so an
# acknowledged sequence is never reissued. Caller must hold .seq.lock.
fm_task_inbox_next_seq() {  # <inbox-dir>
  local dir=$1 max=0 d f n
  for d in "$dir" "$dir/handled"; do
    for f in "$d"/*.msg; do
      [ -e "$f" ] || continue
      n=$(fm_task_inbox_seq_of "${f##*/}") || continue
      [ "$n" -le "$max" ] || max=$n
    done
  done
  printf '%03d' "$((max + 1))"
}

fm_task_inbox_lock_acquire() {  # <lock-path>
  local lock=$1 wait=${FM_TASK_INBOX_LOCK_WAIT_SECS:-$FM_TASK_INBOX_LOCK_WAIT_DEFAULT}
  local deadline probe
  case "$wait" in ''|*[!0-9]*) wait=$FM_TASK_INBOX_LOCK_WAIT_DEFAULT ;; esac
  probe=$(mktemp "${lock%/*}/.lock-probe.XXXXXX") || return 1
  rm -f "$probe" || return 1
  if [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
    fm_lock_try_create "$lock" && return 0
  fi
  deadline=$(( $(date +%s) + wait ))
  while ! fm_lock_try_acquire "$lock"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 0.1
  done
}

# Write one record into the next sequence slot: temp-write, then atomic
# rename. Prints the record path. Caller must hold .seq.lock.
_fm_task_inbox_write_record_locked() {  # <inbox-dir> <text> [delivery-mode]
  local dir=$1 text=$2 delivery_mode=${3:-} seq tmp rec status=0
  seq=$(fm_task_inbox_next_seq "$dir")
  rec="$dir/$seq.msg"
  tmp=$(mktemp "$dir/.staging.XXXXXX") || return 1
  {
    printf 'schema=%s\n' "$FM_TASK_INBOX_SCHEMA"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    case "$text" in
      *$'\n') : ;;
      *) printf 'body-terminator=1\n' ;;
    esac
    [ "$delivery_mode" != fire-and-forget ] || printf 'delivery=fire-and-forget\n'
    printf -- '--\n'
    case "$text" in
      *$'\n') printf '%s' "$text" ;;
      *) printf '%s\n' "$text" ;;
    esac
  } > "$tmp" && mv "$tmp" "$rec" || status=1
  [ "$status" -eq 0 ] || { rm -f "$tmp"; return 1; }
  printf '%s' "$rec"
}

# Durably enqueue one steer: temp-write, then atomic rename into the next
# sequence slot. Prints the record path. Fails without a partial record.
fm_task_inbox_write() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock rec status=0
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# Durably enqueue one steer at most once: when a record with the exact same
# body and delivery mode already exists, unhandled or acknowledged in handled/,
# no new record is written and the existing record's path is printed instead.
# This is the enqueue primitive for a transport that can fail with completion
# unknown (the remote steer leg over ssh): the caller's safe recovery is to run
# the same enqueue again, and this dedup is what makes the re-run land on the
# same record instead of a duplicate the worker would act on twice. Two
# distinct logical requests never collapse in practice because a marked
# secondmate request embeds a per-request correlation token in its body. The
# local plane keeps plain fm_task_inbox_write: its outcome is synchronous, so
# a repeated identical local steer is a deliberate new instruction.
fm_task_inbox_write_idempotent() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock want have f rec='' status=0
  local first_line=${3%%$'\n'*} scan_dir
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  if want=$(mktemp "$dir/.dedup.XXXXXX") && have=$(mktemp "$dir/.dedup.XXXXXX"); then
    if printf '%s' "$text" > "$want"; then
      # One grep per directory replaces per-record parsing of unrelated history.
      # Header/other-line hits are harmless: mode and exact body still decide.
      # Empty bodies also match the separator, including empty legacy records.
      [ -n "$text" ] || first_line=--
      while IFS= read -r -d '' f; do
        if [ ! -e "$f" ]; then
          case "$f" in
            "$dir"/*.msg)
              f="$dir/handled/${f##*/}"
              [ -e "$f" ] || continue
              ;;
            *) continue ;;
          esac
        fi
        if [ "$delivery_mode" = fire-and-forget ]; then
          fm_task_inbox_is_fire_and_forget "$f" || continue
        elif fm_task_inbox_is_fire_and_forget "$f"; then
          continue
        fi
        if ! fm_task_inbox_body "$f" > "$have" 2>/dev/null; then
          case "$f" in
            "$dir"/*.msg)
              f="$dir/handled/${f##*/}"
              fm_task_inbox_body "$f" > "$have" 2>/dev/null || continue
              ;;
            *) continue ;;
          esac
        fi
        cmp -s "$want" "$have" || continue
        [ ! -e "$dir/handled/${f##*/}" ] || f="$dir/handled/${f##*/}"
        rec=$f
        break
      done < <(
        # Expand handled/ only AFTER scanning pending records: an acknowledgement
        # racing grep must remain visible even if its original path disappeared.
        for scan_dir in "$dir" "$dir/handled"; do
          # A read/argument-limit error must not turn an exact retry into a new
          # request. Fall back to the original scan only on error, not no-match.
          LC_ALL=C grep -lFx --null -- "$first_line" "$scan_dir"/*.msg 2>/dev/null || {
            [ "$?" -eq 1 ] || printf '%s\0' "$scan_dir"/*.msg
          }
        done
      )
    else
      status=1
    fi
    rm -f "$want" "$have"
  else
    rm -f "${want:-}" 2>/dev/null || true
    status=1
  fi
  if [ "$status" -eq 0 ] && [ -z "$rec" ]; then
    rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fi
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# The exact enqueued text back out of a record.
fm_task_inbox_body() {  # <record-path>
  local meta body_offset synthetic total count
  [ -f "$1" ] || return 1
  meta=$(LC_ALL=C awk '
    $0 == "body-terminator=1" { synthetic=1 }
    { bytes += length($0) + 1 }
    $0 == "--" { printf "%d\t%d\n", bytes, synthetic; exit }
  ' "$1") || return 1
  IFS=$(printf '\t') read -r body_offset synthetic <<EOF
$meta
EOF
  case "$body_offset" in ''|*[!0-9]*) return 1 ;; esac
  total=$(wc -c < "$1") || return 1
  count=$((total - body_offset))
  if [ "$synthetic" = 1 ]; then
    [ "$count" -gt 0 ] || return 1
    count=$((count - 1))
  fi
  dd if="$1" bs=1 skip="$body_offset" count="$count" 2>/dev/null
}

# The constant self-describing doorbell line for the inbox containing a record.
# It names the inbox by the literal "$FM_TASK_INBOX", which bin/fm-spawn.sh
# exports into every launch as the inbox's absolute path, so the worker can
# resolve it from its own environment even after losing its brief context.
# The short `<task>.inbox` name follows as the fallback for a worker launched
# before that export, whose brief carries the full path (bin/fm-dod-lib.sh
# role contract, bin/fm-brief.sh inbox section). No absolute path is printed,
# so the line's length never grows with the home's depth: a long line wraps
# past what a harness composer read can prove, and a Herdr submit then reports
# it did not reach the pane on every re-ring. The leading `: ` is the POSIX
# shell no-op, so the same line typed into a pane whose agent has exited (a
# bare shell) runs nothing; see the dead-pane note in the header. A
# non-printable inbox name fails without output so terminal controls never
# reach the pane's line discipline.
fm_task_inbox_doorbell_line() {  # <record-path>
  local dir=${1%/*} abs name quoted LC_ALL=C
  abs=$(cd "$dir" 2>/dev/null && pwd) || abs=$dir
  abs=${abs%/handled}
  name=${abs##*/}
  case "$name" in
    ''|*[![:print:]]*) return 1 ;;
  esac
  quoted=$(printf '%s' "$name" | sed "s/'/'\\\\''/g")
  printf ": Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your '%s' steering inbox, read and act on each in numeric order, then mv each into its handled/." \
    "$quoted"
}

# Ring the doorbell, best-effort: one endpoint-liveness pre-check, a read of
# what the composer already holds, one advisory composer pre-check, then the
# backend's submit machinery with a minimal retry budget.
# Returns 0 rang, 1 skipped because the composer PROVENLY holds pending text
# other than our own doorbell (the watcher re-rings later), 2 the doorbell did
# not reach (the backend send failed, or our own doorbell stayed unsubmitted
# after its verified Enter retries), 3 skipped because the endpoint is
# positively dead or missing (nothing typed; recovery owns the record). No
# return value is delivery proof; the acknowledgement move is the only
# delivery signal.
# Our own doorbell left in the composer by an earlier ring - an Enter that
# never landed, or a typed line the backend's submit core refused - is the
# stuck-steer failure: every later ring saw a pending composer and skipped, so
# the worker never read the message. It is recognized from the composer's
# text, whatever the classifier verdict (fm_task_inbox_composer_own): the whole
# line is submitted with Enter and verified, busy or not, because a busy agent
# queues it and the shared queued-Enter policy stops the retries there; its
# head or its tail (a truncated or partly cleared line) is cleared and the
# doorbell rung fresh. Text that is not ours is never touched:
# a composer showing only a paste placeholder is our collapsed burst only in
# the read-back below, and only when THIS call proved the composer empty and
# then typed the line into it. Every other reading of that shape - a cold
# read, a weaker pre-send verdict, or a type the backend refused - may be a
# person's own collapsed paste, and is left to the ladder.
# The skip is deliberately narrow: only an exact `pending` verdict can defer,
# because there our Enter could submit someone's real half-typed content.
# `pending-unproven` and `unknown` still ring - the worst outcome is a garbled
# CONSTANT line the worker recovers semantically, while skipping on ambiguous
# verdicts would starve a harness whose idle screen the classifier cannot
# positively identify (that classifier is advisory here by design).
# A fresh ring whose submit stays unconfirmed is read back once more, so a line
# that was typed but not submitted is submitted (or a partial one cleared) now
# rather than left for the next ring. A composer this call proved empty before
# typing, holding text it cannot match after an unconfirmed submit, still holds
# that unsubmitted line in a shape the classifier cannot name, or hides it
# behind a composer that cannot be read, so the ring reports it unreached
# rather than rung.
# A composer already holding exactly our own doorbell line is a previous ring
# whose Enter never landed, so it is submitted rather than skipped, unless the
# agent is truly busy: that needs a native busy verdict that the recorded task's
# shared classifier does not overrule (fm_task_inbox_ring_busy).
fm_task_inbox_ring() {  # <backend> <target> <record-path> [expected-label]
  local backend=$1 target=$2 rec=$3 label=${4:-} line cstate verdict
  case "$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || true)" in
    dead|missing) return 3 ;;
  esac
  if ! line=$(fm_task_inbox_doorbell_line "$rec"); then
    return 2
  fi
  case "$(fm_task_inbox_composer_own "$backend" "$target" "$line" "$label")" in
    exact)
      ! fm_task_inbox_ring_busy "$backend" "$target" "$rec" "$label" || return 1
      _fm_task_inbox_submit_own "$backend" "$target" "$line" "$label"
      return
      ;;
    fragment)
      _fm_task_inbox_clear_own "$backend" "$target" "$line" "$label" || return 2
      ;;
  esac
  cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
  [ "$cstate" != pending ] || return 1
  # Accepted residual race: terminal input and Enter are separate delivery
  # steps, so an agent exiting after the liveness check could leave a bare
  # shell only a suffix; the `: ` prefix protects complete lines only. Do not
  # add process-bound atomic delivery here unless an incident reopens this.
  if ! verdict=$(fm_backend_send_text_submit "$backend" "$target" "$line" 2 0.4 0.3 "$label" 2>/dev/null); then
    return 2
  fi
  # Only a confirmed submit skips the read-back; every other verdict (pending,
  # unknown, send-failed after a refused proof, ...) is never proof either way.
  [ "$verdict" != empty ] || return 0
  sleep "$(fm_task_inbox_settle_secs)"
  case "$(fm_task_inbox_composer_own "$backend" "$target" "$line" "$label")" in
    exact)
      _fm_task_inbox_submit_own "$backend" "$target" "$line" "$label"
      return
      ;;
    collapsed)
      # Our own burst only when this call proved the composer empty and the
      # backend did not refuse the type; anything else is someone's paste.
      if [ "$cstate" != empty ] || [ "$verdict" = send-failed ]; then
        return 2
      fi
      _fm_task_inbox_submit_own "$backend" "$target" "$line" "$label"
      return
      ;;
    fragment)
      _fm_task_inbox_clear_own "$backend" "$target" "$line" "$label" || true
      return 2
      ;;
    foreign|unreadable)
      # This call proved the composer empty before typing, so text it cannot
      # match is the line we typed in whatever shape the harness renders it
      # now, and a composer it cannot read at all is no proof either. With the
      # submit never confirmed, both report unreached so the ladder and the
      # fire-and-forget retry own the record.
      if [ "$cstate" = empty ] && [ "$verdict" != send-failed ]; then
        return 2
      fi
      ;;
  esac
  [ "$verdict" != send-failed ] || return 2
  return 0
}

# Whether the ring's target is busy: the backend's native verdict is busy and,
# when the record's task has metadata, fm-busy-lib.sh's classifier agrees. A
# native read that is not busy never defers, so a stale recorded busy (a manual
# interrupt fires no Stop hook) cannot strand our doorbell. A native busy alone
# does not defer either: a Herdr `working` left over a Claude pane whose hooks
# report idle would keep skipping our doorbell while the watcher's guard calls
# the pane idle and spends the ladder toward a false escalation. The classifier
# gets the same 40-line tail the watcher passes, so its launch-prompt and
# launch-auth checks apply here too. Without metadata the native verdict stands.
fm_task_inbox_ring_busy() {  # <backend> <target> <record-path> [expected-label]
  local dir=${3%/*} state task harness tail40
  [ "$(fm_backend_busy_state "$1" "$2" 2>/dev/null)" = busy ] || return 1
  dir=${dir%/handled}
  task=${dir##*/}
  task=${task%.inbox}
  state=${dir%/*}
  [ -n "$task" ] && [ -f "$state/$task.meta" ] || return 0
  if ! declare -F fm_busy_is_busy >/dev/null; then
    # shellcheck source=/dev/null
    . "$_FM_TASK_INBOX_LIB_DIR/fm-busy-lib.sh" || return 0
  fi
  harness=$(fm_meta_get "$state/$task.meta" harness)
  tail40=$(fm_backend_capture "$1" "$2" 40 "${4:-}" 2>/dev/null) || tail40=
  fm_busy_is_busy "$1" "$2" "$harness" "$task" "$state" "$tail40" 2>/dev/null
}

# What the composer holds relative to our doorbell <line>, ignoring line
# wrapping, whitespace, and the invisible U+2063 operational mark:
#   exact       our line, once or repeated, and nothing else
#   fragment    a piece of our line by the one ownership rule below
#               (_fm_task_inbox_own_piece): the HEAD or the TAIL of it, at
#               least FM_TASK_INBOX_FRAGMENT_MIN non-space characters long.
#               Anchored at one end because that is the only shape a
#               truncated type leaves: an interior phrase of the line is
#               ordinary English a person plausibly typed themselves ("read
#               and act on each in numeric order"), and reads `foreign`
#               however long it is.
#   collapsed   paste placeholders alone
#   foreign     any other text, including any mix of placeholders and literal
#               text: a placeholder hides whatever it swallowed, so nothing in
#               such a composer can be proved ours
#   empty       nothing
#   unreadable  no composer could be read
# `collapsed` is the shape Claude leaves when it collapses one fast literal
# burst (fm_composer_strip_paste_placeholders_var owns it, and the herdr submit
# proof accepts it as our payload shown). It carries no text of its own, so it
# proves ownership only to a caller that itself proved our doorbell was the
# last thing typed into that composer: nothing else can tell it from a
# person's own collapsed paste.
fm_task_inbox_composer_own() {  # <backend> <target> <line> [expected-label]
  local held want literal
  fm_backend_source "$1" || { printf 'unreadable'; return 0; }
  held=$(_fm_task_inbox_composer_text "$1" "$2" "${4:-}") || { printf 'unreadable'; return 0; }
  want=$3
  fm_composer_normalize_spaces_var want
  want=${want//[$' \t\r\n\v\f']/}
  literal=$held
  fm_composer_strip_paste_placeholders_var literal
  if [ -z "$held" ]; then
    printf 'empty'
  elif [ -n "$want" ] && [ -z "${held//"$want"/}" ]; then
    printf 'exact'
  elif [ -z "$literal" ]; then
    printf 'collapsed'
  elif [ "$literal" != "$held" ]; then
    printf 'foreign'
  elif _fm_task_inbox_own_piece "$3" "$held"; then
    printf 'fragment'
  else
    printf 'foreign'
  fi
}

# The composer's text as every doorbell comparison here reads it: Unicode
# spaces mapped onto ASCII, then every whitespace byte and the invisible U+2063
# operational mark dropped. Fails when no composer could be read.
_fm_task_inbox_composer_text() {  # <backend> <target> [expected-label]
  local held
  fm_backend_source "$1" || return 1
  held=$(fm_backend_composer_content "$1" "$2" "${3:-}" 2>/dev/null) || return 1
  fm_composer_normalize_spaces_var held
  held=${held//[$' \t\r\n\v\f']/}
  printf '%s' "${held//$'\xE2\x81\xA3'/}"
}

# The ONE rule for "this composer text is a piece of our doorbell <line>", used
# both to classify a composer and to let the clear below start: the head or the
# tail of the line, at least FM_TASK_INBOX_FRAGMENT_MIN non-space characters of
# it.
_fm_task_inbox_own_piece() {  # <line> <held>
  local want=$1
  [ "${#2}" -ge "$FM_TASK_INBOX_FRAGMENT_MIN" ] || return 1
  fm_composer_normalize_spaces_var want
  want=${want//[$' \t\r\n\v\f']/}
  _fm_task_inbox_anchored_in "$want" "$2"
}

# The anchor behind that rule and behind every later check against text already
# proved ours: <held> is the head or the tail of <text>, both space-stripped.
# Anchored because those are the only shapes typing a line and deleting it row
# by row can leave; an interior run of <text> is something else that happens to
# occur inside it.
_fm_task_inbox_anchored_in() {  # <text> <held>
  case "$1" in "$2"*|*"$2") return 0 ;; esac
  return 1
}

# Submit our own doorbell already in the composer: Enter, then read back, at
# most FM_TASK_INBOX_SUBMIT_TRIES times. An EMPTY read-back is the only proof
# of a submit and returns 0, with one addition the fleet already owns: a busy
# agent accounts for an Enter it still shows, because
# fm_composer_queued_enter_verdict reads a proven pending composer plus a
# delivery-busy signal as an Enter accepted and queued, so pressing again would
# deliver the line twice.
# Every other read-back is unconfirmed and returns 2, as does a key that could
# not be sent. Only our whole line still being there justifies another Enter:
# a composer that cannot be read proves nothing, and an Enter pressed blind
# into one could answer a dialog the harness put over the composer; only a
# piece of the line goes back to the ring unconfirmed, for the next ring's
# fragment path to clear and type fresh, because a truncated doorbell names no
# inbox; just a paste placeholder is no longer attributable to the harness
# collapsing our own burst once an Enter that may have landed has emptied the
# composer, so it could be a person's own paste; and our line with someone
# else's text after it is provably still unsubmitted. Never retypes.
_fm_task_inbox_submit_own() {  # <backend> <target> <line> <expected-label>
  local i=0
  fm_backend_source "$1" || return 2
  while [ "$i" -lt "$FM_TASK_INBOX_SUBMIT_TRIES" ]; do
    fm_backend_send_key "$1" "$2" Enter "$4" >/dev/null 2>&1 || return 2
    sleep "$(fm_task_inbox_settle_secs)"
    case "$(fm_task_inbox_composer_own "$1" "$2" "$3" "$4")" in
      exact) ;;
      empty) return 0 ;;
      *) return 2 ;;
    esac
    [ "$(fm_composer_queued_enter_verdict pending \
      "$(fm_backend_busy_state "$1" "$2" 2>/dev/null)")" != empty ] || return 0
    i=$((i + 1))
  done
  return 2
}

# Clear the piece of our own doorbell the caller proved ours with Ctrl-U, which
# deletes one wrapped row per press in the verified harnesses, until the
# composer reads empty. The first read must still be a piece of our line by the
# one rule above; after every press what remains must still be the head or the
# tail of that first read, so a row-wise remnant of our own piece carries on
# while a draft, a paste, or an unreadable screen appearing mid-clear ends the
# clear with everything left where it was.
# 0 cleared, 1 not cleared.
_fm_task_inbox_clear_own() {  # <backend> <target> <line> <expected-label>
  local i=0 proven held
  fm_backend_source "$1" || return 1
  proven=$(_fm_task_inbox_composer_text "$1" "$2" "$4") || return 1
  [ -n "$proven" ] || return 0
  _fm_task_inbox_own_piece "$3" "$proven" || return 1
  while [ "$i" -lt "$FM_TASK_INBOX_CLEAR_PRESSES" ]; do
    fm_backend_send_key "$1" "$2" C-u "$4" >/dev/null 2>&1 || return 1
    sleep "$(fm_task_inbox_settle_secs)"
    held=$(_fm_task_inbox_composer_text "$1" "$2" "$4") || return 1
    [ -n "$held" ] || return 0
    _fm_task_inbox_anchored_in "$proven" "$held" || return 1
    i=$((i + 1))
  done
  return 1
}

fm_task_inbox_ring_wait_secs() {
  local w=${FM_TASK_INBOX_RING_WAIT_SECS:-$FM_TASK_INBOX_RING_WAIT_DEFAULT}
  case "$w" in ''|*[!0-9]*) w=$FM_TASK_INBOX_RING_WAIT_DEFAULT ;; esac
  if [ "${#w}" -gt 6 ] || [ "$w" -eq 0 ]; then
    w=$FM_TASK_INBOX_RING_WAIT_DEFAULT
  fi
  printf '%s' "$w"
}

# The follow-up delays as whole seconds, space-separated; any malformed entry
# falls back to the whole default schedule.
fm_task_inbox_ring_backoff() {
  local raw=${FM_TASK_INBOX_RING_BACKOFF:-$FM_TASK_INBOX_RING_BACKOFF_DEFAULT} d out=''
  local -a delays=()
  read -r -a delays <<< "$raw" || true
  for d in ${delays[@]+"${delays[@]}"}; do
    case "$d" in ''|*[!0-9]*) printf '%s' "$FM_TASK_INBOX_RING_BACKOFF_DEFAULT"; return 0 ;; esac
    [ "${#d}" -le 6 ] || { printf '%s' "$FM_TASK_INBOX_RING_BACKOFF_DEFAULT"; return 0; }
    out="$out${out:+ }$d"
  done
  printf '%s' "${out:-$FM_TASK_INBOX_RING_BACKOFF_DEFAULT}"
}

# A remote writer prints this on stdout as soon as its record is committed,
# before it rings, so the parent can tell a committed record from a lost one.
fm_task_inbox_announce_committed() {  # <record-path>
  printf '%s %s\n' "$FM_TASK_INBOX_COMMITTED_MARK" "$1"
}

# The record path a writer announced in its captured stdout, read on stdin,
# or fail when none.
fm_task_inbox_committed_record() {  # < captured-stdout
  _fm_task_inbox_marked_value "$FM_TASK_INBOX_COMMITTED_MARK"
}

# Captured stdout on stdin without the commit announcement line above.
fm_task_inbox_strip_announcements() {  # < captured-stdout
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$FM_TASK_INBOX_COMMITTED_MARK "?*) ;;
      *) printf '%s\n' "$line" ;;
    esac
  done
}

_fm_task_inbox_marked_value() {  # <mark> < captured-stdout
  local line found=''
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$1 "?*) [ -n "$found" ] || found=${line#"$1 "} ;;
    esac
  done
  [ -n "$found" ] || return 1
  printf '%s' "$found"
}

# True while <inbox-dir> holds an unhandled record.
_fm_task_inbox_dir_has_unhandled() {  # <inbox-dir>
  local f
  for f in "$1"/*.msg; do
    [ -e "$f" ] && return 0
  done
  return 1
}

# One fm_task_inbox_ring in a child bounded by fm_task_inbox_ring_wait_secs.
# Returns the ring's own 0-3, or 4 when the bound was hit with the outcome
# unknown. The child re-sources this library because fm_run_timed runs
# commands, not functions; only the composer harness scope is shell state.
_fm_task_inbox_ring_timed() {  # <backend> <target> <record-path> <expected-label>
  local rc=0
  if ! command -v fm_run_timed >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    . "$_FM_TASK_INBOX_LIB_DIR/fm-timeout-lib.sh" || return 2
  fi
  # shellcheck disable=SC2016 # the child expands its own positional args
  fm_run_timed "$(fm_task_inbox_ring_wait_secs)" \
    env FM_COMPOSER_HARNESS="${FM_COMPOSER_HARNESS:-}" "${BASH:-bash}" -c \
    '. "$1" || exit 2; shift; fm_task_inbox_ring "$@"' _ \
    "$_FM_TASK_INBOX_LIB_DIR/fm-task-inbox-lib.sh" "$1" "$2" "$3" "$4" \
    </dev/null >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0|1|2|3) return "$rc" ;;
    124) return 4 ;;
    *) return 2 ;;
  esac
}

# Take the inbox's ring lock, or leave .ring-wanted for its holder and fail.
# The wanted marker is written BEFORE the second try, and the holder re-checks
# it AFTER releasing, so one of the two always rings after this record.
_fm_task_inbox_ring_claim() {  # <inbox-dir>
  if ! fm_lock_try_acquire "$1/.ring.lock"; then
    { : > "$1/.ring-wanted"; } 2>/dev/null || true
    fm_lock_try_acquire "$1/.ring.lock" || return 1
  fi
  rm -f "$1/.ring-wanted" 2>/dev/null || true
}

# Ring a just-committed record without letting the ring hold its writer open
# (see "Committed-first ring" in the header). Returns 0 rang, 1 skipped for a
# pending composer, 2 unreached, 3 exited endpoint - fm_task_inbox_ring's own
# codes - or 4 ring pending: the attempt hit its bound, or a ring already in
# flight for this inbox will cover the record. Codes 1, 2, and 4 mean a
# follow-up ringer is retrying. With mode "detached" no
# attempt runs inline: the ring starts detached and the return is always 4.
fm_task_inbox_ring_bounded() {  # <backend> <target> <record-path> [expected-label] [detached]
  local backend=$1 target=$2 rec=$3 label=${4:-} mode=${5:-} dir rc=0
  dir=${rec%/*}
  dir=${dir%/handled}
  _fm_task_inbox_ring_claim "$dir" || return 4
  if [ "$mode" = detached ]; then
    fm_lock_release "$dir/.ring.lock" || true
    _fm_task_inbox_ring_followup "$backend" "$target" "$rec" "$label" now
    return 4
  fi
  _fm_task_inbox_ring_timed "$backend" "$target" "$rec" "$label" || rc=$?
  fm_lock_release "$dir/.ring.lock" || true
  case "$rc" in
    3) ;;
    0)
      [ ! -e "$dir/.ring-wanted" ] \
        || _fm_task_inbox_ring_followup "$backend" "$target" "$rec" "$label" now
      ;;
    *) _fm_task_inbox_ring_followup "$backend" "$target" "$rec" "$label" later ;;
  esac
  return "$rc"
}

# Start the follow-up ringer detached: its own process group, so a caller's
# timeout that kills its group cannot take it down, and no inherited stdio, so
# a caller capturing the writer's output never waits for it.
_fm_task_inbox_ring_followup() {  # <backend> <target> <record-path> <label> <now|later>
  _fm_task_inbox_detach _fm_task_inbox_ringer "$@"
}

_fm_task_inbox_detach() {  # <function> [args...]
  local monitor=0
  case $- in *m*) monitor=1 ;; esac
  set -m
  (
    exec </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&-
    set +e
    "$@"
  ) &
  [ "$monitor" = 1 ] || set +m
}

# The follow-up ringer's loop. It holds the ring lock across its attempts, so
# writers arriving meanwhile coalesce into it; it stops at a ring that lands,
# an exited endpoint, or an inbox with no unhandled record, and runs
# another round only while a writer left .ring-wanted behind.
_fm_task_inbox_ringer() {  # <backend> <target> <record-path> <label> <now|later>
  local backend=$1 target=$2 rec=$3 label=$4 first=$5 dir round=0 d rc
  local -a delays
  dir=${rec%/*}
  dir=${dir%/handled}
  _fm_task_inbox_ring_claim "$dir" || return 0
  while :; do
    round=$((round + 1))
    read -r -a delays <<< "$(fm_task_inbox_ring_backoff)" || true
    [ "$first" = later ] || delays=(0 ${delays[@]+"${delays[@]}"})
    first=now
    for d in ${delays[@]+"${delays[@]}"}; do
      sleep "$d"
      rm -f "$dir/.ring-wanted" 2>/dev/null
      _fm_task_inbox_dir_has_unhandled "$dir" || break
      rc=0
      _fm_task_inbox_ring_timed "$backend" "$target" "$rec" "$label" || rc=$?
      case "$rc" in 0|3) break ;; esac
    done
    fm_lock_release "$dir/.ring.lock"
    [ "$round" -lt "$FM_TASK_INBOX_RING_ROUNDS" ] || return 0
    [ -e "$dir/.ring-wanted" ] || return 0
    _fm_task_inbox_ring_claim "$dir" || return 0
  done
}

fm_task_inbox_is_fire_and_forget() {  # <record-path>
  local rec=$1
  if [ ! -f "$rec" ]; then
    rec="${rec%/*}/handled/${rec##*/}"
    [ -f "$rec" ] || return 1
  fi
  awk '
    $0 == "--" { exit }
    $0 == "delivery=fire-and-forget" { found=1 }
    END { exit(found ? 0 : 1) }
  ' "$rec"
}

# Oldest escalation-tracked unhandled record, or fail when none is due.
fm_task_inbox_oldest_unhandled() {  # <state-dir> <task-id>
  local dir best='' best_n=0 f n
  dir=$(fm_task_inbox_dir "$1" "$2")
  for f in "$dir"/*.msg; do
    [ -e "$f" ] || continue
    fm_task_inbox_is_fire_and_forget "$f" && continue
    n=$(fm_task_inbox_seq_of "${f##*/}") || continue
    if [ -z "$best" ] || [ "$n" -lt "$best_n" ]; then
      best=$f
      best_n=$n
    fi
  done
  [ -n "$best" ] || return 1
  printf '%s' "$best"
}

# Owe a fire-and-forget record its one retry ring (see the header). A newer
# mark replaces an older one: a ring names the whole inbox, not one record.
fm_task_inbox_mark_retry() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  { printf '%s\n' "${3##*/}" > "$dir/.retry-ring"; } 2>/dev/null
}

# Spend the retry mark after its ring, only while it still names that record:
# a newer mark written meanwhile is owed its own retry and survives. Fails only
# when the processed record's mark stays behind.
fm_task_inbox_clear_retry() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ "$(cat "$dir/.retry-ring" 2>/dev/null)" = "${3##*/}" ] || return 0
  rm -f "$dir/.retry-ring" 2>/dev/null
}

# The re-ring ladder decision for one task. Prints exactly one of:
#   quiet                     nothing due (healthy, within grace or spacing,
#                             or already escalated for the current oldest)
#   ring <record-path>        one doorbell re-ring is due
#   escalate <record-path> <count>   attempt budget spent; surface as stale
#   retry <record-path>       a fire-and-forget record's one retry ring is due
# An empty inbox also resets the ladder bookkeeping so the next message starts
# a fresh ladder.
fm_task_inbox_due_action() {  # <state-dir> <task-id>
  local dir oldest base now grace max ladder rec_base count last mark
  dir=$(fm_task_inbox_dir "$1" "$2")
  if ! oldest=$(fm_task_inbox_oldest_unhandled "$1" "$2"); then
    # Normally all absent; test first so an idle poll forks no rm per task.
    for mark in "$dir/.ring-state" "$dir/.escalated" "$dir/.busy-state"; do
      if [ -e "$mark" ] || [ -L "$mark" ]; then rm -f "$mark" 2>/dev/null || true; fi
    done
    # The one retry ring exists only while config/wait-no-turns is present.
    # Absent, a mark is left untouched and the inbox stays quiet, as before.
    if [ -e "${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}/wait-no-turns" ]; then
      base=$(cat "$dir/.retry-ring" 2>/dev/null || true)
      if ! fm_task_inbox_seq_of "$base" >/dev/null || [ ! -f "$dir/$base" ]; then
        rm -f "$dir/.retry-ring" 2>/dev/null || true
      elif [ "$(fm_path_age "$dir/.retry-ring")" -ge "$(fm_task_inbox_grace_secs)" ]; then
        printf 'retry %s' "$dir/$base"
        return 0
      fi
    fi
    printf 'quiet'
    return 0
  fi
  base=${oldest##*/}
  grace=$(fm_task_inbox_grace_secs)
  if [ "$(fm_path_age "$oldest")" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  count=0
  last=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last <<EOF
$ladder
EOF
  if [ -n "$rec_base" ] && [ "$rec_base" != "$base" ]; then
    count=0
    last=0
  fi
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$(cat "$dir/.escalated" 2>/dev/null || true)" = "$base" ]; then
    printf 'quiet'
    return 0
  fi
  max=$(fm_task_inbox_ring_max)
  if [ "$count" -ge "$max" ]; then
    printf 'escalate %s %s' "$oldest" "$count"
    return 0
  fi
  now=$(date +%s)
  if [ "$((now - last))" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  printf 'ring %s' "$oldest"
}

# Advance the ladder after a delivery attempt. A failed ring or a composer-
# protected skip still consumes budget so neither an unreadable pane nor a
# permanently blocked composer can retry silently forever. A positively dead or
# missing endpoint never enters the ladder: the watcher escalates it directly.
# A concurrently removed inbox is a successful no-op; otherwise failure means
# the caller must surface the unwritable ladder while the record remains
# unhandled.
fm_task_inbox_record_ring() {  # <state-dir> <task-id> <record-path>
  local dir base ladder rec_base count last
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  count=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last <<EOF
$ladder
EOF
  [ "$rec_base" = "$base" ] || count=0
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  [ -d "$dir" ] || return 0
  if ! { printf '%s\t%s\t%s\n' "$base" "$((count + 1))" "$(date +%s)" > "$dir/.ring-state"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}

# Mark the current oldest as escalated after its stale wake is durably queued,
# suppressing another wake on later polls. Wake-before-marker ordering favors
# at-least-once recovery: a crash or marker failure can cause a rare duplicate;
# stuck-crewmate-recovery owns the message from here.
fm_task_inbox_record_escalated() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -d "$dir" ] || return 0
  if ! { printf '%s\n' "${3##*/}" > "$dir/.escalated"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}
