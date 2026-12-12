#!/usr/bin/env bash
# Remote-secondmate reply adapter for the generic process-event runner.
#
# Usage:
#   fm-procevent-remote-reply.sh arm <secondmate-id>
#   fm-procevent-remote-reply.sh handle <secondmate-id> <sequence> <result-file>
#   fm-procevent-remote-reply.sh autohandle <source-id> <sequence> <result-file>
#   fm-procevent-remote-reply.sh classify <result-file>
#   fm-procevent-remote-reply.sh terminal <result-file>
#   fm-procevent-remote-reply.sh self-announcing
#   fm-procevent-remote-reply.sh source-id <secondmate-id>
#   fm-procevent-remote-reply.sh relisten
#   fm-procevent-remote-reply.sh retire <secondmate-id>
#   fm-procevent-remote-reply.sh health
#   fm-procevent-remote-reply.sh crosscheck <secondmate-id>
#
# `arm` registers one blocking, non-destructive delta source for the remote
# home's state/parent-replies.status log. The process-event runner owns blocking,
# capture, publication, and one machine-wide source owner. Each captured delta is
# terminal for that exact registration; `handle` validates and idempotently
# ingests it, acknowledges the captured generation, then registers the next
# cursor-anchored source. `relisten` tells that runner to poll again in the same
# process, still holding the claim, after an empty window and after that re-arm.
# A window the remote job worker preempted is reported to the runner as an empty
# window, so it relistens too (see JOB_PREEMPTED below).
# The runner does not refresh the owner lease.
#
# SELF-REPAIR. The remote log is append-only by contract, but a writer can still
# rewrite it (a remote mate once corrected its own last line with `sed -i`), and
# the reader then reports the cursor's prefix as changed, shortened, or missing.
# `handle` re-synchronises by content instead of stopping: every committed cursor
# is also appended to a checkpoint log, and the remote reader itself probes those
# checkpoints, newest first, for the last one whose prefix bytes are still
# unchanged on the remote. The cursor moves back there and the source is
# re-armed, so the re-read starts at the last line already delivered that still
# matches and nothing after it is skipped. While that re-sync is open, a
# re-read line already delivered is skipped (counted, not mirrored again), a line
# that was not delivered but shares its stamped head (the text before its first
# colon, carrying an at= stamp) with a delivered line is mirrored again with the
# RESENT_SUFFIX mark, and any other line is mirrored as new. The re-sync ends
# once the re-read passes the broken offset or reaches the end of the log.
# A broken cursor is recorded, and `arm` never registers a cursor recorded as
# broken: it re-synchronises first, or refuses. A line over the reader's size
# bound cannot be re-read past, so that break still stops the channel.
#
# INCIDENT. A break, or a channel with no completed read for STALL_SECONDS, opens
# one firstmate-actionable incident at once: a `blocked` line keyed
# remote-reply-continuity-<id> in the parent's state/<id>.status. It stays open
# until the channel delivers again (a committed delta or a quiet window that read
# the log to its end, after the re-sync if one is open), which appends the
# matching `resolved` line. `health`, run on every watcher cycle, opens the stall
# incident and launches the daily cross-check when it is due.
#
# CROSS-CHECK. `crosscheck` asks the remote home for the keyed items still open on
# its own channel (bin/fm-parent-channel-open-keys.sh) and reports, as a `blocked`
# line keyed remote-reply-crosscheck-<id>, every open key whose latest opening
# never reached the parent's state/<id>.status. A key counts as received when a
# parent line carries that key and the at= stamp of its latest remote opening;
# for an unstamped opening, any parent line carrying the key counts. A later
# clean cross-check resolves that line.
# A key opened less than STALL_SECONDS ago may still be in flight and waits for
# the next check. It runs once every CROSSCHECK_SECONDS per channel, retried
# after CROSSCHECK_RETRY_SECONDS when the remote home cannot answer, and one
# `note:` line marks each such failure episode. Retirement closes an open
# incident or finding with the channel.
#
# `autohandle` is the runner's own entry into that same `handle`: it takes the
# canonical source id instead of the secondmate id and is called by the runner
# right after capture, so applying a reply never depends on a handler
# remembering to run it. Ingesting a delta carries no judgement, so it belongs
# in code.
#
# `self-announcing` declares this adapter's one-announcement contract to the
# runner: every byte autohandle applies lands in the parent's state/<id>.status
# stream, whose ordinary signal-scan announcement is durable, so a fully
# autohandled capture needs - and gets - no `check` wake of its own. One remote
# note therefore produces exactly one firstmate wake, through the same signal
# classification a local secondmate's own status append gets, and a replayed
# capture whose source lines are already recorded adds no bytes and stays
# completely quiet. Only a capture autohandle could NOT
# fully apply is published as a `check` wake for the manual handler, and
# running `handle` on that wake is idempotent.
#
# This channel is a status-stream MIRROR, not a correlated-reply channel. A local
# secondmate appends its whole status stream straight into the parent's
# state/<id>.status, and every parent consumer - the open-decision fold, wake
# classification, crew-state reconciliation, and pending-reply resolution - reads
# that one stream. A remote secondmate must present the same model, so ingest
# deduplicates content-bearing lines by normalized source identity, omits blank
# separators, and leaves every semantic judgement to those same shared consumers.
# Correlation is
# a per-line property that fm-pending-reply-lib.sh consumes; it is never a gate
# on the stream. Gating on it here made a remote mate's own progress lines and
# newly raised decisions - which carry no corr= by contract - unrepresentable,
# and rejecting one line failed the whole delta, so the cursor could never
# advance past it. No single line can stop or wedge the stream.
#
# What remains here is only what crossing a machine boundary genuinely adds:
#   - cursor continuity and identity (offset plus prefix digest)
#   - documents a line explicitly OFFERS through a structured `report=data/....md`
#     pointer, fetched through the path-confined remote file reader and rewritten
#     to their local copies, because the parent cannot read the remote filesystem
#   - source-line replay deduplication, because a captured generation can be replayed
#   - control-byte normalization, so content-bearing bytes from another machine
#     cannot make the parent's status file unsafe to read
#   - the caught-up watermark this channel publishes for
#     bin/fm-pending-reply-lib.sh, because a report that exists remotely but has
#     not been mirrored yet must not be mistaken for a report the mate never
#     wrote (see WINDOW_CLOSED_EMPTY below)
# Line framing and size bounding belong to bin/fm-remote-delta-read.sh, which
# delivers only whole lines and breaks continuity on an over-long one.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CURSOR_DIR="$STATE/remote-replies"
REMOTE_LOG='state/parent-replies.status'
WAIT_SECONDS=${FM_REMOTE_REPLY_WAIT_SECONDS:-55}
MAX_DOC_BYTES=${FM_REMOTE_REPLY_MAX_DOC_BYTES:-262144}
# Environment overrides, each a positive integer: FM_REMOTE_REPLY_STALL_SECONDS,
# FM_REMOTE_REPLY_CROSSCHECK_SECONDS, FM_REMOTE_REPLY_CROSSCHECK_RETRY_SECONDS.
# FM_REMOTE_REPLY_CROSSCHECK_SYNC=1 makes `health` run a due cross-check in the
# foreground instead of detached (tests use it).
STALL_SECONDS=${FM_REMOTE_REPLY_STALL_SECONDS:-600}
CROSSCHECK_SECONDS=${FM_REMOTE_REPLY_CROSSCHECK_SECONDS:-86400}
CROSSCHECK_RETRY_SECONDS=${FM_REMOTE_REPLY_CROSSCHECK_RETRY_SECONDS:-3600}
case "$STALL_SECONDS" in ''|*[!0-9]*|0) STALL_SECONDS=600 ;; esac
case "$CROSSCHECK_SECONDS" in ''|*[!0-9]*|0) CROSSCHECK_SECONDS=86400 ;; esac
case "$CROSSCHECK_RETRY_SECONDS" in ''|*[!0-9]*|0) CROSSCHECK_RETRY_SECONDS=3600 ;; esac
# The checkpoint log keeps at least this many newest entries; it is rewritten to
# that many once it holds twice as many. A rewrite older than every kept entry
# re-synchronises from offset 0, which is always a valid prefix.
CHECKPOINT_KEEP=4096
# Marks a mirrored line whose text changed on the remote after it was delivered.
RESENT_SUFFIX=' [re-sent: this line changed on the remote after it was delivered]'
# cmd_ingest's status for a break it repaired: the cursor moved and the source
# must be re-armed. 3 stays a break that is escalated and not re-armed.
RESYNCED=4
# fm-on.sh returns ssh's status unchanged, so 255 alone means unavailable
# transport or unknown remote completion. Any other nonzero status is the remote
# reader's own refusal of that path at that moment. The reader has no permanence
# vocabulary - a report the mate has not finished writing refuses exactly like a
# path that will never exist - so a refusal fails open rather than being read as
# final (see cmd_ingest).
SSH_UNAVAILABLE=255
DOCUMENT_LOCAL_FAILURE=2

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,108p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

# Lifecycle-lock EXIT traps must compose temporary-path cleanup with lock
# release; installing only one would silently drop the other obligation.
# Track ingest/fetch paths outside function locals so cleanup survives unwinding.
# Those traps name the lock through LIFECYCLE_LOCK because cmd_ingest's own
# local lock would shadow the subshell's when a die fires inside it.
INGEST_TMP=''
FETCH_ERR=''
FETCH_TMP=''
SOURCE_OUT=''
PROBE_OUT=''
CROSSCHECK_OUT=''
cleanup_temp_paths() {
  rm -rf -- ${INGEST_TMP:+"$INGEST_TMP"} ${FETCH_ERR:+"$FETCH_ERR"} ${FETCH_TMP:+"$FETCH_TMP"} ${SOURCE_OUT:+"$SOURCE_OUT"} \
    ${PROBE_OUT:+"$PROBE_OUT"} ${CROSSCHECK_OUT:+"$CROSSCHECK_OUT"}
}
trap cleanup_temp_paths EXIT

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    die "no SHA-256 tool is available"
  fi
}

empty_hash() { sha256_file /dev/null; }

validate_id() {
  case "$1" in ''|*[!A-Za-z0-9._-]*) die "invalid secondmate id: $1" ;; esac
}

