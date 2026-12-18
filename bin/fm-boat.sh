#!/usr/bin/env bash
# fm-boat.sh - launch, sync, check and clean up boat task VMs (the boat runtime
# backend; docs/boat-backend.md owns the user-facing contract and
# bin/fm-boat-lib.sh owns the client, the VM layout and the sync).
#
# Usage:
#   fm-boat.sh launch <id> --kind ship|scout --harness claude
#       --project <dir> --base <branch> --brief <launch-brief> --label <msg-name>
#       [--launch-flags <flags>] [--claude-statement <text>] [--claude-perm-flag <flag>]
#     Start one fresh VM for the task and its agent. Prints vm=, worktree=,
#     environment= and account= lines. Every refusal names its exact reason
#     and deletes any VM this call created; nothing ever falls back to a
#     local copy. codex refuses before any VM starts.
#   fm-boat.sh relaunch <id> --harness ... --brief ... --label ... [flags as above]
#     Start a replacement agent in the task's recorded VM, creating its tmux
#     session again when only that is gone. Never deletes the VM.
#   fm-boat.sh sync <id>          one full sync round for one task
#   fm-boat.sh sync-all           one bounded round for every boat task here
#   fm-boat.sh landed <id>        final sync, then the landed-work facts;
#                                 exit 0 only when nothing would be lost
#   fm-boat.sh delete <id> [--discard]
#                                 delete the task's VM after the landed-work
#                                 test (--discard skips it: explicit only)
#   fm-boat.sh sweep [--delete]   list this home's machines that no live task
#                                 record owns; --delete removes those whose
#                                 copies hold no unlanded work
#   fm-boat.sh doctor             check the key, allow-list, allowances,
#                                 environments, active accounts, live count
#                                 and spend
#
# Environment: FM_HOME (required), FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE,
# FM_DATA_OVERRIDE. FM_BOAT_START_WATCH (seconds, default 60) bounds the
# post-launch screen check.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT=${FM_ROOT:-${SCRIPT_DIR%/bin}}
# shellcheck source=bin/fm-boat-lib.sh
. "$SCRIPT_DIR/fm-boat-lib.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"

FM_BOAT_START_WATCH=${FM_BOAT_START_WATCH:-60}

die() { echo "error: $*" >&2; exit 1; }

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

[ -n "${FM_HOME:-}" ] || die "FM_HOME is required"
STATE=$(fm_boat_state_dir)

# Screen lines that mean the agent cannot work on this machine. Matching any
# of them refuses the launch with the matched line.
BOAT_REFUSAL_RE='hit your (usage|weekly) limit|usage limit|account/read failed|workspace routing|Please run /login|[Ii]nvalid API key|[Nn]ot logged in|authentication_error|OAuth token (has )?expired|credit balance is too low'
BOAT_DIALOG_RE='Do you trust the files in this folder|Bypass Permissions mode|Yes, I accept'

# --- launch ------------------------------------------------------------------

L_ID='' L_KIND='' L_HARNESS='' L_PROJECT='' L_BASE='' L_BRIEF='' L_LABEL=''
L_FLAGS='' L_STATEMENT='' L_PERM='--dangerously-skip-permissions'

parse_launch_args() {
  L_ID=${1:-}
  shift || true
  fm_boat_task_id_valid "$L_ID" || die "invalid task id '$L_ID'"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --kind) L_KIND=${2:-}; shift 2 ;;
      --harness) L_HARNESS=${2:-}; shift 2 ;;
      --project) L_PROJECT=${2:-}; shift 2 ;;
      --base) L_BASE=${2:-}; shift 2 ;;
      --brief) L_BRIEF=${2:-}; shift 2 ;;
      --label) L_LABEL=${2:-}; shift 2 ;;
      --launch-flags) L_FLAGS=${2:-}; shift 2 ;;
      --claude-statement) L_STATEMENT=${2:-}; shift 2 ;;
      --claude-perm-flag) L_PERM=${2:-}; shift 2 ;;
      *) die "unknown launch option '$1'" ;;
    esac
  done
  case "$L_HARNESS" in
    claude) ;;
    codex) die "$FM_BOAT_CODEX_REFUSAL" ;;
    *) die "boat launches only claude (got '${L_HARNESS:-none}')" ;;
  esac
  [ -f "$L_BRIEF" ] || die "launch brief '$L_BRIEF' is missing"
  case "$L_LABEL" in ''|*[!0-9a-z-]*) die "invalid launch record name '$L_LABEL'" ;; esac
}

