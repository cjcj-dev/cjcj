#!/usr/bin/env node
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import sync from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { ensureDir, main, parseCliArgs, repo, rmrf, run, runCapture } from './common.mjs';
import { CI_TEST_SHARDS, CI_TEST_WORKER_LIMIT } from './ci/config.mjs';
import { jobs } from './lib/budget.mjs';
import { verifyLinuxElfGlibcCeiling } from './lib/elf-glibc.mjs';
import { verifyX64SdkFloat16Abi } from './lib/sdk-install.mjs';
import { cleanSdkEnvironment, pathEnvironment, resolveHostPython } from './lib/environment.mjs';
import { sdkPlatform } from './lib/platforms.mjs';
import { assertDarwinEntitlement, missingCrossOverlay } from './package/layout.mjs';
import {
  consumeInstalledLspMacro,
  consumeWindowsLint,
  consumeWindowsProfiler,
  macroInstall,
  precompiledStdxMacros,
  verifyInstalledJava,
  verifyInstalledRegex,
} from './sdk-checks/packages.mjs';
import {
  RELOCATED_COMPILER_PACKAGES,
  RELOCATED_HEAVY_PACKAGES,
  relocatedCompileBudget,
  runCollected,
  runCompilePool,
  sharedCompilerEnv,
} from './sdk-checks/compile-pool.mjs';
import {
  verifyInstalledTools,
  verifyWasiComponent,
  verifyWasiHello,
  verifyWasmJsHello,
  verifyWasmJsMatrix,
  verifyWasmStdx,
  wasiStdxDir,
} from './sdk-checks/tools.mjs';

const smokeSources = {
  '01_hello.cj': 'main(): Int64 {\n    println("hello from cjcj")\n    return 0\n}',
  '02_generics.cj':
    'class Box<T> {\n    let v: T\n    init(x: T) { v = x }\n    func get(): T { v }\n}\n\nfunc firstOf<T>(xs: Array<T>): T { xs[0] }\n\nmain(): Int64 {\n    let b = Box<Int64>(42)\n    let s = Box<String>("hi")\n    println("${b.get()} ${s.get()} ${firstOf<Int64>([7, 8, 9])}")\n    return 0\n}',
  '03_closures.cj':
    'func adder(n: Int64): (Int64) -> Int64 { { x => x + n } }\n\nmain(): Int64 {\n    let add5 = adder(5)\n    var acc = 0\n    let nums = [1, 2, 3, 4]\n    for (x in nums) { acc += add5(x) }\n    println(acc)\n    return 0\n}',
  '04_iface_enum.cj': sync.readFileSync(
    path.join(repo, 'tests/bchir_constant/ordinary/04_iface_enum.cj'), 'utf8',
  ),
  '05_ffi.cj':
    'foreign func abs(i: Int32): Int32\n\nmain(): Int64 {\n    unsafe { println(abs(-7)) }\n    return 0\n}',
  '06_stack_overflow.cj': sync.readFileSync(
    path.join(repo, 'tests/native_programs/stack_overflow_alignment.cj'), 'utf8',
  ),
  // Verify pure-Cangjie std.ast parsing works in the packaged SDK.
  '07_std_ast.cj':
    'import std.ast.*\n\nmain(): Int64 {\n    let decl = parseDecl(quote(func answer(): Int64 { 42 }))\n    println((decl as FuncDecl).getOrThrow().identifier.value)\n    return 0\n}',
  // Runtime Float16 conversions exercise __trunc{d,s}fhf2 and __extendhf{d,s}f2 in libclang_rt-builtins.a
  // and (with --dy-std) in libcangjie-std-core.so / libcangjie-std-math.so.
  '08_float16_abi.cj':
    'import std.math.*\nimport std.math.numeric.*\n\nfunc f64ToF16(x: Float64): Float16 { Float16(x) }\nfunc f16ToF64(x: Float16): Float64 { Float64(x) }\nfunc f32ToF16(x: Float32): Float16 { Float16(x) }\nfunc f16ToF32(x: Float16): Float32 { Float32(x) }\n\nfunc throwsOnInf(x: Float16): Bool {\n    try {\n        let _ = acos(x)\n        return false\n    } catch (_: IllegalArgumentException) {\n        return true\n    }\n}\n\nmain(): Int64 {\n    let xs = [2048.0, 1.5, -42.25]\n    let d = f16ToF64(f64ToF16(xs[0]))\n    let f = f16ToF32(f32ToF16(Float32(xs[1])))\n    let n = f16ToF64(f64ToF16(xs[2]))\n    let dec = Decimal(0.1234556575f16)\n    let nanOk = asin(Float16.NaN).isNaN()\n    let infOk = throwsOnInf(Float16.Inf) && throwsOnInf(-Float16.Inf)\n    println("${d} ${f} ${n} ${dec} ${nanOk} ${infOk}")\n    if (d == 2048.0 && f == 1.5f32 && n == -42.25 && dec.toString() == "0.12347412109375" && nanOk && infOk) { return 0 } else { return 1 }\n}',
  'macro_demo/app/main.cj':
    'import mymacros.*\n\nmain(): Int64 {\n    @Twice(println("tick"))\n    return 0\n}',
  'macro_demo/mymacros/def.cj':
    'macro package mymacros\n\nimport std.ast.*\n\npublic macro Twice(input: Tokens): Tokens {\n    return quote($input; $input)\n}',
};

