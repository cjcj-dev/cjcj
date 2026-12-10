#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import {
  loadPins,
  parseCliArgs,
  sdkPlatform,
  darwinX64OnArm,
  darwinStdTargetArgs,
  withDarwinWorkSdk,
  overlayDarwinStdTuple,
  parallelCompilerBudget,
  checkDarwinX64,
  homebrewPrefix,
  repo,
  cleanSdkEnvironment,
  resolveHostPython,
  requireCompilerInclude,
  installCjdb,
  installEnvsetup,
  isElfBinary,
  jobs,
  run,
  runCapture,
  ensureDir,
  copyTree,
  rmrf,
  main,
} from './common.mjs';

const CJPM_DEBUG_ONLY_LINE =
  /^([ \t]*)if\(o\['build-type'\]==='debug'\)common\.push\('-g'\);(?=\r?$)(?!\r?\n[ \t]*else\b)/m;
const CJPM_RELEASE_OPT_PATCHED = "common.push(o['build-type']==='debug'?'-g':'-O2');";
const CJPM_RELEASE_OPT_GUARD =
  /^[ \t]*(?:common\.push\(\s*o\['build-type'\]\s*===\s*'debug'\s*\?\s*'-g'\s*:\s*'-O2'\s*\)|(?:else\s+|if\([^;\r\n]*\)\s*)common\.push\(\s*'-O2'\s*\))/m;

// cjcj-tools@a281997857ed packages/cjpm/build/build.mjs:52-57,69 adds -g for debug
// but omits -O2 for release when compiling the six cjpm staticlib packages (only
// passing -O2 to the final src/ binary link), leaving cjpm.implement at -O0 where
// AArch64 llc fails with "fixup value out of range".
export function patchCjpmReleaseOpt(toolsDir) {
  const file = path.join(toolsDir, 'packages/cjpm/build/build.mjs');
  if (!fs.existsSync(file)) return false;
  const before = fs.readFileSync(file, 'utf8');
  if (CJPM_RELEASE_OPT_GUARD.test(before) || !CJPM_DEBUG_ONLY_LINE.test(before)) return false;
  const next = before.replace(
    CJPM_DEBUG_ONLY_LINE,
    (_, indent) => `${indent}${CJPM_RELEASE_OPT_PATCHED}`,
  );
  if (next === before) return false;
  fs.writeFileSync(file, next);
  return true;
}

const WIN_FRONTEND_CXX_LINE =
  /^([ \t]*)return \['-L'\+path\.join\(mingw,'x86_64-w64-mingw32\/lib'\),'-lc\+\+','-lunwind'\];(?=\r?$)/m;
const WIN_FRONTEND_CXX_PATCHED =
  "return ['-L'+path.join(mingw,'x86_64-w64-mingw32/lib'),path.join(mingw,'x86_64-w64-mingw32/lib/libc++.dll.a'),path.join(mingw,'x86_64-w64-mingw32/lib/libunwind.dll.a')];";
