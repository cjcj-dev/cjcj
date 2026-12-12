#!/usr/bin/env bash
# Real compiler front-end fixtures; the stub packages do not validate Darwin execution.
set -eu
ulimit -c 0
suite=${1:?expected cpointer, init_nil or regcomp}
shift
case "$suite" in
    cpointer) cases=(cpointer mirror impl strings negative control) ;;
    init_nil) cases=(mirror) ;;
    regcomp) cases=(constructors members broken cache control) ;;
    *) echo "Unknown ObjC suite: $suite" >&2; exit 2 ;;
esac
compiler=$(realpath "${1:?compiler ELF}")
work=$(realpath -m "${2:?evidence directory}")
script_dir=$(cd "$(dirname "$0")" && pwd)
fixtures="$script_dir/$suite"
test_filter=${3:-.*}
stub_modules=${4:-}
: "${CANGJIE_HOME:?private SDK required}"
mkdir -p "$work/import/objc" "$work/source"
cp "$script_dir/stubs/"*.cj "$fixtures/"*.cj "$work/source/"
# Stage shared inputs under the filenames expected by each AST verifier.
if [[ $suite == regcomp ]]; then
    cp "$script_dir/cpointer/impl.cj" "$work/source/constructors.cj"
    cp "$script_dir/cpointer/control.cj" "$work/source/"
fi
sha256sum "$compiler" "$work/source/"*.cj > "$work/inputs.sha256"
uptime > "$work/load-before"
taskset -pc $$ > "$work/cpus"
compile_stub() {
    local name=$1
    set +e
    "$compiler" "$work/source/$name.cj" --import-path "$work/import" \
        --output-type=staticlib --output-dir "$work/import/objc" -o "$name.a" \
        --diagnostic-format=noColor > "$work/$name.log" 2>&1
    local rc=$?
    echo "$rc" > "$work/$name.rc"
    set -e
    return "$rc"
}
if [ -n "$stub_modules" ]; then
    cp -a "$stub_modules/." "$work/import/"
    printf 'reused physical copies from %s\n' "$stub_modules" > "$work/stub-origin.txt"
else
    compile_stub internal
    compile_stub lang
fi
sha256sum "$work/import/objc/"*.cjo >> "$work/inputs.sha256"
compile_fixture() {
    local name=$1
    mkdir -p "$work/$name"
    set +e
    (cd "$work/$name" && "$compiler" "$work/source/$name.cj" --import-path "$work/import" \
        --output-type=staticlib --emit-chir=raw --dump-ast --diagnostic-format=noColor \
        -o "$work/$name/result") > "$work/$name/compiler.log" 2>&1
    echo "$?" > "$work/$name/compiler.rc"
}
for name in "${cases[@]}"; do compile_fixture "$name" & done
wait
uptime > "$work/load-after"

python3 "$script_dir/objc_${suite}_assert.py" "$work" --filter "$test_filter"
