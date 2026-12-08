#!/usr/bin/env bash
# Live driver: real Treehouse leases + the firstmate pool resolver (fm_treehouse_pool_path).
set -u
WT=${1:?worktree}
T=$(mktemp -d /tmp/fm-pool-live.XXXXXX)
export HOME=$T/home; mkdir -p "$HOME"; unset TREEHOUSE_ROOT
export GIT_CONFIG_GLOBAL=$T/gitconfig; git config --global user.email t@t; git config --global user.name t; git config --global init.defaultBranch main
mk() { git init -q --bare "$T/remotes/$1.git"; git clone -q "$T/remotes/$1.git" "$2" 2>/dev/null; (cd "$2" && echo x>f && git add f && git commit -qm init && git push -q origin main); }
mk demo "$T/clones/demo"
mk other "$T/clones/other"
# A local secondmate home whose project lies OUTSIDE <home>/projects:
mkdir -p "$T/sm-home/projects"; mk smproj "$T/elsewhere/smproj"
resolve() { bash -c 'source "$1/bin/fm-wake-lib.sh"; fm_treehouse_pool_path "$2" "$3"; echo "rc=$?"' _ "$WT" "$1" "$2"; }
echo "treehouse $(treehouse --version)"
S1=$(cd "$T/clones/demo" && treehouse get --lease --no-fetch --lease-holder live-demo 2>/dev/null)
echo "## S1 default-pool slot of demo, queried with demo: $S1"; resolve "$T/clones/demo" "$S1"
echo "## S2 same slot, queried with UNRELATED project other (expect rc=1)"; resolve "$T/clones/other" "$S1"
touch "$(dirname "$(realpath "$S1")")/.fm-slot-owner"
echo "## S3 same, with .fm-slot-owner claim present (expect rc=2)"; resolve "$T/clones/other" "$S1"
echo "## S3b demo with claim still resolves (expect rc=0)"; resolve "$T/clones/demo" "$S1"
POOLROOT=$HOME/.treehouse/fm-secondmate/$(printf '%s' "$T/sm-home" | git hash-object --stdin)
S4=$(cd "$T/elsewhere/smproj" && treehouse get --lease --no-fetch --root "$POOLROOT" --lease-holder live-sm 2>/dev/null)
echo "## S4 per-home pool slot, project outside <home>/projects: $S4 (expect rc=0 + path)"; resolve "$T/elsewhere/smproj" "$S4"
echo "## S5 per-home slot queried with unrelated demo (expect rc=1)"; resolve "$T/clones/demo" "$S4"
git -C "$T/clones/demo" worktree add -q "$T/plain-wt" -b plain 2>/dev/null
echo "## S6 ordinary non-pool worktree of demo (expect rc=1)"; resolve "$T/clones/demo" "$T/plain-wt"
echo "## pool state files:"; find "$HOME/.treehouse" -name treehouse-state.json | sed "s|$T|\$T|"
(cd "$T/clones/demo" && treehouse return "$S1" >/dev/null 2>&1); (cd "$T/elsewhere/smproj" && treehouse return --root "$POOLROOT" "$S4" >/dev/null 2>&1)
rm -rf "$T"
