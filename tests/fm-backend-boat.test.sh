#!/usr/bin/env bash
# tests/fm-backend-boat.test.sh - the boat runtime backend (docs/boat-backend.md)
# against a fake boat.dev API.
#
# The fake is a `curl` on PATH that answers the boat.dev v1 REST paths the
# backend uses from files in a per-case directory, and runs each VM command
# for real on this machine: under `env -i`, in a scratch "VM home" that stands
# in for /home/user, with a private tmux socket directory per machine, the
# boat-provided GH_TOKEN and model login as placeholders, and a VM bin
# directory holding a fake `claude` (a bare composer that logs what it is
# sent) and a fake `gh`. A machine's clone reaches a local bare repository
# through the VM home's own git insteadOf rule, as a boat environment's
# GitHub token reaches GitHub.
#
# Covered: a scout spawn through bin/fm-spawn.sh end to end (fresh machine,
# clone at the base, brief placed, agent started, task record written, the API
# key never sent into the machine); every launch refusal named exactly with no
# machine left behind and no local fallback; the sync of status lines, busy
# events, inbox acknowledgements and the report; a steer through
# bin/fm-send.sh; the agent screen through bin/fm-peek.sh; scout cleanup
# through bin/fm-teardown.sh; the ship landed-work refusal, its push
# recovery, and the explicit discard; the codex refusal and the required
# allowances, each before any machine starts; the sync order that keeps a
# done line behind its report and facts; and the home-wide create lock that
# holds two concurrent launches to max_live.

set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

for tool in tmux jq base64 git ps; do
  command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool not found"; exit 0; }
done
REAL_TMUX=$(command -v tmux)
REAL_BASE64=$(command -v base64)
# The fake machines run real tmux servers, each on its own socket directory.
fm_tmux_isolation_gate

TMP_ROOT=$(fm_test_tmproot fm-backend-boat)
# tmux socket paths must stay short, so every machine's socket directory lives
# under one short root.
SOCK_ROOT=$(mktemp -d /tmp/fmboat.XXXXXX)
# Every tmux call names an existing per-machine socket directory: tmux falls
# back to /tmp when TMUX_TMPDIR is missing, which would reach a real server.
boat_kill_servers() {
  local d
  for d in "$SOCK_ROOT"/*/*/; do
    [ -d "$d" ] || continue
    TMUX_TMPDIR=${d%/} "$REAL_TMUX" kill-server >/dev/null 2>&1 || true
  done
  rm -rf "$SOCK_ROOT"
}
trap 'boat_kill_servers; fm_test_cleanup' EXIT

KEY=fmtestboatkey_0123456789abcdef
CLAUDE_ACCOUNT=ef13311d-0c1e-4a2b-9d3f-000000000001

# --- the fake boat.dev API -----------------------------------------------------

write_fake_curl() {  # <fakebin>
  cat > "$1/curl" <<'SH'
#!/usr/bin/env bash
# Fake boat.dev v1 API: state under $FM_BOAT_FAKE (see the test header).
D=${FM_BOAT_FAKE:?}
method=GET out=/dev/stdout body='' have_body=0 cfg='' url='' confirm=''
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method=$2; shift 2 ;;
    -o) out=$2; shift 2 ;;
    -w|--max-time) shift 2 ;;
    -H) case "$2" in X-Ascii-Confirm-Delete:*) confirm=${2#*: } ;; esac; shift 2 ;;
    -K) cfg=$2; shift 2 ;;
    --data-binary) have_body=1; shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
