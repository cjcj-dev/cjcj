import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {fileURLToPath, pathToFileURL} from 'node:url';
import * as common from '../../build/common.mjs';

const buildDir = path.join(common.repo, 'build');

test('repo and loadPins resolve the checkout and build/pins.json', () => {
  assert.ok(fs.existsSync(path.join(common.repo, 'build', 'pins.json')));
  assert.ok(fs.existsSync(path.join(common.repo, '.github', 'workflows', 'ci.yml')));
  const pins = JSON.parse(fs.readFileSync(path.join(buildDir, 'pins.json'), 'utf8'));
  assert.deepEqual(common.loadPins(), pins);
});

test('parseCliArgs handles inline values, flags, positionals and repeatable options', () => {
  assert.deepEqual(
    common.parseCliArgs(['--a', '1', '--flag', '--c=x=y', 'pos', '--override', 'r=1', '--override=s=2', '--cross-dir', 'd']),
    {_: ['pos'], a: '1', flag: true, c: 'x=y', override: ['r=1', 's=2'], 'cross-dir': ['d']},
  );
  assert.deepEqual(common.parseCliArgs(['--x', '--y', 'v']), {_: [], x: true, y: 'v'});
  assert.throws(() => common.parseCliArgs(['--a', '1', '--a', '2']), /duplicate --a/);
});

test('run and runCapture throw on non-zero exit and runCapture returns stdout', () => {
  const script = (code) => ['-e', code];
  assert.equal(common.runCapture(process.execPath, script("process.stdout.write('captured')")), 'captured');
  assert.throws(() => common.run(process.execPath, script('process.exit(3)')), / exited 3$/);
  assert.throws(() => common.runCapture(process.execPath, script('process.exit(4)')), / exited 4$/);
});

test('appendGithubEnv and appendGithubPath append single lines and reject multi-line values', (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'build-lib-'));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  const envFile = path.join(dir, 'env');
  const pathFile = path.join(dir, 'path');
  const saved = {GITHUB_ENV: process.env.GITHUB_ENV, GITHUB_PATH: process.env.GITHUB_PATH};
  t.after(() => {
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  });
  process.env.GITHUB_ENV = envFile;
  process.env.GITHUB_PATH = pathFile;
  common.appendGithubEnv('KEY', 'value');
  common.appendGithubPath('/opt/tool/bin');
  assert.equal(fs.readFileSync(envFile, 'utf8'), 'KEY=value\n');
  assert.equal(fs.readFileSync(pathFile, 'utf8'), '/opt/tool/bin\n');
  assert.throws(() => common.appendGithubEnv('KEY', 'a\nb'), /multiline/);
  delete process.env.GITHUB_ENV;
  common.appendGithubEnv('IGNORED', 'value');
  assert.equal(fs.readFileSync(envFile, 'utf8'), 'KEY=value\n');
});

test('all static new URL(..., import.meta.url) paths under build/ resolve to existing files', () => {
  const walk = (dir) => {
    const out = [];
    for (const entry of fs.readdirSync(dir, {withFileTypes: true})) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) out.push(...walk(full));
      else if (entry.name.endsWith('.mjs')) out.push(full);
    }
    return out;
  };
  let checked = 0;
  for (const file of walk(buildDir)) {
    const source = fs.readFileSync(file, 'utf8');
    const fileUrl = pathToFileURL(file);
    for (const match of source.matchAll(/new URL\(\s*'([^']+)'\s*,\s*import\.meta\.url\s*\)/g)) {
      const resolved = fileURLToPath(new URL(match[1], fileUrl));
      assert.ok(
        fs.existsSync(resolved),
        `${path.relative(common.repo, file)} URL '${match[1]}' resolved to missing path ${resolved}`,
      );
      checked += 1;
    }
  }
  assert.ok(checked >= 3, `expected at least 3 static import.meta.url fixtures, saw ${checked}`);
});

test('windowsToolchain resolves CJCJ_WINDOWS_TOOLCHAIN before MINGW_PATH from one place', async () => {
  const win = await import('../../build/lib/environment.mjs');
  const windows = await import('../../build/compiler/windows.mjs');
  assert.deepEqual(win.WINDOWS_TOOLCHAIN_VARIABLES, ['CJCJ_WINDOWS_TOOLCHAIN', 'MINGW_PATH']);
  assert.ok(Object.isFrozen(win.WINDOWS_TOOLCHAIN_VARIABLES));
  assert.equal(win.windowsToolchain({ CJCJ_WINDOWS_TOOLCHAIN: '/opt/a', MINGW_PATH: '/opt/b' }), '/opt/a');
  assert.equal(win.windowsToolchain({ MINGW_PATH: ' /opt/b ' }), '/opt/b');
  // A blank override no longer shadows the exported MINGW_PATH.
  assert.equal(win.windowsToolchain({ CJCJ_WINDOWS_TOOLCHAIN: '  ', MINGW_PATH: '/opt/b' }), '/opt/b');
  assert.equal(win.windowsToolchain({}), '');
  assert.equal(win.windowsToolchain({ CJCJ_WINDOWS_TOOLCHAIN: '', MINGW_PATH: '\t' }), '');
  assert.equal(win.requireWindowsToolchain('x', { MINGW_PATH: '/opt/b' }), '/opt/b');
  assert.throws(
    () => win.requireWindowsToolchain('Linux->Windows stage3 cross-build', { CJCJ_WINDOWS_TOOLCHAIN: ' ' }),
    { message: 'CJCJ_WINDOWS_TOOLCHAIN or MINGW_PATH is required for Linux->Windows stage3 cross-build' },
  );
  assert.throws(() => windows.buildWindowsStage1Forwarder('/nonexistent', ''), {
    message: 'CJCJ_WINDOWS_TOOLCHAIN or MINGW_PATH is required for Windows stage1 forwarder',
  });
});

test('build scripts read the Windows toolchain only through lib/environment.mjs', () => {
  const offenders = [];
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const file = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(file);
      else if (entry.name.endsWith('.mjs') && file !== path.join(buildDir, 'lib', 'environment.mjs')) {
        const text = fs.readFileSync(file, 'utf8');
        if (/process\.env\.(CJCJ_WINDOWS_TOOLCHAIN|MINGW_PATH)\b/.test(text)) offenders.push(path.relative(buildDir, file));
        if (/'CJCJ_WINDOWS_TOOLCHAIN or MINGW_PATH is required/.test(text)) offenders.push(path.relative(buildDir, file) + ' (message)');
      }
    }
  };
  walk(buildDir);
  assert.deepEqual(offenders, []);
});
