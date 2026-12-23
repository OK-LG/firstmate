#!/usr/bin/env bash
# Reported scale: 1,020 open entries, ~555 kB pending. usage: live-backlog.sh <change-root> <base-root> <workdir>
NEW=$1 OLD=$2 W=$3; unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE FM_HOME
mkdir -p "$W/noroot"; export FM_ROOT_OVERRIDE=$W/noroot
pad=$(printf 'context %.0s' $(seq 80))
one() { v=$1 tree=$2 lim=$3; bash "$NEW/bin/fm-lab-home.sh" create "$W/$v" >/dev/null
 f=$W/$v/state/busy.status; printf 'kind=ship\n' > "$W/$v/state/busy.meta"
 seq 0 1019 | awk -v p="$pad" '{printf "needs-decision [key=k%d]: question %d %s\n",$1,$1,p}' > "$f"
 FM_HOME=$W/$v bash "$NEW/bin/fm-wake-drain.sh" >/dev/null 2>&1
 b=$(wc -c < "$f")
 seq 0 829 | awk -v p="$pad" '{m=$1%5;k=$1%200
 if(m==0)printf "working: progress %d %s\n",$1,p; if(m==1)printf "resolved [key=k%d]: done %d %s\n",k,$1,p
 if(m==2)printf "blocked [key=k%d]: reopened %d %s\n",k,$1,p; if(m==3)printf "needs-decision [key=n%d]: new %d %s\n",$1,$1,p
 if(m==4)printf "blocked: keyless %d %s\n",$1,p}' >> "$f"
 s=$(date +%s.%N); FM_HOME=$W/$v timeout "$lim" bash "$tree/bin/fm-wake-drain.sh" > "$W/$v.out" 2>"$W/$v.err"; rc=$?; e=$(date +%s.%N)
 awk -v v=$v -v r=$rc -v s=$s -v e=$e -v p=$(($(wc -c < "$f")-b)) 'BEGIN{printf "%s drain, 1020 open, %d pending bytes: exit=%d %.2f s%s\n",v,p,r,e-s,(r==124?" (killed at limit)":"")}'
 [ $rc = 0 ] || return
 bash -c '. "$1"; status_open_decisions "$2"' _ "$OLD/bin/fm-classify-lib.sh" "$f" > "$W/$v.want"
 cmp <(tail -n +4 "$W/$v/state/.busy.open-decisions-cursor") "$W/$v.want" && echo "$v persisted open set equals the base whole-file fold ($(wc -l < "$W/$v.want") open)"; }
one new "$NEW" 300 & one old "$OLD" 60 & wait
