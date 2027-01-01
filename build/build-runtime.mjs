#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import {
  copyTree,
  ensureDir,
  main,
  parseCliArgs,
  repoCheckoutDir,
  run,
  runCapture,
} from './common.mjs';
import { prepareCjpmBuild, hasCjpmManifest, targetTriple, withCjpmSource } from './lib/cjpm.mjs';
import { jobs } from './lib/budget.mjs';
import {
  darwinCrossConfig, darwinCrossEnvironment, finalizeDarwinBinary, iosCrossConfig,
  setIosCrossEnvironment, verifyDarwinRuntime, verifyIosRuntime,
} from './lib/darwin-cross.mjs';
import { verifyLinuxElfGlibcCeiling } from './lib/elf-glibc.mjs';
import { verifyWindowsRuntime, windowsCrossConfig } from './lib/windows-cross.mjs';
import { nativeBuildEnvironment, requireWindowsToolchain, resolveHostPython } from './lib/environment.mjs';
import { crossTuples, darwinX64OnArm, sdkPlatform } from './lib/platforms.mjs';
import { ensureRosetta } from './setup.mjs';

const WASM_TARGETS = new Set(['wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js']);
export const PURE_RUNTIME_TARGETS = Object.freeze([
  'linux-x64', 'linux-aarch64', 'darwin-arm64', 'darwin-x64', 'windows-x64',
  'android-aarch64', 'ohos-aarch64', 'ohos-x86_64',
  'ios-aarch64', 'ios-simulator-aarch64', 'ios-simulator-x86_64',
  'wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js',
]);
export function resolveCjcjRuntimeDir(sources, explicitDir) {
  const candidate = explicitDir ? path.resolve(explicitDir) : repoCheckoutDir(sources, 'cjcjRuntime');
  const sentinel = path.join(candidate, 'packages/rt_obj/object_header.cj');
  if (!fs.existsSync(candidate) || !fs.existsSync(sentinel)) {
    throw Error(`pure-Cangjie runtime requires a valid cjcj-runtime checkout at ${candidate} (missing packages/rt_obj/object_header.cj)`);
  }
  return candidate;
}

export function configureSelfhostRuntimeEnv({ platform, cross, sdk, sources, cjcjRuntime, selfhostRuntime, env }) {
  const explicitOff = selfhostRuntime === false || String(selfhostRuntime ?? '').toUpperCase() === 'OFF' || selfhostRuntime === 'false';
  if (explicitOff) throw Error('pure-Cangjie runtime builds cannot disable CJCJ_SELFHOST_RUNTIME');
  if (!sdk) throw Error(`pure-Cangjie runtime build for ${cross || platform.key} requires --sdk (v0.0.8+ cjc)`);
  const cjcjRuntimeDir = resolveCjcjRuntimeDir(sources, cjcjRuntime);
  env.CANGJIE_HOME = path.resolve(sdk);
  env.CJCJ_SELFHOST_RUNTIME = 'ON';
  env.CJCJ_RUNTIME_DIR = cjcjRuntimeDir;
  return { active: true, cjcjRuntimeDir };
}

function filesUnder(root, rejectLinks = false) {
  if (rejectLinks && fs.lstatSync(root, { throwIfNoEntry: false })?.isSymbolicLink())
    throw Error('unexpected runtime source link: ' + root);
  if (!fs.existsSync(root)) return [];
  const result = [];
  const visit = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const file = path.join(dir, entry.name);
      if (rejectLinks && entry.isSymbolicLink()) throw Error('unexpected runtime source link: ' + file);
      if (entry.isDirectory()) visit(file);
      else result.push(file);
    }
  };
  visit(root);
  return result;
}

function compiledSourcePaths(buildDir) {
  const commands = [];
  const files = filesUnder(buildDir);
  for (const file of files.filter((name) => path.basename(name) === 'compile_commands.json')) {
    try {
      const entries = JSON.parse(fs.readFileSync(file, 'utf8'));
      for (const entry of entries) {
        const command = entry.command || entry.arguments?.join(' ');
        if (!command && !entry.file) throw Error('missing compilation command');
        commands.push([entry.file, command].filter(Boolean).join(' '));
      }
    } catch (error) {
      throw Error(`cannot parse ${file}: ${error.message}`);
    }
  }
  for (const file of files.filter((name) => name.endsWith('.ninja')))
    commands.push(...fs.readFileSync(file, 'utf8').split(/\r?\n/));
  return commands;
}