# remote_repo_url: the project's origin as an https GitHub URL; boat VMs reach
# GitHub only through their own token, over https.
remote_repo_url() {  # <project-dir>
  local url path
  url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 1
  case "$url" in
    https://github.com/*) path=${url#https://github.com/} ;;
    git@github.com:*) path=${url#git@github.com:} ;;
    ssh://git@github.com/*) path=${url#ssh://git@github.com/} ;;
    *) return 1 ;;
  esac
  path=${path%.git}
  case "$path" in */*) ;; *) return 1 ;; esac
  case "$path" in *[!A-Za-z0-9._/-]*) return 1 ;; esac
  printf 'https://github.com/%s.git' "$path"
}

# rewrite_brief: the launch brief with this home's paths pointing at the VM
# mirror, prefixed by the boat runtime note.
rewrite_brief() {  # <src> <dest> <repo-path>
  local src=$1 dest=$2 repo=$3 fmh home_real
  fmh=$(fm_boat_remote_fmhome)
  home_real=$(cd "$FM_HOME" 2>/dev/null && pwd -P) || home_real=$FM_HOME
  # shellcheck disable=SC2016 # The backticks are Markdown in the brief.
  {
    printf 'Boat runtime note: you run inside a disposable boat.dev VM created for this task alone.\n'
    printf 'Your task copy is the clone at `%s`; it is the isolated task worktree the instructions below name, and the primary checkout does not exist here.\n' "$repo"
    printf 'Firstmate'"'"'s records for this task are mirrored under `%s` and synced to Firstmate; write status lines, inbox acknowledgements and task material exactly where the instructions say.\n' "$fmh"
    printf 'Run every required check (typecheck, lint, tests) here, in this VM.\n\n'
    sed -e "s#$(printf '%s' "${home_real%/}/" | sed 's/[#.[\*^$]/\\&/g')#$fmh/#g" \
      -e "s#$(printf '%s' "${FM_HOME%/}/" | sed 's/[#.[\*^$]/\\&/g')#$fmh/#g" "$src"
  } > "$dest"
}

claude_hooks_json() {  # <id>
  local busy
  busy="$(fm_boat_remote_fmhome)/state/$1.boat-busy"
  jq -nc --arg f "$busy" '
    def hook($line): [{hooks: [{type: "command", command: ("printf \u0027" + $line + "\\n\u0027 >> \u0027" + $f + "\u0027 2>/dev/null || true")}]}];
    {hooks: {
      UserPromptSubmit: hook("busy user-prompt-submit"),
      Stop: hook("idle stop turn-ended"),
      StopFailure: hook("idle stop-failure"),
      SessionEnd: hook("idle session-end")}}'
}

# launcher_script: the VM-side launcher the pane runs; exec keeps the harness
# as the pane's direct child.
launcher_script() {  # <id> <repo> <record-path>
  local id=$1 repo=$2 record=$3 fmh doorbell
  fmh=$(fm_boat_remote_fmhome)
  printf '#!/usr/bin/env bash\n'
  printf 'export FM_TASK_ID=%s\n' "$(fm_boat_sq "$id")"
  printf 'export FM_TASK_INBOX=%s\n' "$(fm_boat_sq "$fmh/state/$id.inbox")"
  printf 'cd %s || exit 1\n' "$(fm_boat_sq "$repo")"
  doorbell="${FM_OPERATIONAL_DOORBELL_PREFIX}${record}${FM_OPERATIONAL_DOORBELL_SUFFIX}"
  printf 'exec env CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 claude %s --add-dir %s --settings %s' \
    "$L_PERM" "$(fm_boat_sq "$fmh")" "$(fm_boat_sq '{"feedbackDrafts":"off"}')"
  [ -z "$L_STATEMENT" ] || printf ' --append-system-prompt %s' "$(fm_boat_sq "$L_STATEMENT")"
  printf ' %s%s\n' "$L_FLAGS" "$(fm_boat_sq "$doorbell")"
}

# start_agent: place the brief record, hooks and launcher in the VM, then run
# the launcher in the task's tmux session (created when absent).
start_agent() {  # <vm> <repo>
  local vm=$1 repo=$2 fmh tmp record script
  fmh=$(fm_boat_remote_fmhome)
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-boat-launch.XXXXXX") || { FM_BOAT_ERROR="cannot create a temp dir"; return 1; }
  record="$fmh/state/operational-inbox/$L_LABEL.msg"
  rewrite_brief "$L_BRIEF" "$tmp/launch-brief.md" "$repo"
  "$SCRIPT_DIR/fm-operational-input.sh" encode launch-brief < "$tmp/launch-brief.md" > "$tmp/record.msg" \
    || { FM_BOAT_ERROR="could not encode the launch brief"; rm -rf "$tmp"; return 1; }
  launcher_script "$L_ID" "$repo" "$record" > "$tmp/launch.sh"
  if ! fm_boat_put_file "$vm" "$fmh/data/$L_ID/launch-brief.md" "$tmp/launch-brief.md" 600 \
    || ! fm_boat_put_file "$vm" "$record" "$tmp/record.msg" 600 \
    || ! fm_boat_put_file "$vm" "$fmh/state/$L_ID.boat-launch.sh" "$tmp/launch.sh" 700; then
    rm -rf "$tmp"
    return 1
  fi
  claude_hooks_json "$L_ID" > "$tmp/hooks.json"
  fm_boat_put_file "$vm" "$repo/.claude/settings.local.json" "$tmp/hooks.json" 600 || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  # shellcheck disable=SC2016  # Expanded by the VM's shell.
  script='set -e
repo='"$(fm_boat_sq "$repo")"'; t='"$(fm_boat_sq "fm-$L_ID")"'; launch='"$(fm_boat_sq "$fmh/state/$L_ID.boat-launch.sh")"'
grep -qxF ".claude/settings.local.json" "$repo/.git/info/exclude" 2>/dev/null || echo ".claude/settings.local.json" >> "$repo/.git/info/exclude"
mkdir -p "$HOME/.claude"
s="$HOME/.claude/settings.json"; [ -s "$s" ] || echo "{}" > "$s"
jq ".skipDangerousModePermissionPrompt = true" "$s" > "$s.tmp" && mv "$s.tmp" "$s"
c="$HOME/.claude.json"; [ -s "$c" ] || echo "{}" > "$c"
jq --arg p "$repo" ".projects[\$p].hasTrustDialogAccepted = true" "$c" > "$c.tmp" && mv "$c.tmp" "$c"
tmux has-session -t "=$t" 2>/dev/null || tmux new-session -d -s "$t" -x 200 -y 50 -c "$repo"
tmux send-keys -t "=$t:" -l -- "bash $launch"
tmux send-keys -t "=$t:" Enter'
  fm_boat_exec_ok "$vm" "start the agent" "$script" 60
}

# watch_start: read the agent's screen for FM_BOAT_START_WATCH seconds and
# refuse on a usage-limit, login or dialog line, or when the agent exits.
watch_start() {  # <vm>
  local vm=$1 target deadline screen hit state
  target="$vm:fm-$L_ID"
  deadline=$((SECONDS + FM_BOAT_START_WATCH))
  sleep "$FM_BOAT_POLL"
  while :; do
    screen=$(FM_BACKEND_LIB_DIR=$SCRIPT_DIR fm_backend_boat_visible_capture "$target" 2>/dev/null) || screen=''
    hit=$(printf '%s\n' "$screen" | grep -E -m1 "$BOAT_REFUSAL_RE" || true)
    [ -z "$hit" ] || { FM_BOAT_ERROR="the agent cannot work on this machine: $(printf '%s' "$hit" | sed 's/^[[:space:]]*//' | cut -c1-200)"; return 1; }
    hit=$(printf '%s\n' "$screen" | grep -E -m1 "$BOAT_DIALOG_RE" || true)
    [ -z "$hit" ] || { FM_BOAT_ERROR="the agent stopped on a dialog firstmate cannot answer: $(printf '%s' "$hit" | sed 's/^[[:space:]]*//' | cut -c1-200)"; return 1; }
    state=$(fm_backend_boat_agent_state "$target")
    case "$state" in
      dead|missing)
        FM_BOAT_ERROR="the agent exited at start (last screen: $(printf '%s\n' "$screen" | grep -v '^[[:space:]]*$' | tail -3 | tr '\n' ' ' | cut -c1-300))"
        return 1
        ;;
    esac
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep "$FM_BOAT_POLL"
  done
  [ "$state" = alive ] || { FM_BOAT_ERROR="the agent's state reads '$state' after ${FM_BOAT_START_WATCH}s"; return 1; }
}

