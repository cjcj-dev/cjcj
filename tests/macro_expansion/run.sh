#!/usr/bin/env bash
# Linux x86-64. Usage: run.sh /absolute/bin/cjc /fresh/output-dir
set -eu
cjc=$1
here=$(cd "$(dirname "$0")" && pwd)
mkdir "$2"
cd "$2"
mkdir -p lib/m@acme
failed=0

check_compile() {
    local output=$1
    shift
    if "$cjc" "$@" -o "$output" && test -s "$output"; then
        echo "PASS $output"
    else
        echo "FAIL $output" >&2
        failed=1
    fi
}

# The consumer must discover the exact directory and library written by --compile-macro.
"$cjc" --dy-std --compile-macro "$here/mac.cj" --output-dir="$PWD/lib/m@acme/"
test -s lib/m@acme/lib-macro_m.macros@acme.so
check_compile libconsumer.a --dy-std -O2 --output-type=staticlib --import-path="$PWD/lib" "$here/use.cj"

# Nested declaration checks and std.ast expression parsing both need the caller's options.
flags=(-O2 --experimental --dy-std -Woff unused)
check_compile nested "${flags[@]}" --enable-local-mode --test "$here/nested.cj"
"$cjc" --dy-std --compile-macro "$here/check.cj" --output-dir="$PWD/lib/"
check_compile libexpr.a "${flags[@]}" --enable-local-mode --output-type=staticlib --import-path="$PWD/lib" "$here/expr.cj"

rc=0
"$cjc" "${flags[@]}" --test "$here/nested.cj" -o disabled >disabled.log 2>&1 || rc=$?
if [[ $rc != 1 ]] || ! grep -q 'local mode is disabled' disabled.log; then
    cat disabled.log
    echo "expected local mode to be disabled without --enable-local-mode" >&2
    exit 1
fi
echo "PASS disabled"
exit "$failed"
