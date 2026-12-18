#!/usr/bin/env bash
# tests/fm-backend-boat-live-e2e.test.sh - the live boat guard and smoke run
# (live-harness-optin family; docs/boat-backend.md).
#
# Starts ONE real boat.dev machine through the real bin/fm-spawn.sh, with a
# scout whose only instruction is to write a one-line report. It then reads the
# report back through the real sync, cleans the task up through
# bin/fm-teardown.sh, and proves the machine gone. It is harness-dependent: the
# launch's screen check reads vendor-rendered text, and liveness reads the
# harness's process name inside the machine.
#
# It spends boat.dev money (a few minutes of one machine) and model quota, so
# it is opt-in:
#   FM_BOAT_LIVE=1 FM_BOAT_LIVE_CONFIG=<home>/config \
#     FM_BOAT_LIVE_PROJECT=<local clone> tests/fm-backend-boat-live-e2e.test.sh
# FM_BOAT_LIVE_CONFIG names a directory holding boat.env, boat-allowed-accounts
# and boat (docs/boat-backend.md "Setup"); FM_BOAT_LIVE_ENV may name the key
# file elsewhere. The key file is copied, mode 600, into this run's own
# temporary home and nowhere else. FM_BOAT_LIVE_PROJECT is a
# local clone whose GitHub origin the configured scout environment can clone.
# FM_BOAT_LIVE_HARNESS picks claude (default) or codex. FM_BOAT_LIVE_WAIT bounds
# the wait for the report in seconds (default 600).
#
# When the allowed account has no model quota, the launch refuses on the
# agent's usage-limit line. The guard then still proves that the refusal left
# no machine, and ends with an explicit skip naming the reason, never a pass.
# Whatever happens, the exit trap deletes this run's own machine if one is
# still recorded. Refresh docs/verification/runtime-backends.md ("Boat") from
# this guard's output.

set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
fm_live_gate opt-in FM_BOAT_LIVE curl jq base64 git

note() { printf '# %s\n' "$1"; }

CFG=${FM_BOAT_LIVE_CONFIG:-}
PROJ=${FM_BOAT_LIVE_PROJECT:-}
HARNESS=${FM_BOAT_LIVE_HARNESS:-claude}
WAIT=${FM_BOAT_LIVE_WAIT:-600}
KEYFILE=${FM_BOAT_LIVE_ENV:-$CFG/boat.env}
for f in boat-allowed-accounts boat; do
  [ -f "$CFG/$f" ] || fail "FM_BOAT_LIVE_CONFIG must name a directory holding $f (got '${CFG:-unset}')"
done
[ -f "$KEYFILE" ] || fail "no boat key file at '$KEYFILE' (FM_BOAT_LIVE_ENV)"
[ -d "$PROJ/.git" ] || [ -f "$PROJ/.git" ] || fail "FM_BOAT_LIVE_PROJECT must name a local git clone (got '${PROJ:-unset}')"

TMP_ROOT=$(fm_test_tmproot fm-boat-live)
H="$TMP_ROOT/home"
fm_test_spawn_home "$H"
cp "$CFG/boat" "$CFG/boat-allowed-accounts" "$H/config/"
install -m 600 "$KEYFILE" "$H/config/boat.env"
FB=$(fm_test_make_spawn_fakebin "$TMP_ROOT/fb")
ID="boatlive$(date +%s)"

home_env() {
  env FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" \
    FM_CONFIG_OVERRIDE="$H/config" FM_PROJECTS_OVERRIDE="$H/projects" FM_ROOT_OVERRIDE='' "$@"
}

# The machine this run created, from its task record or from its label.
own_machine() {
  local vm
  vm=$(grep '^boat_vm=' "$H/state/$ID.meta" 2>/dev/null | tail -1 | cut -d= -f2-)
  if [ -z "$vm" ]; then
    # shellcheck disable=SC2016 # Expanded by the inner bash.
    vm=$(home_env bash -c '. "$1/bin/fm-boat-lib.sh"; fm_boat_live_vms && printf "%s\n" "$FM_BOAT_LIVE"' _ "$ROOT" \
      | awk -v t="$ID" '$2 == t { print $1; exit }')
  fi
  printf '%s' "$vm"
}

machine_state() {  # <vm>
  # shellcheck disable=SC2016 # Expanded by the inner bash.
  home_env bash -c '. "$1/bin/fm-boat-lib.sh"; fm_boat_vm_state "$2"' _ "$ROOT" "$1"
}