# vm_tools_and_login: wait for the boat-provided GitHub token and Claude login,
# then require the tools the launch uses.
vm_tools_and_login() {  # <vm>
  local vm=$1 harness=claude deadline login
  # shellcheck disable=SC2016 # Every expansion below runs in the VM.
  login='[ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}${ANTHROPIC_API_KEY:-}" ]'
  deadline=$((SECONDS + FM_BOAT_LOGIN_TIMEOUT))
  while :; do
    # shellcheck disable=SC2016 # Expanded by the VM's shell.
    fm_boat_exec "$vm" 'r=; [ -n "${GH_TOKEN:-}" ] || r="$r no-github-token"; '"$login"' || r="$r no-model-login"; echo "missing=$r"' 30 \
      || return 1
    case "$FM_BOAT_EXEC_OUT" in
      'missing=') break ;;
    esac
    [ "$SECONDS" -lt "$deadline" ] || {
      case "$FM_BOAT_EXEC_OUT" in
        *no-github-token*) FM_BOAT_ERROR="the machine has no boat-provided GitHub token (GH_TOKEN) after ${FM_BOAT_LOGIN_TIMEOUT}s" ;;
        *) FM_BOAT_ERROR="the machine has no boat-provided $harness model login after ${FM_BOAT_LOGIN_TIMEOUT}s" ;;
      esac
      return 1
    }
    sleep "$FM_BOAT_POLL"
  done
  # shellcheck disable=SC2016  # Expanded by the VM's shell.
  fm_boat_exec_ok "$vm" "check the machine's tools" 'm=; for t in tmux git gh jq base64 '"$harness"'; do command -v "$t" >/dev/null 2>&1 || m="$m $t"; done; [ -z "$m" ] || { echo "missing tools:$m"; exit 1; }' 30
}

