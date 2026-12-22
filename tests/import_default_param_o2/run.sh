#!/usr/bin/env bash
# Usage: run.sh /absolute/cjc /fresh/output-dir
# Importing a generic class at -O2 must declare each default parameter function once, whether or not its body is imported.
set -u
cjc=$1; out=$2; here=$(cd "$(dirname "$0")" && pwd); mkdir "$out" && out=$(cd "$out" && pwd) || exit 2
fail=0
for opt in -O0 -O2; do
  d=$out/o$opt; mkdir "$d"; cd "$d" || exit 2
  rc=0; "$cjc" $opt "$here/lib.cj" --output-type=staticlib -o liblib.a > lib.log 2>&1 &&
    "$cjc" $opt "$here/use.cj" -L . -llib -o use > use.log 2>&1 || rc=$?
  got=
  if [ "$rc" = 0 ]; then got=$(./use 2>&1) || rc=$?; fi
  if [ $rc = 0 ] && [ "$got" = "42" ]; then r=PASS; else r=FAIL; fail=1; fi
  echo "import_default_param $opt rc=$rc stdout=[$got] want=[42] $r"
done
exit $fail
