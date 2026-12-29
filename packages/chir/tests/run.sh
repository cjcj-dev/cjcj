#!/usr/bin/env bash
# Reuse the libraries exported by cjpm test -m packages/chir --no-run.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
target=${1:-"$root/target/release"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$here/PartialEscape_test.cj" "$here/../src/opt/ArenaOptTestHelper_test.cj" "$work/"
libs=()
for pkg in ast basic chir conditional_compilation flatbuffers incremental_compilation \
           lex macro_pkg mangle modules option parse sema utils; do
    for lib in "$target/${pkg}@cjcj"/lib*@cjcj.a; do
        [ -f "$lib" ] || continue
        name=${lib##*/lib}
        libs+=(-L "$(dirname "$lib")" "-l${name%.a}")
    done
done
cjc --import-path "$target" --test-only -p "$work" --no-sub-pkg -Woff unused -O2 \
    "${libs[@]}" --link-options "$root/runtime_shim/cjc_runtime_config.o $root/runtime_shim/libcjselfhost_support.a" \
    -o "$work/test"
"$work/test" --no-color
