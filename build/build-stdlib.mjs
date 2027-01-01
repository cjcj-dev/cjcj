#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { spawnSync } from 'node:child_process';
import {
  compilerInvocation,
  copySource,
  copyTree,
  darwinStdTargetArgs,
  ensureDir,
  main,
  parseCliArgs,
  repo,
  repoCheckoutDir,
  rmrf,
  run,
  runCapture,
  sha256File,
  withDarwinWorkSdk,
} from './common.mjs';
import { compilerHeap, jobs, parallelCompilerBudget } from './lib/budget.mjs';
import { prepareCjpmBuild, hasCjpmManifest, targetTriple, withCjpmSource } from './lib/cjpm.mjs';
import { runStdlibPackageShard, useStdlibPackageShards, exportStdlibPackages } from './ci/stdlib-shards.mjs';
import {
  cleanSdkEnvironment,
  pathEnvironment,
  requireWindowsToolchain,
  resolveHostPython,
  windowsToolchain,
} from './lib/environment.mjs';
import {
  darwinBuildPyArgs,
  darwinCrossConfig,
  darwinCrossEnvironment,
  darwinLinkerFlags,
  finalizeDarwinLibraries,
  iosCrossConfig,
  iosOnLinux,
  setIosCrossEnvironment,
} from './lib/darwin-cross.mjs';
import {
  WASM_TARGETS,
  checkDarwinArch,
  crossHostOnLinux,
  crossTuples,
  darwinOnLinux,
  darwinX64OnArm,
  homebrewPrefix,
  sdkPlatform,
  winX64OnLinux,
} from './lib/platforms.mjs';
import { installPluginSdk, requireCompilerInclude } from './lib/sdk-install.mjs';
import { stageCrossAstSource } from './compiler/cross-ast.mjs';
import { stageWindowsMingwLib } from './compiler/windows.mjs';
import { wasip2Directories, wasip2LinkInputs } from './wasip2/layout.mjs';
import { wasip3Directories, wasip3LinkInputs } from './wasip3/layout.mjs';

const SYSROOT_DIR = 'third_party/wasi-sysroot';

const target = '--target=wasm32-wasi';
export const WASM_LOCAL_MODE_CJC_ARGS = Object.freeze([
  '--experimental',
  '--enable-local-mode',
  '--cfg',
  'local_mode_api=off',
  '--cfg',
  'arkts_interop=off',
]);
const cSources = (dir) =>
  fs
    .readdirSync(dir)
    .filter((name) => name.endsWith('.c'))
    .sort();

export function wasmStdInputs({ stdlibSource, clang, llvmAr }) {
  for (const [flag, value] of Object.entries({
    '--stdlib-source': stdlibSource,
    '--clang': clang,
    '--llvm-ar': llvmAr,
  })) {
    if (!value) throw new Error(`source std production requires ${flag}`);
  }
  const core = path.resolve(stdlibSource, 'libs/std/core');
  const native = path.join(core, 'native');
  clang = path.resolve(clang);
  llvmAr = path.resolve(llvmAr);
  for (const tool of [clang, llvmAr]) {
    if (!fs.statSync(tool).isFile()) throw new Error(`expected executable file: ${tool}`);
    fs.accessSync(tool, fs.constants.X_OK);
  }
  const nativeSources = cSources(native);
  if (!nativeSources.includes('typetemplate.c'))
    throw new Error('expected std.core native source typetemplate.c');
  // typetemplate.c emits `<name>.ti` / `<name>.tt` directly via C `__asm__` symbol labels
  // (and `-DCJ_WASM_TYPE_SYMBOLS` stays compatible with older stdlib checkouts).
  return {
    stdlibSource: path.resolve(stdlibSource),
    core,
    native,
    clang,
    llvmAr,
    nativeSources,
  };
}

const wasmCompilerEnv = (sdk) => ({
  ...process.env,
  ...compilerHeap(),
  CANGJIE_HOME: sdk,
});

export function buildWasmStdCore(
  sdk,
  work,
  inputs,
  { cjcArgs = [], env = wasmCompilerEnv(sdk) } = {},
) {
  const { core, native, clang, llvmAr, nativeSources } = inputs;
  fs.mkdirSync(work);
  function run(cmd, args) {
    const { status, signal, error } = spawnSync(cmd, args, {
      cwd: work,
      env,
      stdio: ['ignore', 2, 2],
    });
    console.error(JSON.stringify({ cmd, args, cwd: work, status, signal, error: error?.message }));
    if (error) throw error;
    if (status !== 0) throw new Error(`${cmd} failed (${signal ?? `exit ${status}`})`);
  }
  const compile = (args) =>
    run(...compilerInvocation(clang, args, env.CMAKE_C_COMPILER_LAUNCHER));

  const output = path.join(work, 'std.core');
  run(
    ...compilerInvocation(
      path.join(sdk, 'bin', process.platform === 'win32' ? 'cjc.exe' : 'cjc'),
      [
        target,
        ...WASM_LOCAL_MODE_CJC_ARGS,
        ...cjcArgs,
        '--no-prelude',
        '--no-sub-pkg',
        '-p',
        core,
        '--output-type=staticlib',
        '--disable-reflection',
        `--output=${output}`,
        '-V',
      ],
      env.CANGJIE_COMPILER_LAUNCHER,
    ),
  );
  const module = output + '.cjo';
  if (!fs.statSync(module).size || !fs.statSync(output).size)
    throw new Error('cjc did not produce both std.core outputs');

  const wasi = [target, `--sysroot=${path.join(sdk, SYSROOT_DIR)}`, '-O2'];
  compile([
    ...wasi,
    '-DCJ_WASM_TYPE_SYMBOLS',
    `-I${path.join(sdk, 'include')}`,
    `-I${native}`,
    '-c',
    path.join(native, 'typetemplate.c'),
    '-o',
    'typetemplate.o',
  ]);
  const objects = ['typetemplate.o'];
  for (const name of nativeSources.filter((name) => name !== 'typetemplate.c')) {
    const obj = path.basename(name, '.c') + '.o';
    compile([...wasi, `-I${native}`, '-c', path.join(native, name), '-o', obj]);
    objects.push(obj);
  }
  const archive = path.join(work, 'libcangjie-std-core.a');
  fs.renameSync(output, archive);
  // Keep the existing std.core archive member order, including SIMD_support.o.
  // Fold ASCII case explicitly so the build host's collation cannot change it.
  objects.sort(
    (left, right) =>
      compareCodeUnits(left.toLowerCase(), right.toLowerCase()) || compareCodeUnits(left, right),
  );
  run(llvmAr, ['rs', archive, ...objects]);
  return { archive, module };
}
export const WASM_TARGET_DIR = crossTuples['wasm32-wasi'];
// Macro packages execute inside the compiler on the build host; the stdlib CMake never
// cross-compiles them (see cjcj-std/libs/std/CMakeLists.txt). They stay host-only.
export const HOST_ONLY = new Map([
  [
    'std.unittest.testmacro',
    'macro package: expanded by the host compiler, never linked into a wasm32 module',
  ],
  [
    'std.unittest.mock.mockmacro',
    'macro package: expanded by the host compiler, never linked into a wasm32 module',
  ],
]);
// Native sources that belong to a different OS family.
const FOREIGN_NATIVE = /(_win|_macos|_darwin)\.c$/;

// The wasm32-wasi native sources of a package: `<stem>_wasi.c` replaces `<stem>.c`,
// `<stem>_unix.c` and `<stem>_linux.c` (WASI Preview 1 lacks the POSIX APIs they need), and
// `net_wasi.c` replaces every other source of the package (std.net has no sockets on WASI).
export function wasiNativeSources(files) {
  const cs = files.filter((file) => file.endsWith('.c') && !FOREIGN_NATIVE.test(file));
  const wasi = cs.filter((file) => file.endsWith('_wasi.c'));
  if (wasi.includes('net_wasi.c')) return wasi.sort();
  const replaced = new Set(
    wasi.flatMap((file) => {
      const stem = file.slice(0, -'_wasi.c'.length);
      return [stem + '.c', stem + '_unix.c', stem + '_linux.c'];
    }),
  );
  return cs.filter((file) => !replaced.has(file)).sort();
}