const WIN_FRONTEND_CXX_GUARD = /^[ \t]*return \[[^\r\n]*libc\+\+\.dll\.a[^\r\n]*libunwind\.dll\.a/m;

// MinGW_CJNATIVE.cj searches <sdk>/third_party/mingw/lib before user -L flags,
// and build-compiler.mjs strips libc++.dll.a/libunwind.dll.a from that directory.
// Passing bare -lc++ -lunwind therefore resolves static libc++.a/libunwind.a
// against libLLVM-15.dll (dynamic libc++.dll). Pass explicit .dll.a import
// archives so cjcompat/lsp/cjhead/cjlint unify on dynamic libc++.dll.
export function patchWindowsFrontendCxxLibraries(toolsDir) {
  const file = path.join(toolsDir, 'packages/build/native-host.mjs');
  if (!fs.existsSync(file)) return false;
  const before = fs.readFileSync(file, 'utf8');
  if (WIN_FRONTEND_CXX_GUARD.test(before) || !WIN_FRONTEND_CXX_LINE.test(before)) return false;
  const next = before.replace(
    WIN_FRONTEND_CXX_LINE,
    (_, indent) => `${indent}${WIN_FRONTEND_CXX_PATCHED}`,
  );
  if (next === before) return false;
  fs.writeFileSync(file, next);
  return true;
}

const CJLINT_ANALYSIS_ROOT_BLOCK =
  /^([ \t]*)configuration\.executablePath = executable\r?\n\1\/\/ Keep the frontend's standard and third-party modules on the same SDK\.\r?\n\1let analysisRoot = if \(options\.modules\.isEmpty\(\)\) \{ options\.applicationRoot \} else \{ options\.modules \}\r?\n\1configuration\.cangjieHome = analysisRoot(?=\r?$)/m;
const CJLINT_ANALYSIS_ROOT_GUARD =
  /let sdkCompiler = FileUtil\.JoinPath\(FileUtil\.JoinPath\(analysisRoot, "bin"\)/;

// Upstream cjlint assumes <exe>/../../modules (a standalone install prefix)
// instead of CANGJIE_HOME / <sdk>/modules when installed directly under
// <sdk>/tools/bin/cjlint. Resolve -m -> CANGJIE_HOME -> applicationRoot ->
// parent(applicationRoot) and bind executablePath to <analysisRoot>/bin/cjc.
export function patchCjlintSdkAnalysisRoot(toolsDir) {
  const file = path.join(toolsDir, 'packages/cjlint/src/FrontendPipeline.cj');
  if (!fs.existsSync(file)) return false;
  const before = fs.readFileSync(file, 'utf8');
  if (CJLINT_ANALYSIS_ROOT_GUARD.test(before) || !CJLINT_ANALYSIS_ROOT_BLOCK.test(before))
    return false;
  const eol = before.includes('\r\n') ? '\r\n' : '\n';
  const next = before.replace(CJLINT_ANALYSIS_ROOT_BLOCK, (_, indent) =>
    [
      `// Keep the frontend's standard and third-party modules on the same SDK.`,
      `var analysisRoot = options.modules`,
      `if (analysisRoot.isEmpty()) {`,
      `    if (let Some(home) <- getVariable("CANGJIE_HOME")) {`,
      `        if (exists(FileUtil.JoinPath(home, "modules"))) { analysisRoot = home }`,
      `    }`,
      `    if (analysisRoot.isEmpty()) {`,
      `        analysisRoot = if (exists(FileUtil.JoinPath(options.applicationRoot, "modules"))) { options.applicationRoot } else { FileUtil.GetDirPath(options.applicationRoot) }`,
      `    }`,
      `}`,
      `configuration.cangjieHome = analysisRoot`,
      `@When[os == "Windows"]`,
      `let sdkCompiler = FileUtil.JoinPath(FileUtil.JoinPath(analysisRoot, "bin"), "cjc.exe")`,
      `@When[os != "Windows"]`,
      `let sdkCompiler = FileUtil.JoinPath(FileUtil.JoinPath(analysisRoot, "bin"), "cjc")`,
      `configuration.executablePath = if (exists(sdkCompiler)) { sdkCompiler } else { executable }`,
    ]
      .map((line) => indent + line)
      .join(eol),
  );
  if (next === before) return false;
  fs.writeFileSync(file, next);
  return true;
}

const SHARED_LIB_FILE = /\.(?:dll|dylib|so(?:\.\d+)*)$/i;

export function sdkProvidedSharedLibs(sdk, platform) {
  const normalize = (name) => (platform.os === 'win32' ? name.toLowerCase() : name);
  const provided = new Set();
  const dirs = [
    'runtime/lib/' + platform.tuple,
    'lib/' + platform.tuple,
    'third_party/llvm/' + platform.llvmDirectory,
    ...(platform.os === 'win32' ? ['bin', 'stdx/' + platform.tuple + '/dynamic/stdx'] : []),
  ];
  const walk = (root, relDir = '') => {
    const dir = relDir ? path.join(root, relDir) : root;
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const rel = relDir ? relDir + '/' + entry.name : entry.name;
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        walk(root, rel);
        continue;
      }
      if (!SHARED_LIB_FILE.test(entry.name)) continue;
      try {
        if (!fs.statSync(full).isFile()) continue;
      } catch {
        continue;
      }
      provided.add(normalize(rel));
    }
  };
  for (const rel of dirs) {
    const dir = path.join(sdk, rel);
    if (fs.existsSync(dir)) walk(dir);
  }
  return provided;
}

// Upstream cjcj-tools installs standalone runtime/LLVM shared libraries into
// each tool prefix so tools can run outside an SDK. Inside the packaged SDK,
// envsetup exposes the canonical SDK library directories, so only copy
// genuinely tool-private libraries (e.g. cjprof JNI/Cangjie libs) into tools/lib.
export function installToolLibraries(prefixLibDir, sdk, platform) {
  if (!fs.existsSync(prefixLibDir)) return;
  const provided = sdkProvidedSharedLibs(sdk, platform);
  const normalize = (file) => (platform.os === 'win32' ? file.toLowerCase() : file);
  const dstRoot = path.join(sdk, 'tools/lib');
  const walk = (relDir = '') => {
    const dir = relDir ? path.join(prefixLibDir, relDir) : prefixLibDir;
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const rel = relDir ? relDir + '/' + entry.name : entry.name;
      const src = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        walk(rel);
        continue;
      }
      if (
        SHARED_LIB_FILE.test(entry.name) &&
        (provided.has(normalize(rel)) || provided.has(normalize(entry.name)))
      )
        continue;
      const dst = path.join(dstRoot, rel);
      ensureDir(path.dirname(dst));
      copyTree(src, dst);
    }
  };
  walk();
}

