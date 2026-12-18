#!/usr/bin/env bash
# fm-boat-lib.sh - shared library for the boat runtime backend: one task worker
# runs inside its own fresh boat.dev VM. docs/boat-backend.md owns the
# user-facing contract; this header owns the library's design.
#
# Sourced by bin/fm-boat.sh (the launcher, sync and cleanup CLI) and by the
# bin/backends/boat.sh adapter. It owns:
#   - home configuration: config/boat (settings), config/boat-allowed-accounts (the
#     account allow-list) and config/boat.env (the API key);
#   - the boat.dev REST client (curl + jq);
#   - the in-VM command runner and file upload;
#   - the account guard;
#   - VM creation, readiness, deletion and the absence proof;
#   - the in-VM landed-work facts;
#   - the sync between the VM's mirror of the task records and this home.
#
# Credential rules:
#   - BOAT_API_KEY is parsed (never executed) from config/boat.env into a
#     shell variable of this process only. It is never exported, never
#     printed, never written to disk by this code, never passed in an argument
#     vector (curl reads it from a process-substitution config descriptor),
#     and never sent into a VM.
#   - A VM gets its GitHub token and model login only from the boat
#     environment it is created in; this code copies no credential into it.
#
# VM layout (FM_BOAT_REMOTE_HOME, /home/user on boat):
#   work/<repo>                     the task's clone (its only copy)
#   fm-home/state/<id>.status       the worker's status log
#   fm-home/state/<id>.inbox/       the steering inbox, pushed from this home
#   fm-home/state/<id>.boat-busy    busy events from the harness hooks
#   fm-home/state/operational-inbox the launch-brief record
#   fm-home/data/<id>/              the worker's task material (report.md)
# The worker's launch brief names these paths: every occurrence of this home's
# own path is rewritten to fm-home, so the brief's commands keep working.
#
# Sync (fm_boat_sync) reads status bytes, busy events, inbox
# acknowledgements, the task material list and the copy's head facts in one
# VM command, status bytes first. At home it pulls the task material and
# records the facts before it appends the status lines, so a done: line never
# arrives before the report or the facts read after it. Then it pushes unsent
# steering messages. Its per-task record is state/<id>.boat-sync (key=value,
# atomically replaced):
#   status_off busy_off   byte offsets already consumed in the VM files
#   head branch dirty pushed synced_at   the copy's facts at the last sync
#   data.<path>=<size>:<mtime>           task material already pulled
#
# Bash 3.2 compatible; source-safe (defines functions and defaults only).

FM_BOAT_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "$d" && pwd)"
FM_BOAT_API_BASE=${FM_BOAT_API_BASE:-https://boat.dev/api/v1}
FM_BOAT_API_TIMEOUT=${FM_BOAT_API_TIMEOUT:-30}
# The VM account's home. Tests point it at a scratch directory.
FM_BOAT_REMOTE_HOME=${FM_BOAT_REMOTE_HOME:-/home/user}
# Polling bounds, in seconds. Tests shorten them.
FM_BOAT_READY_TIMEOUT=${FM_BOAT_READY_TIMEOUT:-300}
FM_BOAT_LOGIN_TIMEOUT=${FM_BOAT_LOGIN_TIMEOUT:-120}
FM_BOAT_POLL=${FM_BOAT_POLL:-3}
# Largest single task-material file a sync pulls, in bytes.
FM_BOAT_DATA_MAX=${FM_BOAT_DATA_MAX:-4194304}
# The model credentials an allow-list entry may name. Only claude-subscription
# backs a harness boat launches; chatgpt-subscription entries are read but
# never used, because Codex refuses before any machine starts.
FM_BOAT_CREDENTIALS='chatgpt-subscription claude-subscription'
# shellcheck disable=SC2034,SC2016 # Public vocabulary; the backticks are literal.
FM_BOAT_CODEX_REFUSAL='boat does not launch codex: interactive Codex does not start on the boat AI proxy: `account/read failed: workspace backend must use an HTTPS origin without credentials (code -32603)`'
# Sandbox states boat.dev reports for a machine that no longer exists, and for
# one that exists but no longer runs (its disk may still hold work).
FM_BOAT_GONE_STATES='archived deleted'
# shellcheck disable=SC2034 # Public library vocabulary for sourcing callers.
FM_BOAT_HALTED_STATES='stopped error'

fm_boat_home() { printf '%s' "${FM_HOME:?FM_HOME is required}"; }
fm_boat_config_dir() { printf '%s' "${FM_CONFIG_OVERRIDE:-$(fm_boat_home)/config}"; }
fm_boat_state_dir() { printf '%s' "${FM_STATE_OVERRIDE:-$(fm_boat_home)/state}"; }
fm_boat_data_dir() { printf '%s' "${FM_DATA_OVERRIDE:-$(fm_boat_home)/data}"; }

fm_boat_remote_fmhome() { printf '%s/fm-home' "$FM_BOAT_REMOTE_HOME"; }
fm_boat_remote_work() { printf '%s/work' "$FM_BOAT_REMOTE_HOME"; }

# fm_boat_sq: one POSIX single-quoted word, safe for any remote shell.
fm_boat_sq() {  # <text>
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

fm_boat_list_has() {  # <space-list> <word>
  case " $1 " in *" $2 "*) return 0 ;; esac
  return 1
}

fm_boat_task_id_valid() {  # <id>
  case "$1" in ''|*[!A-Za-z0-9._-]*|.*) return 1 ;; esac
}

# A boat sandbox id as boat.dev assigns it: bx_ and lowercase letters/digits.
fm_boat_vm_id_valid() {  # <id>
  case "$1" in bx_*) ;; *) return 1 ;; esac
  case "${1#bx_}" in ''|*[!a-z0-9]*) return 1 ;; esac
}

