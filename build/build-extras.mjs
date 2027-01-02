#!/usr/bin/env node
import { hasExtendedTools, javaInteropFiles } from './extras/components.mjs';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { HOST_TRIPLES } from './compiler/link-options.mjs';
import {
  copyTree,
  darwinStdTargetArgs,
  ensureDir,
  loadPins,
  main,
  overlayDarwinStdTuple,
  parseCliArgs,
  repo,
  repoCheckoutDir,
  rmrf,
  run,
  runCapture,
  withDarwinWorkSdk,
} from './common.mjs';
import { prepareCjpmBuild, hasCjpmManifest, targetTriple, withCjpmSource } from './lib/cjpm.mjs';
import { jobs, parallelCompilerBudget } from './lib/budget.mjs';
import {
  darwinBuildPyArgs,
  darwinCrossConfig,
  darwinCrossEnvironment,
  darwinLinkerFlags,
  darwinToolchain,
  finalizeDarwinBinary,
  finalizeDarwinLibraries,
} from './lib/darwin-cross.mjs';
import { cleanSdkEnvironment, resolveHostPython } from './lib/environment.mjs';
import {
  WASM_TARGETS,
  checkDarwinArch,
  crossTuples,
  darwinOnLinux,
  darwinX64OnArm,
  homebrewPrefix,
  sdkPlatform,
} from './lib/platforms.mjs';
import {
  ensureLinuxToolRunpath,
  installCjdb,
  installEnvsetup,
  installToolLibraries,
} from './lib/sdk-install.mjs';
import { CANGJIE_PASSES_ARCHIVE, WASM_STDX_LIBRARIES, assertStdxInstall, assertWasmStdxInstall } from './package/layout.mjs';

export function prepareJavaInteropCjcShim(sdk, work) {
  // Upstream javaInterop build.py extracts libjava.internal.a expecting a single
  // java.internal.o member; force --apc=1 so adaptive -O2 APC does not split it.
  const shimDir = path.join(work, 'java-cjc-bin');
  const shimPath = path.join(shimDir, 'cjc');
  const cjcPath = path.join(sdk, 'bin', 'cjc');
  ensureDir(shimDir);
  const quoted = `'${cjcPath.replaceAll("'", "'\\''")}'`;
  fs.writeFileSync(shimPath, `#!/bin/sh\nexec ${quoted} --apc=1 "$@"\n`, { mode: 0o755 });
  return shimDir;
}

export function prepareJavaInteropClangShim(sdk, work, searchPath) {
  // c_core.c includes the Cangjie.h next to it, whose RuntimeParam layout is not this
  // runtime's. Include the SDK header first; the shared CANGJIE_H guard skips the other.
  const header = path.join(sdk, 'runtime/include/Cangjie.h');
  if (!fs.statSync(header, { throwIfNoEntry: false })?.isFile()) throw Error('missing SDK runtime header: ' + header);
  const shimDir = path.join(work, 'java-cjc-bin');
  const clang = searchPath.split(':').filter(dir => dir && dir !== shimDir)
    .map(dir => path.join(dir, 'clang')).find(file => fs.existsSync(file));
  if (!clang) throw Error('Java interop needs clang on PATH: ' + searchPath);
  ensureDir(shimDir);
  const quote = value => `'${value.replaceAll("'", "'\\''")}'`;
  fs.writeFileSync(path.join(shimDir, 'clang'),
    `#!/bin/sh\nexec ${quote(clang)} -include ${quote(header)} "$@"\n`, { mode: 0o755 });
}

export function javaInteropBuildEnvironment(env, sdk, work, loader, sharedBudget) {
  const home = env.JAVA_HOME;
  const cache = Object.fromEntries(
    Object.entries(env).filter(([key]) =>
      key.startsWith('SCCACHE_') ||
      /^(?:CMAKE_(?:C|CXX|CANGJIE)|CANGJIE)_COMPILER_LAUNCHER$/.test(key) ||
      key === 'CJPM_CJC_WRAPPER',
    ),
  );
  return {
    ...cache,
    CANGJIE_BUILD_JOBS: sharedBudget ? '1' : env.CANGJIE_BUILD_JOBS,
    cjHeapSize: sharedBudget?.cjHeapSize ?? env.cjHeapSize,
    LC_ALL: 'C',
    TZ: 'UTC',
    JAVA_HOME: home,
    CANGJIE_HOME: sdk,
    HOME: work + '/home',
    PATH: [work + '/java-cjc-bin', home + '/bin', sdk + '/bin', '/usr/lib/llvm-15/bin', '/usr/bin', '/bin'].join(':'),
    ...(env[loader] ? { [loader]: env[loader] } : {}),
  };
}

export function prepareToolsFrontend(sdk, work, platform, env, buildSdk = sdk) {
  // The pinned tools accept one shim path; cjhead even passes it before the
  // frontend archives. Keep the backend in the archive that references it.
  const toolCjo = work + '/frontend-cjo';
  const codegen = toolCjo + '/codegen@cjcj/libcodegen@cjcj.a';
  rmrf(toolCjo);
  fs.cpSync(sdk + '/share/cjcj/cjo', toolCjo, {
    recursive: true,
    dereference: true,
    mode: fs.constants.COPYFILE_FICLONE,
  });
  fs.accessSync(codegen); // llvm-ar would create a missing archive
  const ar = buildSdk + '/third_party/llvm/bin/llvm-ar' + platform.exe;
  run(ar, ['rs', codegen, sdk + '/share/cjcj/runtime_shim/cjc_llvm_backend.o'], { env });
  // The backend registers the Cangjie passes and alias analysis. Tools that load the
  // whole archive (Darwin cjcompat uses -force_load) need those definitions beside it.
  const passes = path.join(sdk, CANGJIE_PASSES_ARCHIVE);
  fs.accessSync(passes);
  run(ar, ['qLs', codegen, passes], { env });
  // The tools accept one LLVM DLL. Include the split Foundation DLL's import
  // records for LLVMCore and LLVMSupport so MinGW can resolve them as well.
  if (platform.llvmFoundationLibrary) {
    const bin = env.CJCJ_WINDOWS_TOOLCHAIN + '/bin';
    const dll = platform.llvmFoundationLibrary;
    const def = work + '/llvm-foundation.def';
    const imports = work + '/' + dll + '.a';
    fs.writeFileSync(
      def,
      runCapture(bin + '/gendef.exe', ['-', sdk + '/third_party/llvm/bin/' + dll], { env }),
    );
    run(bin + '/llvm-dlltool.exe', ['-m', 'i386:x86-64', '-d', def, '-l', imports], { env });
    run(ar, ['qLs', codegen, imports], { env });
  }
  return toolCjo;
}

