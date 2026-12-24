#!/usr/bin/env bash
# Usage: run.sh /absolute/path/to/cjc /fresh/output-dir
set -eu
cjc=${1:?compiler}
here=$(cd "$(dirname "$0")" && pwd)
mkdir "${2:?output directory}"
out=$(cd "$2" && pwd)

annotation() {
    export LD_LIBRARY_PATH="$PWD:${LD_LIBRARY_PATH:-}"
    "$cjc" --dy-std --output-type=dylib "$here/annotation/dep.cj" -o libdep.so
    "$cjc" --dy-std --compile-macro "$here/annotation/use.cj" -L . -ldep --import-path . --apc=4
    test -s lib-macro_use.so
}

qualified() {
    # CJPM stores organization-qualified macro libraries beside their CJOs.
    mkdir example@demo
    "$cjc" --dy-std --compile-macro "$here/qualified/qualified.cj" --output-dir "$PWD/example@demo"
    "$cjc" --dy-std "$here/qualified/client.cj" --import-path "$PWD" \
        --output-type=obj --compile-target=dylib -o client.o
    test -s client.o
}

logbase() {
    # A private static field referenced by an exported default must have a valid declaration ID.
    local flags=(-O2 -Woff unused --dy-std --experimental --enable-local-mode --output-type=obj --compile-target=dylib)
    "$cjc" "${flags[@]}" "$here/logbase/producer.cj" -o producer.o
    "$cjc" "${flags[@]}" "$here/logbase/consumer.cj" -o tiny.o
    test -s tiny.o
}

symlink() {
    cp -R "$here/symlink/pkg" .
    ln -s pkg ref
    for dir in pkg ref; do
        mkdir "$dir.out"
        "$cjc" -O2 --output-type=staticlib -p "$PWD/$dir" -o "$PWD/$dir.out/tiny.a"
        # Empty package scans can exit successfully without producing either file.
        test -s "$dir.out/tiny.a"
        test -s "$dir.out/tiny.cjo"
    done
}

constructor() {
    for src in typed tiny; do
        "$cjc" --experimental --enable-local-mode -O2 --output-type=staticlib "$here/local/$src.cj" -o "$src.a"
        test -s "$src.a"
    done
}

receiver() {
    # Observe which constructor was selected for untyped, explicit and typed calls.
    "$cjc" --experimental --enable-local-mode -O2 "$here/local/receiver.cj" -o receiver
    ./receiver
}

generic() {
    # The local overload forwards to the half-local overload with the same type arguments.
    local flags=(-O2 --experimental --enable-local-mode --dy-std)
    export LD_LIBRARY_PATH="$PWD:${LD_LIBRARY_PATH:-}"
    "$cjc" "${flags[@]}" --output-type=dylib "$here/generic/forms.cj" -o libforms.so
    "$cjc" "${flags[@]}" --import-path . -L . -lforms "$here/generic/client.cj" -o client
    ./client
}

failed=0
for name in annotation logbase symlink constructor receiver qualified generic; do
    mkdir "$out/$name"
    set +e
    (set -ex; cd "$out/$name"; "$name") >"$out/$name.log" 2>&1
    rc=$?
    set -e
    if ((rc)); then
        echo "FAIL $name (see $out/$name.log)"
        failed=1
    else
        echo "PASS $name"
    fi
done
exit "$failed"
