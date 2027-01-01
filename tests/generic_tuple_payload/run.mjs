#!/usr/bin/env node
import assert from 'node:assert/strict';
import path from 'node:path';
import { ensureDir, repo, run, runCapture } from '../../build/common.mjs';
import { cleanSdkEnvironment } from '../../build/lib/environment.mjs';

const args = process.argv.slice(2);
const help = args.includes('--help');
if (help || args.length !== 2) {
  console.log('usage: python3 tests/run.py generic_tuple_payload SDK OUT');
  process.exit(help ? 0 : 1);
}
const [sdk, cwd] = args.map(arg => path.resolve(arg));
ensureDir(cwd);
const opts = { cwd, env: cleanSdkEnvironment(sdk, 'linux-x64') };
const binary = path.join(cwd, 'tuple');
run(path.join(sdk, 'bin/cjc'), [path.join(repo, 'tests/generic_tuple_payload/main.cj'),
  '-O2', '--int-overflow=wrapping', '--no-sub-pkg', '-o', binary], opts);
const output = runCapture(binary, [], opts).trim();
assert.equal(output, 'concrete ok\ngeneric ok\nentry ok');
console.log(output);
