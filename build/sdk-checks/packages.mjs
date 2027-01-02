/**
 * Installed-SDK package checks used by `test-sdk.mjs --mode packages`:
 * precompiled stdx macros, macro package installation, regex and Java interop
 * packages, the LSP macro server and the Windows lint/profiler tools.
 */

import assert from 'node:assert/strict';
import { execFile, spawn, spawnSync } from 'node:child_process';
import sync from 'node:fs';
import fs from 'node:fs/promises';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { promisify } from 'node:util';
import { run } from '../common.mjs';
import { compilerHeap } from '../lib/budget.mjs';
import { cleanSdkEnvironment, pathEnvironment } from '../lib/environment.mjs';
import { sdkPlatform } from '../lib/platforms.mjs';

const execute = promisify(execFile);

const privateRoot = path.resolve.bind(path);

const atomicJson = (file, value) => fs.writeFile(file, JSON.stringify(value, null, 2) + '\n');

const readJson = async (file) => JSON.parse(await fs.readFile(file, 'utf8'));

const command = ([cmd, ...args], opts) =>
  run(cmd, args, { ...opts, env: { ...pathEnvironment(), ...pathEnvironment(opts.env || {}) } });

/**
 * Returns `env` with `directory` first on the platform loader path
 * (PATH/LD_LIBRARY_PATH/DYLD_FALLBACK_LIBRARY_PATH).
 */
export function prependLoaderPath(env, native, directory) {
  return {
    ...env,
    [native.loader]: [directory, env[native.loader]]
      .filter(Boolean)
      .join(native.os === 'win32' ? ';' : ':'),
  };
}

export async function precompiledStdxMacros({ sdk, stdx, work, platform }) {
  const native = sdkPlatform(platform);
  if (process.platform !== native.os || process.arch !== native.arch)
    throw Error('MACRO_NATIVE_RUNNER_REQUIRED');
  sdk = await fs.realpath(sdk);
  work = await privateRoot(work);
  await fs.mkdir(work, { recursive: true });
  work = await fs.mkdtemp(path.join(work, 'published stdx '));
  // stdx defaults to sdk/stdx; packaged SDKs pass the standalone stdx archive root.
  stdx = await fs.realpath(stdx ?? path.join(sdk, 'stdx'));
  const modules = path.join(stdx, native.tuple, 'static', 'stdx');
  const libraries = path.join(stdx, native.tuple, 'dynamic', 'stdx');
  const inputs = ['chir.to_string_macro', 'plugin'].flatMap((name) => [
    path.join(modules, 'stdx.' + name + '.cjo'),
    path.join(modules, 'lib-macro_stdx.' + name + native.shared),
  ]);
  // cjc loads the precompiled macros while compiling, so dynamic/stdx must be
  // on the loader path for -compile as well as -run: Windows resolves the
  // macro DLLs' stdx dependencies through PATH only.
  const env = prependLoaderPath(cleanSdkEnvironment(sdk, platform), native, libraries);
  env.CANGJIE_STDX_PATH = modules;
  const result = { sdk, work, platform, inputs, status: 'WIP', commands: [] };
  const save = () => atomicJson(path.join(work, 'precompiled-macros.json'), result);
  async function run(name, argv, environment = env, marker) {
    const started = new Date().toISOString();
    const row = await new Promise((resolve) => {
      let stdout = '';
      let stderr = '';
      const child = spawn(argv[0], argv.slice(1), {
        cwd: work,
        env: environment,
        stdio: ['ignore', 'pipe', 'pipe'],
      });
      child.stdout.on('data', (chunk) => {
        stdout += chunk;
        process.stdout.write(chunk);
      });
      child.stderr.on('data', (chunk) => {
        stderr += chunk;
        process.stderr.write(chunk);
      });
      child.once('error', (error) =>
        resolve({ rc: null, signal: null, error: error.message, stdout, stderr }),
      );
      child.once('close', (rc, signal) => resolve({ rc, signal, stdout, stderr }));
    });
    Object.assign(row, { name, argv, cwd: work, started, ended: new Date().toISOString() });
    result.commands.push(row);
    await atomicJson(path.join(work, name + '.json'), row);
    await save();
    if (row.rc !== 0 || row.signal || row.error)
      throw Object.assign(Error('PRECOMPILED_MACRO_COMMAND ' + name), {
        rc: row.rc,
        signal: row.signal,
      });
    if (marker && !row.stdout.replace(/\r\n/g, '\n').split('\n').includes(marker))
      throw Error('PRECOMPILED_MACRO_ASSERT ' + marker);
  }
  try {
    for (const input of inputs) await fs.access(input);
    const cases = [
      [
        'ordinary',
        `main(): Int64 { println("PRECOMPILED_ORDINARY value=42"); return 0 }\n`,
        'PRECOMPILED_ORDINARY value=42',
        [],
      ],
      [
        'to-string',
        `package stdx.chir.relocation_consumer
import stdx.chir.to_string_macro.*
@CHIREnumToString
public enum MacroBody { PRECOMPILED_TOSTRING_BODY_EXECUTED }
main(): Int64 {
 let value = MacroBody.PRECOMPILED_TOSTRING_BODY_EXECUTED.toString()
 if (value != "PRECOMPILED_TOSTRING_BODY_EXECUTED") { return 41 }
 println(value)
 println("PRECOMPILED_TOSTRING value=42")
 return 0
}
`,
        'PRECOMPILED_TOSTRING value=42',
        [],
      ],
      [
        'plugin',
        `import stdx.chir.*
import stdx.plugin.*
@CHIRPlugin
class PRECOMPILED_PLUGIN_BODY_EXECUTED {
 public override func run(pkg: Package): Bool { return pkg.name == "relocated" }
}
main(): Int64 {
 let plugin = PRECOMPILED_PLUGIN_BODY_EXECUTED()
 if (plugin.name != "PRECOMPILED_PLUGIN_BODY_EXECUTED") { return 41 }
 if (!plugin.run(Package("relocated", AccessLevel.Public))) { return 42 }
 println(plugin.name)
 println("PRECOMPILED_PLUGIN value=42")
 return 0
}
`,
        'PRECOMPILED_PLUGIN value=42',
        ['-L', libraries, '-lstdx.plugin.manager', '-lstdx.chir'],
      ],
    ];
    for (const [name, text, marker, flags] of cases) {
      const input = path.join(work, name + '.cj');
      const output = path.join(work, name + native.exe);
      await fs.writeFile(input, text);
      await run(name + '-compile', [
        path.join(sdk, 'bin', 'cjc' + native.exe),
        input,
        '--import-path',
        modules,
        ...flags,
        '-o',
        output,
      ]);
      await run(name + '-run', [output], env, marker);
      if (name !== 'ordinary') {
        const body =
          'PRECOMPILED_' + (name === 'to-string' ? 'TOSTRING' : 'PLUGIN') + '_BODY_EXECUTED';
        if (!result.commands.at(-1).stdout.replace(/\r\n/g, '\n').split('\n').includes(body))
          throw Error('PRECOMPILED_MACRO_ASSERT ' + body);
      }
    }
    result.status = 'PASS';
    return result;
  } catch (error) {
    result.status = 'FAILED';
    result.error = error.message;
    throw error;
  } finally {
    await save();
  }
}