# guarded_create: count this home's machines and read today's spend, then
# create the task's machine when both are under their allowances. The caller
# holds .boat-create.lock.
guarded_create() {  # <env> <type> <ttl-seconds> <max-live> <stop-usd>
  local count spend
  fm_boat_live_vms || { FM_BOAT_ERROR="could not count this home's boat machines: $FM_BOAT_ERROR"; return 1; }
  count=$(printf '%s' "$FM_BOAT_LIVE" | grep -c . || true)
  [ "$count" -lt "$4" ] || {
    FM_BOAT_ERROR="this home already runs $count boat machines (config/boat max_live=$4); hold this launch until one is cleaned up"
    return 1
  }
  fm_boat_spend_today || { FM_BOAT_ERROR="could not read today's boat spend: $FM_BOAT_ERROR"; return 1; }
  spend=$FM_BOAT_SPEND
  if awk -v s="$spend" -v l="$5" 'BEGIN { exit !(s + 0 >= l + 0) }'; then
    FM_BOAT_ERROR="boat spend today is USD $spend, at or above the stop limit USD $5 (config/boat daily_stop_usd); no new machine starts before 00:00 UTC"
    return 1
  fi
  fm_boat_vm_create "$L_ID" "$1" "$2" "$3"
}

cmd_launch() {
  local env type ttl max_live stop_usd url repo_name repo vm='' gname gemail script
  parse_launch_args "$@"
  case "$L_KIND" in ship|scout) ;; *) die "boat launches ship and scout workers only (got '${L_KIND:-none}')" ;; esac
  [ -d "$L_PROJECT" ] || die "project directory '$L_PROJECT' is missing"
  case "$L_BASE" in ''|-*|*[!A-Za-z0-9._/-]*) die "invalid base branch '$L_BASE'" ;; esac
  url=$(remote_repo_url "$L_PROJECT") || die "project $L_PROJECT has no GitHub origin a boat VM can clone over https"
  repo_name=${url##*/}
  repo_name=${repo_name%.git}
  repo="$(fm_boat_remote_work)/$repo_name"
  env=$(fm_boat_environment_for "$L_KIND" "$L_PROJECT")
  [ -n "$env" ] || die "config/boat names no environment for a $L_KIND of ${L_PROJECT##*/} (environment=, scout_environment=, or a per-project key)"
  type=$(fm_boat_conf_get type large)
  case "$type" in ''|*[!a-z0-9-]*) die "config/boat type '$type' is invalid" ;; esac
  fm_boat_conf_allowance ttl_hours || die "$FM_BOAT_ERROR"
  ttl=$((FM_BOAT_CONF_VALUE * 3600))
  fm_boat_conf_allowance max_live || die "$FM_BOAT_ERROR"
  max_live=$FM_BOAT_CONF_VALUE
  fm_boat_conf_allowance daily_stop_usd || die "$FM_BOAT_ERROR"
  stop_usd=$FM_BOAT_CONF_VALUE
  fm_boat_key_load || die "$FM_BOAT_ERROR"
  fm_boat_accounts_check "$env" "$L_HARNESS" || die "$FM_BOAT_ERROR"
  gname=$(git -C "$L_PROJECT" config user.name 2>/dev/null || true)
  gemail=$(git -C "$L_PROJECT" config user.email 2>/dev/null || true)
  [ -n "$gname" ] && [ -n "$gemail" ] || die "project $L_PROJECT has no git user.name/user.email to commit with in the VM"

  # One home-wide lock spans the live count, the spend read and the create,
  # so concurrent launches never pass max_live together.
  fm_boat_lock .boat-create.lock 120 || die "another boat launch in this home held the machine-create lock for 120s; hold this launch and retry"
  if guarded_create "$env" "$type" "$ttl" "$max_live" "$stop_usd"; then
    fm_boat_unlock .boat-create.lock
  else
    fm_boat_unlock .boat-create.lock
    die "$FM_BOAT_ERROR"
  fi
  vm=$FM_BOAT_NEW_VM
  launch_fail() {
    local reason=$1
    if fm_boat_vm_delete "$vm"; then
      die "$reason (machine $vm deleted)"
    fi
    die "$reason; deleting machine $vm also failed ($FM_BOAT_ERROR) - delete it with: FM_HOME=$FM_HOME $SCRIPT_DIR/fm-boat.sh delete $L_ID --discard"
  }
  fm_boat_vm_wait_ready "$vm" || launch_fail "$FM_BOAT_ERROR"
  vm_tools_and_login "$vm" || launch_fail "$FM_BOAT_ERROR"
  # shellcheck disable=SC2016  # Expanded by the VM's shell.
  script='set -e
