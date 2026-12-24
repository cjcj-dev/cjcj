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
"$compiler" "${flags[@]}" async-source.cj -o demo.wasm
"$node" --experimental-wasm-jspi check-class.mjs
"$compiler" "${flags[@]}" matrix.cj -o matrix.wasm
"$node" --experimental-wasm-jspi check-matrix.mjs
# Global imports need no provider asset.
"$compiler" --target=wasm32-js --output-type=dylib globals.cj -o globals.wasm
"$node" check-globals.mjs
"$compiler" "${flags[@]}" future.cj -o future.wasm
"$node" check-future.mjs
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