source_id() {
  validate_id "$1"
  printf 'remote-reply-%s\n' "$1"
}

cursor_path() { printf '%s/%s.cursor\n' "$CURSOR_DIR" "$1"; }
ingest_receipt_path() { printf '%s/%s.%s.ingested\n' "$CURSOR_DIR" "$1" "$2"; }
retirement_count_path() { printf '%s/%s.retirements\n' "$CURSOR_DIR" "$1"; }
mirrored_source_path() { printf '%s/.remote-reply-mirrored-%s\n' "$STATE" "$1"; }
# Channel-repair records, all beside the cursor and removed by retirement:
#   .checkpoints  every committed cursor, "<offset>\t<prefix sha256>", one history
#   .broken       every cursor the reader reported broken, same format
#   .resync       the open re-synchronisation, key=value
#   .incident     the open incident, key=value; exists exactly while it is open
#   .progress     progress_epoch= of the last completed read
#   .crosscheck   the last daily cross-check, key=value
checkpoints_path() { printf '%s/%s.checkpoints\n' "$CURSOR_DIR" "$1"; }
broken_path() { printf '%s/%s.broken\n' "$CURSOR_DIR" "$1"; }
resync_path() { printf '%s/%s.resync\n' "$CURSOR_DIR" "$1"; }
incident_path() { printf '%s/%s.incident\n' "$CURSOR_DIR" "$1"; }
progress_path() { printf '%s/%s.progress\n' "$CURSOR_DIR" "$1"; }
crosscheck_path() { printf '%s/%s.crosscheck\n' "$CURSOR_DIR" "$1"; }
ingest_lock_path() { printf '%s/.remote-reply-ingest-%s.lock\n' "$STATE" "$1"; }
incident_key() { printf 'remote-reply-continuity-%s' "$1"; }
crosscheck_key() { printf 'remote-reply-crosscheck-%s' "$1"; }

read_cursor() { # <id>; sets CURSOR_OFFSET and CURSOR_HASH
  local path=$1 offset hash schema
  path=$(cursor_path "$path")
  CURSOR_OFFSET=0
  CURSOR_HASH=$(empty_hash) || die "cannot establish the empty cursor hash"
  [ -e "$path" ] || return 0
  [ -f "$path" ] && [ ! -L "$path" ] || die "reply cursor is unsafe: $path"
  schema=$(sed -n 's/^schema=//p' "$path")
  offset=$(sed -n 's/^offset=//p' "$path")
  hash=$(sed -n 's/^prefix_sha256=//p' "$path")
  [ "$schema" = fm-remote-reply-cursor.v1 ] || die "reply cursor has an incompatible schema: $path"
  case "$offset" in ''|*[!0-9]*) die "reply cursor has an invalid offset: $path" ;; esac
  case "$hash" in *[!A-Fa-f0-9]*|'') die "reply cursor has an invalid hash: $path" ;; esac
  [ "${#hash}" -eq 64 ] || die "reply cursor has an invalid hash length: $path"
  CURSOR_OFFSET=$offset
  CURSOR_HASH=$(printf '%s' "$hash" | tr 'A-F' 'a-f')
}

write_cursor() { # <id> <offset> <hash>
  local id=$1 offset=$2 hash=$3 path tmp
  mkdir -p "$CURSOR_DIR" || return 1
  chmod 700 "$CURSOR_DIR" 2>/dev/null || true
  path=$(cursor_path "$id")
  [ ! -L "$path" ] || return 1
  tmp=$(umask 077; mktemp "$CURSOR_DIR/.cursor.XXXXXX") || return 1
  {
    printf 'schema=fm-remote-reply-cursor.v1\n'
    printf 'offset=%s\n' "$offset"
    printf 'prefix_sha256=%s\n' "$hash"
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$path"
}

# A missing file is zero and is not created. Ingest only reads this.
# Retirement is the one writer, so a crash during ingest cannot change it.
read_retirement_count() { # <id>; sets RETIREMENT_COUNT
  local path count lines
  path=$(retirement_count_path "$1")
  RETIREMENT_COUNT=0
  [ -e "$path" ] || [ -L "$path" ] || return 0
  [ -f "$path" ] && [ ! -L "$path" ] || die "reply retirement count is unsafe: $path"
  lines=$(grep -c '^count=' "$path" 2>/dev/null || true)
  [ "$lines" = 1 ] || die "reply retirement count is invalid: $path"
  count=$(sed -n 's/^count=//p' "$path")
  case "$count" in ''|*[!0-9]*) die "reply retirement count is invalid: $path" ;; esac
  RETIREMENT_COUNT=$count
}

write_retirement_count() { # <id> <count>
  local id=$1 count=$2 path tmp
  case "$count" in ''|*[!0-9]*) return 1 ;; esac
  mkdir -p "$CURSOR_DIR" || return 1
  chmod 700 "$CURSOR_DIR" 2>/dev/null || true
  path=$(retirement_count_path "$id")
  [ ! -L "$path" ] || return 1
  tmp=$(umask 077; mktemp "$CURSOR_DIR/.retirements.XXXXXX") || return 1
  printf 'count=%s\n' "$count" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  if ! mv -f -- "$tmp" "$path"; then
    rm -f -- "$tmp"
    return 1
  fi
}

# Twelve characters distinguish breaks in the status line. The cursor keeps
# the full digest the reader uses.
continuity_prefix() {
  printf '%.12s' "$CURSOR_HASH"
}

ingest_receipt_matches() { # <id> <sequence> <result>
  local path stored actual count
  path=$(ingest_receipt_path "$1" "$2")
  [ -e "$path" ] || [ -L "$path" ] || return 1
  [ -f "$path" ] && [ ! -L "$path" ] || die "remote reply ingestion receipt is unsafe: $path"
  count=$(grep -c '^result_sha256=' "$path" 2>/dev/null || true)
  [ "$count" -eq 1 ] || die "remote reply ingestion receipt is malformed: $path"
  stored=$(sed -n 's/^result_sha256=//p' "$path")
  case "$stored" in *[!A-Fa-f0-9]*|'') die "remote reply ingestion receipt is malformed: $path" ;; esac
  [ "${#stored}" -eq 64 ] || die "remote reply ingestion receipt is malformed: $path"
  actual=$(sha256_file "$3") || die "cannot hash remote reply result"
  [ "$stored" = "$actual" ] || die "remote reply generation conflicts with its ingestion receipt"
}

write_ingest_receipt() { # <id> <sequence> <result>
  local id=$1 seq=$2 result=$3 path tmp hash
  mkdir -p "$CURSOR_DIR" || return 1
  chmod 700 "$CURSOR_DIR" 2>/dev/null || true
  path=$(ingest_receipt_path "$id" "$seq")
  if [ -e "$path" ] || [ -L "$path" ]; then
    ingest_receipt_matches "$id" "$seq" "$result"
    return $?
  fi
  hash=$(sha256_file "$result") || return 1
  tmp=$(umask 077; mktemp "$CURSOR_DIR/.ingested.XXXXXX") || return 1
  printf 'result_sha256=%s\n' "$hash" > "$tmp" \
    || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  if ! mv -f -- "$tmp" "$path"; then
    rm -f -- "$tmp"
    return 1
  fi
}

result_field() { # <result> <field>
  LC_ALL=C awk -v prefix="$2=" '
    $0 == "" { exit }
    index($0, prefix) == 1 { count++; value = substr($0, length(prefix) + 1) }
    END {
      if (count != 1) exit 1
      print value
    }
  ' "$1"
}

classify_result() {
  local file=$1 schema status
  [ -f "$file" ] && [ ! -L "$file" ] || { printf 'malformed\n'; return 0; }
  schema=$(result_field "$file" schema 2>/dev/null || true)
  status=$(result_field "$file" status 2>/dev/null || true)
  [ "$schema" = fm-remote-delta.v1 ] || { printf 'malformed\n'; return 0; }
  case "$status" in
    delta) printf 'delta\n' ;;
    continuity-broken) printf 'continuity-broken\n' ;;
    *) printf 'malformed\n' ;;
  esac
}

remote_route_exists() {
  local id=$1 remote
  remote=$(secondmate_registry_field "$DATA/secondmates.md" "$id" remote 2>/dev/null || true)
  [ "$remote" = 1 ] || die "secondmate $id is not a configured remote route"
}

# --- channel repair records ---------------------------------------------------

# Atomically replace a key=value record beside the cursor.
write_record() { # <path> <line>...
  local path=$1 tmp
  shift
  mkdir -p "$CURSOR_DIR" || return 1
  chmod 700 "$CURSOR_DIR" 2>/dev/null || true
  [ ! -L "$path" ] || return 1
  tmp=$(umask 077; mktemp "$CURSOR_DIR/.record.XXXXXX") || return 1
  printf '%s\n' "$@" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$path" || { rm -f -- "$tmp"; return 1; }
}

record_field() { # <path> <field>; empty when the record or field is absent
  [ -f "$1" ] && [ ! -L "$1" ] || return 0
  sed -n "s/^$2=//p" "$1" | head -n 1
}

# Append <offset> <hash> to the checkpoint log. Entries stay one history in
# ascending offset order, which makes "this prefix is unchanged" monotone over
# the log: an entry at or past the new offset belongs to an abandoned history
# and is dropped first.
checkpoint_record() { # <id> <offset> <hash>
  local path last last_offset last_hash tmp lines
  path=$(checkpoints_path "$1")
  mkdir -p "$CURSOR_DIR" || return 1
  [ ! -L "$path" ] || return 1
  if [ -s "$path" ]; then
    last=$(tail -n 1 "$path")
    last_offset=${last%%$'\t'*}
    last_hash=${last#*$'\t'}
    [ "$last_offset" != "$2" ] || [ "$last_hash" != "$3" ] || return 0
    case "$last_offset" in ''|*[!0-9]*) last_offset=-1 ;; esac
    if [ "$last_offset" -ge "$2" ]; then
      tmp=$(umask 077; mktemp "$CURSOR_DIR/.checkpoints.XXXXXX") || return 1
      if ! LC_ALL=C awk -F '\t' -v limit="$2" '$1 ~ /^[0-9]+$/ && $1 + 0 < limit + 0' "$path" > "$tmp" \
        || ! mv -f -- "$tmp" "$path"; then
        rm -f -- "$tmp"
        return 1
      fi
    fi
  fi
  printf '%s\t%s\n' "$2" "$3" >> "$path" || return 1
  chmod 600 "$path" 2>/dev/null || true
  lines=$(LC_ALL=C awk 'END { print NR + 0 }' "$path")
  if [ "$lines" -gt $((CHECKPOINT_KEEP * 2)) ]; then
    tmp=$(umask 077; mktemp "$CURSOR_DIR/.checkpoints.XXXXXX") || return 1
    if ! tail -n "$CHECKPOINT_KEEP" "$path" > "$tmp" || ! mv -f -- "$tmp" "$path"; then
      rm -f -- "$tmp"
      return 1
    fi
  fi
}