# The recorded endpoint target: <sandbox id>:fm-<task id>, the VM and the tmux
# session inside it that holds the agent. Sets FM_BOAT_VM, FM_BOAT_SESSION and
# FM_BOAT_TASK.
fm_boat_parse_target() {  # <target>
  local target=$1 vm session
  FM_BOAT_VM='' FM_BOAT_SESSION='' FM_BOAT_TASK=''
  vm=${target%%:*}
  session=${target#*:}
  [ "$session" != "$target" ] || return 1
  fm_boat_vm_id_valid "$vm" || return 1
  case "$session" in fm-*) ;; *) return 1 ;; esac
  fm_boat_task_id_valid "${session#fm-}" || return 1
  # shellcheck disable=SC2034 # Output globals are consumed by sourcing callers.
  FM_BOAT_VM=$vm FM_BOAT_SESSION=$session FM_BOAT_TASK=${session#fm-}
}

# fm_boat_meta_get: the last value of <key>= in a task record, or empty.
fm_boat_meta_get() {  # <meta-file> <key>
  [ -f "$1" ] || return 0
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

# The recorded copy path: worktree=boat://<vm><absolute path in the VM>. The
# scheme keeps every local `[ -d "$WT" ]` probe false, so no local tool can
# mistake a VM path for a local copy.
fm_boat_worktree_uri() {  # <vm> <remote-path>
  printf 'boat://%s%s' "$1" "$2"
}

fm_boat_worktree_path() {  # <worktree-uri> -> remote path
  local rest
  case "$1" in boat://bx_*/*) ;; *) return 1 ;; esac
  rest=${1#boat://}
  printf '/%s' "${rest#*/}"
}

# --- configuration -----------------------------------------------------------

# fm_boat_conf_get: the last value of <key>= in config/boat, else <default>.
fm_boat_conf_get() {  # <key> [default]
  local key=$1 default=${2-} file line value=''
  file="$(fm_boat_config_dir)/boat"
  if [ -f "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "$key="*) value=${line#*=} ;;
      esac
    done < "$file"
  fi
  value=$(printf '%s' "$value" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  if [ -n "$value" ]; then printf '%s' "$value"; else printf '%s' "$default"; fi
}

# The allowances a launch spends against. Each is required in config/boat
# and has no default.
# shellcheck disable=SC2034 # Public library vocabulary for sourcing callers.
FM_BOAT_ALLOWANCES='max_live ttl_hours daily_stop_usd'

# fm_boat_conf_allowance: the required positive value of one allowance in
# FM_BOAT_CONF_VALUE; max_live and ttl_hours are whole numbers, daily_stop_usd
# may carry cents. A missing or invalid value refuses with FM_BOAT_ERROR.
fm_boat_conf_allowance() {  # <key>
  local key=$1 v
  FM_BOAT_CONF_VALUE=
  v=$(fm_boat_conf_get "$key")
  [ -n "$v" ] || { FM_BOAT_ERROR="config/boat has no $key (required, no default)"; return 1; }
  case "$key" in
    daily_stop_usd)
      if ! printf '%s' "$v" | grep -Eq '^[0-9]+(\.[0-9]+)?$' \
        || ! awk -v n="$v" 'BEGIN { exit !(n + 0 > 0) }'; then
        FM_BOAT_ERROR="config/boat $key '$v' is not a positive number"
        return 1
      fi
      ;;
    *)
      case "$v" in *[!0-9]*) FM_BOAT_ERROR="config/boat $key '$v' is not a positive whole number"; return 1 ;; esac
      [ "$((10#$v))" -gt 0 ] || { FM_BOAT_ERROR="config/boat $key '$v' is not a positive whole number"; return 1; }
      v=$((10#$v))
      ;;
  esac
  # shellcheck disable=SC2034 # Result global read by the caller.
  FM_BOAT_CONF_VALUE=$v
}

# fm_boat_environment_for: the boat environment a task starts in. A scout (an
# investigation or an independent review) takes scout_environment when the home
# sets one, so a review machine can carry a read-only repository token.
# Per-project keys (<key>.<project directory name>) win over the general key.
fm_boat_environment_for() {  # <kind> <project-dir>
  local kind=$1 proj name env=''
  proj=${2%/}
  name=${proj##*/}
  if [ "$kind" = scout ]; then
    env=$(fm_boat_conf_get "scout_environment.$name")
    [ -n "$env" ] || env=$(fm_boat_conf_get scout_environment)
  fi
  [ -n "$env" ] || env=$(fm_boat_conf_get "environment.$name")
  [ -n "$env" ] || env=$(fm_boat_conf_get environment)
  printf '%s' "$env"
}

# fm_boat_key_load: read BOAT_API_KEY from config/boat.env into FM_BOAT_KEY.
# The file is parsed, never executed. A missing or non-regular file, a file
# readable by group or others, or a key with characters an API key never has,
# refuses with FM_BOAT_ERROR.
fm_boat_key_load() {
  local file line value='' mode
  [ -z "${FM_BOAT_KEY:-}" ] || return 0
  file="$(fm_boat_config_dir)/boat.env"
  if [ ! -f "$file" ] || [ -L "$file" ]; then
    FM_BOAT_ERROR="no boat.dev API key: $file is missing or not a regular file"
    return 1
  fi
  mode=$(stat -c '%a' "$file" 2>/dev/null || stat -f '%Lp' "$file" 2>/dev/null) || mode=
  case "$mode" in
    *00) ;;
    *)
      FM_BOAT_ERROR="refusing $file: it is readable by group or others (mode ${mode:-unknown}); chmod 600 it"
      return 1
      ;;
  esac
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line#export }
    case "$line" in
      BOAT_API_KEY=*) value=${line#BOAT_API_KEY=} ;;
    esac
  done < "$file"
  value=${value#\"}; value=${value%\"}
  value=${value#\'}; value=${value%\'}
  case "$value" in
    '') FM_BOAT_ERROR="no BOAT_API_KEY line in $file"; return 1 ;;
    *[!A-Za-z0-9._~+/=-]*) FM_BOAT_ERROR="BOAT_API_KEY in $file has unexpected characters"; return 1 ;;
  esac
  FM_BOAT_KEY=$value
}

# Result convention: a function whose caller needs both a value and, on
# failure, FM_BOAT_ERROR (or FM_BOAT_HTTP) returns the value in a named global
# rather than printing it, because a command substitution runs the function in
# a subshell whose globals the caller never sees.

# fm_boat_allowed_accounts: the allow-list from config/boat-allowed-accounts
# ("<credential>:<account id>" entries separated by commas, blanks or lines),
# one entry per line in FM_BOAT_ALLOWED. Entries must name a
# known credential and a full account id; a 4-31 character hex string is
# refused as a likely prefix.
fm_boat_allowed_accounts() {
  local file line entry cred id out=''
  FM_BOAT_ALLOWED=
  file="$(fm_boat_config_dir)/boat-allowed-accounts"
  [ -f "$file" ] || { FM_BOAT_ERROR="no account allow-list: $file is missing"; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    for entry in $(printf '%s' "$line" | tr ',' ' '); do
      cred=${entry%%:*}
      id=${entry#*:}
      if [ "$cred" = "$entry" ] || [ -z "$id" ] \
        || ! fm_boat_list_has "$FM_BOAT_CREDENTIALS" "$cred"; then
        FM_BOAT_ERROR="config/boat-allowed-accounts entry '$entry' is not <credential>:<account id> (credentials: $FM_BOAT_CREDENTIALS)"
        return 1
      fi
      if printf '%s' "$id" | grep -Eqi '^[0-9a-f]{4,31}$'; then
        FM_BOAT_ERROR="config/boat-allowed-accounts entry '$entry' looks like an id prefix; give the full account id"
        return 1
      fi
      out="$out$cred:$id
"
    done
  done < "$file"
  [ -n "$out" ] || { FM_BOAT_ERROR="config/boat-allowed-accounts allows no account"; return 1; }
  FM_BOAT_ALLOWED=$out
}

# fm_boat_harness_credential: the boat credential a harness logs in with.
fm_boat_harness_credential() {  # <harness>
  case "$1" in
    claude) printf 'claude-subscription' ;;
    *) return 1 ;;
  esac
}

# --- REST client -------------------------------------------------------------

# fm_boat_redact: blank anything shaped like a token or bearer credential.
fm_boat_redact() {  # <text>
  printf '%s' "$1" | sed -E \
    -e 's/(gh[pousr]_|github_pat_)[A-Za-z0-9_]{8,}/\1<redacted>/g' \
    -e 's/(Bearer )[A-Za-z0-9._~+\/=-]{8,}/\1<redacted>/g' \
    -e 's/(sk-[A-Za-z0-9_-]{4})[A-Za-z0-9_-]{8,}/\1<redacted>/g'
}

# fm_boat_api: one boat.dev API call. Sets FM_BOAT_OUT to the response body
# and FM_BOAT_HTTP to the HTTP status (000 when no response). Returns 0 on 2xx and
# 1 otherwise, with FM_BOAT_ERROR naming the method, path, status, and boat's
# error code and message. The key reaches curl only through a config file
# descriptor, never through argv or the environment.
fm_boat_api() {  # <method> <path> [json-body]
  local method=$1 path=$2 body=${3-} tmp code err msg
  FM_BOAT_HTTP=000
  FM_BOAT_OUT=
  FM_BOAT_ERROR=
  fm_boat_key_load || return 1
  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-boat-api.XXXXXX") || { FM_BOAT_ERROR="cannot create a temp file"; return 1; }
  set -- -sS --max-time "$FM_BOAT_API_TIMEOUT" -X "$method" -o "$tmp" -w '%{http_code}' \
    -H 'Accept: application/json'
  if [ -n "$body" ]; then
    set -- "$@" -H 'Content-Type: application/json' --data-binary @-
  fi
  [ "$method" != DELETE ] || set -- "$@" -H "X-Ascii-Confirm-Delete: ${path##*/}"
  code=$(printf '%s' "$body" | curl "$@" \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "$FM_BOAT_KEY") \
    "$FM_BOAT_API_BASE$path" 2>"$tmp.err") || true
  case "$code" in ''|*[!0-9]*) code=000 ;; esac
  FM_BOAT_HTTP=$code
  FM_BOAT_OUT=$(cat "$tmp" 2>/dev/null)
  case "$code" in
    2??) rm -f "$tmp" "$tmp.err"; return 0 ;;
  esac
  if [ "$code" = 000 ]; then
    err=$(head -c 300 "$tmp.err" 2>/dev/null | tr '\n' ' ')
    FM_BOAT_ERROR="boat.dev $method $path failed: no response (${err:-curl error})"
  else
    err=$(jq -r '.error.code // .code // empty' "$tmp" 2>/dev/null) || err=
    msg=$(jq -r '.error.message // .message // empty' "$tmp" 2>/dev/null) || msg=
    FM_BOAT_ERROR="boat.dev $method $path failed ($code${err:+ $err})${msg:+: $msg}"
  fi
  FM_BOAT_ERROR=$(fm_boat_redact "$FM_BOAT_ERROR")
  rm -f "$tmp" "$tmp.err"
  return 1
}

