#!/usr/bin/env bash
# Usage: run.sh /absolute/cjc /fresh/output-dir
# Inheritance checks shared with the official compiler (src/Sema/InheritanceChecker): properties are compared by
# instantiated type and only with the overload of the same mode, default detection covers property accessors, and an
# override may not weaken the local mode of the return type. Negative cases check the exact number of errors.
set -u
cjc=$1; out=$2; here=$(cd "$(dirname "$0")" && pwd); mkdir "$out" || exit 2
fail=0; pass=0; total=0
local_flags=(--experimental --enable-local-mode)
note() { echo "$*" | tee -a "$out/summary.txt"; }
plain() { sed 's/\x1b\[[0-9;]*m//g' "$1"; }
crashed() { grep -q -e "An exception has occurred" -e "IllegalStateException" -e "Segmentation fault" "$1"; }
pos() { # name arm expected-stdout cjc-flags...
  local name=$1 arm=$2 want=$3; shift 3
  local tag="${name}_${arm}" rc=0 r=NA ok=1 got=""
  total=$((total + 1))
  (cd "$out" && "$cjc" "$@" "$here/$name.cj" -o "$out/$tag" > "$out/$tag.log" 2>&1) || rc=$?
  [ "$rc" = 0 ] || ok=0
  crashed "$out/$tag.log" && ok=0
  if [ "$rc" = 0 ]; then
    r=0; (cd "$out" && "./$tag") > "$out/$tag.run.log" 2>&1 || r=$?
    got=$(cat "$out/$tag.run.log"); [ "$r" = 0 ] || ok=0; [ "$got" = "$want" ] || ok=0
  fi
  if [ $ok = 1 ]; then pass=$((pass + 1)); else fail=1; fi
  note "$tag compile rc=$rc run rc=$r stdout=[$got] want=[$want] $([ $ok = 1 ] && echo PASS || echo FAIL)"
  [ "$rc" = 0 ] || plain "$out/$tag.log" | grep "error" | head -3 | sed 's/^/    /' | tee -a "$out/summary.txt"
}
neg() { # [errors=N] [also=diagnostic] name arm exact-diagnostic cjc-flags... (N identical diagnostics, default 1, and one `also`)
  local name=$1 arm=$2 diag=$3; shift 3
  local tag="${name}_${arm}" rc=0 ok=1
  total=$((total + 1))
  (cd "$out" && "$cjc" "$@" "$here/$name.cj" -o "$out/$tag" > "$out/$tag.log" 2>&1) || rc=$?
  [ "$rc" = 1 ] || ok=0
  local n=${errors:-1} all=${errors:-1} s=
  if [ -n "${also:-}" ]; then all=$((n + 1)); [ "$(plain "$out/$tag.log" | grep -cxF "error: $also")" = 1 ] || ok=0; fi
  [ "$all" = 1 ] || s=s
  [ "$(plain "$out/$tag.log" | grep -cxF "error: $diag")" = "$n" ] || ok=0
  plain "$out/$tag.log" | grep -qxF "$all error$s generated, $all error$s printed." || ok=0
  crashed "$out/$tag.log" && ok=0
  [ -e "$out/$tag" ] && ok=0
  if [ $ok = 1 ]; then pass=$((pass + 1)); else fail=1; fi
  note "$tag compile rc=$rc want=1 diag=[$diag] $([ $ok = 1 ] && echo PASS || echo FAIL)"
  [ $ok = 1 ] || plain "$out/$tag.log" | grep "error" | head -4 | sed 's/^/    /' | tee -a "$out/summary.txt"
}
type_diff="The type of the override/implement property must be the same"
return_diff="return type of 'f' is not identical or not a subtype of the overridden/redefined/implement function"
pos prop_generic_super local "1 2 3 4" "${local_flags[@]}"
pos prop_generic_super default "1 2 3 4"
also="class 'D' missing abstract modifier, otherwise abstract function or property should be implemented" \
  neg neg_prop_generic_super local "$type_diff" "${local_flags[@]}"
pos prop_mode_overload local "4 6 7" "${local_flags[@]}"
neg neg_prop_mut local "property 'x' should be immutable" "${local_flags[@]}"
neg neg_prop_overload_type local "$type_diff" "${local_flags[@]}"
neg neg_prop_overload_missing local "class 'C' missing abstract modifier, otherwise abstract function or property should be implemented" "${local_flags[@]}"
neg neg_prop_type_conflict local "type of the inherited property members 'x' are not identical and not in subtype relation" "${local_flags[@]}"
neg neg_modal_default_conflict local "interface function 'f' must be implemented in 'Bad'" "${local_flags[@]}"
pos modal_prop_default local "3 4" "${local_flags[@]}"
neg neg_modal_prop_default local "interface property 'p' must be implemented in 'N'" "${local_flags[@]}"
neg neg_prop_extended_default local "cannot override property 'p' in extend of supertype" "${local_flags[@]}"
neg neg_extend_interface local "extending type 'Interface-G' is not allowed" "${local_flags[@]}"
pos return_mode local "9 9 9" "${local_flags[@]}"
neg neg_return_mode_local local "$return_diff" "${local_flags[@]}"
neg neg_return_mode_half local "$return_diff" "${local_flags[@]}"
neg neg_return_mode_copy local "$return_diff" "${local_flags[@]}"
errors=2 neg neg_return_mode_merge local "$return_diff" "${local_flags[@]}"
note "TOTAL $pass/$total $([ $fail = 0 ] && echo PASS || echo FAIL)"
exit $fail
