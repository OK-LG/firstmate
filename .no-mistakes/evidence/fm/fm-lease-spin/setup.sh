# usage: . setup.sh ; sets LAB, starts lab tmux server with N task windows
set -u
WT=/root/.no-mistakes/worktrees/7f0ec18181b6/01M93ZAQE1P3GHNNJY4PJ5EWQ2
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$WT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
mkdir -p "$LAB/tmux"; chmod 700 "$LAB/tmux"
touch "$LAB/config/supervision-host"
export TMUX_TMPDIR="$LAB/tmux"; unset TMUX
tmux new-session -d -s lab -n w0 bash
for t in "$@"; do
  tmux new-window -d -t lab: -n "fm-$t" bash
  printf 'window=lab:fm-%s\nkind=ship\n' "$t" > "$LAB/state/$t.meta"
done