F='"$(fm_boat_sq "$(fm_boat_remote_fmhome)")"'; id='"$(fm_boat_sq "$L_ID")"'
( umask 077; mkdir -p "$F/state/$id.inbox/handled" "$F/state/operational-inbox" "$F/data/$id"; : > "$F/state/$id.status"; : > "$F/state/$id.boat-busy" )
mkdir -p '"$(fm_boat_sq "$(fm_boat_remote_work)")"'
gh auth setup-git >/dev/null 2>&1 || true
git config --global user.name '"$(fm_boat_sq "$gname")"'
git config --global user.email '"$(fm_boat_sq "$gemail")"'
git clone --quiet --branch '"$(fm_boat_sq "$L_BASE")"' '"$(fm_boat_sq "$url")"' '"$(fm_boat_sq "$repo")"'
git -C '"$(fm_boat_sq "$repo")"' checkout --quiet --detach'
  fm_boat_exec_ok "$vm" "clone ${url#https://github.com/} at $L_BASE" "$script" 600 || launch_fail "$FM_BOAT_ERROR"
  start_agent "$vm" "$repo" || launch_fail "$FM_BOAT_ERROR"
  watch_start "$vm" || launch_fail "$FM_BOAT_ERROR"
  printf 'vm=%s\nworktree=%s\nenvironment=%s\naccount=%s\n' "$vm" "$(fm_boat_worktree_uri "$vm" "$repo")" "$env" "$FM_BOAT_ACCOUNT"
}