function verifyEnvsetup(sdk, platform, work) {
  const realSdk = sync.realpathSync.native(sdk);
  const clean = pathEnvironment({ ...process.env }, platform);
  for (const key of [
    'CANGJIE_HOME',
    'CANGJIE_PATH',
    'LD_LIBRARY_PATH',
    'DYLD_LIBRARY_PATH',
    'DYLD_FALLBACK_LIBRARY_PATH',
  ])
    delete clean[key];
  if (platform.os === 'win32') {
    clean.CJCJ_TEST_SDK = realSdk;
    const bat = path.join(work, 'check-envsetup.bat');
    sync.writeFileSync(
      bat,
      [
        '@echo off',
        'call "%CJCJ_TEST_SDK%\\envsetup.bat" || exit /b 1',
        'if /i not "%CANGJIE_HOME%"=="%CJCJ_TEST_SDK%\\" exit /b 1',
        'cjc.exe --version || exit /b 1',
        'cjpm.exe --version || exit /b 1',
        '',
      ].join('\r\n'),
    );
    run('cmd.exe', ['/d', '/c', bat], { cwd: work, env: clean });
    run(
      'powershell.exe',
      [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-Command',
        [
          "$ErrorActionPreference = 'Stop'",
          ". (Join-Path $env:CJCJ_TEST_SDK 'envsetup.ps1')",
          'if ((Get-Item -LiteralPath $env:CANGJIE_HOME).FullName -ne (Get-Item -LiteralPath $env:CJCJ_TEST_SDK).FullName) { exit 1 }',
          'foreach ($tool in "cjc.exe", "cjpm.exe") { & $tool --version; if ($LASTEXITCODE -ne 0) { exit 1 } }',
        ].join('; '),
      ],
      { cwd: work, env: clean },
    );
  } else {
    const loaderVar = platform.loader;
    const loaderChecks =
      platform.os === 'linux'
        ? `case ":\${${loaderVar}:-}:" in *":$1/runtime/lib/${platform.tuple}:"*) ;; *) echo "missing runtime lib in ${loaderVar}" >&2; exit 1 ;; esac; ` +
          `case ":\${${loaderVar}:-}:" in *":$1/lib/${platform.tuple}:"*) ;; *) echo "missing std lib in ${loaderVar}" >&2; exit 1 ;; esac; ` +
          `case ":\${${loaderVar}:-}:" in *":$1/tools/lib:"*) ;; *) echo "missing tools lib in ${loaderVar}" >&2; exit 1 ;; esac; ` +
          `case ":\${${loaderVar}:-}:" in *":$1/third_party/llvm/lib:"*) echo "unexpected llvm lib in Linux ${loaderVar}" >&2; exit 1 ;; esac; ` +
          `case ":\${${loaderVar}:-}:" in *":$1/third_party/python/lib:"*) echo "unexpected python lib in Linux ${loaderVar}" >&2; exit 1 ;; esac; ` +
          `cjdb --version; ` +
          `if [ -x /usr/lib/llvm-15/bin/clang ]; then /usr/lib/llvm-15/bin/clang --version; fi; `
        : `case ":\${${loaderVar}:-}:" in *":$1/runtime/lib/${platform.tuple}:"*) ;; *) echo "missing runtime lib in ${loaderVar}" >&2; exit 1 ;; esac; ` +
          `case ":\${${loaderVar}:-}:" in *":$1/third_party/llvm/lib:"*) ;; *) echo "missing llvm lib in ${loaderVar}" >&2; exit 1 ;; esac; ` +
          `case ":\${${loaderVar}:-}:" in *":$1/third_party/python/lib:"*) ;; *) echo "missing python lib in ${loaderVar}" >&2; exit 1 ;; esac; `;
    run(
      'bash',
      [
        '-c',
        `set -euo pipefail; source "$1/envsetup.sh"; ` +
          `test "$CANGJIE_HOME" = "$1"; ` +
          loaderChecks +
          `cjc --version; cjpm --version`,
        '_',
        realSdk,
      ],
      { cwd: work, env: clean },
    );
  }
}