live_cleanup() {
  local vm
  vm=$(own_machine)
  if [ -n "$vm" ] && [ "$(machine_state "$vm")" != gone ]; then
    note "exit trap: deleting this run's machine $vm"
    if [ -f "$H/state/$ID.meta" ]; then
      home_env "$ROOT/bin/fm-boat.sh" delete "$ID" --discard >&2 || note "exit trap: delete of $vm FAILED - delete it by hand"
    else
      # shellcheck disable=SC2016 # Expanded by the inner bash.
      home_env bash -c '. "$1/bin/fm-boat-lib.sh"; fm_boat_vm_delete "$2"' _ "$ROOT" "$vm" \
        || note "exit trap: delete of $vm FAILED - delete it by hand"
    fi
  fi
  fm_test_cleanup
}
trap live_cleanup EXIT

mkdir -p "$H/data/$ID"
cat > "$H/data/$ID/brief.md" <<EOF
# Task
## Captain's intent
Live boat smoke run: write exactly one line, \`boat live smoke ok\`, to \`$H/data/$ID/report.md\`, then stop.

## Firstmate spec
Do nothing else: no code change, no branch, no pull request.
EOF

note "harness=$HARNESS project=${PROJ##*/} task=$ID"
START=$SECONDS
OUT=$(home_env HOME="$H/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 TMUX="${TMUX:-fake,1,0}" PATH="$FB:$PATH" \
  "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ" --scout --backend boat --harness "$HARNESS" 2>&1)
RC=$?
printf '%s\n' "$OUT" | sed 's/^/# spawn: /'
if [ "$RC" -ne 0 ]; then
  limit=$(printf '%s\n' "$OUT" | grep -E -m1 'usage limit|weekly limit|hit your' || true)
  vm=$(own_machine)
  [ -z "$vm" ] || [ "$(machine_state "$vm")" = gone ] || fail "the refused launch left machine $vm running"
  if [ -n "$limit" ]; then
    pass "the refused launch named the usage limit and left no machine"
    printf 'skip: live: the allowed %s account has no model quota: %s\n' "$HARNESS" "$(printf '%s' "$limit" | sed 's/^.*refused[^:]*: //' | cut -c1-200)"
    exit 0
  fi
  fail "boat launch of $ID failed (exit $RC)"
fi
VM=$(own_machine)
note "machine $VM started in $((SECONDS - START))s"
# shellcheck disable=SC2016 # Expanded by the inner bash.
VERSION=$(home_env bash -c '. "$1/bin/fm-boat-lib.sh"; fm_boat_exec "$2" "$3 --version" 30 && printf "%s" "$FM_BOAT_EXEC_OUT"' _ "$ROOT" "$VM" "$HARNESS" | head -1)
note "$HARNESS in the machine: ${VERSION:-version-unknown}"
# shellcheck disable=SC2016 # The inner script expands its own positional args.
[ "$(home_env bash -c '. "$1/bin/fm-backend.sh"; fm_backend_agent_state boat "$2"' _ "$ROOT" "$VM:fm-$ID")" = alive ] \
  || fail "$HARNESS ${VERSION:-} in boat machine $VM: the started agent does not read alive"
pass "$HARNESS ${VERSION:-} starts on a fresh boat machine and reads alive"

deadline=$((SECONDS + WAIT))
while [ ! -s "$H/data/$ID/report.md" ]; do
  [ "$SECONDS" -lt "$deadline" ] || {
    home_env "$ROOT/bin/fm-peek.sh" "$ID" 2>&1 | tail -15 | sed 's/^/# screen: /'
    fail "$HARNESS ${VERSION:-}: no report reached the home within ${WAIT}s"
  }
  sleep 10
  home_env "$ROOT/bin/fm-boat.sh" sync "$ID" >/dev/null 2>&1 || note "a sync round failed; retrying"
done
REPORT=$(cat "$H/data/$ID/report.md")
note "report read back after $((SECONDS - START))s: $REPORT"
assert_contains "$REPORT" "boat live smoke ok" "the report should carry the smoke line"
pass "the worker's one-line report reached the home through the sync"

home_env "$ROOT/bin/fm-captain-hold.sh" complete "$ID" --none >/dev/null 2>&1 \
  || printf 'decisions_reviewed=1\ndecision_keys=\n' >> "$H/state/$ID.meta"
TD=$(home_env "$ROOT/bin/fm-teardown.sh" "$ID" 2>&1)
TRC=$?
printf '%s\n' "$TD" | sed 's/^/# cleanup: /'
expect_code 0 "$TRC" "cleanup of the live boat scout"
[ "$(machine_state "$VM")" = gone ] || fail "machine $VM is not gone after cleanup"
note "machine $VM gone; total $((SECONDS - START))s"
pass "cleanup deleted the machine and boat.dev reports it gone"