export async function macroInstall({ sdk, work, platform }) {
  const native = sdkPlatform(platform);
  if (process.platform !== native.os || process.arch !== native.arch)
    throw new Error('MACRO_NATIVE_RUNNER_REQUIRED');
  sdk = await fs.realpath(sdk);
  work = await privateRoot(work);
  await fs.mkdir(work, { recursive: true });
  // Keep every attempt, including a failing compile, and never consume a stale SO.
  work = await fs.mkdtemp(path.join(work, 'public cjc '));
  const base = { ...process.env };
  for (const key of [
    'LD_PRELOAD',
    'LD_AUDIT',
    'DYLD_INSERT_LIBRARIES',
    'LD_LIBRARY_PATH',
    'DYLD_LIBRARY_PATH',
    'DYLD_FALLBACK_LIBRARY_PATH',
    'CANGJIE_PATH',
    'LIBRARY_PATH',
  ])
    delete base[key];
  const env = cleanSdkEnvironment(sdk, platform, base);
  const commands = [];
  const artifacts = [];
  const result = { sdk, platform, work, status: 'WIP', commands, artifacts };
  const record = () => atomicJson(path.join(work, 'macro-result.json'), result);
  const lines = (text) => text.replace(/\r\n/g, '\n').split('\n');
  function requireLine(row, line) {
    // Test runners decorate marker lines with ANSI cursor/save/restore codes.
    // Normalize only the assertion view; command logs retain stdout verbatim.
    // std.unittest/pretty_console.cj emits CSI plus the two-byte DECSC/DECRC.
    // CSI: ESC [ + parameter bytes 0x30-3f + intermediates 0x20-2f + one
    // final byte 0x40-7e. ESC 7/8 end at the digit, never at the next letter.
    // Keep unrecognized controls/text intact so exact-line checks stay strict.
    const text = row.stdout.replace(/\x1b(?:\[[0-?]*[ -/]*[@-~]|[78])/g, '');
    if (!lines(text).includes(line))
      throw new Error('INSTALLED_MACRO_ASSERT ' + row.name + ' missing ' + line);
  }
  async function invoke(name, argv, { expectedRc = 0 } = {}) {
    const start = performance.now();
    console.log(JSON.stringify({ event: 'installed-macro-command', name, argv, cwd: work }));
    const row = await new Promise((resolve) => {
      let stdout = '';
      let stderr = '';
      const child = spawn(argv[0], argv.slice(1), {
        cwd: work,
        env,
        stdio: ['ignore', 'pipe', 'pipe'],
      });
      child.stdout.on('data', (chunk) => {
        stdout += chunk;
        process.stdout.write(chunk);
      });
      child.stderr.on('data', (chunk) => {
        stderr += chunk;
        process.stderr.write(chunk);
      });
      child.once('error', (error) =>
        resolve({ rc: null, signal: null, error: error.message, stdout, stderr }),
      );
      child.once('close', (rc, signal) => resolve({ rc, signal, stdout, stderr }));
    });
    Object.assign(row, { name, argv, cwd: work, wall: (performance.now() - start) / 1000 });
    commands.push(row);
    await fs.writeFile(path.join(work, name + '.log'), JSON.stringify(row, null, 2) + '\n');
    await record();
    if (row.rc !== expectedRc || row.signal || row.error)
      throw Object.assign(new Error('INSTALLED_MACRO_COMMAND ' + name + ' rc=' + row.rc), {
        rc: row.rc,
        signal: row.signal,
      });
    return row;
  }
  async function source(name, text) {
    const file = path.join(work, name);
    await fs.writeFile(file, text);
    return file;
  }
  async function artifact(file) {
    await fs.access(file);
    artifacts.push({ file });
    await record();
  }
  const cjc = 'cjc' + native.exe; // PATH resolves the public entry, including relocated SDKs.
  const compile = async (name, input, output, flags = []) => {
    const row = await invoke(name, [cjc, input, ...flags, '-o', output]);
    await artifact(output);
    return row;
  };
  try {
    // Verify direct standard SDK layout (no entry wrapper/recipe or legacy hidden dirs).
    for (const forbidden of [
      '.compiler-exec',
      '.target-tools',
      'libexec',
    ]) {
      if (sync.lstatSync(path.join(sdk, forbidden), { throwIfNoEntry: false }))
        throw new Error('LEGACY_SDK_DIR ' + forbidden);
    }
    for (const file of sync.readdirSync(path.join(sdk, 'bin'))) {
      if (/^cjc-stage[01](?:\.exe)?$/.test(file)) throw new Error('LEGACY_SDK_DIR bin/' + file);
    }
    const publicCompiler = await fs.realpath(path.join(sdk, 'bin', cjc));
    if (sync.existsSync(publicCompiler + '.entry')) throw new Error('LEGACY_SDK_ENTRY');
    const runtime = await fs.realpath(path.join(sdk, 'runtime'));
    const runtimeLib = path.join(
      runtime,
      'lib',
      native.tuple,
      'libcangjie-runtime' + native.shared,
    );
    await fs.access(runtimeLib);
    result.entry = { compiler: publicCompiler, runtime };
    await record();

    const plain = await source(
      'ordinary control.cj',
      'func value(): Int64 { 40 + 2 }\nmain(): Int64 { if (value() != 42) { return 1 }; println("ORDINARY_CONTROL value=42"); return 0 }\n',
    );
    const plainBin = path.join(work, 'ordinary control' + native.exe);
    await compile('ordinary-compile', plain, plainBin);
    requireLine(await invoke('ordinary-run', [plainBin]), 'ORDINARY_CONTROL value=42');

    // Preserve the existing identity macro and its 42 runtime assertion verbatim.
    const def = await source(
      'def.cj',
      await fs.readFile(new URL('../../tests/integration/macro_same_runtime/def.cj', import.meta.url), 'utf8'),
    );
    const use = await source(
      'use.cj',
      await fs.readFile(new URL('../../tests/integration/macro_same_runtime/use.cj', import.meta.url), 'utf8'),
    );
    await invoke('macro-definition', [cjc, '--compile-macro', def]);
    await artifact(path.join(work, 'lib-macro_identitydef' + native.shared));
    const macroBin = path.join(work, 'macro use' + native.exe);
    requireLine(
      await compile('macro-expansion', use, macroBin, ['--import-path', work]),
      'MACRO_BODY_EXECUTED',
    );
    requireLine(await invoke('macro-run', [macroBin]), 'MACRO_VALUE_ASSERT value=42');

    // Separately compiled ordinary CJ dependencies, actually called by the macro.
    // Static libraries preserve macro -> helper -> leaf calls without requiring
    // inherited loader paths (the public launcher selects its own runtime domain).
    // No official H compiler/std is used for any of these products.
    const leaf = await source(
      'leaf.cj',
      `package sdkleaf
public func leafValue(): Int64 { 40 }
`,
    );
    const helper = await source(
      'helper.cj',
      `package sdkhelper
import sdkleaf.*
public func helperValue(): Int64 { leafValue() + 2 }
`,
    );
    const leafLib = path.join(work, 'libsdkleaf.a');
    const helperLib = path.join(work, 'libsdkhelper.a');
    await compile('leaf-compile', leaf, leafLib, ['--output-type=staticlib']);
    await compile('helper-compile', helper, helperLib, [
      '--output-type=staticlib',
      '--import-path',
      work,
      '-L',
      work,
      '-lsdkleaf',
    ]);
    const chainDef = await source(
      'chain.cj',
      `macro package sdkchain
import std.ast.*
import std.time.*
import sdkhelper.*
import identitydef.*
@Keep
func dependencyValue(): Int64 { helperValue() }
public macro Chain(input: Tokens): Tokens {
    // A real std.time call adds a std dependency outside the old five-library
    // preload list. Keep it in the macro body, not in the generated program.
    if (DateTime.nowUTC().year < 1970) { throw Exception("MACRO_STD_TIME_VALUE") }
    println("MACRO_STD_TIME_EXECUTED")
    let value = dependencyValue()
    if (value != 42) { throw Exception("MACRO_HELPER_VALUE") }
    println("MACRO_HELPER_EXECUTED value=42")
    input
}
`,
    );
    requireLine(
      await invoke('chain-definition', [
        cjc,
        '--compile-macro',
        chainDef,
        '--import-path',
        work,
        '-L',
        work,
        '-lsdkhelper',
        '-lsdkleaf',
      ]),
      'MACRO_BODY_EXECUTED',
    );
    const chainLibrary = path.join(work, 'lib-macro_sdkchain' + native.shared);
    await artifact(chainLibrary);
    if (native.os === 'linux') {
      // Inspect the actual public producer output, without adding test-only link flags.
      const dynamic = await invoke('chain-dynamic-table', ['readelf', '-d', chainLibrary]);
      const rpath = dynamic.stdout.match(/\(RPATH\).*\[([^\]]+)\]/)?.[1];
      if (
        !rpath ||
        dynamic.stdout.includes('(RUNPATH)') ||
        !rpath
          .split(':')
          .some(
            (item) =>
              path.resolve(item) === path.join(sdk, 'runtime', 'lib', native.tuple),
          )
      )
        throw Error('MACRO_PRODUCER_TARGET_RPATH_MISSING');
    }
    const chainUse = await source(
      'chain use.cj',
      `import sdkchain.*
@Chain
func value(): Int64 { 42 }
main(): Int64 {
    if (value() != 42) { return 1 }
    println("MACRO_CHAIN_VALUE value=42")
    return 0
}
`,
    );
    const chainBin = path.join(work, 'chain use' + native.exe);
    const expandedChain = await compile('chain-expansion', chainUse, chainBin, [
      '--import-path',
      work,
    ]);
    requireLine(expandedChain, 'MACRO_STD_TIME_EXECUTED');
    requireLine(expandedChain, 'MACRO_HELPER_EXECUTED value=42');
    requireLine(await invoke('chain-run', [chainBin]), 'MACRO_CHAIN_VALUE value=42');

    if (native.os === 'linux') {
      // Keep the static chain above. This separate public producer chain must
      // contain real DT_NEEDED edges; it cannot pass by folding dependencies into
      // the macro. Explicit $ORIGIN locates only these private CJ libraries. The
      // target SDK runtime path must still come from the compiler's macro link.
      const privateRpath = [
        '--link-option',
        '--disable-new-dtags',
        '--link-option',
        '-rpath',
        '--link-option',
        '$ORIGIN',
      ];
      const dynLeaf = await source(
        'dynamic leaf.cj',
        `package sdkdynleaf
public func dynamicLeafValue(): Int64 { 40 }
`,
      );
      const dynHelper = await source(
        'dynamic helper.cj',
        `package sdkdynhelper
import sdkdynleaf.*
public func dynamicHelperValue(): Int64 { dynamicLeafValue() + 2 }
`,
      );
      const dynLeafLib = path.join(work, 'libsdkdynleaf.so');
      const dynHelperLib = path.join(work, 'libsdkdynhelper.so');
      await compile('dynamic-leaf-compile', dynLeaf, dynLeafLib, [
        '--output-type=dylib',
        '--link-option',
        '-soname',
        '--link-option',
        'libsdkdynleaf.so',
        ...privateRpath,
      ]);
      await compile('dynamic-helper-compile', dynHelper, dynHelperLib, [
        '--output-type=dylib',
        '--import-path',
        work,
        '-L',
        work,
        '-lsdkdynleaf',
        '--link-option',
        '-soname',
        '--link-option',
        'libsdkdynhelper.so',
        ...privateRpath,
      ]);
      async function requireNeeded(name, file, dependency) {
        const row = await invoke(name, ['readelf', '-d', file]);
        const needed = [...row.stdout.matchAll(/\(NEEDED\).*\[([^\]]+)\]/g)].map(
          (match) => match[1],
        );
        if (!needed.includes(dependency))
          throw Error('MACRO_DYNAMIC_DEPENDENCY_MISSING ' + dependency);
        return row;
      }
      await requireNeeded('dynamic-helper-needed', dynHelperLib, 'libsdkdynleaf.so');
      const dynControl = await source(
        'dynamic control.cj',
        `import sdkdynhelper.*
main(): Int64 {
    if (dynamicHelperValue() != 42) { return 1 }
    println("DYNAMIC_ORDINARY_CONTROL value=42")
    return 0
}
`,
      );
      const dynControlBin = path.join(work, 'dynamic control');
      await compile('dynamic-control-compile', dynControl, dynControlBin, [
        '--import-path',
        work,
        '-L',
        work,
        '-lsdkdynhelper',
        '-lsdkdynleaf',
        ...privateRpath,
      ]);
      requireLine(
        await invoke('dynamic-control-run', [dynControlBin]),
        'DYNAMIC_ORDINARY_CONTROL value=42',
      );
      const dynDef = await source(
        'dynamic macro.cj',
        `macro package sdkdynamic
import std.ast.*
import std.time.*
import sdkdynhelper.*
public macro Dynamic(input: Tokens): Tokens {
    if (DateTime.nowUTC().year < 1970) { throw Exception("DYNAMIC_STD_TIME_VALUE") }
    if (dynamicHelperValue() != 42) { throw Exception("DYNAMIC_CJ_DEPENDENCY_VALUE") }
    println("MACRO_DYNAMIC_DEPENDENCIES_EXECUTED value=42")
    input
}
`,
      );
      await invoke('dynamic-macro-definition', [
        cjc,
        '--compile-macro',
        dynDef,
        '--import-path',
        work,
        '-L',
        work,
        '-lsdkdynhelper',
        ...privateRpath,
      ]);
      const dynMacroLib = path.join(work, 'lib-macro_sdkdynamic.so');
      await artifact(dynMacroLib);
      const dynamic = await requireNeeded(
        'dynamic-macro-needed',
        dynMacroLib,
        'libsdkdynhelper.so',
      );
      const paths = dynamic.stdout.match(/\(RPATH\).*\[([^\]]+)\]/)?.[1]?.split(':') ?? [];
      if (
        dynamic.stdout.includes('(RUNPATH)') ||
        !paths.includes('$ORIGIN') ||
        !paths.some((item) => path.resolve(item) === path.join(sdk, 'runtime', 'lib', native.tuple))
      )
        throw Error('MACRO_DYNAMIC_RUNTIME_AND_PRIVATE_RPATH_MISSING');
      const dynUse = await source(
        'dynamic use.cj',
        `import sdkdynamic.*
@Dynamic
func value(): Int64 { 42 }
main(): Int64 {
    if (value() != 42) { return 1 }
    println("MACRO_DYNAMIC_TARGET value=42")
    return 0
}
`,
      );
      const dynBin = path.join(work, 'dynamic use');
      requireLine(
        await compile('dynamic-macro-expansion', dynUse, dynBin, ['--import-path', work]),
        'MACRO_DYNAMIC_DEPENDENCIES_EXECUTED value=42',
      );
      requireLine(await invoke('dynamic-macro-run', [dynBin]), 'MACRO_DYNAMIC_TARGET value=42');
    }

    // cjcj-std/doc/libs/std_en/deriving/deriving_samples/deriving_user_guide.md.
    // The empty-class case consumes deriving.builtins/tostring.cj's real literal.
    // Its pre-assertion output and dedicated rc 42 distinguish the planned semantic
    // cut from an earlier parsing, linking or macro-loader error.
    const deriving = await source(
      'deriving.cj',
      `import std.deriving.*
@Derive[ToString]
class Empty { Empty() {} }
main(): Int64 {
    let actual = Empty().toString()
    println("DERIVING_ASSERTION_REACHED value=" + actual)
    if (actual != "Empty()") { return 42 }
    println("DERIVING_VALUE_PASS")
    return 0
}
`,
    );
    const derivingBin = path.join(work, 'deriving' + native.exe);
    await compile('deriving-compile', deriving, derivingBin);
    const derived = await invoke('deriving-run', [derivingBin]);
    requireLine(derived, 'DERIVING_ASSERTION_REACHED value=Empty()');
    requireLine(derived, 'DERIVING_VALUE_PASS');

    // The explicit consumer and the no-import consumer are distinct obligations.
    // FrontendModel.AddImplicitImports adds unittest/testmacro only for --test.
    for (const implicit of [false, true]) {
      const name = implicit ? 'implicit-testmacro' : 'explicit-testmacro';
      const input = await source(
        name + '_test.cj',
        `${implicit ? '' : 'import std.unittest.*\nimport std.unittest.testmacro.*\n'}
@Test
class InstalledTest {
    @TestCase
    func valueCase() {
        @Assert(40 + 2 == 42)
        println("${name}_BODY_EXECUTED")
    }
}
`,
      );
      const binary = path.join(work, name + native.exe);
      await compile(name + '-compile', input, binary, ['--test']);
      requireLine(await invoke(name + '-run', [binary, '--no-progress']), name + '_BODY_EXECUTED');
    }
    // R mock_framework_getting_started.md uses mock<Interface>() and @On(...).
    // mock_framework_basics.md: --test enables mocking without extra flags.
    const mock = await source(
      'mock_test.cj',
      `import std.unittest.mock.*
import std.unittest.mock.mockmacro.*
public interface Repository { func requestData(id: UInt64, timeoutMs: Int64): String }
@Test
class InstalledMockTest {
    @TestCase
    func valueCase() {
        let repository = mock<Repository>()
        let id: UInt64 = 100
        @On(repository.requestData(id, _)).returns("value=42")
        @Assert(repository.requestData(id, 100) == "value=42")
        println("MOCKMACRO_BODY_EXECUTED value=42")
    }
}
`,
    );
    const mockBin = path.join(work, 'mock' + native.exe);
    await compile('mockmacro-compile', mock, mockBin, ['--test']);
    requireLine(
      await invoke('mockmacro-run', [mockBin, '--no-progress']),
      'MOCKMACRO_BODY_EXECUTED value=42',
    );
    result.status = 'PASS';
    await record();
    return result;
  } catch (error) {
    result.status = 'FAILED';
    result.error = error.message;
    result.rc = error.rc ?? null;
    await record();
    throw error;
  }
}

