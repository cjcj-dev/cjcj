import { peExports, runtimeFixture } from './fixtures/pure-runtime.mjs';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { componentPinHash } from '../../build/ci.mjs';
import { NATIVE_HOSTS, RUNNER_OVERRIDES, prepareRunner } from '../../build/ci/config.mjs';
import { planPrepare } from '../../build/ci/plans.mjs';
import { loadPins, repo } from '../../build/common.mjs';

const linux = { skip: process.platform !== 'linux' };
const linuxX64 = { skip: process.platform !== 'linux' || process.arch !== 'x64' };
const triple = 'x86_64-w64-mingw32';
const tuple = 'windows_x86_64_cjnative';
const jobKinds = ['llvm-probe', 'llvm-shard', 'native-runtime', 'native-base'];
const buildKinds = ['llvm-shard', 'native-base'];
const toolchainStep = 'Install Linux->Windows cross toolchain';

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-windows-prepare-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function put(file, content = 'fixture', mode) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, content, { mode });
}

function prepareJobs() {
  const result = spawnSync('/usr/bin/python3', ['-c', 'import json, sys, yaml; print(json.dumps(yaml.safe_load(sys.stdin)))'],
    { input: fs.readFileSync(path.join(repo, '.github/workflows/prepare.yml')), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout).jobs;
}

// Evaluates the subset of GitHub expressions that prepare.yml's steps use.
function evaluate(expression, context) {
  const body = String(expression).replace(/^\$\{\{|\}\}$/g, '')
    .replace(/'[^']*'|\b(?:env|runner|steps|needs|matrix|job)\.[\w.-]+/g, (token) => token[0] === "'" ? token : `get('${token}')`)
    .replaceAll('==', '===').replaceAll('!=', '!==').replaceAll('!====', '!==');
  const get = (name) => name.split('.').reduce((value, key) => value?.[key], context) ?? '';
  return Function('get', 'always', 'startsWith', 'format', 'return (' + body + ')')(
    get, () => true, (text, prefix) => text.startsWith(prefix), (text, value) => text.replace('{0}', value));
}

// Walks a job's steps on one runner OS and returns those that run, with every cache lookup a miss
// except the step ids in `hits`.
function runningSteps(job, os, hits = []) {
  const context = { env: job.env, runner: { os }, steps: {} };
  const running = job.steps.filter((step) => {
    const runs = step.if === undefined || Boolean(evaluate(step.if, context));
    if (step.id) {
      context.steps[step.id] = {
        outcome: runs ? 'success' : 'skipped',
        outputs: { 'cache-hit': runs && hits.includes(step.id) ? 'true' : '', backend: 'local', ready: 'true' },
      };
    }
    return runs;
  });
  return { running, context };
}
const windowsOnly = (step) => step.uses === './.github/actions/native-windows-tools' ||
  /cpython/.test(step.id ?? '') || /cpython-key/.test(step.run ?? '') || step.with?.key === '${{ steps.cpython_key.outputs.key }}';

// A Linux-hosted llvm-mingw, as `setup.mjs windows-cross-toolchain` leaves it.
function mingwTree(dir) {
  for (const name of [...['clang', 'clang++', 'gcc', 'g++', 'windres'].map((tool) => triple + '-' + tool),
    'llvm-ar', 'llvm-ranlib', 'llvm-nm', 'llvm-strip', 'llvm-objcopy', 'llvm-readobj'])
    put(dir + '/bin/' + name, '', 0o755);
  for (const name of ['libc++', 'libunwind']) {
    put(`${dir}/${triple}/bin/${name}.dll`);
    put(`${dir}/${triple}/lib/${name}.dll.a`);
  }
  return dir;
}

// Records every subprocess of a build script and downloads nothing.
function preload(dir, respond = '') {
  put(dir + '/calls', '');
  put(dir + '/preload.mjs', `
import fs from 'node:fs';
import cp from 'node:child_process';
import { registerHooks } from 'node:module';
registerHooks({ resolve: (name, context, next) => name.endsWith('/lib/download.mjs')
  ? next('data:text/javascript,export const downloadFile = async () => {}; export const gitFetchCommit = () => {}', context) : next(name, context) });
const put = (file, text) => {
  fs.mkdirSync(file.slice(0, file.lastIndexOf('/')), { recursive: true });
  fs.writeFileSync(file, text);
};
cp.spawnSync = (cmd, args, opts) => {
  fs.appendFileSync(${JSON.stringify(dir + '/calls')}, JSON.stringify({ cmd, args, env: opts?.env ?? process.env }) + '\\n');
  if (cmd === 'git' && args.includes('rev-parse')) return { status: 0, stdout: '12345' };
  ${respond}
  return { status: 0, stdout: '' };
};
`);
  return dir + '/preload.mjs';
}
const readCalls = (dir) => fs.readFileSync(dir + '/calls', 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse);

function runBuild(dir, script, args, { respond, env = {} } = {}) {
  const child = spawnSync(process.execPath, ['--import', preload(dir, respond), path.join(repo, script), ...args], {
    cwd: repo, encoding: 'utf8',
    env: { ...process.env, SCCACHE_PATH: '', CJCJ_NATIVE_LLVM_BIN: '', GITHUB_ENV: '', GITHUB_PATH: '',
      CJCJ_WINDOWS_TOOLCHAIN: dir + '/mingw', ...env },
  });
  return { child, calls: readCalls(dir) };
}

test('every windows-x64 Prepare job runs on ubuntu-24.04', linux, () => {
  assert.equal(RUNNER_OVERRIDES.prepare['windows-x64'], 'ubuntu-24.04');
  assert.equal(prepareRunner('windows-x64'), 'ubuntu-24.04');
  assert.equal(planPrepare({ platforms: 'windows-x64' }).windows_x64_runner, 'ubuntu-24.04');
  const jobs = prepareJobs();
  for (const kind of jobKinds)
    assert.equal(jobs[kind + '-windows-x64']['runs-on'], '${{ needs.plan.outputs.windows_x64_runner }}', kind);
  // Only Prepare moves: Release still builds the Windows extras and packages on Windows.
  assert.equal(NATIVE_HOSTS.find(({ platform }) => platform === 'windows-x64').runner, 'windows-2025');
  for (const stage of ['extras', 'package']) assert.equal(RUNNER_OVERRIDES[stage]['windows-x64'], undefined, stage);
});

test('Prepare installs llvm-mingw only for windows-x64 on Linux, before anything uses it', linux, () => {
  const jobs = prepareJobs();
  for (const kind of buildKinds) {
    const job = jobs[kind + '-windows-x64'];
    const { running } = runningSteps(job, 'Linux');
    const index = (match) => running.findIndex(match);
    const install = index((step) => step.name === toolchainStep);
    assert.ok(install > 0, kind);
    assert.equal(running[install].run, 'node build/setup.mjs windows-cross-toolchain --out ../win-mingw', kind);
    assert.ok(install < index((step) => step.name === 'Install build dependencies'), kind);
    assert.ok(install < index((step) => /build\/build-(llvm|runtime)\.mjs/.test(step.run ?? '')), kind);
    assert.ok(!runningSteps(job, 'Windows').running.some((step) => step.name === toolchainStep), kind);
    for (const platform of ['linux-x64', 'linux-aarch64', 'darwin-arm64', 'darwin-x64'])
      assert.ok(!runningSteps(jobs[`${kind}-${platform}`], 'Linux').running.some((step) => step.name === toolchainStep), kind + ' ' + platform);
  }
  // A packed native-base hit builds nothing, so it must not download the toolchain either.
  for (const kind of ['native-base'])
    assert.ok(!runningSteps(jobs[kind + '-windows-x64'], 'Linux', ['native_base_cache']).running
      .some((step) => step.name === toolchainStep), kind);
});

test('Windows-only Prepare steps are skipped on Linux and kept for a Windows host', linux, () => {
  const jobs = prepareJobs();
  for (const kind of jobKinds) {
    const job = jobs[kind + '-windows-x64'];
    assert.deepEqual(runningSteps(job, 'Linux').running.filter(windowsOnly), [], kind);
    // The evaluator must see these steps, or the check above proves nothing.
    const expected = { 'llvm-probe': 0, 'llvm-shard': 1, 'native-runtime': 0, 'native-base': 5 }[kind];
    assert.equal(runningSteps(job, 'Windows').running.filter(windowsOnly).length, expected, kind);
  }
});

test('Prepare keeps Linux-built Windows objects in their own sccache namespace', linux, () => {
  const jobs = prepareJobs();
  for (const kind of buildKinds) {
    for (const [platform, os, expected] of [
      ['windows-x64', 'Linux', 'v5-linux-cross-windows-x64'], ['windows-x64', 'Windows', 'windows-x64'],
      ['darwin-arm64', 'Linux', 'v5-linux-cross-darwin-arm64'], ['linux-x64', 'Linux', 'linux-x64'],
    ]) {
      const { running, context } = runningSteps(jobs[`${kind}-${platform}`], os);
      const sessions = running.filter((step) => step.uses === './.github/actions/sccache');
      assert.equal(sessions.length, 2, kind);
      for (const { with: inputs } of sessions) assert.equal(evaluate(inputs.platform, context), expected, `${kind} ${platform} ${os}`);
    }
  }
});

test('the LLVM cache key hashes windows-cross.mjs wherever it hashes darwin-cross.mjs', () => {
  const text = fs.readFileSync(path.join(repo, '.github/workflows/prepare.yml'), 'utf8');
  const keys = text.split('\n').filter((line) => line.includes('build/lib/darwin-cross.mjs'));
  assert.ok(keys.some((line) => line.includes('&llvm_cache_key')));
  for (const line of keys) assert.ok(line.includes("'build/lib/windows-cross.mjs'"), line);
});

test('the Prepare toolchain step exports CJCJ_WINDOWS_TOOLCHAIN and PATH', linuxX64, (t) => {
  const dir = fixture(t);
  const step = prepareJobs()['native-base-windows-x64'].steps.find(({ name }) => name === toolchainStep);
  assert.ok(step, 'missing step: ' + toolchainStep);
  const mingw = mingwTree(dir + '/win-mingw');
  fs.mkdirSync(dir + '/checkout');
  for (const file of ['env', 'path']) put(dir + '/' + file, '');
  const child = spawnSync('bash', ['-eo', 'pipefail', '-c', step.run.replace('build/setup.mjs', path.join(repo, 'build/setup.mjs'))], {
    cwd: dir + '/checkout', encoding: 'utf8',
    env: { ...process.env, NODE_OPTIONS: '--import=' + preload(dir), GITHUB_ENV: dir + '/env', GITHUB_PATH: dir + '/path' },
  });
  assert.equal(child.status, 0, child.stderr);
  assert.match(fs.readFileSync(dir + '/env', 'utf8'), new RegExp(`^CJCJ_WINDOWS_TOOLCHAIN(=|<<.*\\n)${mingw}$`, 'm'));
  assert.equal(fs.readFileSync(dir + '/path', 'utf8').trim(), mingw + '/bin');
});

test('windows-x64 pin hashes follow the Linux cross toolchain', () => {
  const base = loadPins();
  const changed = (component, platform, mutate) => {
    const pins = structuredClone(base);
    mutate(pins.toolchains);
    return componentPinHash(component, platform, pins) !== componentPinHash(component, platform, base);
  };
  const sha = 'f'.repeat(64);
  const mutations = {
    mingw: (tools) => { tools.linuxWindowsLlvmMingw.sha256 = sha; },
    python: (tools) => { tools.python['windows-x64-pbs'].sha256 = sha; },
    hostPython: (tools) => { tools.python['linux-x64'].sha256 = sha; },
    nativeMingw: (tools) => { tools.windowsLlvmMingw.sha256 = sha; },
    sourcePython: (tools) => { tools.python['windows-x64-source'].sha256 = sha; },
  };
  const affecting = (component, platform) => Object.keys(mutations)
    .filter((name) => changed(component, platform, mutations[name]));
  assert.deepEqual(affecting('llvm', 'windows-x64'), ['mingw', 'python', 'hostPython']);
  // Like Darwin, the runtime takes the host's python3 and no pinned Python.
  for (const component of ['runtime', 'runtime_core']) assert.deepEqual(affecting(component, 'windows-x64'), ['mingw'], component);
  assert.deepEqual(affecting('llvm', 'linux-x64'), ['hostPython']);
  assert.deepEqual(affecting('runtime_core', 'linux-x64'), []);
  // Release still builds the extras with the Windows-hosted toolchain.
  assert.deepEqual(affecting('extras', 'windows-x64'), ['nativeMingw']);
});

test('Windows runtime uses llvm-mingw and verifies both the PE image and import library', linuxX64, (t) => {
  for (const omit of ['', 'libcangjie-runtime.dll.a', 'libcangjie-runtime.dll']) {
    const dir = fixture(t), mingw = mingwTree(dir + '/mingw');
    const rt = runtimeFixture(dir, 'windows-x64', { omit });
    const info = ['  Machine: IMAGE_FILE_MACHINE_AMD64 (0x8664)', '  Magic: 0x20B', peExports, 'Import {', '  Name: KERNEL32.dll', '}', ''].join('\n');
    const { child, calls } = runBuild(dir, 'build/build-runtime.mjs', rt.args, {
      respond: rt.respond + `if (cmd.endsWith('/llvm-readobj')) return { status: 0, stdout: ${JSON.stringify(info)} };`,
    });
    if (omit) {
      assert.equal(child.status, 1);
      assert.ok(child.stderr.includes(omit), child.stderr);
      continue;
    }
    assert.equal(child.status, 0, child.stderr);
    const build = calls.find(c => c.cmd === 'cmake' && c.args.includes('-S'));
    assert.ok(build.args.includes('-D_cjcj_clang=' + mingw + '/bin/' + triple + '-clang'));
    assert.equal(build.env.PATH.split(':')[0], mingw + '/bin');
    assert.equal(build.env.CANGJIE_HOME, rt.sdk);
    assert.equal(build.env.CJCJ_SELFHOST_RUNTIME, 'ON');
    assert.ok(calls.some(c => c.cmd.endsWith('/llvm-nm') && c.args.at(-1).endsWith('.dll.a')));
    assert.deepEqual(calls.at(-1).args, ['--file-headers', '--coff-exports', '--coff-imports',
      dir + '/out/runtime/lib/' + tuple + '/libcangjie-runtime.dll']);
  }
});

test('Windows rejects missing direct calls on either side of the DLL boundary', linuxX64, (t) => {
  for (const missing of ['export', 'import']) {
    const dir = fixture(t);
    mingwTree(dir + '/mingw');
    const name = '_CN7rt_sync18syncLiveFutureInitHm';
    const rt = runtimeFixture(dir, 'windows-x64', { omitImport: missing === 'import' ? name : '' });
    const exports = missing === 'export' ? peExports.replace(name, 'unrelated') : peExports;
    const info = ['  Machine: IMAGE_FILE_MACHINE_AMD64', '  Magic: 0x20B', exports, 'Import {', '  Name: KERNEL32.dll', '}'].join('\n');
    const { child } = runBuild(dir, 'build/build-runtime.mjs', rt.args, {
      respond: rt.respond + `if (cmd.endsWith('/llvm-readobj')) return { status: 0, stdout: ${JSON.stringify(info)} };`,
    });
    assert.equal(child.status, 1);
    assert.match(child.stderr, new RegExp(missing + '.*' + name));
  }
});

test('Windows cross runtime requires a host SDK and refuses the legacy runtime', linuxX64, (t) => {
  const dir = fixture(t);
  mingwTree(dir + '/mingw');
  const rt = runtimeFixture(dir, 'windows-x64');
  for (const args of [rt.args.slice(2), [...rt.args, '--selfhost-runtime', 'OFF']]) {
    const { child, calls } = runBuild(dir, 'build/build-runtime.mjs', args, { respond: rt.respond });
    assert.equal(child.status, 1);
    assert.match(child.stderr, /requires --sdk|cannot disable/);
    assert.deepEqual(calls, []);
  }
});

for (const target of ['wasm32-wasi', 'wasm32-js', 'wasm32-wasip2', 'wasm32-wasip3']) {
  test('build-runtime uses the SDK and correct thread profiles for ' + target, linuxX64, (t) => {
    const dir = fixture(t), rt = runtimeFixture(dir, target);
    const { child, calls } = runBuild(dir, 'build/build-runtime.mjs', rt.args, { respond: rt.respond });
    assert.equal(child.status, 0, child.stderr);
    const builds = calls.filter(c => c.cmd === 'cmake' && c.args.includes('-S'));
    const modes = target.includes('wasip') ? ['OFF'] : ['OFF', 'ON'];
    assert.equal(builds.length, modes.length);
    for (const [i, mode] of modes.entries()) {
      const { args, env } = builds[i];
      assert.equal(env.CANGJIE_HOME, rt.sdk);
      for (const arg of ['-DCANGJIE_HOME=' + rt.sdk, '-DCJCJ_BUILD_WASM=ON', '-DCJCJ_BUILD_NATIVE=OFF',
        '-DCJCJ_TARGET_PLATFORM=' + target, '-DCJW_THREADS=' + mode]) assert.ok(args.includes(arg), arg);
      const root = dir + '/out/' + (i ? 'install-ON/' : '');
      const tuple = target.replace('-', '_') + '_cjnative';
      for (const file of ['runtime/lib/' + tuple + '/libcangjie-runtime.a', 'lib/' + tuple + '/libcangjie-runtime.a',
        'modules/' + tuple + '/rt_wasm.cjo']) assert.equal(fs.readFileSync(root + file, 'utf8'), mode);
    }
    assert.equal(calls.filter(c => c.cmd.endsWith('/llvm-nm')).length, modes.length);
  });
}

test('build-llvm builds Windows cross LLVM/libxml2/LLDB directly without repos.compiler and strips CPython debug symbols', linuxX64, (t) => {
  const dir = fixture(t), src = dir + '/src', work = dir + '/work', out = dir + '/out';
  mingwTree(dir + '/mingw');
  const kept = ['python.exe', 'python311.dll', 'vcruntime140.dll', 'vcruntime140_1.dll', 'DLLs/_ssl.pyd', 'Lib/pdb.py', 'libs/python311.lib'];
  const symbols = ['python311.pdb', 'DLLs/_ssl.pdb', 'DLLs/UPPER.PDB'];
  for (const file of [...kept, ...symbols]) put(work + '/python/' + file);
  put(work + '/llvm-build/CMakeCache.txt');
  for (const tool of ['clang', 'llvm-ar', 'llvm-ranlib', 'llvm-nm', 'wasm-ld', 'lld'])
    put(`${work}/llvm-build/bin/${tool}.exe`);
  const respond = `
    if (cmd === 'cmake' && args[0] === '--install') {
      const prefix = args[args.indexOf('--prefix') + 1];
      if (prefix?.endsWith('/llvm-stage')) {
        for (const name of ['opt.exe', 'llc.exe', 'lld.exe', 'llvm-ar.exe', 'llvm-ranlib.exe', 'llvm-nm.exe', 'wasm-ld.exe',
          'libLLVM-23.1.dll', 'libLLVM-Foundation-23.1.dll', 'libclang.dll', 'libclang-cpp.dll', 'libLTO.dll', 'libRemarks.dll', 'llvm-config.exe'])
          put(prefix + '/bin/' + name, name);
        put(prefix + '/lib/clang/23/lib/windows/libclang_rt.builtins-x86_64.a', 'builtins');
        put(prefix + '/lib/clang/23/lib/windows/libclang_rt.profile-x86_64.a', 'profile');
      }
      if (prefix?.endsWith('/xml2-stage')) {
        put(prefix + '/bin/libxml2.dll', 'xml2');
        put(prefix + '/lib/libxml2.dll.a', 'xml2-implib');
      }
      if (prefix?.endsWith('/lldb-stage')) {
        put(prefix + '/bin/lldb.exe', 'lldb');
        put(prefix + '/bin/liblldb.dll', 'liblldb');
        put(prefix + '/lib/python3.11/site-packages/lldb/__init__.py', '');
      }
    }
  `;
  const { child, calls } = runBuild(dir, 'build/build-llvm.mjs',
    ['--platform', 'windows-x64', '--sources', src, '--work', work, '--out', out], { respond });
  const python = out + '/third_party/python/';
  // The fake compilers build nothing, so the script stops at a later output check.
  assert.ok(fs.existsSync(python + 'Lib/site-packages/lldb/__init__.py'), 'bundling did not run: ' + child.stderr);
  for (const file of kept) assert.ok(fs.existsSync(python + file), file);
  assert.deepEqual(fs.readdirSync(python, { recursive: true }).filter((file) => /\.pdb$/i.test(file)), []);
  // Staged outputs: Windows C++ runtime DLLs, libxml2.dll, compiler-rt archives, filtered bins, VERSION.txt.
  for (const dll of ['libc++.dll', 'libunwind.dll']) {
    assert.ok(fs.existsSync(out + '/bin/' + dll), 'out/bin/' + dll);
    assert.ok(fs.existsSync(out + '/third_party/llvm/bin/' + dll), 'native/bin/' + dll);
  }
  assert.ok(fs.existsSync(out + '/third_party/llvm/bin/libxml2.dll'));
  assert.ok(!fs.existsSync(out + '/third_party/llvm/bin/libRemarks.dll'));
  assert.ok(!fs.existsSync(out + '/third_party/llvm/bin/llvm-config.exe'));
  assert.ok(fs.existsSync(out + '/third_party/llvm/VERSION.txt'));
  assert.ok(fs.existsSync(out + '/lib/' + tuple + '/libclang_rt-builtins.a'));
  assert.ok(fs.existsSync(out + '/lib/' + tuple + '/libclang_rt-profile.a'));
  // Direct CMake calls: zero repos.compiler/bounds/flatbuffers/CANGJIE_ROOT references.
  const cmakeCalls = calls.filter((c) => c.cmd === 'cmake');
  for (const c of cmakeCalls) {
    const joined = c.args.join(' ');
    assert.doesNotMatch(joined, /sources\/compiler|CANGJIE_ROOT|CANGJIE_FRONTEND_LIB|CANGJIE_LSP_LIB|boundscheck|flatbuffers|cangjie-ast-support/, joined);
  }
  const hostCfg = cmakeCalls.find((c) => c.args.includes(work + '/host-tablegen') && c.args.includes('-G'));
  assert.ok(hostCfg && hostCfg.args.includes('-DLLDB_ENABLE_CANGJIE_EXPR=OFF'));
  const llvmCfg = cmakeCalls.find((c) => c.args.includes(work + '/llvm-build') && c.args.includes('-G'));
  assert.ok(llvmCfg);
  for (const flag of [
    '-DLLVM_ENABLE_PROJECTS=lld;clang;compiler-rt',
    '-DLLVM_BUILD_LLVM_DYLIB=ON',
    '-DLLVM_LINK_LLVM_DYLIB=ON',
    '-DLLVM_SPLIT_LLVM_DYLIB=ON',
    '-DLLVM_ENABLE_RTTI=ON',
    '-DCMAKE_C_FLAGS=-w --unwindlib=libunwind',
    '-DCMAKE_CXX_FLAGS=-w --unwindlib=libunwind',
    '-DCMAKE_EXE_LINKER_FLAGS=-Wl,--no-insert-timestamp -lunwind',
    '-DCMAKE_SHARED_LINKER_FLAGS=-Wl,--no-insert-timestamp -lunwind',
    '-DCOMPILER_RT_USE_BUILTINS_LIBRARY=TRUE',
    '-DCOMPILER_RT_USE_LLVM_UNWINDER=OFF',
    '-DSANITIZER_CXX_ABI=libc++',
    '-DLLVM_HOST_TRIPLE=x86_64-w64-mingw32',
    '-DLLVM_USE_SYMLINKS=OFF',
  ]) assert.ok(llvmCfg.args.includes(flag), flag);
  const xmlCfg = cmakeCalls.find((c) => c.args.includes(work + '/xml2-build') && c.args.includes('-G'));
  assert.ok(xmlCfg);
  for (const flag of ['-DLIBXML2_WITH_PYTHON=OFF', '-DLIBXML2_WITH_ICONV=OFF', '-DLIBXML2_WITH_LZMA=OFF', '-DLIBXML2_WITH_ZLIB=OFF', '-DBUILD_SHARED_LIBS=ON'])
    assert.ok(xmlCfg.args.includes(flag), flag);
  const lldbCfg = cmakeCalls.find((c) => c.args.includes(work + '/lldb-build') && c.args.includes('-G'));
  assert.ok(lldbCfg);
  for (const flag of [
    '-DLLDB_ENABLE_CANGJIE_EXPR=OFF',
    '-DLLVM_DIR=' + work + '/llvm-build/lib/cmake/llvm',
    '-DClang_DIR=' + work + '/llvm-build/lib/cmake/clang',
    '-DLLDB_ENABLE_LIBXML2=ON',
    '-DLIBXML2_LIBRARY=' + work + '/xml2-stage/lib/libxml2.dll.a',
  ]) assert.ok(lldbCfg.args.includes(flag), flag);
  const tc = fs.readFileSync(work + '/linux_cross_windows_x64_toolchain.cmake', 'utf8');
  assert.doesNotMatch(tc, /CANGJIE_BUILD_CJC|mingw_x86_64_toolchain/);
});
