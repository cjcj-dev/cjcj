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
  rmrf,
  run,
  runCapture,
  sha256File,
  withDarwinWorkSdk,
} from './common.mjs';
import { compilerHeap, jobs, parallelCompilerBudget } from './lib/budget.mjs';
import { cleanSdkEnvironment, pathEnvironment, resolveHostPython } from './lib/environment.mjs';
import {
  checkDarwinX64,
  crossTuples,
  darwinX64OnArm,
  homebrewPrefix,
  sdkPlatform,
  winX64OnLinux,
} from './lib/platforms.mjs';
import { requireCompilerInclude } from './lib/sdk-install.mjs';
import { stageWindowsMingwLib } from './compiler/windows.mjs';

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

export function wasmStdInputs({ stdlibSource, boundscheckSource, clang, llvmAr }) {
  for (const [flag, value] of Object.entries({
    '--stdlib-source': stdlibSource,
    '--boundscheck-source': boundscheckSource,
    '--clang': clang,
    '--llvm-ar': llvmAr,
  })) {
    if (!value) throw new Error(`source std production requires ${flag}`);
  }
  const core = path.resolve(stdlibSource, 'libs/std/core');
  const native = path.join(core, 'native');
  const bounds = path.resolve(boundscheckSource);
  clang = path.resolve(clang);
  llvmAr = path.resolve(llvmAr);
  for (const tool of [clang, llvmAr]) {
    if (!fs.statSync(tool).isFile()) throw new Error(`expected executable file: ${tool}`);
    fs.accessSync(tool, fs.constants.X_OK);
  }
  const nativeSources = cSources(native);
  const boundsSources = cSources(path.join(bounds, 'src'));
  if (
    !nativeSources.includes('typetemplate.c') ||
    !boundsSources.length ||
    !fs.statSync(path.join(bounds, 'include')).isDirectory()
  ) {
    throw new Error('expected std.core native sources and boundscheck src/*.c and include/');
  }
  // Native CMake renames the type info/template exports on the object. Wasm objcopy cannot
  // rename these symbols, so use the same recipe on Clang's IR before it becomes an object.
  const cmake = fs.readFileSync(path.join(native, 'CMakeLists.txt'), 'utf8');
  const renames = new Map(
    Array.from(
      cmake.matchAll(/--redefine-sym\s+\$\{SYM_PREFIX\}(\w+)=\$\{SYM_PREFIX\}([\w.]+)/g),
      ([, from, to]) => [from, to],
    ),
  );
  if (!renames.size)
    throw new Error(`missing typetemplate symbol renames in ${native}/CMakeLists.txt`);
  return {
    stdlibSource: path.resolve(stdlibSource),
    core,
    native,
    bounds,
    clang,
    llvmAr,
    nativeSources,
    boundsSources,
    renames,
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
  const { core, native, bounds, clang, llvmAr, nativeSources, boundsSources, renames } = inputs;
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
  const irFile = path.join(work, 'typetemplate.ll');
  compile([
    ...wasi,
    `-I${path.join(sdk, 'include')}`,
    `-I${native}`,
    '-S',
    '-emit-llvm',
    path.join(native, 'typetemplate.c'),
    '-o',
    irFile,
  ]);
  const ir = fs.readFileSync(irFile, 'utf8');
  const seen = new Set();
  fs.writeFileSync(
    irFile,
    ir.replace(/@([\w.$-]+)/g, (symbol, name) => {
      if (!renames.has(name)) return symbol;
      seen.add(name);
      return `@"${renames.get(name)}"`;
    }),
  );
  const missing = [...renames.keys()].filter((name) => !seen.has(name));
  if (missing.length)
    throw new Error(
      `typetemplate IR lacks symbols from native rename recipe: ${missing.join(', ')}`,
    );
  compile([target, '-O2', '-c', irFile, '-o', 'typetemplate.o']);
  const objects = ['typetemplate.o'];
  const boundsInclude = `-I${path.join(bounds, 'include')}`;
  for (const name of nativeSources.filter((name) => name !== 'typetemplate.c')) {
    const obj = path.basename(name, '.c') + '.o';
    compile([...wasi, `-I${native}`, boundsInclude, '-c', path.join(native, name), '-o', obj]);
    objects.push(obj);
  }
  for (const name of boundsSources) {
    const obj = 'bc_' + path.basename(name, '.c') + '.o';
    compile([...wasi, boundsInclude, '-c', path.join(bounds, 'src', name), '-o', obj]);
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
// cross-compiles them (see stdlib/libs/std/CMakeLists.txt). They stay host-only.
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
  boundscheckSource,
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
  const bounds = path.resolve(boundscheckSource);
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
      const inputs = wasmStdInputs({ stdlibSource, boundscheckSource, clang, llvmAr });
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
        const incs = [
          `-I${nativeDir}`,
          `-I${path.join(bounds, 'include')}`,
          `-I${path.join(sdk, 'include')}`,
        ];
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

const wasiRunner =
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
// Compiler toolchain basename and runtime/stdlib/build.py TARGET_DICTIONARY value.
const crossAstTargets = {
  'android-aarch64': ['android_aarch64', 'aarch64-linux-android23'],
  'ohos-aarch64': ['ohos_aarch64_clang', 'aarch64-linux-ohos'],
  'ohos-x86_64': ['ohos_x86_64_clang', 'x86_64-linux-ohos'],
  'ios-aarch64': ['ios_arm64', 'arm64-apple-ios11'],
  'ios-simulator-aarch64': ['ios_simulator_arm64', 'arm64-apple-ios11-simulator'],
  'ios-simulator-x86_64': ['ios_simulator_x86_64', 'x86_64-apple-ios11-simulator'],
};
function crossToolchain(cross, env) {
  const [name, triple] = crossAstTargets[cross];
  let tool;
  let sysroot;
  let ar;
  let ranlib;
  const defs = {};
  const libs = [];
  if (cross.startsWith('ios-')) {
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
    if (cross.startsWith('ios-')) libs.push(resource + '/lib/darwin');
    else libs.push(resource + '/lib/' + triple, path.dirname(tool) + '/lib/' + triple);
  }
  Object.assign(defs, {
    CANGJIE_TARGET_TOOLCHAIN: tool,
    CANGJIE_TARGET_SYSROOT: sysroot,
    CMAKE_C_COMPILER: tool + '/clang',
    CMAKE_CXX_COMPILER: tool + '/clang++',
    CMAKE_AR: ar ?? tool + '/llvm-ar',
    CMAKE_RANLIB: ranlib ?? tool + '/llvm-ranlib',
  });
  return { name, triple, tool, sysroot, defs, libs };
}
function crossAst(src, { name, sysroot, defs }, out, jobCount) {
  const env = pathEnvironment();
  // The ExternalProject also builds a flatc that must run on the host.
  delete env.CMAKE_TOOLCHAIN_FILE;
  delete env.SDKROOT;
  const source = src + '/compiler';
  const build = out + '.build';
  const flat = source + '/third_party/flatbuffers';
  copySource(src + '/bounds', source + '/third_party/boundscheck');
  copySource(src + '/flatbuffers', flat);
  let toolchain = source + '/cmake/' + name + '_toolchain.cmake';
  if (name.startsWith('ios_')) {
    // The pinned toolchains set both paths to SDK 17.5, overriding cache arguments.
    const wrapper = out + '-toolchain.cmake';
    fs.writeFileSync(
      wrapper,
      `include([[${toolchain}]])\nset(CMAKE_IOS_SDK_ROOT [[${sysroot}]])\nset(CMAKE_OSX_SYSROOT [[${sysroot}]])\n`,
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
  cmake(
    '--build',
    build,
    '--target',
    'cangjie-ast-support',
    'boundscheck',
    'boundscheck-static',
    '--parallel',
    jobCount,
  );
  // Only src installs the AST archive. The OHOS top-level install also requires external-deps-ohos.
  cmake('--install', build + '/src');
}
function installStd(install, out, tuple) {
  const lib = 'lib/' + tuple;
  const rt = 'runtime/' + lib;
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
      return !(
        [lib, rt].includes(path.posix.dirname(rel)) &&
        path.posix.basename(rel).startsWith('libboundscheck.')
      );
    },
  });
  if (['linux_x86_64_cjnative', 'linux_aarch64_cjnative'].includes(tuple)) {
    const link = path.join(out, lib, 'libboundscheck.so');
    fs.accessSync(path.join(out, rt, 'libboundscheck.so'));
    rmrf(link);
    fs.symlinkSync('../../' + rt + '/libboundscheck.so', link);
  }
}
async function buildStd(options) {
  const platform = sdkPlatform(options.platform);
  if (
    options.stage === 'stage3-std' &&
    !options.cross &&
    (darwinX64OnArm(platform) || (winX64OnLinux(platform) && Boolean(options.native)))
  )
    return withDarwinWorkSdk(
      path.resolve(options.sdk),
      path.resolve(options.out) + '.stage2-',
      (sdk) => buildStdPass(options, sdk),
    );
  return buildStdPass(options);
}
export function stdlibBuildType(stage, cross) {
  return cross || stage === 'stage3-std' ? 'release' : 'relwithdebinfo';
}
export function stdlibBuildFlags(stage, cross) {
  const flags = [];
  if (cross?.startsWith('ohos-')) flags.push('--build-args=--cfg=arkts_interop=on');
  if (!cross && (stage === 'std-bootstrap' || stage === 'stage1-std')) {
    flags.push('--stdlib-debug-info', 'off', '--stdlib-build-lto-bc', 'off');
  }
  flags.push('--build-args=--warn-off=deprecated');
  return flags;
}
export function stdlibDisposableOptimization(stage, cross) {
  return !cross && (stage === 'std-bootstrap' || stage === 'stage1-std') ? '-O1' : null;
}
const ADD_CANGJIE_SOURCE_OPT_LINE =
  /^([ \t]*list\(APPEND COMPILE_CMD "\$<IF:\$<CONFIG:MinSizeRel>,-Os,)-O2(>"\)\r?)$/m;
export function patchStdlibOptLevel(text, optLevel) {
  if (!optLevel) return text;
  return text.replace(ADD_CANGJIE_SOURCE_OPT_LINE, `$1${optLevel}$2`);
}
function withDisposableStdlibOpt(stdlib, optLevel, fn) {
  if (!optLevel) return fn();
  const cmakeFile = path.join(stdlib, 'cmake/modules/AddCangjieSource.cmake');
  if (!fs.existsSync(cmakeFile)) return fn();
  const before = fs.readFileSync(cmakeFile);
  const beforeText = before.toString('utf8');
  const afterText = patchStdlibOptLevel(beforeText, optLevel);
  if (afterText !== beforeText) fs.writeFileSync(cmakeFile, afterText);
  try {
    return fn();
  } finally {
    fs.writeFileSync(cmakeFile, before);
  }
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
    ...(!cross && os === 'linux' && stage === 'stage3-std' ? [modules + 'libstd.core.bc'] : []),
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
  // stdlib/libs/std/core/native/CMakeLists.txt:61 expands $ENV{CANGJIE_HOME} unquoted in CMake.
  if (hostPlatform.os === 'win32' && env.CANGJIE_HOME)
    env.CANGJIE_HOME = stdlibCmakePath(env.CANGJIE_HOME, hostPlatform.os);
  if (cjHeapSize !== undefined) env.cjHeapSize = cjHeapSize;
  if (buildJobs !== undefined) env.CANGJIE_BUILD_JOBS = buildJobs;
  return env;
}
export function stdlibNativeTargetArgs({ os, stdlib, snap }) {
  const norm = (value) => stdlibCmakePath(value, os);
  return [
    // stdlib/build.py:598-607 searches PATH for clang/clang++ unless --target-toolchain is set;
    // select Apple /usr/bin rather than the SDK's LLVM 15 clang++ on native Darwin.
    ...(os === 'darwin' ? ['--target-toolchain', '/usr/bin'] : []),
    '--target-lib=' + norm(stdlib + '/build/build/lib'),
    '--target-lib=' + norm(snap),
  ];
}
const FLATC_CMAKE_LINE = 'set(FLATC_EXECUTABLE ${FLATBUFFERS_TOOLCHAIN_DIR}/bin/flatc)';
const FLATC_CMAKE_PATCHED =
  'set(FLATC_EXECUTABLE ${FLATBUFFERS_TOOLCHAIN_DIR}/bin/flatc${CMAKE_EXECUTABLE_SUFFIX})';
const BOUNDSCHECK_COMPILER_PATCHES = [
  {
    variable: 'CMAKE_C_COMPILER',
    guard: /^[ \t]*if\s*\(\s*NOT\s+CMAKE_C_COMPILER\s*\)/m,
    line: /^([ \t]*)set\(CMAKE_C_COMPILER x86_64-w64-mingw32-gcc\)(?=\r?$)/m,
    statement: 'set(CMAKE_C_COMPILER x86_64-w64-mingw32-gcc)',
  },
  {
    variable: 'CMAKE_CXX_COMPILER',
    guard: /^[ \t]*if\s*\(\s*NOT\s+CMAKE_CXX_COMPILER\s*\)/m,
    line: /^([ \t]*)set\(CMAKE_CXX_COMPILER x86_64-w64-mingw32-g\+\+\)(?=\r?$)/m,
    statement: 'set(CMAKE_CXX_COMPILER x86_64-w64-mingw32-g++)',
  },
];
const MINGW_WARNINGS_LINE =
  /^([ \t]*)set\(WARNINGS_SETTINGS "-w -Wdate-time -Wno-int-conversion"\)(?=\r?$)/m;
const MINGW_WARNINGS_PATCHED =
  'set(WARNINGS_SETTINGS "-w -Wdate-time -Wno-int-conversion -Wno-incompatible-pointer-types -Wno-implicit-function-declaration -Wno-implicit-int -Wno-incompatible-function-pointer-types -Wno-return-type")';
const STDFFI_MINGW_BLOCK =
  /^([ \t]*if\s*\(\s*MINGW\s*\)[ \t]*\r?\n)((?:(?![ \t]*(?:else|elseif|endif)\b).*\r?\n)*?)([ \t]*(?:else|elseif|endif)\s*\()/gm;
const STDFFI_WS2_LINE = /^([ \t]*)target_link_libraries\(\$\{libname\} ws2_32\)(?=\r?$)/m;
const STDFFI_PTHREAD_LINE = /^[ \t]*target_link_libraries\(\$\{libname\} pthread\)(?=\r?$)/m;
const SHARED_LIB_BUILTINS_LINE =
  /^([ \t]*)list\(APPEND flags_to_compile "-lclang_rt-builtins"\)(?=\r?$)/m;
const SHARED_LIB_PTHREAD_LINE =
  /^[ \t]*list\(\s*APPEND\s+flags_to_compile\b[^#\r\n]*[\s"]-lpthread(?=["\s)])/m;
const STDCPP_DARWIN_BLOCK =
  /^(([ \t]*)if\s*\(\s*DARWIN\s*\)[ \t]*\r?\n)((?:(?![ \t]*(?:if|endif)\s*\().*\r?\n)*?)([ \t]*endif\s*\(\s*\)(?=[ \t]*\r?$))/gm;
const STDCPP_SET_LINE = /^([ \t]*)set\(\s*STDCPP_FLAG\b/m;
const STDCPP_ELSE_LINE = /^[ \t]*else\s*\(/m;
const STDCPP_MINGW_GUARD =
  /^[ \t]*(?:else)?if\s*\([^#\r\n]*(?<!\bNOT[ \t]+)\bMINGW\b[^#\r\n]*\)[ \t]*\r?\n(?:(?![ \t]*(?:else|elseif|endif)\b).*\r?\n)*?[ \t]*set\(\s*STDCPP_FLAG\b/m;
const STDCPP_MINGW_ELSEIF = /^[ \t]*elseif\s*\([^#\r\n]*(?<!\bNOT[ \t]+)\bMINGW\b/m;
const SHARED_LIB_WIN32_ENV_BLOCK =
  /^([ \t]*)if\s*\(\s*WIN32\s*\)[ \t]*(\r?\n[ \t]*list\(APPEND set_env_path "LIBRARY_PATH=\$\{CMAKE_BINARY_DIR\}\/lib\/;\$\{ENV_LIBRARY_PATH\}"\))/m;
const SKIP_FIND_OPENSSL_LINE =
  /^([ \t]*)option\(\s*CANGJIE_SKIP_FIND_OPENSSL\s+("[^"]*")\s+OFF\s*\)(?=\r?$)/m;
export function patchWindowsStdlibCmake(stdlib, os, { hostWin = true } = {}) {
  if (os !== 'win32') return false;
  let changed = false;
  // cangjie-runtime@cd3f2c0ced stdlib/CMakeLists.txt:157,251 unconditionally runs
  // PrepareOpenSSL (requiring Windows OpenSSL 3 .dll.a) unless CANGJIE_SKIP_FIND_OPENSSL
  // is ON, even though stdlib/libs/ never references OPENSSL_* link options.
  const rootCmakeFile = path.join(stdlib, 'CMakeLists.txt');
  if (!hostWin && fs.existsSync(rootCmakeFile)) {
    const before = fs.readFileSync(rootCmakeFile, 'utf8');
    const next = before.replace(
      SKIP_FIND_OPENSSL_LINE,
      '$1option(CANGJIE_SKIP_FIND_OPENSSL $2 ON)',
    );
    if (next !== before) {
      fs.writeFileSync(rootCmakeFile, next);
      changed = true;
    }
  }
  // cangjie-runtime@de3d249886 stdlib/libs/std/ast/native/CMakeLists.txt:12-16 checks
  // NOT EXISTS ${FLATBUFFERS_TOOLCHAIN_DIR}/bin/flatc without ${CMAKE_EXECUTABLE_SUFFIX}.
  // Only append ${CMAKE_EXECUTABLE_SUFFIX} on Windows hosts; on Linux cross-builds
  // the host flatc binary has no .exe suffix while CMAKE_EXECUTABLE_SUFFIX is ".exe".
  const astFile = path.join(stdlib, 'libs/std/ast/native/CMakeLists.txt');
  if (hostWin && fs.existsSync(astFile)) {
    const before = fs.readFileSync(astFile, 'utf8');
    if (!before.includes(FLATC_CMAKE_PATCHED) && before.includes(FLATC_CMAKE_LINE)) {
      fs.writeFileSync(astFile, before.replace(FLATC_CMAKE_LINE, FLATC_CMAKE_PATCHED));
      changed = true;
    }
  }
  // cangjie-runtime@de3d249886 stdlib/cmake/modules/BoundsCheck.cmake:22-24 unconditionally
  // overwrites CMAKE_C_COMPILER / CMAKE_CXX_COMPILER with bare x86_64-w64-mingw32-gcc/g++,
  // causing Ninja on Windows to resolve gcc from ninja.exe's directory instead of the resolved toolchain.
  const boundsFile = path.join(stdlib, 'cmake/modules/BoundsCheck.cmake');
  if (fs.existsSync(boundsFile)) {
    const before = fs.readFileSync(boundsFile, 'utf8');
    const eol = before.includes('\r\n') ? '\r\n' : '\n';
    let next = before;
    for (const { variable, guard, line, statement } of BOUNDSCHECK_COMPILER_PATCHES) {
      if (guard.test(next) || !line.test(next)) continue;
      next = next.replace(
        line,
        (_, indent) =>
          `${indent}if(NOT ${variable})${eol}${indent}    ${statement}${eol}${indent}endif()`,
      );
    }
    if (next !== before) {
      fs.writeFileSync(boundsFile, next);
      changed = true;
    }
  }
  // cangjie-runtime@de3d249886 stdlib/cmake/mingw_x86_64_toolchain.cmake:32 only suppresses
  // -Wint-conversion, missing Clang 16-23 C99/C11 default-error checks (overriding -w) that break
  // stdlib/libs/std/core/native/console_read.c:145,179 (-Wincompatible-pointer-types),
  // stdlib/libs/std/process/native/process_ffi_win.c:61,278 (-Wimplicit-function-declaration,
  // -Wimplicit-int), and stdlib/libs/std/fs/native/file_system_win.c:102.
  const mingwToolchainFile = path.join(stdlib, 'cmake/mingw_x86_64_toolchain.cmake');
  if (fs.existsSync(mingwToolchainFile)) {
    const before = fs.readFileSync(mingwToolchainFile, 'utf8');
    if (!before.includes(MINGW_WARNINGS_PATCHED) && MINGW_WARNINGS_LINE.test(before)) {
      const next = before.replace(
        MINGW_WARNINGS_LINE,
        (_, indent) => `${indent}${MINGW_WARNINGS_PATCHED}`,
      );
      if (next !== before) {
        fs.writeFileSync(mingwToolchainFile, next);
        changed = true;
      }
    }
  }
  // cangjie-runtime@de3d249886 stdlib/libs/CMakeLists.txt:132-135 links crypt32 and ws2_32 for
  // stdFFI under MINGW but omits pthread (whereas stdlib/libs/cmake/AddCJNATIVELibrary.cmake:610
  // passes -lpthread for other targets), leaving clock_gettime64 and pthread_mutex_{lock,unlock}
  // unresolved when linking libstdFFI.dll with Clang/winpthreads.
  const libsCmakeFile = path.join(stdlib, 'libs/CMakeLists.txt');
  if (fs.existsSync(libsCmakeFile)) {
    const before = fs.readFileSync(libsCmakeFile, 'utf8');
    const eol = before.includes('\r\n') ? '\r\n' : '\n';
    const next = before.replace(STDFFI_MINGW_BLOCK, (block, open, body, close) => {
      if (STDFFI_PTHREAD_LINE.test(body) || !STDFFI_WS2_LINE.test(body)) return block;
      const patchedBody = body.replace(
        STDFFI_WS2_LINE,
        (line, indent) => `${line}${eol}${indent}target_link_libraries(\${libname} pthread)`,
      );
      return `${open}${patchedBody}${close}`;
    });
    if (next !== before) {
      fs.writeFileSync(libsCmakeFile, next);
      changed = true;
    }
  }
  // cangjie-runtime@de3d249886 stdlib/libs/cmake/MakeCJNATIVEStdSharedLib.cmake:200-202 links
  // Windows stdlib DLLs with -lclang_rt-builtins and -Wl,--no-undefined without -lpthread,
  // leaving clock_gettime64 (from random.c/time.c via pthread_time.h:102) and pthread_* unresolved
  // under llvm-mingw's winpthreads.
  const sharedLibCmakeFile = path.join(stdlib, 'libs/cmake/MakeCJNATIVEStdSharedLib.cmake');
  if (fs.existsSync(sharedLibCmakeFile)) {
    const before = fs.readFileSync(sharedLibCmakeFile, 'utf8');
    const eol = before.includes('\r\n') ? '\r\n' : '\n';
    let next = before.replace(STDFFI_MINGW_BLOCK, (block, open, body, close) => {
      if (SHARED_LIB_PTHREAD_LINE.test(body) || !SHARED_LIB_BUILTINS_LINE.test(body)) return block;
      const patchedBody = body.replace(
        SHARED_LIB_BUILTINS_LINE,
        (line, indent) => `${line}${eol}${indent}list(APPEND flags_to_compile "-lpthread")`,
      );
      return `${open}${patchedBody}${close}`;
    });
    // MakeCJNATIVEStdSharedLib.cmake:338 checks WIN32 (target OS) instead of
    // CMAKE_HOST_WIN32 when selecting ';' vs ':' for LIBRARY_PATH, breaking Linux->Windows cross builds.
    next = next.replace(SHARED_LIB_WIN32_ENV_BLOCK, '$1if(CMAKE_HOST_WIN32)$2');
    if (next !== before) {
      fs.writeFileSync(sharedLibCmakeFile, next);
      changed = true;
    }
  }
  // cangjie-runtime@de3d249886 stdlib/libs/cmake/AddCJNATIVELibrary.cmake:568-573 defaults
  // STDCPP_FLAG to -lstdc++ on MINGW, but llvm-mingw Clang compiles std-ast against libc++ and
  // libunwind and does not ship libstdc++.
  const addLibCmakeFile = path.join(stdlib, 'libs/cmake/AddCJNATIVELibrary.cmake');
  if (fs.existsSync(addLibCmakeFile)) {
    const before = fs.readFileSync(addLibCmakeFile, 'utf8');
    if (!STDCPP_MINGW_GUARD.test(before)) {
      const eol = before.includes('\r\n') ? '\r\n' : '\n';
      const next = before.replace(STDCPP_DARWIN_BLOCK, (block, open, ifIndent, body, close) => {
        const setMatch = STDCPP_SET_LINE.exec(body);
        if (!setMatch || STDCPP_ELSE_LINE.test(body) || STDCPP_MINGW_ELSEIF.test(body))
          return block;
        const bodyIndent = setMatch[1];
        return `${open}${body}${ifIndent}elseif(MINGW AND CMAKE_CXX_COMPILER_ID STREQUAL "Clang")${eol}${bodyIndent}set(STDCPP_FLAG -lc++ -lunwind)${eol}${close}`;
      });
      if (next !== before) {
        fs.writeFileSync(addLibCmakeFile, next);
        changed = true;
      }
    }
  }
  return changed;
}
async function buildStdPass(options, crossSdk) {
  const src = path.resolve(options.sources);
  const stdlib = src + '/runtime/stdlib';
  const out = path.resolve(options.out);
  const parent = path.resolve(options.sdk);
  const cross = options.cross;
  const platform = sdkPlatform(options.platform);
  const tuple = cross ? crossTuples[cross] : platform.tuple;
  const darwinSdk = crossSdk && darwinX64OnArm(platform) ? crossSdk : null;
  const winCrossSdk = crossSdk && winX64OnLinux(platform) ? crossSdk : null;
  const wasm = cross === 'wasm32-wasi' || cross === 'wasm32-js';
  if (
    !tuple ||
    (cross && !wasm && !Object.hasOwn(crossAstTargets, cross)) ||
    (!cross && !['std-bootstrap', 'stage1-std', 'stage3-std'].includes(options.stage))
  )
    throw Error('unknown std stage or target');
  const { jobs: jobCount, cjHeapSize } = parallelCompilerBudget(
    jobs,
    process.env,
    undefined,
    options.jobs,
  );
  const runtime = path.resolve(options.runtime || options.native);
  const work = out + '.work';
  const sdk = crossSdk || (cross ? work + '/sdk' : parent);
  if (fs.existsSync(out) && fs.readdirSync(out).length)
    throw Error('std output must be empty: ' + out);
  const include =
    crossSdk || (cross ? !wasm : options.include !== undefined)
      ? requireCompilerInclude(options.include)
      : undefined;
  const py = await resolveHostPython(parent);
  ensureDir(work);
  for (const [from, to] of [
    ['bounds', 'boundscheck-v1.1.16'],
    ['pcre2', 'pcre2'],
  ])
    copySource(src + '/' + from, stdlib + '/third_party/' + to);
  const roots = ['lib/' + tuple, 'runtime/lib/' + tuple];
  const runtimeFirst = ['runtime/lib/' + tuple, 'lib/' + tuple];
  let hostKey = platform.key;
  if (darwinSdk) hostKey = 'darwin-arm64';
  else if (winCrossSdk) hostKey = 'linux-x64';
  const env = stdlibBuildEnvironment(sdk, hostKey, { cjHeapSize, jobs: jobCount });
  const mingw = process.env.CJCJ_WINDOWS_TOOLCHAIN || process.env.MINGW_PATH;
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
      if (!mingw)
        throw Error(
          'CJCJ_WINDOWS_TOOLCHAIN or MINGW_PATH is required for Linux->Windows stage3-std cross-build',
        );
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
    run(bin + '/llvm-ar', ['s', sdk + '/' + rt]);
    const threaded = fs.existsSync(runtime + '/install-ON/' + rt);
    const cmakeGuest =
      fs.existsSync(stdlib + '/cmake/wasm32_toolchain.cmake') || cross === 'wasm32-js';
    const inputs = [];
    const outputs = [SYSROOT_DIR];
    for (const prefix of threaded ? ['', 'install-ON/'] : ['']) {
      const install = path.join(sdk, prefix);
      if (prefix) copyTree(runtime + '/' + prefix + rt, install + '/' + rt);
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
          boundscheckSource: src + '/bounds',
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
  const buildType = stdlibBuildType(options.stage, cross);
  const install = fs.mkdtempSync(work + '/install-');
  const buildArgs = ['build', '-t', buildType, '--jobs', jobCount];
  // build.py cleans the CMake trees and copies the environment into configure.
  // This also initializes launchers in nested CMake builds such as pcre2.
  const buildPy = (...args) => run(py, ['-I', 'build.py', ...args], { cwd: stdlib, env });
  // Each pass consumes a different compiler/stdlib combination. An old Ninja
  // graph embeds the previous SDK paths even when the target tuple is unchanged.
  buildPy('clean');
  patchWindowsStdlibCmake(stdlib, platform.os, { hostWin: !winCrossSdk });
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
    if (darwinSdk) {
      delete env.CMAKE_TOOLCHAIN_FILE;
      const build = stdlib + '/build/build-libs-x86_64-apple-darwin';
      const modules = build + '/modules/' + tuple;
      ensureDir(modules);
      ensureDir(sdk + '/modules');
      rmrf(sdk + '/modules/' + tuple);
      fs.symlinkSync(modules, sdk + '/modules/' + tuple, 'dir');
      buildArgs.push(
        ...darwinStdTargetArgs(env),
        '--target-lib=' + build + '/lib',
        '--target-lib=' + homebrewPrefix() + '/opt/openssl@3/lib',
        ...runtimeFirst.map((rel) => '--target-lib=' + sdk + '/' + rel),
      );
    } else if (winCrossSdk) {
      delete env.CMAKE_TOOLCHAIN_FILE;
      const build = stdlib + '/build/build-libs-x86_64-w64-mingw32';
      const modules = build + '/modules/' + tuple;
      ensureDir(modules);
      ensureDir(sdk + '/modules');
      rmrf(sdk + '/modules/' + tuple);
      fs.symlinkSync(modules, sdk + '/modules/' + tuple, 'dir');
      buildArgs.push(
        '--target',
        'windows-x86_64',
        '--target-toolchain',
        path.join(mingw, 'bin'),
        '--target-sysroot',
        mingw,
        '--target-lib=' + build + '/lib',
        ...runtimeFirst.map((rel) => '--target-lib=' + sdk + '/' + rel),
      );
    } else {
      const snap = work + '/runtime-input';
      const arch = platform.arch === 'arm64' ? 'aarch64' : 'x86_64';
      for (const rel of roots)
        copyTree(
          runtime + '/' + rel,
          snap +
            '/common/' +
            (platform.os === 'win32' ? 'windows' : platform.os) +
            '_' +
            buildType +
            '_' +
            arch +
            '/' +
            rel,
        );
      buildArgs.push(...stdlibNativeTargetArgs({ os: platform.os, stdlib, snap }));
    }
    if (options['local-mode-api']) buildArgs.push('--local_mode_api');
  } else {
    delete env.CMAKE_TOOLCHAIN_FILE;
    const target = crossToolchain(cross, env);
    const ast = work + '/ast';
    crossAst(src, target, ast, jobCount);
    const rel = roots[0] + '/libcangjie-ast-support.a';
    copyTree(ast + '/' + rel, sdk + '/' + rel);
    const modules = stdlib + '/build/build-libs-' + target.triple + '/modules/' + tuple;
    ensureDir(modules);
    ensureDir(sdk + '/modules');
    const link = sdk + '/modules/' + tuple;
    rmrf(link);
    fs.symlinkSync(modules, link, 'dir');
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
  withDisposableStdlibOpt(stdlib, stdlibDisposableOptimization(options.stage, cross), () => {
    buildPy(...buildArgs);
    buildPy('install', '--prefix', install);
  });
  const required = requiredStdOutputs({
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
    for (const rel of dylibs) checkDarwinX64(install + '/' + rel, { thin: true });
    copyTree(sdk + '/' + roots[0], out + '/' + roots[0]);
  } else if (winCrossSdk) {
    for (const name of ['unittest.testmacro', 'unittest.mock.mockmacro', 'deriving']) {
      required.push('modules/' + tuple + '/std/std.' + name + '.cjo');
      required.push('runtime/lib/' + tuple + '/libcangjie-std-' + name + '.dll');
    }
    copyTree(sdk + '/' + roots[0], out + '/' + roots[0]);
  }
  for (const rel of required) fs.accessSync(install + '/' + rel);
  // Only the bootstrap pass needs the previous SDK's public modules.
  if (options.stage === 'std-bootstrap' && !cross) copyTree(parent, out);
  for (const rel of cross ? roots : ['lib', 'runtime'])
    if (fs.existsSync(runtime + '/' + rel)) copyTree(runtime + '/' + rel, out + '/' + rel);
  if (!cross && fs.existsSync(runtime + '/include'))
    copyTree(runtime + '/include', out + '/runtime/include');
  if (cross) {
    const rel = roots[0] + '/libcangjie-ast-support.a';
    copyTree(sdk + '/' + rel, out + '/' + rel);
  }
  installStd(install, out, tuple);
}
if (main(import.meta.url)) await buildStd(parseCliArgs());