[ "$have_body" = 0 ] || body=$(cat)
path=${url#"$FM_BOAT_API_BASE"}
p=${path%%\?*}
printf '%s %s\n' "$method" "$path" >> "$D/log"
printf '%s\n' "$body" >> "$D/bodies"
respond() { printf '%s' "$2" > "$out"; printf '%s' "$1"; exit 0; }
grep -qxF "header = \"Authorization: Bearer $(cat "$D/key")\"" "$cfg" 2>/dev/null \
  || respond 401 '{"error":{"code":"unauthorized","message":"bad key"}}'
vm_dir() { printf '%s/vms/%s' "$D" "$1"; }
vm_live() { [ -f "$(vm_dir "$1")/state" ] && [ "$(cat "$(vm_dir "$1")/state")" != deleted ]; }
vm_halt() {
  local dir
  dir="$(cat "$D/sockroot")/$1"
  [ -d "$dir" ] || return 0
  TMUX_TMPDIR=$dir "$(cat "$D/realtmux")" kill-server >/dev/null 2>&1 || true
}
case "$method $p" in
  "GET /environments") respond 200 "$(cat "$D/environments.json")" ;;
  "GET /credential-profiles") respond 200 "$(cat "$D/profiles.json")" ;;
  "GET /credential-profiles/"*/accounts/*)
    f="$D/accounts-${p##*/}.json"
    [ -f "$f" ] && respond 200 "$(cat "$f")"
    respond 404 '{"error":{"code":"not_found"}}' ;;
  "GET /usage") respond 200 "$(cat "$D/usage.json")" ;;
  "GET /sandboxes")
    [ ! -f "$D/list-delay" ] || sleep "$(cat "$D/list-delay")"
    list='[]'
    for v in "$D"/vms/*/; do
      [ -d "$v" ] || continue
      id=$(basename "$v")
      list=$(printf '%s' "$list" | jq -c --arg id "$id" --arg st "$(cat "$v/state")" \
        --argjson l "$(cat "$v/labels.json")" '. + [{id: $id, state: $st, labels: $l, createdAt: "2026-12-18T00:00:00Z"}]')
    done
    respond 200 "{\"sandboxes\":$list}" ;;
  "POST /sandboxes")
    if [ -f "$D/create-fail" ]; then
      read -r code ecode emsg < "$D/create-fail"
      respond "$code" "{\"error\":{\"code\":\"$ecode\",\"message\":\"$emsg\"}}"
    fi
    n=$(( $(find "$D/vms" -mindepth 1 -maxdepth 1 -type d | wc -l) + 1 ))
    id="bx_fake$n"
    mkdir -p "$(vm_dir "$id")" "$(cat "$D/sockroot")/$id"
    printf '%s' "$body" > "$(vm_dir "$id")/request.json"
    printf '%s' "$body" | jq -c '.labels' > "$(vm_dir "$id")/labels.json"
    cat "$D/create-state" 2>/dev/null > "$(vm_dir "$id")/state" || true
    [ -s "$(vm_dir "$id")/state" ] || printf 'ready' > "$(vm_dir "$id")/state"
    respond 201 "{\"sandbox\":{\"id\":\"$id\"}}" ;;
  "POST /sandboxes/"*/commands)
    id=${p#/sandboxes/}; id=${id%%/*}
    vm_live "$id" || respond 404 '{"error":{"code":"not_found"}}'
    [ "$(cat "$(vm_dir "$id")/state")" = ready ] || respond 409 '{"error":{"code":"not_running"}}'
    printf '%s' "$body" | jq -e '.timeoutSeconds | type == "number" and . >= 1 and . <= 600' >/dev/null \
      || respond 400 '{"error":{"code":"invalid_timeout","message":"timeoutSeconds must be an integer between 1 and 600."}}'
    cmd=$(printf '%s' "$body" | jq -r '.command')
    cwd=$(printf '%s' "$body" | jq -r '.cwd')
    vmenv=(HOME="$FM_BOAT_REMOTE_HOME" USER=user LANG=C.UTF-8 TERM=xterm-256color
      PATH="$D/vmbin:/usr/local/bin:/usr/bin:/bin" TMUX_TMPDIR="$(cat "$D/sockroot")/$id" FAKE_D="$D")
    [ -e "$D/no-gh-token" ] || vmenv+=(GH_TOKEN=ghs_fakeboatprovided0000)
    [ -e "$D/no-login" ] || vmenv+=(CLAUDE_CODE_OAUTH_TOKEN=boat-proxy-placeholder)
    ( cd "$cwd" 2>/dev/null || exit 255; exec env -i "${vmenv[@]}" bash -c "$cmd" ) \
      > "$D/.out.$$" 2> "$D/.err.$$" < /dev/null
    rc=$?
    resp=$(jq -nc --argjson rc "$rc" --rawfile o "$D/.out.$$" --rawfile e "$D/.err.$$" \
      '{exitCode: $rc, stdout: $o, stderr: $e}')
    rm -f "$D/.out.$$" "$D/.err.$$"
    respond 200 "$resp" ;;
  "POST /sandboxes/"*/stop)
    id=${p#/sandboxes/}; id=${id%%/*}
    vm_live "$id" || respond 404 '{"error":{"code":"not_found"}}'
    vm_halt "$id"
    printf 'stopped' > "$(vm_dir "$id")/state"
    respond 200 '{}' ;;
  "GET /sandboxes/"*)
    id=${p#/sandboxes/}
    vm_live "$id" || respond 404 '{"error":{"code":"not_found"}}'
    respond 200 "{\"sandbox\":{\"id\":\"$id\",\"state\":\"$(cat "$(vm_dir "$id")/state")\"}}" ;;
  "DELETE /sandboxes/"*)
    id=${p#/sandboxes/}
    vm_live "$id" || respond 404 '{"error":{"code":"not_found"}}'
    [ "$confirm" = "$id" ] || respond 400 '{"error":{"code":"confirm_required"}}'
    vm_halt "$id"
    printf 'deleted' > "$(vm_dir "$id")/state"
    printf '%s\n' "$id" >> "$D/deleted"
    respond 200 '{}' ;;
esac
respond 404 '{"error":{"code":"no_route"}}'
SH
  chmod +x "$1/curl"
}