broken_contains() { # <id> <offset> <hash>
  local path
  path=$(broken_path "$1")
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  grep -Fqx -- "$2"$'\t'"$3" "$path"
}

broken_record() { # <id> <offset> <hash>
  local path
  ! broken_contains "$@" || return 0
  path=$(broken_path "$1")
  mkdir -p "$CURSOR_DIR" || return 1
  [ ! -L "$path" ] || return 1
  printf '%s\t%s\n' "$2" "$3" >> "$path" || return 1
  chmod 600 "$path" 2>/dev/null || true
}

# Ask the remote reader whether the prefix <offset>/<hash> is still the remote
# log's prefix: one zero-wait read through the same reader the source uses, so a
# remote home of any code version can answer. 0 unchanged, 1 changed or gone,
# 2 unknown (transport, refusal, or repeated preemption).
probe_prefix() { # <id> <offset> <hash>
  local id=$1 offset=$2 hash=$3 attempt rc status reason
  for attempt in 1 2 3; do
    PROBE_OUT=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-remote-reply-probe.XXXXXX") || return 2
    rc=0
    "$SCRIPT_DIR/fm-on.sh" "$id" fm-remote-delta-read.sh \
      "$REMOTE_LOG" "$offset" "$hash" 0 < /dev/null > "$PROBE_OUT" 2>/dev/null || rc=$?
    status='' reason=''
    if [ "$rc" -eq 0 ] && [ "$(classify_result "$PROBE_OUT")" != malformed ]; then
      status=$(result_field "$PROBE_OUT" status 2>/dev/null || true)
      reason=$(result_field "$PROBE_OUT" reason 2>/dev/null || true)
    fi
    rm -f -- "$PROBE_OUT"
    PROBE_OUT=''
    RESYNC_PROBES=$((RESYNC_PROBES + 1))
    case "$rc" in
      "$WINDOW_CLOSED_EMPTY") return 0 ;;
      "$JOB_PREEMPTED") [ "$attempt" -lt 3 ] && continue; return 2 ;;
      0) ;;
      *) return 2 ;;
    esac
    case "$status:$reason" in
      delta:*) return 0 ;;
      # An over-long next line is reported with the prefix itself intact.
      continuity-broken:line-exceeds-bound) return 0 ;;
      continuity-broken:*) return 1 ;;
      *) return 2 ;;
    esac
  done
  return 2
}

# Find the newest checkpoint whose prefix is still unchanged on the remote:
# gallop back from the newest entry, then bisect. Recorded broken cursors are
# never candidates. No unchanged checkpoint leaves offset 0 and the empty
# prefix, which the reader always accepts. Sets RESYNC_OFFSET and RESYNC_HASH.
# 0 found, 2 the remote could not answer.
find_resync_point() { # <id>
  local id=$1 path offset hash n lo hi step i mid verdict
  local -a offsets=() hashes=()
  path=$(checkpoints_path "$id")
  if [ -f "$path" ] && [ ! -L "$path" ]; then
    while IFS=$'\t' read -r offset hash; do
      case "$offset" in ''|*[!0-9]*) continue ;; esac
      case "$hash" in *[!a-f0-9]*|'') continue ;; esac
      [ "${#hash}" -eq 64 ] || continue
      ! broken_contains "$id" "$offset" "$hash" || continue
      offsets+=("$offset")
      hashes+=("$hash")
    done < "$path"
  fi
  n=${#offsets[@]}
  lo=-1
  hi=$n
  step=1
  while :; do
    i=$((hi - step))
    [ "$i" -gt "$lo" ] || break
    verdict=0
    probe_prefix "$id" "${offsets[i]}" "${hashes[i]}" || verdict=$?
    case "$verdict" in
      0) lo=$i; break ;;
      1) hi=$i; step=$((step * 2)) ;;
      *) return 2 ;;
    esac
  done
  while [ $((hi - lo)) -gt 1 ]; do
    mid=$(((lo + hi) / 2))
    verdict=0
    probe_prefix "$id" "${offsets[mid]}" "${hashes[mid]}" || verdict=$?
    case "$verdict" in
      0) lo=$mid ;;
      1) hi=$mid ;;
      *) return 2 ;;
    esac
  done
  if [ "$lo" -lt 0 ]; then
    RESYNC_OFFSET=0
    RESYNC_HASH=$(empty_hash) || return 2
  else
    RESYNC_OFFSET=${offsets[lo]}
    RESYNC_HASH=${hashes[lo]}
  fi
}

# Open the channel incident, or move an open one to a new statement. The same
# statement while it is already open appends nothing. Caller holds the ingest lock.
incident_open_locked() { # <id> <status-file> <kind> <statement>
  local path line
  path=$(incident_path "$1")
  line="blocked [key=$(incident_key "$1")]: $4"
  [ "$(record_field "$path" line)" != "$line" ] || return 0
  printf '%s\n' "$(status_stamp_line "$line")" >> "$2" || return 1
  write_record "$path" 'schema=fm-remote-reply-incident.v1' "kind=$3" \
    "opened_epoch=$(date +%s)" "line=$line"
}

# Close the open incident with <statement>. Nothing is open: nothing to do.
incident_close_locked() { # <id> <status-file> <statement>
  local path
  path=$(incident_path "$1")
  [ -e "$path" ] || [ -L "$path" ] || return 0
  printf '%s\n' "$(status_stamp_line "resolved [key=$(incident_key "$1")]: $3")" >> "$2" || return 1
  rm -f -- "$path"
}

incident_is_open() { # <id>
  local path
  path=$(incident_path "$1")
  [ -e "$path" ] || [ -L "$path" ]
}

# Repair a broken cursor: record it, open the incident at once, find the last
# unchanged checkpoint, and move the cursor there with an open re-sync record.
# The re-sync record is written before the cursor, so a stop in between leaves
# the broken cursor in place and a retry repeats the whole repair.
# Caller holds the ingest lock and has read the broken cursor.
# 0 repaired, 1 a local write failed, 2 the remote could not answer.
resync_locked() { # <id> <status-file> <reason>
  local id=$1 status_file=$2 reason=$3 broken_offset=$CURSOR_OFFSET broken_hash=$CURSOR_HASH
  RESYNC_PROBES=0
  broken_record "$id" "$broken_offset" "$broken_hash" || return 1
  read_retirement_count "$id"
  incident_open_locked "$id" "$status_file" broken \
    "remote reply continuity broke for $id ($reason) at offset $broken_offset prefix $(continuity_prefix) retirements $RETIREMENT_COUNT; re-synchronising by content" \
    || return 1
  find_resync_point "$id" || return 2
  write_record "$(resync_path "$id")" 'schema=fm-remote-reply-resync.v1' "reason=$reason" \
    "broken_offset=$broken_offset" "resumed_offset=$RESYNC_OFFSET" \
    skipped=0 resent=0 fresh=0 || return 1
  write_cursor "$id" "$RESYNC_OFFSET" "$RESYNC_HASH" || return 1
  checkpoint_record "$id" "$RESYNC_OFFSET" "$RESYNC_HASH" || return 1
}

resync_is_open() { # <id>
  local path
  path=$(resync_path "$1")
  [ -f "$path" ] && [ ! -L "$path" ]
}

# End the open re-sync and close the incident with what the re-read did.
# Caller holds the ingest lock.
resync_finish_locked() { # <id> <status-file>
  local id=$1 path reason broken resumed skipped resent fresh
  path=$(resync_path "$id")
  reason=$(record_field "$path" reason)
  broken=$(record_field "$path" broken_offset)
  resumed=$(record_field "$path" resumed_offset)
  skipped=$(record_field "$path" skipped)
  resent=$(record_field "$path" resent)
  fresh=$(record_field "$path" fresh)
  incident_close_locked "$id" "$2" \
    "remote reply channel for $id delivers again: re-synchronised by content after its remote log changed (${reason:-unknown}); resumed at offset ${resumed:-0} (was ${broken:-unknown}), re-sent ${resent:-0} changed line(s), skipped ${skipped:-0} already-delivered line(s), delivered ${fresh:-0} new line(s)" \
    || return 1
  rm -f -- "$path"
}

progress_note() { # <id>
  write_record "$(progress_path "$1")" "progress_epoch=$(date +%s)"
}

# A completed read: the channel delivers. Close what that proves closed: an open
# re-sync whose re-read has <reached> its end (yes/no), else an open incident.
# Caller holds the ingest lock.
channel_delivered_locked() { # <id> <status-file> <reached>
  progress_note "$1" || return 1
  if resync_is_open "$1"; then
    [ "$3" = yes ] || return 0
    resync_finish_locked "$1" "$2"
    return $?
  fi
  incident_close_locked "$1" "$2" "remote reply channel for $1 delivers again"
}

# Split a normalized re-read payload while a re-sync is open: lines already
# delivered (in the mirrored-source record, or byte-identical in the parent
# stream) are dropped and counted; every other line goes to <fresh> with a flag
# line in <flags>, 1 when its stamped head matches a delivered line's head. The
# counts file receives "<skipped> <resent> <fresh>".
resync_filter() { # <normalized> <source-record> <status-file> <fresh> <flags> <counts>
  LC_ALL=C awk -v record="$2" -v status_file="$3" -v fresh="$4" -v flags="$5" -v counts="$6" '
    function stamped_head(s,   i, head) {
      i = index(s, ":")
      if (i <= 1) return ""
      head = substr(s, 1, i - 1)
      if (head !~ /(^|[^A-Za-z0-9_])at=[0-9]/) return ""
      return head
    }
    BEGIN {
      printf "%s", "" > fresh
      printf "%s", "" > flags
      while ((getline line < record) > 0) {
        delivered[line] = 1
        head = stamped_head(line)
        if (head != "") heads[head] = 1
      }
      close(record)
      while ((getline line < status_file) > 0) delivered[line] = 1
      close(status_file)
    }
    $0 == "" { next }
    ($0 in delivered) { skipped++; next }
    {
      head = stamped_head($0)
      flag = (head != "" && (head in heads)) ? 1 : 0
      print > fresh
      print flag > flags
      if (flag) resent++; else added++
    }
    END {
      if (close(fresh) != 0 || close(flags) != 0) exit 1
      printf "%d %d %d\n", skipped, resent, added > counts
      if (close(counts) != 0) exit 1
    }
  ' "$1"
}

