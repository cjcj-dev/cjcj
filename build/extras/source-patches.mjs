/**
 * Idempotent text patches applied to pinned upstream tool sources before they
 * are built. Each patch returns true when it rewrote the file and false when
 * the file is absent, already patched (its guard matches) or no longer
 * contains the upstream text it targets. Patterns accept LF and CRLF
 * checkouts and preserve the original indentation.
 */

import fs from 'node:fs';
import path from 'node:path';

/**
 * Replaces the first match of `line` (whose first capture group is the
 * indentation) with `replacement` at the same indentation, unless `guard`
 * shows the file was already patched. Returns whether the file was rewritten.
 */
function replaceIndentedLine(file, { guard, line, replacement }) {
  if (!fs.existsSync(file)) return false;
  const before = fs.readFileSync(file, 'utf8');
  if (guard.test(before) || !line.test(before)) return false;
  const eol = before.includes('\r\n') ? '\r\n' : '\n';
  const next = before.replace(line, (_, indent) =>
    replacement.split('\n').map((line) => indent + line).join(eol),
  );
  if (next === before) return false;
  fs.writeFileSync(file, next);
  return true;
}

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
  return replaceIndentedLine(path.join(toolsDir, 'packages/cjpm/build/build.mjs'), {
    guard: CJPM_RELEASE_OPT_GUARD,
    line: CJPM_DEBUG_ONLY_LINE,
    replacement: CJPM_RELEASE_OPT_PATCHED,
  });
}

// cjprof's JNI bootstrap passes a C source and link flags to one compiler call.
// Give the launcher a compile-only command and keep the original linker inputs.
export function patchCjprofBootstrap(toolsDir) {
  return replaceIndentedLine(path.join(toolsDir, 'packages/cjprof/build/build.mjs'), {
    guard: /CMAKE_C_COMPILER_LAUNCHER/,
    line: /^([ \t]*)run\(bootstrap\);(?=\r?$)/m,
    replacement: [
      'const launcher = process.env.CMAKE_C_COMPILER_LAUNCHER;',
      'if (launcher) {',
      "  const source = path.join(root, 'native', 'jni-bootstrap.c');",
      '  const sourceIndex = bootstrap.indexOf(source);',
      "  if (sourceIndex < 1) throw Error('missing cjprof JNI bootstrap source');",
      '  const [cc, ...compileFlags] = bootstrap.slice(0, sourceIndex);',
      "  const object = path.join(build, 'jni-bootstrap.o');",
      "  run([launcher, cc, ...compileFlags.filter(flag => flag !== '-shared'), '-c', source, '-o', object]);",
      "  run([cc, '-shared', object, ...bootstrap.slice(sourceIndex + 1)]);",
      '} else run(bootstrap);',
    ].join('\n'),
  });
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
  return replaceIndentedLine(path.join(toolsDir, 'packages/build/native-host.mjs'), {
    guard: WIN_FRONTEND_CXX_GUARD,
    line: WIN_FRONTEND_CXX_LINE,
    replacement: WIN_FRONTEND_CXX_PATCHED,
  });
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

const HLE_INSTALLED_PATH_BLOCK =
  /^([ \t]*)func installedHlePath\(relative: String\): String \{\r?\n\1    return canonicalize\(Path\(getCommand\(\)\)\)\.parent\.parent\.join\(relative\)\.toString\(\)\r?\n\1\}(?=\r?$)/m;

const HLE_LEGACY_DTSPARSER = /installedHlePath\("share\/hle\/dtsparser\//;

const HLE_DTSPARSER_GUARD = /func installedDtsparserPath\(/;

// cjcj-tools@12f7377e packages/hle/src/main.cj:229-241 default -j/-b/-r to
// <sdk>/tools/share/hle/dtsparser/..., but the official layout ships the parser
// in <sdk>/tools/dtsparser/. Resolve there first and fall back to the legacy
// staging directory only where it still exists (unpackaged build trees).
export function patchHleDtsparserPaths(toolsDir) {
  const file = path.join(toolsDir, 'packages/hle/src/main.cj');
  if (!fs.existsSync(file)) return false;
  const before = fs.readFileSync(file, 'utf8');
  if (
    HLE_DTSPARSER_GUARD.test(before) ||
    !HLE_INSTALLED_PATH_BLOCK.test(before) ||
    !HLE_LEGACY_DTSPARSER.test(before)
  )
    return false;
  const eol = before.includes('\r\n') ? '\r\n' : '\n';
  const next = before
    .replace(new RegExp(HLE_LEGACY_DTSPARSER.source, 'g'), 'installedDtsparserPath("')
    .replace(HLE_INSTALLED_PATH_BLOCK, (block, indent) =>
      [
        block,
        '',
        ...[
          '// Official SDKs ship the parser in tools/dtsparser; unpackaged build trees',
          '// may still stage it in tools/share/hle/dtsparser.',
          'func installedDtsparserPath(relative: String): String {',
          '    let official = installedHlePath("dtsparser/" + relative)',
          '    let legacy = installedHlePath("share/hle/dtsparser/" + relative)',
          '    return if (!exists(official) && exists(legacy)) { legacy } else { official }',
          '}',
        ].map((line) => indent + line),
      ].join(eol),
    );
  if (next === before) return false;
  fs.writeFileSync(file, next);
  return true;
}
