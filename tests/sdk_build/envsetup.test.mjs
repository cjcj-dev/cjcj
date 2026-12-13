import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { sdkPlatform } from '../../build/lib/platforms.mjs';
import { installEnvsetup, patchEnvsetupContent } from '../../build/lib/sdk-install.mjs';
import { scrubEnvsetupStdx } from '../../build/package/layout.mjs';

function install(t, platform) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'sdk with spaces-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const sdk = fs.realpathSync(dir);
  installEnvsetup(sdk, platform);
  return sdk;
}

const unix = { skip: process.platform === 'win32' };
for (const key of ['linux-x64', 'linux-aarch64', 'darwin-x64', 'darwin-arm64', 'windows-x64']) {
  test(key + ' envsetup.sh relocates and replaces a previous SDK on repeated activation', unix, t => {
    const platform = sdkPlatform(key);
    const sdk = install(t, platform);
    const tuple = platform.tuple;
    const win = platform.os === 'win32';
    const mac = platform.os === 'darwin';
    const bin = ['bin', 'tools/bin'];
    const libs = ['runtime/lib/' + tuple, 'lib/' + tuple];
    if (mac) {
      libs.push('third_party/llvm/lib', 'third_party/python/lib');
      for (const name of ['xattr', 'codesign', 'xcrun']) {
        fs.writeFileSync(path.join(sdk, name), '#!/bin/sh\necho /test/MacOSX.sdk\n', { mode: 0o755 });
      }
    }
    if (win) {
      scrubEnvsetupStdx(sdk);
      bin.push('tools/lib', ...libs, 'third_party/llvm/bin', 'third_party/python');
    }
    const env = {
      HOME: sdk,
      CANGJIE_HOME: '/old sdk/',
      PATH: '/old sdk/bin:' + sdk + ':/usr/bin:/bin:' + sdk + '/.cjpm/bin',
      LD_LIBRARY_PATH: '/old sdk/lib:/keep',
    };
    const file = path.join(sdk, 'envsetup.sh');
    const link = path.join(sdk, 'activate');
    fs.symlinkSync('envsetup.sh', link);
    const result = spawnSync('bash', ['-euc', [
      // macOS may strip inherited DYLD variables when starting /bin/bash.
      'export DYLD_FALLBACK_LIBRARY_PATH="/old sdk/lib:/keep" DYLD_LIBRARY_PATH="/old sdk/lib:/other"',
      'source "$1"',
      'source "$1"',
      'printf "%s\\n" "$CANGJIE_HOME" "$PATH" "$LD_LIBRARY_PATH" "$DYLD_FALLBACK_LIBRARY_PATH" "$DYLD_LIBRARY_PATH" "${SDKROOT-}"',
    ].join('\n'), '_', link], { env, encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
    const [home, search, ld, fallback, dyld, sdkroot] = result.stdout.split('\n');
    assert.equal(home, sdk);
    const resolve = dir => path.join(sdk, dir);
    assert.deepEqual(search.split(':'), [...bin.map(resolve), sdk, '/usr/bin', '/bin', resolve('.cjpm/bin')]);
    if (!win) assert.deepEqual((mac ? fallback : ld).split(':'), [...libs.map(resolve), resolve('tools/lib'), '/keep']);
    if (mac) {
      assert.equal(dyld, '/other');
      assert.equal(sdkroot, '/test/MacOSX.sdk');
    }
    assert.equal(spawnSync('bash', [file]).status, 1);
  });
}

test('Linux envsetup tolerates unset loader paths in strict POSIX sh', unix, t => {
  const sdk = install(t, sdkPlatform('linux-x64'));
  const result = spawnSync('sh', ['-euc', '. ./envsetup.sh; echo "$LD_LIBRARY_PATH"'], {
    cwd: sdk, env: { HOME: sdk, PATH: '/usr/bin:/bin', CANGJIE_HOME: '/old' }, encoding: 'utf8',
  });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout.trim(), sdk + '/runtime/lib/linux_x86_64_cjnative:' +
    sdk + '/lib/linux_x86_64_cjnative:' + sdk + '/tools/lib');
});

test('Linux envsetup resolves a relative source in zsh', unix, t => {
  if (spawnSync('zsh', ['--version']).error?.code === 'ENOENT') {
    t.skip('zsh unavailable');
    return;
  }
  const sdk = install(t, sdkPlatform('linux-x64'));
  const result = spawnSync('zsh', ['-feuc', 'source "$1/envsetup.sh"; print -r -- "$CANGJIE_HOME"', '_',
    path.basename(sdk)], { cwd: path.dirname(sdk), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout.trim(), sdk);
});

test('Windows envsetup handles unset and empty PATH before and after stdx removal', unix, t => {
  const win = sdkPlatform('windows-x64');
  const sdk = install(t, win);
  const file = path.join(sdk, 'envsetup.sh');
  const dirs = ['bin', 'tools/bin', 'tools/lib', 'runtime/lib/' + win.tuple, 'lib/' + win.tuple,
    'third_party/llvm/bin', 'third_party/python'];
  for (const scrubbed of [false, true]) {
    if (scrubbed) scrubEnvsetupStdx(sdk);
    const stdx = scrubbed ? [] : ['stdx/' + win.tuple + '/dynamic/stdx'];
    const expected = [...dirs, ...stdx, '.cjpm/bin'].map(dir => path.join(sdk, dir));
    for (const init of ['unset PATH', 'PATH=']) {
      const result = spawnSync('bash', ['-c', [
        'set -euo pipefail',
        init,
        'source "$1"',
        'printf "%s" "$PATH"',
      ].join('\n'), '_', file], { env: { HOME: sdk }, encoding: 'utf8' });
      assert.equal(result.status, 0, result.stderr);
      assert.deepEqual(result.stdout.split(':'), expected);
    }
  }
});

test('Windows cmd and PowerShell resolve the script directory and ship all DLL paths', t => {
  const win = sdkPlatform('windows-x64');
  const sdk = install(t, win);
  scrubEnvsetupStdx(sdk);
  for (const ext of ['bat', 'ps1']) {
    const script = fs.readFileSync(path.join(sdk, 'envsetup.' + ext), 'utf8');
    assert.match(script, ext === 'bat' ? /CANGJIE_HOME=%~dp0/ :
      /\$env:CANGJIE_HOME = Split-Path -Parent \$MyInvocation\.MyCommand\.Definition/);
    assert.doesNotMatch(script, /@tuple@|stdx|(?<!\r)\n/);
    for (const dir of ['runtime\\lib\\' + win.tuple, 'lib\\' + win.tuple, 'tools\\bin', 'tools\\lib',
      'third_party\\llvm\\bin', 'third_party\\python', '.cjpm\\bin']) {
      assert.ok(script.includes(dir), ext + ' missing ' + dir);
    }
  }
});

test('Windows envsetup normalizes mixed line endings to CRLF', () => {
  const win = sdkPlatform('windows-x64');
  for (const ext of ['bat', 'ps1']) {
    assert.equal(patchEnvsetupContent(ext, '@tuple@\r\nnext\n', win), win.tuple + '\r\nnext\r\n');
  }
});

test('envsetup rejects incomplete templates and unsupported extensions', () => {
  const win = sdkPlatform('windows-x64');
  for (const ext of ['sh', 'bat', 'ps1'])
    assert.throws(() => patchEnvsetupContent(ext, 'unknown', win), /unexpected envsetup/);
  assert.throws(() => patchEnvsetupContent('cmd', '', win), /unsupported envsetup/);
});
