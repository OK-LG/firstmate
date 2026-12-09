#!/usr/bin/env bash
# Live drive: real bin/fm-send.sh against a real tmux pane on a private lab socket.
set -u
WT=$1 LAB=$2
cd "$WT"
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
export FM_HOME="$LAB" TMUX_TMPDIR="$LAB/tmux" FM_PENDING_REPLY_GRACE_SECS=0 FM_SEND_SETTLE=0
STATE="$LAB/state"
tmux -L fm-lab kill-server 2>/dev/null
tmux -L fm-lab new-session -d -s fm-lead -n hibit bash --norc
tmux -L fm-lab new-window -d -t fm-lead -n plain bash --norc
SOCK=$(tmux -L fm-lab display-message -p '#{socket_path}')
export TMUX="$SOCK,$$,0"
for id in hibit plain; do
  mkdir -p "$LAB/sm-$id/state"
  printf '%s\n' "window=fm-lead:$id" "endpoint_task_id=$id" "worktree=$LAB/sm-$id" "project=$LAB/sm-$id" \
    "harness=claude" "kind=secondmate" "mode=secondmate" "yolo=off" "home=$LAB/sm-$id" "projects=alpha" > "$STATE/$id.meta"
done
printf 'blocked [key=old-item]: waiting on the retired upgrade window\n' > "$STATE/hibit.status"
printf 'blocked [key=which-host]: which host should I deploy to?\n' > "$STATE/plain.status"
. bin/fm-pending-reply-lib.sh
corr_of() { grep -l "task_id=$1" "$(fm_pending_reply_dir "$STATE")"/* 2>/dev/null | head -1 | xargs -r basename; }
show() { local c; c=$(corr_of "$1"); echo "  [$1] corr=$c phase=$(fm_pending_reply_get "$(fm_pending_reply_path "$STATE" "$c")" phase) resolved_via=$(fm_pending_reply_get "$(fm_pending_reply_path "$STATE" "$c")" resolved_via)"; }

echo "== 1. misuse: --closing-note without --resolve-key =="
bin/fm-send.sh hibit --closing-note "nothing to do"; echo "  exit=$?"
echo "  inbox records for hibit: $(ls "$STATE/hibit.inbox" 2>/dev/null | grep -c msg)"
echo "== 1b. misuse: --closing-note with explicit backend target =="
bin/fm-send.sh fm-lead:hibit --resolve-key old-item --closing-note "x"; echo "  exit=$?"
echo "  inbox records for hibit: $(ls "$STATE/hibit.inbox" 2>/dev/null | grep -c msg)"

echo "== 2. closing note: fm-send.sh hibit --resolve-key old-item --closing-note =="
FM_PENDING_REPLY_NOW=10000 bin/fm-send.sh hibit --resolve-key old-item --closing-note "Closing this: the upgrade window was retired, nothing left to do"; echo "  exit=$?"
show hibit
echo "== 3. plain answer: fm-send.sh plain --resolve-key which-host =="
FM_PENDING_REPLY_NOW=10000 bin/fm-send.sh plain --resolve-key which-host "use host B"; echo "  exit=$?"
show plain
echo "== tmux panes received (doorbell only) =="
for w in hibit plain; do echo "  --- pane $w:"; tmux -L fm-lab capture-pane -p -t fm-lead:$w | grep -v '^$' | sed 's/^/    /'; done

echo "== 4. leads stay silent; run the missed-report window (busy/idle/busy/idle observations) =="
recovered=$LAB/recovered.log; : > "$recovered"
rh() { printf 'recovery %s\n' "$*" >> "$recovered"; }; export -f rh; export recovered FM_PENDING_REPLY_SEND_HOOK=rh
n=10100
for b in busy idle busy idle; do
  for id in hibit plain; do FM_PENDING_REPLY_NOW=$n fm_pending_reply_tick_one "$STATE" "$(corr_of $id)" $b "$LAB/sm-$id"; done
  n=$((n+400))
done
show hibit; show plain
echo "  recovery requests sent: $(wc -l < "$recovered")"; sed 's/^/    /' "$recovered"
echo "== 5. status logs after the window =="
for id in hibit plain; do echo "  --- $id.status:"; sed 's/^/    /' "$STATE/$id.status"; done

echo "== 6. adversarial: closing note quoting another open request's corr= =="
printf 'blocked [key=item2]: stale item\n' >> "$STATE/plain.status"
FM_PENDING_REPLY_NOW=20000 bin/fm-send.sh plain "report which build you shipped"; echo "  ordinary request exit=$?"
A=$(ls -t "$(fm_pending_reply_dir "$STATE")" | while read c; do grep -q 'task_id=plain' "$(fm_pending_reply_dir "$STATE")/$c" && grep -q 'phase=awaiting_report' "$(fm_pending_reply_dir "$STATE")/$c" && { echo $c; break; }; done)
echo "  open request corr A=$A phase=$(fm_pending_reply_get "$(fm_pending_reply_path "$STATE" "$A")" phase)"
FM_PENDING_REPLY_NOW=20010 bin/fm-send.sh plain --resolve-key item2 --closing-note "Closing item2 (see corr=$A for context)"; echo "  closing note exit=$?"
echo "  after closing note: corr A phase=$(fm_pending_reply_get "$(fm_pending_reply_path "$STATE" "$A")" phase)"
echo "  all plain expectations:"; for f in "$(fm_pending_reply_dir "$STATE")"/*; do grep -q task_id=plain "$f" && echo "    $(basename $f) phase=$(fm_pending_reply_get "$f" phase) resolved_via=$(fm_pending_reply_get "$f" resolved_via)"; done
tmux -L fm-lab kill-server