# The VM's own tools: the real tmux, a base64 that fails to read task material
# while $FAKE_D/pull-fail exists, a fake gh and a fake claude. The fake
# claude follows $FAKE_D/claude-mode: ok (a bare composer that logs every
# submitted line), limit (a usage-limit screen), or exit (exits at once).
write_vm_bin() {  # <dir>
  mkdir -p "$1"
  ln -s "$REAL_TMUX" "$1/tmux"
  cat > "$1/base64" <<SH
#!/bin/bash
case "\${*: -1}" in */fm-home/data/*) [ ! -e "\$FAKE_D/pull-fail" ] || exit 1 ;; esac
exec $REAL_BASE64 "\$@"
SH
  cat > "$1/gh" <<'SH'
#!/bin/bash
case "$1 ${2:-}" in
  "pr list") cat "$FAKE_D/gh-merged" 2>/dev/null ;;
esac
exit 0
SH
  cat > "$1/claude" <<'SH'
#!/bin/bash
D=${FAKE_D:?}
printf '%s\n' "$@" > "$D/claude-argv"
printf '%s\n' "$PWD" > "$D/claude-cwd"
case "$(cat "$D/claude-mode" 2>/dev/null)" in
  exit) echo "claude: cannot start"; exit 1 ;;
  limit) echo "You've hit your usage limit - resets 8pm"; while :; do sleep 1; done ;;
esac
stty -echo -icanon min 1 time 0 2>/dev/null
buf=
printf 'fake claude ready\n\n\342\235\257 '
while IFS= read -r -n1 -d '' c; do
  case "$c" in
    $'\r'|$'\n')
      printf '%s\n' "$buf" >> "$D/claude-input"
      [ "$buf" != /exit ] || exit 0
      buf=; printf '\r\033[K\n\342\235\257 ' ;;
    $'\x1b') printf 'escape\n' >> "$D/claude-keys" ;;
    $'\x7f') buf=${buf%?}; printf '\r\033[K\342\235\257 %s' "$buf" ;;
    *) buf="$buf$c"; printf '%s' "$c" ;;
  esac
done
SH
  chmod +x "$1/base64" "$1/gh" "$1/claude"
}

# boat_case <name>: a fresh home, project, bare origin and fake boat account.
# Sets C (case dir), H (home), P (project), D (fake state), FB (fakebin).
boat_case() {
  local name=$1
  C="$TMP_ROOT/$name"
  H="$C/home"
  P="$C/proj"
  D="$C/fake"
  FB=$(fm_test_make_spawn_fakebin "$C/fb")
  write_fake_curl "$FB"
  fm_test_spawn_home "$H"
  mkdir -p "$D/vms" "$C/vmhome"
  write_vm_bin "$D/vmbin"
  mkdir -p "$SOCK_ROOT/$name"
  printf '%s' "$SOCK_ROOT/$name" > "$D/sockroot"
  printf '%s' "$REAL_TMUX" > "$D/realtmux"
  printf '%s' "$KEY" > "$D/key"
  printf '{"environments":[{"name":"fm-test-env","credentialProfileId":"cp_1"}]}' > "$D/environments.json"
  printf '{"profiles":[{"id":"cp_1","isDefault":true,"owner":{"kind":"personal","aiProxyEnabled":true}}]}' > "$D/profiles.json"
  printf '{"accounts":[{"id":"%s","active":true},{"id":"4bef857e-0c1e-4a2b-9d3f-000000000002","active":false}]}' \
    "$CLAUDE_ACCOUNT" > "$D/accounts-claude-subscription.json"
  printf '{"total":{"dollars":3.25}}' > "$D/usage.json"
  : > "$D/log"
  : > "$D/bodies"
  fm_git_init_commit "$P"
  git clone --quiet --bare "$P" "$C/origin.git"
  git -C "$P" remote add origin https://github.com/fmtest/proj.git
  git -C "$P" config user.name 'Boat Tester'
  git -C "$P" config user.email 'boat@example.invalid'
  # The boat environment's GitHub access, modelled as the VM's own git rule.
  printf '[url "file://%s"]\n\tinsteadOf = https://github.com/fmtest/proj.git\n' "$C/origin.git" > "$C/vmhome/.gitconfig"
  printf 'environment=fm-test-env\ntype=small\nttl_hours=2\nmax_live=2\ndaily_stop_usd=150\n' > "$H/config/boat"
  printf 'chatgpt-subscription:first,claude-subscription:%s\n' "$CLAUDE_ACCOUNT" > "$H/config/boat-allowed-accounts"
  printf 'BOAT_API_KEY=%s\n' "$KEY" > "$H/config/boat.env"
  chmod 600 "$H/config/boat.env"
}

# A code root holding only a quiet guard, so cleanup output stays about the
# task rather than this checkout's own branch.
neutral_root() {
  local root="$TMP_ROOT/neutral-root"
  if [ ! -x "$root/bin/fm-guard.sh" ]; then
    mkdir -p "$root/bin"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$root/bin/fm-guard.sh"
    chmod +x "$root/bin/fm-guard.sh"
  fi
  printf '%s' "$root"
}

# The environment every boat call in a case runs under.
boat_env() {
  env FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" \
    FM_CONFIG_OVERRIDE="$H/config" FM_PROJECTS_OVERRIDE="$H/projects" \
    FM_BOAT_FAKE="$D" FM_BOAT_API_BASE=https://boat.test/api/v1 \
    FM_BOAT_REMOTE_HOME="$C/vmhome" FM_BOAT_POLL=0.2 FM_BOAT_START_WATCH=2 \
    FM_BOAT_LOGIN_TIMEOUT=1 FM_BOAT_READY_TIMEOUT=5 \
    PATH="$FB:$PATH" "$@"
}

# spawn_boat <id> [fm-spawn args...]: sets OUT and RC.
spawn_boat() {
  local id=$1
  shift
  fm_test_spawn_brief "$H" "$id"
  OUT=$(FM_BOAT_FAKE="$D" FM_BOAT_API_BASE=https://boat.test/api/v1 \
    FM_BOAT_REMOTE_HOME="$C/vmhome" FM_BOAT_POLL=0.2 FM_BOAT_START_WATCH=2 \
    FM_BOAT_LOGIN_TIMEOUT=1 FM_BOAT_READY_TIMEOUT=5 \
    fm_test_run_spawn "$H" "$C/vmhome" "$FB" "$id" "$P" --backend boat --harness "${BOAT_HARNESS:-claude}" "$@")
  RC=$?
}

meta_val() { grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2-; }

vm_sh() {  # <script>: run a shell in the fake VM home, as the agent would
  ( cd "$C/vmhome" && env -i HOME="$C/vmhome" PATH="$D/vmbin:/usr/local/bin:/usr/bin:/bin" bash -c "$1" )
}

creates() { grep -c '^POST /sandboxes$' "$D/log" || true; }

assert_no_machine_left() {  # <context>
  local v
  for v in "$D"/vms/*/; do
    [ -d "$v" ] || continue
    [ "$(cat "$v/state")" = deleted ] || fail "$1: machine $(basename "$v") was left $(cat "$v/state")"
  done
}