// On Windows, CJCJ_NATIVE_OPENSSL_LIB points at MSYS2's full /mingw64/lib
// directory, which also contains MSYS2's libmingw32.a / libmsvcrt.a. Passing
// that directory to stdx --target-lib injects -L<msys2>/mingw64/lib globally
// ahead of llvm-mingw's CRT libraries, breaking dllcrt2.o links. Stage an
// isolated prefix containing only OpenSSL headers and import/static libraries.
export function stageWindowsOpenSslPrefix(opensslLib, stageDir) {
  if (!opensslLib || !fs.existsSync(opensslLib))
    throw Error('missing Windows OpenSSL lib dir: ' + opensslLib);
  const srcInclude = path.join(path.dirname(opensslLib), 'include', 'openssl');
  if (!fs.existsSync(path.join(srcInclude, 'opensslv.h'))) {
    throw Error('missing Windows OpenSSL headers under ' + srcInclude);
  }
  const libDir = path.join(stageDir, 'lib');
  const includeDir = path.join(stageDir, 'include', 'openssl');
  rmrf(stageDir);
  ensureDir(libDir);
  copyTree(srcInclude, includeDir);
  let hasCrypto = false;
  let hasSsl = false;
  for (const name of fs.readdirSync(opensslLib)) {
    if (!/^(?:lib)?(?:crypto|ssl)\./i.test(name)) continue;
    const srcPath = path.join(opensslLib, name);
    if (!fs.statSync(srcPath).isFile()) continue;
    fs.copyFileSync(srcPath, path.join(libDir, name));
    if (/^(?:lib)?crypto\./i.test(name)) hasCrypto = true;
    if (/^(?:lib)?ssl\./i.test(name)) hasSsl = true;
  }
  if (!hasCrypto || !hasSsl) {
    throw Error('missing OpenSSL crypto/ssl libraries under ' + opensslLib);
  }
  return libDir;
}

// The two build commands read the core SDK and write distinct source
// trees. Wait for both children even on failure before installing into the SDK.
export async function buildStagedExtras(defaultCmd, builds) {
  const results = await Promise.allSettled(builds.map(({ cmd = defaultCmd, args, opts }) =>
    new Promise((resolve, reject) => {
      const child = spawn(cmd, args, { ...opts, stdio: 'inherit' });
      child.on('error', reject);
      child.on('close', (code, signal) => {
        if (code === 0) resolve();
        else reject(Error(`build in ${opts.cwd} exited ${signal || code}`));
      });
    }),
  ));
  const errors = results.filter(result => result.status === 'rejected').map(result => result.reason);
  if (errors.length === 1) throw errors[0];
  if (errors.length > 1) throw new AggregateError(errors, errors.map(error => error.message).join('\n'));
}

/**
 * Runs independent SDK tool builds with bounded concurrency and waits for all
 * active children before propagating failures. `cjpm` is always run first
 * because `cjfmt`, `lsp`, and `cjlint` consume the installed `cjpm` binary.
 */
// An explicit cjHeapSize/CJCJ_HEAP_SIZE (vars.cjHeapSize in release.yml) is a per-compiler
// heap ceiling, not a reason to serialize (build/lib/budget.mjs): the memory-derived job
// count still bounds the compilers alive at once. Java interop takes one of those slots
// beside stdx, and two tools split the job count between them, so neither overlap runs
// more compilers than the serial path. Only an explicit --jobs pins the plain order.
export function javaRunsBesideStdx(steps, budgetJobs, explicitJobs) {
  return steps.includes('java-interop') && steps.includes('stdx') && Number(budgetJobs) > 1 && !explicitJobs;
}

export function sdkToolConcurrency(canSpawnAsync, budgetJobs, explicitJobs) {
  return canSpawnAsync && !explicitJobs ? Math.max(1, Math.min(2, Number(budgetJobs))) : 1;
}

// Longest-processing-time-first weights for parallel SDK tool builds (derived from Release
// wall-clock timings: cjlint ~60s, lsp ~55s, cjcompat ~40s, cjhead ~26s, lighter tools <20s).
// Scheduling heavy tools first prevents a 60s straggler from running alone at the tail.
const TOOL_BUILD_WEIGHT = Object.freeze({
  cjlint: 60,
  lsp: 55,
  cjcompat: 40,
  cjhead: 26,
  cjfmt: 18,
  hle: 16,
  'cjtrace-recover': 12,
  cjcov: 8,
  cjprof: 8,
});

export function orderToolsForConcurrency(entries) {
  return [...entries].sort(([a], [b]) => (TOOL_BUILD_WEIGHT[b] ?? 0) - (TOOL_BUILD_WEIGHT[a] ?? 0));
}

export async function runToolsWithConcurrency(entries, worker, concurrency = 1) {
  const limit = Math.max(1, Number(concurrency) || 1);
  const first = entries.filter(([name]) => name === 'cjpm');
  const rawRest = entries.filter(([name]) => name !== 'cjpm');
  for (const [name, args] of first) await worker(name, args);
  if (!rawRest.length) return;
  if (limit === 1 || rawRest.length === 1) {
    for (const [name, args] of rawRest) await worker(name, args);
    return;
  }
  const rest = orderToolsForConcurrency(rawRest);
  let cursor = 0;
  const errors = [];
  const lane = async () => {
    while (cursor < rest.length) {
      const [name, args] = rest[cursor++];
      try {
        await worker(name, args);
      } catch (error) {
        errors.push(error);
      }
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, rest.length) }, lane));
  if (errors.length === 1) throw errors[0];
  if (errors.length > 1) throw new AggregateError(errors, errors.map(e => e.message).join('\n'));
}

/** A prefixed Darwin OpenSSL 3 library directory; Linux has no Homebrew to fall back to. */
export function darwinOpensslLibrary(env, linuxCross) {
  if (env.CJCJ_NATIVE_OPENSSL_LIB) return env.CJCJ_NATIVE_OPENSSL_LIB;
  if (linuxCross)
    throw Error('Missing CJCJ_NATIVE_OPENSSL_LIB. Run node build/setup.mjs darwin-openssl first');
  return homebrewPrefix() + '/opt/openssl@3/lib';
}

