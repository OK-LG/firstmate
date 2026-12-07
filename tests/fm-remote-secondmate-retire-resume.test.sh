#!/usr/bin/env bash
# tests/fm-remote-secondmate-retire-resume.test.sh - regression coverage for
# resumable forced remote secondmate retirement and read-only entry removal.
#
# Covers:
# 1. Forced remote retirement makes read-only directories and files inside the
#    discarded home writable before removal (verified even under uid 0 by
#    checking mode bits before unlink), while never touching read-only targets
#    reached through symlinks outside the home.
# 2. Interrupted forced retirement resumes when .fm-secondmate-home, AGENTS.md,
#    bin/, and config/ are already gone and only state/parent-route/<id>.meta
#    remains (pre-fix interrupted state), finishing remote deletion and all
#    parent-side cleanup (meta, pending replies, outbox, route, remote-reply
#    source, handoff wake state) while preserving sibling Herdr workspaces.
# 3. Interrupted forced retirement resumes when rm was interrupted after
#    deleting .fm-secondmate-home, AGENTS.md, bin/, and state/ (leaving only
#    data/ plus the external retirement-in-progress marker).
# 4. Non-forced retirement keeps refusing incomplete homes in both states and
#    preserves both the remote directory and parent records.
# 5. Foreign, unrecorded, mismatched-id, relocated/copied, non-secondmate,
#    symlinked, and wrong-root paths all refuse even with --force without
#    modifying the target directory.
# 6. An already-absent remote home cleans up a matching lingering marker and
#    completes parent-side retirement.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/remote-herdr-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/remote-herdr-fixture.sh"
# shellcheck source=bin/fm-remote-herdr-identity-lib.sh
. "$ROOT/bin/fm-remote-herdr-identity-lib.sh"
# shellcheck source=bin/fm-remote-retire-lib.sh
. "$ROOT/bin/fm-remote-retire-lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v perl >/dev/null 2>&1 || { echo "skip: perl not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-remote-retire-resume)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
PARENT="$TMP_ROOT/parent"
REMOTE_ROOT="$TMP_ROOT/remote-root"
REMOTE_HOME="$TMP_ROOT/remote-home"
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fake")
HERDR_STATE="$TMP_ROOT/remote-herdr.state"
HERDR_LOG="$TMP_ROOT/remote-herdr.log"
CLAIMS="$TMP_ROOT/claims"
RM_MODE_LOG="$TMP_ROOT/rm-mode.log"
RM_FAIL_ONCE_DIR="$TMP_ROOT/rm-fail-once.flag"
RM_OBSERVE_DIR="$TMP_ROOT/rm-observe.flag"

mkdir -p "$PARENT/data" "$PARENT/state" "$PARENT/config" "$PARENT/projects" "$REMOTE_ROOT" "$CLAIMS"

cleanup() {
  local worker_pid=''
  chmod -R u+rwx "$TMP_ROOT" 2>/dev/null || true
  FM_HOME="$PARENT" FM_PROCEVENT_CLAIM_ROOT="$CLAIMS" \
    "$ROOT/bin/fm-procevent.sh" sweep-home >/dev/null 2>&1 || true
  if [ -f "$TMP_ROOT/remote-jobs/worker.pid" ]; then
    worker_pid=$(cat "$TMP_ROOT/remote-jobs/worker.pid")
    # shellcheck source=bin/fm-remote-job-lib.sh
    . "$ROOT/bin/fm-remote-job-lib.sh"
    fm_remote_job_stop_worker_tree "$worker_pid" || true
  fi
  fm_test_remove_tree "$TMP_ROOT"
}
trap cleanup EXIT

# Materialize the current branch as the remote host's tracked code root.
(
  cd "$ROOT" || exit
  tar --exclude=.git --exclude=.no-mistakes --exclude=data --exclude=state --exclude=config -cf - .
) | (cd "$REMOTE_ROOT" && tar -xf -)

fm_remote_herdr_identity "$REMOTE_ROOT" \
  || fail "could not resolve remote herdr session identity for fixture root"