# Add one re-read delta's "<skipped> <resent> <fresh>" counts to the open
# re-sync record. Caller holds the ingest lock.
resync_count_locked() { # <id> <counts-file>
  local path skipped resent fresh add_skipped add_resent add_fresh
  path=$(resync_path "$1")
  read -r add_skipped add_resent add_fresh < "$2" || return 1
  skipped=$(record_field "$path" skipped)
  resent=$(record_field "$path" resent)
  fresh=$(record_field "$path" fresh)
  case "$skipped$resent$fresh$add_skipped$add_resent$add_fresh" in *[!0-9]*) return 1 ;; esac
  write_record "$path" 'schema=fm-remote-reply-resync.v1' \
    "reason=$(record_field "$path" reason)" \
    "broken_offset=$(record_field "$path" broken_offset)" \
    "resumed_offset=$(record_field "$path" resumed_offset)" \
    "skipped=$((${skipped:-0} + add_skipped))" \
    "resent=$((${resent:-0} + add_resent))" \
    "fresh=$((${fresh:-0} + add_fresh))"
}

mark_resent() { # <rewritten> <flags> <output>
  LC_ALL=C awk -v flags="$2" -v suffix="$RESENT_SUFFIX" '
    {
      if ((getline flag < flags) <= 0) { failed = 1; exit 1 }
      if (flag == 1) print $0 suffix; else print
    }
    END { if (failed) exit 1 }
  ' "$1" > "$3"
}

cmd_arm_locked() {
  local id=${1:-} sid
  validate_id "$id"
  remote_route_exists "$id"
  read_cursor "$id"
  if broken_contains "$id" "$CURSOR_OFFSET" "$CURSOR_HASH"; then
    # Never listen from a cursor the reader already reported broken, whoever
    # put it back: re-synchronise first, or refuse.
    resync_known_broken "$id" \
      || die "the reply cursor for $id is known broken and could not be re-synchronised; it was not re-armed"
    read_cursor "$id"
  fi
  sid=$(source_id "$id")
  "$SCRIPT_DIR/fm-procevent.sh" register remote-reply "$sid" -- \
    "$SCRIPT_DIR/fm-procevent-remote-reply.sh" source "$id" || return 1
  printf 'armed: %s offset=%s\n' "$sid" "$CURSOR_OFFSET"
}

resync_known_broken() { # <id>; caller holds the lifecycle lock
  local id=$1 lock status_file rc=0
  status_file="$STATE/$id.status"
  [ ! -L "$status_file" ] || return 1
  lock=$(ingest_lock_path "$id")
  fm_lock_acquire_wait "$lock" || return 1
  if [ ! -e "$status_file" ]; then
    (umask 077; : > "$status_file") || { fm_lock_release "$lock"; return 1; }
  fi
  read_cursor "$id"
  if broken_contains "$id" "$CURSOR_OFFSET" "$CURSOR_HASH"; then
    resync_locked "$id" "$status_file" known-broken-cursor || rc=$?
  fi
  fm_lock_release "$lock"
  return "$rc"
}

cmd_arm() {
  local id=${1:-} lock
  validate_id "$id"
  lock=$(secondmate_reply_lifecycle_lock_path "$STATE" "$id")
  (
    fm_lock_acquire_wait "$lock" || die "cannot lock remote reply lifecycle for $id"
    LIFECYCLE_LOCK=$lock
    trap 'cleanup_temp_paths; fm_lock_release "$LIFECYCLE_LOCK"' EXIT
    cmd_arm_locked "$id"
  )
}

# The reader's exit when its wait window closed with no complete new line. That
# is the one moment this channel can prove it is not behind: the window opened
# with the remote log matching the committed cursor exactly (any pending bytes
# would have returned a delta at once), so the parent had read that log through
# its end at window START. The window start, not its close, is therefore the
# honest watermark, and bin/fm-pending-reply-lib.sh consumes it so a missing
# correlated report is judged only against a channel known to have caught up.
WINDOW_CLOSED_EMPTY=75
# The remote job worker's exit when it preempted this long-poll to run another
# job for the same home (bin/fm-remote-job-lib.sh header), such as the watcher's
# per-cycle liveness probe. The read is cursor-anchored and non-destructive, so a
# preempted window loses nothing: it is a window that closed early, and the
# runner relistens exactly as after WINDOW_CLOSED_EMPTY instead of reading it as
# a failed read that releases the listener's claim. It proves nothing about the
# channel being caught up, so it records no watermark.
JOB_PREEMPTED=76

note_quiet_window() { # <id>
  local id=$1 lock status_file rc=0
  status_file="$STATE/$id.status"
  [ ! -L "$status_file" ] || return 1
  lock=$(ingest_lock_path "$id")
  fm_lock_acquire_wait "$lock" || return 1
  channel_delivered_locked "$id" "$status_file" yes || rc=$?
  fm_lock_release "$lock"
  return "$rc"
}

cmd_source() {
  local id=${1:-} started rc=0 output class
  validate_id "$id"
  read_cursor "$id"
  started=$(fm_pending_reply_now)
  output=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-remote-reply-source.XXXXXX") \
    || die "cannot stage remote reply source output"
  SOURCE_OUT=$output
  "$SCRIPT_DIR/fm-on.sh" "$id" fm-remote-delta-read.sh \
    "$REMOTE_LOG" "$CURSOR_OFFSET" "$CURSOR_HASH" "$WAIT_SECONDS" \
    < /dev/null > "$output" || rc=$?
  if [ "$rc" -eq "$WINDOW_CLOSED_EMPTY" ]; then
    rm -f -- "$output"
    fm_pending_reply_note_remote_channel_caught_up "$STATE" "$id" "$started" || true
    # A quiet window read the log to its end, so an open re-sync is complete
    # and the channel demonstrably delivers.
    note_quiet_window "$id" || true
    return "$WINDOW_CLOSED_EMPTY"
  elif [ "$rc" -eq "$JOB_PREEMPTED" ]; then
    rm -f -- "$output"
    return "$WINDOW_CLOSED_EMPTY"
  fi
  # A remote transport failure can leave diagnostic bytes on stdout, especially
  # when the remote OpenSSH shell is a Windows WSL wrapper. Such bytes are not a
  # delta and must never reach the runner as a malformed capture. Never pass a
  # failed or non-schema leg to the runner. Returning a nonzero status with no
  # output leaves the registration available for reconciliation without
  # advancing the cursor or ingesting transport diagnostics.
  class=$(classify_result "$output")
  if [ "$rc" -ne 0 ] || [ "$class" = malformed ]; then
    rm -f -- "$output"
    [ "$rc" -ne 0 ] && return "$rc"
    return 1
  fi
  cat "$output"
  rc=$?
  rm -f -- "$output"
  return "$rc"
}

