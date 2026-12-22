#!/usr/bin/env bash
# Usage: run.sh /absolute/cjc /fresh/output-dir
# CHIR optimizations must keep the program's result: tail recursion with an accumulator (operand values, the order of
# effects, floats), TypeInfo.of<T>() called from a generic function, and arrays constructed inside try, whose constant
# out-of-bounds access is a compile error.
set -u
cjc=$1; out=$2; here=$(cd "$(dirname "$0")" && pwd); mkdir "$out" || exit 2
fail=0
report() { # name expected actual
  if [ "$3" = "$2" ]; then echo "$1 PASS"; else echo "$1 FAIL want=[$2] got=[$3]"; fail=1; fi
}
runs() { # name opt expected flags...
  local name=$1 opt=$2 want=$3; shift 3
  local d=$out/$name$opt; mkdir "$d"
  local got; got=$(cd "$d" && "$cjc" "$opt" "$@" "$here/$name.cj" -o a.out > cjc.log 2>&1 && ./a.out 2>&1 | paste -sd' '; echo "rc=${PIPESTATUS[0]}")
  report "$name $opt" "$want"$'\n'"rc=0" "$got"
}
rejects() { # name opt detail
  local d=$out/$1$2; mkdir "$d"
  local rc=0; (cd "$d" && "$cjc" "$2" "$here/$1.cj" -o a.out > cjc.log 2>&1) || rc=$?
  report "$1 $2" "rc=1 found" "rc=$rc $(grep -q 'array index is out of bounds' "$d/cjc.log" && grep -qF "$3" "$d/cjc.log" && echo found)"
}
for opt in -O0 -O2; do
  runs tail_recursion $opt "21 243 8 8 15 15 29 39 511 248 31 18 12"
  runs tail_recursion_flag $opt "105 1001003" --int-overflow wrapping
  runs tail_recursion_effects $opt "a1 a2 a3 4 81 1234 1 1234 out of bounds 9 b1 b2 b3 4 c1 c2 c3 10"
  runs tail_recursion_float $opt "1024.000000 -10000000000000000.000000 121.500000 1.750000"
  runs tail_recursion_float_flag $opt "1024.000000 2.500000" --int-overflow wrapping
  runs type_info $opt "true true true String"
  runs try_array_ok $opt "3 3 3 9"
  rejects try_array_oob $opt "array index 7 is past the end of array (which contains 1 elements)"
  rejects try_array_oob_expr $opt "array index 3 is past the end of array (which contains 3 elements)"
  rejects try_array_oob_let $opt "array index 3 is past the end of array (which contains 3 elements)"
done
exit $fail