// Locale-independent ordering by UTF-16 code units.
function compareCodeUnits(left, right) {
  if (left < right) return -1;
  if (left > right) return 1;
  return 0;
}

export function archiveName(pkg) {
  return `libcangjie-${pkg.replace(/^std\./, 'std-').replace(/^std$/, 'std')}.a`;
}

export function discoverPackages(stdRoot) {
  const pkgs = new Map();
  (function walk(dir) {
    const entries = fs
      .readdirSync(dir, { withFileTypes: true })
      .sort((left, right) => compareCodeUnits(left.name, right.name));
    const files = entries
      .filter((entry) => entry.isFile() && entry.name.endsWith('.cj'))
      .map((entry) => entry.name);
    if (files.length) {
      const rel = path.relative(stdRoot, dir).split(path.sep).filter(Boolean);
      const name = ['std', ...rel].join('.');
      pkgs.set(name, { name, dir, files });
    }
    for (const entry of entries) {
      if (entry.isDirectory() && !['native', 'test', 'tests'].includes(entry.name))
        walk(path.join(dir, entry.name));
    }
  })(stdRoot);
  return pkgs;
}

export function importsOf(text) {
  const out = new Set();
  for (const line of text.split('\n')) {
    const match = /^\s*(?:public\s+|internal\s+|protected\s+)?import\s+(.*)$/.exec(line);
    if (!match) continue;
    const spec = match[1].replace(/\/\/.*$/, '');
    const braced = /^std\.\{([^}]*)\}/.exec(spec);
    if (braced) {
      for (const part of braced[1].split(',')) out.add('std.' + part.trim());
      continue;
    }
    for (const match of spec.matchAll(/\bstd(?:\.[A-Za-z_]\w*)+/g)) out.add(match[0]);
  }
  return out;
}

export function packageGraph(stdRoot) {
  const pkgs = discoverPackages(stdRoot);
  const names = [...pkgs.keys()];
  const resolve = (ref) => {
    const parts = ref.split('.');
    for (let count = parts.length; count >= 1; count--) {
      const cand = parts.slice(0, count).join('.');
      if (pkgs.has(cand)) return cand;
    }
    return undefined;
  };
  for (const pkg of pkgs.values()) {
    const deps = new Set();
    for (const file of pkg.files) {
      for (const ref of importsOf(fs.readFileSync(path.join(pkg.dir, file), 'utf8'))) {
        const dep = resolve(ref);
        if (dep && dep !== pkg.name) deps.add(dep);
      }
    }
    if (pkg.name !== 'std.core') deps.add('std.core');
    pkg.deps = [...deps].sort();
  }
  const order = [];
  const state = new Map();
  const visit = (name, stack) => {
    if (state.get(name) === 2) return;
    if (state.get(name) === 1)
      throw new Error(`std import cycle: ${[...stack, name].join(' -> ')}`);
    state.set(name, 1);
    for (const dep of pkgs.get(name).deps) visit(dep, [...stack, name]);
    state.set(name, 2);
    order.push(name);
  };
  for (const name of names.sort()) visit(name, []);
  return { pkgs, order };
}

function runner(log) {
  return function run(cmd, args, opts = {}) {
    const result = spawnSync(cmd, args, { encoding: 'utf8', maxBuffer: 1 << 28, ...opts });
    const rec = {
      cmd,
      args,
      cwd: opts.cwd,
      status: result.status,
      signal: result.signal,
      error: result.error?.message,
    };
    fs.appendFileSync(
      log,
      JSON.stringify(rec) + '\n' + (result.stdout || '') + (result.stderr || '') + '\n',
    );
    return {
      ok: result.status === 0 && !result.error,
      status: result.status,
      out: (result.stdout || '') + (result.stderr || ''),
    };
  };
}

export function pcre2Objects({ pcre2Source, clang, sysroot, work, run, env = process.env }) {
  const src = path.join(pcre2Source, 'src');
  fs.mkdirSync(work, { recursive: true });
  for (const [from, to] of [
    ['config.h.generic', 'config.h'],
    ['pcre2.h.generic', 'pcre2.h'],
    ['pcre2_chartables.c.dist', 'pcre2_chartables.c'],
  ]) {
    fs.copyFileSync(path.join(src, from), path.join(work, to));
  }
  // Library members of libpcre2-8 (no JIT, no POSIX wrapper, no tools); pcre2_jit_compile.c
  // provides the JIT-less entry points, pcre2_ucptables.c is included by pcre2_tables.c.
  const skip =
    /^(pcre2_jit_match|pcre2_jit_misc|pcre2_jit_test|pcre2_ucptables|pcre2_fuzzsupport|pcre2_dftables|pcre2grep|pcre2test|pcre2demo|pcre2posix.*|pcre2_printint)\.c$/;
  const files = fs
    .readdirSync(src)
    .filter((file) => /^pcre2_.*\.c$/.test(file) && !skip.test(file))
    .sort();
  const objects = [];
  const flags = [
    target,
    `--sysroot=${sysroot}`,
    '-O2',
    '-DHAVE_CONFIG_H',
    '-DPCRE2_CODE_UNIT_WIDTH=8',
    '-DPCRE2_STATIC',
    '-DSUPPORT_UNICODE',
    '-DHEAP_LIMIT=20000000',
    '-DMATCH_LIMIT=10000000',
    '-DMATCH_LIMIT_DEPTH=10000000',
    `-I${work}`,
    `-I${src}`,
  ];
  for (const source of [
    ...files.map((file) => path.join(src, file)),
    path.join(work, 'pcre2_chartables.c'),
  ]) {
    const obj = path.join(
      work,
      'pcre2_' + path.basename(source, '.c').replace(/^pcre2_/, '') + '.o',
    );
    const result = run(
      ...compilerInvocation(clang, [...flags, '-c', source, '-o', obj], env.CMAKE_C_COMPILER_LAUNCHER),
      { env },
    );
    if (!result.ok)
      return {
        ok: false,
        objects,
        include: work,
        error: `pcre2 ${path.basename(source)}: ${result.out.slice(0, 400)}`,
      };
    objects.push(obj);
  }
  return { ok: true, objects, include: work };
}