safe_doc_path() {
  case "$1" in
    data/*.md) ;;
    *) return 1 ;;
  esac
  case "/$1/" in */../*|*/./*) return 1 ;; esac
  case "$1" in *'//'*) return 1 ;; esac
  return 0
}

# Only an explicit structured pointer OFFERS a document. `report=data/....md` is
# the tag a home's own ledger publisher emits for a report it has already
# confirmed exists (bin/fm-inactive-reconcile.sh), and a bracketed
# `[report=data/....md]` form reads identically. A bare path inside prose is a
# mention, not an offer: fetching every mention made a mate's sentence about a
# report it had not written yet trigger a transfer it never offered.
#
# One boundary-valid recognition serves both extraction and rewriting, so the two
# can never disagree about what counts as a pointer. A pointer must start and end
# at a token boundary: `child-report=` is not this tag, and
# `report=data/x.md.bak` offers nothing, not even its `data/x.md` prefix. Each
# line is scanned behind a sentinel byte that normalized payload can never
# contain, so every candidate needs a real preceding boundary character. A
# rejected candidate therefore cannot make the text after it look like the start
# of a line, while adjacent pointers each keep their own boundary.
#
# The rewrite map arrives through a FILE, never the process environment. A delta
# may carry many delivered pointers, and an expanded map can exceed the platform's
# exec argument limit; awk would then fail to start, and a caller that did not
# check would append the empty result as a blank line and advance the cursor past
# dropped status content. Every caller checks the exit status.
process_document_pointers() { # <extract|rewrite> <pointer-map-file>
  LC_ALL=C awk -v mode="$1" -v mapfile="$2" '
    BEGIN {
      if (mapfile != "") {
        while ((getline entry < mapfile) > 0) {
          separator = index(entry, "\t")
          if (separator > 0)
            replacements[substr(entry, 1, separator - 1)] = substr(entry, separator + 1)
        }
        close(mapfile)
      }
    }
    {
      rest = "\001" $0
      rewritten = ""
      while (match(rest, /[^A-Za-z0-9._\/-]report=data\/[A-Za-z0-9._\/-]+[.]md/)) {
        doc = substr(rest, RSTART + 8, RLENGTH - 8)
        next_index = RSTART + RLENGTH
        next_char = next_index <= length(rest) ? substr(rest, next_index, 1) : ""
        if (next_char == "" || next_char !~ /[A-Za-z0-9._\/-]/) {
          if (mode == "extract") {
            if (!seen[doc]++) print doc
          } else {
            replacement = doc in replacements ? replacements[doc] : doc
            rewritten = rewritten substr(rest, 1, RSTART + 7) replacement
            rest = substr(rest, next_index)
            continue
          }
        }
        if (mode != "extract")
          rewritten = rewritten substr(rest, 1, next_index - 1)
        rest = substr(rest, next_index)
      }
      if (mode != "extract") print substr(rewritten rest, 2)
    }
  '
}

extract_document_pointers() { # <payload-file>
  process_document_pointers extract '' < "$1"
}

rewrite_document_pointers() { # <input-file> <pointer-map-file> <output-file>
  process_document_pointers rewrite "$2" < "$1" > "$3"
}

# The reader's own explanation for a refusal, reduced to one bounded, tab-free,
# control-free line. bin/fm-procevent.sh runs this adapter with its stderr
# discarded, so a reason that is not carried into the status stream is lost.
summarize_fetch_reason() { # <stderr-file> <remote-relative>
  local reason
  reason=$(LC_ALL=C tr '\000-\010\011\013-\037\177' ' ' < "$1" 2>/dev/null \
    | awk 'NF { last = $0 } END { if (last != "") print last }' \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  reason=${reason#error: }
  # The note already names the document, so the reader's habit of echoing the
  # path back is redundant noise.
  reason=${reason%": $2"}
  [ -n "$reason" ] || reason='the remote reader gave no reason'
  [ "${#reason}" -le 160 ] || reason="${reason:0:157}..."
  printf '%s' "$reason"
}

# Fetch one referenced remote document. Returns 0 on success, 1 when the remote
# reader refused the path or size, DOCUMENT_LOCAL_FAILURE when local storage
# failed, and SSH_UNAVAILABLE when transport completion is unknown. A refusal
# leaves the reader's own explanation in FETCH_DOC_REASON.
FETCH_DOC_REASON=''
fetch_document() { # <id> <remote-relative> <result-var>
  local id=$1 rel=$2 result_var=$3 base destination parent parent_real tmp err local_rel rc=0
  FETCH_DOC_REASON=''
  if ! safe_doc_path "$rel"; then
    FETCH_DOC_REASON='pointer is not a confined data/*.md path'
    return 1
  fi
  base="$DATA/remote-secondmates/$id"
  destination="$base/$rel"
  parent=$(dirname "$destination")
  mkdir -p "$parent" || return "$DOCUMENT_LOCAL_FAILURE"
  [ ! -L "$base" ] && [ ! -L "$parent" ] || return "$DOCUMENT_LOCAL_FAILURE"
  parent_real=$(CDPATH='' cd -- "$parent" 2>/dev/null && pwd -P) || return "$DOCUMENT_LOCAL_FAILURE"
  case "$parent_real" in "$base"|"$base"/*) ;; *) return "$DOCUMENT_LOCAL_FAILURE" ;; esac
  [ ! -L "$destination" ] || return "$DOCUMENT_LOCAL_FAILURE"
  err=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-remote-doc-reason.XXXXXX") || return "$DOCUMENT_LOCAL_FAILURE"
  FETCH_ERR=$err
  tmp=$(umask 077; mktemp "$parent/.remote-doc.XXXXXX") || { rm -f -- "$err"; FETCH_ERR=''; return "$DOCUMENT_LOCAL_FAILURE"; }
  FETCH_TMP=$tmp
  "$SCRIPT_DIR/fm-on.sh" "$id" fm-remote-file.sh get "$rel" "$MAX_DOC_BYTES" < /dev/null > "$tmp" 2> "$err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    FETCH_DOC_REASON=$(summarize_fetch_reason "$err" "$rel")
    rm -f -- "$tmp" "$err"
    FETCH_TMP='' FETCH_ERR=''
    [ "$rc" -ne "$SSH_UNAVAILABLE" ] || return "$SSH_UNAVAILABLE"
    return 1
  fi
  rm -f -- "$err"
  FETCH_ERR=''
  chmod 600 "$tmp" || { rm -f -- "$tmp"; FETCH_TMP=''; return "$DOCUMENT_LOCAL_FAILURE"; }
  mv -f -- "$tmp" "$destination" || { rm -f -- "$tmp"; FETCH_TMP=''; return "$DOCUMENT_LOCAL_FAILURE"; }
  FETCH_TMP=''
  local_rel="data/remote-secondmates/$id/$rel"
  printf -v "$result_var" '%s' "$local_rel"
}

# The one adaptation a machine boundary forces on the mirrored bytes: NUL and
# every other C0 control except tab and newline, plus DEL, become '?'. Printable
# ASCII and every high byte pass through untouched, so ordinary UTF-8 notes
# mirror exactly as a local secondmate would have written them. Newlines remain
# framing rather than payload bytes, and blank separators are not carried into
# the parent status stream.
normalize_payload() { # <source> <destination>
  LC_ALL=C tr '\000-\010\013-\037\177' '?' < "$1" > "$2"
}

# Adapter-authored escalations and notes use exact-byte append suppression.
# Their callers first apply fm-classify-lib.sh's retry contract and stamp only
# the line they append. Mirrored payload lines keep their source time (or its
# absence) and use their pre-rewrite source identity in stage_mirror_lines
# instead, because delivery state can change between replays.
# Returns 0 appended, 1 already present, 2 the write itself failed.
append_status_once() { # <status-file> <line>
  grep -Fqx -- "$2" "$1" 2>/dev/null && return 1
  printf '%s\n' "$2" >> "$1" || return 2
  return 0
}

# Stage whole-stream additions by exact normalized source line, before pointer
# rewriting. The caller appends status additions first and source identities
# second: reversing that order could record a line the parent never received.
# The record lives outside cursor state and survives adapter retirement because
# the parent status stream it describes survives that retirement too.
stage_mirror_lines() { # <source> <rewritten> <source-record> <status> <status-additions> <source-additions>
  LC_ALL=C awk \
    -v rewritten_file="$2" \
    -v source_record="$3" \
    -v status_file="$4" \
    -v status_additions="$5" \
    -v source_additions="$6" '
    BEGIN {
      printf "%s", "" > status_additions
      printf "%s", "" > source_additions
      while ((getline line < source_record) > 0) mirrored[line] = 1
      close(source_record)
      while ((getline line < status_file) > 0) present[line] = 1
      close(status_file)
    }
    {
      source = $0
      read_result = getline rewritten < rewritten_file
      if (read_result <= 0) {
        failed = 1
        exit 1
      }
      if (source == "" || (source in mirrored)) next
      mirrored[source] = 1
      print source > source_additions
      if (!(rewritten in present)) {
        present[rewritten] = 1
        print rewritten > status_additions
      }
    }
    END {
      if (!failed && (getline extra < rewritten_file) > 0) failed = 1
      close(rewritten_file)
      if (close(status_additions) != 0) failed = 1
      if (close(source_additions) != 0) failed = 1
      if (failed) exit 1
    }
  ' "$1"
}

cmd_ingest() {
  local id=${1:-} result=${2:-} seq=${3:-} class blank payload normalized_payload schema status path from to from_hash to_hash payload_hash payload_bytes reason
  local actual_bytes actual_hash line doc local_doc appended=0 cursor_already=0 lock status_file source_record tmp
  local fetch_rc append_rc offered='' delivered_map='' mirrored='' status_additions='' source_additions='' undelivered=''
  local resync_rc work_payload resync_mode=0 reached broken_offset
  validate_id "$id"
  [ -f "$result" ] && [ ! -L "$result" ] || die "result file is unavailable or unsafe: $result"
  class=$(classify_result "$result")
  [ "$class" != malformed ] || die "remote reply result is malformed"
  schema=$(result_field "$result" schema) || die "result schema is ambiguous"
  status=$(result_field "$result" status) || die "result status is ambiguous"
  path=$(result_field "$result" path) || die "result path is ambiguous"
  from=$(result_field "$result" from_offset) || die "result start offset is ambiguous"
  to=$(result_field "$result" to_offset) || die "result end offset is ambiguous"
  from_hash=$(result_field "$result" from_prefix_sha256) || die "result start hash is ambiguous"
  to_hash=$(result_field "$result" to_prefix_sha256) || die "result end hash is ambiguous"
  payload_hash=$(result_field "$result" payload_sha256) || die "result payload hash is ambiguous"
  payload_bytes=$(result_field "$result" payload_bytes) || die "result payload size is ambiguous"
  reason=$(result_field "$result" reason) || die "result reason is ambiguous"
  [ "$schema" = fm-remote-delta.v1 ] && [ "$path" = "$REMOTE_LOG" ] || die "result identifies the wrong source"
  case "$from$to$payload_bytes" in *[!0-9]*) die "result carries a nonnumeric size or offset" ;; esac
  for hash in "$from_hash" "$to_hash" "$payload_hash"; do
    case "$hash" in *[!A-Fa-f0-9]*|'') die "result carries an invalid SHA-256 value" ;; esac
    [ "${#hash}" -eq 64 ] || die "result carries an invalid SHA-256 length"
  done
  blank=$(LC_ALL=C awk '$0 == "" { print NR; exit }' "$result")
  case "$blank" in ''|*[!0-9]*) die "result has no payload boundary" ;; esac
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-remote-reply-ingest.XXXXXX") || die "cannot create ingest staging directory"
  INGEST_TMP=$tmp
  payload="$tmp/payload"
  tail -n "+$((blank + 1))" "$result" > "$payload"
  actual_bytes=$(LC_ALL=C wc -c < "$payload" | tr -d ' ')
  actual_hash=$(sha256_file "$payload")
  [ "$actual_bytes" -eq "$payload_bytes" ] && [ "$actual_hash" = "$payload_hash" ] \
    || die "result payload bytes do not match its committed digest"
  normalized_payload="$tmp/normalized-payload"
  normalize_payload "$payload" "$normalized_payload" || die "cannot normalize remote reply payload"
  status_file="$STATE/$id.status"
  mkdir -p "$STATE" || die "cannot create parent state directory"
  [ ! -L "$status_file" ] || die "parent status log is a symlink"
  lock="$STATE/.remote-reply-ingest-$id.lock"
  fm_lock_acquire_wait "$lock" || die "cannot lock remote reply ingest for $id"
  if [ ! -e "$status_file" ]; then
    (umask 077; : > "$status_file") \
      || { fm_lock_release "$lock"; die "cannot create parent status log"; }
  fi
  [ -f "$status_file" ] && [ ! -L "$status_file" ] \
    || { fm_lock_release "$lock"; die "parent status log is unsafe"; }
  source_record=$(mirrored_source_path "$id")
  if [ -L "$source_record" ] || { [ -e "$source_record" ] && [ ! -f "$source_record" ]; }; then
    fm_lock_release "$lock"
    die "remote reply mirrored-source record is unsafe: $source_record"
  fi
  if [ ! -e "$source_record" ]; then
    (umask 077; : > "$source_record") \
      || { fm_lock_release "$lock"; die "cannot create remote reply mirrored-source record"; }
  fi
  chmod 600 "$source_record" \
    || { fm_lock_release "$lock"; die "cannot secure remote reply mirrored-source record"; }
  read_cursor "$id"
  if [ "$class" = continuity-broken ]; then
    if [ "$CURSOR_OFFSET" -ne "$from" ] || [ "$CURSOR_HASH" != "$from_hash" ]; then
      # A replay of a break this adapter already repaired: the broken cursor is
      # recorded and the cursor has moved on, so only the re-arm remains.
      if broken_contains "$id" "$from" "$from_hash"; then
        fm_lock_release "$lock"
        rm -rf -- "$tmp"
        INGEST_TMP=''
        printf 'resynchronised: %s (already repaired) offset=%s\n' "$id" "$CURSOR_OFFSET"
        return "$RESYNCED"
      fi
      fm_lock_release "$lock"
      die "result does not continue the current cursor for $id"
    fi
    case "$reason" in
      prefix-changed|truncated|missing)
        resync_rc=0
        resync_locked "$id" "$status_file" "$reason" || resync_rc=$?
        fm_lock_release "$lock"
        case "$resync_rc" in
          0) ;;
          2) die "could not reach $id to re-synchronise the reply channel; the capture stays unhandled for retry" ;;
          *) die "could not record the reply channel re-synchronisation for $id" ;;
        esac
        rm -rf -- "$tmp"
        INGEST_TMP=''
        printf 'resynchronised: %s (%s) offset=%s probes=%s\n' "$id" "$reason" "$RESYNC_OFFSET" "$RESYNC_PROBES"
        return "$RESYNCED"
        ;;
    esac
    # The prefix is intact but the next line can never be read whole, so there
    # is nothing to re-synchronise to: the incident stays open and the source is
    # not re-armed onto the same break.
    read_retirement_count "$id"
    incident_open_locked "$id" "$status_file" broken \
      "remote reply continuity broke for $id ($reason) at offset ${CURSOR_OFFSET} prefix $(continuity_prefix) retirements ${RETIREMENT_COUNT}; the channel cannot read past this line and stays stopped until firstmate acts" \
      || { fm_lock_release "$lock"; die "cannot append continuity escalation"; }
    fm_lock_release "$lock"
    rm -rf -- "$tmp"
    INGEST_TMP=''
    printf 'continuity-broken: %s (%s)\n' "$id" "$reason"
    return 3
  fi
  if [ "$CURSOR_OFFSET" -eq "$to" ] && [ "$CURSOR_HASH" = "$to_hash" ]; then
    cursor_already=1
  elif [ "$CURSOR_OFFSET" -ne "$from" ] || [ "$CURSOR_HASH" != "$from_hash" ]; then
    fm_lock_release "$lock"
    die "result does not continue the current cursor for $id"
  fi
  [ "$status" = delta ] && [ "$payload_bytes" -gt 0 ] || { fm_lock_release "$lock"; die "delta result has no payload"; }
  # While a re-sync is open, lines this channel already delivered are dropped
  # before anything else sees them, so the re-read neither refetches their
  # documents nor mirrors them twice; changed lines are marked as re-sent.
  work_payload=$normalized_payload
  resync_mode=0
  if resync_is_open "$id"; then
    resync_mode=1
    work_payload="$tmp/fresh-payload"
    resync_filter "$normalized_payload" "$source_record" "$status_file" \
      "$work_payload" "$tmp/resent-flags" "$tmp/resync-counts" \
      || { fm_lock_release "$lock"; die "cannot classify the re-read lines"; }
  fi
  # Every document this delta OFFERS, deduplicated across the whole delta, is
  # attempted exactly once.
  if ! offered=$(extract_document_pointers "$work_payload"); then
    fm_lock_release "$lock"
    die "cannot extract remote document pointers"
  fi
  delivered_map="$tmp/delivered.map"
  : > "$delivered_map" || { fm_lock_release "$lock"; die "cannot stage the delivered document map"; }
  while IFS= read -r doc || [ -n "$doc" ]; do
    [ -n "$doc" ] || continue
    fetch_rc=0
    local_doc=''
    fetch_document "$id" "$doc" local_doc || fetch_rc=$?
    if [ "$fetch_rc" -eq 1 ]; then
      # Fail open. A refusal is never a decision: the mate's line keeps its own
      # pointer, the cursor still advances, and one unkeyed note says why. A
      # keyed escalation raised here once stood open forever describing a report
      # that had in fact arrived, because nothing could ever resolve it.
      undelivered="${undelivered}${undelivered:+$'\n'}${doc}"$'\t'"${FETCH_DOC_REASON}"
      continue
    fi
    [ "$fetch_rc" -ne "$SSH_UNAVAILABLE" ] \
      || { fm_lock_release "$lock"; die "remote transport was unavailable while fetching $doc"; }
    [ "$fetch_rc" -eq 0 ] \
      || { fm_lock_release "$lock"; die "could not store referenced remote document: $doc"; }
    printf '%s\t%s\n' "$doc" "$local_doc" >> "$delivered_map" \
      || { fm_lock_release "$lock"; die "cannot stage the delivered document map"; }
  done <<EOF
$offered
EOF
  mirrored="$tmp/mirrored"
  rewrite_document_pointers "$work_payload" "$delivered_map" "$mirrored" \
    || { fm_lock_release "$lock"; die "cannot rewrite remote document pointers"; }
  if [ "$resync_mode" -eq 1 ]; then
    mark_resent "$mirrored" "$tmp/resent-flags" "$tmp/mirrored-marked" \
      || { fm_lock_release "$lock"; die "cannot mark re-sent remote lines"; }
    mirrored="$tmp/mirrored-marked"
  fi
  status_additions="$tmp/status-additions"
  source_additions="$tmp/source-additions"
  : > "$status_additions" \
    || { fm_lock_release "$lock"; die "cannot stage remote reply mirror identity"; }
  : > "$source_additions" \
    || { fm_lock_release "$lock"; die "cannot stage remote reply mirror identity"; }
  stage_mirror_lines "$work_payload" "$mirrored" "$source_record" "$status_file" \
    "$status_additions" "$source_additions" \
    || { fm_lock_release "$lock"; die "cannot stage remote reply mirror identity"; }
  cat "$status_additions" >> "$status_file" \
    || { fm_lock_release "$lock"; die "cannot append remote reply"; }
  appended=$(LC_ALL=C awk 'END { print NR + 0 }' "$status_additions") \
    || { fm_lock_release "$lock"; die "cannot count appended remote replies"; }
  cat "$source_additions" >> "$source_record" \
    || { fm_lock_release "$lock"; die "cannot commit remote reply mirror identity"; }
  # A note, never a decision: it stays visible without entering the open-decision
  # fold, so it cannot stand open the way a keyed block did.
  while IFS=$'\t' read -r doc reason || [ -n "$doc" ]; do
    [ -n "$doc" ] || continue
    line="note: remote document did not transfer for $id: $doc - $reason"
    append_rc=0
    if status_event_recorded "$status_file" "$line"; then
      append_rc=1
    else
      append_status_once "$status_file" "$(status_stamp_line "$line")" || append_rc=$?
    fi
    [ "$append_rc" -ne 2 ] || { fm_lock_release "$lock"; die "cannot append remote document note"; }
    [ "$append_rc" -ne 0 ] || appended=$((appended + 1))
  done <<EOF
$undelivered
EOF
  while IFS= read -r corr; do
    [ -n "$corr" ] || continue
    fm_pending_reply_try_resolve "$STATE" "$corr" "$status_file" >/dev/null 2>&1 || true
  done < <(grep -Eo 'corr=[A-Fa-f0-9]{16}' "$work_payload" | cut -d= -f2- | tr 'A-F' 'a-f' | awk '!seen[$0]++')
  if [ -n "$seq" ]; then
    write_ingest_receipt "$id" "$seq" "$result" \
      || { fm_lock_release "$lock"; die "cannot commit remote reply ingestion receipt"; }
  fi
  if [ "$cursor_already" -eq 0 ]; then
    write_cursor "$id" "$to" "$to_hash" || { fm_lock_release "$lock"; die "cannot commit remote reply cursor"; }
    # The start of a delta was a valid prefix too; it seeds a log that predates
    # this record, and is a no-op otherwise.
    if ! checkpoint_record "$id" "$from" "$from_hash" \
      || ! checkpoint_record "$id" "$to" "$to_hash"; then
      fm_lock_release "$lock"
      die "cannot record the reply channel checkpoint"
    fi
    if [ "$resync_mode" -eq 1 ]; then
      resync_count_locked "$id" "$tmp/resync-counts" \
        || { fm_lock_release "$lock"; die "cannot record the re-sync progress"; }
    fi
  fi
  reached=no
  if [ "$resync_mode" -eq 1 ]; then
    broken_offset=$(record_field "$(resync_path "$id")" broken_offset)
    case "$broken_offset" in ''|*[!0-9]*) broken_offset=0 ;; esac
    [ "$to" -lt "$broken_offset" ] || reached=yes
  fi
  channel_delivered_locked "$id" "$status_file" "$reached" \
    || { fm_lock_release "$lock"; die "cannot record that the reply channel delivers"; }
  fm_lock_release "$lock"
  rm -rf -- "$tmp"
  INGEST_TMP=''
  printf 'ingested: %s appended=%s offset=%s\n' "$id" "$appended" "$to"
}

cmd_handle_locked() {
  local id=${1:-} seq=${2:-} result=${3:-} sid class rc=0 to
  validate_id "$id"
  case "$seq" in ''|*[!0-9]*) die "sequence must be a nonnegative integer" ;; esac
  sid=$(source_id "$id")
  class=$(classify_result "$result")
  [ "$class" != malformed ] || die "remote reply result is malformed"
  if ingest_receipt_matches "$id" "$seq" "$result"; then
    to=$(result_field "$result" to_offset) || die "result end offset is ambiguous"
    printf 'ingested: %s appended=0 offset=%s\n' "$id" "$to"
  else
    cmd_ingest "$id" "$result" "$seq" || rc=$?
  fi
  case "$rc" in
    0|3|"$RESYNCED") ;;
    *) return "$rc" ;;
  esac
  # A delta and a repaired break both leave a cursor to listen from; a break
  # that could not be repaired is escalated and not re-armed onto itself.
  if [ "$class" = delta ] || [ "$rc" -eq "$RESYNCED" ]; then
    cmd_arm_locked "$id" || return 1
  fi
  "$SCRIPT_DIR/fm-procevent.sh" handled "$sid" "$seq" || return 1
  [ "$rc" -ne "$RESYNCED" ] || rc=0
  return "$rc"
}

# The runner's entry into cmd_handle, keyed by canonical source id. An escalated
# continuity break is fully handled too, so its distinct exit 3 is a success
# here; only a genuine handling failure, including a re-sync the remote could
# not answer, leaves the result for the handler.
cmd_autohandle() {
  local sid=${1:-} seq=${2:-} result=${3:-} id rc=0
  case "$sid" in
    remote-reply-?*) id=${sid#remote-reply-} ;;
    *) die "not a remote reply source: $sid" ;;
  esac
  validate_id "$id"
  [ "$(source_id "$id")" = "$sid" ] || die "source id does not identify one secondmate: $sid"
  cmd_handle "$id" "$seq" "$result" || rc=$?
  [ "$rc" -eq 3 ] && rc=0
  return "$rc"
}

cmd_handle() {
  local id=${1:-} lock
  validate_id "$id"
  lock=$(secondmate_reply_lifecycle_lock_path "$STATE" "$id")
  (
    fm_lock_acquire_wait "$lock" || die "cannot lock remote reply lifecycle for $id"
    LIFECYCLE_LOCK=$lock
    trap 'cleanup_temp_paths; fm_lock_release "$LIFECYCLE_LOCK"' EXIT
    cmd_handle_locked "$@"
  )
}

retirement_capture_scan() {
  local id=$1 sid inbox path base seq pending=0
  sid=$(source_id "$id")
  inbox="$STATE/procevent-inbox"
  [ -e "$inbox" ] || return 1
  [ -d "$inbox" ] && [ ! -L "$inbox" ] || die "remote reply inbox is unsafe"
  for path in "$inbox/$sid".*.result "$inbox/$sid".*.adapter "$inbox/$sid".*.handled; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    [ -f "$path" ] && [ ! -L "$path" ] || die "remote reply capture is unsafe: $path"
  done
  for path in "$inbox/$sid".*.result; do
    [ -e "$path" ] || continue
    base=${path%.result}
    seq=${base##*.}
    case "$seq" in ''|*[!0-9]*) die "remote reply capture has an invalid generation: $path" ;; esac
    [ -f "$base.adapter" ] && [ ! -L "$base.adapter" ] \
      || die "remote reply capture has no safe adapter record: $path"
    [ -e "$base.handled" ] || pending=$((pending + 1))
  done
  RETIREMENT_PENDING=$pending
  RETIREMENT_INBOX=$inbox
  return 0
}

cmd_retire_quiesce_locked() {
  local id=${1:-} force=${2:-} sid
  validate_id "$id"
  [ -z "$force" ] || [ "$force" = --force ] || die "invalid retirement option: $force"
  sid=$(source_id "$id")
  "$SCRIPT_DIR/fm-procevent.sh" retire "$sid" || return 1
  RETIREMENT_PENDING=0
  retirement_capture_scan "$id" || true
  if [ "$force" != --force ] && [ "$RETIREMENT_PENDING" -gt 0 ]; then
    die "remote reply retirement refused with $RETIREMENT_PENDING unhandled captured result(s)"
  fi
}

cmd_retire_finalize_locked() {
  local id=${1:-} force=${2:-} sid path cursor
  validate_id "$id"
  [ -z "$force" ] || [ "$force" = --force ] || die "invalid retirement option: $force"
  sid=$(source_id "$id")
  RETIREMENT_PENDING=0
  if retirement_capture_scan "$id"; then
    if [ "$force" != --force ] && [ "$RETIREMENT_PENDING" -gt 0 ]; then
      die "remote reply retirement refused with $RETIREMENT_PENDING unhandled captured result(s)"
    fi
    if [ "$force" = --force ]; then
      for path in "$RETIREMENT_INBOX/$sid".*.result "$RETIREMENT_INBOX/$sid".*.adapter "$RETIREMENT_INBOX/$sid".*.handled; do
        [ -e "$path" ] || continue
        rm -f -- "$path" || die "cannot discard remote reply capture: $path"
      done
    fi
  fi
  # Remove the cursor first. A stop before the count write leaves that count
  # unchanged, so the same break still builds the same line.
  cursor=$(cursor_path "$id")
  rm -f -- "$cursor" || die "cannot remove remote reply cursor"
  if [ -e "$cursor" ] || [ -L "$cursor" ]; then
    die "cannot remove remote reply cursor"
  fi
  read_retirement_count "$id"
  write_retirement_count "$id" "$((RETIREMENT_COUNT + 1))" \
    || die "cannot record remote reply retirement"
  rm -f -- "$CURSOR_DIR/$id".*.ingested
  rm -f -- "$(fm_pending_reply_remote_channel_watermark_path "$STATE" "$id")"
  # A retired channel delivers nothing more, so its repair records go with the
  # cursor, and an open incident is closed rather than left open forever.
  retire_channel_records "$id"
}

retire_channel_records() { # <id>
  local id=$1 lock status_file
  status_file="$STATE/$id.status"
  if [ -f "$status_file" ] && [ ! -L "$status_file" ]; then
    if incident_is_open "$id"; then
      lock=$(ingest_lock_path "$id")
      if fm_lock_acquire_wait "$lock"; then
        incident_close_locked "$id" "$status_file" "remote reply channel for $id was retired" || true
        fm_lock_release "$lock"
      fi
    fi
    if [ "$(record_field "$(crosscheck_path "$id")" open)" = 1 ]; then
      append_parent_line "$id" "resolved [key=$(crosscheck_key "$id")]: remote reply channel for $id was retired" || true
    fi
  fi
  rm -f -- "$(checkpoints_path "$id")" "$(broken_path "$id")" "$(resync_path "$id")" \
    "$(incident_path "$id")" "$(progress_path "$id")" "$(crosscheck_path "$id")"
}

cmd_retire() {
  local id=${1:-} force=${2:-} lock
  validate_id "$id"
  lock=$(secondmate_reply_lifecycle_lock_path "$STATE" "$id")
  (
    fm_lock_acquire_wait "$lock" || die "cannot lock remote reply lifecycle for $id"
    LIFECYCLE_LOCK=$lock
    trap 'cleanup_temp_paths; fm_lock_release "$LIFECYCLE_LOCK"' EXIT
    cmd_retire_quiesce_locked "$id" "$force" || return 1
    cmd_retire_finalize_locked "$id" "$force"
  )
}

# --- health: stall incident and daily cross-check ------------------------------

# Every channel this home listens to or has listened to: a committed cursor or a
# live registration in the runner's registry directory (fm_procevent_registry_dir
# in bin/fm-procevent-lib.sh).
health_channel_ids() {
  local path base id
  for path in "$CURSOR_DIR"/*.cursor "$STATE/procevent"/remote-reply-*.source; do
    [ -e "$path" ] || continue
    base=${path##*/}
    case "$base" in
      *.cursor) id=${base%.cursor} ;;
      *) id=${base#remote-reply-}; id=${id%.source} ;;
    esac
    case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    printf '%s\n' "$id"
  done | LC_ALL=C sort -u
}