export function assertPureCangjieCompileGuard(runtimeDir, buildDir) {
  const sourceFiles = ['packages', 'src'].flatMap((root) =>
    filesUnder(path.join(runtimeDir, root), true).filter((file) => /\.(?:c|cc|cpp|cxx|hpp)$/i.test(file)));
  if (sourceFiles.length) throw Error('forbidden C/C++ runtime sources: ' + sourceFiles.join(', '));
  const commands = buildDir ? compiledSourcePaths(buildDir) : [];
  const forbidden = commands.filter((command) => /\.(?:c|cc|cpp|cxx|hpp)(?:[\s"'\\:;]|$)/i.test(command));
  if (forbidden.length) throw Error(`pure-Cangjie runtime compiled forbidden C/C++ sources:\n${forbidden.slice(0, 8).join('\n')}`);
  return { sourceFiles, compiledCommands: commands.length };
}

function nmTool(sdk) {
  for (const name of ['llvm-nm', 'nm']) {
    const candidate = path.join(sdk, 'third_party/llvm/bin', name + (process.platform === 'win32' ? '.exe' : ''));
    if (fs.existsSync(candidate)) return candidate;
  }
  return 'nm';
}

const SAFEPOINT = 'CJ_MCC_HandleReturnSafepoint';
// Check both families of direct calls emitted by CangjieRuntimeABI.cj.
export const ABI_EXPORTS = [SAFEPOINT, '_CN6rt_obj16rtObjGetObjClassHPu', '_CN7rt_sync18syncLiveFutureInitHm'];

function checkSymbols(file, listing) {
  const definitions = new Set();
  for (const line of listing.split(/\r?\n/)) {
    const fields = line.trim().split(/\s+/);
    const symbol = fields.at(-1);
    if (!symbol || symbol.endsWith(':')) continue;
    // Mach-O adds a leading underscore. COFF import libraries also expose __imp_ names.
    const name = symbol.replace(/^__imp_/, '');
    if (/^(?:_?_Z|\?)/.test(name)) throw Error(`${file} contains C++ mangled symbol ${symbol}`);
    if (/^_?MCC_/.test(name)) throw Error(`${file} contains legacy symbol ${symbol}`);
    // Undefined references count for hygiene, but cannot satisfy an export check.
    if (['U', 'w', 'v'].includes(fields.at(-2))) continue;
    definitions.add(file.endsWith('.so') ? symbol.replace(/@@?[^@]+$/, '') : symbol);
  }
  return definitions;
}

export function assertNoCxxMangledSymbols(files, sdk, requiredExports = []) {
  const checked = [];
  const tool = nmTool(sdk);
  for (const file of files) {
    if (!/\.(?:so|dylib|dll|a)$/i.test(file)) continue;
    fs.accessSync(file);
    let symbols = checkSymbols(file, runCapture(tool, ['-p', file]));
    // A stripped shared object can retain only the dynamic symbol table.
    if (file.endsWith('.so')) symbols = checkSymbols(file, runCapture(tool, ['-D', file]));
    if (file.endsWith('.dylib')) symbols = checkSymbols(file, runCapture(tool, ['-gU', file]));
    // PE images can have no COFF symbol table. verifyWindowsRuntime reads their export directory.
    if (!symbols.size && !file.endsWith('.dll')) throw Error('no symbols found in ' + file);
    if (file.endsWith('.dll.a')) {
      for (const name of new Set([SAFEPOINT, ...requiredExports]))
        if (!symbols.has('__imp_' + name)) throw Error('missing import for ' + name + ' in ' + file);
    } else if (/\.(so|dylib)$/.test(file)) {
      const prefix = file.endsWith('.dylib') ? '_' : '';
      for (const name of requiredExports)
        if (!symbols.has(prefix + name)) throw Error('missing export ' + name + ' in ' + file);
    }
    checked.push(file);
  }
  return checked;
}

function findModules(root, tuple, wasm) {
  const candidates = [
    path.join(root, 'runtime-staging/modules', tuple),
    path.join(root, 'runtime-staging/modules'),
    path.join(root, 'cjcj_selfhost/modules', tuple),
    path.join(root, 'cjcj_selfhost/modules'),
    path.join(root, 'modules', tuple),
    ...(wasm ? [path.join(root, 'modules', 'wasm32')] : []),
    path.join(root, 'modules'),
  ];
  for (const dir of candidates) {
    const names = fs.existsSync(dir) ? fs.readdirSync(dir).filter((name) => /^rt_.*\.cjo$/.test(name)).sort() : [];
    if ((wasm && names.includes('rt_wasm.cjo')) || (!wasm && names.includes('rt_obj.cjo'))) return { dir, names };
  }
  throw Error(`pure-Cangjie runtime install is missing ${wasm ? 'rt_wasm.cjo' : 'rt_obj.cjo'} modules for ${tuple}`);
}

export function stageSelfhostModules(buildDir, outDir, tuple) {
  const { dir, names } = findModules(buildDir, tuple, false);
  const destDir = path.join(outDir, 'modules', tuple);
  ensureDir(destDir);
  for (const name of names) copyTree(path.join(dir, name), path.join(destDir, name));
  return names;
}

function copyArtifact(src, dst) {
  if (!src || !fs.existsSync(src)) throw Error(`missing pure-Cangjie runtime artifact: ${src || dst}`);
  ensureDir(path.dirname(dst));
  copyTree(src, dst);
}

const RUNTIME_HEADER = 'runtime/include/Cangjie.h';
const STARTUP_OBJECTS = ['cjstart.o', 'cjstartdllentry.o', 'cjpgo.o', 'cjNativeStartAndEnd.o'];

function startupObjectsForPlan(plan) {
  if (plan.wasm) return [];
  if (plan.suffix === '.dll') return ['cjstart.o', 'cjstartdllentry.o'];
  if (plan.suffix === '.dylib') return ['cjstart.o'];
  return ['cjstart.o', 'cjpgo.o', 'cjNativeStartAndEnd.o'];
}

export function installSelfhostRuntimeIntoSdk(runtimeOut, sdkDir, tuple) {
  const libDir = path.join(runtimeOut, 'lib', tuple);
  const runtimeDir = path.join(runtimeOut, 'runtime/lib', tuple);
  const suffix = tuple.startsWith('windows_') ? '.dll' : /^(darwin|ios)_/.test(tuple) ? '.dylib' : '.so';
  const shared = path.join(runtimeDir, 'libcangjie-runtime' + suffix);
  const archive = path.join(libDir, 'libcangjie-runtime.a');
  if (!fs.existsSync(shared)) throw Error('missing selfhost shared runtime ' + shared);
  if (!fs.existsSync(archive)) throw Error('missing selfhost static runtime ' + archive);
  const modSrc = path.join(runtimeOut, 'modules', tuple);
  if (!fs.existsSync(path.join(modSrc, 'rt_obj.cjo'))) throw Error('missing pure-Cangjie runtime modules under ' + modSrc);
  const names = fs.readdirSync(modSrc).filter((name) => /^rt_.*\.cjo$/.test(name)).sort();
  const files = [shared, archive, path.join(libDir, 'libcangjie-thread.a'), path.join(libDir, 'libcangjie-aio.a'),
    path.join(runtimeOut, RUNTIME_HEADER), ...names.map(name => path.join(modSrc, name))];
  if (suffix === '.dll') files.push(shared + '.a');
  for (const file of files)
    if (!fs.statSync(file, { throwIfNoEntry: false })?.isFile()) throw Error('missing pure-Cangjie runtime artifact ' + file);
  for (const name of STARTUP_OBJECTS) {
    const startup = path.join(libDir, name);
    if (fs.statSync(startup, { throwIfNoEntry: false })?.isFile()) files.push(startup);
  }
  for (const file of files) copyArtifact(file, path.join(sdkDir, path.relative(runtimeOut, file)));
  // Avoid shadowing the new libraries or header with leftovers from the bootstrap seed.
  fs.rmSync(path.join(sdkDir, 'runtime/lib', tuple, 'libcangjie-runtime.a'), { force: true });
  fs.rmSync(path.join(sdkDir, 'include/Cangjie.h'), { force: true });
  if (suffix === '.dll') fs.rmSync(path.join(sdkDir, 'lib', tuple, 'libcangjie-runtime.dll.a'), { force: true });
  return { so: shared, archive, modules: names };
}

function targetPlan(platform, cross) {
  const key = cross || platform.key;
  if (!PURE_RUNTIME_TARGETS.includes(key)) throw Error('unsupported pure-Cangjie runtime target: ' + key);
  const wasm = WASM_TARGETS.has(key);
  const tuple = crossTuples[key] ?? sdkPlatform(key).tuple;
  // Standalone CMake names Apple arm64 and mobile Linux tuples differently from cjc.
  const installTuple = tuple.replace(/^linux_(android|ohos)_/, '$1_')
    .replace(/^((?:darwin|ios|ios_simulator)_)aarch64_/, '$1arm64_');
  const suffix = wasm ? '.a' : key === 'windows-x64' ? '.dll' : /^(ios|darwin)-/.test(key) ? '.dylib' : '.so';
  return { key, wasm, tuple, installTuple, suffix };
}

// Selects the cross tools. Both build files read these names, except that
// CMake calls the compiler _cjcj_clang.
function configureTarget(plan, work, options, env) {
  const { key } = plan;
  if (process.platform === 'linux' && plan.suffix === '.dylib') {
    const ios = key.startsWith('ios-');
    const config = ios ? iosCrossConfig(key, work, env) : darwinCrossConfig(sdkPlatform(key), work, env);
    if (ios) setIosCrossEnvironment(config, env);
    else Object.assign(env, darwinCrossEnvironment(config, env));
    plan.apple = config;
    return {
      CJCJ_CLANG: config.cc, CJCJ_AR: config.ar, CJCJ_NM: config.nm,
      CJCJ_OBJCOPY: config.prefix + '/bin/llvm-objcopy',
    };
  } else if (key === 'windows-x64' && process.platform === 'linux') {
    const config = windowsCrossConfig(options['windows-toolchain'] || requireWindowsToolchain('Windows runtime'));
    plan.windows = config;
    env.PATH = config.bin + path.delimiter + env.PATH;
    return { CJCJ_CLANG: config.cc, CJCJ_AR: config.ar, CJCJ_NM: config.nm, CJCJ_OBJCOPY: config.objcopy };
  } else if (/^(android|ohos)-/.test(key)) {
    const android = key.startsWith('android-');
    const variable = android ? 'ANDROID_NDK_ROOT' : 'OHOS_SDK_HOME';
    if (!env[variable]) throw Error(key + ' requires ' + variable);
    const root = path.join(env[variable], android ? 'toolchains/llvm/prebuilt/linux-x86_64' : 'native');
    const bin = path.join(root, android ? 'bin' : 'llvm/bin');
    env.PATH = bin + path.delimiter + env.PATH;
    // The runtime uses a custom clang command, so CMAKE_SYSROOT alone has no effect.
    const wrapper = path.join(work, 'target-clang');
    fs.writeFileSync(wrapper, '#!/bin/sh\nexec "$RT_CLANG" --sysroot="$RT_SYSROOT" "$@"\n', { mode: 0o755 });
    env.RT_CLANG = path.join(bin, 'clang');
    env.RT_SYSROOT = path.join(root, 'sysroot');
    plan.readobj = path.join(bin, 'llvm-readobj');
    // Some NDKs ship the readelf frontend only.
    const readelf = path.join(bin, 'llvm-readelf');
    if (!fs.existsSync(plan.readobj) && fs.existsSync(readelf)) plan.readobj = readelf;
    return { CJCJ_CLANG: wrapper };
  }
  return {};
}

async function verifyNativeRuntime(plan, root, env, sdk) {
  const { key, tuple, suffix } = plan;
  const relative = 'runtime/lib/' + tuple + '/libcangjie-runtime' + suffix;
  const file = path.join(root, relative);
  if (key.startsWith('ios-')) {
    verifyIosRuntime(file, plan.apple ?? {
      appleArch: key.endsWith('aarch64') ? 'arm64' : 'x86_64',
      simulator: key.includes('simulator'), lipo: 'lipo', otool: 'otool',
    });
    return;
  }
  if (key.startsWith('darwin-')) {
    if (plan.apple) finalizeDarwinBinary(file, plan.apple);
    verifyDarwinRuntime(file, plan.apple ?? {
      appleArch: sdkPlatform(key).arch === 'arm64' ? 'arm64' : 'x86_64',
      lipo: 'lipo', otool: 'otool', nm: 'nm',
    });
    if (plan.apple) return;
  }
  if (suffix === '.dll') {
    const config = plan.windows ?? { readobj: path.join(env.CJCJ_NATIVE_LLVM_BIN, 'llvm-readobj.exe') };
    verifyWindowsRuntime(file, config, { requiredExports: ABI_EXPORTS, capture: (cmd, args) => {
      const info = runCapture(cmd, args);
      checkSymbols(file, info);
      return info;
    } });
    if (plan.windows) return;
  }
  if (plan.readobj) {
    const header = runCapture(plan.readobj, ['--file-headers', file], { env });
    const machine = key.endsWith('aarch64') ? 'EM_AARCH64' : 'EM_X86_64';
    const actual = header.match(/Machine:\s+([^\n(]+)/)?.[1].trim();
    const readelf = machine === 'EM_AARCH64' ? 'AArch64' : 'Advanced Micro Devices X86-64';
    if (actual !== machine && actual !== readelf)
      throw Error(`${file}: expected ${machine} for ${key}, got ${header}`);
    return;
  }
  const platform = sdkPlatform(key);
  const intel = darwinX64OnArm(platform);
  if (intel) ensureRosetta(platform);
  if (intel || platform.arch === process.arch) {
    const python = await resolveHostPython(sdk, env);
    const args = ['-I', '-c', 'import ctypes,sys; getattr(ctypes.CDLL(sys.argv[1]),sys.argv[2])', file, SAFEPOINT];
    const dirs = [path.dirname(file)];
    if (suffix === '.dll') dirs.push(env.CJCJ_NATIVE_LLVM_BIN, env.PATH);
    const probe = { env: { ...env, [platform.loader]: dirs.filter(Boolean).join(path.delimiter) } };
    if (intel) run('arch', ['-x86_64', python, ...args], probe);
    else run(python, args, probe);
  }
  if (key.startsWith('linux-'))
    verifyLinuxElfGlibcCeiling(root, { hostTuple: tuple, requireAnchors: [relative] });
}

async function normalizeArtifacts(stage, out, plan, sdk, env) {
  const { tuple, installTuple, wasm, suffix } = plan;
  const modules = findModules(stage, installTuple, wasm);
  copyArtifact(path.join(stage, RUNTIME_HEADER), path.join(out, RUNTIME_HEADER));
  const archives = ['libcangjie-runtime.a'];
  if (!wasm) archives.push('libcangjie-thread.a', 'libcangjie-aio.a');
  const startup = startupObjectsForPlan(plan);
  const shared = wasm ? [] : ['libcangjie-runtime' + suffix];
  if (suffix === '.dll') shared.push('libcangjie-runtime.dll.a');
  const binaries = [];
  for (const [base, names] of [['lib', archives], ['runtime/lib', shared]]) {
    for (const name of names) {
      const dest = path.join(out, base, tuple, name);
      copyArtifact(path.join(stage, base, installTuple, name), dest);
      binaries.push(dest);
    }
  }
  for (const name of startup)
    copyArtifact(path.join(stage, 'lib', installTuple, name), path.join(out, 'lib', tuple, name));
  assertNoCxxMangledSymbols(binaries, sdk, ABI_EXPORTS);
  if (wasm) copyArtifact(binaries[0], path.join(out, 'runtime/lib', tuple, archives[0]));
  else await verifyNativeRuntime(plan, out, env, sdk);
  for (const name of modules.names)
    copyArtifact(path.join(modules.dir, name), path.join(out, 'modules', tuple, name));
}

async function runBuildRuntime(options) {
  const platform = sdkPlatform(options.platform);
  const cross = options.cross;
  const plan = targetPlan(platform, cross);
  const sources = path.resolve(options.sources);
  const cjcjRuntime = resolveCjcjRuntimeDir(sources, options['cjcj-runtime']);
  assertPureCangjieCompileGuard(cjcjRuntime);
  const sdk = options.sdk && path.resolve(options.sdk);
  const compiler = sdk && path.join(sdk, 'bin', process.platform === 'win32' ? 'cjc.exe' : 'cjc');
  if (!compiler || !fs.statSync(compiler, { throwIfNoEntry: false })?.isFile())
    throw Error('pure-Cangjie runtime build requires --sdk with a runnable host cjc');
  fs.accessSync(compiler, fs.constants.X_OK);
  if (process.platform === 'linux') {
    const header = Buffer.alloc(4);
    const fd = fs.openSync(compiler, 'r');
    try { fs.readSync(fd, header); } finally { fs.closeSync(fd); }
    if (header.toString('ascii', 0, 2) === 'MZ' || [0xfeedfacf, 0xcafebabe, 0xbebafeca, 0xcffaedfe].includes(header.readUInt32LE()))
      throw Error('Linux requires a runnable Linux --sdk, got a Windows or Apple compiler at ' + compiler);
  }
  const out = path.resolve(options.out);
  const work = out + '.work';
  ensureDir(work);
  const parallel = String(options.jobs || jobs);
  const base = { ...process.env, CANGJIE_BUILD_JOBS: parallel };
  for (const name of Object.keys(base)) {
    if (/^(?:CJCJ_(?:CLANG|LD|AR|NM|OBJCOPY|SYSROOT|LINK_OPTIONS|TARGET_TRIPLE|COMPILE_ONLY)|CC|CXX|AR|NM|OBJCOPY|CFLAGS|CXXFLAGS|LDFLAGS)$/i.test(name))
      delete base[name];
  }
  const env = nativeBuildEnvironment(platform, base);
  configureSelfhostRuntimeEnv({ platform, cross, sdk, sources, cjcjRuntime, selfhostRuntime: options['selfhost-runtime'], env });
  const targetTools = configureTarget(plan, work, options, env);
  const targetArgs = Object.entries(targetTools)
    .map(([name, tool]) => '-D' + (name === 'CJCJ_CLANG' ? '_cjcj_clang' : name) + '=' + tool);
  const native = hasCjpmManifest(cjcjRuntime);
  const threaded = ['wasm32-wasi', 'wasm32-js'].includes(plan.key);
  for (const mode of threaded ? ['OFF', 'ON'] : ['OFF']) {
    const id = plan.key + '-' + mode;
    const dest = mode === 'ON' ? path.join(out, 'install-ON') : out;
    if (native) {
      // build.cj compiles the runtime packages itself and takes every setting from
      // the environment. It adds --freestanding and --wasm-threads to its own cjc calls.
      await withCjpmSource(cjcjRuntime, work, async (cwd, root) => {
        const ar = path.join(sdk, 'third_party/llvm/bin/llvm-ar' + sdkPlatform().exe);
        const build = prepareCjpmBuild({
          options, cwd, sdk, key: plan.key, tuple: plan.tuple,
          targetDir: path.join(root, 'target'), passTarget: false,
          env: { ...env, CJCJ_AR: ar, ...targetTools, CJW_THREADS: mode, CJCJ_TARGET_TRIPLE: targetTriple(plan.key) },
        });
        build.run();
        assertPureCangjieCompileGuard(cwd, build.targetDir);
        const stage = [build.prefix, path.join(build.release, 'runtime'), build.release]
          .find(dir => fs.existsSync(path.join(dir, 'lib', plan.installTuple, 'libcangjie-runtime.a')));
        if (!stage) throw Error('missing cjpm runtime install under ' + build.targetDir);
        await normalizeArtifacts(stage, dest, plan, sdk, env);
      });
      continue;
    }
    const prefix = path.join(work, 'install-' + id);
    const buildDir = path.join(work, 'cmake-' + id);
    fs.rmSync(buildDir, { recursive: true, force: true });
    fs.rmSync(prefix, { recursive: true, force: true });
    const opts = { cwd: cjcjRuntime, env };
    run('cmake', [
      '-G', 'Ninja', '-S', cjcjRuntime, '-B', buildDir,
      '-DCANGJIE_HOME=' + sdk, '-DCMAKE_INSTALL_PREFIX=' + prefix, '-DCMAKE_EXPORT_COMPILE_COMMANDS=ON',
      '-DCJCJ_TARGET_PLATFORM=' + plan.key, '-DCJW_THREADS=' + mode,
      '-DCJCJ_BUILD_NATIVE=' + (plan.wasm ? 'OFF' : 'ON'),
      '-DCJCJ_BUILD_WASM=' + (plan.wasm ? 'ON' : 'OFF'), ...targetArgs,
    ], opts);
    assertPureCangjieCompileGuard(cjcjRuntime, buildDir);
    run('cmake', ['--build', buildDir, '--parallel', parallel], opts);
    run('cmake', ['--install', buildDir], opts);
    assertPureCangjieCompileGuard(cjcjRuntime, buildDir);
    await normalizeArtifacts(prefix, dest, plan, sdk, env);
  }
  if (options['install-into-sdk']) {
    const dest = path.resolve(options['install-into-sdk']);
    if (plan.wasm) copyTree(out, dest);
    else installSelfhostRuntimeIntoSdk(out, dest, plan.tuple);
  }
}

if (main(import.meta.url)) await runBuildRuntime(parseCliArgs());
