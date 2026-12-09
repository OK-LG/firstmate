#!/usr/bin/env bash
# Claude SessionStart `asyncRewake` hook: wake a resumed primary whose
# supervision died with its previous process.
#
# Why it exists: a terminal provider can resume a Claude primary in a NEW
# process with `claude --resume`, the way a restarted Rex server does. The turn
# that was running when the old process died ended without its Stop hook, so
# bin/fm-claude-stop-autoarm.sh never re-armed the watcher, and the resumed
# session then sits idle at its composer: the SessionStart nudge
# (bin/fm-sessionstart-nudge.sh, reached through bin/fm-sessionstart-run.sh)
# only adds context, which no model turn reads until someone types. Work under
# way is then unsupervised for as long as nobody looks.
#
# This hook closes that gap. It is registered in tracked .claude/settings.json
# as a second SessionStart command with `"asyncRewake": true`; exit 2 with
# stderr starts a model turn even while the session is idle (verified on
# Claude Code 2.1.340, docs/verification/supervision.md "Claude resume
# rewake"). That turn runs the session start, and its own turn end lets the
# ordinary Stop auto-arm take over, so this hook never arms anything itself.
#
# It exits 2 only when ALL of these hold, and 0 silently otherwise:
#   - the payload's `source` is `resume` (a fresh start already runs the full
#     digest synchronously; clear and compact keep their process);
#   - Claude delivered the payload: a Cursor payload (fm_hook_payload_is_foreign_host)
#     or a pi-code payload (transcript_path under /.pi/) stands down, because
#     neither host has asyncRewake and both own their own session open;
#   - this is a genuine primary home (the gate-agent and primary-scope owners
#     bin/fm-sessionstart-run.sh uses);
#   - the home needs supervision (fm_supervision_needed);
#   - no live session holds the home lock (fm_session_lock_inspect reads
#     `free` or `stale`). A `held` lock means this process already took the
#     helm (an in-process /resume) or another live session supervises the
#     home, and an unclassifiable lock is never guessed at.
# Fail direction: no payload, no jq, or an unreadable source stays silent; the
# nudge context still asks for the session start at the next turn.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"

PAYLOAD=
[ -t 0 ] || PAYLOAD=$(cat 2>/dev/null || true)
[ -n "$PAYLOAD" ] && command -v jq >/dev/null 2>&1 || exit 0
fm_hook_payload_is_foreign_host "$PAYLOAD" && exit 0
printf '%s' "$PAYLOAD" | jq -e '(.transcript_path // "") | type == "string" and contains("/.pi/")' >/dev/null 2>&1 && exit 0
[ "$(printf '%s' "$PAYLOAD" | jq -r '.source // empty | strings' 2>/dev/null)" = resume ] || exit 0

fm_is_gate_agent "$FM_ROOT" && exit 0
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
fm_supervision_needed "$STATE" || exit 0
fm_session_lock_inspect "$STATE"
case "$FM_LOCK_INSPECT_STATE" in
  free|stale) ;;
  *) exit 0 ;;
esac

banner=
fm_operational_input_encode session-start \
  "This session was resumed in a new process, so the turn that was running ended without its turn-end hook and supervision is not armed while work is under way. Run \`bin/fm-session-start.sh\` now, exactly once, before executing any other instructions, then reconcile the work under way." \
  banner || exit 0
printf '%s\n' "$banner" >&2
exit 2
