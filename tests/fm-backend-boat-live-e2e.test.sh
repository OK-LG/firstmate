#!/usr/bin/env bash
# tests/fm-backend-boat-live-e2e.test.sh - the live boat guard and smoke run
# (live-harness-optin family; docs/boat-backend.md).
#
# Starts ONE real boat.dev machine through the real bin/fm-spawn.sh and drives
# the supervision contract against it:
#   1. the agent starts on a fresh machine and reads alive;
#   2. the worker's status line reaches the home through the real sync;
#   3. a cleanup while the work is unfinished is refused and keeps the machine
#      and the agent (a ship: the landed-work test reads the copy's untracked
#      file; a scout: there is no report yet);
#   4. a steer sent through bin/fm-send.sh lands in the machine's inbox, the
#      worker acts on it, and its acknowledgement syncs home;
#   5. the report the steer asked for reaches the home;
#   6. bin/fm-teardown.sh passes the landed-work test, deletes the machine,
#      and boat.dev reports it gone.
# The worker makes no commit, push or pull request: a ship's copy lands because
# its HEAD stays on the remote base branch. The test is harness-dependent: the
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
# temporary home and nowhere else. FM_BOAT_LIVE_PROJECT is a local clone whose
# GitHub origin the configured environment can clone. FM_BOAT_LIVE_KIND picks
# ship (default) or scout, FM_BOAT_LIVE_HARNESS picks claude (default) or codex,
# and FM_BOAT_LIVE_WAIT bounds each wait for the worker in seconds (default
# 600).
#
# With FM_BOAT_LIVE_HARNESS=codex the launch must refuse before any machine
# starts, naming the boat AI proxy error; the guard proves that no machine
# carries this run's task label, then ends with an explicit skip naming the
# reason, never a pass.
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
KIND=${FM_BOAT_LIVE_KIND:-ship}
WAIT=${FM_BOAT_LIVE_WAIT:-600}
KEYFILE=${FM_BOAT_LIVE_ENV:-$CFG/boat.env}
case "$KIND" in ship|scout) ;; *) fail "FM_BOAT_LIVE_KIND must be ship or scout (got '$KIND')" ;; esac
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
VM=
VERSION=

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

