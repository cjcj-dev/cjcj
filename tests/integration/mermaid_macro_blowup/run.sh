#!/bin/sh
set -eu

compiler=${1:?compiler path}
out=${2:-/tmp/mermaid-macro-blowup}
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
mkdir -p "$out"

for opt in -O0 -O2; do
    dest="$out/${opt#-}"
    mkdir -p "$dest"
    timeout 60 "$compiler" "$here/main.cj" \
        --no-sub-pkg --output-dir="$dest" "$opt" \
        --output-type=staticlib -o=libmermaid_macro_blowup.a \
        --profile-compile-time --profile-compile-memory
done