# The newest evidence that the channel completed a read: the progress record,
# the caught-up watermark, or the cursor or registration being written.
channel_last_progress() { # <id>
  local id=$1 best=0 value path
  value=$(record_field "$(progress_path "$id")" progress_epoch)
  case "$value" in ''|*[!0-9]*) ;; *) [ "$value" -le "$best" ] || best=$value ;; esac
  value=$(record_field "$(fm_pending_reply_remote_channel_watermark_path "$STATE" "$id")" caught_up_epoch)
  case "$value" in ''|*[!0-9]*) ;; *) [ "$value" -le "$best" ] || best=$value ;; esac
  for path in "$(cursor_path "$id")" "$STATE/procevent/$(source_id "$id").source"; do
    [ -e "$path" ] || continue
    value=$(fm_path_mtime "$path" 2>/dev/null || true)
    case "$value" in ''|*[!0-9]*) ;; *) [ "$value" -le "$best" ] || best=$value ;; esac
  done
  printf '%s\n' "$best"
}

health_check_stall() { # <id> <now>
  local id=$1 now=$2 last lock status_file rc=0 since
  incident_is_open "$id" && return 0
  last=$(channel_last_progress "$id")
  [ $((now - last)) -ge "$STALL_SECONDS" ] || return 0
  status_file="$STATE/$id.status"
  [ ! -L "$status_file" ] || return 1
  lock=$(ingest_lock_path "$id")
  fm_lock_acquire_wait "$lock" || return 1
  # Re-read under the lock: a read may have completed while this waited.
  last=$(channel_last_progress "$id")
  if ! incident_is_open "$id" && [ $((now - last)) -ge "$STALL_SECONDS" ]; then
    since=$(date -u -d "@$last" '+%Y-%m-%dT%H:%MZ' 2>/dev/null || date -u -r "$last" '+%Y-%m-%dT%H:%MZ' 2>/dev/null || printf 'epoch %s' "$last")
    [ "$last" -gt 0 ] || since=never
    incident_open_locked "$id" "$status_file" stalled \
      "remote reply channel for $id stalled: no completed read for $(((now - last) / 60)) min (last: $since); replies from $id are not reaching this home" \
      || rc=$?
  fi
  fm_lock_release "$lock"
  return "$rc"
}

