#!/usr/bin/env bash
# bin/backends/boat.sh - the boat runtime adapter: a task worker's agent runs in
# a tmux session inside its own fresh boat.dev VM, and every operation reaches
# it through boat's command API (bin/fm-boat-lib.sh owns the client, the VM
# layout and the sync; docs/boat-backend.md owns the user-facing contract).
# Sourced only through bin/fm-backend.sh's fm_backend_source in normal
# operation; the unit tests source it directly.
#
# Target string shape: "<sandbox id>:fm-<task id>" - the VM and the tmux
# session in it. Operations that receive an expected label refuse a target
# whose session is not that label, so a recorded address never steers input
# into another task's agent.
#
# Each operation is one or a few VM commands (one HTTPS round trip each):
#   - capture and visible capture read `tmux capture-pane` in the VM;
#   - the composer verdict reads the styled visible pane and the cursor row in
#     one command and feeds the shared classifier (bin/fm-composer-lib.sh);
#   - submit pushes unsent steering messages into the VM first (so a doorbell
#     never names a message the VM lacks), types the text once with
#     `send-keys -l`, then runs the shared Enter retry loop;
#   - agent state reads the VM state from boat, then the pane's process tree,
#     classified by bin/fm-agent-process-lib.sh;
#   - kill deletes the VM after proving the task copy holds no unlanded work,
#     unless FM_BOAT_DISCARD=1 records an explicit discard (bin/fm-teardown.sh
#     --force); then it proves the VM gone.
# There is no event push; supervision polls, and the watcher's per-poll sync
# (bin/fm-boat.sh sync-all) carries status, busy and report records home.

# shellcheck source=bin/fm-composer-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-composer-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-agent-process-lib.sh"
# shellcheck source=bin/fm-boat-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-boat-lib.sh"

# The harnesses this adapter launches and classifies. Codex refuses before any
# machine starts (FM_BOAT_CODEX_REFUSAL in bin/fm-boat-lib.sh).
FM_BACKEND_BOAT_HARNESSES='claude'

# fm_backend_boat_target_ready: parse <target> and check the expected label.
fm_backend_boat_target_ready() {  # <target> [expected-label]
  fm_boat_parse_target "$1" || return 1
  [ -z "${2:-}" ] || [ "$2" = "$FM_BOAT_SESSION" ]
}

# fm_backend_boat_tmux_script: a VM script prefix that fails with exit 4 when
# the task's tmux session is absent, then runs <body> with $t naming it.
fm_backend_boat_tmux_script() {  # <body>
  # shellcheck disable=SC2016 # Expanded by the VM's shell.
  printf 't=%s\ntmux has-session -t "=$t" 2>/dev/null || exit 4\n%s' \
    "$(fm_boat_sq "$FM_BOAT_SESSION")" "$1"
}

fm_backend_boat_run() {  # <body> -> stdout of the VM command
  fm_boat_exec "$FM_BOAT_VM" "$(fm_backend_boat_tmux_script "$1")" 30 || return 1
  [ "$FM_BOAT_EXEC_RC" = 0 ] || return 1
  printf '%s' "$FM_BOAT_EXEC_OUT"
}

fm_backend_boat_capture() {  # <target> <lines> [expected-label]
  local lines=${2:-200}
  fm_backend_boat_target_ready "$1" "${3:-}" || return 1
  case "$lines" in ''|*[!0-9]*) lines=200 ;; esac
  # shellcheck disable=SC2016  # Expanded by the VM's shell.
  fm_backend_boat_run 'tmux capture-pane -p -t "=$t:" -S -'"$lines"
}

fm_backend_boat_visible_capture() {  # <target> [expected-label]
  fm_backend_boat_target_ready "$1" "${2:-}" || return 1
  # shellcheck disable=SC2016  # Expanded by the VM's shell.
  fm_backend_boat_run 'tmux capture-pane -p -t "=$t:"'
}