cmd_relaunch() {
  local meta vm repo env
  parse_launch_args "$@"
  meta="$STATE/$L_ID.meta"
  vm=$(fm_boat_meta_get "$meta" boat_vm)
  fm_boat_vm_id_valid "$vm" || die "task $L_ID records no boat machine"
  repo=$(fm_boat_worktree_path "$(fm_boat_meta_get "$meta" worktree)") || die "task $L_ID records no copy path"
  fm_boat_vm_state "$vm" >/dev/null
  case "$FM_BOAT_STATE" in
    gone|stopped|error) die "machine $vm no longer runs, so task $L_ID's copy cannot host a replacement agent; only pushed work survives - spawn a new task instead" ;;
    unreadable) die "machine $vm could not be read: $FM_BOAT_ERROR" ;;
  esac
  env=$(fm_boat_meta_get "$meta" boat_environment)
  fm_boat_accounts_check "${env:?task $L_ID records no boat environment}" "$L_HARNESS" || die "$FM_BOAT_ERROR"
  vm_tools_and_login "$vm" || die "$FM_BOAT_ERROR (machine $vm kept)"
  start_agent "$vm" "$repo" || die "$FM_BOAT_ERROR (machine $vm kept)"
  watch_start "$vm" || die "$FM_BOAT_ERROR (machine $vm kept)"
  printf 'vm=%s\nworktree=%s\nenvironment=%s\naccount=%s\n' "$vm" "$(fm_boat_worktree_uri "$vm" "$repo")" "$env" "$FM_BOAT_ACCOUNT"
}

# --- sync, landed, delete ----------------------------------------------------

boat_task_ids() {
  local m
  for m in "$STATE"/*.meta; do
    [ -f "$m" ] || continue
    [ "$(fm_boat_meta_get "$m" backend)" = boat ] || continue
    m=${m##*/}
    printf '%s\n' "${m%.meta}"
  done
}

cmd_sync() {
  local id=${1:-}
  fm_boat_task_id_valid "$id" || die "invalid task id '$id'"
  fm_boat_sync "$id" full 60 || die "$FM_BOAT_ERROR"
}

# sync-all runs from the watcher every poll: it never waits on a lock another
# sync holds, and one task's failure does not stop the others.
cmd_sync_all() {
  local id rc=0
  for id in $(boat_task_ids); do
    fm_boat_sync "$id" full 0 || {
      case "$FM_BOAT_ERROR" in *"holds its lock"*) continue ;; esac
      echo "warning: boat sync of $id: $FM_BOAT_ERROR" >&2
      rc=1
    }
  done
  return "$rc"
}

cmd_landed() {
  local id=${1:-} meta vm repo facts
  fm_boat_task_id_valid "$id" || die "invalid task id '$id'"
  meta="$STATE/$id.meta"
  vm=$(fm_boat_meta_get "$meta" boat_vm)
  repo=$(fm_boat_worktree_path "$(fm_boat_meta_get "$meta" worktree)") || die "task $id records no boat copy"
  fm_boat_sync "$id" full 60 || die "$FM_BOAT_ERROR"
  fm_boat_work_facts "$vm" "$repo" 1 || die "$FM_BOAT_ERROR"
  facts=$FM_BOAT_FACTS
  printf '%s\n' "$facts"
  fm_boat_facts_landed "$facts" || die "$FM_BOAT_ERROR"
  echo "landed: yes"
}

cmd_delete() {
  local id=${1:-} discard=0 meta vm
  fm_boat_task_id_valid "$id" || die "invalid task id '$id'"
  [ "${2:-}" != --discard ] || discard=1
  meta="$STATE/$id.meta"
  vm=$(fm_boat_meta_get "$meta" boat_vm)
  fm_boat_vm_id_valid "$vm" || die "task $id records no boat machine"
  FM_BACKEND_LIB_DIR=$SCRIPT_DIR FM_BOAT_DISCARD=$discard fm_backend_boat_kill "$vm:fm-$id" "" "fm-$id" || exit 1
  echo "deleted: $vm"
}

# --- sweep and doctor --------------------------------------------------------

