#!/bin/bash
# Usage: run.sh <cjc> <scratch-dir>. `*_local.cj` cases use --enable-local-mode.
# `neg_*` cases must fail with exactly one distinct sema error containing their `// expect:` text;
# the others must exit with 0 and match any first-line `// output:` expectation.
# client/ is compiled without local mode against api.cj.
CJC=${1:?cjc}; OUT=${2:?scratch}; HERE=$(cd "$(dirname "$0")" && pwd)
rm -rf "$OUT"; mkdir -p "$OUT/api"; pass=0; fail=0
check() { # name source flags...
    local name=$1 src=$2 log="$OUT/$1.log" want output; shift 2
    want=$(sed -n '1s#^// expect: ##p' "$src")
    if "$CJC" "$@" "$src" --output-dir "$OUT" -o "$name" > "$log" 2>&1; then rc=0; else rc=$?; fi
    if [ -n "$want" ]; then
        if [ $rc -ne 0 ] && sed 's/\x1b\[[0-9;]*m//g' "$log" | grep -qF -- "$want" &&
            [ "$(sed 's/\x1b\[[0-9;]*m//g' "$log" | grep -c '^error')" -eq 1 ]; then ok=1; else ok=0; fi
    else
        output=$(sed -n '1s#^// output: ##p' "$src")
        if [ $rc -eq 0 ]; then "$OUT/$name" > "$OUT/$name.out" 2>&1; rc=$?; fi
        if [ $rc -eq 0 ] && { [ -z "$output" ] || printf '%s\n' "$output" | cmp -s - "$OUT/$name.out"; }; then
            ok=1
        else
            ok=0
        fi
    fi
    if [ $ok = 1 ]; then pass=$((pass + 1)); echo "PASS $name"; else fail=$((fail + 1)); echo "FAIL $name (rc=$rc)"; fi
}
for src in "$HERE"/*.cj; do
    name=$(basename "$src" .cj)
    case $name in
        *_local) check "$name" "$src" --experimental --enable-local-mode;;
        *) check "$name" "$src";;
    esac
done
if ! "$CJC" --experimental --enable-local-mode "$HERE/client/api.cj" --output-type=staticlib \
    --output-dir "$OUT/api" -o libapi.a > "$OUT/api.log" 2>&1; then
    fail=$((fail + 1))
    echo "FAIL api.cj"
fi
for src in "$HERE"/client/*.cj; do
    name=$(basename "$src" .cj); [ "$name" = api ] && continue
    check "client_$name" "$src" --import-path "$OUT/api" -L "$OUT/api" -l api
done
echo "pass=$pass fail=$fail"; [ $fail = 0 ]