# fm_backend_boat_normalize_key: firstmate's key vocabulary onto tmux keys.
fm_backend_boat_normalize_key() {  # <key>
  case "$1" in
    Enter|enter|C-m) printf 'Enter' ;;
    Escape|escape|Esc|esc) printf 'Escape' ;;
    C-c|c-c|ctrl+c|Ctrl+c|Ctrl+C|ctrl-c) printf 'C-c' ;;
    C-u|c-u|ctrl+u|Ctrl+u|Ctrl+U|ctrl-u) printf 'C-u' ;;
    Up|Down|Tab|BSpace) printf '%s' "$1" ;;
    *) return 1 ;;
  esac
}

fm_backend_boat_send_key() {  # <target> <key> [expected-label]
  local key
  fm_backend_boat_target_ready "$1" "${3:-}" || return 1
  key=$(fm_backend_boat_normalize_key "$2") || {
    echo "error: boat sends only Enter, Escape, C-c, C-u, Up, Down, Tab and BSpace (got '$2')" >&2
    return 1
  }
  # shellcheck disable=SC2016  # Expanded by the VM's shell.
  fm_backend_boat_run 'tmux send-keys -t "=$t:" '"$key" >/dev/null
}

fm_backend_boat_composer_caps() {
  printf 'styled=1\ncursor=1\nidentity=0\nrows=0\n'
}

# fm_backend_boat_composer_read: the cursor row on the first line, then the
# styled visible pane - one VM command, so both describe the same instant.
fm_backend_boat_composer_read() {  # <target> [expected-label]
  fm_backend_boat_target_ready "$1" "${2:-}" || return 1
  # shellcheck disable=SC2016  # Expanded by the VM's shell.
  fm_backend_boat_run 'tmux display-message -p -t "=$t:" "#{cursor_y}"
tmux capture-pane -e -p -t "=$t:" -S 0 -E -'
}

fm_backend_boat_composer_state() {  # <target> [expected-label] -> empty|pending|pending-unproven|unknown
  local out cy pane verdict
  out=$(fm_backend_boat_composer_read "$1" "${2:-}") || { printf 'unknown'; return 0; }
  cy=${out%%$'\n'*}
  case "$cy" in ''|*[!0-9]*) printf 'unknown'; return 0 ;; esac
  pane=${out#*$'\n'}
  [ "$pane" != "$out" ] || pane=''
  verdict=$(fm_composer_classify_screen "$(fm_backend_boat_composer_caps)" "$pane" "$cy")
  [ "$verdict" != need-identity ] || verdict=unknown
  printf '%s' "$verdict"
}

fm_backend_boat_composer_content() {  # <target> [expected-label]
  local out
  out=$(fm_backend_boat_composer_read "$1" "${2:-}") || return 1
  fm_composer_extract_selected_content "$(fm_backend_boat_composer_caps)" "${out#*$'\n'}"
}

# fm_backend_boat_send_text_submit: push unsent steering messages, type the
# text once, then submit through the shared Enter retry loop. Echoes the
# proof-carrying submit vocabulary (empty is the only confirmed delivery).
fm_backend_boat_send_text_submit() {  # <target> <text> <retries> <enter-sleep> <settle> [expected-label]
  local target=$1 text=$2 retries=$3 sleep_s=$4 settle=$5 expected=${6:-}
  case "$retries" in ''|*[!0-9]*) retries=3 ;; esac
  case "$sleep_s" in ''|*[!0-9.]*) sleep_s=0.4 ;; esac
  case "$settle" in ''|*[!0-9.]*) settle=0.3 ;; esac
  fm_backend_boat_target_ready "$target" "$expected" || { printf 'send-failed'; return 0; }
  if [ -d "$(fm_boat_state_dir)/$FM_BOAT_TASK.inbox" ] \
    && ! fm_boat_sync "$FM_BOAT_TASK" push 30; then
    echo "error: boat could not deliver $FM_BOAT_TASK's steering messages into its VM: $FM_BOAT_ERROR" >&2
    printf 'send-failed'
    return 0
  fi
  # shellcheck disable=SC2016  # Expanded by the VM's shell.
  fm_backend_boat_run 'tmux send-keys -t "=$t:" -l -- '"$(fm_boat_sq "$text")" >/dev/null || {
    printf 'send-failed'
    return 0
  }
  [ "$settle" = 0 ] || sleep "$settle"
  fm_composer_submit_retry_core fm_backend_boat_send_key fm_backend_boat_composer_state \
    "$target" "$retries" "$sleep_s" "$expected"
}