assert_refused_cleanly() {  # <id> <expected-reason> <context>
  [ "$RC" -ne 0 ] || fail "$3: the spawn should refuse"$'\n'"$OUT"
  assert_contains "$OUT" "$2" "$3: the refusal should name its reason"
  assert_absent "$H/state/$1.meta" "$3: a refused spawn must leave no task record"
  assert_no_machine_left "$3"
  case "$OUT" in *"$KEY"*) fail "$3: the API key was printed" ;; esac
}

# --- tests -------------------------------------------------------------------

test_scout_spawn_starts_fresh_machine() {
  local id=boatscout1 vm meta
  boat_case spawn
  spawn_boat "$id" --scout
  expect_code 0 "$RC" "boat scout spawn should succeed"$'\n'"$OUT"
  meta="$H/state/$id.meta"
  assert_present "$meta" "spawn should write the task record"
  vm=$(meta_val "$meta" boat_vm)
  [ "$vm" = bx_fake1 ] || fail "task record should name the created machine, got '$vm'"
  [ "$(meta_val "$meta" backend)" = boat ] || fail "task record should name backend=boat"
  [ "$(meta_val "$meta" window)" = "$vm:fm-$id" ] || fail "endpoint should be <vm>:fm-<id>"
  [ "$(meta_val "$meta" worktree)" = "boat://$vm$C/vmhome/work/proj" ] || fail "copy path should be the VM clone, got $(meta_val "$meta" worktree)"
  [ "$(meta_val "$meta" boat_account)" = "claude-subscription:$CLAUDE_ACCOUNT" ] || fail "task record should name the active allowed account"
  jq -e '.snapshots == false and .labels["fm-task"] == "'"$id"'" and .environment == "fm-test-env" and .type == "small" and .ttlSeconds == 7200' \
    "$D/vms/$vm/request.json" >/dev/null || fail "machine request should be fresh (no snapshot) and labelled: $(cat "$D/vms/$vm/request.json")"
  [ "$(git -C "$C/vmhome/work/proj" rev-parse HEAD)" = "$(git -C "$P" rev-parse main)" ] || fail "the VM clone should sit at the base"
  [ "$(cat "$D/claude-cwd")" = "$C/vmhome/work/proj" ] || fail "the agent should start in the VM clone"
  assert_contains "$(cat "$D/claude-argv")" "Firstmate operational input waiting" "the agent should start on the launch-brief doorbell"
  assert_present "$C/vmhome/fm-home/data/$id/launch-brief.md" "the launch brief should be placed in the VM"
  assert_contains "$(cat "$C/vmhome/fm-home/data/$id/launch-brief.md")" "$C/vmhome/fm-home/state/$id.inbox" \
    "the brief's steering inbox path should point at the VM mirror"
  assert_not_contains "$(cat "$C/vmhome/fm-home/data/$id/launch-brief.md")" "$H/state" "no home path may stay in the VM brief"
  ! grep -qF "$KEY" "$D/bodies" || fail "the API key must never be sent in a request body"
  ! grep -rqF "$KEY" "$C/vmhome" || fail "the API key must never reach the VM"
  assert_not_contains "$OUT" "$KEY" "the spawn must never print the API key"
  # shellcheck disable=SC2016 # The inner script expands its own positional args.
  [ "$(boat_env bash -c '. "$1/bin/fm-backend.sh"; fm_backend_agent_state boat "$2"' _ "$ROOT" "$vm:fm-$id")" = alive ] \
    || fail "the started agent should read alive"
  pass "fm-spawn --backend boat: scout starts on a fresh labelled machine, clone at base, brief placed, key kept home"
}

test_sync_relays_status_busy_inbox_and_report() {
  local id=boatscout1 line out
  # Continues the spawn case.
  line="done [at=1797000000]: report written to the task data"
  vm_sh "printf '%s\n' '$line' >> fm-home/state/$id.status; printf 'busy user-prompt-submit\n' >> fm-home/state/$id.boat-busy; printf 'one-line report\n' > fm-home/data/$id/report.md"
  boat_env "$ROOT/bin/fm-boat.sh" sync "$id" >/dev/null 2>&1 || fail "sync should succeed"
  assert_contains "$(cat "$H/state/$id.status")" "$line" "the status line should reach the home"
  [ "$(cat "$H/data/$id/report.md")" = "one-line report" ] || fail "the report should reach the home"
  assert_contains "$(cat "$H/state/$id.busy-state" 2>/dev/null)" busy "the busy event should reach the home busy record"
  boat_env "$ROOT/bin/fm-boat.sh" sync "$id" >/dev/null 2>&1 || fail "a second sync should succeed"
  [ "$(grep -cF "$line" "$H/state/$id.status")" = 1 ] || fail "a second sync must not repeat a status line"
  out=$(boat_env FM_CREW_STATE_NO_FORGE=1 "$ROOT/bin/fm-crew-state.sh" "$id" 2>&1)
  assert_not_contains "$out" "worktree gone" "crew state must not read a boat task's remote copy as gone"
  assert_contains "$out" "state: " "crew state should report a boat task"
  pass "fm-boat.sh sync: status lines, busy events and the report reach the home once"
}