/** CMake toolchain of the cjtrace-recover project, whose only compiler is cjc. */
function cjtraceToolchain(platform, triple, config, env) {
  if (config) return darwinToolchain(config) + `set(CANGJIE_TRIPLE ${triple})\n`;
  return [
    'set(CMAKE_SYSTEM_NAME Darwin)',
    'set(CMAKE_SYSTEM_PROCESSOR x86_64)',
    'set(CMAKE_OSX_ARCHITECTURES x86_64)',
    'set(CANGJIE_TRIPLE ' + triple + ')',
    'set(CMAKE_SYSROOT [[' + env.SDKROOT + ']])',
    '',
  ].join('\n');
}

function runAsync(cmd, args, opts) {
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, args, { ...opts, stdio: 'inherit' });
    child.on('error', reject);
    child.on('close', (code, signal) => {
      if (code === 0) resolve();
      else reject(Error([cmd, ...args].join(' ') + ' exited ' + (signal || code)));
    });
  });
}

/** cjc options of host stdx builds: native targets expose the local-mode API. */
const STDX_COMPILE_ARGS = Object.freeze([
  '--build-args=--experimental',
  '--build-args=--enable-local-mode',
  '--build-args=--cfg',
  '--build-args=local_mode_api=on',
]);
/**
 * cjc options of wasm32 stdx builds: WebAssembly targets forbid local-mode lowering
 * (ArenaRuntimeChecks / IRBuilder) and match Wasm32 stdlib's local_mode_api=off.
 */
const WASM_STDX_COMPILE_ARGS = Object.freeze([
  '--build-args=--experimental',
  '--build-args=--enable-local-mode',
  '--build-args=--cfg',
  '--build-args=local_mode_api=off',
]);
const WASM_STDX_TOOLS = Object.freeze(['clang', 'clang++', 'llvm-ar', 'llvm-ranlib']);

/**
 * stdx/build.py arguments for a wasm32 `target`. All four targets pass
 * `--target-sysroot` explicitly because wasm32_toolchain.cmake and Zlib.cmake consume
 * CANGJIE_TARGET_SYSROOT.
 */
export function wasmStdxBuildArgs({ target, sdk, sysroot, jobs: jobCount }) {
  if (!WASM_TARGETS.includes(target))
    throw Error(`unsupported stdx --target '${target}' (expected ${WASM_TARGETS.join(' or ')})`);
  return [
    '-I', 'build.py', 'build', '-t', 'release',
    '--target', target,
    '--target-toolchain', sdk + '/third_party/llvm/bin',
    '--target-sysroot', sysroot,
    ...WASM_STDX_COMPILE_ARGS,
    '--jobs', jobCount,
  ];
}

// The original stdx manifest delegates both build phases to cjpm_build.py.
// Recognize that bridge without rewriting the checkout or retrying a failed build.
export function nativeStdx(dir) {
  if (!hasCjpmManifest(dir)) return false;
  const script = path.join(dir, 'build.cj');
  return !fs.existsSync(script) || !fs.readFileSync(script, 'utf8').includes('cjpm_build.py');
}

// stdx's build.cj takes the target and C tools from STDX_*. Its post-build step stages
// <target dir>/<tuple>/{static,dynamic}/stdx. It has no reduced package set, so callers that
// need only the minimal stdx get a full one.
function buildCjpmStdx(input) {
  return withCjpmSource(input.cwd, input.work, (cwd, work) => buildPrivateStdx({ ...input, cwd, work }));
}

// Run against the actual guest overlay. A host version string alone cannot establish
// target support, and a successful static package build does not prove its FFI links.
function probeGuest({ options, sdk, key, tuple, env, work }) {
  const cwd = path.join(work, 'guest_probe');
  ensureDir(path.join(cwd, 'src'));
  fs.writeFileSync(path.join(cwd, 'cjpm.toml'),
    '[package]\nname = "guest_probe"\nversion = "1.0.0"\ncjc-version = "1.0.0"\noutput-type = "static"\n');
  fs.writeFileSync(path.join(cwd, 'src/probe.cj'), 'package guest_probe\npublic func probe(): Int64 { 1 }\n');
  const probe = prepareCjpmBuild({ options, cwd, sdk, key, tuple, env, targetDir: path.join(work, 'probe-out') });
  probe.run();
  fs.accessSync(path.join(probe.release, 'guest_probe/guest_probe.cjo'));
}

function linkGuestStdx(build, target, install, work) {
  const stdx = path.join(install, 'static/stdx');
  const source = path.join(work, 'consumer.cj');
  const output = path.join(work, 'consumer.wasm');
  fs.writeFileSync(source, `import std.ast.*
import std.io.*
import stdx.encoding.json.*
import stdx.compress.zlib.*
import stdx.syntax.*
main() {
    let name = parseDecl(cangjieLex("func answer(): Int64 { 42 }")).identifier.value
    let parsed = parseText("let \${name} = 42").node.getOrThrow().toString()
    let stream = CompressOutputStream(ByteBuffer())
    stream.write((JsonValue.fromStr("42").toString() + parsed).toArray())
    stream.close()
}
`);
  const env = build.command.opts.env;
  run(env.CJPM_CJC, ['--target=' + target, source, '--import-path', stdx, '-L', stdx,
    ...[...WASM_STDX_LIBRARIES, 'stdx.compress.zlib'].map(name => '-l' + name), '-o', output], { cwd: work, env });
  fs.accessSync(output);
}