export function buildWasmStdFull({
  sdk,
  stdlibSource,
  pcre2Source,
  clang,
  llvmAr,
  work,
  only,
  fallbackOpt = false,
  env = wasmCompilerEnv(sdk),
}) {
  const stdRoot = path.join(stdlibSource, 'libs', 'std');
  const { pkgs, order } = packageGraph(stdRoot);
  const libDir = path.join(sdk, 'lib', WASM_TARGET_DIR);
  const modDir = path.join(sdk, 'modules', WASM_TARGET_DIR, 'std');
  fs.mkdirSync(libDir, { recursive: true });
  fs.mkdirSync(modDir, { recursive: true });
  fs.mkdirSync(work, { recursive: true });
  const log = path.join(work, 'build.log');
  const run = runner(log);
  const cjc = path.join(sdk, 'bin', process.platform === 'win32' ? 'cjc.exe' : 'cjc');
  const sysroot = path.join(sdk, SYSROOT_DIR);
  const results = [];
  const failed = new Set();
  let pcre2;
  for (const name of order) {
    if (name === 'std.interop.arkts' || (only && !only.includes(name))) continue;
    const pkg = pkgs.get(name);
    const rec = {
      name,
      deps: pkg.deps,
      files: pkg.files.length,
      archive: archiveName(name),
      cjo: `${name}.cjo`,
      native: [],
      status: 'BUILT',
    };
    results.push(rec);
    if (HOST_ONLY.has(name)) {
      rec.status = 'HOST_ONLY';
      rec.reason = HOST_ONLY.get(name);
      continue;
    }
    const blocked = pkg.deps.filter((dep) => failed.has(dep));
    if (blocked.length) {
      rec.status = 'BLOCKED';
      rec.reason = `dependency failed: ${blocked.join(', ')}`;
      failed.add(name);
      continue;
    }
    const pw = path.join(work, name);
    fs.rmSync(pw, { recursive: true, force: true });
    if (name === 'std.core') {
      // std.core is attempted at -O2 first. The SDK compiler's prelude (--no-prelude) package
      // entry emitter can fail at -O2; then fall back to the default level the r5 overlay used and
      // record it, so the inventory never claims an -O2 std.core that was not built.
      const inputs = wasmStdInputs({ stdlibSource, clang, llvmAr });
      let built;
      for (const [level, cjcArgs] of [
        ['O2', ['-O2']],
        ['default', []],
      ]) {
        fs.rmSync(pw, { recursive: true, force: true });
        try {
          built = buildWasmStdCore(sdk, pw, inputs, { cjcArgs, env });
          rec.opt = level;
          break;
        } catch (error) {
          rec.attempts = [
            ...(rec.attempts || []),
            { level, error: String(error.message).slice(0, 300) },
          ];
        }
      }
      if (!built) {
        rec.status = 'CJC_FAILED';
        rec.reason = JSON.stringify(rec.attempts);
        failed.add(name);
        continue;
      }
      if (rec.opt !== 'O2') rec.status = 'BUILT_CORE_DEFAULT_OPT';
      fs.copyFileSync(built.archive, path.join(libDir, rec.archive));
      fs.copyFileSync(built.module, path.join(modDir, rec.cjo));
    } else {
      fs.mkdirSync(pw, { recursive: true });
      const out = path.join(pw, name);
      const subpkg = name === 'std' ? [] : ['--no-sub-pkg'];
      const args = [
        target,
        ...WASM_LOCAL_MODE_CJC_ARGS,
        '-O2',
        ...subpkg,
        '-p',
        pkg.dir,
        '--output-type=staticlib',
        `--output=${out}`,
        `--import-path=${path.join(sdk, 'modules', WASM_TARGET_DIR)}`,
        '-Woff',
        'all',
      ];
      const errors = (out) =>
        (out.match(/error[^\n]*(\n[^\n]*){0,3}/g) || [out]).slice(0, 4).join(' | ').slice(0, 900);
      let result = run(...compilerInvocation(cjc, args, env.CANGJIE_COMPILER_LAUNCHER), {
        cwd: pw,
        env,
      });
      rec.opt = 'O2';
      if ((!result.ok || !fs.existsSync(out)) && fallbackOpt) {
        // Record the -O2 rejection verbatim, then build the package at the compiler's default
        // level so dependants can still be measured. Such a package is never reported as -O2.
        rec.o2Error = errors(result.out);
        result = run(
          ...compilerInvocation(
            cjc,
            args.filter((arg) => arg !== '-O2'),
            env.CANGJIE_COMPILER_LAUNCHER,
          ),
          { cwd: pw, env },
        );
        rec.opt = 'default';
      }
      if (!result.ok || !fs.existsSync(out) || !fs.existsSync(out + '.cjo')) {
        rec.status = 'CJC_FAILED';
        rec.reason = errors(result.out);
        failed.add(name);
        continue;
      }
      const nativeDir = path.join(pkg.dir, 'native');
      const objects = [];
      if (fs.existsSync(nativeDir)) {
        const cs = wasiNativeSources(fs.readdirSync(nativeDir));
        const incs = [`-I${nativeDir}`, `-I${path.join(sdk, 'include')}`];
        if (name === 'std.regex') {
          pcre2 ??= pcre2Objects({
            pcre2Source,
            clang,
            sysroot,
            work: path.join(work, 'pcre2'),
            run,
            env,
          });
          rec.native.push({
            file: 'pcre2',
            ok: pcre2.ok,
            objects: pcre2.objects.length,
            error: pcre2.error,
          });
          if (pcre2.ok) {
            incs.push(`-I${pcre2.include}`);
            objects.push(...pcre2.objects);
          }
        }
        for (const source of cs) {
          const obj = path.join(pw, `${path.basename(source, '.c')}.o`);
          const compileArgs = [
            target,
            `--sysroot=${sysroot}`,
            '-O2',
            '-D_WASI_EMULATED_SIGNAL',
            '-D_WASI_EMULATED_PROCESS_CLOCKS',
            '-D_WASI_EMULATED_MMAN',
            '-DPCRE2_CODE_UNIT_WIDTH=8',
            '-DPCRE2_STATIC',
            ...incs,
            '-c',
            path.join(nativeDir, source),
            '-o',
            obj,
          ];
          const cr = run(...compilerInvocation(clang, compileArgs, env.CMAKE_C_COMPILER_LAUNCHER), {
            env,
          });
          rec.native.push({
            file: source,
            ok: cr.ok,
            error: cr.ok
              ? undefined
              : (cr.out.match(/error:[^\n]*/g) || [cr.out]).slice(0, 3).join(' | ').slice(0, 500),
          });
          if (cr.ok) objects.push(obj);
        }
      }
      if (objects.length) {
        const ar = run(llvmAr, ['rs', out, ...objects], { cwd: pw });
        if (!ar.ok) {
          rec.status = 'AR_FAILED';
          rec.reason = ar.out.slice(0, 400);
          failed.add(name);
          continue;
        }
      }
      if (rec.opt !== 'O2') rec.status = 'BUILT_DEFAULT_OPT';
      if (rec.native.some((entry) => !entry.ok)) rec.status = 'BUILT_NATIVE_PARTIAL';
      fs.copyFileSync(out, path.join(libDir, rec.archive));
      fs.copyFileSync(out + '.cjo', path.join(modDir, rec.cjo));
    }
    rec.archiveBytes = fs.statSync(path.join(libDir, rec.archive)).size;
    rec.cjoBytes = fs.statSync(path.join(modDir, rec.cjo)).size;
  }
  return { order, results };
}