// Keep Linux third_party/llvm/lib out of global LD_LIBRARY_PATH so SDK
// libclang-cpp.so.15/libLLVM-15.so cannot hijack system LLVM tools (e.g.
// /usr/lib/llvm-15/bin/clang during java-interop or user builds). Instead,
// give LLVM-linked ELF tools under tools/bin/ a relocatable $ORIGIN DT_RPATH.
export function ensureLinuxToolRunpath(
  binary,
  platform,
  { readelfCapture = runCapture, patchelfRun = run } = {},
) {
  if (platform.os !== 'linux' || !isElfBinary(binary)) return false;
  const dynamic = readelfCapture('readelf', ['-d', binary]);
  if (!/\(NEEDED\).*libLLVM/.test(dynamic)) return false;
  const rpath = [
    '$ORIGIN/../lib',
    '$ORIGIN/../../runtime/lib/' + platform.tuple,
    '$ORIGIN/../../lib/' + platform.tuple,
    '$ORIGIN/../../third_party/llvm/lib',
  ].join(':');
  patchelfRun('patchelf', ['--force-rpath', '--set-rpath', rpath, binary]);
  return true;
}

export function syncJavaInteropRuntimeHeader(sdk, interopDir) {
  const srcHeader = path.join(sdk, 'runtime/include/Cangjie.h');
  const dstHeader = path.join(interopDir, 'java/src/interoplib/Cangjie.h');
  if (!fs.statSync(srcHeader, { throwIfNoEntry: false })?.isFile())
    throw Error('missing SDK runtime header: ' + srcHeader);
  if (!fs.statSync(dstHeader, { throwIfNoEntry: false })?.isFile())
    throw Error('missing javaInterop vendored header: ' + dstHeader);
  copyTree(srcHeader, dstHeader);
}

