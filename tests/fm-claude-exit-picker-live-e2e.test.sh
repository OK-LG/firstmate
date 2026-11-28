#!/usr/bin/env bash
# Opt-in credentialed Claude live guard for the background-task exit picker
# that `fm-control.sh relaunch` answers and its rollback cancels.
# Proves, against the real installed Claude Code: /exit with a background shell
# running opens a screen fm_composer_blocking_dialog recognizes; the cancel key
# fm_composer_exit_dialog_keys names closes it and leaves the agent and its
# shell running; and the stop key it names exits the agent and stops the shell.
# Runs on a private tmux socket and a throwaway directory; Claude keeps its
# existing managed authentication. No fleet session or tmux server is touched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_CLAUDE_EXIT_PICKER_LIVE,FM_CLAUDE_LIVE_E2E claude tmux

# shellcheck source=bin/fm-composer-lib.sh
. "$ROOT/bin/fm-composer-lib.sh"

CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)
SOCKET="fm-exit-picker-live-$$"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-exit-picker-live.XXXXXX")
# A sleep length no other process is likely to use, so its absence is proof.
SLEEP_SECONDS=$((6000 + $$ % 1000))

fail() {
  printf 'not ok - Claude %s: %s\n' "$CLAUDE_VERSION" "$1" >&2
  exit 1
}

cleanup() {
  tmux -L "$SOCKET" kill-server 2>/dev/null || true
  pkill -f "sleep $SLEEP_SECONDS" 2>/dev/null || true
  rm -rf "$LAB"
}
trap cleanup EXIT

lab() { tmux -L "$SOCKET" "$@"; }
screen() { lab capture-pane -p -t lab 2>/dev/null || true; }
agent_running() { [ "$(lab display-message -p -t lab '#{pane_current_command}' 2>/dev/null)" = claude ]; }

wait_for() {  # <seconds> <command...>
  local limit=$1 i=0
  shift
  while [ "$i" -lt $((limit * 2)) ]; do
    "$@" && return 0
    sleep 0.5
    i=$((i + 1))
  done
  return 1
}

picker_shows() { fm_composer_blocking_dialog "$(screen)" >/dev/null; }
picker_gone() { ! picker_shows; }
shell_listed() { screen | grep -Eq '[0-9]+ shells?( still running)?'; }
agent_gone() { ! agent_running; }

open_picker() {
  lab send-keys -t lab -l '/exit'
  sleep 0.5
  lab send-keys -t lab Enter
  wait_for 20 picker_shows || fail "/exit with a background shell did not show a recognized exit picker: $(screen | tail -15)"
}

git -C "$LAB" init -q
lab new-session -d -s lab -x 200 -y 50 -c "$LAB"
lab send-keys -t lab "env -u CLAUDECODE claude --model ${FM_CLAUDE_EXIT_PICKER_MODEL:-haiku}" Enter
wait_for 60 agent_running || fail "claude did not start in the lab pane"
sleep 5
if screen | grep -Fq 'Yes, I trust this folder'; then
  lab send-keys -t lab Down
  sleep 0.5
  lab send-keys -t lab Enter
  sleep 5
fi
lab send-keys -t lab -l "Use the Bash tool with run_in_background set to true to run: sleep $SLEEP_SECONDS. Then reply with only the word started."
sleep 0.5
lab send-keys -t lab Enter
wait_for 120 shell_listed || fail "the background shell never appeared: $(screen | tail -15)"

open_picker
name=$(fm_composer_blocking_dialog "$(screen)")
keys=$(fm_composer_exit_dialog_keys "$name") || fail "the recognized dialog '$name' has no recorded exit keys"
stop_key=${keys%% *}
cancel_key=${keys##* }

lab send-keys -t lab "$cancel_key"
wait_for 10 picker_gone || fail "$cancel_key did not close the exit picker"
agent_running || fail "$cancel_key on the exit picker stopped the agent instead of keeping it"
pgrep -f "sleep $SLEEP_SECONDS" >/dev/null || fail "$cancel_key on the exit picker stopped the background shell"

open_picker
lab send-keys -t lab "$stop_key"
wait_for 20 agent_gone || fail "$stop_key on the exit picker did not exit the agent: $(screen | tail -10)"
wait_for 10 eval "! pgrep -f 'sleep $SLEEP_SECONDS' >/dev/null" \
  || fail "$stop_key on the exit picker left the background shell running"

printf 'ok - Claude %s: the exit picker is recognized, %s cancels it with the agent kept, and %s exits the agent and stops its shell\n' \
  "$CLAUDE_VERSION" "$cancel_key" "$stop_key"