export const wasiRunner =
  [
    '#!/usr/bin/env node',
    '// Runs a wasm32-wasi command module produced by cjc/cjpm under node:wasi (WASI preview1).',
    '// Installed into the SDK as tools/wasm/run_wasi.mjs.',
    '//',
    '//   node <CANGJIE_HOME>/tools/wasm/run_wasi.mjs app.wasm [args...]',
    '//',
    '// The module sees argv [app.wasm, args...] and only the CJ_WASM_* variables of this process',
    '// (CJ_WASM_GC_STATS, CJ_WASM_GC_VERIFY, CJ_WASM_GC_EVERY, CJ_WASM_HEAP_REDZONE). The exit status',
    "// is the module's exit code. Node is the one running this script; to pick another, set",
    '// CJ_WASM_NODE=<node> (the script re-executes itself with it). The module runs on a worker',
    '// thread whose stack is CJ_WASM_STACK_MB (default 64) MiB, so deep Cangjie recursion is bounded',
    "// by the module's own linear-memory stack rather than by V8's default native stack.",
    "import {spawnSync} from 'node:child_process';",
    "import fs from 'node:fs';",
    "import path from 'node:path';",
    "import {fileURLToPath} from 'node:url';",
    "import {Worker, isMainThread, parentPort, workerData} from 'node:worker_threads';",
    '',
    'const MIN_NODE_MAJOR = 20;',
    '// V8 can crash in a GC triggered from the WASI fd_write fast-API callback once linear memory is',
    '// large; the module is always run with fast API calls disabled.',
    "const NODE_FLAG = '--no-turbo-fast-api-calls';",
    'const script = fileURLToPath(import.meta.url);',
    '',
    "// Node selection: CJ_WASM_NODE if set; else the SDK's own Node next to this installed script",
    '// (<sdk>/tools/wasm/run_wasi.mjs -> <sdk>/tools/bin/node[.exe]); else `node` from PATH.',
    'export function selectNode(env = process.env, scriptPath = script, platform = process.platform) {',
    "  if (env.CJ_WASM_NODE) return {node: env.CJ_WASM_NODE, source: 'CJ_WASM_NODE'};",
    "  const sdkNode = path.join(path.dirname(scriptPath), '..', 'bin', platform === 'win32' ? 'node.exe' : 'node');",
    "  if (fs.existsSync(sdkNode)) return {node: sdkNode, source: 'sdk'};",
    "  return {node: 'node', source: 'PATH'};",
    '}',
    'const sameFile = (a, b) => { try { return fs.realpathSync(a) === fs.realpathSync(b); } catch { return false; } };',
    '',
    'async function runModule({wasmPath, moduleArgs, env}) {',
    "  const {WASI} = await import('node:wasi');",
    "  const wasi = new WASI({version: 'preview1', args: [wasmPath, ...moduleArgs], env, returnOnExit: true});",
    '  const module = await WebAssembly.compile(fs.readFileSync(wasmPath));',
    '  const instance = await WebAssembly.instantiate(module, wasi.getImportObject());',
    '  try { return wasi.start(instance); } catch (e) { console.error(`wasm trap: ${e && e.message}`); return 139; }',
    '}',
    '',
    'if (!isMainThread) {',
    '  parentPort.postMessage(await runModule(workerData));',
    '} else {',
    '  const args = process.argv.slice(2);',
    '  const selected = selectNode();',
    '  // PATH fallback keeps the launching Node when it already carries the flag (it came from PATH or the user).',
    "  const elsewhere = selected.source !== 'PATH' && !sameFile(selected.node, process.execPath);",
    '  if (!process.env.CJ_WASM_RUNNER_CHILD && (!process.execArgv.includes(NODE_FLAG) || elsewhere)) {',
    '    const node = selected.node;',
    "    const r = spawnSync(node, [NODE_FLAG, script, ...args], {stdio: 'inherit', env: {...process.env, CJ_WASM_RUNNER_CHILD: '1'}});",
    '    if (r.error) { console.error(`run_wasi: cannot start ${node}: ${r.error.message}`); process.exit(127); }',
    '    process.exit(r.status ?? 128 + 9);',
    '  }',
    "  const major = Number(process.versions.node.split('.')[0]);",
    '  if (!(major >= MIN_NODE_MAJOR)) {',
    '    console.error(`run_wasi: node ${process.version} is older than v${MIN_NODE_MAJOR} (node:wasi preview1)`);',
    '    process.exit(127);',
    '  }',
    '  const [wasmPath, ...moduleArgs] = args;',
    "  if (!wasmPath) { console.error('usage: run_wasi.mjs <app.wasm> [args...]'); process.exit(2); }",
    '  const env = {};',
    '  for (const [k, v] of Object.entries(process.env)) {',
    "    if (k.startsWith('CJ_WASM_') && !['CJ_WASM_RUNNER_CHILD', 'CJ_WASM_NODE', 'CJ_WASM_STACK_MB'].includes(k)) env[k] = v;",
    '  }',
    '  const stackSizeMb = Number(process.env.CJ_WASM_STACK_MB || 64);',
    '  let rc;',
    '  const worker = new Worker(script, {workerData: {wasmPath, moduleArgs, env}, resourceLimits: {stackSizeMb}});',
    "  worker.on('message', value => { rc = value; });",
    "  worker.on('error', e => { console.error(`wasm trap: ${e && e.message}`); rc = 139; });",
    "  worker.on('exit', code => { process.exitCode = rc ?? (code || 139); });",
    '}',
  ].join('\n') + '\n';