# fm_boat_vm_state: the boat state of one sandbox as boat reports it, `gone`
# for a 404 or a deleted state, or `unreadable` when boat could not be asked
# (FM_BOAT_ERROR then says why). Prints it and sets FM_BOAT_STATE.
fm_boat_vm_state() {  # <vm>
  local state
  if ! fm_boat_api GET "/sandboxes/$1"; then
    if [ "$FM_BOAT_HTTP" = 404 ]; then FM_BOAT_STATE=gone; else FM_BOAT_STATE=unreadable; fi
    printf '%s' "$FM_BOAT_STATE"
    return 0
  fi
  state=$(printf '%s' "$FM_BOAT_OUT" | jq -r '.sandbox.state // .state // empty' 2>/dev/null) || state=
  case "$state" in
    ''|*[!a-z_-]*) FM_BOAT_STATE=unreadable; FM_BOAT_ERROR="boat.dev reported no state for machine $1" ;;
    *)
      if fm_boat_list_has "$FM_BOAT_GONE_STATES" "$state"; then
        FM_BOAT_STATE=gone
      else
        FM_BOAT_STATE=$state
      fi
      ;;
  esac
  printf '%s' "$FM_BOAT_STATE"
}

# fm_boat_exec: run one bash script inside the VM through POST /commands.
# Sets FM_BOAT_EXEC_RC (the remote exit code), FM_BOAT_EXEC_OUT and
# FM_BOAT_EXEC_ERR. Returns 0 when boat ran the command (whatever its exit
# code) and 1 when the call itself failed (FM_BOAT_ERROR says why).
fm_boat_exec() {  # <vm> <script> [timeout-seconds]
  local vm=$1 script=$2 timeout=${3:-60} body out
  FM_BOAT_EXEC_RC=255 FM_BOAT_EXEC_OUT='' FM_BOAT_EXEC_ERR=''
  # boat.dev accepts 1-600 seconds for one command.
  [ "$timeout" -le 600 ] || timeout=600
  body=$(jq -nc --arg c "bash -c $(fm_boat_sq "$script")" --arg d "$FM_BOAT_REMOTE_HOME" \
    --argjson t "$timeout" '{command: $c, cwd: $d, timeoutSeconds: $t}') || {
    FM_BOAT_ERROR="could not encode a VM command"
    return 1
  }
  FM_BOAT_API_TIMEOUT=$((timeout + 30)) fm_boat_api POST "/sandboxes/$vm/commands" "$body" || return 1
  out=$FM_BOAT_OUT
  FM_BOAT_EXEC_RC=$(printf '%s' "$out" | jq -r '.exitCode // .command.exitCode // 255' 2>/dev/null) || FM_BOAT_EXEC_RC=255
  case "$FM_BOAT_EXEC_RC" in ''|*[!0-9]*) FM_BOAT_EXEC_RC=255 ;; esac
  FM_BOAT_EXEC_OUT=$(printf '%s' "$out" | jq -r '.stdout // .command.stdout // ""' 2>/dev/null) || FM_BOAT_EXEC_OUT=
  FM_BOAT_EXEC_ERR=$(printf '%s' "$out" | jq -r '.stderr // .command.stderr // ""' 2>/dev/null) || FM_BOAT_EXEC_ERR=
  return 0
}