async function testCjpm(cjpm, work, platform, opts) {
  ensureDir(work + '/src');
  await fs.writeFile(
    work + '/src/main.cj',
    'package sdk_hello\nmain() { println("Hello, Cangjie") }\n',
  );
  await fs.writeFile(
    work + '/cjpm.toml',
    '[package]\nname="sdk_hello"\nversion="1.0.0"\ncjc-version="1.3.0"\noutput-type="executable"\nsrc-dir="src"\ntarget-dir="target"\n',
  );
  run(cjpm, ['build', '-j', jobs], opts);
  assert.equal(
    runCapture(work + '/target/release/bin/main' + platform.exe, [], opts).trim(),
    'Hello, Cangjie',
  );
}

// `cjpm test --parallel <N>` runs the shard's test classes in N worker processes. The
// count never exceeds the shard's audited testWorkers, CI_TEST_WORKER_LIMIT, or the job
// count, and the flag is left out entirely when that comes to a single worker.
export function testWorkerArgs(testWorkers, jobCount) {
  const workers = Math.min(Number(testWorkers) || 1, CI_TEST_WORKER_LIMIT, Number(jobCount) || 1);
  return workers > 1 ? ['--parallel', String(Math.floor(workers))] : [];
}

// Keep per-commit CJCJ_COMMIT out of the CJC* variables sccache fingerprints;
// sccache/action.yml exports CJPM_CJC_WRAPPER directly for cjpm.
export function packageTestEnvironment(env) {
  env = { ...env };
  delete env.CJCJ_COMMIT;
  return env;
}

export function packageTestCommands(shard, reportRoot, targetDir, { incremental = false, jobCount = jobs } = {}) {
  const name = String(shard ?? 'all').trim() || 'all';
  const common = [
    ...(incremental ? ['--incremental'] : []),
    '-j',
    String(jobCount),
    '--no-color',
    '--report-format=xml',
    '--target-dir',
    targetDir,
  ];
  if (name === 'all') {
    return [
      ['test', '--report-path=' + reportRoot, ...common],
      ['test', '-m', 'packages/compiler_unittest', '--report-path=' + reportRoot + '/compiler_unittest', ...common],
    ];
  }
  const spec = CI_TEST_SHARDS.find((entry) => entry.shard === name);
  if (!spec) {
    throw Error(`unknown --shard '${name}' (expected all, ${CI_TEST_SHARDS.map((s) => s.shard).join(', ')})`);
  }
  const parallel = testWorkerArgs(spec.testWorkers, jobCount);
  if (spec.member) {
    const filter = spec.classes ? ['--filter=' + spec.classes.map((name) => name + '.*').join(',')] : [];
    return [['test', '-m', spec.member, ...filter, '--report-path=' + reportRoot + '/' + spec.shard, ...parallel, ...common]];
  }
  return [['test', '--module', spec.modules.join(' '), '--report-path=' + reportRoot + '/' + spec.shard, ...parallel, ...common]];
}

