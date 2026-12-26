#!/bin/sh
set -eu

baseline=${1:?baseline compiler path}
fixed=${2:?fixed compiler path}
out=${3:-/tmp/mermaid-macro-r2g}
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
source="$out/generated.cj"
mkdir -p "$out"

{
    printf '%s\n' 'import std.unittest.*' 'import std.unittest.testmacro.*' '' '@Test' 'class MermaidMacroBlowupRegression {'
    i=0
    while [ "$i" -lt 4096 ]; do
        printf '    @TestCase\n    func case%04d() { @Expect(1, 1) }\n' "$i"
        i=$((i + 1))
    done
    printf '%s\n' '}'
} > "$source"

run_one() {
    name=$1
    compiler=$2
    dest="$out/$name"
    mkdir -p "$dest"
    set +e
    /usr/bin/time -v timeout "${R2G_TIMEOUT:-60}" "$compiler" "$source" \
        --no-sub-pkg --output-dir="$dest" -O2 \
        --output-type=staticlib -o=libmermaid_macro_blowup.a \
        --profile-compile-time --profile-compile-memory \
        >"$dest/compile.log" 2>&1
    rc=$?
    set -e
    LAST_RC=$rc
    printf '%s rc=%s\n' "$name" "$rc" | tee "$dest/result"
    return 0
}

run_one baseline "$baseline"
run_one fixed "$fixed"
[ "$LAST_RC" -eq 0 ]