# fm_boat_exec_ok: fm_boat_exec that also requires remote exit code 0; on any
# failure FM_BOAT_ERROR names <what> and the remote output tail.
fm_boat_exec_ok() {  # <vm> <what> <script> [timeout-seconds]
  local vm=$1 what=$2
  fm_boat_exec "$vm" "$3" "${4:-60}" || { FM_BOAT_ERROR="$what: $FM_BOAT_ERROR"; return 1; }
  [ "$FM_BOAT_EXEC_RC" = 0 ] && return 0
  FM_BOAT_ERROR=$(fm_boat_redact "$what failed in the VM (exit $FM_BOAT_EXEC_RC): $(printf '%s' "$FM_BOAT_EXEC_ERR$FM_BOAT_EXEC_OUT" | tail -c 400 | tr '\n' ' ')")
  return 1
}

# fm_boat_put_file: write a local file into the VM at an absolute path, through
# base64 chunks appended by commands, decoded and renamed into place once.
fm_boat_put_file() {  # <vm> <remote-path> <local-file> [mode]
  local vm=$1 dest=$2 src=$3 mode=${4:-600} b64 tmp chunk i=0 n
  b64=$(base64 < "$src" | tr -d '\n') || { FM_BOAT_ERROR="cannot read $src"; return 1; }
  tmp="${dest%/*}/.fm-upload-${dest##*/}.$$"
  fm_boat_exec_ok "$vm" "start writing $dest" \
    "set -e; umask 077; mkdir -p $(fm_boat_sq "${dest%/*}"); : > $(fm_boat_sq "$tmp")" || return 1
  n=${#b64}
  while [ "$i" -lt "$n" ]; do
    chunk=${b64:$i:49152}
    fm_boat_exec_ok "$vm" "write $dest" "printf '%s' $(fm_boat_sq "$chunk") >> $(fm_boat_sq "$tmp")" || return 1
    i=$((i + 49152))
  done
  fm_boat_exec_ok "$vm" "place $dest" \
    "set -e; base64 -d $(fm_boat_sq "$tmp") > $(fm_boat_sq "$tmp.dec"); rm -f $(fm_boat_sq "$tmp"); chmod $mode $(fm_boat_sq "$tmp.dec"); mv -f $(fm_boat_sq "$tmp.dec") $(fm_boat_sq "$dest")"
}

# --- account guard -----------------------------------------------------------

# fm_boat_accounts_check: before a machine starts for <harness> in
# <environment>, prove that the environment's credential profile routes model
# logins through the boat AI proxy (so the VM holds placeholders only), and
# that the credential this harness uses has exactly one active account, which
# is on the home's allow-list. It never switches an account. Sets
# FM_BOAT_ACCOUNT to "<credential>:<id>"; FM_BOAT_ERROR names a refusal.
fm_boat_accounts_check() {  # <environment> <harness>
  local environment=$1 harness=$2 cred allowed envs env_json profile_id profiles profile proxy accounts active count
  FM_BOAT_ACCOUNT=
  cred=$(fm_boat_harness_credential "$harness") || { FM_BOAT_ERROR="harness $harness has no boat credential (boat runs claude only)"; return 1; }
  fm_boat_allowed_accounts || return 1
  allowed=$FM_BOAT_ALLOWED
  if ! printf '%s' "$allowed" | grep -q "^$cred:"; then
    FM_BOAT_ERROR="config/boat-allowed-accounts allows no $cred account, so harness $harness may not run on boat"
    return 1
  fi
  fm_boat_api GET /environments || return 1
  envs=$FM_BOAT_OUT
  env_json=$(printf '%s' "$envs" | jq -c --arg n "$environment" '[.environments[]? | select(.name == $n)]' 2>/dev/null) || env_json='[]'
  [ "$(printf '%s' "$env_json" | jq 'length')" = 1 ] || {
    FM_BOAT_ERROR="boat environment '$environment' does not exist exactly once"
    return 1
  }
  profile_id=$(printf '%s' "$env_json" | jq -r '.[0].credentialProfileId // empty')
  fm_boat_api GET /credential-profiles || return 1
  profiles=$FM_BOAT_OUT
  if [ -n "$profile_id" ]; then
    profile=$(printf '%s' "$profiles" | jq -c --arg id "$profile_id" '[.profiles[]? | select(.id == $id)]')
  else
    profile=$(printf '%s' "$profiles" | jq -c '[.profiles[]? | select(.isDefault == true and .owner.kind == "personal")]')
  fi
  [ "$(printf '%s' "$profile" | jq 'length')" = 1 ] || {
    FM_BOAT_ERROR="the credential profile of boat environment '$environment' is not listed exactly once"
    return 1
  }
  profile_id=$(printf '%s' "$profile" | jq -r '.[0].id')
  proxy=$(printf '%s' "$profile" | jq -r '.[0].owner.aiProxyEnabled // false')
  [ "$proxy" = true ] || {
    FM_BOAT_ERROR="the boat AI credentials proxy is off for profile $profile_id; a machine would receive the real login"
    return 1
  }
  fm_boat_api GET "/credential-profiles/$profile_id/accounts/$cred" || return 1
  accounts=$FM_BOAT_OUT
  active=$(printf '%s' "$accounts" | jq -r '[.accounts[]? | select(.active == true) | .id] | join(",")')
  count=$(printf '%s' "$accounts" | jq '[.accounts[]? | select(.active == true)] | length')
  if [ "$count" != 1 ]; then
    FM_BOAT_ERROR="boat credential $cred has ${count:-no} active accounts (${active:-none}); exactly one allowed account must be active"
    return 1
  fi
  if ! printf '%s' "$allowed" | grep -qxF "$cred:$active"; then
    FM_BOAT_ERROR="the active boat $cred account '$active' is not on config/boat-allowed-accounts; refusing to start a machine on it"
    return 1
  fi
  # shellcheck disable=SC2034 # Output global consumed by sourcing callers.
  FM_BOAT_ACCOUNT="$cred:$active"
}

# --- home inventory and spend ------------------------------------------------

# fm_boat_home_label: this home's boat label value, so the sweep and the live
# count only ever see machines this home started.
fm_boat_home_label() {
  if ! declare -F fm_backend_hometag >/dev/null 2>&1; then
    # shellcheck source=bin/fm-backend-hometag-lib.sh
    . "$FM_BOAT_LIB_DIR/fm-backend-hometag-lib.sh"
  fi
  FM_ROOT=${FM_ROOT:-${FM_BOAT_LIB_DIR%/bin}} fm_backend_hometag
}

# fm_boat_live_vms: this home's machines that still exist (running or
# halted), one per line as "<id> <task> <state> <created>", in FM_BOAT_LIVE.
fm_boat_live_vms() {
  local tag
  FM_BOAT_LIVE=
  tag=$(fm_boat_home_label) || { FM_BOAT_ERROR="cannot derive this home's label"; return 1; }
  fm_boat_api GET "/sandboxes?limit=200&label=fm-home=$tag" || return 1
  # shellcheck disable=SC2034 # Result global read by the caller.
  FM_BOAT_LIVE=$(printf '%s' "$FM_BOAT_OUT" | jq -r --arg ended "$FM_BOAT_GONE_STATES" --arg tag "$tag" '
    ($ended | split(" ")) as $e
    | .sandboxes[]?
    | select((.labels["fm-home"] // "") == $tag)
    | select(.state as $s | ($e | index($s)) | not)
    | "\(.id) \(.labels["fm-task"] // "-") \(.state) \(.createdAt // "-")"') || {
    FM_BOAT_ERROR="boat.dev returned an unreadable machine list"
    return 1
  }
}

# fm_boat_spend_today: the account's boat spend since 00:00 UTC, in USD, in
# FM_BOAT_SPEND.
fm_boat_spend_today() {
  local day usd
  FM_BOAT_SPEND=
  day=$(date -u +%Y-%m-%d)
  fm_boat_api GET "/usage?groupBy=label:fm-task&since=${day}T00:00:00.000Z" || return 1
  usd=$(printf '%s' "$FM_BOAT_OUT" | jq -r '.total.dollars // empty' 2>/dev/null) || usd=
  case "$usd" in
    ''|*[!0-9.]*) FM_BOAT_ERROR="boat.dev usage API returned no total.dollars"; return 1 ;;
  esac
  # shellcheck disable=SC2034 # Result global read by the caller.
  FM_BOAT_SPEND=$usd
}

# --- machine lifecycle -------------------------------------------------------

# fm_boat_vm_create: start one fresh machine (never from a saved snapshot);
# its id goes in FM_BOAT_NEW_VM. Labels bind it to this home and task.
fm_boat_vm_create() {  # <task-id> <environment> <type> <ttl-seconds>
  local id=$1 environment=$2 type=$3 ttl=$4 tag body vm
  FM_BOAT_NEW_VM=
  tag=$(fm_boat_home_label) || { FM_BOAT_ERROR="cannot derive this home's label"; return 1; }
  body=$(jq -nc --arg env "$environment" --arg type "$type" --argjson ttl "$ttl" \
    --arg name "fm-$id" --arg tag "$tag" --arg task "$id" '{
      environment: $env, network: {mode: "environment"}, type: $type,
      ttlSeconds: $ttl, snapshots: false, monitoring: false, name: $name,
      labels: {"managed-by": "firstmate", "fm-home": $tag, "fm-task": $task},
      noEnv: false, ci: false}') || { FM_BOAT_ERROR="could not encode the machine request"; return 1; }
  fm_boat_api POST /sandboxes "$body" || return 1
  vm=$(printf '%s' "$FM_BOAT_OUT" | jq -r '.sandbox.id // .id // empty' 2>/dev/null) || vm=
  fm_boat_vm_id_valid "$vm" || { FM_BOAT_ERROR="boat.dev returned no sandbox id"; return 1; }
  # shellcheck disable=SC2034 # Result global read by the caller.
  FM_BOAT_NEW_VM=$vm
}

# fm_boat_vm_wait_ready: poll until the machine accepts commands.
fm_boat_vm_wait_ready() {  # <vm>
  local vm=$1 deadline state
  deadline=$((SECONDS + FM_BOAT_READY_TIMEOUT))
  while :; do
    fm_boat_vm_state "$vm" >/dev/null
    state=$FM_BOAT_STATE
    case "$state" in
      ready|idle|running) return 0 ;;
      gone|stopped|error) FM_BOAT_ERROR="machine $vm reads '$state' before it became ready"; return 1 ;;
    esac
    [ "$SECONDS" -lt "$deadline" ] || {
      FM_BOAT_ERROR="machine $vm did not become ready within ${FM_BOAT_READY_TIMEOUT}s (last state: $state)"
      return 1
    }
    sleep "$FM_BOAT_POLL"
  done
}

# fm_boat_vm_delete: stop and delete one machine, then prove it is gone.
# Already gone is success. The caller owns the landed-work test.
fm_boat_vm_delete() {  # <vm>
  local vm=$1 state i
  fm_boat_vm_id_valid "$vm" || { FM_BOAT_ERROR="invalid machine id '$vm'"; return 1; }
  fm_boat_vm_state "$vm" >/dev/null
  [ "$FM_BOAT_STATE" != gone ] || return 0
  fm_boat_api POST "/sandboxes/$vm/stop" '{}' || true
  fm_boat_api DELETE "/sandboxes/$vm" || true
  for i in 1 2 3 4 5 6 7 8 9 10; do
    fm_boat_vm_state "$vm" >/dev/null
    state=$FM_BOAT_STATE
    [ "$state" != gone ] || return 0
    [ "$i" = 10 ] || sleep "$FM_BOAT_POLL"
  done
  FM_BOAT_ERROR="machine $vm still reads '$state' after its delete${FM_BOAT_ERROR:+ ($FM_BOAT_ERROR)}"
  return 1
}

# fm_boat_work_facts: the task copy's landed-work facts, read inside the VM.
# With <fetch>=1 the copy first fetches its remote, without pruning, so a
# pushed branch stays visible after its PR merges and the branch is deleted.
# Sets FM_BOAT_FACTS to key=value lines: head, branch, dirty (porcelain line
# count, untracked included), stash (entry count), pushed (a remote-tracking
# ref containing HEAD, or empty), merged_pr (a merged PR whose head is HEAD, or
# empty).
fm_boat_work_facts() {  # <vm> <remote-repo-path> [fetch]
  local vm=$1 repo=$2 fetch=${3:-0} script
  # shellcheck disable=SC2016  # Expanded by the VM's shell.
  script='set -u
r='"$(fm_boat_sq "$repo")"'
cd "$r" 2>/dev/null || { echo "error=no task copy at $r"; exit 3; }
if [ '"$fetch"' = 1 ]; then git fetch --quiet origin >/dev/null 2>&1 || echo "fetch_error=1"; fi
h=$(git rev-parse --verify HEAD 2>/dev/null) || { echo "error=no HEAD"; exit 3; }
echo "head=$h"
b=$(git symbolic-ref --quiet --short HEAD 2>/dev/null)
echo "branch=$b"
echo "dirty=$(git status --porcelain 2>/dev/null | wc -l | tr -d " ")"
echo "stash=$(git stash list 2>/dev/null | wc -l | tr -d " ")"
echo "pushed=$(git for-each-ref --contains "$h" --format="%(refname:short)" refs/remotes 2>/dev/null | head -1)"
if [ '"$fetch"' = 1 ] && [ -n "$b" ] && command -v gh >/dev/null 2>&1; then
  echo "merged_pr=$(gh pr list --head "$b" --state merged --json url,headRefOid --jq ".[] | select(.headRefOid == \"$h\") | .url" 2>/dev/null | head -1)"
fi'
  FM_BOAT_FACTS=
  fm_boat_exec_ok "$vm" "read the task copy" "$script" 120 || return 1
  # shellcheck disable=SC2034 # Result global read by the caller.
  FM_BOAT_FACTS=$FM_BOAT_EXEC_OUT
}

# fm_boat_facts_landed: 0 when the facts prove nothing would be lost: a clean
# copy with no stash whose HEAD a remote-tracking ref or a merged PR holds.
fm_boat_facts_landed() {  # <facts>
  local facts=$1 v
  v=$(printf '%s\n' "$facts" | sed -n 's/^dirty=//p' | tail -1)
  [ "$v" = 0 ] || { FM_BOAT_ERROR="the task copy has ${v:-unknown} uncommitted or untracked paths"; return 1; }
  v=$(printf '%s\n' "$facts" | sed -n 's/^stash=//p' | tail -1)
  [ "$v" = 0 ] || { FM_BOAT_ERROR="the task copy holds ${v:-unknown} stash entries"; return 1; }
  v=$(printf '%s\n' "$facts" | sed -n 's/^pushed=//p' | tail -1)
  [ -z "$v" ] || return 0
  v=$(printf '%s\n' "$facts" | sed -n 's/^merged_pr=//p' | tail -1)
  [ -z "$v" ] || return 0
  FM_BOAT_ERROR="the task copy's HEAD $(printf '%s\n' "$facts" | sed -n 's/^head=//p' | tail -1) is on no remote branch and in no merged PR"
  return 1
}

# --- sync --------------------------------------------------------------------

fm_boat_sync_record() { printf '%s/%s.boat-sync' "$(fm_boat_state_dir)" "$1"; }

fm_boat_sync_get() {  # <id> <key>
  fm_boat_meta_get "$(fm_boat_sync_record "$1")" "$2"
}

# fm_boat_lock: an mkdir lock named <name> in the state directory. A holder
# whose pid is gone, or a lock older than 600 seconds, is broken. <wait>=0
# tries once. The sync takes .<id>.boat-sync.lock per task; a launch takes
# .boat-create.lock around the live-machine count and the machine create.
fm_boat_lock() {  # <name> [wait-seconds]
  local dir pid deadline age now
  dir="$(fm_boat_state_dir)/$1"
  deadline=$((SECONDS + ${2:-60}))
  while ! mkdir "$dir" 2>/dev/null; do
    pid=$(cat "$dir/pid" 2>/dev/null || true)
    now=$(date +%s)
    age=$((now - $(stat -c %Y "$dir" 2>/dev/null || stat -f %m "$dir" 2>/dev/null || echo "$now")))
    if { [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; } || [ "$age" -gt 600 ]; then
      rm -rf "$dir"
      continue
    fi
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 1
  done
  printf '%s' "${BASHPID:-$$}" > "$dir/pid"
}

fm_boat_unlock() {  # <name>
  rm -rf "$(fm_boat_state_dir)/${1:?}"
}

# fm_boat_sync: one sync round for task <id> (see the header). <mode> full
# pulls and pushes; push only pushes unsent steering messages. Returns 1 with
# FM_BOAT_ERROR when the VM could not be read; partial progress is kept.
fm_boat_sync() {  # <id> [full|push] [lock-wait-seconds]
  local id=$1 mode=${2:-full} rc=0
  fm_boat_lock ".$id.boat-sync.lock" "${3:-60}" || { FM_BOAT_ERROR="another sync of $id holds its lock"; return 1; }
  _fm_boat_sync_locked "$id" "$mode" || rc=1
  fm_boat_unlock ".$id.boat-sync.lock"
  return "$rc"
}

_fm_boat_sync_locked() {  # <id> <mode>
  local id=$1 mode=$2 state data meta vm repo rec fmh status_off busy_off
  local out line key val status_b64 busy_b64 tmp cut gen
  local inbox_names='' handled_names='' data_lines='' facts=''
  state=$(fm_boat_state_dir)
  data=$(fm_boat_data_dir)
  meta="$state/$id.meta"
  vm=$(fm_boat_meta_get "$meta" boat_vm)
  repo=$(fm_boat_worktree_path "$(fm_boat_meta_get "$meta" worktree)") || repo=
  fm_boat_vm_id_valid "$vm" || { FM_BOAT_ERROR="task $id records no boat machine"; return 1; }
  rec=$(fm_boat_sync_record "$id")
  fmh=$(fm_boat_remote_fmhome)
  if [ "$mode" = full ]; then
    status_off=$(fm_boat_sync_get "$id" status_off); status_off=${status_off:-0}
    busy_off=$(fm_boat_sync_get "$id" busy_off); busy_off=${busy_off:-0}
    # shellcheck disable=SC2016  # Expanded by the VM's shell.
    out='set -u
F='"$(fm_boat_sq "$fmh")"'; id='"$(fm_boat_sq "$id")"'; repo='"$(fm_boat_sq "$repo")"'
S=$F/state
echo "status_b64=$(tail -c +'"$((status_off + 1))"' "$S/$id.status" 2>/dev/null | head -c 1048576 | base64 -w0)"
echo "busy_b64=$(tail -c +'"$((busy_off + 1))"' "$S/$id.boat-busy" 2>/dev/null | head -c 65536 | base64 -w0)"
if [ -d "$S/$id.inbox" ]; then
  for f in "$S/$id.inbox"/*.msg; do [ -e "$f" ] && echo "inbox=${f##*/}"; done
  for f in "$S/$id.inbox"/handled/*.msg; do [ -e "$f" ] && echo "handled=${f##*/}"; done
