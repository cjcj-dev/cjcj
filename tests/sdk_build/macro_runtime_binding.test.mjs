/**
 * runtime_shim/macro_runtime_binding.inc admission rules, exercised through a
 * host harness against synthetic DT_RPATH/DT_RUNPATH macro DSOs. The check only
 * runs on Linux (InvokeUtil.cj HasCurrentMacroRuntimeBinding).
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

const repo = path.resolve(import.meta.dirname, '../..');
const binding = path.join(repo, 'runtime_shim', 'macro_runtime_binding.inc');
const TUPLE = 'linux_x86_64_cjnative';
// MakeCJNATIVEStdSharedLib.cmake links stdx macro DSOs with this DT_RPATH.
const STDX_RPATH = '$ORIGIN/../../../../runtime/lib/' + TUPLE + ':$ORIGIN/../../dynamic/stdx';

const capture = (cmd, args, options = {}) =>
  spawnSync(cmd, args, { encoding: 'utf8', timeout: 120000, ...options });

// Match the POSIX feature level used by cjselfhost_support.c.
const HARNESS = `#define _XOPEN_SOURCE 700
#include <stdio.h>
#include ${JSON.stringify(binding)}
int main(int argc, char **argv)
{
    if (argc != 3) return 2;
    printf("%d\\n", CJSelfhostCheckMacroRuntimeBinding(argv[1], argv[2]));
    return 0;
}
`;

function compileHarness(dir) {
  const source = path.join(dir, 'harness.c');
  const executable = path.join(dir, 'harness');
  fs.writeFileSync(source, HARNESS);
  const result = capture('cc', ['-std=c11', '-Wall', '-Werror', source, '-o', executable]);
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr);
  return executable;
}

test('macro runtime binding admits standalone stdx only through the current runtime', async (t) => {
  if (process.platform !== 'linux') return t.skip('the macro runtime binding check is Linux-only');
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-macro-binding-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const harness = compileHarness(root);

  const put = (file, content = '') => {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, content);
    return file;
  };
  const fixture = put(path.join(root, 'fixture.c'), 'int cjcj_macro_fixture;\n');
  const dso = (file, rpath, dtags = '--disable-new-dtags') => {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    const result = capture('cc', [
      '-shared', '-fPIC', fixture, '-o', file, '-Wl,' + dtags, '-Wl,-rpath,' + rpath,
    ]);
    assert.ifError(result.error);
    assert.equal(result.status, 0, result.stderr);
    return file;
  };

  const runtime = path.join(root, 'sdk', 'runtime', 'lib', TUPLE);
  const tools = path.join(root, 'sdk', 'tools', 'lib');
  const other = path.join(root, 'other', 'runtime', 'lib', TUPLE);
  put(path.join(runtime, 'libcangjie-runtime.so'));
  put(path.join(other, 'libcangjie-runtime.so'));
  fs.mkdirSync(tools, { recursive: true });
  const linked = path.join(root, 'runtime-link');
  fs.symlinkSync(runtime, linked);

  const inSdk = path.join(root, 'sdk', 'stdx', TUPLE, 'dynamic', 'stdx');
  const standalone = path.join(root, 'standalone', 'stdx-x', TUPLE, 'dynamic', 'stdx');
  const sdkMacro = dso(path.join(inSdk, 'lib-macro_stdx.fixture.so'), STDX_RPATH);
  const standaloneMacro = path.join(standalone, 'lib-macro_stdx.fixture.so');
  fs.mkdirSync(standalone, { recursive: true });
  fs.copyFileSync(sdkMacro, standaloneMacro);

  const check = (image, { env, cwd = root, runtimeDirectory = runtime } = {}) => {
    const base = { ...process.env };
    delete base.LD_LIBRARY_PATH;
    const result = capture(harness, [image, runtimeDirectory], {
      cwd,
      env: env === undefined ? base : { ...base, LD_LIBRARY_PATH: env },
    });
    assert.ifError(result.error);
    assert.equal(result.status, 0, result.stderr);
    return Number(result.stdout.trim());
  };
  // test-sdk precompiledStdxMacros: dynamic/stdx first, then cleanSdkEnvironment.
  const sdkLoaderPath = [standalone, runtime, tools].join(':');

  await t.test('stdx inside its SDK binds through the first $ORIGIN entry', () => {
    assert.equal(check(sdkMacro), 0);
    assert.equal(check(sdkMacro, { env: other }), 0);
    const braced = dso(path.join(inSdk, 'lib-macro_braced.so'), STDX_RPATH.replaceAll('$ORIGIN', '${ORIGIN}'));
    assert.equal(check(braced), 0);
  });

  await t.test('standalone stdx follows the first LD_LIBRARY_PATH runtime', () => {
    assert.equal(check(standaloneMacro), -1);
    assert.equal(check(standaloneMacro, { env: sdkLoaderPath }), 0);
    assert.equal(check(standaloneMacro, { env: [standalone, linked].join(':') }), 0);
    // ld.so splits LD_LIBRARY_PATH on ';' as well as ':'.
    assert.equal(check(standaloneMacro, { env: runtime + ';' + other }), 0);
    assert.equal(check(standaloneMacro, { env: [other, runtime].join(':') }), -1);
    assert.equal(check(standaloneMacro, { env: [standalone, tools].join(':') }), -1);
    assert.equal(check(standaloneMacro, { env: sdkLoaderPath, runtimeDirectory: other }), -1);
  });

  await t.test('empty LD_LIBRARY_PATH entries are the working directory, tokens fail closed', () => {
    assert.equal(check(standaloneMacro, { env: '', cwd: runtime }), -1);
    assert.equal(check(standaloneMacro, { env: ':' + runtime }), 0);
    assert.equal(check(standaloneMacro, { env: ':' + runtime, cwd: other }), -1);
    assert.equal(check(standaloneMacro, { env: runtime + ':', cwd: other }), 0);
    assert.equal(check(standaloneMacro, { env: '$ORIGIN/x:' + runtime }), -1);
  });

  await t.test('DT_RPATH entries that can supply a runtime or hide tokens fail closed', () => {
    const shadow = dso(path.join(standalone, 'lib-macro_shadow.so'), STDX_RPATH + ':' + other);
    assert.equal(check(shadow, { env: sdkLoaderPath }), -1);
    const ownRuntime = dso(path.join(standalone, 'lib-macro_own.so'), STDX_RPATH + ':' + runtime);
    assert.equal(check(ownRuntime, { env: sdkLoaderPath }), -1);
    const token = dso(path.join(standalone, 'lib-macro_token.so'), STDX_RPATH + ':$ORIGIN/../$LIB');
    assert.equal(check(token, { env: sdkLoaderPath }), -1);
  });

  await t.test('non-ORIGIN, RUNPATH and identifier-continued producers are rejected', () => {
    // cjc links user macros with an absolute DT_RPATH to its runtime.
    assert.equal(check(dso(path.join(root, 'user', 'lib-macro_user.so'), runtime)), 0);
    const foreign = dso(path.join(root, 'user', 'lib-macro_foreign.so'), other + ':' + runtime);
    assert.equal(check(foreign, { env: sdkLoaderPath }), -1);
    const runpath = dso(path.join(standalone, 'lib-macro_runpath.so'), STDX_RPATH, '--enable-new-dtags');
    assert.equal(check(runpath, { env: sdkLoaderPath }), -1);
    const identifier = dso(
      path.join(standalone, 'lib-macro_identifier.so'),
      STDX_RPATH.replaceAll('$ORIGIN', '$ORIGINAL'),
    );
    assert.equal(check(identifier, { env: sdkLoaderPath }), -1);
  });

  await t.test('std macro DSOs and invalid inputs', () => {
    assert.equal(check(put(path.join(runtime, 'libcangjie-std-ast.so'))), 0);
    assert.equal(check(put(path.join(root, 'not-elf.so'), 'text'), { env: sdkLoaderPath }), -1);
    assert.equal(check(path.join(root, 'missing.so'), { env: sdkLoaderPath }), -1);
    assert.equal(check(standaloneMacro, { env: sdkLoaderPath, runtimeDirectory: path.join(root, 'missing') }), -1);
  });
});
