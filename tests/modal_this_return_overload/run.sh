#!/usr/bin/env bash
# Usage: run.sh /absolute/cjc /fresh/output-dir
# A call whose callee returns `This` rebuilds the callee's function type with the receiver as result. The parameter
# modes must survive that: otherwise the argument of the selected `String @local!` overload is checked against a plain
# String and rejected with "mismatched types" (fountain f_base HashBuilder.append).
set -u
cjc=$1; out=$2; here=$(cd "$(dirname "$0")" && pwd); mkdir "$out" || exit 2
fail=0
for opt in -O0 -O2; do
  rc=0; "$cjc" $opt --experimental --enable-local-mode "$here/local_overload.cj" -o "$out/pos$opt" > "$out/pos$opt.log" 2>&1 || rc=$?
  got=
  if [ "$rc" = 0 ]; then got=$("$out/pos$opt" 2>&1) || rc=$?; fi
  if [ $rc = 0 ] && [ "$got" = "ililhpli" ]; then r=PASS; else r=FAIL; fail=1; fi
  echo "local_overload $opt rc=$rc stdout=[$got] want=[ililhpli] $r"
done
rc=0; "$cjc" --experimental --enable-local-mode "$here/neg_plain_only.cj" -o "$out/neg" > "$out/neg.log" 2>&1 || rc=$?
if [ $rc = 1 ] && grep -q "1 error generated" "$out/neg.log" && [ ! -e "$out/neg" ]; then r=PASS; else r=FAIL; fail=1; fi
echo "neg_plain_only rc=$rc want=1 $r"
exit $fail