fi
if [ -d "$F/data/$id" ]; then
  (cd "$F/data/$id" && find . -maxdepth 4 -type f ! -name ".*" -printf "data=%s:%T@:%P\n" 2>/dev/null | head -200)
fi
if [ -n "$repo" ] && cd "$repo" 2>/dev/null; then
  h=$(git rev-parse --verify HEAD 2>/dev/null || true)
  echo "head=$h"
  echo "branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null)"
  echo "dirty=$(git status --porcelain 2>/dev/null | wc -l | tr -d " ")"
  [ -z "$h" ] || echo "pushed=$(git for-each-ref --contains "$h" --format="%(refname:short)" refs/remotes 2>/dev/null | head -1)"
fi'
    fm_boat_exec_ok "$vm" "sync task $id" "$out" 60 || return 1
    out=$FM_BOAT_EXEC_OUT
    status_b64='' busy_b64=''
    while IFS= read -r line; do
      key=${line%%=*}
      val=${line#*=}
      case "$key" in
        inbox) inbox_names="$inbox_names $val" ;;
        handled) handled_names="$handled_names $val" ;;
        data) data_lines="$data_lines$val
" ;;
        head|branch|dirty|pushed) facts="$facts$key=$val
" ;;
        status_b64) status_b64=$val ;;
        busy_b64) busy_b64=$val ;;
      esac
    done <<EOF