test_send_steers_through_the_vm_inbox() {
  local id=boatscout1 out rc msgs
  out=$(boat_env "$ROOT/bin/fm-send.sh" "$id" "please also check the docs" 2>&1)
  rc=$?
  expect_code 0 "$rc" "fm-send to a boat task should succeed"$'\n'"$out"
  msgs=$(ls "$C/vmhome/fm-home/state/$id.inbox/"*.msg 2>/dev/null)
  [ -n "$msgs" ] || fail "the steering message should be pushed into the VM inbox"
  assert_contains "$(cat "$msgs")" "please also check the docs" "the VM inbox message should carry the text"
  assert_contains "$(cat "$D/claude-input")" "Firstmate instruction waiting" "the agent should receive the doorbell"
  vm_sh "mv fm-home/state/$id.inbox/*.msg fm-home/state/$id.inbox/handled/"
  boat_env "$ROOT/bin/fm-boat.sh" sync "$id" >/dev/null 2>&1 || fail "sync after the acknowledgement should succeed"
  ! ls "$H/state/$id.inbox/"*.msg >/dev/null 2>&1 || fail "the VM acknowledgement should move the home message to handled/"
  pass "fm-send: a boat steer lands in the VM inbox, rings the doorbell, and its acknowledgement syncs home"
}

test_peek_shows_the_agent_screen() {
  local id=boatscout1 out
  out=$(boat_env "$ROOT/bin/fm-peek.sh" "$id" 2>&1) || fail "fm-peek should read the boat screen"$'\n'"$out"
  assert_contains "$out" "fake claude ready" "fm-peek should show the agent screen"
  pass "fm-peek: shows the boat agent's screen"
}

agent_state() {  # <target>
  # shellcheck disable=SC2016 # Expanded by the inner bash.
  boat_env bash -c '. "$1/bin/fm-backend.sh"; fm_backend_agent_state boat "$2"' _ "$ROOT" "$1"
}

test_control_interrupt_exit_relaunch() {
  local id=boatscout1 vm out
  vm=$(meta_val "$H/state/$id.meta" boat_vm)
  out=$(boat_env "$ROOT/bin/fm-control.sh" "$id" interrupt 2>&1) || fail "interrupt should succeed"$'\n'"$out"
  [ "$(agent_state "$vm:fm-$id")" = alive ] || fail "the agent should stay alive after an interrupt"
  out=$(boat_env "$ROOT/bin/fm-control.sh" "$id" exit 2>&1) || fail "exit should succeed"$'\n'"$out"
  [ "$(agent_state "$vm:fm-$id")" = dead ] || fail "the agent should read dead after exit, the session kept"
  out=$(boat_env FM_SPAWN_NO_GUARD=1 TMUX=fake,1,0 HOME="$C/user-home" CLAUDE_CONFIG_DIR='' \
    "$ROOT/bin/fm-control.sh" "$id" relaunch --note "continue the task" 2>&1) || fail "relaunch should succeed"$'\n'"$out"
  [ "$(agent_state "$vm:fm-$id")" = alive ] || fail "the relaunched agent should read alive"
  [ "$(meta_val "$H/state/$id.meta" boat_vm)" = "$vm" ] || fail "a relaunch must keep the task's machine"
  [ "$(creates)" = 1 ] || fail "a relaunch must not create another machine"
  pass "fm-control: interrupt, exit and relaunch work on a boat task inside its own machine"
}

test_scout_teardown_pulls_report_then_deletes_machine() {
  local id=boatscout1 out rc
  rm -f "$H/data/$id/report.md"
  # Firstmate's report inventory (the captain-call completion gate).
  printf 'decisions_reviewed=1\ndecision_keys=\n' >> "$H/state/$id.meta"
  out=$(boat_env FM_ROOT_OVERRIDE="$(neutral_root)" "$ROOT/bin/fm-teardown.sh" "$id" 2>&1)
  rc=$?
  expect_code 0 "$rc" "scout cleanup should succeed once the VM report exists"$'\n'"$out"$'\n'"$(tail -12 "$D/log")"
  assert_contains "$(cat "$D/deleted")" bx_fake1 "cleanup should delete the machine"
  assert_absent "$H/state/$id.meta" "cleanup should remove the task record"
  assert_absent "$H/state/$id.boat-sync" "cleanup should remove the sync record"
  pass "fm-teardown: a boat scout's report is synced home before the gate, then the machine is deleted"
}