# sweep: report every machine this home started that no task record still
# owns. With --delete, a machine is deleted only when every copy under its
# work directory is landed (or it has none); others are kept and named.
cmd_sweep() {
  local delete=0 live vm task state created owner facts dir dirs ok
  [ "${1:-}" != --delete ] || delete=1
  fm_boat_live_vms || die "could not list this home's boat machines: $FM_BOAT_ERROR"
  live=$FM_BOAT_LIVE
  while read -r vm task state created; do
    [ -n "$vm" ] || continue
    owner=''
    if fm_boat_task_id_valid "$task" && [ "$(fm_boat_meta_get "$STATE/$task.meta" boat_vm)" = "$vm" ]; then
      owner=$task
    fi
    if [ -n "$owner" ]; then
      echo "owned: $vm task=$task state=$state created=$created"
      continue
    fi
    echo "orphan: $vm task=$task state=$state created=$created"
    [ "$delete" = 1 ] || continue
    ok=1
    # shellcheck disable=SC2016 # Expanded by the VM's shell.
    if fm_boat_exec "$vm" 'for d in "$HOME"/work/*/; do [ -d "$d/.git" ] && echo "${d%/}"; done; true' 30 \
      && [ "$FM_BOAT_EXEC_RC" = 0 ]; then
      dirs=$FM_BOAT_EXEC_OUT
      for dir in $dirs; do
        if ! fm_boat_work_facts "$vm" "$dir" 1 || ! fm_boat_facts_landed "$FM_BOAT_FACTS"; then
          echo "kept: $vm ($dir: ${FM_BOAT_ERROR:-unreadable})"
          ok=0
          break
        fi
      done
    else
      echo "kept: $vm (its copies could not be read: ${FM_BOAT_ERROR:-the machine does not run})"
      ok=0
    fi
    [ "$ok" = 1 ] || continue
    if fm_boat_vm_delete "$vm"; then echo "deleted: $vm"; else echo "kept: $vm ($FM_BOAT_ERROR)"; fi
  done <<EOF
$live
EOF
}

cmd_doctor() {
  local rc=0 env key
  for key in $FM_BOAT_ALLOWANCES; do
    if fm_boat_conf_allowance "$key"; then echo "ok: config/boat $key=$FM_BOAT_CONF_VALUE"; else echo "FAIL: $FM_BOAT_ERROR"; rc=1; fi
  done
  if fm_boat_key_load; then echo "ok: API key in config/boat.env"; else echo "FAIL: $FM_BOAT_ERROR"; rc=1; fi
  if fm_boat_allowed_accounts >/dev/null; then echo "ok: config/boat-allowed-accounts"; else echo "FAIL: $FM_BOAT_ERROR"; rc=1; fi
  fm_boat_key_load && fm_boat_allowed_accounts >/dev/null || return 1
  for env in $(printf '%s\n' "$(fm_boat_conf_get environment)" "$(fm_boat_conf_get scout_environment)" | sort -u); do
    if fm_boat_accounts_check "$env" claude; then
      echo "ok: $env/claude active account $FM_BOAT_ACCOUNT is allowed"
    else
      echo "refused: $env/claude - $FM_BOAT_ERROR"
    fi
  done
  echo "refused: codex - $FM_BOAT_CODEX_REFUSAL"
  if fm_boat_live_vms; then
    echo "ok: $(printf '%s' "$FM_BOAT_LIVE" | grep -c . || true) machines of this home exist (config/boat max_live=$(fm_boat_conf_get max_live none))"
  else
    echo "FAIL: $FM_BOAT_ERROR"
    rc=1
  fi
  if fm_boat_spend_today; then
    echo "ok: boat spend today USD $FM_BOAT_SPEND (config/boat daily_stop_usd=$(fm_boat_conf_get daily_stop_usd none))"
  else
    echo "FAIL: $FM_BOAT_ERROR"; rc=1
  fi
  return "$rc"
}

# The adapter's screen and state readers, for the post-launch check.
FM_BACKEND_LIB_DIR=$SCRIPT_DIR
# shellcheck source=bin/backends/boat.sh
. "$SCRIPT_DIR/backends/boat.sh"

cmd=${1:-}
shift || true
case "$cmd" in
  launch) cmd_launch "$@" ;;
  relaunch) cmd_relaunch "$@" ;;
  sync) cmd_sync "$@" ;;
  sync-all) cmd_sync_all ;;
  landed) cmd_landed "$@" ;;
  delete) cmd_delete "$@" ;;
  sweep) cmd_sweep "$@" ;;
  doctor) cmd_doctor ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