HERDR_SESSION=$FM_REMOTE_HERDR_SESSION

install_remote_herdr_fixture "$REMOTE_ROOT" "$HERDR_STATE" "$HERDR_LOG" \
  "$TMP_ROOT/herdr-send-fail" "$TMP_ROOT/herdr.sock"

# Ensure session list reports the fixture root's resolved Herdr session too.
if [ "$HERDR_SESSION" != fm-remote ]; then
  perl -i -pe 's/"name":"fm-remote"/"name":"'"$HERDR_SESSION"'"/g' "$REMOTE_ROOT/bin/herdr"
fi

# Install a controllable rm wrapper in REMOTE_ROOT/bin (first on remote worker PATH)
# so we can:
# - verify read-only entries inside the target home were made user-writable before
#   rm ran (non-vacuous even when tests run as uid 0);
# - simulate an interrupted rm that deletes .fm-secondmate-home, AGENTS.md, bin/,
#   and state/ before failing mid-way while leaving data/ behind.
REAL_RM=$(command -v rm)
cat > "$REMOTE_ROOT/bin/rm" <<SH
#!/usr/bin/env bash
set -u
REAL_RM='$REAL_RM'
OBSERVE_FLAG='$RM_OBSERVE_DIR'
MODE_LOG='$RM_MODE_LOG'
FAIL_ONCE_FLAG='$RM_FAIL_ONCE_DIR'
if [ -f "\$OBSERVE_FLAG" ]; then
  target=\$(cat "\$OBSERVE_FLAG")
  for arg in "\$@"; do
    if [ "\$arg" = "\$target" ]; then
      # Record permissions of the read-only fixture entries right when rm runs.
      ro_dir="\$target/data/coverage-worklist-899/vps-issuance-check"
      ro_nested="\$ro_dir/deep"
      ro_file="\$ro_nested/artifact.txt"
      perl -e '
        for my \$p (@ARGV) {
          my @st = lstat(\$p);
          if (@st) { printf "%s %04o\n", \$p, (\$st[2] & 07777); }
          else { printf "%s MISSING\n", \$p; }
        }
      ' "\$ro_dir" "\$ro_nested" "\$ro_file" > "\$MODE_LOG"
    fi
  done
fi
if [ -f "\$FAIL_ONCE_FLAG" ]; then
  target=\$(cat "\$FAIL_ONCE_FLAG")
  for arg in "\$@"; do
    if [ "\$arg" = "\$target" ]; then
      "\$REAL_RM" -f -- "\$FAIL_ONCE_FLAG"
      "\$REAL_RM" -rf -- "\$target/.fm-secondmate-home" "\$target/AGENTS.md" "\$target/bin" "\$target/state"
      printf 'rm: %s/data/leftover: interrupted\n' "\$target" >&2
      exit 124
    fi
  done
fi
exec "\$REAL_RM" "\$@"
SH
chmod +x "$REMOTE_ROOT/bin/rm"

git -C "$REMOTE_ROOT" init -q -b main
git -C "$REMOTE_ROOT" config user.email test@example.com
git -C "$REMOTE_ROOT" config user.name Test
git -C "$REMOTE_ROOT" add .
git -C "$REMOTE_ROOT" commit -qm 'remote fixture root'

# Deterministic fake-ssh forwarding directly to the fixture remote entrypoint.
cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
host=$1
entry=$2
shift 2
[ "$host" = fm-mac ] || exit 91
[ "$entry" = fm-remote-entrypoint.sh ] || exit 92
cd "$FM_FAKE_REMOTE_CWD" || exit 93
exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
SH
chmod +x "$FAKEBIN/fake-ssh"

remote_env() {
  FM_HOME="$PARENT" \
  FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
  FM_PROCEVENT_CLAIM_ROOT="$CLAIMS" \
  FM_SSH_BIN="$FAKEBIN/fake-ssh" \
  FM_FAKE_REMOTE_ENTRYPOINT="$REMOTE_ROOT/bin/fm-remote-entrypoint.sh" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/remote-jobs" \
  FM_FAKE_REMOTE_CWD="$TMP_ROOT" \
  "$@"
}