export async function verifyInstalledRegex({ sdk, work, platform }) {
  sdk = await fs.realpath(sdk);
  const env = cleanSdkEnvironment(sdk, platform);
  delete env.LD_DEBUG_OUTPUT;
  const lib = path.join(sdk, 'runtime/lib', sdkPlatform(platform).tuple);
  await fs.mkdir(work, { recursive: true });
  const source = path.join(work, 'regex.cj');
  await fs.writeFile(
    source,
    'import std.regex.{Regex, RegexOption}\n\nmain(): Int64 {\n    let pattern = Regex("^(Cat|Dog)[0-9]+$", RegexOption().ignoreCase())\n    if (!pattern.matches("cat231") || pattern.matches("cat")) {\n        return 1\n    }\n    println("SDK_REGEX_MATCH_PASS")\n    return 0\n}\n',
  );
  const exe = path.resolve(work, 'regex');
  await execute(path.join(sdk, 'bin/cjc'), ['--dy-std', source, '-o', exe], { cwd: work, env });
  const { stdout, stderr } = await execute(exe, [], {
    cwd: work,
    env: { ...env, LD_DEBUG: 'libs', LC_ALL: 'C' },
  });
  if (stdout.trim() !== 'SDK_REGEX_MATCH_PASS') throw Error('SDK_REGEX_VALUE ' + stdout);
  const initialized = [...stderr.matchAll(/^\s*\d+:\s+calling init: (.+)$/gm)].map((match) =>
    path.normalize(match[1].trim()),
  );
  for (const relative of ['libcangjie-std-regex.so', 'pcre2/libpcre2-8.so.0']) {
    const expected = path.join(lib, relative);
    const paths = initialized.filter((file) => path.basename(file) === path.basename(expected));
    console.log('SDK_REGEX_LOADED ' + JSON.stringify({ expected, paths }));
    if (
      paths.length !== 1 ||
      paths[0] !== expected ||
      path.dirname(await fs.realpath(expected)) !== path.dirname(expected)
    )
      throw Error('SDK_REGEX_ORIGIN ' + relative);
  }
  console.log(stdout.trim());
}

