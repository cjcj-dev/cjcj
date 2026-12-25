// Builds the ABI v1 conformance stub with the host's real wasm32-js cjc (cached by input hash).
import { execFileSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { findNativeSdk } from './native_oracle_backend.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
export const STUB_SOURCE = path.resolve(here, '../abi_stub/abi_stub.cj');

export function buildAbiStub() {
  const home = findNativeSdk();
  if (!home) return null;
  const src = fs.readFileSync(STUB_SOURCE);
  const key = crypto.createHash('sha256').update(src).update(home).update('O0-v2').digest('hex').slice(0, 16);
  const dir = path.join(os.tmpdir(), 'cjc-abi-stub-' + key);
  if (!fs.existsSync(path.join(dir, 'cjc-compiler.wasm'))) {
    fs.mkdirSync(dir, { recursive: true });
    fs.copyFileSync(STUB_SOURCE, path.join(dir, 'abi_stub.cj'));
    execFileSync('bash', ['-c', 'source "$1/envsetup.sh" >/dev/null 2>&1; cd "$2"; cjc --target=wasm32-js --output-type=dylib -O0 --experimental --wasm-jspi --wasm-stack-switching abi_stub.cj -o cjc-compiler.wasm >/dev/null 2>&1', 'x', home, dir]);
  }
  return dir;
}