$out
EOF
    _fm_boat_pull_data "$id" "$vm" "$data" "$rec" "$data_lines" || return 1
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      _fm_boat_record_set "$rec" "${line%%=*}" "${line#*=}"
    done <<EOF
$facts
EOF
    _fm_boat_record_set "$rec" synced_at "$(date +%s)"
    # Status: append only whole lines, so a line the worker is still writing
    # is taken whole on the next round.
    if [ -n "$status_b64" ]; then
      tmp=$(mktemp "${TMPDIR:-/tmp}/fm-boat-status.XXXXXX") || return 1
      printf '%s' "$status_b64" | base64 -d > "$tmp" 2>/dev/null || true
      cut=$(_fm_boat_whole_lines_len "$tmp")
      if [ "$cut" -gt 0 ]; then
        head -c "$cut" "$tmp" >> "$state/$id.status"
        status_off=$((status_off + cut))
        _fm_boat_record_set "$rec" status_off "$status_off"
        _fm_boat_ledger_appended "$id"
      fi
      rm -f "$tmp"
    fi
    # Busy events: one "<state> <event> [turn-ended]" line per hook call,
    # applied in order through the busy contract's only writer.
    gen=$(fm_boat_meta_get "$meta" busy_gen)
    if [ -n "$busy_b64" ]; then
      tmp=$(mktemp "${TMPDIR:-/tmp}/fm-boat-busy.XXXXXX") || return 1
      printf '%s' "$busy_b64" | base64 -d > "$tmp" 2>/dev/null || true
      cut=$(_fm_boat_whole_lines_len "$tmp")
      if [ "$cut" -gt 0 ]; then
        [ -z "$gen" ] || _fm_boat_apply_busy "$state" "$id" "$gen" "$tmp" "$cut"
        busy_off=$((busy_off + cut))
        _fm_boat_record_set "$rec" busy_off "$busy_off"
      fi
      rm -f "$tmp"
    fi
    # Acknowledgements: a message the worker moved to handled/ in the VM is
    # moved to handled/ here, which is what the re-ring ladder reads.
    for val in $handled_names; do
      case "$val" in *[!A-Za-z0-9._-]*|.*) continue ;; esac
      if [ -f "$state/$id.inbox/$val" ]; then
        mkdir -p "$state/$id.inbox/handled"
        mv -f "$state/$id.inbox/$val" "$state/$id.inbox/handled/$val" 2>/dev/null || true
      fi
    done
  fi
  _fm_boat_push_inbox "$id" "$vm" "$inbox_names" "$handled_names" "$mode"
}

