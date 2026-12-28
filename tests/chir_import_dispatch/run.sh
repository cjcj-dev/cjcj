#!/usr/bin/env bash
# Usage: run.sh /absolute/cjc /fresh/output-dir
set -eu
cjc=$1
src=$(cd "$(dirname "$0")" && pwd)
mkdir "$2"
out=$(cd "$2" && pwd)

check() {
    local name=$1 expected=$2
    shift 2
    "$cjc" "$opt" "$src/$name.cj" "$@" -o "$name" > "$name.log" 2>&1 ||
        { cat "$name.log"; return 1; }
    local got
    got=$(./"$name") || return 1
    echo "$name $opt stdout=[$got] expected=[$expected]"
    [[ "$got" == "$expected" ]]
}

failed=0
for opt in -O0 -O2; do
    mkdir "$out/$opt"
    cd "$out/$opt"
    check compound 42 || failed=1
    "$cjc" "$opt" "$src/lib.cj" --output-type=staticlib -o liblib.a
    # Separate consumers keep the getter and its internal helper unused in write.
    check write 3 -L . -llib || failed=1
    check read 42 -L . -llib || failed=1
    check string_pattern $'known\nepux' -L . -llib || failed=1
done
exit "$failed"