export function packageCompileOptions(manifest, source = 'cjpm.toml') {
  const fail = (why) => {
    throw new Error(`${source}: [package] compile-option ${why}`);
  };
  let table = '';
  let value;
  for (const [index, raw] of manifest.split(/\r?\n/).entries()) {
    const line = raw.trim();
    if (line === '' || line.startsWith('#')) continue;
    const header = line.match(/^\[(\[?)\s*([A-Za-z0-9_.-]+)\s*\]\1\s*(?:#.*)?$/);
    if (header) {
      table = header[1] ? `[${header[2]}]` : header[2];
      continue;
    }
    if (table === '' && /^package\s*\.\s*compile-option\s*=/.test(line)) {
      fail(`as a dotted key on line ${index + 1} is not supported`);
    }
    if (table !== 'package') continue;
    const entry = line.match(/^(?:compile-option|"compile-option"|'compile-option')\s*=\s*(.*)$/);
    if (!entry) continue;
    if (value !== undefined) fail(`is defined again on line ${index + 1}`);
    value = decodeString(entry[1], (why) => fail(`on line ${index + 1} ${why}`));
  }
  return splitArguments(value ?? '', fail);
}

const BASIC_ESCAPES = { b: '\b', t: '\t', n: '\n', f: '\f', r: '\r', '"': '"', '\\': '\\' };

function decodeString(text, fail) {
  let body;
  let rest;
  if (text.startsWith('"""') || text.startsWith("'''")) {
    fail('is a multi-line string, which is not supported');
  } else if (text.startsWith('"')) {
    const match = text.match(/^"((?:[^"\\]|\\.)*)"(.*)$/);
    if (!match) fail('is an unterminated string');
    body = match[1].replace(
      /\\(?:u([0-9A-Fa-f]{4})|U([0-9A-Fa-f]{8})|(.))/g,
      (all, short, long, single) => {
        if (single !== undefined) {
          if (!Object.hasOwn(BASIC_ESCAPES, single)) fail(`has an invalid escape ${all}`);
          return BASIC_ESCAPES[single];
        }
        const code = parseInt(short ?? long, 16);
        if (code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff))
          fail(`has an invalid escape ${all}`);
        return String.fromCodePoint(code);
      },
    );
    rest = match[2];
  } else if (text.startsWith("'")) {
    const match = text.match(/^'([^']*)'(.*)$/);
    if (!match) fail('is an unterminated string');
    [, body, rest] = match;
  } else {
    fail(`must be a string, found ${JSON.stringify(text)}`);
  }
  if (!/^\s*(?:#.*)?$/.test(rest))
    fail(`has unexpected text after the string: ${JSON.stringify(rest.trim())}`);
  return body;
}

function splitArguments(options, fail) {
  const argument = /\s*(?:"((?:[^"\\]|\\.)*)"|'([^']*)'|([^\s"']+))(?=\s|$)/y;
  const result = [];
  let at = 0;
  while (!/^\s*$/.test(options.slice(at))) {
    argument.lastIndex = at;
    const match = argument.exec(options);
    if (!match) fail(`has unsupported quoting near ${JSON.stringify(options.slice(at).trim())}`);
    if (match[1] !== undefined) {
      try {
        result.push(JSON.parse(`"${match[1]}"`));
      } catch {
        fail(`has an invalid escape in the argument "${match[1]}"`);
      }
    } else {
      result.push(match[2] ?? match[3]);
    }
    at = argument.lastIndex;
  }
  return result;
}

