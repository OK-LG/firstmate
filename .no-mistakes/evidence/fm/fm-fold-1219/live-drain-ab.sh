#!/usr/bin/env bash
# Real fm-wake-drain.sh, base commit vs change, on two identical busy lab homes.
# usage: live-drain-ab.sh <change-root> <base-root> <workdir> <open> <pending-lines>
NEW=$1 OLD=$2 W=$3 OPEN=$4 PEND=$5
unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE FM_HOME
mkdir -p "$W/noroot"; export FM_ROOT_OVERRIDE=$W/noroot
pad=$(printf 'context %.0s' $(seq 80))
for v in old new; do
  bash "$NEW/bin/fm-lab-home.sh" create "$W/$v" >/dev/null
  printf 'kind=ship\n' > "$W/$v/state/busy.meta"
  seq 0 $((OPEN-1)) | awk -v p="$pad" '{printf "needs-decision [key=k%d]: question %d %s\n",$1,$1,p}' > "$W/$v/state/busy.status"
done
drain() { # <tree> <home> <out>
  local s e; s=$(date +%s.%N); FM_HOME=$W/$2 timeout 120 bash "$1/bin/fm-wake-drain.sh" > "$W/$3" 2> "$W/$3.err"; local rc=$?
  e=$(date +%s.%N); awk -v s=$s -v e=$e -v n="$3" -v r=$rc 'BEGIN{printf "%-22s exit=%d  %.2f s\n",n,r,e-s}'; }
add() { for v in old new; do printf "$1" >> "$W/$v/state/busy.status"; done; }
cmp2() { # compare printed output and persisted open set
  sed "s#$W/old#HOME#g" "$W/old.$1" > "$W/a"; sed "s#$W/new#HOME#g" "$W/new.$1" > "$W/b"
  cmp "$W/a" "$W/b" && echo "  stdout identical ($(wc -l < "$W/b") lines)" || diff "$W/a" "$W/b" | cut -c1-200 | head
  c=$(cd "$W/new/state"; ls -A | grep 'open-decisions-cursor$')
  cmp <(grep -av ^ident= "$W/old/state/$c") <(grep -av ^ident= "$W/new/state/$c") && echo "  persisted cursor identical ($(wc -c < "$W/new/state/$c") bytes, $(grep -c $'\t' "$W/new/state/$c") open)"; }
echo "== bootstrap both homes with the changed drain (base must accept its cursor)"
drain "$NEW" old old.boot; drain "$NEW" new new.boot; cmp2 boot
echo "== one new decision"; add 'needs-decision [key=fresh]: brand new question\n'
drain "$OLD" old old.open1; drain "$NEW" new new.open1; cmp2 open1
echo "== close one decision"; add 'resolved [key=k5]: answered\n'
drain "$OLD" old old.close1; drain "$NEW" new new.close1; cmp2 close1
echo "== idle drain"; drain "$OLD" old old.idle; drain "$NEW" new new.idle; cmp2 idle
seq 0 $((PEND-1)) | awk -v p="$pad" '{m=$1%5;k=$1%200
 if(m==0)printf "working: progress %d %s\n",$1,p; if(m==1)printf "resolved [key=k%d]: done %d %s\n",k,$1,p
 if(m==2)printf "blocked [key=k%d]: reopened %d %s\n",k,$1,p; if(m==3)printf "needs-decision [key=n%d]: new %d %s\n",$1,$1,p
 if(m==4)printf "blocked: keyless %d %s\n",$1,p}' > "$W/pend"
echo "== backlog: $PEND pending lines, $(wc -c < "$W/pend") bytes"
for v in old new; do cat "$W/pend" >> "$W/$v/state/busy.status"; done
drain "$NEW" new new.backlog; drain "$OLD" old old.backlog; cmp2 backlog
