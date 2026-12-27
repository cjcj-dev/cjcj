#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import {
  copyTree,
  ensureDir,
  main,
  parseCliArgs,
  run,
  runCapture,
} from './common.mjs';
import { jobs } from './lib/budget.mjs';
import { nativeBuildEnvironment } from './lib/environment.mjs';
import { crossTuples, sdkPlatform } from './lib/platforms.mjs';
import { repoCheckoutDir } from './setup.mjs';

const LEGACY_SELFHOST_ENV_VARS = Object.freeze(['CJW_SELFHOST_CJC', 'CJCJ_SELFHOST_CJC']);
const WASM_TARGETS = new Set(['wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js']);
export const PURE_RUNTIME_TARGETS = Object.freeze([
  'linux-x64', 'linux-aarch64', 'darwin-arm64', 'darwin-x64', 'windows-x64',
  'android-aarch64', 'ohos-aarch64', 'ohos-x86_64',
  'ios-aarch64', 'ios-simulator-aarch64', 'ios-simulator-x86_64',
  'wasm32-wasi', 'wasm32-wasip2', 'wasm32-wasip3', 'wasm32-js',
]);
export function resolveCjcjRuntimeDir(sources, explicitDir) {
  let candidate;
  if (explicitDir) candidate = path.resolve(explicitDir);
  else {
    const canonical = repoCheckoutDir(sources, 'cjcjRuntime');
    const legacyName = path.join(sources, 'cjcjRuntime');
    candidate = fs.existsSync(canonical) ? canonical : fs.existsSync(legacyName) ? legacyName : canonical;
  }
  const sentinel = path.join(candidate, 'packages/rt_obj/object_header.cj');
  if (!fs.existsSync(candidate) || !fs.existsSync(sentinel)) {
    throw Error(`pure-Cangjie runtime requires a valid cjcj-runtime checkout at ${candidate} (missing packages/rt_obj/object_header.cj)`);
  }
  return candidate;
}

export function configureSelfhostRuntimeEnv({ platform, cross, sdk, sources, cjcjRuntime, selfhostRuntime, env }) {
  for (const key of LEGACY_SELFHOST_ENV_VARS) delete env[key];
  const explicitOff = selfhostRuntime === false || String(selfhostRuntime ?? '').toUpperCase() === 'OFF' || selfhostRuntime === 'false';
  if (explicitOff) throw Error('pure-Cangjie runtime builds cannot disable CJCJ_SELFHOST_RUNTIME');
  if (!sdk) throw Error(`pure-Cangjie runtime build for ${cross || platform.key} requires --sdk (v0.0.8+ cjc)`);
  const cjcjRuntimeDir = resolveCjcjRuntimeDir(sources, cjcjRuntime);
  env.CANGJIE_HOME = path.resolve(sdk);
  env.CJCJ_SELFHOST_RUNTIME = 'ON';
  env.CJCJ_RUNTIME_DIR = cjcjRuntimeDir;
  return { active: true, cjcjRuntimeDir };
}

function filesUnder(root) {
  if (!fs.existsSync(root)) return [];
  const result = [];
  const visit = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const file = path.join(dir, entry.name);
      if (entry.isDirectory()) visit(file);
      else result.push(file);
    }
  };
  visit(root);
  return result;
}

function compiledSourcePaths(buildDir) {
  const commands = [];
  for (const file of filesUnder(buildDir).filter((name) => path.basename(name) === 'compile_commands.json')) {
    try {
      const entries = JSON.parse(fs.readFileSync(file, 'utf8'));
      for (const entry of entries) commands.push(String(entry.command || entry.arguments?.join(' ') || ''));
    } catch (error) {
      throw Error(`cannot parse ${file}: ${error.message}`);
    }
  }
  for (const file of filesUnder(buildDir).filter((name) => path.basename(name) === 'build.ninja'))
    commands.push(fs.readFileSync(file, 'utf8'));
  return commands;
}

