#!/usr/bin/env bash
# Usage: run.sh /absolute/cjc /fresh/output-dir
# Pool.close is specialized in the importing package, but Pool.destroy is not: its body needs package base, which
# use.cj does not import. The omitted default argument must still find destroy through the instantiated receiver.
set -u
cjc=$1; out=$2; here=$(cd "$(dirname "$0")" && pwd); mkdir "$out" && out=$(cd "$out" && pwd) || exit 2
fail=0
for opt in "-O0" "-O2" "-O2 -g"; do
  d=$out/o${opt// /}; mkdir "$d"; cd "$d" || exit 2
  rc=0
  "$cjc" $opt "$here/base.cj" --output-type=staticlib -o libbase.a > base.log 2>&1 &&
    "$cjc" $opt "$here/lib.cj" --output-type=staticlib -o liblib.a > lib.log 2>&1 &&
    "$cjc" $opt "$here/use.cj" -L . -llib -lbase -o use > use.log 2>&1 || rc=$?
  got=
  if [ "$rc" = 0 ]; then got=$(./use 2>&1 | tr '\n' ' '; exit "${PIPESTATUS[0]}") || rc=$?; fi
  if [ "$rc" = 0 ] && [ "$got" = "destroy 1 " ]; then r=PASS; else r=FAIL; fail=1; fi
  echo "import_generic_default_arg $opt rc=$rc stdout=[$got] want=[destroy 1 ] $r"
done
exit $fail
