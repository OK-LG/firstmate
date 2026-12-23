#!/usr/bin/env bash
# Random adversarial logs folded over random append splits: base vs change vs whole-file, untimed and timed.
# usage: fold-differential.sh <change-root> <base-root> <workdir> <seed> <cases>
NEW=$1 OLD=$2 W=$3; RANDOM=$4; mkdir -p "$W"; bad=0 folds=0 nonempty=0
keys=(a a-b a_b a.b a_hb a_ub a__b a-_b A 1 default 'bad key' '../x' '$(id)' '')
runlib() { bash -c '. "$1"; status_open_decisions_incremental "$2" "" "$3"' _ "$1/bin/fm-classify-lib.sh" "$2" "$3"; }
for ((c=0;c<$5;c++)); do for v in old new; do mkdir -p "$W/$c$v"; printf 'kind=%s\n' $([ $((c%3)) = 0 ] && echo scout || echo ship) > "$W/$c$v/t.meta"; : > "$W/$c$v/t.status"; done
 for ((r=0;r<4;r++)); do
  t=; n=$((RANDOM%12)); for ((i=0;i<n;i++)); do k=${keys[RANDOM%15]}
   case $((RANDOM%12)) in 0|1|2) l="needs-decision [key=$k]: q$i * ? \\n	tab";; 3|4) l="blocked [key=$k]: b$i";; 5|6) l="resolved [key=$k]: r";; 7) l="blocked: keyless $i";; 8) l="working: w";; 9) l="captain-held [key=$k]: until 2026-12-30";; 10) l="";; 11) [ $((RANDOM%3)) = 0 ] && l="done: PR ready" || l="resolved: keyless";; esac
   t+=$l$'\n'; done
  for v in old new; do printf %s "$t" >> "$W/$c$v/t.status"; done
  for m in '' timed; do o=$(runlib "$OLD" "$W/${c}old/t.status" "$m" 2>&1); w=$(runlib "$NEW" "$W/${c}new/t.status" "$m" 2>&1); folds=$((folds+1)); [ -z "$w" ] || nonempty=$((nonempty+1))
   [ "$o" = "$w" ] || { bad=$((bad+1)); echo "MISMATCH case $c round $r mode '$m'"; diff <(echo "$o") <(echo "$w"); }
   s=.t.open-decisions-cursor${m:+.timed}; cmp -s <(grep -av ^ident= "$W/${c}old/$s") <(grep -av ^ident= "$W/${c}new/$s") || { bad=$((bad+1)); echo "CURSOR MISMATCH $c $r $m"; }; done
  x=$(bash -c '. "$1"; status_open_decisions "$2"' _ "$OLD/bin/fm-classify-lib.sh" "$W/${c}new/t.status"); y=$(runlib "$NEW" "$W/${c}new/t.status" '')
  [ "$x" = "$y" ] || { bad=$((bad+1)); echo "WHOLE-FILE MISMATCH $c $r"; }
 done; done; echo "seed $4: folds=$folds nonempty=$nonempty mismatches=$bad"