test_refusals_name_the_reason_and_leave_nothing() {
  local id
  boat_case refuse-account
  printf '{"accounts":[{"id":"%s","active":false},{"id":"9a0b1c2d-0000-4000-8000-00000000dead","active":true}]}' \
    "$CLAUDE_ACCOUNT" > "$D/accounts-claude-subscription.json"
  id=boatref1; spawn_boat "$id" --scout
  assert_refused_cleanly "$id" "is not on config/boat-allowed-accounts" "an active account off the allow-list"
  [ "$(creates)" = 0 ] || fail "no machine may be created for a disallowed account"

  boat_case refuse-proxy
  printf '{"profiles":[{"id":"cp_1","isDefault":true,"owner":{"kind":"personal","aiProxyEnabled":false}}]}' > "$D/profiles.json"
  id=boatref2; spawn_boat "$id" --scout
  assert_refused_cleanly "$id" "proxy is off" "the AI proxy off"
  [ "$(creates)" = 0 ] || fail "no machine may be created with the proxy off"

  boat_case refuse-billing
  printf '402 payment_required No payment method on file\n' > "$D/create-fail"
  id=boatref3; spawn_boat "$id" --scout
  assert_refused_cleanly "$id" "402 payment_required" "a billing refusal"

  boat_case refuse-spend
  printf '{"total":{"dollars":150.00}}' > "$D/usage.json"
  id=boatref4; spawn_boat "$id" --scout
  assert_refused_cleanly "$id" "at or above the stop limit" "the daily spend stop"
  [ "$(creates)" = 0 ] || fail "no machine may start past the spend stop"

  boat_case refuse-token
  touch "$D/no-gh-token"
  id=boatref5; spawn_boat "$id" --scout
  assert_refused_cleanly "$id" "no boat-provided GitHub token" "a machine without a GitHub token"
  [ "$(creates)" = 1 ] || fail "the token refusal happens after the one machine started"

  boat_case refuse-login
  touch "$D/no-login"
  id=boatref6; spawn_boat "$id" --scout
  assert_refused_cleanly "$id" "no boat-provided claude model login" "a machine without a model login"

  boat_case refuse-limit
  printf 'limit' > "$D/claude-mode"
  id=boatref7; spawn_boat "$id" --scout
  assert_refused_cleanly "$id" "hit your usage limit" "a usage-limit screen"

  boat_case refuse-exit
  printf 'exit' > "$D/claude-mode"
  id=boatref8; spawn_boat "$id" --scout
  assert_refused_cleanly "$id" "the agent exited at start" "an agent that exits at once"

  boat_case refuse-mode
  id=boatref9; spawn_boat "$id" --mode no-mistakes --yolo off
  assert_refused_cleanly "$id" "direct-PR" "a no-mistakes ship"
  [ "$(creates)" = 0 ] || fail "no machine may start for a ship mode boat cannot carry"
  pass "boat launch refusals: account, proxy, billing, spend, token, login, usage limit, exit and mode each name their reason and leave no machine or record"
}