# Seed one full remote secondmate fixture (both parent records and remote home)
# with an active Herdr pane, a sibling Herdr workspace that must survive, an
# unresolved parent pending-reply, a parent backlog outbox, a remote-reply
# procevent source + cursor, and handoff wake state.
setup_remote_mate() { # <id> <remote-home>
  local id=$1 rhome=$2 create ws tab pane sib_create
  chmod -R u+rwx "$rhome" 2>/dev/null || true
  rm -rf -- "$rhome"
  rm -f -- "$(fm_remote_retire_marker_path "$rhome" 2>/dev/null || true)"
  reset_remote_herdr_fixture "$HERDR_STATE"

  create=$("$REMOTE_ROOT/bin/herdr" workspace create --cwd "$rhome" \
    --label "2ndmate-$id" --no-focus --session "$HERDR_SESSION")
  ws=$(printf '%s' "$create" | jq -r '.result.workspace.workspace_id')
  tab=$(printf '%s' "$create" | jq -r '.result.tab.tab_id')
  pane=$(printf '%s' "$create" | jq -r '.result.root_pane.pane_id')
  [ -n "$ws" ] && [ "$ws" != null ] && [ -n "$tab" ] && [ "$tab" != null ] \
    && [ -n "$pane" ] && [ "$pane" != null ] \
    || fail "herdr fixture failed to create mate workspace"

  sib_create=$("$REMOTE_ROOT/bin/herdr" workspace create --cwd "$REMOTE_ROOT" \
    --label "2ndmate-sibling" --no-focus --session "$HERDR_SESSION")
  SIBLING_WORKSPACE=$(printf '%s' "$sib_create" | jq -r '.result.workspace.workspace_id')
  SIBLING_PANE=$(printf '%s' "$sib_create" | jq -r '.result.root_pane.pane_id')
  [ -n "$SIBLING_WORKSPACE" ] && [ "$SIBLING_WORKSPACE" != null ] \
    || fail "herdr fixture failed to create sibling workspace"

  mkdir -p "$rhome/bin" "$rhome/data/handoff" "$rhome/state/parent-route" "$rhome/config" "$rhome/projects" "$rhome/assets"
  printf 'fixture agents\n' > "$rhome/AGENTS.md"
  printf 'fixture claude\n' > "$rhome/CLAUDE.md"
  printf 'asset\n' > "$rhome/assets/logo.txt"
  printf '%s\n' "$id" > "$rhome/.fm-secondmate-home"
  cat > "$rhome/.fm-secondmate-parent" <<EOF
schema=fm-secondmate-parent.v1
route=remote
parent_host=primary
EOF
  cat > "$rhome/state/parent-route/$id.meta" <<EOF
window=$HERDR_SESSION:$pane
endpoint_task_id=$id
worktree=$rhome
project=$rhome
harness=codex
kind=secondmate
mode=secondmate
yolo=off
backend=herdr
herdr_session=$HERDR_SESSION
herdr_workspace_id=$ws
herdr_tab_id=$tab
herdr_pane_id=$pane
home=$rhome
projects=alpha
spawn_gen=gen-$id-1
EOF

  # Parent records: route, meta, pending reply, outbox, handoff wake, remote-reply source.
  cat > "$PARENT/data/secondmates.md" <<EOF
- $id - remote coverage mate (host: fm-mac; root: $REMOTE_ROOT; home: $rhome; scope: coverage; projects: alpha; added 2026-12-01)
EOF
  cat > "$PARENT/state/$id.meta" <<EOF
window=remote:$id
endpoint_task_id=$id
worktree=$rhome
project=$REMOTE_ROOT
harness=codex
kind=secondmate
mode=secondmate
yolo=off
tasktmp=
model=
effort=
home=$rhome
projects=alpha
remote_host=fm-mac
remote_root=$REMOTE_ROOT
remote_backend=herdr
remote_herdr_session=$HERDR_SESSION
remote_target=$HERDR_SESSION:$pane
spawn_gen=gen-parent-$id-1
EOF
  mkdir -p "$PARENT/data/handoff" "$PARENT/state/pending-replies" \
    "$PARENT/state/procevent" "$PARENT/state/remote-replies"
  printf 'queued item\n' > "$PARENT/data/handoff/$id.outbox.md"
  PENDING_CORR=$(FM_HOME="$PARENT" bash -c '
    . "$1"
    fm_pending_reply_create "$2" "$2/state" "$3" "unresolved test steer"
  ' _ "$ROOT/bin/fm-pending-reply-lib.sh" "$PARENT" "$id") \
    || fail "could not seed unresolved pending reply"
  printf 'confirmed:%s\n' "$PENDING_CORR" > "$PARENT/state/.backlog-handoff-$id.wake-pending"
  printf 'schema=remote-reply.v1\nid=%s\n' "$id" > "$PARENT/state/procevent/remote-reply-$id.source"
  printf 'offset=0\n' > "$PARENT/state/remote-replies/$id.cursor"
  printf 'working: active\n' > "$PARENT/state/$id.status"
}

assert_parent_retired_cleanly() { # <id>
  local id=$1
  assert_absent "$PARENT/state/$id.meta" "parent meta survived retirement of $id"
  assert_absent "$PARENT/state/pending-replies/$PENDING_CORR" "parent pending-reply survived retirement of $id"
  assert_absent "$PARENT/data/handoff/$id.outbox.md" "parent backlog outbox survived retirement of $id"
  assert_absent "$PARENT/state/.backlog-handoff-$id.wake-pending" "parent handoff wake state survived retirement of $id"
  assert_absent "$PARENT/state/procevent/remote-reply-$id.source" "parent remote-reply source survived retirement of $id"
  assert_absent "$PARENT/state/remote-replies/$id.cursor" "parent remote-reply cursor survived retirement of $id"
  assert_no_regex "^- $id " "$PARENT/data/secondmates.md" "parent secondmates route survived retirement of $id"
  jq -e --arg ws "$SIBLING_WORKSPACE" --arg p "$SIBLING_PANE" '
    any(.workspaces[]; .workspace_id == $ws and .label == "2ndmate-sibling")
    and any(.tabs[]; .workspace_id == $ws and .pane_id == $p)
  ' "$HERDR_STATE" >/dev/null \
    || fail "retirement damaged sibling secondmate Herdr workspace"
}

assert_parent_preserved() { # <id>
  local id=$1
  assert_present "$PARENT/state/$id.meta" "refused retirement removed parent meta"
  assert_present "$PARENT/state/pending-replies/$PENDING_CORR" "refused retirement removed parent pending reply"
  assert_present "$PARENT/data/handoff/$id.outbox.md" "refused retirement removed parent outbox"
  assert_grep "- $id " "$PARENT/data/secondmates.md" "refused retirement removed parent route"
}

# --- Test 1: First-run forced remote retirement handles read-only entries and never touches outside symlink targets ---
setup_remote_mate cov "$REMOTE_HOME"
OUTSIDE_RO="$TMP_ROOT/outside-ro"
mkdir -p "$OUTSIDE_RO"
printf 'keep me\n' > "$OUTSIDE_RO/secret.txt"
chmod 0400 "$OUTSIDE_RO/secret.txt"
chmod 0500 "$OUTSIDE_RO"

RO_DIR="$REMOTE_HOME/data/coverage-worklist-899/vps-issuance-check"
mkdir -p "$RO_DIR/deep"
printf 'readonly payload\n' > "$RO_DIR/deep/artifact.txt"
ln -s "$OUTSIDE_RO" "$REMOTE_HOME/data/outside-ro-link"
chmod 0400 "$RO_DIR/deep/artifact.txt"
chmod 0500 "$RO_DIR/deep"
chmod 0500 "$RO_DIR"

printf '%s\n' "$REMOTE_HOME" > "$RM_OBSERVE_DIR"
rm -f "$RM_MODE_LOG"
if ! out=$(remote_env "$ROOT/bin/fm-teardown.sh" cov --force 2>&1); then
  fail "first-run forced remote retirement with read-only entries failed: $out"
fi
rm -f "$RM_OBSERVE_DIR"
assert_absent "$REMOTE_HOME" "first-run forced retirement did not delete remote home with read-only entries"
assert_absent "$(fm_remote_retire_marker_path "$REMOTE_HOME")" "successful forced retirement left retirement marker behind"
assert_parent_retired_cleanly cov
assert_grep "$RO_DIR 0700" "$RM_MODE_LOG" "read-only directory inside discarded home was not made 0700 before rm"
assert_grep "$RO_DIR/deep 0700" "$RM_MODE_LOG" "nested read-only directory was not made 0700 before rm"
assert_grep "$RO_DIR/deep/artifact.txt 0600" "$RM_MODE_LOG" "read-only file inside discarded home was not made writable before rm"
assert_present "$OUTSIDE_RO/secret.txt" "forced retirement deleted target of external symlink"
outside_modes=$(perl -e '
  for my $p (@ARGV) { my @st = lstat($p); printf "%04o ", ($st[2] & 07777); }
' "$OUTSIDE_RO" "$OUTSIDE_RO/secret.txt")
[ "$outside_modes" = "0500 0400 " ] \
  || fail "forced retirement altered permissions of external symlink target: $outside_modes"
chmod 0700 "$OUTSIDE_RO" && chmod 0600 "$OUTSIDE_RO/secret.txt"
pass "first-run forced remote retirement makes read-only entries writable inside the home only and completes cleanly"

# --- Test 2: Pre-fix interrupted state (marker/AGENTS.md/bin/config gone, state/parent-route/<id>.meta remains) ---
setup_remote_mate cov "$REMOTE_HOME"
RO_DIR="$REMOTE_HOME/data/coverage-worklist-899/vps-issuance-check"
mkdir -p "$RO_DIR/deep"
printf 'leftover\n' > "$RO_DIR/deep/artifact.txt"
chmod 0400 "$RO_DIR/deep/artifact.txt"
chmod 0500 "$RO_DIR/deep"
chmod 0500 "$RO_DIR"
# Simulate exact half-deleted mac-coverage state: .fm-secondmate-home,
# .fm-secondmate-parent, AGENTS.md, bin/, config/ gone; assets, CLAUDE.md,
# data, state remain; NO prior retirement-in-progress marker exists.
rm -rf -- "${REMOTE_HOME:?}/.fm-secondmate-home" "${REMOTE_HOME:?}/.fm-secondmate-parent" \
  "${REMOTE_HOME:?}/AGENTS.md" "${REMOTE_HOME:?}/bin" "${REMOTE_HOME:?}/config"

# Non-forced must keep refusing and preserve everything.
if out=$(remote_env "$ROOT/bin/fm-teardown.sh" cov 2>&1); then
  fail "non-forced retirement succeeded on a half-deleted remote home: $out"
fi
assert_present "$REMOTE_HOME/state/parent-route/cov.meta" "non-forced refusal deleted remote state"
assert_present "$RO_DIR/deep/artifact.txt" "non-forced refusal deleted remote data"
assert_parent_preserved cov
pass "non-forced retirement keeps refusing a half-deleted remote home (meta-remaining state)"

# Forced re-run must resume, fix read-only entries, delete the remote home, and finish parent cleanup.
printf '%s\n' "$REMOTE_HOME" > "$RM_OBSERVE_DIR"
rm -f "$RM_MODE_LOG"
if ! out=$(remote_env "$ROOT/bin/fm-teardown.sh" cov --force 2>&1); then
  fail "forced remote retirement did not resume from pre-fix half-deleted home: $out"
fi
rm -f "$RM_OBSERVE_DIR"
assert_contains "$out" "teardown cov complete (remote fm-mac:$REMOTE_HOME)" \
  "resumed forced retirement did not report remote completion"
assert_absent "$REMOTE_HOME" "resumed forced retirement left remote home behind"
assert_absent "$(fm_remote_retire_marker_path "$REMOTE_HOME")" "resumed forced retirement left marker behind"
assert_grep "$RO_DIR 0700" "$RM_MODE_LOG" "resumed forced retirement did not make read-only dir writable"
assert_parent_retired_cleanly cov
pass "interrupted forced retirement resumes from remaining parent-route meta and finishes both remote and parent retirement"

# --- Test 3: Real interrupted rm deletes state/ too; next forced run resumes from external marker ---
setup_remote_mate cov "$REMOTE_HOME"
mkdir -p "$REMOTE_HOME/data/leftover/ro"
printf 'still here\n' > "$REMOTE_HOME/data/leftover/ro/file.txt"
chmod 0400 "$REMOTE_HOME/data/leftover/ro/file.txt"
chmod 0500 "$REMOTE_HOME/data/leftover/ro"
printf '%s\n' "$REMOTE_HOME" > "$RM_FAIL_ONCE_DIR"

if out=$(remote_env "$ROOT/bin/fm-teardown.sh" cov --force 2>&1); then
  fail "simulated interrupted rm unexpectedly succeeded: $out"
fi
MARKER=$(fm_remote_retire_marker_path "$REMOTE_HOME")
assert_present "$MARKER" "interrupted forced retirement did not preserve its retirement-in-progress marker"
assert_absent "$REMOTE_HOME/.fm-secondmate-home" "simulated interrupt did not remove .fm-secondmate-home"
assert_absent "$REMOTE_HOME/state" "simulated interrupt did not remove state/"
assert_present "$REMOTE_HOME/data/leftover/ro/file.txt" "simulated interrupt did not leave data/ behind"
assert_parent_preserved cov

# Non-forced must STILL refuse even when the retirement-in-progress marker exists!
if out=$(remote_env "$ROOT/bin/fm-teardown.sh" cov 2>&1); then
  fail "non-forced retirement resumed via retirement-in-progress marker: $out"
fi
assert_present "$MARKER" "non-forced refusal removed retirement-in-progress marker"
assert_present "$REMOTE_HOME/data/leftover/ro/file.txt" "non-forced refusal removed remaining remote data"
assert_absent "$REMOTE_HOME/state" "non-forced refusal fabricated state/ inside half-deleted home"
assert_parent_preserved cov
pass "non-forced retirement still refuses even when a retirement-in-progress marker exists"

# Forced re-run resumes from the external marker, removes the read-only leftover, clears marker, retires parent.
if ! out=$(remote_env "$ROOT/bin/fm-teardown.sh" cov --force 2>&1); then
  fail "forced retirement failed to resume from retirement-in-progress marker after state/ deletion: $out"
fi
assert_contains "$out" "teardown cov complete (remote fm-mac:$REMOTE_HOME)" \
  "marker-resumed forced retirement did not report remote completion"
assert_absent "$REMOTE_HOME" "marker-resumed forced retirement left remote home behind"
assert_absent "$MARKER" "marker-resumed forced retirement left retirement marker behind"
assert_parent_retired_cleanly cov
pass "interrupted forced retirement resumes from the retirement-in-progress marker even after state/ is deleted"

# --- Test 4: Safety boundaries - foreign, mismatched, relocated, non-secondmate, symlinked, wrong-root all refuse ---
# 4a: Foreign unrecorded directory (must refuse and must NOT create state/ inside it).
FOREIGN="$TMP_ROOT/foreign-dir"
mkdir -p "$FOREIGN/important"
printf 'do not delete\n' > "$FOREIGN/important/data.txt"
setup_remote_mate cov "$REMOTE_HOME"
# Point parent route + meta at FOREIGN (simulating misconfigured route to an unrecorded directory).
cat > "$PARENT/data/secondmates.md" <<EOF
- cov - remote coverage mate (host: fm-mac; root: $REMOTE_ROOT; home: $FOREIGN; scope: coverage; projects: alpha; added 2026-12-01)
EOF
perl -i -pe "s#\Q$REMOTE_HOME\E#$FOREIGN#g" "$PARENT/state/cov.meta"
if out=$(remote_env "$ROOT/bin/fm-teardown.sh" cov --force 2>&1); then
  fail "forced retirement deleted a foreign unrecorded directory: $out"
fi
assert_present "$FOREIGN/important/data.txt" "forced retirement deleted files in foreign directory"
assert_absent "$FOREIGN/state" "refused forced retirement fabricated state/ inside foreign directory"
assert_present "$PARENT/state/cov.meta" "refused foreign retirement removed parent meta"
pass "foreign unrecorded directory refuses even with --force and stays untouched"

# 4b: Half-deleted home belonging to ANOTHER secondmate (other.meta + marker for other).
OTHER_HOME="$TMP_ROOT/other-mate-home"
setup_remote_mate other "$OTHER_HOME"
other_marker=$(fm_remote_retire_marker_write other "$OTHER_HOME" "$REMOTE_ROOT")
rm -rf -- "${OTHER_HOME:?}/.fm-secondmate-home" "${OTHER_HOME:?}/AGENTS.md" "${OTHER_HOME:?}/bin"
cat > "$PARENT/data/secondmates.md" <<EOF
- cov - remote coverage mate (host: fm-mac; root: $REMOTE_ROOT; home: $OTHER_HOME; scope: coverage; projects: alpha; added 2026-12-01)
EOF
cp "$PARENT/state/other.meta" "$PARENT/state/cov.meta"
perl -i -pe 's/other/cov/g' "$PARENT/state/cov.meta"
perl -i -pe "s#\Q$TMP_ROOT/cov-mate-home\E#$OTHER_HOME#g" "$PARENT/state/cov.meta"
if out=$(remote_env "$ROOT/bin/fm-teardown.sh" cov --force 2>&1); then
  fail "forced retirement deleted another secondmate's half-deleted home: $out"
fi
assert_present "$OTHER_HOME/state/parent-route/other.meta" "mismatched-id refusal removed other mate's state"
assert_present "$other_marker" "mismatched-id refusal removed other mate's marker"
rm -f -- "$other_marker"
pass "half-deleted home belonging to a different secondmate id refuses even with --force"

# 4c: Relocated / copied half-deleted home (meta home= points elsewhere).
COPIED_HOME="$TMP_ROOT/copied-home"
setup_remote_mate cov "$REMOTE_HOME"
cp -R "$REMOTE_HOME" "$COPIED_HOME"
rm -rf -- "${COPIED_HOME:?}/.fm-secondmate-home" "${COPIED_HOME:?}/AGENTS.md" "${COPIED_HOME:?}/bin"
if out=$(FM_HOME="$COPIED_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
    "$REMOTE_ROOT/bin/fm-remote-secondmate-control.sh" retire cov --force 2>&1); then
  fail "forced retirement accepted a copied home whose meta home= points elsewhere: $out"
fi
assert_present "$COPIED_HOME/state/parent-route/cov.meta" "relocated-home refusal removed copied directory"
pass "relocated/copied half-deleted home with mismatched meta home= refuses"

# 4d: Non-secondmate record (kind=ship) refuses on both parent and remote.
setup_remote_mate cov "$REMOTE_HOME"
perl -i -pe 's/^kind=secondmate$/kind=ship/' "$PARENT/state/cov.meta"
if out=$(remote_env "$ROOT/bin/fm-teardown.sh" cov --force 2>&1); then
  fail "forced retirement accepted parent kind=ship remote record: $out"
fi
assert_contains "$out" "remote placement metadata is valid only for a secondmate" \
  "parent kind=ship refusal omitted expected diagnostic"
assert_present "$REMOTE_HOME/.fm-secondmate-home" "parent kind=ship refusal touched remote home"

rm -rf -- "${REMOTE_HOME:?}/.fm-secondmate-home" "${REMOTE_HOME:?}/AGENTS.md" "${REMOTE_HOME:?}/bin"
perl -i -pe 's/^kind=secondmate$/kind=ship/' "$REMOTE_HOME/state/parent-route/cov.meta"
if out=$(FM_HOME="$REMOTE_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
    "$REMOTE_ROOT/bin/fm-remote-secondmate-control.sh" retire cov --force 2>&1); then
  fail "remote forced resume accepted remote state/parent-route meta with kind=ship: $out"
fi
assert_present "$REMOTE_HOME/state/parent-route/cov.meta" "remote kind=ship refusal removed home"
pass "non-secondmate records refuse on both parent and remote even with --force"

# 4e: Conflicting .fm-secondmate-home refuses even if a marker exists.
CONFLICT_HOME="$TMP_ROOT/conflict-home"
mkdir -p "$CONFLICT_HOME/data"
printf 'other\n' > "$CONFLICT_HOME/.fm-secondmate-home"
conflict_marker=$(fm_remote_retire_marker_write cov "$CONFLICT_HOME" "$REMOTE_ROOT")
if out=$(FM_HOME="$CONFLICT_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
    "$REMOTE_ROOT/bin/fm-remote-secondmate-control.sh" retire cov --force 2>&1); then
  fail "forced retirement bypassed conflicting .fm-secondmate-home: $out"
fi
assert_present "$CONFLICT_HOME/.fm-secondmate-home" "conflicting-marker refusal removed directory"
rm -f -- "$conflict_marker"

# 4f: Symlinked target home refuses.
SYMLINK_TARGET="$TMP_ROOT/real-dir"
SYMLINK_HOME="$TMP_ROOT/symlink-home"
mkdir -p "$SYMLINK_TARGET"
printf 'keep\n' > "$SYMLINK_TARGET/file.txt"
ln -s "$SYMLINK_TARGET" "$SYMLINK_HOME"
if out=$(FM_HOME="$SYMLINK_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
    "$REMOTE_ROOT/bin/fm-remote-secondmate-control.sh" retire cov --force 2>&1); then
  fail "forced retirement followed symlinked remote home: $out"
fi
assert_present "$SYMLINK_TARGET/file.txt" "symlinked-home refusal removed symlink target"

# 4g: Marker with wrong remote_root refuses.
WRONG_ROOT_HOME="$TMP_ROOT/wrong-root-home"
mkdir -p "$WRONG_ROOT_HOME/data"
printf 'keep\n' > "$WRONG_ROOT_HOME/data/keep.txt"
wrong_root_marker=$(fm_remote_retire_marker_write cov "$WRONG_ROOT_HOME" "$TMP_ROOT/other-code-root")
if out=$(FM_HOME="$WRONG_ROOT_HOME" FM_ROOT_OVERRIDE="$REMOTE_ROOT" \
    "$REMOTE_ROOT/bin/fm-remote-secondmate-control.sh" retire cov --force 2>&1); then
  fail "forced retirement accepted marker belonging to another remote_root: $out"
fi
assert_present "$WRONG_ROOT_HOME/data/keep.txt" "wrong-root marker refusal removed home"
rm -f -- "$wrong_root_marker"
pass "conflicting home marker, symlinked home, and wrong-root marker all refuse"

# --- Test 5: Already-absent remote home cleans up lingering matching marker and retires parent ---
setup_remote_mate cov "$REMOTE_HOME"
lingering_marker=$(fm_remote_retire_marker_write cov "$REMOTE_HOME" "$REMOTE_ROOT")
rm -rf -- "$REMOTE_HOME"
if ! out=$(remote_env "$ROOT/bin/fm-teardown.sh" cov --force 2>&1); then
  fail "forced retirement on already-absent remote home with lingering marker failed: $out"
fi
assert_absent "$lingering_marker" "already-absent retirement did not remove matching lingering marker"
assert_parent_retired_cleanly cov
pass "already-absent remote home cleans up its matching lingering marker and completes parent retirement"

echo "ALL TESTS PASSED"