export async function verifyInstalledJava(sdk, work, jdkHome) {
  const home = jdkHome;
  await fs.mkdir(work, { recursive: true });
  const cwd = await fs.mkdtemp(path.join(work, 'java-'));
  await fs.mkdir(path.join(cwd, 'src'));
  await fs.mkdir(path.join(cwd, 'generated'));
  await fs.writeFile(
    path.join(cwd, 'src/probe.cj'),
    `package sdkprobe
import java.lang.*
@Java["check.Base"]
public open foreign class Base {
    public init()
    public static func Record(s: JString): Unit
}
@Java
public class Probe <: Base {
    public init(active: Bool) {
        if (active) { Record(JString("sdk-java")) }
    }
}
`,
  );
  await fs.writeFile(
    path.join(cwd, 'Base.java'),
    `package check;
public class Base {
    static String result;
    public static void Record(String s) { result = s; }
    public static void main(String[] args) {
        new sdkprobe.Probe(true);
        if (!"sdk-java".equals(result)) throw new AssertionError(result);
    }
}
`,
  );
  const runtime = path.join(sdk, 'runtime/lib/linux_x86_64_cjnative');
  const cp = '.' + path.delimiter + path.join(sdk, 'lib/library-loader.jar');
  const env = {
    ...compilerHeap(),
    CANGJIE_HOME: sdk,
    JAVA_HOME: home,
    LD_LIBRARY_PATH: [cwd, runtime, path.join(sdk, 'lib/linux_x86_64_cjnative')].join(
      path.delimiter,
    ),
  };
  for (const argv of [
    [
      path.join(sdk, 'bin/cjc'),
      '--output-type=dylib',
      '-p',
      'src',
      '-L' + runtime,
      '-ljava.internal',
      '-ljava.lang',
      '--output-javagen-dir=generated',
    ],
    [path.join(home, 'bin/javac'), '-cp', cp, 'Base.java', 'generated/Probe.java', '-d', '.'],
    [path.join(home, 'bin/java'), '-cp', cp, '-Djava.library.path=' + cwd, 'check.Base'],
  ])
    await command(argv, { cwd, env });
}

