#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$here"/*.cj "$here"/*.mjs "$work/"
cd "$work"
compiler=${CJC:-cjc}
node=${NODE:-node}
flags=(--target=wasm32-js --output-type=dylib --wasm-js-asset host.mjs)
# Package optimization starts at -O2, so every level has to keep the functions only JavaScript calls.
for opt in -O0 -O1 -O2 -O3 -Os -Oz; do
    echo "== $opt"
    "$compiler" "${flags[@]}" "$opt" async-source.cj -o demo.wasm
    "$node" --experimental-wasm-jspi check-class.mjs
    "$compiler" "${flags[@]}" "$opt" matrix.cj -o matrix.wasm
    "$node" --experimental-wasm-jspi check-matrix.mjs
    # Global imports need no provider asset.
    "$compiler" --target=wasm32-js --output-type=dylib "$opt" globals.cj -o globals.wasm
    "$node" check-globals.mjs
    "$compiler" "${flags[@]}" "$opt" future.cj -o future.wasm
    "$node" check-future.mjs
    "$compiler" "${flags[@]}" "$opt" interfaces.cj -o interfaces.wasm
    "$node" check-interfaces.mjs
done
# Every boundary type in every shape has to behave the same at -O0, -O2 and -Oz.
CJC=$compiler NODE=$node "$node" "$here/matrix_differential/run.mjs"
"$compiler" --target=wasm32-js --output-type=staticlib dep.cj -o libarithmetic.a
"$compiler" --target=wasm32-js --output-type=dylib -L. -larithmetic client.cj -o client.wasm
"$node" --input-type=module <<'JS'
import assert from 'node:assert/strict';
import {load} from './client.mjs';
const api = await load({initial:128});
assert.equal(api.fromArchive(38),42);
assert.equal(api.twice(8),16);
api.dispose();
JS
if command -v tsc >/dev/null; then
    tsc --strict --noEmit --module NodeNext --lib ESNext,DOM *.d.mts
fi
"${THREAD_CJC:-$compiler}" "${flags[@]}" --wasm-threads async-source.cj -o demo.wasm
"$node" --experimental-wasm-jspi check-class.mjs --threads