export function prepareToolsFrontend(sdk, work, platform, env) {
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
  const ar = sdk + '/third_party/llvm/bin/llvm-ar' + platform.exe;
  run(ar, ['rs', codegen, sdk + '/share/cjcj/runtime_shim/cjc_llvm_backend.o'], { env });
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

async function buildExtras(options) {
  const platform = sdkPlatform(options.platform);
  const src = path.resolve(options.sources);
  const sdk = path.resolve(options.sdk);
  const host = path.resolve(options['host-sdk'] || sdk);
  const work = path.resolve(options.work || sdk + '.extras');
  const env = cleanSdkEnvironment(sdk, platform.key);
  const py = await resolveHostPython(sdk);
  const jobCount = options.jobs || jobs;
  ensureDir(work);
  installEnvsetup(sdk, src + '/compiler', platform);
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
  const steps = (
    options.only || 'stdx,tools' + (platform.key === 'linux-x64' ? ',java-interop' : '')
  ).split(',');
  if (steps.includes('stdx')) {
    const opensslRaw =
      platform.os === 'linux'
        ? '/usr/lib/' + (platform.arch === 'arm64' ? 'aarch64' : 'x86_64') + '-linux-gnu'
        : platform.os === 'win32'
          ? env.CJCJ_NATIVE_OPENSSL_LIB
          : env.CJCJ_NATIVE_OPENSSL_LIB || homebrewPrefix() + '/opt/openssl@3/lib';
    const openssl =
      platform.os === 'win32'
        ? stageWindowsOpenSslPrefix(opensslRaw, work + '/openssl-win')
        : opensslRaw;
    const compilerInclude = requireCompilerInclude(options.include);
    const cross = darwinX64OnArm(platform);
    const budget = parallelCompilerBudget(platform, jobs, process.env, undefined, options.jobs);
    const buildStdX = (stage2) => {
      // The private stage2 copy must contain both tuples for host macros and target imports.
      const stdEnv = cross ? cleanSdkEnvironment(stage2, 'darwin-arm64', env) : { ...env };
      if (cross) {
        overlayDarwinStdTuple(sdk, stage2, platform.tuple);
        stdEnv.CANGJIE_LSP_PATH = sdk + '/tools/lib';
        stdEnv.STDX_HOST_CANGJIE_HOME = stage2;
        delete stdEnv.CMAKE_TOOLCHAIN_FILE;
      }
      Object.assign(stdEnv, { CANGJIE_BUILD_JOBS: budget.jobs, cjHeapSize: budget.cjHeapSize });
      const opts = { cwd: src + '/stdx', env: stdEnv };
      run(py, ['-I', 'build.py', 'clean'], opts);
      // stdx/build.py:481-512 searches PATH for clang/clang++ unless --target-toolchain
      // is set; select Apple /usr/bin rather than the SDK's LLVM 15 clang++ on native Darwin.
      run(
        py,
        [
          '-I',
          'build.py',
          'build',
          '-t',
          'release',
          ...(cross
            ? darwinStdTargetArgs(stdEnv)
            : platform.os === 'darwin'
              ? ['--target-toolchain', '/usr/bin']
              : []),
          '--include=' + compilerInclude,
          '--target-lib=' + openssl,
          '--jobs',
          budget.jobs,
        ],
        opts,
      );
      // Pinned build.py discovers the build-libs-* directory after clean.
      run(py, ['-I', 'build.py', 'install', '--prefix', sdk + '/stdx'], opts);
      if (cross) {
        const libs = sdk + '/stdx/' + platform.tuple + '/dynamic/stdx';
        for (const name of [
          'libstdx.syntaxFFI',
          'libstdx.syntax',
          'libstdx.chir',
          'lib-macro_stdx.chir.to_string_macro',
          'lib-macro_stdx.plugin',
        ])
          checkDarwinX64(libs + '/' + name + '.dylib', { thin: true });
      }
    };
    if (cross) await withDarwinWorkSdk(host, work + '/stage2-arm64-', buildStdX);
    else buildStdX(sdk);
  }
  if (steps.includes('tools')) {
    const tools = src + '/tools';
    const sha = runCapture('git', ['-C', repo, 'rev-parse', 'HEAD']).trim();
    const tsha = runCapture('git', ['-C', tools, 'rev-parse', 'HEAD']).trim();
    const cjo = sdk + '/share/cjcj/cjo';
    const rc = sdk + '/share/cjcj/runtime_shim/cjc_runtime_config.o';
    const shim = sdk + '/share/cjcj/runtime_shim/cjselfhost_llvmshim.o';
    const toolCjo = prepareToolsFrontend(sdk, work, platform, env);
    const llvm = sdk + '/third_party/llvm/' + platform.llvmDirectory + '/' + platform.llvmLibrary;
    const runtime = sdk + '/runtime/lib/' + platform.tuple;
    Object.assign(env, {
      CANGJIE_STDX_PATH: sdk + '/stdx/' + platform.tuple + '/static/stdx',
      CJFMT_FRONTEND_CJO: cjo,
      CJFMT_FRONTEND_LIB: cjo,
      CJFMT_FRONTEND_NATIVE: rc,
      CJFMT_FRONTEND_REF: sha,
      CJFMT_SOURCE_REF: tsha,
    });
    if (platform.os === 'win32')
      Object.assign(env, {
        MINGW_PATH: env.CJCJ_WINDOWS_TOOLCHAIN,
        CC: env.CJCJ_WINDOWS_TOOLCHAIN + '/bin/clang.exe',
        CXX: env.CJCJ_WINDOWS_TOOLCHAIN + '/bin/clang++.exe',
      });
    const origin = platform.os === 'darwin' ? '@loader_path' : '$ORIGIN';
    const flags = {
      cjpm: [
        '-t',
        'release',
        '--jobs',
        jobCount,
        ...(platform.os !== 'win32'
          ? ['--set-rpath', origin + '/../../runtime/lib/' + platform.tuple]
          : []),
      ],
      cjfmt: ['-t', 'release', '--jobs', jobCount, '--cjpm-sdk', sdk],
      hle: ['-t', 'release'],
      cjcov: ['-t', 'release'],
      'cjtrace-recover': [
        '-t',
        'release',
        '--cangjie-sdk',
        sdk,
        '--mangle-source',
        repo + '/packages/mangle/src',
        ...(platform.os !== 'win32'
          ? ['--set-rpath', origin + '/../../runtime/lib/' + platform.tuple]
          : []),
      ],
      cjcompat: [
        '--type',
        'release',
        '--sdk',
        sdk,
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
    if (['linux-x64', 'windows-x64'].includes(platform.key)) {
      const lombok = options.lombok || env.CJPROF_LOMBOK_JAR;
      if (!lombok || !fs.existsSync(lombok)) throw Error('cjprof requires --lombok <jar>');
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
          platform.os === 'win32' ? sdk + '/stdx' : src + '/stdx/build_temp/build',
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
    copyTree(process.execPath, sdk + '/tools/bin/node' + platform.exe);
    if (platform.key === 'darwin-x64') checkDarwinX64(sdk + '/tools/bin/node', { thin: true });
    env.CJCJ_HLE_DEPENDENCIES = work + '/hle-dependencies.json';
    fs.writeFileSync(
      env.CJCJ_HLE_DEPENDENCIES,
      JSON.stringify({
        platform: platform.platform,
        node: { source: 'host node', version: process.version, path: process.execPath },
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
    if (platform.os === 'win32') patchWindowsFrontendCxxLibraries(tools);
    patchCjlintSdkAnalysisRoot(tools);
    for (const [name, args] of Object.entries(flags)) {
      if (name === 'cjpm') patchCjpmReleaseOpt(tools);
      const prefix = work + '/install/' + name;
      const tool = (phase, extra) =>
        run(
          process.execPath,
          [
            tools + '/build.mjs',
            phase,
            '--tool',
            name,
            '--build-root',
            work + '/build',
            ...(phase === 'install' ? ['--prefix', prefix] : []),
            '--',
            ...extra,
          ],
          { cwd: tools, env },
        );
      tool('build', args);
      tool('install', name === 'cjlint' ? ['--analysis-sdk', sdk] : []);
      const binary = name === 'lsp' ? 'cangjie-lsp' : name;
      const publicName = name === 'lsp' ? 'LSPServer' : name;
      const installed = [binary, ...(name === 'hle' ? ['main'] : [])]
        .map((name) => prefix + '/bin/' + name + platform.exe)
        .find((file) => fs.existsSync(file));
      if (!installed) throw Error('missing installed ' + name + ' binary under ' + prefix);
      copyTree(installed, sdk + '/tools/bin/' + publicName + platform.exe);
      ensureLinuxToolRunpath(sdk + '/tools/bin/' + publicName + platform.exe, platform);
      if (platform.key === 'darwin-x64')
        checkDarwinX64(sdk + '/tools/bin/' + publicName, { thin: true });
      for (const part of ['config', 'share'])
        if (fs.existsSync(prefix + '/' + part))
          copyTree(prefix + '/' + part, sdk + '/tools/' + part);
      installToolLibraries(prefix + '/lib', sdk, platform);
    }
    if (platform.os === 'linux' && fs.existsSync(sdk + '/third_party/llvm/bin/lldb'))
      installCjdb(sdk, platform);
  }
  if (steps.includes('java-interop')) {
    if (platform.key !== 'linux-x64') throw Error('Java interop needs linux-x64');
    const home = env.JAVA_HOME;
    const jenv = {
      cjHeapSize: env.cjHeapSize,
      cjHeapSwap: env.cjHeapSwap,
      LC_ALL: 'C',
      TZ: 'UTC',
      JAVA_HOME: home,
      CANGJIE_HOME: sdk,
      HOME: work + '/home',
      PATH: [home + '/bin', sdk + '/bin', '/usr/lib/llvm-15/bin', '/usr/bin', '/bin'].join(':'),
      ...(env[platform.loader] ? { [platform.loader]: env[platform.loader] } : {}),
    };
    ensureDir(jenv.HOME);
    if (!/^javac 17(?:\.|$)/.test(runCapture(home + '/bin/javac', ['-version']).trim()))
      throw Error('JDK 17 required');
    syncJavaInteropRuntimeHeader(sdk, src + '/javaInterop');
    const javaOpts = { cwd: src + '/javaInterop/java', env: jenv };
    const prefix = work + '/java';
    run(
      py,
      [
        '-I',
        '-B',
        'build/build.py',
        'build',
        '-t',
        'release',
        '--target-lib',
        platform.tuple,
        '--target',
        'x86_64-linux-gnu',
      ],
      javaOpts,
    );
    run(
      py,
      ['-I', '-B', 'build/build.py', 'install', '--target', platform.platform, '--prefix', prefix],
      javaOpts,
    );
    for (const file of [
      ...['internal', 'lang'].flatMap((name) =>
        ['cjo', 'bc'].map((ext) => 'modules/' + platform.tuple + '/java.' + name + '.' + ext),
      ),
      ...['internal', 'lang'].map(
        (name) => 'runtime/lib/' + platform.tuple + '/libjava.' + name + '.so',
      ),
      ...['internal', 'internalFFI', 'lang'].map(
        (name) => 'lib/' + platform.tuple + '/libjava.' + name + '.a',
      ),
      'lib/library-loader.jar',
    ])
      copyTree(prefix + '/' + file, sdk + '/' + file);
  }
}
if (main(import.meta.url)) await buildExtras(parseCliArgs());
