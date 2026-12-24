#!/usr/bin/env bash
# Usage: run.sh /absolute/cjc /fresh/output-dir
# Barrier selection by owner mode: a region owner keeps heap referents alive through direct and inline demode fields,
# a heap owner uses the ordinary barrier, and Sema rejects every source form that stores a local value in a plain owner.
set -u
cjc=$1; out=$2; here=$(cd "$(dirname "$0")" && pwd); mkdir "$out" || exit 2
fail=0
want="region=0 heap=0"
for opt in -O0 -O2; do
  rc=0; "$cjc" $opt --experimental --enable-local-mode "$here/region_owner.cj" -o "$out/pos$opt" > "$out/pos$opt.log" 2>&1 || rc=$?
  got=
  if [ "$rc" = 0 ]; then got=$("$out/pos$opt" 2>&1) || rc=$?; fi
  if [ $rc = 0 ] && [ "$got" = "$want" ]; then r=PASS; else r=FAIL; fail=1; fi
  echo "region_owner $opt rc=$rc stdout=[$got] want=[$want] $r"
done
reject() { # name, message, count
  rc=0; "$cjc" --diagnostic-format=noColor --experimental --enable-local-mode "$here/$1.cj" -o "$out/$1" > "$out/$1.log" 2>&1 || rc=$?
  n=$(grep -c "^error: $2" "$out/$1.log")
  if [ $rc = 1 ] && [ "$n" = "$3" ] && [ ! -e "$out/$1" ]; then r=PASS; else r=FAIL; fail=1; fi
  echo "$1 rc=$rc errors=$n want=$3 $r"
}
reject neg_plain_field "mismatched types" 5
reject neg_modal_member "unexpected modal type here" 3
exit $fail