// Compiler toolchain basename and cjcj-std/build.py TARGET_DICTIONARY value.
const crossAstTargets = {
  'android-aarch64': 'android_aarch64',
  'ohos-aarch64': 'ohos_aarch64_clang',
  'ohos-x86_64': 'ohos_x86_64_clang',
  'ios-aarch64': 'ios_arm64',
  'ios-simulator-aarch64': 'ios_simulator_arm64',
  'ios-simulator-x86_64': 'ios_simulator_x86_64',
};
// iOS links compiler-rt from Xcode's clang, which no Linux clang package ships.
// setup.mjs packs those archives beside the SDKs.
function iosToolchainOnLinux(cross, env, work) {
  const config = iosCrossConfig(cross, work, env);
  const sysroot = config.sdk;
  const rt = path.join(path.dirname(sysroot), 'compiler-rt');
  const archive = path.join(rt, config.simulator ? 'libclang_rt.iossim.a' : 'libclang_rt.ios.a');
  if (!fs.existsSync(archive)) throw Error('Missing iOS compiler-rt: ' + archive);
  setIosCrossEnvironment(config, env);
  return { config, sysroot, tool: config.prefix + '/bin', libs: [rt] };
}
function crossToolchain(cross, env, work) {
  const name = crossAstTargets[cross];
  const triple = targetTriple(cross);
  let tool;
  let sysroot;
  let ar;
  let ranlib;
  const defs = {};
  const libs = [];
  let config;
  // setup.mjs unpack-apple-sdks exports MACOS_SDK_ROOT; an iOS SDK can also be set on its own.
  if (iosOnLinux(cross, env)) {
    const linux = iosToolchainOnLinux(cross, env, work);
    ({ config, sysroot, tool } = linux);
    ({ ar, ranlib } = config);
    libs.push(...linux.libs);
    defs.CMAKE_OSX_ARCHITECTURES = triple.split('-')[0];
  } else if (cross.startsWith('ios-')) {
    const id = cross.includes('simulator') ? 'iphonesimulator' : 'iphoneos';
    const xcrun = (...args) => runCapture('xcrun', ['--sdk', id, ...args]).trim();
    sysroot = xcrun('--show-sdk-path');
    tool = path.dirname(xcrun('--find', 'clang'));
    ar = xcrun('--find', 'ar');
    ranlib = xcrun('--find', 'ranlib');
    defs.CMAKE_OSX_ARCHITECTURES = triple.split('-')[0];
    env.SDKROOT = sysroot;
  } else if (cross === 'android-aarch64') {
    const ndk = env.ANDROID_NDK_ROOT;
    const pre = ndk + '/toolchains/llvm/prebuilt/linux-x86_64';
    tool = pre + '/bin';
    sysroot = pre + '/sysroot';
    defs.CMAKE_ANDROID_NDK = ndk;
    defs.CMAKE_ANDROID_API = '23';
  } else {
    const native = env.OHOS_SDK_HOME + '/native';
    tool = native + '/llvm/bin';
    sysroot = native + '/sysroot';
  }
  if (cross !== 'android-aarch64') {
    defs.CMAKE_C_COMPILER_TARGET = triple;
    defs.CMAKE_CXX_COMPILER_TARGET = triple;
    const resource = runCapture(tool + '/clang', ['-print-resource-dir']).trim();
    if (cross.startsWith('ios-')) {
      if (!config) libs.push(resource + '/lib/darwin');
    } else libs.push(resource + '/lib/' + triple, path.dirname(tool) + '/lib/' + triple);
  }
  Object.assign(defs, {
    CANGJIE_TARGET_TOOLCHAIN: tool,
    CANGJIE_TARGET_SYSROOT: sysroot,
    CMAKE_C_COMPILER: tool + '/clang',
    CMAKE_CXX_COMPILER: tool + '/clang++',
    CMAKE_AR: ar ?? tool + '/llvm-ar',
    CMAKE_RANLIB: ranlib ?? tool + '/llvm-ranlib',
  });
  return { name, triple, tool, sysroot, defs, libs, config };
}
function crossAst(src, { name, sysroot, defs, config }, out, jobCount) {
  const env = pathEnvironment();
  if (config) env.PATH = darwinCrossEnvironment(config, env).PATH;
  // The ExternalProject also builds a flatc that must run on the host.
  delete env.CMAKE_TOOLCHAIN_FILE;
  delete env.SDKROOT;
  const source = out + '.source';
  stageCrossAstSource(src + '/compiler', source);
  const build = out + '.build';
  const flat = source + '/third_party/flatbuffers';
  copySource(src + '/flatbuffers', flat);
  let toolchain = source + '/cmake/' + name + '_toolchain.cmake';
  if (name.startsWith('ios_')) {
    // The pinned toolchains set both paths to SDK 17.5, overriding cache arguments.
    const wrapper = out + '-toolchain.cmake';
    // CMake's platform file is iOS.cmake, which "ios" finds only on a case-insensitive disk.
    const linux = config
      ? ['EXE', 'SHARED', 'MODULE'].map((kind) => `set(CMAKE_${kind}_LINKER_FLAGS_INIT "-fuse-ld=lld")\n`).join('')
      : '';
    fs.writeFileSync(
      wrapper,
      `${linux}include([[${toolchain}]])\nset(CMAKE_IOS_SDK_ROOT [[${sysroot}]])\nset(CMAKE_OSX_SYSROOT [[${sysroot}]])\n` +
        (config ? 'set(CMAKE_SYSTEM_NAME iOS)\n' : ''),
    );
    toolchain = wrapper;
  }
  const cmake = (...args) => run('cmake', args, { env });
  const options = [
    '-G',
    'Ninja',
    '-DCMAKE_BUILD_TYPE=Release',
    '-DCMAKE_TOOLCHAIN_FILE=' + toolchain,
    ...Object.entries(defs).map(([key, value]) => '-D' + key + '=' + value),
    '-DCMAKE_TRY_COMPILE_PLATFORM_VARIABLES=' + Object.keys(defs).join(';'),
  ];
  cmake(
    '-S',
    source,
    '-B',
    build,
    ...options,
    '-DCANGJIE_BUILD_CJC=OFF',
    '-DCANGJIE_BUILD_STD_SUPPORT=ON',
    '-DCANGJIE_SKIP_BUILD_CLANG_RT=ON',
    '-DCANGJIE_BUILD_TESTS=OFF',
    '-DCANGJIE_BUILD_CJDB=OFF',
    '-DCANGJIE_CJNATIVE_SOURCE_DIR=' + src + '/llvm',
    '-DCMAKE_INSTALL_PREFIX=' + out,
  );
  cmake(
    '-S',
    flat,
    '-B',
    build + '/third_party/flatbuffers-prefix/src/flatbuffers-build',
    ...options,
    '-DFLATBUFFERS_BUILD_FLATC=OFF',
    '-DFLATBUFFERS_BUILD_TESTS=OFF',
    '-DFLATBUFFERS_BUILD_FLATHASH=OFF',
    '-DCMAKE_INSTALL_PREFIX=' + build,
  );
  cmake('--build', build, '--target', 'cangjie-ast-support', '--parallel', jobCount);
  // Only src installs the AST archive. The OHOS top-level install also requires external-deps-ohos.
  cmake('--install', build + '/src');
}
function installStd(install, out, tuple) {
  const lib = 'lib/' + tuple;
  const modules = 'third_party/flatbuffers/modules';
  copyTree(install, out, {
    filter: (file) => {
      const rel = path.relative(install, file).split(path.sep).join('/');
      if (rel === 'include' || rel === 'schema' || rel === lib + '/libcangjie-ast-support.a')
        return false;
      if (rel.startsWith('third_party/'))
        return (
          rel === 'third_party/flatbuffers' || rel === modules || rel.startsWith(modules + '/')
        );
      return true;
    },
  });
}
async function buildStd(options) {
  const platform = sdkPlatform(options.platform);
  if (
    options.stage === 'final-stdlib' &&
    !options.cross &&
    (darwinX64OnArm(platform) || (crossHostOnLinux(platform) && Boolean(options.native)))
  )
    return withDarwinWorkSdk(
      path.resolve(options.sdk),
      path.resolve(options.out) + '.stage2-',
      (sdk) => buildStdPass(options, sdk),
    );
  return buildStdPass(options);
}
export function stdlibBuildType(stage, cross) {
  return cross || stage === 'final-stdlib' ? 'release' : 'relwithdebinfo';
}
export function stdlibBuildFlags(stage, cross) {
  const flags = [];
  if (cross?.startsWith('ohos-')) flags.push('--build-args=--cfg=arkts_interop=on');
  if (!cross && (stage === 'bootstrap-stdlib' || stage === 'bootstrap-stdlib-rebuild')) {
    flags.push(
      '--stdlib-debug-info',
      'off',
      '--stdlib-build-lto-bc',
      'off',
      // Stage-1 compiler defaults to --runtime-abi=cangjie on Linux, while
      // disposable bootstrap stdlib links against the Stage-0 C++ (OFF) runtime
      // before Stage-2 builds the pure-Cangjie (ON) selfhost runtime.
      '--build-args=--runtime-abi=legacy-c',
    );
  }
  const optLevel = stdlibDisposableOptimization(stage, cross);
  if (optLevel) flags.push('--stdlib-opt-level=' + optLevel);
  flags.push('--build-args=--warn-off=deprecated');
  return flags;
}
function runtimeLibraries(tuple) {
  const shared = tuple.startsWith('windows_') ? ['.dll', '.dll.a'] :
    [/^(darwin|ios)_/.test(tuple) ? '.dylib' : '.so'];
  return [
    ...shared.map(suffix => path.join('runtime/lib', tuple, 'libcangjie-runtime' + suffix)),
    ...['runtime', 'thread', 'aio'].map(lib => path.join('lib', tuple, 'libcangjie-' + lib + '.a')),
  ];
}

function copyRuntimeModules(sdk, dest, tuple) {
  const src = path.join(sdk, 'modules', tuple);
  if (!fs.existsSync(path.join(src, 'rt_obj.cjo'))) return;
  ensureDir(dest);
  for (const name of fs.readdirSync(src).filter(entry => /^rt_.*\.cjo$/.test(entry)))
    copyTree(path.join(src, name), path.join(dest, name));
}

export function hasSelfhostRuntime(sdk, tuple) {
  return fs.existsSync(path.join(sdk, 'modules', tuple, 'rt_obj.cjo')) &&
    runtimeLibraries(tuple).every(file => fs.existsSync(path.join(sdk, file)));
}

export function overlaySelfhostRuntime(sdk, dest, tuple, { includeModules = false } = {}) {
  if (!fs.existsSync(path.join(sdk, 'modules', tuple, 'rt_obj.cjo'))) return false;
  if (!hasSelfhostRuntime(sdk, tuple)) throw Error('incomplete selfhost runtime for ' + tuple);
  for (const file of runtimeLibraries(tuple)) copyTree(path.join(sdk, file), path.join(dest, file));
  for (const name of ['cjstart.o', 'cjstartdllentry.o', 'cjpgo.o', 'cjNativeStartAndEnd.o']) {
    const rel = path.join('lib', tuple, name);
    if (fs.existsSync(path.join(sdk, rel))) copyTree(path.join(sdk, rel), path.join(dest, rel));
  }
  if (includeModules) copyRuntimeModules(sdk, path.join(dest, 'modules', tuple), tuple);
  return true;
}

