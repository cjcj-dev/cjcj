#!/usr/bin/env bash
# Run with the rebuilt compiler, e.g. bash run.sh /path/to/cjc --runtime-abi=legacy-c
set -euo pipefail
src=$(cd "$(dirname "$0")" && pwd)
compiler=("$@")
if (( ! $# )); then compiler=(cjc); fi
if [[ ${compiler[0]} == */* ]]; then compiler[0]=$(realpath "${compiler[0]}"); fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

check_output() {
    CJCJ_CHIR_ARENA_VERIFY=1 "${compiler[@]}" "$level" "$src/$1.cj" -o "$1"
    actual=$(timeout 5 "./$1")
    if [[ $actual != "$2" ]]; then
        echo "$1 $level expected '$2', got '$actual'" >&2
        exit 1
    fi
    echo "$1 $level passed"
}

for level in -O0 -O2; do
    check_output closure_array 42
    check_output conditional_extend iface=222
    check_output raw_annotation ''
    check_output bounded_const 8256
    status=0
    # At -O2 the optimizer can turn the recursion into a loop before evaluation.
    limit=2
    if [[ $level == -O2 ]]; then limit=15; fi
    timeout "$limit" "${compiler[@]}" "$level" "$src/recursive_const.cj" -o spin >spin.log 2>&1 || status=$?
    if [[ $status != 1 ]] || ! grep -Eq 'constant evaluation exceeded .* (recursion depth|instructions)' spin.log; then
        cat spin.log >&2
        echo "recursive_const $level expected a const evaluation limit error, got exit $status" >&2
        exit 1
    fi
    echo "recursive_const $level passed"
done