function frame(value) {
  const body = Buffer.from(JSON.stringify({ jsonrpc: '2.0', ...value }));
  return Buffer.concat([Buffer.from('Content-Length: ' + body.length + '\r\n\r\n'), body]);
}

async function* streamFrames(stream, onRaw) {
  let buffer = Buffer.alloc(0);
  for await (const chunk of stream) {
    onRaw(chunk);
    buffer = Buffer.concat([buffer, chunk]);
    for (;;) {
      const end = buffer.indexOf('\r\n\r\n');
      if (end < 0) break;
      const header = /^Content-Length: (\d+)$/i.exec(buffer.subarray(0, end).toString());
      if (!header) throw Error('LSP_MACRO_INVALID_FRAME');
      const next = end + 4 + Number(header[1]);
      if (buffer.length < next) break;
      yield JSON.parse(buffer.subarray(end + 4, next));
      buffer = buffer.subarray(next);
    }
  }
  if (buffer.length) throw Error('LSP_MACRO_INVALID_FRAME');
}

export async function consumeInstalledLspMacro({ sdk, platform, work, env = process.env }) {
  const native = sdkPlatform(platform);
  if (native.os !== process.platform || native.arch !== process.arch)
    throw Error('LSP_MACRO_NATIVE_HOST_REQUIRED');
  sdk = await fs.realpath(sdk);
  const base = path.resolve(work, 'lsp-macro');
  await fs.mkdir(base, { recursive: true });
  const cwd = await fs.mkdtemp(path.join(base, 'analysis '));
  const cjc = path.join(sdk, 'bin', 'cjc' + native.exe);
  const lsp = path.join(sdk, 'tools/bin', 'LSPServer' + native.exe);
  const environment = cleanSdkEnvironment(sdk, platform, env);
  async function run(name, argv, input) {
    const result = spawnSync(argv[0], argv.slice(1), {
      cwd,
      env: environment,
      input,
      timeout: 120000,
      maxBuffer: 8 * 1024 * 1024,
    });
    await fs.writeFile(path.join(cwd, name + '.stdout'), result.stdout ?? Buffer.alloc(0));
    await fs.writeFile(path.join(cwd, name + '.stderr'), result.stderr ?? Buffer.alloc(0));
    await atomicJson(path.join(cwd, name + '.json'), {
      argv,
      cwd,
      rc: result.status,
      signal: result.signal,
      error: result.error?.message,
    });
    if (result.error || result.status !== 0 || result.signal)
      throw Object.assign(Error('LSP_MACRO_PROCESS ' + name + ' ' + cwd), {
        rc: result.status ?? 1,
      });
    return result.stdout;
  }
  const def = path.join(cwd, 'definition.cj');
  await fs.writeFile(
    def,
    'macro package sdkprobe\nimport std.ast.*\npublic macro FromBody(input: Tokens): Tokens { return quote(true) }\n',
  );
  await run('compile', [cjc, '--compile-macro', def]);
  for (const name of ['sdkprobe.cjo', 'lib-macro_sdkprobe' + native.shared])
    await fs.access(path.join(cwd, name));
  const file = path.join(cwd, 'consumer.cj');
  const uri = pathToFileURL(file).href;
  // Keep the opened URI for diagnostics; later requests name the same on-disk
  // file through another valid URI, including drive and filename case on Windows.
  const alias =
    native.os === 'win32'
      ? uri
          .replace(
            /^file:\/\/\/([A-Za-z]):/,
            (_, group) =>
              'file:///' +
              (group === group.toUpperCase() ? group.toLowerCase() : group.toUpperCase()) +
              ':',
          )
          .replace(/consumer\.cj$/, 'CONSUMER.cj')
      : uri;
  const source = (value) =>
    'package sdkclient\nimport sdkprobe.*\nfunc inspect(): Unit {\n    let inferred = ' +
    value +
    '\n    println(inferred)\n}\n';
  const plain = source('17');
  const expanded = source('@FromBody(17)');
  await fs.writeFile(file, plain);
  const database = path.join(cwd, 'compile_commands.json');
  await atomicJson(database, [
    {
      directory: cwd,
      file,
      arguments: [cjc, '--output-type=staticlib', '--import-path', cwd, file],
    },
  ]);
  const hover = (id) => ({
    id,
    method: 'textDocument/hover',
    params: { textDocument: { uri: alias }, position: { line: 3, character: 9 } },
  });
  const sentChunks = [];
  const stdoutChunks = [];
  const stderrChunks = [];
  const child = spawn(lsp, ['--sdk', sdk], {
    cwd,
    env: environment,
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    child.kill();
  }, 120000);
  child.stderr.on('data', (chunk) => stderrChunks.push(chunk));
  const closed = new Promise((resolve, reject) => {
    child.on('error', reject);
    child.on('close', (status, signal) => resolve({ status, signal }));
  });
  const incoming = streamFrames(child.stdout, (chunk) => stdoutChunks.push(chunk));
  const rows = [];
  function send(value) {
    const encoded = frame(value);
    sentChunks.push(encoded);
    child.stdin.write(encoded);
  }
  async function receive(predicate, label) {
    for (;;) {
      const { value, done } = await incoming.next();
      assert.ok(!done, label);
      rows.push(value);
      if (predicate(value)) return value;
    }
  }
  let exitInfo = { status: null, signal: null };
  try {
    send({
      id: 1,
      method: 'initialize',
      params: { initializationOptions: { compilationDatabase: database } },
    });
    const initReply = await receive((row) => row.id === 1, 'LSP_MACRO_RESPONSE 1');
    assert.equal(initReply.result?.capabilities?.hoverProvider, true);
    send({ method: 'initialized', params: {} });

    for (const [id, version, type, request] of [
      [
        2,
        1,
        'Int64',
        {
          method: 'textDocument/didOpen',
          params: { textDocument: { uri, languageId: 'cangjie', version: 1, text: plain } },
        },
      ],
      [
        3,
        2,
        'Bool',
        {
          method: 'textDocument/didChange',
          params: {
            textDocument: { uri: alias, version: 2 },
            contentChanges: [{ text: expanded }],
          },
        },
      ],
    ]) {
      send(request);
      const diag = await receive(
        (row) =>
          row.method === 'textDocument/publishDiagnostics' &&
          row.params.uri === uri &&
          row.params.version === version,
        'LSP_MACRO_DIAGNOSTICS ' + version,
      );
      assert.deepEqual(
        diag.params.diagnostics.filter((diagnostic) => diagnostic.severity === 1),
        [],
        'LSP_MACRO_SEMA ' + version,
      );
      send(hover(id));
      const hoverReply = await receive((row) => row.id === id, 'LSP_MACRO_RESPONSE ' + id);
      assert.equal(
        hoverReply.result?.contents?.value,
        'inferred: ' + type,
        'LSP_MACRO_INFERRED_TYPE version=' + version,
      );
      console.log('LSP_MACRO_HOVER version=' + version + ' type=' + type);
    }

    send({ id: 4, method: 'shutdown', params: {} });
    const shutdownReply = await receive((row) => row.id === 4, 'LSP_MACRO_RESPONSE 4');
    assert.equal(shutdownReply.result, null);
    send({ method: 'exit', params: {} });
    child.stdin.end();
    exitInfo = await closed;
  } finally {
    clearTimeout(timer);
    if (child.exitCode === null && child.signalCode === null) child.kill();
    await fs.writeFile(path.join(cwd, 'requests.lsp'), Buffer.concat(sentChunks));
    await fs.writeFile(path.join(cwd, 'server.stdout'), Buffer.concat(stdoutChunks));
    await fs.writeFile(path.join(cwd, 'server.stderr'), Buffer.concat(stderrChunks));
    await atomicJson(path.join(cwd, 'server.json'), {
      argv: [lsp, '--sdk', sdk],
      cwd,
      rc: exitInfo.status,
      signal: exitInfo.signal,
      error: timedOut ? 'timed out' : undefined,
    });
  }
  if (timedOut || exitInfo.status !== 0 || exitInfo.signal)
    throw Object.assign(Error('LSP_MACRO_PROCESS server ' + cwd), {
      rc: exitInfo.status ?? 1,
    });
}

