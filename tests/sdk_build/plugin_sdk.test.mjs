import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { repo } from '../../build/common.mjs';
import { installPluginSdk } from '../../build/lib/sdk-install.mjs';
import { sdkPlatform } from '../../build/lib/platforms.mjs';

test('the public plugin module and archive follow the host and WASI standard libraries', { skip: process.platform === 'win32' }, t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'plugin-sdk-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const platform = sdkPlatform();
  const tuples = [platform.tuple, 'wasm32_wasi_cjnative'];
  for (const tuple of tuples) {
    const std = path.join(root, 'modules', tuple, 'std');
    fs.mkdirSync(std, { recursive: true });
    fs.writeFileSync(path.join(std, 'std.core.cjo'), '');
  }
  const compiler = path.join(root, 'cjc');
  fs.writeFileSync(compiler, `#!/usr/bin/env node
    const fs = require('node:fs');
    const args = process.argv.slice(2);
    const dir = args.find(a => a.startsWith('--output-dir=')).slice(13);
    const target = args.find(a => a.startsWith('--target=')).slice(9);
    if (!fs.existsSync(args[args.indexOf('-p') + 1] + '/Model.cj')) process.exit(1);
    fs.writeFileSync(dir + '/cjcj.plugin.cjo', target);
    fs.writeFileSync(dir + '/' + args[args.indexOf('-o') + 1], target);
  `, { mode: 0o755 });
  installPluginSdk(repo, root, platform, process.env, { compiler });
  for (const [i, tuple] of tuples.entries()) {
    const triple = i === 0 ? platform.triple : 'wasm32-wasi';
    assert.equal(fs.readFileSync(path.join(root, 'modules', tuple, 'cjcj.plugin.cjo'), 'utf8'), triple);
    assert.equal(fs.readFileSync(path.join(root, 'lib', tuple, 'libcjcj.plugin.a'), 'utf8'), triple);
  }
});