export async function installedLanguage(inputs, sdk, platform, work, env) {
  const root = path.resolve(inputs);
  const runtime = root + '/runtime';
  const unit = runtime + '/tests/gc_unit';
  const bin = sdk + '/bin/cjc';
  const dir = work + '/gc-unit';
  const library = sdk + '/runtime/lib/' + platform.tuple;
  ensureDir(dir);
  // Pure runtime jobs defer only the Cangjie probes to the relocated SDK.
  if (sync.existsSync(path.join(root, 'finalizer_trigger.cj'))) {
    for (const probe of ['phase_entry_major', 'finalizer_trigger']) {
      const exe = path.join(dir, probe);
      run(bin, [path.join(root, probe + '.cj'), '-O0', '--static-std', '-o', exe], { cwd: dir, env });
      const output = runCapture('timeout', ['60s', exe], { cwd: dir, env: { ...env, cjHeapSize: '256MB' } });
      if (probe === 'phase_entry_major') {
        assert.match(output, /^PHASE_ENTRY_MAJOR_OK checksum=49151$/m);
      } else {
        assert.match(output, /^FINALIZER_TRIGGER_DONE allocated=64$/m);
        const ids = Array.from(output.matchAll(/^FINALIZER_CALLED id=(\d+)$/gm), match => Number(match[1]));
        assert.deepEqual(ids.sort((a, b) => a - b), Array.from({ length: 64 }, (_, i) => i));
      }
    }
    return;
  }
  const status = Object.fromEntries(
    (await fs.readFile(runtime + '/CMakebuild/gc-unit.status', 'utf8'))
      .trim()
      .split(/\r?\n/)
      .map((field) => [field.split('=')[0], field.slice(field.indexOf('=') + 1)]),
  );
  assert.equal(status.GATE, 'PASS');
  assert.equal(status.CPP_SUITE, 'PASS');
  assert.equal(status.LANGUAGE_TESTS, 'LANGUAGE_DEFERRED');
  for (const file of [
    bin,
    library + '/libcangjie-runtime.so',
    sdk + '/runtime/include/Cangjie.h',
    sdk + '/lib/' + platform.tuple + '/libcangjie-std-core.a',
    sdk + '/third_party/llvm/bin/llc',
    sdk + '/third_party/llvm/bin/opt',
  ])
    await fs.access(file);
  const opt = {
    env: {
      ...env,
      GC_UNIT_SOURCE_ROOT: root,
      GC_UNIT_OUT: dir,
      CJC: bin,
      CANGJIE_HOME: sdk,
      GC_UNIT_CJC_RUNTIME_LIB_DIR: library,
      GCV2_RUNTIME_LIB_DIR: library,
      GCV2_RUNTIME_OUTPUT_ROOT: sdk + '/runtime',
      GCV2_RUNTIME_BUILD_DIR: runtime + '/CMakebuild',
      SIGNAL_TEST_OUTPUT: dir + '/so-reentry',
    },
  };
  // Use the installed compiler and tuple for the legacy source payloads. The
  // pinned helper expects a producer workspace that is absent after unpacking.
  const scripts = dir + '/payloads';
  await fs.cp(unit, scripts, {
    recursive: true,
    filter: (file) => path.basename(file) !== 'language_toolchain.sh',
  });
  await fs.writeFile(
    scripts + '/language_toolchain.sh',
    [
      'gc_unit_language_admit() {',
      '  test -x "$CJC" && test -f "$GCV2_RUNTIME_LIB_DIR/libcangjie-runtime.so" || return',
      `  export GC_UNIT_LANGUAGE_IDENTITY='{"mode":"installed-sdk"}'`,
      '}',
      'gc_unit_language_environment() { export CJC_BIN="$CJC"; }',
      'gc_unit_language_compile() { local rc=0; "$CJC" "$@" || rc=$?; echo "$rc" >> "$GC_UNIT_OUT/compile.rc"; return "$rc"; }',
    ].join('\n') + '\n',
  );
  run('bash', [scripts + '/run_finalizer_trigger.sh'], opt);
  run('bash', [scripts + '/run_phase_entry_trigger.sh'], opt);
  if (status.SO_REENTRY_BOUNDED_CAN_RUN === '1')
    run('bash', [unit + '/run_so_reentry_bounded.sh'], opt);
  if (status.SEGMENTED_ARRAY_MANAGED_CAN_RUN === '1') {
    await fs.copyFile(runtime + '/CMakebuild/cj_gc_unit', dir + '/cj_gc_unit');
    run('bash', [scripts + '/run_segmented_array_managed.sh', 'both'], opt);
  }
}