async function buildPrivateStdx({ options, sdk, cwd, env, tuple, work, dest, minimal, localModeApi, java }) {
  const wasm = Boolean(options.target);
  const useLocalModeApi = localModeApi ?? (!wasm && options.only !== 'cjpm');
  const key = options.target || sdkPlatform(options.platform).key;
  if (wasm) probeGuest({ options, sdk, key, tuple, env, work });
  const targetDir = path.join(work, 'cjpm-stdx-' + tuple);
  const build = prepareCjpmBuild({
    options, cwd, sdk, key, tuple, targetDir,
    env: { ...env, STDX_TARGET: targetTriple(key), STDX_TARGET_DIR: targetDir },
    // stdx.encoding.json selects its local-mode API with this cfg. Wasm and --only cjpm
    // (which can run on stage2.tar built without --local-mode-api) turn it off; full
    // non-Wasm host SDK builds run on final-stdlib built with --local-mode-api.
    args: ['--override-compile-option', '--cfg local_mode_api=' + (useLocalModeApi ? 'on' : 'off')],
  });
  if (java) await buildStagedExtras(java.cmd, [build.command, java]);
  else build.run();
  const install = path.join(targetDir, tuple);
  if (!fs.existsSync(path.join(install, 'static/stdx')))
    throw Error('missing cjpm stdx install for ' + tuple + ' under ' + targetDir);
  // build.py installed this version record. build.cj does not.
  const record = path.join(install, 'package.json');
  if (!fs.existsSync(record)) {
    const { opts } = build.command;
    const version = /\d+\.\d+\.\d+/.exec(runCapture(opts.env.CJPM_CJC, ['--version'], opts))?.[0];
    if (!version) throw Error('cannot read the version of ' + opts.env.CJPM_CJC);
    const source = JSON.parse(fs.readFileSync(path.join(cwd, 'package.json'), 'utf8'));
    fs.writeFileSync(record, JSON.stringify({
      cjc_version: version, version: version + '.' + source.version, description: '',
    }, null, 4) + '\n');
  }
  if (wasm) {
    assertWasmStdxInstall(targetDir, [tuple]);
    linkGuestStdx(build, key, install, work);
  } else if (!minimal) assertStdxInstall(targetDir, tuple);
  // Do not merge a previous package set (notably Windows fuzz) into the new install.
  const destination = path.join(dest, 'stdx', tuple);
  rmrf(destination);
  copyTree(install, destination);
}

function cleanStdxEnvironment(sdk, platform) {
  const env = cleanSdkEnvironment(sdk, platform);
  for (const key of Object.keys(env)) {
    if (/^(?:STDX_(?:CC|CXX|AR|SYSROOT|NATIVE_ONLY|DARWIN_LD|DARWIN_RT)|CANGJIE_STDX_PATH|CC|CXX|AR|CFLAGS|CXXFLAGS|LDFLAGS)$/i.test(key))
      delete env[key];
  }
  return env;
}

/**
 * Builds the static stdx of one wasm32 target into <out>/stdx (default <sdk>/stdx). `--out` is the
 * build-stdlib.mjs --cross output: its std is overlaid on a private copy of `--sdk`, which has only
 * the host one. Macro dylibs, cjpm, the tools and java-interop are host programs and never built here.
 */
async function buildWasmStdx(options) {
  const { target } = options;
  if (options.only !== 'stdx') throw Error('--target ' + target + ' only supports --only stdx');
  const parent = path.resolve(options.sdk);
  const out = path.resolve(options.out || parent);
  const tuple = crossTuples[target];
  const platform = sdkPlatform(options.platform);
  const build = async (sdk) => {
    const sysroot = path.resolve(process.env.CJCJ_WASI_SYSROOT || sdk + '/third_party/wasi-sysroot');
    const budget = parallelCompilerBudget(jobs, process.env, undefined, options.jobs);
    const required = [
      sdk + '/modules/' + tuple + '/std/std.core.cjo',
      sysroot + (['wasm32-wasip2', 'wasm32-wasip3'].includes(target) ? '/include/wasm32-wasip2/cjcj_network.h' : '/include/wasi/api.h'),
      ...WASM_STDX_TOOLS.map((tool) => sdk + '/third_party/llvm/bin/' + tool + platform.exe),
    ];
    const missing = required.filter((file) => !fs.existsSync(file));
    if (missing.length) throw Error(target + ' stdx build inputs are missing: ' + missing.join(', '));
    const env = Object.assign(cleanStdxEnvironment(sdk, platform.key), {
      CANGJIE_BUILD_JOBS: budget.jobs,
      cjHeapSize: budget.cjHeapSize,
      CJCJ_WASI_SYSROOT: sysroot,
      STDX_HOST_CANGJIE_HOME: sdk,
    });
    const opts = { cwd: repoCheckoutDir(path.resolve(options.sources), 'stdx'), env };
    const llvm = sdk + '/third_party/llvm/bin/';
    if (nativeStdx(opts.cwd)) return buildCjpmStdx({
      options, sdk, cwd: opts.cwd, tuple, localModeApi: false,
      env: {
        ...env, STDX_CC: llvm + 'clang' + platform.exe, STDX_CXX: llvm + 'clang++' + platform.exe,
        STDX_AR: llvm + 'llvm-ar' + platform.exe, STDX_SYSROOT: sysroot,
      }, work: path.resolve(options.work || out + '.stdx-work'), dest: out,
    });
    const args = wasmStdxBuildArgs({ target, sdk, sysroot, jobs: budget.jobs });
    const py = await resolveHostPython(parent);
    run(py, ['-I', 'build.py', 'clean'], opts);
    run(py, args, opts);
    run(py, ['-I', 'build.py', 'install', '--prefix', out + '/stdx'], opts);
  };
  if (out === parent) await build(parent);
  else
    await withDarwinWorkSdk(parent, out + '.stdx-work/sdk-', async (sdk) => {
      overlayDarwinStdTuple(out, sdk, tuple);
      // cjc's final link locates libc and the component adapters relative to its SDK.
      const sysroot = 'third_party/wasi-sysroot';
      if (fs.existsSync(path.join(out, sysroot))) {
        rmrf(path.join(sdk, sysroot));
        copyTree(path.join(out, sysroot), path.join(sdk, sysroot));
      }
      await build(sdk);
    });
  assertWasmStdxInstall(out + '/stdx', [tuple]);
}

// Files that each tool's build.mjs installs beside its binary: [source, path under tools/].
const WORKSPACE_TOOL_DATA = {
  cjpm: [['config/cangjie-repo.toml', 'config/cangjie-repo.toml']],
  cjfmt: [['config/cangjie-format.toml', 'config/cangjie-format.toml']],
  cjlint: [['config', 'config']],
  cjhead: ['LICENSE', 'COPYRIGHT', 'COPYRIGHT_EN', 'user_guide.md'].map(name => ['doc/' + name, 'share/cjhead/' + name]),
  'cjtrace-recover': ['LICENSE', 'COPYRIGHT'].map(name => ['doc/' + name, 'share/cjtrace-recover/' + name]),
};