export async function consumeWindowsLint(sdk, work, env) {
  const dir = path.resolve(work, 'cjlint');
  const src = path.join(dir, 'src');
  const file = path.join(src, 'main.cj');
  await fs.mkdir(src, { recursive: true });
  const exe = path.join(sdk, 'tools/bin/cjlint.exe');
  for (const [label, keyword] of [
    ['positive', 'var'],
    ['control', 'let'],
  ]) {
    const report = path.join(dir, label + '.json');
    await fs.writeFile(
      file,
      `package example\n${keyword} value = 1\nfunc api(): Int64 { value }\n`,
    );
    const args = ['-f', src, '-o', report];
    const result = spawnSync(exe, args, { cwd: dir, env, encoding: 'utf8' });
    await fs.writeFile(
      path.join(dir, label + '.command.json'),
      JSON.stringify(
        {
          argv: [exe, ...args],
          cwd: dir,
          rc: result.status,
          signal: result.signal,
          error: result.error?.message,
          stdout: result.stdout,
          stderr: result.stderr,
        },
        null,
        2,
      ),
    );
    if (result.error || result.status !== 0)
      throw Object.assign(
        Error(
          `WINDOWS_CJLINT_PROCESS ${label} (status=${result.status}, signal=${result.signal}, err=${result.error?.message || ''})\nstderr:\n${result.stderr || ''}\nstdout:\n${result.stdout || ''}`,
        ),
        { rc: result.status ?? 1 },
      );
    const findings = await readJson(report);
    const matches = findings.filter(
      (row) =>
        row.defectType === 'G_VAR_01_prefer_immutable_var' &&
        path.resolve(dir, row.file) === file &&
        row.analyzerName === 'cangjieCodeCheck',
    );
    if (matches.length !== (keyword === 'var' ? 1 : 0))
      throw Error('WINDOWS_CJLINT_FINDINGS ' + label);
  }
}