# The busy verdict comes from the semantic record the sync keeps current
# (bin/fm-busy-lib.sh); boat itself has no native turn state.
fm_backend_boat_busy_state() {  # <target>
  printf 'unknown'
}

# fm_backend_boat_proc_read: one VM command printing `pane <command>` and one
# `proc <comm> <args>` line per process under the pane, or `nosession`.
fm_backend_boat_proc_read() {  # (uses FM_BOAT_VM/FM_BOAT_SESSION)
  # shellcheck disable=SC2016  # Expanded by the VM's shell.
  fm_boat_exec "$FM_BOAT_VM" 't='"$(fm_boat_sq "$FM_BOAT_SESSION")"'
tmux has-session -t "=$t" 2>/dev/null || { echo nosession; exit 0; }
p=$(tmux display-message -p -t "=$t:" "#{pane_pid}") || exit 5
echo "pane $(tmux display-message -p -t "=$t:" "#{pane_current_command}")"
ps -e -o pid=,ppid=,comm=,args= | awk -v root="$p" '"'"'
  { pid[NR] = $1; ppid[NR] = $2; line[NR] = $0 }
  END {
    keep[root] = 1
    for (pass = 0; pass < 8; pass++)
      for (i = 1; i <= NR; i++) if (ppid[i] in keep) keep[pid[i]] = 1
    for (i = 1; i <= NR; i++) if ((pid[i] in keep) && pid[i] != root) {
      $0 = line[i]; c = $3; $1 = ""; $2 = ""; $3 = ""; sub(/^ +/, "")
      print "proc " c " " $0
    }
  }'"'"' | head -50' 30
}

# fm_backend_boat_agent_state: recovery-grade state (vocabulary owned by
# bin/fm-backend.sh's fm_backend_agent_state). A VM boat reports gone (404 or
# deleted), stopped or failed is `missing`: no agent runs in it and none can
# be adopted there. A VM whose tmux session is gone is `missing`; a pane with
# a harness process under it is `alive`; a pane holding only its shell is
# `dead`. Every failed read is `unreadable`, never death.
fm_backend_boat_agent_state() {  # <target>
  local vm_state line kind comm args name pane_cmd='' agent=0
  fm_boat_parse_target "${1:-}" || { printf 'unreadable'; return 0; }
  fm_boat_vm_state "$FM_BOAT_VM" >/dev/null
  vm_state=$FM_BOAT_STATE
  case "$vm_state" in
    gone|stopped|error) printf 'missing'; return 0 ;;
    unreadable) printf 'unreadable'; return 0 ;;
  esac
  fm_backend_boat_proc_read || { printf 'unreadable'; return 0; }
  [ "$FM_BOAT_EXEC_RC" = 0 ] || { printf 'unreadable'; return 0; }
  while IFS= read -r line; do
    kind=${line%% *}
    case "$kind" in
      nosession) printf 'missing'; return 0 ;;
      pane) pane_cmd=${line#pane } ;;
      proc)
        line=${line#proc }
        comm=${line%% *}
        args=${line#* }
        name=${args%% *}
        [ "$(fm_agent_process_classify "$comm" "$name" "$args")" != agent ] || agent=1
        # A harness shipped as a script runs under its interpreter; its
        # identity is then the script path, argv[1].
        case "${name##*/}" in
          node|bun|deno)
            name=${args#* }
            name=${name%% *}
            [ "$(fm_agent_process_classify "$name" "$name" "$args")" != agent ] || agent=1
            ;;
        esac
        ;;
    esac
  done <<EOF
$FM_BOAT_EXEC_OUT
EOF
  [ -n "$pane_cmd" ] || { printf 'unreadable'; return 0; }
  [ "$agent" = 0 ] || { printf 'alive'; return 0; }
  [ "$(fm_agent_process_classify "$pane_cmd" "$pane_cmd" "$pane_cmd")" != agent ] || { printf 'alive'; return 0; }
  [ "$(fm_agent_process_classify "$pane_cmd" "$pane_cmd" "")" != shell ] || { printf 'dead'; return 0; }
  printf 'ambiguous'
}

fm_backend_boat_target_exists() {  # <target> [expected-label]
  fm_backend_boat_target_ready "$1" "${2:-}" || return 1
  case "$(fm_backend_boat_agent_state "$1")" in
    alive|dead|ambiguous) return 0 ;;
  esac
  return 1
}

