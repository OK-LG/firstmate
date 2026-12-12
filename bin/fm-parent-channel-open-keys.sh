#!/usr/bin/env bash
# Print the keyed items still open on this home's outbound parent channel.
#
# Usage:
#   fm-parent-channel-open-keys.sh
#
# Run in a remote secondmate home (FM_HOME), normally through fm-on.sh by the
# parent's daily reply-channel cross-check (bin/fm-procevent-remote-reply.sh
# crosscheck). The channel path is resolved by bin/fm-parent-channel-lib.sh,
# never chosen by the caller, so only a remote mate's own
# state/parent-replies.status can be read and a main home or local mate is
# refused.
#
# A keyed item is a line whose verb is needs-decision, needs-action, or blocked
# and whose key is stated with a [key=<slug>] token; a later resolved or
# captain-held line for that key closes it. Open and close are decided by the
# shared fold in bin/fm-classify-lib.sh (including its reserved-key rule).
# needs-action is read as an opening verb only for this cross-check; the shared
# fold does not define it. Keyless lines are not keyed items.
# A line in the form "<this home's id> <verb> key=<slug> [at=<epoch>]: <text>"
# is read as "<verb> [key=<slug>] [at=<epoch>]: <text>". Evidence: the real
# head-gb channel has 58 opening and 142 closing lines in the form
# "<home id> <verb> key=<slug> at=<epoch>: ...".
#
# Output (stdout), at most 1000 items, oldest opening first:
#   schema=fm-parent-channel-open-keys.v1
#   open=<count printed>
#   truncated=<0|1>
#   <blank line>
#   <key><TAB><verb><TAB><opening epoch or unknown>
#
# Exit 0 on success, 1 when this home has no remote parent channel or the
# channel file is unsafe. A channel that does not exist yet has no open items.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME=${FM_HOME:?FM_HOME is required}
MAX_ITEMS=1000

# shellcheck source=bin/fm-parent-channel-lib.sh
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }

[ "$#" -eq 0 ] || { sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

CHANNEL=$(fm_parent_channel_outbound_status "$FM_HOME" "$FM_HOME/state") \
  || die "this home has no remote parent channel"
HOME_ID=$(fm_parent_channel_home_id "$FM_HOME") || die "this home has no usable identity"
if [ -e "$CHANNEL" ] || [ -L "$CHANNEL" ]; then
  [ -f "$CHANNEL" ] && [ ! -L "$CHANNEL" ] || die "the parent channel is not a regular file"
fi

resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}

ere_escape() { printf '%s' "$1" | LC_ALL=C sed 's/[][\\.^$*+?(){}|]/\\&/g'; }

# One event per transition, folded below: the last event for a key decides
# whether it is open, and an open key keeps the position of its latest opening.
emit_events() {
  local line verb trimmed stated epoch named_verb named_key named_head named_text
  local _FM_FOLD_ACTION _FM_FOLD_KEY _FM_FOLD_VERB _FM_FOLD_NOTE
  local verbs id_pattern
  verbs="needs-decision|needs-action|blocked|$(ere_escape "$resolve")|$(ere_escape "$held")"
  id_pattern=$(ere_escape "$HOME_ID")
  [ -f "$CHANNEL" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ $line =~ ^[[:space:]]*"$HOME_ID"[[:space:]]+(needs-decision|needs-action|blocked|"$resolve"|"$held")[[:space:]]+key=([A-Za-z0-9._-]+)([^:]*):(.*)$ ]]; then
      named_verb=${BASH_REMATCH[1]}
      named_key=${BASH_REMATCH[2]}
      named_head=${BASH_REMATCH[3]}
      named_text=${BASH_REMATCH[4]}
      epoch=''
      if [[ $named_head =~ (^|[[:space:]])at=([0-9]+) ]]; then
        epoch=" [at=${BASH_REMATCH[2]}]"
      fi
      line="$named_verb [key=$named_key]$epoch:$named_text"
    fi
    status_line_verb "$line" verb
    case "$verb" in
      needs-decision|needs-action|blocked|"$resolve"|"$held") ;;
      *) continue ;;
    esac
    _fm_decision_key "$line" '' stated || continue
    [ -n "$stated" ] || continue
    trimmed=${line#"${line%%[![:space:]]*}"}
    if [ "$verb" = needs-action ]; then
      trimmed="needs-decision${trimmed#needs-action}"
    fi
    _fm_decision_fold_action "$trimmed" "$resolve" "$held" secondmate
    case "$_FM_FOLD_ACTION" in
      open)
        _fm_status_at_epoch "$line" epoch || epoch=unknown
        printf 'open\t%s\t%s\t%s\n' "$_FM_FOLD_KEY" "$verb" "$epoch"
        ;;
      close) printf 'close\t%s\n' "$_FM_FOLD_KEY" ;;
    esac
  done < <(LC_ALL=C grep -E "^[[:space:]]*(($verbs)([[:space:]]|\\[|:|\$)|${id_pattern}[[:space:]]+($verbs)[[:space:]]+key=)" \
    "$CHANNEL" 2>/dev/null || true)
}

ITEMS=$(emit_events | LC_ALL=C awk -F '\t' -v max="$MAX_ITEMS" '
  $1 == "open" { order[$2] = ++n; row[$2] = $2 "\t" $3 "\t" $4; next }
  $1 == "close" { delete order[$2]; delete row[$2] }
  END {
    count = 0
    for (k in order) keys[++count] = k
    # Oldest opening first: a small insertion sort keeps this portable awk.
    for (i = 2; i <= count; i++) {
      v = keys[i]; j = i - 1
      while (j > 0 && order[keys[j]] > order[v]) { keys[j + 1] = keys[j]; j-- }
      keys[j + 1] = v
    }
    printed = 0
    for (i = 1; i <= count && printed < max; i++) { print row[keys[i]]; printed++ }
    if (count > printed) print "#truncated"
  }
')

TRUNCATED=0
case "$ITEMS" in *'#truncated'*) TRUNCATED=1; ITEMS=$(printf '%s\n' "$ITEMS" | grep -v '^#truncated$') ;; esac
COUNT=0
[ -z "$ITEMS" ] || COUNT=$(printf '%s\n' "$ITEMS" | wc -l | tr -d ' ')
printf 'schema=fm-parent-channel-open-keys.v1\n'
printf 'open=%s\n' "$COUNT"
printf 'truncated=%s\n\n' "$TRUNCATED"
[ -z "$ITEMS" ] || printf '%s\n' "$ITEMS"
