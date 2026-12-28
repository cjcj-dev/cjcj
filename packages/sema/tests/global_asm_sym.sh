#!/usr/bin/env bash
# Exercise real relocations for Cangjie, C, foreign, global and static targets.
set -euo pipefail
if [[ $(uname -sm) != 'Linux x86_64' ]]; then
    echo "Skipping x86-64 ELF globalAsm test"
    exit 0
fi

src=$(cd "$(dirname "$0")" && pwd)/global_asm_sym.cj
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CJC:-cjc}" "$src" -O0 -o "$work/probe"
"$work/probe" > "$work/actual"
diff -u <(printf '%s\n' 57 58 59 123 456) "$work/actual"