export function stdlibDisposableOptimization(stage, cross) {
  return !cross && (stage === 'bootstrap-stdlib' || stage === 'bootstrap-stdlib-rebuild') ? '-O1' : null;
}
export function requiredStdOutputs({ stage, cross, tuple, shared, os, include }) {
  let suffix = shared;
  if (cross) suffix = cross.startsWith('ios') ? '.dylib' : '.so';
  const modules = 'modules/' + tuple + '/std/';
  return [
    modules + 'std.core.cjo',
    'lib/' + tuple + '/libcangjie-std-core.a',
    'runtime/lib/' + tuple + '/libcangjie-std-core' + suffix,
    ...(!cross ? ['lib/libstdFFI' + shared] : []),
    ...(!cross && os === 'linux' && stage === 'final-stdlib' ? [modules + 'libstd.core.bc'] : []),
    ...(cross?.startsWith('ohos-')
      ? [modules + 'std.interop.arkts.cjo', 'lib/' + tuple + '/libcangjie-std-interop.arkts.a']
      : []),
    ...(include ? [modules + 'std.ast.cjo'] : []),
  ];
}
export function stdlibCmakePath(value, os) {
  return os === 'win32' ? value.replaceAll('\\', '/') : value;
}
export function stdlibBuildEnvironment(sdk, platform, { cjHeapSize, jobs: buildJobs, base } = {}) {
  const hostPlatform = sdkPlatform(platform);
  const env = cleanSdkEnvironment(sdk, hostPlatform.key, base);
  // Keep CANGJIE_HOME consistent with the CMake paths passed to cjcj-std/build.py.
  if (hostPlatform.os === 'win32' && env.CANGJIE_HOME)
    env.CANGJIE_HOME = stdlibCmakePath(env.CANGJIE_HOME, hostPlatform.os);
  if (cjHeapSize !== undefined) env.cjHeapSize = cjHeapSize;
  if (buildJobs !== undefined) env.CANGJIE_BUILD_JOBS = buildJobs;
  return env;
}
export function stdlibNativeTargetArgs({ os, stdlib, snap }) {
  const norm = (value) => stdlibCmakePath(value, os);
  return [
    // cjcj-std/build.py searches PATH for clang/clang++ unless --target-toolchain is set;
    // select Apple /usr/bin rather than the SDK's LLVM 15 clang++ on native Darwin.
    ...(os === 'darwin' ? ['--target-toolchain', '/usr/bin'] : []),
    '--target-lib=' + norm(stdlib + '/build/build/lib'),
    '--target-lib=' + norm(snap),
  ];
}
// cjcj-std's cjpm build covers one case: the full linux-x64 host std. Every
// other target, LTO bitcode and the CI shards still need build.py, so the presence of
// cjpm.toml must not select cjpm. --stdlib-cjpm asks for it and fails where it cannot work.
function useCjpmStdlib(options, stdlib, sharded) {
  if (!options['stdlib-cjpm']) return false;
  const problems = [];
  if (!hasCjpmManifest(stdlib)) problems.push('there is no cjpm.toml in ' + stdlib);
  if (options.cross) problems.push('--cross ' + options.cross + ' needs build.py');
  if (sdkPlatform().key !== 'linux-x64' || sdkPlatform(options.platform).key !== 'linux-x64')
    problems.push('only linux-x64 builds on linux-x64 are supported');
  if (options.stage !== 'final-stdlib') problems.push('only --stage final-stdlib is supported');
  if (sharded) problems.push('package shards need build.py');
  if (!options['cjpm-sdk'] && !process.env.CJCJ_CJPM_SDK)
    problems.push('--cjpm-sdk must name an SDK whose cjpm accepts a module called std');
  if (problems.length) throw Error('--stdlib-cjpm: ' + problems.join('; '));
  return true;
}

function buildCjpmStdlib({ options, stdlib, sdk, work, tuple, env }) {
  const targetDir = path.join(work, 'cjpm');
  const pcre2 = path.resolve(options.sources, 'pcre2');
  const jit = fs.existsSync(path.join(pcre2, 'deps/sljit/sljit_src/sljitLir.c'));
  const build = prepareCjpmBuild({
    options, cwd: stdlib, sdk, key: sdkPlatform(options.platform).key, tuple, targetDir,
    env: {
      ...env,
      CANGJIE_STDLIB_OUTPUT: path.join(targetDir, 'sdk'),
      CANGJIE_STDLIB_TARGET_DIR: targetDir,
      CANGJIE_PCRE2_SOURCE_DIR: pcre2,
      CANGJIE_PCRE2_JIT: jit ? 'on' : 'off',
      CANGJIE_LOCAL_MODE_API: options['local-mode-api'] ? 'on' : 'off',
      CANGJIE_ARKTS_INTEROP: 'off',
    },
  });
  build.run();
  return build.prefix;
}

