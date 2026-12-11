// Structural tests for the build/lib/ modules behind the build/common.mjs facade.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {fileURLToPath, pathToFileURL} from 'node:url';
import * as common from '../../build/common.mjs';

const buildDir = path.join(common.repo, 'build');
const libDir = path.join(buildDir, 'lib');
const libFiles = fs.readdirSync(libDir).filter((name) => name.endsWith('.mjs')).sort();
const importSpecifiers = (source) =>
  [...source.matchAll(/^\s*(?:import|export)\b[^'"]*?\bfrom\s+'([^']+)'/gm)].map((match) => match[1]);

test('common.mjs re-exports every build/lib export unchanged', async () => {
  const facadeNames = new Set(Object.keys(common));
  const seen = new Map();
  for (const file of libFiles) {
    const module = await import(pathToFileURL(path.join(libDir, file)).href);
    for (const [name, value] of Object.entries(module)) {
      assert.ok(!seen.has(name), `${name} is exported by both ${seen.get(name)} and ${file}`);
      seen.set(name, file);
      assert.ok(facadeNames.has(name), `common.mjs does not re-export ${name} from lib/${file}`);
      assert.equal(common[name], value, `common.${name} is not the lib/${file} binding`);
    }
  }
  assert.deepEqual([...facadeNames].sort(), [...seen.keys()].sort());
});

test('build/lib modules only import node builtins and sibling lib modules', () => {
  for (const file of libFiles) {
    const source = fs.readFileSync(path.join(libDir, file), 'utf8');
    for (const specifier of importSpecifiers(source)) {
      const sibling = /^\.\/[a-z-]+\.mjs$/.test(specifier) && libFiles.includes(specifier.slice(2));
      assert.ok(specifier.startsWith('node:') || sibling, `lib/${file} imports ${specifier}`);
    }
  }
});

test('entrypoint helper modules import only node builtins, common.mjs and siblings', () => {
  for (const dir of ['ci', 'compiler', 'extras', 'sdk-checks']) {
    const files = fs.readdirSync(path.join(buildDir, dir)).filter((name) => name.endsWith('.mjs'));
    assert.ok(files.length > 0, `build/${dir} is empty`);
    for (const file of files) {
      const source = fs.readFileSync(path.join(buildDir, dir, file), 'utf8');
      for (const specifier of importSpecifiers(source)) {
        const sibling = /^\.\/[a-z0-9-]+\.mjs$/.test(specifier) && files.includes(specifier.slice(2));
        assert.ok(
          specifier.startsWith('node:') || specifier === '../common.mjs' || sibling,
          `build/${dir}/${file} imports ${specifier}`,
        );
      }
    }
  }
});

test('build entrypoints import shared helpers through common.mjs, not build/lib', () => {
  for (const file of fs.readdirSync(buildDir).filter((name) => name.endsWith('.mjs'))) {
    if (file === 'common.mjs') continue;
    const source = fs.readFileSync(path.join(buildDir, file), 'utf8');
    for (const specifier of importSpecifiers(source))
      assert.ok(!specifier.startsWith('./lib/'), `${file} bypasses common.mjs: ${specifier}`);
  }
});

test('repo and loadPins resolve from the build/lib depth', () => {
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
