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
for lib in "$target"/*@cjcj/lib*@cjcj.a; do
    name=${lib##*/lib}
    libs+=(-L "$(dirname "$lib")" "-l${name%.a}")
done
cjc --import-path "$target" --test-only -p "$work" --no-sub-pkg -Woff unused -O2 \
    "${libs[@]}" --link-options "$root/runtime_shim/cjc_runtime_config.o $root/runtime_shim/libcjselfhost_support.a" \
    -o "$work/test"
"$work/test" --no-color