async function buildStdPass(options, crossSdk) {
  const src = path.resolve(options.sources);
  const stdlib = repoCheckoutDir(src, 'std');
  const out = path.resolve(options.out);
  const parent = path.resolve(options.sdk);
  const cross = options.cross;
  const platform = sdkPlatform(options.platform);
  const tuple = cross ? crossTuples[cross] : platform.tuple;
  const darwinSdk = crossSdk && (darwinX64OnArm(platform) || darwinOnLinux(platform)) ? crossSdk : null;
  const winCrossSdk = crossSdk && winX64OnLinux(platform) ? crossSdk : null;
  const wasm = WASM_TARGETS.includes(cross);
  if (
    !tuple ||
    (cross && !wasm && !Object.hasOwn(crossAstTargets, cross)) ||
    (!cross && !['bootstrap-stdlib', 'bootstrap-stdlib-rebuild', 'final-stdlib'].includes(options.stage))
  )
    throw Error('unknown std stage or target');
  const { jobs: jobCount, cjHeapSize } = parallelCompilerBudget(
    jobs,
    process.env,
    undefined,
    options.jobs,
  );
  const work = out + '.work';
  const sdk = crossSdk || (cross ? work + '/sdk' : parent);
  if (fs.existsSync(out) && fs.readdirSync(out).length)
    throw Error('std output must be empty: ' + out);
  const {
    'package-shard': packageShard, 'package-shards': packageShards, 'package-shard-out': packageShardOut,
  } = options;
  const shardOptions = [packageShard, packageShards, packageShardOut].filter(option => option !== undefined);
  if (shardOptions.length && (shardOptions.length > 1 || cross || options.stage !== 'final-stdlib'))
    throw Error('choose one stdlib shard option for a host final-stdlib build');
  const runtime = path.resolve(options.runtime || options.native);
  const include =
    crossSdk || (cross ? !wasm : options.include !== undefined)
      ? requireCompilerInclude(options.include)
      : undefined;
  const cjpmBuild = useCjpmStdlib(options, stdlib, shardOptions.length > 0);
  if (!fs.statSync(stdlib, { throwIfNoEntry: false })?.isDirectory())
    throw Error(`missing cjcj-std checkout at ${stdlib}; fetch --repos std,pcre2`);
  ensureDir(work);
  // stdlib's Pcre2.cmake appends /pcre2 to third_party/pcre2. The upstream
  // checkout already starts at the project root, as required by pcre2Objects.
  if (!cjpmBuild) copySource(src + '/pcre2', stdlib + '/third_party/pcre2/pcre2');
  const roots = ['lib/' + tuple, 'runtime/lib/' + tuple];
  const runtimeFirst = ['runtime/lib/' + tuple, 'lib/' + tuple];
  let hostKey = platform.key;
  const darwinCross = darwinSdk && darwinOnLinux(platform) ? darwinCrossConfig(platform, work) : null;
  if (winCrossSdk || darwinCross) hostKey = 'linux-x64';
  else if (darwinSdk) hostKey = 'darwin-arm64';
  const env = stdlibBuildEnvironment(sdk, hostKey, { cjHeapSize, jobs: jobCount });
  if (darwinCross) {
    Object.assign(env, darwinCrossEnvironment(darwinCross, env));
    env.LDFLAGS = [env.LDFLAGS, darwinLinkerFlags(darwinCross)].filter(Boolean).join(' ');
  }
  const mingw = windowsToolchain();
  if (crossSdk) {
    const native = path.resolve(options.native || runtime);
    copyTree(native + '/' + roots[0], sdk + '/' + roots[0]);
    for (const rel of roots) copyTree(runtime + '/' + rel, sdk + '/' + rel);
    // The native install can place the AST archive at the prefix root.
    if (fs.existsSync(native + '/libcangjie-ast-support.a'))
      copyTree(
        native + '/libcangjie-ast-support.a',
        sdk + '/' + roots[0] + '/libcangjie-ast-support.a',
      );
    if (winCrossSdk) {
      requireWindowsToolchain('Linux->Windows final-stdlib cross-build');
      stageWindowsMingwLib(path.join(sdk, 'third_party/mingw/lib'), mingw);
      env.PATH = [path.join(mingw, 'bin'), env.PATH].filter(Boolean).join(':');
    }
  }
  if (cross) {
    const excluded = [...roots, 'modules/' + tuple];
    if (wasm) excluded.push('install-ON');
    copyTree(parent, sdk, {
      filter: (file) => !excluded.includes(path.relative(parent, file).split(path.sep).join('/')),
    });
    for (const rel of roots)
      if (fs.existsSync(runtime + '/' + rel)) copyTree(runtime + '/' + rel, sdk + '/' + rel);
  }
  if (wasm) {
    copyTree(process.env.CJCJ_WASI_SYSROOT, sdk + '/' + SYSROOT_DIR);
    const bin = sdk + '/third_party/llvm/bin';
    const lib = 'lib/' + tuple;
    const mods = 'modules/' + tuple + '/std';
    const rt = 'runtime/lib/' + tuple + '/libcangjie-runtime.a';
    // cjc validates the target module directory before compiling std.core.
    ensureDir(sdk + '/modules/' + tuple);
    const p3 = cross === 'wasm32-wasip3';
    const component = p3 || cross === 'wasm32-wasip2';
    const threaded = !component && fs.existsSync(runtime + '/install-ON/' + rt);
    const cmakeGuest =
      fs.existsSync(stdlib + '/cmake/wasm32_toolchain.cmake') || cross === 'wasm32-js' || component;
    const inputs = component ? [...(p3 ? wasip3LinkInputs : wasip2LinkInputs)] : [];
    const outputs = component ? [...(p3 ? wasip3Directories : wasip2Directories)] : [SYSROOT_DIR];
    for (const prefix of threaded ? ['', 'install-ON/'] : ['']) {
      const install = path.join(sdk, prefix);
      if (prefix) copyTree(runtime + '/' + prefix + rt, install + '/' + rt);
      run(bin + '/llvm-ar', ['s', install + '/' + rt]);
      const runtimeModule = 'modules/' + tuple + '/rt_wasm.cjo';
      if (fs.existsSync(path.join(runtime, runtimeModule))) {
        copyTree(path.join(runtime, prefix, runtimeModule), path.join(install, runtimeModule));
        copyTree(path.join(install, rt), path.join(install, lib, 'libcangjie-runtime.a'));
        inputs.push(prefix + runtimeModule);
      }
      if (cmakeGuest) {
        const guest = work + (prefix ? '/wasm-threads' : '/wasm');
        const args =
          '--import-path=' + guest + '/modules/' + tuple + (prefix ? ' --wasm-threads' : '');
        run(
          'cmake',
          [
            '-G',
            'Ninja',
            '-S',
            stdlib,
            '-B',
            guest,
            '-DCMAKE_BUILD_TYPE=Release',
            '-DCMAKE_TOOLCHAIN_FILE=' + stdlib + '/cmake/wasm32_toolchain.cmake',
            '-DTRIPLE=' + cross,
            '-DCANGJIE_TARGET_TOOLCHAIN=' + bin,
            '-DCANGJIE_TARGET_SYSROOT=' + sdk + '/' + SYSROOT_DIR,
            '-DCANGJIE_DOWNLOAD_DEPS=OFF',
            '-DCANGJIE_TARGET_LIB=' + install + '/' + lib,
            '-DCANGJIE_BUILD_ARGS=' + args,
          ],
          { env },
        );
        run('cmake', ['--build', guest, '--parallel', jobCount], { env });
        run('cmake', ['--install', guest, '--prefix', install], { env });
      } else if (!prefix) {
        const { results } = buildWasmStdFull({
          sdk,
          env,
          stdlibSource: stdlib,
          pcre2Source: src + '/pcre2',
          clang: bin + '/clang',
          llvmAr: bin + '/llvm-ar',
          work: work + '/wasm',
        });
        const bad = results.filter(
          (record) => !['BUILT', 'BUILT_CORE_DEFAULT_OPT', 'HOST_ONLY'].includes(record.status),
        );
        if (bad.length) throw Error('WASI std packages: ' + JSON.stringify(bad));
      }
      if (prefix && cross === 'wasm32-js') {
        const libc = path.posix.join(path.posix.dirname(rt), 'libc.a');
        copyTree(sdk + '/' + SYSROOT_DIR + '/lib/wasm32-wasi-threads/libc.a', install + '/' + libc);
        inputs.push(prefix + libc);
      }
      inputs.push(prefix + rt);
      outputs.push(prefix + 'runtime/lib/' + tuple);
      // Older sources have only the single-profile stdlib builder.
      if (prefix && !cmakeGuest) continue;
      // Build the command SDK with the same host compiler that produced the
      // WASI overlay. A packaged cross compiler may not run on the build host.
      if (!prefix && cross === 'wasm32-wasi' &&
          fs.existsSync(path.join(sdk, 'modules', platform.tuple, 'cjcj.plugin.cjo'))) {
        installPluginSdk(repo, sdk, platform, env, { native: false });
        inputs.push('modules/' + tuple + '/cjcj.plugin.cjo');
      }
      const archives = fs
        .readdirSync(install + '/' + lib)
        .filter((name) => name.endsWith('.a'))
        .sort()
        .map((name) => prefix + lib + '/' + name);
      for (const archive of archives) run(bin + '/llvm-ar', ['s', sdk + '/' + archive]);
      inputs.push(
        ...archives,
        ...fs
          .readdirSync(install + '/' + mods)
          .filter((name) => name.endsWith('.cjo'))
          .sort()
          .map((name) => prefix + mods + '/' + name),
      );
      outputs.push(prefix + lib, prefix + 'modules/' + tuple);
    }
    const hash = crypto.createHash('sha256');
    for (const rel of inputs) hash.update(rel + '=' + (await sha256File(sdk + '/' + rel)) + '\n');
    fs.writeFileSync(
      sdk + '/' + lib + '/wasm-toolchain.id',
      'cjw2-' + hash.digest('hex').slice(0, 32) + '\n',
    );
    for (const rel of outputs) copyTree(sdk + '/' + rel, out + '/' + rel);
    if (cross === 'wasm32-wasi') {
      ensureDir(out + '/tools/wasm');
      fs.writeFileSync(out + '/tools/wasm/run_wasi.mjs', wasiRunner, { mode: 0o755 });
    }
    return;
  }
  let target;
  if (!cross) {
    const hostExe = crossSdk ? '' : platform.exe;
    for (const rel of [
      'lib/' + tuple + '/libcangjie-ast-support.a',
      'schema/StdAstFormat.fbs',
      'include/flatbuffers/StdAstFormat_generated.h',
      'third_party/flatbuffers/bin/flatc' + hostExe,
    ])
      if (!fs.statSync(path.join(sdk, rel)).isFile())
        throw Error('missing standard-library input: ' + rel);
  } else {
    delete env.CMAKE_TOOLCHAIN_FILE;
    target = crossToolchain(cross, env, work);
    const ast = work + '/ast';
    crossAst(src, target, ast, jobCount);
    const rel = roots[0] + '/libcangjie-ast-support.a';
    copyTree(ast + '/' + rel, sdk + '/' + rel);
  }
  const finish = { options, platform, tuple, out, parent, runtime, include, sdk, darwinSdk, darwinCross, winCrossSdk };
  if (cjpmBuild) {
    if (!hasSelfhostRuntime(sdk, tuple) || !['rt_api', 'rt_net'].every(name =>
      fs.existsSync(path.join(sdk, 'modules', tuple, name + '.cjo'))))
      throw Error('--stdlib-cjpm requires the complete selfhost runtime and modules in --sdk');
    return withCjpmSource(stdlib, work, (cwd, root) => {
      const install = buildCjpmStdlib({ options, stdlib: cwd, sdk, work: root, tuple, env });
      finishStd({ ...finish, install, cjpmBuild });
    });
  }
  const py = await resolveHostPython(parent);
  const buildType = stdlibBuildType(options.stage, cross);
  const buildArgs = ['build', '-t', buildType, '--jobs', jobCount];
  let stdlibBuildDir = stdlib + '/build/build';
  // build.py cleans the CMake trees and copies the environment into configure.
  // This also initializes launchers in nested CMake builds such as pcre2.
  const buildPy = (...args) => run(py, ['-I', 'build.py', ...args], { cwd: stdlib, env });
  // Each pass consumes a different compiler/stdlib combination. An old Ninja
  // graph embeds the previous SDK paths even when the target tuple is unchanged.
  buildPy('clean');
  if (!cross) {
    if (darwinSdk) {
      delete env.CMAKE_TOOLCHAIN_FILE;
      stdlibBuildDir = stdlib + '/build/build-libs-' + platform.triple;
      const modules = stdlibBuildDir + '/modules/' + tuple;
      ensureDir(modules);
      ensureDir(sdk + '/modules');
      rmrf(sdk + '/modules/' + tuple);
      fs.symlinkSync(modules, sdk + '/modules/' + tuple, 'dir');
      copyRuntimeModules(runtime, modules, tuple);
      buildArgs.push(
        ...(darwinCross ? darwinBuildPyArgs(darwinCross) : darwinStdTargetArgs(env)),
        '--target-lib=' + stdlibBuildDir + '/lib',
        ...(darwinCross ? [] : ['--target-lib=' + homebrewPrefix() + '/opt/openssl@3/lib']),
        ...runtimeFirst.map((rel) => '--target-lib=' + sdk + '/' + rel),
      );
    } else if (winCrossSdk) {
      delete env.CMAKE_TOOLCHAIN_FILE;
      stdlibBuildDir = stdlib + '/build/build-libs-x86_64-w64-mingw32';
      const modules = stdlibBuildDir + '/modules/' + tuple;
      ensureDir(modules);
      ensureDir(sdk + '/modules');
      rmrf(sdk + '/modules/' + tuple);
      fs.symlinkSync(modules, sdk + '/modules/' + tuple, 'dir');
      copyRuntimeModules(runtime, modules, tuple);
      buildArgs.push(
        '--target',
        'windows-x86_64',
        '--target-toolchain',
        path.join(mingw, 'bin'),
        '--target-sysroot',
        mingw,
        '--target-lib=' + stdlibBuildDir + '/lib',
        ...runtimeFirst.map((rel) => '--target-lib=' + sdk + '/' + rel),
      );
    } else {
      const snap = work + '/runtime-input';
      const arch = platform.arch === 'arm64' ? 'aarch64' : 'x86_64';
      const snapPrefix =
        snap +
        '/common/' +
        (platform.os === 'win32' ? 'windows' : platform.os) +
        '_' +
        buildType +
        '_' +
        arch;
      for (const rel of roots)
        copyTree(runtime + '/' + rel, snapPrefix + '/' + rel);
      // During bootstrap --runtime supplies the stage-1 pure-Cangjie runtime
      // (including rt_*.cjo modules for direct Cangjie ABI imports in stdlib).
      // The final pass uses the pure runtime installed in the Stage 2 SDK.
      if (options.stage !== 'final-stdlib' && hasSelfhostRuntime(runtime, tuple)) {
        copyRuntimeModules(runtime, path.join(sdk, 'modules', tuple), tuple);
      }
      if (options.stage === 'final-stdlib') {
        overlaySelfhostRuntime(sdk, snapPrefix, tuple);
      }
      buildArgs.push(...stdlibNativeTargetArgs({ os: platform.os, stdlib, snap }));
    }
    if (options['local-mode-api']) buildArgs.push('--local_mode_api');
  } else {
    const modules = stdlib + '/build/build-libs-' + target.triple + '/modules/' + tuple;
    ensureDir(modules);
    ensureDir(sdk + '/modules');
    const link = sdk + '/modules/' + tuple;
    rmrf(link);
    fs.symlinkSync(modules, link, 'dir');
    copyRuntimeModules(runtime, modules, tuple);
    const norm = (value) => stdlibCmakePath(value, platform.os);
    buildArgs.push(
      '--target',
      cross,
      '--target-toolchain',
      norm(target.tool),
      '--target-sysroot',
      norm(target.sysroot),
      ...[...runtimeFirst.map((dir) => runtime + '/' + dir), ...target.libs].map(
        (lib) => '--target-lib=' + norm(lib),
      ),
    );
  }
  if (include) buildArgs.push('--include=' + stdlibCmakePath(include, platform.os));
  buildArgs.push(...stdlibBuildFlags(options.stage, cross));
  if (packageShard !== undefined)
    return runStdlibPackageShard({
      buildPy: (...args) => buildPy(...buildArgs, ...args), build: stdlibBuildDir, tuple, shard: packageShard, out,
    });
  if (packageShards !== undefined)
    useStdlibPackageShards({ env, shards: packageShards, tuple, build: stdlibBuildDir });
  buildPy(...buildArgs);
  const install = fs.mkdtempSync(work + '/install-');
  buildPy('install', '--prefix', install);
  finishStd({ ...finish, install });
  // Only a std whose install and required-output checks passed may supply other jobs.
  if (packageShardOut !== undefined)
    exportStdlibPackages({ build: stdlibBuildDir, tuple, out: packageShardOut });
}