test_ship_cleanup_refuses_unpushed_work_then_lands() {
  local id=boatship1 out rc repo
  boat_case ship
  spawn_boat "$id" --mode direct-PR --yolo off
  expect_code 0 "$RC" "boat ship spawn should succeed"$'\n'"$OUT"
  repo="$C/vmhome/work/proj"
  vm_sh "cd '$repo' && git checkout -q -b fm/$id && echo change > change.txt && git add change.txt && git commit -qm change"
  # The worker reports done (its Stop hook marks it idle) before it pushed.
  vm_sh "printf 'done [at=1797000001]: committed fm/$id\\n' >> fm-home/state/$id.status; printf 'idle stop turn-ended\\n' >> fm-home/state/$id.boat-busy"
  boat_env "$ROOT/bin/fm-boat.sh" sync "$id" >/dev/null 2>&1 || fail "sync of the unpushed done should succeed"
  out=$(boat_env FM_CREW_STATE_NO_FORGE=1 "$ROOT/bin/fm-crew-state.sh" "$id" 2>&1)
  assert_contains "$out" "state: blocked" "crew state must not accept a done line whose head is unpushed"
  out=$(boat_env FM_ROOT_OVERRIDE="$(neutral_root)" "$ROOT/bin/fm-teardown.sh" "$id" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "cleanup must refuse a ship whose VM commit is unpushed"$'\n'"$out"
  assert_contains "$out" "is on no remote branch" "the refusal should name the unlanded commit"
  [ "$(cat "$D/vms/bx_fake1/state")" = ready ] || fail "a refused cleanup must keep the machine"
  assert_present "$H/state/$id.meta" "a refused cleanup must keep the task record"
  vm_sh "cd '$repo' && git push -q origin fm/$id"
  # The same done line is accepted once the synced facts show the head pushed.
  boat_env "$ROOT/bin/fm-boat.sh" sync "$id" >/dev/null 2>&1 || fail "sync after the push should succeed"
  out=$(boat_env FM_CREW_STATE_NO_FORGE=1 "$ROOT/bin/fm-crew-state.sh" "$id" 2>&1)
  assert_contains "$out" "state: done" "crew state should accept a pushed boat ship's done line"
  out=$(boat_env FM_ROOT_OVERRIDE="$(neutral_root)" "$ROOT/bin/fm-teardown.sh" "$id" 2>&1)
  rc=$?
  expect_code 0 "$rc" "cleanup should succeed once the branch is pushed"$'\n'"$out"
  assert_contains "$(cat "$D/deleted")" bx_fake1 "cleanup should delete the landed machine"
  pass "boat ship: an unpushed VM commit reads blocked and its cleanup is refused; once pushed the done line is accepted and the machine deleted"
}

test_delete_discard_is_explicit() {
  local id=boatship2 out rc repo
  boat_case discard
  spawn_boat "$id" --mode direct-PR --yolo off
  expect_code 0 "$RC" "boat ship spawn should succeed"$'\n'"$OUT"
  repo="$C/vmhome/work/proj"
  vm_sh "cd '$repo' && echo dirty > dirty.txt"
  out=$(boat_env "$ROOT/bin/fm-boat.sh" delete "$id" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "delete must refuse a dirty copy without --discard"
  assert_contains "$out" "uncommitted or untracked" "the refusal should name the dirty copy"
  out=$(boat_env "$ROOT/bin/fm-boat.sh" delete "$id" --discard 2>&1)
  expect_code 0 "$?" "delete --discard should delete"$'\n'"$out"
  assert_contains "$(cat "$D/deleted")" bx_fake1 "--discard should delete the machine"
  out=$(boat_env "$ROOT/bin/fm-boat.sh" sweep 2>&1)
  assert_not_contains "$out" bx_fake1 "a deleted machine is not listed by the sweep"
  pass "fm-boat.sh delete: refuses unlanded work, deletes only with the explicit --discard"
}

test_sweep_finds_orphans_and_keeps_unlanded() {
  local out
  boat_case sweep
  # Machines this home started whose task records are gone.
  # shellcheck disable=SC2016 # The inner script expands its own positional args.
  boat_env bash -c '. "$1/bin/fm-boat-lib.sh"; fm_boat_vm_create orphan1 fm-test-env small 600' _ "$ROOT" >/dev/null \
    || fail "fake create should work"
  out=$(boat_env "$ROOT/bin/fm-boat.sh" sweep 2>&1)
  assert_contains "$out" "orphan: bx_fake1 task=orphan1" "the sweep should list an orphan"
  [ ! -s "$D/deleted" ] || fail "a plain sweep must delete nothing"
  out=$(boat_env "$ROOT/bin/fm-boat.sh" sweep --delete 2>&1)
  assert_contains "$out" "deleted: bx_fake1" "sweep --delete should delete an orphan holding no copy"
  # shellcheck disable=SC2016 # The inner script expands its own positional args.
  boat_env bash -c '. "$1/bin/fm-boat-lib.sh"; fm_boat_vm_create orphan2 fm-test-env small 600' _ "$ROOT" >/dev/null
  vm_sh "git clone -q https://github.com/fmtest/proj.git work/proj && cd work/proj && echo x > x && git add x && git -c user.name=t -c user.email=t@e.invalid commit -qm x"
  out=$(boat_env "$ROOT/bin/fm-boat.sh" sweep --delete 2>&1)
  assert_contains "$out" "kept: bx_fake2" "an orphan holding an unpushed commit must be kept"
  assert_not_contains "$(cat "$D/deleted")" bx_fake2 "the unlanded machine must not be deleted"
  pass "fm-boat.sh sweep: lists orphaned machines; --delete removes an empty one and keeps one holding unpushed work"
}

CODEX_PROXY_ERROR='account/read failed: workspace backend must use an HTTPS origin without credentials (code -32603)'

test_codex_refuses_before_any_machine() {
  local id=boatcodex1 out rc
  boat_case codex
  BOAT_HARNESS=codex spawn_boat "$id" --scout
  assert_refused_cleanly "$id" "$CODEX_PROXY_ERROR" "a codex spawn"
  [ "$(creates)" = 0 ] || fail "a codex spawn must create no machine"
  fm_test_spawn_brief "$H" "$id"
  out=$(boat_env "$ROOT/bin/fm-boat.sh" launch "$id" --kind scout --harness codex --project "$P" --base main \
    --brief "$H/data/$id/brief.md" --label boat-codex-1 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "fm-boat.sh launch --harness codex must refuse"$'\n'"$out"
  assert_contains "$out" "$CODEX_PROXY_ERROR" "the launcher's codex refusal should carry the proxy error"
  [ "$(creates)" = 0 ] || fail "fm-boat.sh launch --harness codex must create no machine"
  [ ! -s "$D/log" ] || fail "a codex launch must make no boat.dev call: $(cat "$D/log")"
  pass "boat codex: spawn and launcher refuse with the boat AI proxy error before any machine starts"
}

test_allowances_are_required() {
  local id key out
  for key in max_live daily_stop_usd ttl_hours; do
    boat_case "allow-$key"
    grep -v "^$key=" "$H/config/boat" > "$H/config/boat.tmp" && mv "$H/config/boat.tmp" "$H/config/boat"
    id="boatallow${key//_/}"
    spawn_boat "$id" --scout
    assert_refused_cleanly "$id" "config/boat has no $key" "config/boat without $key"
    [ "$(creates)" = 0 ] || fail "no machine may start without $key"
    out=$(boat_env "$ROOT/bin/fm-boat.sh" doctor 2>&1)
    assert_contains "$out" "FAIL: config/boat has no $key" "doctor should report the missing $key"
  done
  boat_case allow-invalid
  printf 'environment=fm-test-env\ntype=small\nttl_hours=2\nmax_live=0\ndaily_stop_usd=-5\n' > "$H/config/boat"
  spawn_boat boatallowbad --scout
  assert_refused_cleanly boatallowbad "config/boat max_live '0' is not a positive whole number" "config/boat with max_live=0"
  [ "$(creates)" = 0 ] || fail "no machine may start with an invalid max_live"
  out=$(boat_env "$ROOT/bin/fm-boat.sh" doctor 2>&1)
  assert_contains "$out" "FAIL: config/boat max_live '0'" "doctor should report the invalid max_live"
  assert_contains "$out" "FAIL: config/boat daily_stop_usd '-5'" "doctor should report the invalid daily_stop_usd"
  pass "boat allowances: a missing or non-positive max_live, daily_stop_usd or ttl_hours refuses by name before any machine, and doctor names it"
}

test_sync_keeps_done_behind_report_and_facts() {
  local id=boatorder1 repo out base
  boat_case order
  spawn_boat "$id" --mode direct-PR --yolo off
  expect_code 0 "$RC" "boat ship spawn should succeed"$'\n'"$OUT"
  repo="$C/vmhome/work/proj"
  base=$(git -C "$repo" rev-parse HEAD)
  boat_env "$ROOT/bin/fm-boat.sh" sync "$id" >/dev/null 2>&1 || fail "the first sync should succeed"
  [ "$(meta_val "$H/state/$id.boat-sync" head)" = "$base" ] || fail "the first sync should record the base head"
  # The worker commits without pushing, writes its report, then claims done;
  # this round's task material read fails.
  vm_sh "cd '$repo' && git checkout -q -b fm/$id && echo change > change.txt && git add change.txt && git commit -qm change"
  vm_sh "printf 'report\n' > fm-home/data/$id/report.md; printf 'done [at=1797000002]: committed fm/$id\n' >> fm-home/state/$id.status; printf 'idle stop turn-ended\n' >> fm-home/state/$id.boat-busy"
  touch "$D/pull-fail"
  boat_env "$ROOT/bin/fm-boat.sh" sync "$id" >/dev/null 2>&1 && fail "a sync whose task material read fails should report the failure"
  assert_not_contains "$(cat "$H/state/$id.status" 2>/dev/null)" "done [at=1797000002]" \
    "a done line must not reach the home before the report and the facts read with it"
  out=$(boat_env FM_CREW_STATE_NO_FORGE=1 "$ROOT/bin/fm-crew-state.sh" "$id" 2>&1)
  assert_not_contains "$out" "state: done" "crew state must not accept a done line against the base head's facts"
  rm -f "$D/pull-fail"
  boat_env "$ROOT/bin/fm-boat.sh" sync "$id" >/dev/null 2>&1 || fail "the sync after the read recovers should succeed"
  [ "$(cat "$H/data/$id/report.md")" = report ] || fail "the report should be home with the done line"
  assert_contains "$(cat "$H/state/$id.status")" "done [at=1797000002]" "the done line should reach the home"
  [ "$(meta_val "$H/state/$id.boat-sync" head)" = "$(git -C "$repo" rev-parse HEAD)" ] || fail "the facts should name the committed head"
  out=$(boat_env FM_CREW_STATE_NO_FORGE=1 "$ROOT/bin/fm-crew-state.sh" "$id" 2>&1)
  assert_contains "$out" "state: blocked" "crew state should judge the done line against its own unpushed head"
  pass "fm-boat.sh sync: a done line reaches the home only with its report and the facts read after it"
}

test_concurrent_launches_hold_to_max_live() {
  local out1 out2 rc1 rc2 n
  boat_case race
  printf 'environment=fm-test-env\ntype=small\nttl_hours=2\nmax_live=1\ndaily_stop_usd=150\n' > "$H/config/boat"
  printf 'Race brief.\n' > "$C/brief.md"
  # Every machine listing takes one second, so both launches count at once
  # unless the create lock orders them.
  printf '1' > "$D/list-delay"
  boat_env "$ROOT/bin/fm-boat.sh" launch boatrace1 --kind scout --harness claude --project "$P" --base main \
    --brief "$C/brief.md" --label boat-race-1 > "$C/out1" 2>&1 &
  local pid1=$!
  boat_env "$ROOT/bin/fm-boat.sh" launch boatrace2 --kind scout --harness claude --project "$P" --base main \
    --brief "$C/brief.md" --label boat-race-2 > "$C/out2" 2>&1 &
  local pid2=$!
  wait "$pid1"; rc1=$?
  wait "$pid2"; rc2=$?
  out1=$(cat "$C/out1"); out2=$(cat "$C/out2")
  n=$(creates)
  [ "$n" = 1 ] || fail "two concurrent launches with max_live=1 must create one machine, created $n"$'\n'"$out1"$'\n'"$out2"
  { [ "$rc1" = 0 ] && [ "$rc2" != 0 ]; } || { [ "$rc1" != 0 ] && [ "$rc2" = 0 ]; } \
    || fail "exactly one concurrent launch should succeed (rc $rc1 and $rc2)"$'\n'"$out1"$'\n'"$out2"
  assert_contains "$out1$out2" "config/boat max_live=1" "the held launch should name max_live"
  assert_absent "$H/state/.boat-create.lock" "the create lock should be released"
  pass "fm-boat.sh launch: the home-wide create lock holds two concurrent launches to max_live"
}

fm_test_run \
  test_scout_spawn_starts_fresh_machine \
  test_sync_relays_status_busy_inbox_and_report \
  test_send_steers_through_the_vm_inbox \
  test_peek_shows_the_agent_screen \
  test_control_interrupt_exit_relaunch \
  test_scout_teardown_pulls_report_then_deletes_machine \
  test_refusals_name_the_reason_and_leave_nothing \
  test_ship_cleanup_refuses_unpushed_work_then_lands \
  test_delete_discard_is_explicit \
  test_sweep_finds_orphans_and_keeps_unlanded \
  test_codex_refuses_before_any_machine \
  test_allowances_are_required \
  test_sync_keeps_done_behind_report_and_facts \
  test_concurrent_launches_hold_to_max_live
