import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { installToolLibraries, sdkProvidedSharedLibs } from '../../build/lib/sdk-install.mjs';
import { repo } from '../../build/common.mjs';
import { wasmStdxBuildArgs } from '../../build/build-extras.mjs';
import { WASM_STDX_FILES } from '../../build/package/layout.mjs';
import { sdkPlatform } from '../../build/lib/platforms.mjs';

function fixture(t){
  const dir=fs.mkdtempSync(path.join(os.tmpdir(),'cjcj-extras-patch-'));
  t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));
  return dir;
}

function put(file,content='fixture'){
  fs.mkdirSync(path.dirname(file),{recursive:true});
  fs.writeFileSync(file,content);
}

test('build-extras no longer carries upstream source-patching workarounds',()=>{
  assert.equal(fs.existsSync(path.join(repo,'build/extras/source-patches.mjs')),false);
  const src=fs.readFileSync(path.join(repo,'build/build-extras.mjs'),'utf8');
  assert.doesNotMatch(src,/source-patches\.mjs/);
  assert.doesNotMatch(src,/['"]apply['"]|git apply|\.patch\b/);
  const extras=path.join(repo,'build/extras');
  const files=fs.existsSync(extras)?fs.readdirSync(extras,{recursive:true}):[];
  assert.deepEqual(files.filter(file=>String(file).endsWith('.patch')),[]);
});

test('the cjpm-only fallback builds reduced stdx and invokes only the pinned cjpm producer', t => {
  const dir = fixture(t);
  const sdk = dir + '/sdk';
  const src = dir + '/src';
  put(sdk + '/include/cangjie/CHIR/IR/AttributeInfo.h', 'class AttributeInfo {};');
  put(dir + '/preload.mjs', `
    import fs from 'node:fs';
    import cp from 'node:child_process';
    cp.spawnSync = (cmd, args, opts) => {
      fs.appendFileSync('calls', JSON.stringify({ args, stdx: opts.env.CANGJIE_STDX_PATH }) + '\\n');
      if (args[1] === 'install') {
        const prefix = args[args.indexOf('--prefix') + 1];
        fs.mkdirSync(prefix + '/bin', { recursive: true });
        fs.mkdirSync(prefix + '/config', { recursive: true });
        fs.writeFileSync(prefix + '/bin/cjpm', 'cjpm');
        fs.writeFileSync(prefix + '/config/cangjie-repo.toml', 'config');
      }
      return { status: 0 };
    };
  `);
  const result = spawnSync(process.execPath, [
    '--import', dir + '/preload.mjs', repo + '/build/build-extras.mjs', '--only', 'cjpm',
    '--platform', 'linux-x64', '--sdk', sdk, '--sources', src, '--include', sdk + '/include',
  ], { cwd: dir, encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  const calls = fs.readFileSync(dir + '/calls', 'utf8').trim().split('\n').map(JSON.parse);
  assert.equal(calls.length, 5);
  assert.deepEqual(calls.slice(0, 3).map(c => c.args[2]), ['clean', 'build', 'install']);
  assert.ok(calls[1].args.includes('--skip-chir') && calls[1].args.includes('--skip-syntax'));
  assert.ok(calls[1].args.includes('--build-args=local_mode_api=on'));
  assert.equal(calls[1].args.some(arg => arg.includes('local_mode_api=off')), false);
  for (const [i, phase] of ['build', 'install'].entries()) {
    const { args, stdx } = calls[i + 3];
    assert.deepEqual(args.slice(0, 4), [src + '/tools/build.mjs', phase, '--tool', 'cjpm']);
    assert.equal(stdx, sdk + '/stdx/linux_x86_64_cjnative/static/stdx');
  }
  assert.equal(fs.readFileSync(sdk + '/tools/config/cangjie-repo.toml', 'utf8'), 'config');
  assert.equal(fs.readFileSync(sdk + '/tools/bin/cjpm', 'utf8'), 'cjpm');
});

test('wasm32 stdx arguments pass local_mode_api=off and an explicit target sysroot for all Wasm targets', () => {
  const args = (target) => wasmStdxBuildArgs({ target, sdk: '/sdk', sysroot: '/sysroot', jobs: '4' });
  const common = ['--build-args=--experimental', '--build-args=--enable-local-mode', '--build-args=--cfg', '--build-args=local_mode_api=off', '--jobs', '4'];
  const head = (target) => ['-I', 'build.py', 'build', '-t', 'release', '--target', target, '--target-toolchain', '/sdk/third_party/llvm/bin', '--target-sysroot', '/sysroot'];
  for (const target of ['wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js']) {
    const actual = args(target);
    assert.deepEqual(actual, [...head(target), ...common]);
    assert.ok(actual.includes('--build-args=local_mode_api=off'));
    assert.equal(actual.some(arg => arg.includes('local_mode_api=on')), false);
  }
  assert.throws(() => args('ohos-aarch64'), /unsupported stdx --target 'ohos-aarch64'/);
});

test('--only stdx --target wasm32-* builds on a private SDK copy and installs next to the cross std', t => {
  for (const target of ['wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js']) {
    const dir = fixture(t), sdk = dir + '/stage2', out = dir + '/cross', tuple = target.replace('-', '_') + '_cjnative';
    for (const tool of ['clang', 'clang++', 'llvm-ar', 'llvm-ranlib']) put(sdk + '/third_party/llvm/bin/' + tool);
    for (const rel of ['modules', 'lib', 'runtime/lib']) put(out + '/' + rel + '/' + tuple + '/std/std.core.cjo');
    put(dir + (/wasip[23]$/.test(target) ? '/sysroot/include/wasm32-wasip2/cjcj_network.h' : '/sysroot/include/wasi/api.h'));
    put(dir + '/preload.mjs', `
      import fs from 'node:fs';
      import path from 'node:path';
      import cp from 'node:child_process';
      import { syncBuiltinESMExports } from 'node:module';
      cp.spawnSync = (cmd, args, opts) => {
        if (args[1] !== 'build.py') return { status: 0, stdout: '' };
        const home = opts.env.CANGJIE_HOME;
        fs.appendFileSync('calls', JSON.stringify({ args, cwd: opts.cwd, home, sysroot: opts.env.CJCJ_WASI_SYSROOT,
          std: fs.existsSync(home + '/modules/${tuple}/std/std.core.cjo') }) + '\\n');
        if (args[2] === 'install' && !process.env.PARTIAL) for (const rel of ${JSON.stringify(WASM_STDX_FILES)}) {
          const file = args[args.indexOf('--prefix') + 1] + '/${tuple}/' + rel;
          fs.mkdirSync(path.dirname(file), { recursive: true });
          fs.writeFileSync(file, '');
        }
        return { status: 0 };
      };
      syncBuiltinESMExports();
    `);
    const build = (env = {}, only = 'stdx') => spawnSync(process.execPath, [
      '--import', dir + '/preload.mjs', repo + '/build/build-extras.mjs', '--only', only, '--target', target,
      '--platform', 'linux-x64', '--sdk', sdk, '--sources', dir + '/src', '--out', out,
    ], { cwd: dir, encoding: 'utf8', env: { ...process.env, CJCJ_WASI_SYSROOT: dir + '/sysroot', ...env } });
    const result = build();
    assert.equal(result.status, 0, result.stderr);
    const calls = fs.readFileSync(dir + '/calls', 'utf8').trim().split('\n').map(JSON.parse);
    assert.deepEqual(calls.map(c => c.args[2]), ['clean', 'build', 'install']);
    for (const call of calls) {
      assert.equal(call.cwd, dir + '/src/stdx');
      assert.equal(call.sysroot, dir + '/sysroot', 'both targets need the WASI headers');
      assert.equal(call.std, true, 'the target std is visible to cjc');
      assert.notEqual(call.home, sdk);
    }
    const sysrootIdx = calls[1].args.indexOf('--target-sysroot');
    assert.notEqual(sysrootIdx, -1, `${target} must pass --target-sysroot`);
    assert.equal(calls[1].args[sysrootIdx + 1], dir + '/sysroot');
    assert.ok(calls[1].args.includes('--build-args=local_mode_api=off'));
    assert.equal(calls[1].args.some(arg => arg.includes('local_mode_api=on')), false);
    assert.deepEqual(calls[2].args.slice(3), ['--prefix', out + '/stdx']);
    assert.equal(fs.existsSync(sdk + '/modules/' + tuple), false, 'the stage 2 SDK is unchanged');
    assert.equal(fs.existsSync(calls[0].home), false, 'the SDK copy is removed');

    const tools = build({}, 'stdx,tools');
    assert.equal(tools.status, 1);
    assert.match(tools.stderr, /only supports --only stdx/);
    fs.rmSync(out + '/stdx', { recursive: true });
    const partial = build({ PARTIAL: '1' });
    assert.equal(partial.status, 1);
    assert.match(partial.stderr, /wasm32 stdx is missing/);
    fs.rmSync(sdk + '/third_party/llvm/bin/llvm-ar');
    const missing = build();
    assert.equal(missing.status, 1);
    assert.match(missing.stderr, /stdx build inputs are missing: \S+llvm-ar/);
  }
});

test('installToolLibraries copies only tool-private shared libs and skips SDK-provided libs',t=>{
  const dir=fixture(t),sdk=path.join(dir,'sdk'),win=sdkPlatform('windows-x64');
  put(path.join(sdk,'bin/libc++.dll'),'sdk-cxx');
  put(path.join(sdk,'runtime/lib',win.tuple,'libcangjie-runtime.dll'),'sdk-rt');
  put(path.join(sdk,'runtime/lib',win.tuple,'libcangjie-std-core.dll'),'sdk-std');
  put(path.join(sdk,'third_party/llvm/bin/libLLVM-23.1.dll'),'sdk-llvm');
  put(path.join(sdk,'third_party/llvm/bin/libLLVM-Foundation-23.1.dll'),'sdk-llvm-f');
  put(path.join(sdk,'stdx',win.tuple,'dynamic/stdx/libstdx.chir.dll'),'sdk-stdx');
  if(process.platform!=='win32'){
    fs.mkdirSync(path.join(sdk,'runtime/lib',win.tuple),{recursive:true});
    fs.symlinkSync('missing-target.dll',path.join(sdk,'runtime/lib',win.tuple,'libbroken.dll'));
  }
  const provided=sdkProvidedSharedLibs(sdk,win);
  assert.ok(provided.has('libc++.dll'));
  assert.ok(provided.has('libllvm-23.1.dll'));
  assert.ok(provided.has('libcangjie-std-core.dll'));
  // stdx ships as a standalone archive, so the SDK never provides stdx DLLs to tools.
  assert.equal(provided.has('libstdx.chir.dll'),false);
  assert.equal(provided.has('libbroken.dll'),false);

  const profLib=path.join(dir,'install/cjprof/lib');
  put(path.join(profLib,'libllvm-23.1.dll'),'dup');
  put(path.join(profLib,'libc++.dll'),'dup');
  put(path.join(profLib,'libcangjie-runtime.dll'),'dup');
  put(path.join(profLib,'libcjprof-cangjie.dll'),'priv-cj');
  put(path.join(profLib,'cjprof-jni.dll'),'priv-jni');
  installToolLibraries(profLib,sdk,win);
  assert.equal(fs.existsSync(path.join(sdk,'tools/lib/libcjprof-cangjie.dll')),true);
  assert.equal(fs.existsSync(path.join(sdk,'tools/lib/cjprof-jni.dll')),true);
  assert.equal(fs.existsSync(path.join(sdk,'tools/lib/libllvm-23.1.dll')),false);
  assert.equal(fs.existsSync(path.join(sdk,'tools/lib/libc++.dll')),false);
  assert.equal(fs.existsSync(path.join(sdk,'tools/lib/libcangjie-runtime.dll')),false);

  const lin=sdkPlatform('linux-x64'),linSdk=path.join(dir,'lin-sdk');
  put(path.join(linSdk,'runtime/lib',lin.tuple,'libcangjie-runtime.so'),'rt-so');
  put(path.join(linSdk,'runtime/lib',lin.tuple,'pcre2/libpcre2-8.so.0'),'pcre2-so');
  put(path.join(linSdk,'third_party/llvm/lib/libLLVM.so.23.1'),'llvm-so');
  const lintLib=path.join(dir,'install/cjlint/lib');
  put(path.join(lintLib,'libcangjie-runtime.so'),'dup');
  put(path.join(lintLib,'pcre2/libpcre2-8.so.0'),'dup-pcre2');
  put(path.join(lintLib,'libLLVM.so.23.1'),'dup');
  put(path.join(lintLib,'liblint-private.so'),'priv');
  installToolLibraries(lintLib,linSdk,lin);
  assert.equal(fs.existsSync(path.join(linSdk,'tools/lib/liblint-private.so')),true);
  assert.equal(fs.existsSync(path.join(linSdk,'tools/lib/libcangjie-runtime.so')),false);
  assert.equal(fs.existsSync(path.join(linSdk,'tools/lib/libLLVM.so.23.1')),false);
  assert.equal(fs.existsSync(path.join(linSdk,'tools/lib/pcre2')),false,'nested SDK pcre2 subdir must not leak into tools/lib');
});