function finishStd({ options, platform, tuple, out, parent, runtime, include, install, sdk, darwinSdk, darwinCross, winCrossSdk, cjpmBuild = false }) {
  const cross = options.cross;
  const roots = ['lib/' + tuple, 'runtime/lib/' + tuple];
  let required = requiredStdOutputs({
    stage: options.stage,
    cross,
    tuple,
    shared: platform.shared,
    os: platform.os,
    include,
  });
  if (darwinSdk) {
    const dylibs = ['lib/libstdFFI.dylib', 'runtime/lib/' + tuple + '/libcangjie-std-core.dylib'];
    for (const name of ['unittest.testmacro', 'unittest.mock.mockmacro', 'deriving']) {
      required.push('modules/' + tuple + '/std/std.' + name + '.cjo');
      dylibs.push('runtime/lib/' + tuple + '/libcangjie-std-' + name + '.dylib');
    }
    const arch = platform.arch === 'arm64' ? 'arm64' : 'x86_64';
    for (const rel of dylibs) checkDarwinArch(install + '/' + rel, arch, { thin: true, lipo: darwinCross?.lipo });
    // The std recipe extracts debug info and strips after ld64.lld has signed the images.
    if (darwinCross)
      for (const dir of ['lib', 'runtime/lib/' + tuple]) finalizeDarwinLibraries(install + '/' + dir, darwinCross);
    copyTree(sdk + '/' + roots[0], out + '/' + roots[0]);
  } else if (winCrossSdk) {
    for (const name of ['unittest.testmacro', 'unittest.mock.mockmacro', 'deriving']) {
      required.push('modules/' + tuple + '/std/std.' + name + '.cjo');
      required.push('runtime/lib/' + tuple + '/libcangjie-std-' + name + '.dll');
    }
    copyTree(sdk + '/' + roots[0], out + '/' + roots[0]);
  }
  if (cjpmBuild) {
    // build.cj stages neither the FFI shared library nor LTO bitcode yet.
    const omitted = required.filter(rel => /^lib\/libstdFFI\.|\.bc$/.test(rel) && !fs.existsSync(install + '/' + rel));
    if (omitted.length)
      console.warn('WARNING: --stdlib-cjpm did not build ' + omitted.join(', ') + '. Use this std for development, not in a released SDK.');
    required = required.filter(rel => !omitted.includes(rel));
  }
  for (const rel of required) fs.accessSync(install + '/' + rel);
  // Only the bootstrap pass needs the previous SDK's public modules.
  if (options.stage === 'bootstrap-stdlib' && !cross) copyTree(parent, out);
  // Copy legacy seed headers first so freshly built runtime/include/Cangjie.h always takes precedence.
  if (!cross && fs.existsSync(runtime + '/include'))
    copyTree(runtime + '/include', out + '/runtime/include');
  for (const rel of cross ? roots : ['lib', 'runtime'])
    if (fs.existsSync(runtime + '/' + rel)) copyTree(runtime + '/' + rel, out + '/' + rel);
  if (cross) {
    const rel = roots[0] + '/libcangjie-ast-support.a';
    copyTree(sdk + '/' + rel, out + '/' + rel);
  }
  installStd(install, out, tuple);
  if (cross || options.stage === 'final-stdlib') {
    // A cross compiler runs on the host. Its target modules come from --runtime.
    overlaySelfhostRuntime(cross || darwinSdk || winCrossSdk ? runtime : sdk, out, tuple, { includeModules: true });
  } else if (hasSelfhostRuntime(runtime, tuple)) {
    copyRuntimeModules(runtime, path.join(out, 'modules', tuple), tuple);
  }
}
if (main(import.meta.url)) await buildStd(parseCliArgs());