# Cleanup runs against a code root whose fleet guard and project-clone refresh
# are no-ops: the guard would read this test's own branch copy as the primary
# checkout, and neither touches the boat machine under test.
neutral_root() {
  local root="$TMP_ROOT/neutral-root" f
  for f in fm-guard.sh fm-fleet-sync.sh; do
    [ -x "$root/bin/$f" ] && continue
    mkdir -p "$root/bin"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$root/bin/$f"
    chmod +x "$root/bin/$f"
  done
  printf '%s' "$root"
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
Live boat smoke run of the supervision contract.
Make no code change, no commit, no push and no pull request, and append no \`done\` status line.

## Firstmate spec
Do exactly these steps, in this order, and nothing else:
1. Create the untracked file \`boat-smoke-pending.txt\` in the root of your task copy, holding the one line \`pending\`.
2. Append one status line with state \`working\` and the text \`boat live smoke waiting for a steer\`, using the status command in your instructions.
3. Stop and wait. A steering message will arrive through your steering inbox; follow it exactly.

The report path for this task is \`$H/data/$ID/report.md\`.
EOF

TOKEN="steer-$(date +%s)-$$"
STEER="Live smoke steer: delete the file boat-smoke-pending.txt from the root of your task copy, write exactly one line, boat live smoke ok $TOKEN, to the report path named in your instructions, append one status line with state working and the text boat live smoke steer handled, then move this message to handled/ and stop."

sync_once() {
  home_env "$ROOT/bin/fm-boat.sh" sync "$ID" >/dev/null 2>&1 || note "a sync round failed; retrying"
}

screen_dump() {
  home_env "$ROOT/bin/fm-peek.sh" "$ID" 2>&1 | tail -20 | sed 's/^/# screen: /'
}

# wait_until <what> <command...>: sync every 10 seconds until the command
# succeeds, for at most FM_BOAT_LIVE_WAIT seconds.
wait_until() {
  local what=$1 deadline
  shift
  deadline=$((SECONDS + WAIT))
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || {
      screen_dump
      fail "$HARNESS ${VERSION:-}: $what not seen within ${WAIT}s"
    }
    sleep 10
    sync_once
  done
}

status_has() { grep -qF "$1" "$H/state/$ID.status" 2>/dev/null; }
report_has() { grep -qF "$1" "$H/data/$ID/report.md" 2>/dev/null; }
inbox_acknowledged() {
  ! ls "$H/state/$ID.inbox/"*.msg >/dev/null 2>&1 && ls "$H/state/$ID.inbox/handled/"*.msg >/dev/null 2>&1
}
agent_alive() {
  # shellcheck disable=SC2016 # The inner script expands its own positional args.
  [ "$(home_env bash -c '. "$1/bin/fm-backend.sh"; fm_backend_agent_state boat "$2"' _ "$ROOT" "$VM:fm-$ID")" = alive ]
}

if [ "$KIND" = ship ]; then
  KIND_ARGS=(--mode direct-PR --yolo off)
else
  KIND_ARGS=(--scout)
fi
note "kind=$KIND harness=$HARNESS project=${PROJ##*/} task=$ID"
START=$SECONDS
OUT=$(home_env HOME="$H/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 TMUX="${TMUX:-fake,1,0}" PATH="$FB:$PATH" \
  "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ" "${KIND_ARGS[@]}" --backend boat --harness "$HARNESS" 2>&1)
RC=$?
printf '%s\n' "$OUT" | sed 's/^/# spawn: /'
if [ "$HARNESS" = codex ]; then
  [ "$RC" -ne 0 ] || fail "a codex launch on boat must refuse before any machine starts"
  assert_contains "$OUT" "account/read failed: workspace backend must use an HTTPS origin without credentials (code -32603)" \
    "the codex refusal should name the boat AI proxy error"
  # shellcheck disable=SC2016 # Expanded by the inner bash.
  LIVE=$(home_env bash -c '. "$1/bin/fm-boat-lib.sh"; fm_boat_live_vms && printf "%s\n" "$FM_BOAT_LIVE"' _ "$ROOT") \
    || fail "could not list this home's boat machines to prove the codex refusal created none"
  ! printf '%s\n' "$LIVE" | awk -v t="$ID" '$2 == t { found = 1 } END { exit !found }' \
    || fail "the refused codex launch created a machine for $ID"
  note "the codex launch refused with the boat AI proxy error before creating a machine"
  printf 'skip: live: boat does not launch codex: interactive Codex does not start on the boat AI proxy; the launch refused before creating a machine\n'
  exit 0
fi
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
agent_alive || fail "$HARNESS ${VERSION:-} in boat machine $VM: the started agent does not read alive"
pass "$HARNESS ${VERSION:-} starts a $KIND on a fresh boat machine and reads alive"

wait_until "the worker's first status line in the home" status_has "boat live smoke waiting"
note "first status line reached the home after $((SECONDS - START))s"
pass "the worker's status line reached the home through the sync"

TD=$(home_env FM_ROOT_OVERRIDE="$(neutral_root)" "$ROOT/bin/fm-teardown.sh" "$ID" 2>&1)
TRC=$?
printf '%s\n' "$TD" | sed 's/^/# early cleanup: /'
[ "$TRC" -ne 0 ] || fail "cleanup of the unfinished $KIND must refuse"
if [ "$KIND" = ship ]; then
  assert_contains "$TD" "uncommitted or untracked" "the ship refusal should name the copy's untracked file"
else
  assert_contains "$TD" "has no report" "the scout refusal should name the missing report"
fi
[ "$(machine_state "$VM")" != gone ] || fail "a refused cleanup must keep machine $VM"
[ -f "$H/state/$ID.meta" ] || fail "a refused cleanup must keep the task record"
agent_alive || fail "a refused cleanup must leave the agent running"
pass "cleanup of the unfinished $KIND is refused and keeps the machine and the agent"

SEND=$(home_env "$ROOT/bin/fm-send.sh" "$ID" "$STEER" 2>&1)
expect_code 0 "$?" "fm-send to the boat $KIND"$'\n'"$SEND"
note "steer sent after $((SECONDS - START))s"
wait_until "the steer's report line in the home" report_has "boat live smoke ok $TOKEN"
wait_until "the steer's acknowledgement in the home inbox" inbox_acknowledged
wait_until "the worker's second status line in the home" status_has "boat live smoke steer handled"
note "report read back after $((SECONDS - START))s: $(cat "$H/data/$ID/report.md")"
pass "the steer landed in the machine, was acknowledged, and its report reached the home"

if [ "$KIND" = scout ]; then
  home_env "$ROOT/bin/fm-captain-hold.sh" complete "$ID" --none >/dev/null 2>&1 \
    || printf 'decisions_reviewed=1\ndecision_keys=\n' >> "$H/state/$ID.meta"
fi
TD=$(home_env FM_ROOT_OVERRIDE="$(neutral_root)" "$ROOT/bin/fm-teardown.sh" "$ID" 2>&1)
TRC=$?
printf '%s\n' "$TD" | sed 's/^/# cleanup: /'
expect_code 0 "$TRC" "cleanup of the live boat $KIND"
[ "$(machine_state "$VM")" = gone ] || fail "machine $VM is not gone after cleanup"
note "machine $VM gone; total $((SECONDS - START))s"
pass "cleanup passed the landed-work test, deleted the machine, and boat.dev reports it gone"