crosscheck_due() { # <id> <now>
  local path checked attempt
  path=$(crosscheck_path "$1")
  checked=$(record_field "$path" checked_epoch)
  attempt=$(record_field "$path" attempt_epoch)
  case "$checked" in ''|*[!0-9]*) checked=0 ;; esac
  case "$attempt" in ''|*[!0-9]*) attempt=0 ;; esac
  [ $(($2 - checked)) -ge "$CROSSCHECK_SECONDS" ] && [ $(($2 - attempt)) -ge "$CROSSCHECK_RETRY_SECONDS" ]
}

crosscheck_launch() { # <id>
  # Test-only: production never sets FM_REMOTE_REPLY_CROSSCHECK_SYNC.
  if [ "${FM_REMOTE_REPLY_CROSSCHECK_SYNC:-0}" = 1 ]; then
    cmd_crosscheck "$1" >/dev/null 2>&1 || true
    return 0
  fi
  ( "$SCRIPT_DIR/fm-procevent-remote-reply.sh" crosscheck "$1" < /dev/null > /dev/null 2>&1 & )
}

cmd_health() {
  local now id remote
  now=$(date +%s)
  for id in $(health_channel_ids); do
    remote=$(secondmate_registry_field "$DATA/secondmates.md" "$id" remote 2>/dev/null || true)
    [ "$remote" = 1 ] || continue
    health_check_stall "$id" "$now" || printf 'health: stall check failed for %s\n' "$id" >&2
    if crosscheck_due "$id" "$now"; then
      crosscheck_launch "$id"
    fi
  done
}