# _fm_boat_apply_busy: apply the first <len> bytes of busy event lines.
_fm_boat_apply_busy() {  # <state> <id> <gen> <file> <len>
  local state=$1 id=$2 gen=$3 file=$4 len=$5 st ev flag
  while read -r st ev flag; do
    case "$st" in busy|idle|unknown) ;; *) continue ;; esac
    case "$ev" in ''|*[!a-z-]*) continue ;; esac
    if [ "$flag" = turn-ended ]; then
      "$FM_BOAT_LIB_DIR/fm-busy-event.sh" apply "$state" "$id" "$st" --gen "$gen" \
        --source claude-hook --event "$ev" --turn-ended >/dev/null 2>&1 || true
    else
      "$FM_BOAT_LIB_DIR/fm-busy-event.sh" apply "$state" "$id" "$st" --gen "$gen" \
        --source claude-hook --event "$ev" >/dev/null 2>&1 || true
    fi
  done <<EOF
$(head -c "$len" "$file")
EOF
}

# _fm_boat_whole_lines_len: bytes up to and including the last newline.
_fm_boat_whole_lines_len() {  # <file>
  local total partial
  total=$(wc -c < "$1" | tr -d ' ')
  [ "${total:-0}" -gt 0 ] || { printf 0; return 0; }
  if [ "$(tail -c 1 "$1" | od -An -c | tr -d ' ')" = '\n' ]; then
    printf '%s' "$total"
    return 0
  fi
  partial=$(tail -n 1 "$1" | LC_ALL=C wc -c | tr -d ' ')
  printf '%s' $((total - partial))
}