export function assertPureCangjieCompileGuard(runtimeDir, buildDir) {
  const sourceFiles = filesUnder(runtimeDir).filter((file) => /\.(?:c|cpp|hpp)$/i.test(file));
  const commands = compiledSourcePaths(buildDir);
  const forbidden = commands.filter((command) => /(?:^|[\s"'\\/])[^\n]*\.(?:c|cpp|hpp)(?:[\s"'\\]|$)/i.test(command));
  if (forbidden.length) throw Error(`pure-Cangjie runtime compiled forbidden C/C++ sources:\n${forbidden.slice(0, 8).join('\n')}`);
  // Test harness C files are allowed to exist in the checkout; only a build command is forbidden.
  if (sourceFiles.length && forbidden.length) throw Error(`pure-Cangjie runtime source guard found forbidden files: ${sourceFiles.join(', ')}`);
  return { sourceFiles, compiledCommands: commands.length };
}

function nmTool(sdk) {
  for (const name of ['llvm-nm', 'nm']) {
    const candidate = path.join(sdk, 'third_party/llvm/bin', name);
    if (fs.existsSync(candidate)) return candidate;
  }
  return 'nm';
}

export function assertNoCxxMangledSymbols(files, sdk) {
  const checked = [];
  const tool = nmTool(sdk);
  for (const file of files.filter((name) => /\.(?:so|dylib|dll)$/i.test(name))) {
    if (!fs.existsSync(file)) continue;
    let listing = '';
    try {
      listing = runCapture(tool, ['-D', '--defined-only', file]);
    } catch {
      listing = runCapture(tool, ['--defined-only', file]);
    }
    const symbols = listing.split(/\r?\n/).filter((line) => /(?:^|\s)_Z/.test(line));
    if (symbols.length) throw Error(`pure-Cangjie runtime binary ${file} contains ${symbols.length} C++ mangled (_Z*) symbols`);
    checked.push(file);
  }
  return checked;
}

function findFile(root, names) {
  const wanted = new Set(names);
  return filesUnder(root).find((file) => wanted.has(path.basename(file)));
}

function findModules(root, tuple, wasm) {
  const candidates = [
    path.join(root, 'runtime-staging/modules', tuple),
    path.join(root, 'runtime-staging/modules'),
    path.join(root, 'cjcj_selfhost/modules', tuple),
    path.join(root, 'cjcj_selfhost/modules'),
    path.join(root, 'modules', tuple),
    path.join(root, 'modules', 'wasm32'),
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

export function installSelfhostRuntimeIntoSdk(runtimeOut, sdkDir, tuple) {
  const libDir = path.join(runtimeOut, 'lib', tuple);
  const runtimeDir = path.join(runtimeOut, 'runtime/lib', tuple);
  const shared = findFile(runtimeDir, ['libcangjie-runtime.so', 'libcangjie-runtime.dylib', 'libcangjie-runtime.dll']);
  const archive = findFile(libDir, ['libcangjie-runtime.a']);
  if (!shared) throw Error(`missing selfhost shared runtime under ${runtimeDir}`);
  copyArtifact(shared, path.join(sdkDir, 'runtime/lib', tuple, path.basename(shared)));
  const importLib = findFile(runtimeDir, ['libcangjie-runtime.dll.a']) || findFile(libDir, ['libcangjie-runtime.dll.a']);
  if (importLib) copyArtifact(importLib, path.join(sdkDir, 'runtime/lib', tuple, 'libcangjie-runtime.dll.a'));
  if (!archive) throw Error(`missing selfhost static runtime under ${libDir}`);
  copyArtifact(archive, path.join(sdkDir, 'lib', tuple, 'libcangjie-runtime.a'));
  for (const name of ['libcangjie-thread.a', 'libcangjie-aio.a']) {
    const src = findFile(libDir, [name]);
    if (!src) throw Error(`missing pure-Cangjie runtime artifact ${name} for ${tuple}`);
    copyArtifact(src, path.join(sdkDir, 'lib', tuple, name));
  }
  const modSrc = path.join(runtimeOut, 'modules', tuple);
  if (!fs.existsSync(path.join(modSrc, 'rt_obj.cjo'))) throw Error(`missing pure-Cangjie runtime modules under ${modSrc}`);
  const names = fs.readdirSync(modSrc).filter((name) => /^rt_.*\.cjo$/.test(name)).sort();
  const modDest = path.join(sdkDir, 'modules', tuple);
  ensureDir(modDest);
  for (const name of names) copyTree(path.join(modSrc, name), path.join(modDest, name));
  return { so: shared, archive, modules: names };
}

function targetPlan(platform, cross) {
  const key = cross || platform.key;
  if (!PURE_RUNTIME_TARGETS.includes(key)) throw Error(`pure-Cangjie runtime target is not in the supported matrix: ${key}`);
  const wasm = WASM_TARGETS.has(key);
  const arch = key.includes('aarch64') || key.includes('arm64') ? 'aarch64' : 'x86_64';
  return { key, wasm, arch, tuple: cross ? crossTuples[cross] : platform.tuple };
}

function cmakeTargetArgs(plan, sdk, prefix, mode) {
  const args = [
    '-G', 'Ninja', '-S', plan.cjcjRuntime, '-B', plan.buildDir,
    `-DCANGJIE_HOME=${sdk}`,
    `-DCMAKE_INSTALL_PREFIX=${prefix}`,
    '-DCJCJ_BUILD_NATIVE=' + (plan.wasm ? 'OFF' : 'ON'),
    '-DCJCJ_BUILD_WASM=' + (plan.wasm ? 'ON' : 'OFF'),
    `-DCJW_THREADS=${mode}`,
  ];
  if (plan.wasm) args.push(`-DCJCJ_WASM_TARGET=${plan.key}`);
  else {
    args.push(`-DCJCJ_TARGET_ARCH=${plan.arch}`);
    args.push(`-DCJCJ_TARGET_PLATFORM=${plan.key}`);
  }
  return args;
}

function normalizeArtifacts(stage, out, plan, sdk, mode = 'OFF') {
  const tuple = plan.tuple;
  const outputRoot = mode === 'ON' ? path.join(out, 'install-ON') : out;
  const wasm = plan.wasm;
  const modules = findModules(stage, tuple, wasm);
  const outModules = path.join(outputRoot, 'modules', tuple);
  ensureDir(outModules);
  for (const name of modules.names) copyArtifact(path.join(modules.dir, name), path.join(outModules, name));
  if (wasm) {
    const wasmArchive = findFile(stage, ['librt_wasm.a', 'libcangjie-runtime.a']);
    copyArtifact(wasmArchive, path.join(outputRoot, 'lib', tuple, 'libcangjie-runtime.a'));
    copyArtifact(wasmArchive, path.join(outputRoot, 'runtime/lib', tuple, 'libcangjie-runtime.a'));
    assertNoCxxMangledSymbols([], sdk);
    return;
  }
  const stageLib = findFile(stage, ['libcangjie-runtime.a']);
  const stageShared = findFile(stage, ['libcangjie-runtime.so', 'libcangjie-runtime.dylib', 'libcangjie-runtime.dll']);
  const stageImport = findFile(stage, ['libcangjie-runtime.dll.a']);
  copyArtifact(stageLib, path.join(outputRoot, 'lib', tuple, 'libcangjie-runtime.a'));
  copyArtifact(stageShared, path.join(outputRoot, 'runtime/lib', tuple, path.basename(stageShared)));
  if (stageImport) copyArtifact(stageImport, path.join(outputRoot, 'runtime/lib', tuple, 'libcangjie-runtime.dll.a'));
  for (const name of ['libcangjie-thread.a', 'libcangjie-aio.a']) {
    const source = findFile(stage, [name]);
    if (!source) throw Error(`missing pure-Cangjie runtime artifact ${name} for ${plan.key}`);
    copyArtifact(source, path.join(outputRoot, 'lib', tuple, name));
  }
  assertNoCxxMangledSymbols([stageShared], sdk);
}

async function runBuildRuntime(options) {
  const platform = sdkPlatform(options.platform);
  const cross = options.cross;
  const plan = targetPlan(platform, cross);
  const sources = path.resolve(options.sources);
  const cjcjRuntime = resolveCjcjRuntimeDir(sources, options['cjcj-runtime']);
  const sdk = path.resolve(options.sdk || process.env.CANGJIE_HOME || '');
  if (!sdk || sdk === path.parse(sdk).root || !fs.existsSync(path.join(sdk, 'bin', 'cjc'))) throw Error(`pure-Cangjie runtime build requires a v0.0.8+ SDK with bin/cjc: ${sdk}`);
  const out = path.resolve(options.out);
  const work = out + '.work';
  ensureDir(work);
  const env = { ...nativeBuildEnvironment(platform), CANGJIE_HOME: sdk, CANGJIE_BUILD_JOBS: options.jobs || jobs };
  configureSelfhostRuntimeEnv({ platform, cross, sdk, sources, cjcjRuntime, selfhostRuntime: options['selfhost-runtime'], env });
  plan.cjcjRuntime = cjcjRuntime;
  plan.buildDir = path.join(work, 'cmake-' + (plan.wasm ? 'wasm-' + plan.key : plan.key));
  const stage = path.join(work, 'install-' + (plan.wasm ? plan.key : plan.key));
  fs.rmSync(plan.buildDir, { recursive: true, force: true });
  fs.rmSync(stage, { recursive: true, force: true });
  for (const mode of plan.wasm ? ['OFF', 'ON'] : ['OFF']) {
    const buildDir = mode === 'OFF' ? plan.buildDir : path.join(work, 'cmake-' + plan.key + '-threads-ON');
    const prefix = mode === 'OFF' ? stage : path.join(work, 'install-' + plan.key + '-threads-ON');
    fs.rmSync(buildDir, { recursive: true, force: true });
    fs.rmSync(prefix, { recursive: true, force: true });
    const configured = { ...plan, buildDir };
    run('cmake', cmakeTargetArgs({ ...configured, cjcjRuntime }, sdk, prefix, mode), { cwd: cjcjRuntime, env });
    run('cmake', ['--build', buildDir, '--parallel', String(options.jobs || jobs)], { cwd: cjcjRuntime, env });
    run('cmake', ['--install', buildDir], { cwd: cjcjRuntime, env });
    assertPureCangjieCompileGuard(cjcjRuntime, buildDir);
    normalizeArtifacts(prefix, out, plan, sdk, mode);
  }
  if (options['install-into-sdk']) installSelfhostRuntimeIntoSdk(out, path.resolve(options['install-into-sdk']), plan.tuple);
  return { target: plan.key, tuple: plan.tuple, wasm: plan.wasm };
}

if (main(import.meta.url)) await runBuildRuntime(parseCliArgs());