# Rewrite the cross-check record, keeping every field the caller does not set.
crosscheck_write() { # <id> <field=value>...
  local id=$1 path field name value checked attempt status open line error
  shift
  path=$(crosscheck_path "$id")
  checked=$(record_field "$path" checked_epoch)
  attempt=$(record_field "$path" attempt_epoch)
  status=$(record_field "$path" status)
  open=$(record_field "$path" open)
  line=$(record_field "$path" line)
  error=$(record_field "$path" error)
  for field in "$@"; do
    name=${field%%=*}
    value=${field#*=}
    case "$name" in
      checked_epoch) checked=$value ;;
      attempt_epoch) attempt=$value ;;
      status) status=$value ;;
      open) open=$value ;;
      line) line=$value ;;
      error) error=$value ;;
    esac
  done
  write_record "$path" 'schema=fm-remote-reply-crosscheck.v1' "checked_epoch=$checked" \
    "attempt_epoch=$attempt" "status=$status" "open=${open:-0}" "line=$line" "error=$error"
}

# Append <line> to the parent stream under the ingest lock.
append_parent_line() { # <id> <line>
  local id=$1 lock status_file rc=0
  status_file="$STATE/$id.status"
  [ ! -L "$status_file" ] || return 1
  lock=$(ingest_lock_path "$id")
  fm_lock_acquire_wait "$lock" || return 1
  printf '%s\n' "$(status_stamp_line "$2")" >> "$status_file" || rc=1
  fm_lock_release "$lock"
  return "$rc"
}

cmd_crosscheck() {
  local id=${1:-} lock now rc=0 schema status_file seen items missing count listed more line previous_status
  validate_id "$id"
  remote_route_exists "$id"
  mkdir -p "$CURSOR_DIR" || die "cannot create the reply cursor directory"
  lock="$CURSOR_DIR/.crosscheck-$id.lock"
  fm_lock_try_acquire "$lock" || { printf 'crosscheck: %s is already running\n' "$id"; return 0; }
  now=$(date +%s)
  previous_status=$(record_field "$(crosscheck_path "$id")" status)
  # Stamp the attempt first, so an unreachable remote is not asked every cycle.
  crosscheck_write "$id" "attempt_epoch=$now" || { fm_lock_release "$lock"; die "cannot record the cross-check attempt"; }
  CROSSCHECK_OUT=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-remote-reply-crosscheck.XXXXXX") \
    || { fm_lock_release "$lock"; die "cannot stage the cross-check"; }
  "$SCRIPT_DIR/fm-on.sh" "$id" fm-parent-channel-open-keys.sh < /dev/null \
    > "$CROSSCHECK_OUT/remote" 2> /dev/null || rc=$?
  schema=$(sed -n '1s/^schema=//p' "$CROSSCHECK_OUT/remote")
  if [ "$rc" -ne 0 ] || [ "$schema" != fm-parent-channel-open-keys.v1 ]; then
    crosscheck_write "$id" status=error "error=the remote home could not list its open keys (exit $rc)" || true
    if [ "$previous_status" != error ]; then
      append_parent_line "$id" "note: daily reply-channel cross-check for $id could not run: the remote home could not list its open keys (exit $rc)" || true
    fi
    fm_lock_release "$lock"
    printf 'crosscheck: %s error (exit %s)\n' "$id" "$rc"
    return 1
  fi
  status_file="$STATE/$id.status"
  seen="$CROSSCHECK_OUT/seen"
  items="$CROSSCHECK_OUT/items"
  missing="$CROSSCHECK_OUT/missing"
  # Each parent line yields "<key><TAB><at stamp or empty>" for every key it
  # carries, as a [key=<slug>] token or the bare key=<slug> form.
  if [ -f "$status_file" ] && [ ! -L "$status_file" ]; then
    LC_ALL=C awk '
      {
        head = $0; sub(/:.*/, "", head)
        at = ""
        if (match(head, /(\[|[[:space:]])at=[0-9]+/)) {
          at = substr(head, RSTART, RLENGTH); sub(/^.*at=/, "", at)
        }
        rest = $0
        while (match(rest, /(\[|[[:space:]]|^)key=[A-Za-z0-9._-]+/)) {
          k = substr(rest, RSTART, RLENGTH); sub(/^.*key=/, "", k)
          print k "\t" at
          rest = substr(rest, RSTART + RLENGTH)
        }
      }
    ' "$status_file" | LC_ALL=C sort -u > "$seen" || true
  else
    : > "$seen"
  fi
  LC_ALL=C awk 'f { print } $0 == "" { f = 1 }' "$CROSSCHECK_OUT/remote" > "$items"
  # A key opened within the last STALL_SECONDS may still be in flight on a
  # healthy channel; a stalled one raises its own incident.
  LC_ALL=C awk -F '\t' -v now="$now" -v grace="$STALL_SECONDS" '
    NR == FNR { any[$1] = 1; if ($2 != "") stamped[$1 SUBSEP $2] = 1; next }
    $1 !~ /^[A-Za-z0-9._-]+$/ { next }
    $3 ~ /^[0-9]+$/ && now - $3 < grace { next }
    $3 ~ /^[0-9]+$/ && !(($1 SUBSEP $3) in stamped) { print $1 " (" $2 ")"; next }
    $3 !~ /^[0-9]+$/ && !($1 in any) { print $1 " (" $2 ")" }
  ' "$seen" "$items" > "$missing"
  count=$(LC_ALL=C awk 'END { print NR + 0 }' "$missing")
  if [ "$count" -gt 0 ]; then
    listed=$(head -n 20 "$missing" | LC_ALL=C awk '{ printf "%s%s", sep, $0; sep = ", " }')
    more=''
    [ "$count" -le 20 ] || more=" and $((count - 20)) more"
    line="blocked [key=$(crosscheck_key "$id")]: daily cross-check found $count open key(s) on $id's reply channel that never reached this home: $listed$more; read them on the remote home"
    if [ "$(record_field "$(crosscheck_path "$id")" open)" != 1 ] \
      || [ "$(record_field "$(crosscheck_path "$id")" line)" != "$line" ]; then
      append_parent_line "$id" "$line" || { fm_lock_release "$lock"; die "cannot report the cross-check finding"; }
    fi
    crosscheck_write "$id" "checked_epoch=$now" status=missing open=1 "line=$line" error= \
      || { fm_lock_release "$lock"; die "cannot record the cross-check"; }
  else
    if [ "$(record_field "$(crosscheck_path "$id")" open)" = 1 ]; then
      append_parent_line "$id" "resolved [key=$(crosscheck_key "$id")]: daily cross-check found every open key on $id's reply channel in this home" \
        || { fm_lock_release "$lock"; die "cannot report the clean cross-check"; }
    fi
    crosscheck_write "$id" "checked_epoch=$now" status=ok open=0 line= error= \
      || { fm_lock_release "$lock"; die "cannot record the cross-check"; }
  fi
  fm_lock_release "$lock"
  printf 'crosscheck: %s missing=%s\n' "$id" "$count"
}

require_parent_lifecycle_lock() {
  local id=$1 lock owner pid
  lock=$(secondmate_reply_lifecycle_lock_path "$STATE" "$id")
  if [ -L "$lock" ]; then
    owner=$(fm_lock_link_owner "$lock" 2>/dev/null || true)
    [ -n "$owner" ] || die "remote reply lifecycle lock ownership is invalid"
  else
    owner=$lock
  fi
  pid=$(cat "$owner/pid" 2>/dev/null || true)
  [ "$pid" = "$PPID" ] || die "remote reply lifecycle lock is not held by the caller"
}

case "${1:-}" in
  arm) shift; [ "$#" -eq 1 ] || usage; cmd_arm "$@" ;;
  arm-locked) shift; [ "$#" -eq 1 ] || usage; require_parent_lifecycle_lock "$1"; cmd_arm_locked "$@" ;;
  source) shift; [ "$#" -eq 1 ] || usage; cmd_source "$@" ;;
  handle) shift; [ "$#" -eq 3 ] || usage; cmd_handle "$@" ;;
  autohandle) shift; [ "$#" -eq 3 ] || usage; cmd_autohandle "$@" ;;
  ingest) shift; [ "$#" -eq 2 ] || usage; cmd_ingest "$@" ;;
  classify) shift; [ "$#" -eq 1 ] || usage; classify_result "$1" ;;
  terminal) shift; [ "$#" -eq 1 ] || usage; [ -s "$1" ] ;;
  self-announcing) shift; [ "$#" -eq 0 ] || usage; exit 0 ;;
  source-id) shift; [ "$#" -eq 1 ] || usage; source_id "$1" ;;
  relisten) shift; [ "$#" -eq 0 ] || usage; exit 0 ;;
  retire) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; cmd_retire "$@" ;;
  retire-quiesce-locked) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; require_parent_lifecycle_lock "$1"; cmd_retire_quiesce_locked "$@" ;;
  retire-finalize-locked) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; require_parent_lifecycle_lock "$1"; cmd_retire_finalize_locked "$@" ;;
  health) shift; [ "$#" -eq 0 ] || usage; cmd_health ;;
  crosscheck) shift; [ "$#" -eq 1 ] || usage; cmd_crosscheck "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