async function buildExtras(options, darwinToolsSdk) {
  if (options.target !== undefined) return buildWasmStdx(options);
  const platform = sdkPlatform(options.platform);
  const src = path.resolve(options.sources);
  const sdk = path.resolve(options.sdk);
  const host = path.resolve(options['host-sdk'] || sdk);
  const work = path.resolve(options.work || sdk + '.extras');
  const steps = (
    options.only || 'stdx,tools' + (platform.key === 'linux-x64' ? ',java-interop' : '')
  ).split(',');
  // setup.mjs unpack-apple-sdks exports MACOS_SDK_ROOT. The Darwin SDK's own cjc cannot run here.
  const linuxCross = darwinOnLinux(platform) && Boolean(process.env.MACOS_SDK_ROOT);
  if (linuxCross && !options['host-sdk'])
    throw Error('cross-compiling ' + platform.key + ' extras on Linux requires --host-sdk');
  const crossHost = darwinX64OnArm(platform) || linuxCross;
  if (steps.includes('tools') && crossHost && !darwinToolsSdk) {
    if (!options['host-sdk'] || !options['target-node'])
      throw Error('cross-compiled ' + platform.key + ' tools require --host-sdk and --target-node');
    return withDarwinWorkSdk(host, work + (linuxCross ? '/tools-linux-' : '/tools-arm64-'), (buildSdk) => buildExtras(options, buildSdk));
  }
  // The compilers and macros run on this key's platform, never on the target.
  const hostKey = linuxCross ? 'linux-x64' : 'darwin-arm64';
  const appleArch = platform.arch === 'arm64' ? 'arm64' : 'x86_64';
  const stdx = repoCheckoutDir(src, 'stdx');
  const cjpmStdx = nativeStdx(stdx);
  let env = cjpmStdx ? cleanStdxEnvironment(sdk, platform.key) : cleanSdkEnvironment(sdk, platform.key);
  // The workspace builds native Linux and macOS tools. Windows and cross builds
  // still go through the tools repository's own build.mjs.
  const cjpmTools = platform.os !== 'win32' && !crossHost && hasCjpmManifest(src + '/tools');
  const py = steps.includes('java-interop') || (!cjpmStdx && (steps.includes('stdx') || steps.includes('cjpm')))
    ? await resolveHostPython(sdk) : undefined;
  const jobCount = options.jobs || jobs;
  ensureDir(work);
  const darwinCross = linuxCross ? darwinCrossConfig(platform, work) : null;
  const checkTarget = (file) => checkDarwinArch(file, appleArch, { thin: true, lipo: darwinCross?.lipo });
  installEnvsetup(sdk, platform);
  Object.assign(env, { CANGJIE_BUILD_JOBS: jobCount, STDX_HOST_CANGJIE_HOME: sdk });
  for (const key of ['CFLAGS', 'CXXFLAGS'])
    env[key] = [env[key], '-ffile-prefix-map=' + src + '=.', '-fdebug-compilation-dir=.']
      .filter(Boolean)
      .join(' ');
  if (platform.os === 'linux')
    Object.assign(env, {
      LDFLAGS: '-fuse-ld=lld',
      CC: '/usr/lib/llvm-15/bin/clang',
      CXX: '/usr/lib/llvm-15/bin/clang++',
    });
  const cjpmOnly = options.only === 'cjpm';
  if (cjpmOnly && platform.os !== 'linux') throw Error('--only cjpm requires a Linux host');
  const minimalStdx = cjpmOnly || options['stdx-subset'] === 'minimal';
  if (options['stdx-subset'] !== undefined && !['full', 'minimal'].includes(options['stdx-subset'])) {
    throw Error(`unsupported --stdx-subset '${options['stdx-subset']}' (expected full or minimal)`);
  }
  const budget = parallelCompilerBudget(jobs, process.env, undefined, options.jobs);
  const parallelJava = javaRunsBesideStdx(steps, budget.jobs, options.jobs);
  let java;
  if (steps.includes('java-interop')) {
    if (platform.key !== 'linux-x64') throw Error('Java interop needs linux-x64');
    const home = env.JAVA_HOME;
    // Reserve one compiler slot for Java while stdx consumes the remaining slots.
    const jenv = javaInteropBuildEnvironment(env, sdk, work, platform.loader, parallelJava ? budget : undefined);
    if (parallelJava) budget.jobs = String(Number(budget.jobs) - 1);
    ensureDir(jenv.HOME);
    if (!/^javac 17(?:\.|$)/.test(runCapture(home + '/bin/javac', ['-version']).trim()))
      throw Error('JDK 17 required');
    prepareJavaInteropCjcShim(sdk, work);
    prepareJavaInteropClangShim(sdk, work, jenv.PATH);
    java = {
      cmd: py,
      opts: { cwd: src + '/javaInterop/java', env: jenv },
      args: ['-I', '-B', 'build/build.py', 'build', '-t', 'release',
        '--target-lib', platform.tuple, '--target', 'x86_64-linux-gnu'],
    };
  }

  // The pinned cjpm links static stdx (JSON, HTTP, TLS, compression, etc.).
  // Skip the compiler-facing packages and test libraries in the CI-only build.
  if (cjpmOnly || steps.includes('stdx')) {
    let opensslRaw;
    if (platform.os === 'linux')
      opensslRaw = '/usr/lib/' + (platform.arch === 'arm64' ? 'aarch64' : 'x86_64') + '-linux-gnu';
    else if (platform.os === 'win32') opensslRaw = env.CJCJ_NATIVE_OPENSSL_LIB;
    else opensslRaw = darwinOpensslLibrary(env, linuxCross);
    const openssl =
      platform.os === 'win32'
        ? stageWindowsOpenSslPrefix(opensslRaw, work + '/openssl-win')
        : opensslRaw;
    const cross = crossHost;
    const buildStdX = async (stage2) => {
      // The private stage2 copy must contain both tuples for host macros and target imports.
      const stdEnv = cross ? cleanSdkEnvironment(stage2, hostKey, env) : { ...env };
      if (cross) {
        overlayDarwinStdTuple(sdk, stage2, platform.tuple);
        stdEnv.CANGJIE_LSP_PATH = sdk + '/tools/lib';
        stdEnv.STDX_HOST_CANGJIE_HOME = stage2;
        delete stdEnv.CMAKE_TOOLCHAIN_FILE;
      }
      if (darwinCross) {
        Object.assign(stdEnv, darwinCrossEnvironment(darwinCross, stdEnv));
        stdEnv.OPENSSL_ROOT_DIR = path.dirname(openssl);
        stdEnv.LDFLAGS = [stdEnv.LDFLAGS, darwinLinkerFlags(darwinCross)].filter(Boolean).join(' ');
      }
      Object.assign(stdEnv, { CANGJIE_BUILD_JOBS: budget.jobs, cjHeapSize: budget.cjHeapSize });
      const opts = { cwd: stdx, env: stdEnv };
      if (cjpmStdx) {
        // Linux uses the CC and CXX set above. build.cj ignores those for cross Windows builds.
        const mingw = env.CJCJ_WINDOWS_TOOLCHAIN;
        const tools = darwinCross
          ? { STDX_CC: darwinCross.cc, STDX_CXX: darwinCross.cxx, STDX_AR: darwinCross.ar, STDX_SYSROOT: darwinCross.sdk,
              STDX_DARWIN_LD: darwinCross.linker, STDX_DARWIN_RT: darwinCross.compilerRt }
          : platform.os === 'darwin' ? { STDX_CC: '/usr/bin/clang', STDX_CXX: '/usr/bin/clang++' }
            : platform.os === 'win32' && mingw
              ? { STDX_CC: mingw + '/bin/clang.exe', STDX_CXX: mingw + '/bin/clang++.exe' } : {};
        // Linux takes OpenSSL's headers from the system. The others have a prefix of their own.
        if (platform.os !== 'linux') tools.OPENSSL_ROOT_DIR = path.dirname(openssl);
        await buildCjpmStdx({
          options, sdk: stage2, cwd: opts.cwd, tuple: platform.tuple, work, dest: sdk,
          minimal: minimalStdx, localModeApi: !cjpmOnly, java: parallelJava ? java : undefined,
          env: { ...stdEnv, ...tools },
        });
      } else {
        // Keep the launcher environment for build.py's fresh CMake configure.
        run(py, ['-I', 'build.py', 'clean'], opts);
        // stdx/build.py:481-512 searches PATH for clang/clang++ unless --target-toolchain
        // is set; select Apple /usr/bin rather than the SDK's LLVM 15 clang++ on native Darwin.
        let stdxTargetArgs = [];
        if (darwinCross) stdxTargetArgs = darwinBuildPyArgs(darwinCross);
        else if (cross) stdxTargetArgs = darwinStdTargetArgs(stdEnv);
        else if (platform.os === 'darwin') stdxTargetArgs = ['--target-toolchain', '/usr/bin'];
        const args = [
          '-I',
          'build.py',
          'build',
          '-t',
          'release',
          ...stdxTargetArgs,
          ...(minimalStdx ? ['--skip-chir', '--skip-syntax', '--without-effect-handlers'] : []),
          '--target-lib=' + openssl,
          ...STDX_COMPILE_ARGS,
          '--jobs',
          budget.jobs,
        ];
        if (parallelJava) await buildStagedExtras(py, [{ args, opts }, java]);
        else run(py, args, opts);
        // Pinned build.py discovers the build-libs-* directory after clean.
        run(py, ['-I', 'build.py', 'install', '--prefix', sdk + '/stdx'], opts);
      }
      if (cross && !minimalStdx) {
        const libs = sdk + '/stdx/' + platform.tuple + '/dynamic/stdx';
        for (const name of [
          'libstdx.syntax',
          'libstdx.chir',
          'libstdx.plugin.manager',
          'lib-macro_stdx.chir.to_string_macro',
          'lib-macro_stdx.plugin',
        ])
          checkTarget(libs + '/' + name + '.dylib');
      }
      if (darwinCross)
        for (const kind of ['dynamic', 'static']) {
          // The macro packages of static stdx are dylibs too.
          const libs = sdk + '/stdx/' + platform.tuple + '/' + kind + '/stdx';
          if (kind === 'dynamic' || fs.existsSync(libs)) finalizeDarwinLibraries(libs, darwinCross);
        }
    };
    if (cross) {
      if (darwinToolsSdk) await buildStdX(darwinToolsSdk);
      else await withDarwinWorkSdk(host, work + (darwinCross ? '/stage2-linux-' : '/stage2-arm64-'), buildStdX);
    } else await buildStdX(sdk);
  }
  const tools = src + '/tools';
  const buildSdk = darwinToolsSdk || sdk;
  const darwinTarget = darwinToolsSdk && HOST_TRIPLES[platform.platform];
  const targetNode = darwinTarget ? path.resolve(options['target-node']) : process.execPath;
  if (darwinTarget) {
    // Keep the runnable host SDK intact. The tool recipes read CJCJ_DARWIN_TOOL_TARGET,
    // use the staged compiler and both tuples, and link against the final target frontend.
    // The stdx step above already overlaid the target tuple onto this same SDK copy.
    if (!(cjpmOnly || steps.includes('stdx'))) overlayDarwinStdTuple(sdk, buildSdk, platform.tuple);
    env = cleanSdkEnvironment(buildSdk, hostKey, env);
    if (darwinCross) env = darwinCrossEnvironment(darwinCross, env);
    env.CJCJ_DARWIN_TOOL_TARGET = darwinTarget;
    // cjtrace-recover's CMake project already supports a cross-toolchain file.
    env.CMAKE_TOOLCHAIN_FILE = work + '/cjtrace-' + platform.key + '.cmake';
    fs.writeFileSync(env.CMAKE_TOOLCHAIN_FILE, cjtraceToolchain(platform, darwinTarget, darwinCross, env));
  }
  const origin = platform.os === 'darwin' ? '@loader_path' : '$ORIGIN';
  env.CANGJIE_STDX_PATH = sdk + '/stdx/' + platform.tuple + '/static/stdx';
  const cjpmArgs = [
    '-t', 'release', '--jobs', jobCount,
    ...(platform.os !== 'win32' ? ['--set-rpath', origin + '/../../runtime/lib/' + platform.tuple] : []),
  ];

  function installToolBinary(name, roots) {
    const binary = name === 'lsp' ? 'cangjie-lsp' : name;
    const publicName = name === 'lsp' ? 'LSPServer' : name;
    // cjpm names a binary after its package, so the workspace names use underscores.
    const candidates = [binary, binary.replaceAll('-', '_'),
      ...(name === 'lsp' ? ['lsp', publicName] : name === 'hle' ? ['main'] : [])];
    const installed = roots.flatMap(root => candidates.map(candidate => path.join(root, 'bin', candidate + platform.exe)))
      .find((file) => fs.existsSync(file));
    if (!installed) throw Error('missing installed ' + name + ' binary under ' + roots.join(', '));
    copyTree(installed, sdk + '/tools/bin/' + publicName + platform.exe);
    ensureLinuxToolRunpath(sdk + '/tools/bin/' + publicName + platform.exe, platform);
    if (darwinCross) finalizeDarwinBinary(sdk + '/tools/bin/' + publicName, darwinCross);
    if (platform.key === 'darwin-x64' || darwinCross) checkTarget(sdk + '/tools/bin/' + publicName);
  }

  function installBuiltTool(name, prefix) {
    installToolBinary(name, [prefix]);
    installToolData(prefix);
  }

  function installToolData(prefix) {
    for (const part of ['config', 'share', 'dtsparser'])
      if (fs.existsSync(prefix + '/' + part))
        copyTree(prefix + '/' + part, sdk + '/tools/' + part);
    installToolLibraries(prefix + '/lib', sdk, platform);
  }

  function buildToolsWorkspace(names) {
    const build = prepareCjpmBuild({
      options, cwd: tools, sdk: buildSdk, key: platform.key, tuple: platform.tuple,
      targetDir: path.join(work, 'cjpm-tools-' + platform.key),
      env: { ...env, CANGJIE_BUILD_JOBS: budget.jobs, cjHeapSize: budget.cjHeapSize },
    });
    // Non-extended platforms omit the Java and analysis tools. cjpm owns
    // compilation concurrency and resolves dependencies for each selected member.
    if (!cjpmOnly && hasExtendedTools(platform)) build.run();
    else for (const name of names) build.run('--member', 'packages/' + (name === 'lsp' ? 'lsp/server' : name));
    // The workspace builds binaries only. Their data files come from the sources.
    for (const name of names) {
      installToolBinary(name, [build.release]);
      for (const [from, to] of WORKSPACE_TOOL_DATA[name] ?? [])
        copyTree(path.join(tools, 'packages', name, from), path.join(sdk, 'tools', to));
    }
  }

  function toolCommandArgs(name, phase, prefix, extra) {
    return [
      tools + '/build.mjs',
      phase,
      '--tool',
      name,
      '--build-root',
      work + '/build',
      ...(phase === 'install' ? ['--prefix', prefix] : []),
      '--',
      ...extra,
    ];
  }

  function buildTool(name, args) {
    const prefix = work + '/install/' + name;
    run(process.execPath, toolCommandArgs(name, 'build', prefix, args), { cwd: tools, env });
    run(
      process.execPath,
      toolCommandArgs(name, 'install', prefix, name === 'cjlint' ? ['--analysis-sdk', sdk] : []),
      { cwd: tools, env },
    );
    installBuiltTool(name, prefix);
  }

  async function buildToolStageAsync(name, args, toolEnv) {
    const prefix = work + '/install/' + name;
    await runAsync(process.execPath, toolCommandArgs(name, 'build', prefix, args), {
      cwd: tools,
      env: toolEnv,
    });
    await runAsync(
      process.execPath,
      toolCommandArgs(name, 'install', prefix, name === 'cjlint' ? ['--analysis-sdk', sdk] : []),
      { cwd: tools, env: toolEnv },
    );
    return prefix;
  }

  if (cjpmOnly) {
    if (cjpmTools) buildToolsWorkspace(['cjpm']);
    else buildTool('cjpm', cjpmArgs);
  }
  if (steps.includes('tools')) {
    const sha = runCapture('git', ['-C', repo, 'rev-parse', 'HEAD']).trim();
    const tsha = runCapture('git', ['-C', tools, 'rev-parse', 'HEAD']).trim();
    const cjo = sdk + '/share/cjcj/cjo';
    const rc = sdk + '/share/cjcj/runtime_shim/cjc_runtime_config.o';
    const shim = sdk + '/share/cjcj/runtime_shim/cjselfhost_llvmshim.o';
    const toolCjo = prepareToolsFrontend(sdk, work, platform, env, buildSdk);
    const llvm = sdk + '/third_party/llvm/' + platform.llvmDirectory + '/' + platform.llvmLibrary;
    const runtime = sdk + '/runtime/lib/' + platform.tuple;
    Object.assign(env, {
      CJFMT_FRONTEND_CJO: cjo,
      CJFMT_FRONTEND_LIB: cjo,
      CJFMT_FRONTEND_NATIVE: rc,
      CJFMT_FRONTEND_REF: sha,
      CJFMT_SOURCE_REF: tsha,
      // cjpm.toml in the tools repository names its compiler inputs by these.
      CANGJIE_FRONTEND_PATH: cjo,
      CANGJIE_FRONTEND_SHIM_PATH: path.dirname(shim),
    });
    if (platform.os === 'win32')
      Object.assign(env, {
        MINGW_PATH: env.CJCJ_WINDOWS_TOOLCHAIN,
        CJCJ_NATIVE_LLVM_BIN: env.CJCJ_NATIVE_LLVM_BIN ?? env.CJCJ_WINDOWS_TOOLCHAIN + '/bin',
        CC: env.CJCJ_WINDOWS_TOOLCHAIN + '/bin/clang.exe',
        CXX: env.CJCJ_WINDOWS_TOOLCHAIN + '/bin/clang++.exe',
      });
    const flags = {
      cjpm: cjpmArgs,
      cjfmt: [
        '-t', 'release', '--jobs', jobCount, '--cjpm-sdk',
        darwinTarget ? path.resolve(options['cjpm-sdk'] || host) : sdk,
        ...(darwinTarget ? ['--target', darwinTarget] : []),
      ],
      hle: ['-t', 'release'],
      cjcov: ['-t', 'release'],
      'cjtrace-recover': [
        '-t', 'release',
        // Only its CMake build takes these. The cjpm one reads CANGJIE_* and --cjpm-sdk.
        ...(fs.existsSync(tools + '/packages/cjtrace-recover/CMakeLists.txt') ? [
          '--cangjie-sdk',
          buildSdk,
          '--mangle-source',
          repo + '/packages/mangle/src',
          ...(platform.os !== 'win32'
            ? ['--set-rpath', origin + '/../../runtime/lib/' + platform.tuple]
            : []),
        ] : [
          '--cjpm-sdk',
          darwinTarget ? path.resolve(options['cjpm-sdk'] || host) : sdk,
        ]),
      ],
      cjcompat: [
        '--type',
        'release',
        '--sdk',
        buildSdk,
        '--compiler-source',
        repo,
        '--frontend-ref',
        sha,
        '--compiler-libs',
        toolCjo,
        '--runtime-config',
        rc,
        '--shim',
        shim,
        '--llvm',
        llvm,
        '--jobs',
        jobCount,
        '--tools-revision',
        tsha,
      ],
    };
    if (hasExtendedTools(platform)) {
      const lombok = options.lombok || env.CJPROF_LOMBOK_JAR;
      if (!lombok || !fs.existsSync(lombok)) throw Error('cjprof requires --lombok <jar>');
      env.CJPROF_LOMBOK_JAR = path.resolve(lombok);
      Object.assign(flags, {
        lsp: [
          '--sdk',
          sdk,
          '--cjpm',
          sdk + '/tools/bin/cjpm' + platform.exe,
          '--server',
          'stdio',
          '--jobs',
          jobCount,
          '--frontend-packages',
          toolCjo,
          '--runtime-config',
          rc,
          '--json-build',
          platform.os === 'win32' || cjpmStdx ? sdk + '/stdx' : stdx + '/build_temp/build',
          '--llvm-shim',
          shim,
          '--llvm-library',
          llvm,
        ],
        cjhead: [
          '--cjc',
          sdk + '/bin/cjc' + platform.exe,
          '--frontend-dir',
          toolCjo,
          '--shim',
          shim,
          '--runtime-config',
          rc,
          '--llvm-lib',
          llvm,
          '--frontend-commit',
          sha,
          '--source-commit',
          tsha,
          '--runtime-dir',
          runtime,
          '--jobs',
          jobCount,
        ],
        cjlint: [
          '--sdk',
          sdk,
          '--cjpm-sdk',
          sdk,
          '--analysis-sdk',
          sdk,
          '--frontend-source',
          repo,
          '--frontend-ref',
          sha,
          '--frontend-artifacts',
          toolCjo,
          '--frontend-runtime-object',
          rc,
          '--llvm-shim',
          shim,
          '--llvm-library',
          llvm,
          '--jobs',
          jobCount,
        ],
        cjprof: [
          '--sdk',
          sdk,
          '--jni-home',
          env.JAVA_HOME,
          '--runtime-header',
          sdk + '/runtime/include/Cangjie.h',
          '--lombok-jar',
          path.resolve(lombok),
        ],
      });
    }
    const parser = work + '/dtsparser';
    rmrf(parser);
    copyTree(tools + '/packages/hle/src/dtsparser', parser, {
      filter: (file) => !file.endsWith('.cj') && path.basename(file) !== 'node_modules',
    });
    const npmCli = path.join(path.dirname(process.execPath), 'node_modules/npm/bin/npm-cli.js');
    if (platform.os === 'win32')
      run(
        process.execPath,
        [npmCli, 'install', '--ignore-scripts', '--no-package-lock', '--no-audit', '--no-fund'],
        { cwd: parser },
      );
    else
      run('npm', ['install', '--ignore-scripts', '--no-package-lock', '--no-audit', '--no-fund'], {
        cwd: parser,
      });
    copyTree(path.resolve(options.cjbind), parser + '/node_modules/.bin/cjbind' + platform.exe);
    copyTree(targetNode, sdk + '/tools/bin/node' + platform.exe);
    // Node keeps the signature of its official distribution.
    if (platform.key === 'darwin-x64' || darwinCross) checkTarget(sdk + '/tools/bin/node');
    env.CJCJ_HLE_DEPENDENCIES = work + '/hle-dependencies.json';
    fs.writeFileSync(
      env.CJCJ_HLE_DEPENDENCIES,
      JSON.stringify({
        platform: platform.platform,
        node: {
          source: darwinTarget ? 'Node.js ' + platform.key + ' distribution' : 'host node',
          version: darwinTarget ? 'v' + loadPins().toolchains.node : process.version,
          path: targetNode,
        },
        modules: {
          source: tools + '/packages/hle/src/dtsparser/package.json',
          version: tsha,
          path: parser + '/node_modules',
        },
        cjbind: {
          source: 'cjbind',
          version: loadPins().toolchains.cjbind.version,
          path: path.resolve(options.cjbind),
        },
      }),
    );
    if (cjpmTools) {
      // cjprof also installs shared libraries and a Java bridge, which only its build.mjs makes.
      buildToolsWorkspace(Object.keys(flags).filter(name => name !== 'cjprof'));
      if (flags.cjprof) buildTool('cjprof', flags.cjprof);
      copyTree(parser, sdk + '/tools/dtsparser');
    } else {
      const toolBudget = parallelCompilerBudget(jobs, process.env, undefined, options.jobs);
      const canSpawnAsync = fs.existsSync(tools + '/build.mjs');
      const toolConcurrency = sdkToolConcurrency(canSpawnAsync, toolBudget.jobs, options.jobs);
      const perToolJobs = String(Math.max(1, Math.floor(Number(jobCount) / toolConcurrency)));
      const fallbackNote = toolConcurrency === 1 && options.jobs ? ' (serial fallback: explicit --jobs override)' : '';
      console.log(`SDK tools build concurrency=${toolConcurrency} perToolJobs=${perToolJobs}${fallbackNote}`);
      const parallelToolEnv = {
        ...env,
        CANGJIE_BUILD_JOBS: perToolJobs,
        cjHeapSize: toolBudget.cjHeapSize,
      };
      const adjustJobs = (args) => {
        if (toolConcurrency <= 1) return args;
        const copy = [...args];
        const idx = copy.indexOf('--jobs');
        if (idx >= 0 && idx + 1 < copy.length) copy[idx + 1] = perToolJobs;
        return copy;
      };
      const stagedPrefixes = new Map();
      await runToolsWithConcurrency(
        Object.entries(flags),
        async (name, args) => {
          if (name === 'cjpm' || toolConcurrency <= 1) {
            buildTool(name, args);
          } else {
            stagedPrefixes.set(name, await buildToolStageAsync(name, adjustJobs(args), parallelToolEnv));
          }
        },
        toolConcurrency,
      );
      // Copy parallel-built tool outputs into sdk/tools serially after all build children finish.
      for (const [name] of Object.entries(flags)) {
        if (stagedPrefixes.has(name)) installBuiltTool(name, stagedPrefixes.get(name));
      }
    }
    if (platform.os === 'linux' && fs.existsSync(sdk + '/third_party/llvm/bin/lldb'))
      installCjdb(sdk, platform);
  }
  if (java) {
    const prefix = work + '/java';
    if (!parallelJava) run(py, java.args, java.opts);
    run(
      py,
      ['-I', '-B', 'build/build.py', 'install', '--target', platform.platform, '--prefix', prefix],
      java.opts,
    );
    for (const file of javaInteropFiles(platform.tuple))
      copyTree(prefix + '/' + file, sdk + '/' + file);
  }
}

if (main(import.meta.url)) await buildExtras(parseCliArgs());