export async function consumeWindowsProfiler(sdk, work, env) {
  const dir = path.join(work, 'cjprof');
  const input = path.join(dir, 'heap input.data');
  const fixtures = dir;
  await fs.mkdir(dir, { recursive: true });
  await fs.writeFile(
    input,
    Buffer.from(
      'Q0FOR0pJRSBQUk9GSUxFIDEuMC4xAAAAAAgAAAGeAUVi2QEAAAAAAAAACAAAAABAAAAPAQAAAAAAAABWAAAAAEAAAAkvaG9tZS9saXV6aGVuZy9jYW5namllL3J1bnRpbWUvbGliL2xpbnV4X3g4Nl82NF9jam5hdGl2ZS9saWJjYW5namllLXJ1bnRpbWUuc28BAAAAAAAAACUAAAAAQAAADC9ob21lL2xpdXpoZW5nL3NhbXBsZS9oZWFwLmNqAQAAAAAAAAAeAAAAAEAAAApDSl9NQ0NfSGFuZGxlU2FmZXBvaW50AQAAAAAAAAAXAAAAAEAAABFSYXdBcnJheTxJbnQzMj4BAAAAAAAAABcAAAAAQAAAA1Jhd0FycmF5PEludDY0PgEAAAAAAAAAGAAAAABAAAAZUmF3QXJyYXk8VUludDY0PgEAAAAAAAAAFwAAAABAAAACUmF3QXJyYXk8VUludDg+AQAAAAAAAAAsAAAAAEAAABhSYXdBcnJheTxzdGQuY29yZTpTdGFja1RyYWNlRWxlbWVudD4BAAAAAAAAACEAAAAAQAAABFJhd0FycmF5PHN0ZC5jb3JlOlN0cmluZz4BAAAAAAAAABEAAAAAQAAAFFJlZkZpZWxkcwEAAAAAAAAAEgAAAABAAAAVVmFsdWVGaWVsZAEAAAAAAAAAEQAAAABAAAAQY2pfZW50cnkkAQAAAAAAAAAmAAAAAEAAAAtkZWZhdWx0LkZ1bmMoZGVmYXVsdDo6RGlyaXZlZCkBAAAAAAAAABYAAAAAQAAADWRlZmF1bHQubWFpbigpAQAAAAAAAAAXAAAAAEAAABJkZWZhdWx0OkRpcml2ZWQBAAAAAAAAABQAAAAAQAAACGRlZmF1bHROYW1lMQEAAAAAAAAAEAAAAABAAAATcmVzZXJ2ZWQBAAAAAAAAAGAAAAAAQAAABXN0ZC5jb3JlOkF0b21pY0JveDxzdGQuY29yZTpPcHRpb248Q2xvc3VyZTwoc3RkLmNvcmU6VGhyZWFkLHN0ZC5jb3JlOkV4Y2VwdGlvbiktPlVuaXQ+Pj4BAAAAAAAAABwAAAAAQAAABnN0ZC5jb3JlOkF0b21pY0ludDY0AQAAAAAAAAB0AAAAAEAAABdzdGQuY29yZTpBdG9taWNSZWZlcmVuY2U8c3RkLmNvcmU6Qm94PHN0ZC5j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',
      'base64',
    ),
  );
  await fs.writeFile(
    path.join(fixtures, 'CjprofInstalled.java'),
    '// Exercise the Java API in the installed jar. No producer classpath is used.\nimport com.cjprof.jni.Cjprof;\nimport java.util.Collections;\n\nclass CjprofInstalled {\n    public static void main(String[] args) {\n        Cjprof.initialize();\n        if (!Cjprof.queryAllHeapSnapshot().isEmpty()) throw new AssertionError("unexpected initial snapshot");\n        if (!Cjprof.parseHeapSnapshotFiles(Collections.singletonList(args[0]))) throw new AssertionError("heap file was not parsed");\n        long id = Cjprof.getSnapshotIDByFilePath(args[0]);\n        if (Cjprof.queryAllHeapSnapshot().size() != 1 || Cjprof.getConstructorNodesBySnapshotID(id).isEmpty())\n            throw new AssertionError("heap graph not available through JNI");\n        Cjprof.cleanHeapSnapshotFiles(Collections.singletonList(id));\n        if (!Cjprof.queryAllHeapSnapshot().isEmpty()) throw new AssertionError("cleanup did not remove the snapshot");\n        System.out.println("CJPROF_INSTALLED_HEAP_GRAPH");\n    }\n}\n',
  );
  async function run(label, program, args, environment) {
    const result = spawnSync(program, args, {
      cwd: dir,
      env: environment,
      encoding: 'utf8',
      timeout: 120000,
    });
    await fs.writeFile(
      path.join(dir, label + '.json'),
      JSON.stringify(
        {
          argv: [program, ...args],
          cwd: dir,
          rc: result.status,
          signal: result.signal,
          error: result.error?.message,
          stdout: result.stdout,
          stderr: result.stderr,
        },
        null,
        2,
      ),
    );
    if (result.error || result.status !== 0)
      throw Object.assign(
        Error(
          `WINDOWS_CJPROF_PROCESS ${label} (status=${result.status}, signal=${result.signal}, err=${result.error?.message || ''})\nstderr:\n${result.stderr || ''}\nstdout:\n${result.stdout || ''}`,
        ),
        { rc: result.status ?? 1 },
      );
    return result.stdout;
  }
  const heap = JSON.parse(
    await run('cli', path.join(sdk, 'tools/bin/cjprof.exe'), ['heap', '-i', input, '--json'], env),
  );
  if (
    !heap.objects.some((heapObject) => heapObject.retainedSize > heapObject.shallowSize) ||
    !heap.constructors.length
  )
    throw Error('WINDOWS_CJPROF_HEAP_GRAPH');
  const lib = path.join(sdk, 'tools/lib');
  env = pathEnvironment(env, sdkPlatform('windows-x64'));
  const java = path.join(process.env.JAVA_HOME, 'bin/java.exe');
  const out = await run(
    'jni',
    java,
    [
      '-Xcheck:jni',
      '-Djava.library.path=' + lib,
      '--class-path',
      path.join(sdk, 'tools/share/java/cjprof.jar'),
      path.join(fixtures, 'CjprofInstalled.java'),
      input,
    ],
    {
      ...env,
      PATH: [
        lib,
        path.join(sdk, 'runtime/lib/windows_x86_64_cjnative'),
        path.join(sdk, 'lib/windows_x86_64_cjnative'),
        env.PATH,
      ].join(path.delimiter),
    },
  );
  if (!out.split(/\r?\n/).includes('CJPROF_INSTALLED_HEAP_GRAPH'))
    throw Error('WINDOWS_CJPROF_JNI_GRAPH');
}