# fm_backend_boat_kill: delete the task's VM. Gone already is a silent
# success. Unless FM_BOAT_DISCARD=1, a ship's copy must first prove it holds
# no unlanded work (bin/fm-boat-lib.sh's fm_boat_facts_landed after a fetch);
# an unreadable copy - a stopped VM included - refuses, so a VM is never
# deleted on a guess. A scout's copy is declared scratch: its report is the
# deliverable, and bin/fm-teardown.sh's scout gate proves that first.
fm_backend_boat_kill() {  # <target> [unused] [expected-label]
  local target=$1 expected=${3:-} meta repo facts
  fm_backend_boat_target_ready "$target" "$expected" || {
    echo "error: boat target '$target' is malformed or not this task's" >&2
    return 1
  }
  fm_boat_vm_state "$FM_BOAT_VM" >/dev/null
  case "$FM_BOAT_STATE" in
    gone) return 0 ;;
    unreadable)
      echo "error: boat machine $FM_BOAT_VM could not be read ($FM_BOAT_ERROR), so it was not deleted" >&2
      return 1
      ;;
  esac
  if [ "${FM_BOAT_DISCARD:-0}" != 1 ]; then
    meta="$(fm_boat_state_dir)/$FM_BOAT_TASK.meta"
    repo=$(fm_boat_worktree_path "$(fm_boat_meta_get "$meta" worktree)") || {
      echo "error: task $FM_BOAT_TASK records no copy path in machine $FM_BOAT_VM; refusing to delete it" >&2
      return 1
    }
    if [ "$(fm_boat_meta_get "$meta" kind)" != scout ]; then
      if ! fm_boat_work_facts "$FM_BOAT_VM" "$repo" 1; then
        echo "error: the task copy in machine $FM_BOAT_VM could not be read ($FM_BOAT_ERROR); refusing to delete it" >&2
        return 1
      fi
      facts=$FM_BOAT_FACTS
      fm_boat_facts_landed "$facts" || {
        echo "error: machine $FM_BOAT_VM holds unlanded work ($FM_BOAT_ERROR); refusing to delete it" >&2
        return 1
      }
    fi
  fi
  fm_boat_vm_delete "$FM_BOAT_VM" || {
    echo "error: $FM_BOAT_ERROR" >&2
    return 1
  }
}

fm_backend_boat_runtime_check() {
  local tool
  for tool in curl jq base64; do
    command -v "$tool" >/dev/null 2>&1 || {
      echo "error: the boat backend needs $tool on this host" >&2
      return 1
    }
  done
  fm_boat_key_load || { echo "error: $FM_BOAT_ERROR" >&2; return 1; }
  fm_boat_allowed_accounts >/dev/null || { echo "error: $FM_BOAT_ERROR" >&2; return 1; }
}

fm_backend_boat_validate_harness() {  # <harness>
  fm_boat_list_has "$FM_BACKEND_BOAT_HARNESSES" "$1" && return 0
  [ "$1" != codex ] || { echo "error: $FM_BOAT_CODEX_REFUSAL" >&2; return 1; }
  echo "error: the boat backend launches only $FM_BACKEND_BOAT_HARNESSES (got '$1')" >&2
  return 1
}