# _fm_boat_record_set: replace one key in a key=value record atomically.
_fm_boat_record_set() {  # <record> <key> <value>
  local rec=$1 key=$2 val=$3 tmp
  tmp="$rec.tmp.${BASHPID:-$$}"
  { [ ! -f "$rec" ] || grep -v "^$key=" "$rec" || true; printf '%s=%s\n' "$key" "$val"; } > "$tmp" && mv -f "$tmp" "$rec"
}

_fm_boat_ledger_appended() {  # <id>
  local config
  config=$(fm_boat_config_dir)
  [ -e "$config/fleet-ledger" ] || return 0
  "$FM_BOAT_LIB_DIR/fm-fleet-ledger.sh" appended "$config" "$(fm_boat_state_dir)/$1.status" >/dev/null 2>&1 || true
}

# _fm_boat_pull_data: copy new or changed task material from the VM into
# data/<id>/. The launch brief and the source brief stay this home's own.
_fm_boat_pull_data() {  # <id> <vm> <data-dir> <record> <lines>
  local id=$1 vm=$2 data=$3 rec=$4 lines=$5 entry size mtime rel sig tmp
  [ -n "$lines" ] || return 0
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    size=${entry%%:*}
    entry=${entry#*:}
    mtime=${entry%%:*}
    rel=${entry#*:}
    case "$rel" in
      ''|/*|*..*|*[!A-Za-z0-9._/-]*|brief.md|launch-brief.md) continue ;;
    esac
    case "$size" in ''|*[!0-9]*) continue ;; esac
    [ "$size" -le "$FM_BOAT_DATA_MAX" ] || continue
    sig="$size:$mtime"
    # A file is pulled again when it changed in the VM or its home copy is gone.
    [ "$(fm_boat_meta_get "$rec" "data.$rel")" != "$sig" ] || [ ! -f "$data/$id/$rel" ] || continue
    fm_boat_exec_ok "$vm" "read task material $rel" \
      "base64 -w0 $(fm_boat_sq "$(fm_boat_remote_fmhome)/data/$id/$rel")" 60 || return 1
    mkdir -p "$data/$id/$(dirname "$rel")" || return 1
    tmp="$data/$id/.$(basename "$rel").boat.${BASHPID:-$$}"
    printf '%s' "$FM_BOAT_EXEC_OUT" | base64 -d > "$tmp" 2>/dev/null || { rm -f "$tmp"; continue; }
    mv -f "$tmp" "$data/$id/$rel"
    _fm_boat_record_set "$rec" "data.$rel" "$sig"
  done <<EOF
$lines
EOF
}

# _fm_boat_push_inbox: upload every steering message this home holds unhandled
# that the VM has in neither its inbox nor handled/. In push mode the VM is
# listed first, because no full sync listed it.
_fm_boat_push_inbox() {  # <id> <vm> <vm-inbox-names> <vm-handled-names> <mode>
  local id=$1 vm=$2 vm_inbox=$3 vm_handled=$4 mode=$5 state f name line dir
  state=$(fm_boat_state_dir)
  [ -d "$state/$id.inbox" ] || return 0
  set -- "$state/$id.inbox"/*.msg
  [ -e "$1" ] || return 0
  dir="$(fm_boat_remote_fmhome)/state/$id.inbox"
  if [ "$mode" = push ]; then
    # shellcheck disable=SC2016  # Expanded by the VM's shell.
    fm_boat_exec_ok "$vm" "list the VM inbox" 'd='"$(fm_boat_sq "$dir")"'
for f in "$d"/*.msg; do [ -e "$f" ] && echo "inbox=${f##*/}"; done
for f in "$d"/handled/*.msg; do [ -e "$f" ] && echo "handled=${f##*/}"; done
true' || return 1
    while IFS= read -r line; do
      case "$line" in
        inbox=*) vm_inbox="$vm_inbox ${line#inbox=}" ;;
        handled=*) vm_handled="$vm_handled ${line#handled=}" ;;
      esac
    done <<EOF
$FM_BOAT_EXEC_OUT
EOF
  fi
  for f in "$@"; do
    name=${f##*/}
    case "$name" in *[!A-Za-z0-9._-]*|.*) continue ;; esac
    fm_boat_list_has "$vm_inbox" "$name" && continue
    fm_boat_list_has "$vm_handled" "$name" && continue
    fm_boat_put_file "$vm" "$dir/$name" "$f" 600 || return 1
  done
}