async function test(options, work) {
  const sdk = path.resolve(options.sdk);
  const platform = sdkPlatform(options.platform);
  if (['smoke', 'installed'].includes(options.mode)) {
    if (platform.os === 'linux')
      verifyLinuxElfGlibcCeiling(sdk, {
        hostTuple: platform.tuple,
        requireAnchors: ['bin/cjc', 'runtime/lib/' + platform.tuple + '/libcangjie-runtime.so'],
      });
    verifyX64SdkFloat16Abi(sdk, platform);
    assertDarwinEntitlement(sdk, platform);
  }
  const platformName = platform.platform;
  const env = cleanSdkEnvironment(sdk, platform.key);
  if (platform.os === 'win32') env.cjStackSize = '64MB';
  const cjc = path.join(sdk, 'bin/cjc' + platform.exe);
  const cjpm = path.join(sdk, 'tools/bin/cjpm' + platform.exe);
  const opts = { cwd: work, env };
  if (options.profile && (options.profile !== 'ci' || options.mode !== 'smoke' || platform.os !== 'linux'))
    throw Error('--profile ci requires Linux smoke tests');
  if (options.mode === 'smoke') {
    const python = await resolveHostPython(sdk);
    if (options.profile === 'ci') await testCjpm(cjpm, work, platform, opts);
    for (const [file, source] of Object.entries(smokeSources)) {
      const filePath = path.join(work, file);
      ensureDir(path.dirname(filePath));
      await fs.writeFile(filePath, source);
    }
    const expected = [
      'hello from cjcj',
      '42 hi 7',
      '30',
      '12.560000 3',
      '7',
      'SOFE_CAUGHT_OK',
      'answer',
      '2048.000000 1.500000 -42.250000 0.12347412109375 true true',
    ];
    for (const [index, file] of Object.keys(smokeSources)
      .filter((name) => name.startsWith('0'))
      .entries()) {
      const binary = path.join(work, path.basename(file, '.cj') + platform.exe);
      run(cjc, [file, '-o', binary], opts);
      assert.equal(runCapture(binary, [], opts).trim(), expected[index], file);
      console.log('PASS smoke ' + file);
      if (file === '08_float16_abi.cj' && platform.os === 'linux') {
        const dyBinary = path.join(work, path.basename(file, '.cj') + '_dystd' + platform.exe);
        run(cjc, ['--dy-std', file, '-o', dyBinary], opts);
        assert.equal(runCapture(dyBinary, [], opts).trim(), expected[index], file + ' (--dy-std)');
        console.log('PASS smoke ' + file + ' (--dy-std)');
      }
    }
    const macros = work + '/macro_demo';
    const app = macros + '/app/sample' + platform.exe;
    run(cjc, ['--compile-macro', 'def.cj'], { cwd: macros + '/mymacros', env });
    run(cjc, ['main.cj', '--import-path', macros, '-o', app], { cwd: macros + '/app', env });
    assert.equal(runCapture(app, [], opts).trim().replaceAll('\r\n', '\n'), 'tick\ntick');
    console.log('PASS smoke 06_macro');
    if (platform.os === 'linux' && platform.arch === 'x64') {
      run(python, [repo + '/tests/integration/primitive_loop_codegen/check.py', sdk, work + '/primitive-loop'], opts);
      run(python, [repo + '/tests/fresh_array_fill/run.py', sdk, work + '/fresh-array-fill'], opts);
      run(python, [repo + '/tests/llvm_cross_matrix/run.py', sdk, work + '/llvm-cross-matrix'], opts);
    }
    run(python, ['tests/integration/store_strength/test_checker.py'], { cwd: repo });
    run(process.execPath, ['--test', 'runtime_shim/tests/compiler_heap_defaults.test.mjs'], {
      cwd: repo,
    });
  } else if (options.mode === 'installed') {
    verifyEnvsetup(sdk, platform, work);
    const crossKeys = String(options.cross || '')
      .split(',')
      .map((key) => key.trim())
      .filter(Boolean);
    if (crossKeys.length) {
      const missing = missingCrossOverlay(sdk, crossKeys);
      if (missing.length) throw Error('relocated SDK lacks cross overlay files: ' + missing.join(', '));
      console.log('PASS cross overlay ' + crossKeys.join(', '));
    }
    await fs.writeFile(work + '/hello.cj', 'main() { println("Hello, Cangjie") }\n');
    const bin = work + '/hello' + platform.exe;
    run(cjc, ['hello.cj', '-o', bin], opts);
    assert.equal(runCapture(bin, [], opts).trim(), 'Hello, Cangjie');
    if (platform.os === 'darwin') {
      const debugBin = work + '/hello_debug';
      run(cjc, ['-g', 'hello.cj', '-o', debugBin], opts);
      assert.equal(runCapture(debugBin, [], opts).trim(), 'Hello, Cangjie');
      sync.accessSync(debugBin + '.dSYM');
    }
    if (platform.os === 'linux') {
      // Verify the Linux default --runtime-abi=cangjie metadata query path (rt_obj / rt_loader)
      // on the packaged SDK (both implicit default and explicit --runtime-abi=cangjie).
      await fs.writeFile(
        work + '/runtime_abi_smoke.cj',
        'import std.reflect.*\nclass PackagedAbiProbe { let x: Int64 = 1 }\n' +
          'main(): Int64 { let ti = ClassTypeInfo.of(PackagedAbiProbe()); println("abi-cangjie:" + ti.name); return 0 }\n',
      );
      const abiDefault = work + '/runtime_abi_default';
      run(cjc, ['runtime_abi_smoke.cj', '-o', abiDefault], opts);
      assert.equal(runCapture(abiDefault, [], opts).trim(), 'abi-cangjie:PackagedAbiProbe');
      const abiExplicit = work + '/runtime_abi_explicit';
      run(cjc, ['--runtime-abi=cangjie', 'runtime_abi_smoke.cj', '-o', abiExplicit], opts);
      assert.equal(runCapture(abiExplicit, [], opts).trim(), 'abi-cangjie:PackagedAbiProbe');
    }
    // The overlay check above only proves the wasm32 files exist; link and run one per target.
    if (crossKeys.includes('wasm32-wasi')) verifyWasiHello({ sdk, platform, work, env });
    for (const target of ['wasm32-wasip2', 'wasm32-wasip3'])
      if (crossKeys.includes(target)) verifyWasiComponent({ target, sdk, platform, work, env });
    if (crossKeys.includes('wasm32-js')) verifyWasmJsHello({ sdk, platform, work, env });
    if (crossKeys.includes('wasm32-js') && platform.os === 'linux')
      verifyWasmJsMatrix({ sdk, platform, work, env });
    await testCjpm(cjpm, work, platform, opts);
    await macroInstall({ sdk, work, platform: platformName });
    // Packaged SDKs ship stdx as a standalone archive: --stdx-dir points at its
    // separately extracted root; legacy/host SDKs may still carry sdk/stdx.
    const stdx = options['stdx-dir']
      ? path.resolve(options['stdx-dir'])
      : sync.existsSync(sdk + '/stdx')
        ? sdk + '/stdx'
        : null;
    // cjcj-stdx-<version>-wasm.zip holds wasm32 tuples only: it has its own smoke and none of the
    // host checks apply. Any other --stdx-dir must hold the host tuple, or those checks fail.
    const wasmStdx = Boolean(stdx) && !sync.existsSync(path.join(stdx, platform.tuple)) && sync.existsSync(wasiStdxDir(stdx));
    if (wasmStdx) {
      if (!crossKeys.includes('wasm32-wasi') || !crossKeys.includes('wasm32-js'))
        throw Error('--stdx-dir holds the wasm32 stdx, which needs --cross wasm32-wasi,wasm32-js');
      verifyWasmStdx({ sdk, stdxDir: stdx, platform, work, env });
    } else if (stdx) {
      if (platform.os === 'linux') verifyLinuxElfGlibcCeiling(stdx, { hostTuple: platform.tuple });
      await precompiledStdxMacros({ sdk, stdx, work, platform: platformName });
    }
    if (platform.os === 'linux') {
      await verifyInstalledRegex({ sdk, work, platform: platformName });
      if (options['language-inputs'])
        await installedLanguage(options['language-inputs'], sdk, platform, work, env);
    }
    if (
      platform.key === 'linux-x64' &&
      env.JAVA_HOME &&
      sync.existsSync(sdk + '/lib/library-loader.jar') &&
      /^javac 17(?:\.|$)/.test(runCapture(env.JAVA_HOME + '/bin/javac', ['-version']).trim())
    )
      await verifyInstalledJava(sdk, work, env.JAVA_HOME);
    const cjdb = sdk + '/tools/bin/cjdb' + platform.exe;
    if (sync.existsSync(cjdb)) {
      const clean = { ...env };
      delete clean.PYTHONHOME;
      delete clean.PYTHONPATH;
      const observed = runCapture(
        cjdb,
        [
          '--batch',
          '--no-lldbinit',
          '-o',
          'script import sys,os; print("VERSION="+str(sys.version_info[:2])); print("PREFIX="+os.path.realpath(sys.prefix))',
        ],
        { cwd: work, env: clean },
      );
      assert.match(observed, /^VERSION=\(3, 11\)\r?$/m);
      assert.equal(
        await fs.realpath(/^PREFIX=([^\r\n]+)$/m.exec(observed.replaceAll('\r', ''))?.[1]),
        await fs.realpath(sdk + '/third_party/python'),
      );
    }
    // Every shipped tool answers its control flag on every host; the deeper LSP,
    // lint and profiler sessions below stay Windows-only.
    verifyInstalledTools({ sdk, platform, env, cwd: work });
    if (platform.os === 'win32') {
      run(
        process.execPath,
        [
          repo + '/tests/windows_linker_response/linker-response.mjs',
          cjc,
          work + '/linker-response',
        ],
        opts,
      );
      if (sync.existsSync(sdk + '/tools/bin/LSPServer.exe'))
        await consumeInstalledLspMacro({ sdk, work, platform: platformName, env });
      if (sync.existsSync(sdk + '/tools/bin/cjlint.exe')) await consumeWindowsLint(sdk, work, env);
      if (sync.existsSync(sdk + '/tools/bin/cjprof.exe'))
        await consumeWindowsProfiler(sdk, work, env);
    }
    if (options.repo) {
      const packages = path.resolve(options.repo, 'packages');
      // share/cjcj/cjo is a build handoff that packaged SDKs do not ship.
      const imports = options['compiler-cjo']
        ? path.resolve(options['compiler-cjo'])
        : sdk + '/share/cjcj/cjo';
      const compile = (args, cwd = work) => run(cjc, args, { cwd, env, timeout: 900000 });
      // The packages are independent (fixed --import-path, separate outputs), so the light
      // ones compile side by side within the host's memory budget while the heavy ones,
      // codegen first among them, still run alone. Each compile gets its own directory.
      const { slots, heapMiB } = relocatedCompileBudget({ os: platform.os, explicitJobs: options['compile-jobs'] });
      console.log(`Compiling ${RELOCATED_COMPILER_PACKAGES.length} compiler packages: heavy packages alone, others up to ${slots} at a time`);
      await runCompilePool(RELOCATED_COMPILER_PACKAGES, {
        slots,
        heavy: RELOCATED_HEAVY_PACKAGES,
        compile: async (pkg, { alone }) => {
          const manifest = packages + '/' + pkg + '/cjpm.toml';
          const dir = work + '/compile-' + pkg;
          ensureDir(dir);
          await runCollected(
            cjc,
            [
              ...packageCompileOptions(await fs.readFile(manifest, 'utf8'), manifest),
              '--package',
              packages + '/' + pkg + '/src',
              '--module-name',
              'cjcj',
              '--import-path',
              imports,
              '--output-type=staticlib',
              '-o',
              dir + '/' + pkg + '.a',
            ],
            { cwd: dir, env: alone ? env : sharedCompilerEnv(env, heapMiB), timeout: 900000, label: 'cjc ' + pkg },
          );
        },
      });
      const src = packages + '/conditional_compilation/src';
      const dir = work + '/selfdet';
      const once = async () => {
        rmrf(dir);
        ensureDir(dir);
        compile(
          [
            '--emit-chir=raw',
            '--output-type=staticlib',
            '--package',
            src,
            '--module-name',
            'cjcj',
            '--import-path',
            imports,
            '--trimpath=' + src,
            '-o',
            dir + '/repeat.a',
          ],
          dir,
        );
        const files = (await fs.readdir(dir)).filter((name) => name.endsWith('.cjo'));
        assert.equal(files.length, 1);
        const bytes = await fs.readFile(path.join(dir, files[0]));
        assert.ok(bytes.length);
        return bytes;
      };
      assert.ok((await once()).equals(await once()), 'repeated CJO bytes differ');
    }
  } else if (options.mode === 'packages') {
    const python = await resolveHostPython(sdk);
    const tree = path.resolve(options.repo || repo);
    const fixture = work + '/objc';
    const producer = sdk + '/bin/cjc' + platform.exe;
    const tmp = path.join(work, 'tmp');
    ensureDir(tmp);
    env.TMPDIR = tmp;
    env.TEMP = tmp;
    env.TMP = tmp;
    env.OBJC_PREAMBLE_PRODUCER = producer;
    env.OBJC_PREAMBLE_IMPORTS = fixture + '/imports';
    env.LLVM_VERSION = env.LLVM_VERSION || platform.llvmVersion;
    run(
      python,
      [
        tree + '/tests/gates/objc_preamble_unit.py',
        '--prepare-only',
        '--build-tree',
        tree,
        '--sdk',
        sdk,
        '--producer',
        producer,
        '--out',
        fixture,
      ],
      { cwd: tree, env },
    );
    // CJPM excludes members outside build-members from the workspace test run.
    const targetDir = options['target-dir'] ? path.resolve(options['target-dir']) : work + '/target';
    const incremental = Boolean(options.incremental);
    for (const argv of packageTestCommands(options.shard, work + '/reports', targetDir, {
      incremental,
      jobCount: options.jobs || jobs,
    })) {
      run(cjpm, argv, { cwd: tree, env: packageTestEnvironment(env) });
    }
  } else throw Error('unknown test mode ' + options.mode);
}

if (main(import.meta.url)) {
  const args = parseCliArgs();
  const work = await fs.mkdtemp(path.join(os.tmpdir(), 'cjcj-tests-'));
  try {
    await test(args, work);
    rmrf(work);
  } catch (error) {
    console.error('Test files: ' + work);
    throw error;
  }
}
