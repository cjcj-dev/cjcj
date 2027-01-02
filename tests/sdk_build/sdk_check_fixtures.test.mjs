import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { repo } from '../../build/common.mjs';
import { sdkPlatform } from '../../build/lib/platforms.mjs';
import { prependLoaderPath } from '../../build/sdk-checks/packages.mjs';

const packagesCheckFile = path.join(repo, 'build/sdk-checks/packages.mjs');
const testSdkFile = path.join(repo, 'build/test-sdk.mjs');
const toolsCheckFile = path.join(repo, 'build/sdk-checks/tools.mjs');

function extractMacroInstallBody(source) {
  const start = source.indexOf('export async function macroInstall');
  const end = source.indexOf('export async function verifyInstalledRegex');
  assert.ok(start >= 0 && end > start, 'failed to locate macroInstall in build/sdk-checks/packages.mjs');
  return source.slice(start, end);
}

test('macroInstall artifact and chain import match macro_same_runtime fixture package and markers', async (t) => {
  const packagesSource = fs.readFileSync(packagesCheckFile, 'utf8');
  const macroInstallBody = extractMacroInstallBody(packagesSource);

  const defPath = path.join(repo, 'tests/integration/macro_same_runtime/def.cj');
  const usePath = path.join(repo, 'tests/integration/macro_same_runtime/use.cj');
  const defSource = fs.readFileSync(defPath, 'utf8');
  const useSource = fs.readFileSync(usePath, 'utf8');

  const pkgMatch = defSource.match(/^\s*(?:protected\s+)?macro\s+package\s+([A-Za-z_][A-Za-z0-9_.]*)/m);
  assert.ok(pkgMatch, 'def.cj must declare a macro package');
  const declaredPkg = pkgMatch[1];

  const macroMatch = defSource.match(/^\s*public\s+macro\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(/m);
  assert.ok(macroMatch, 'def.cj must declare a public macro');
  const declaredMacro = macroMatch[1];

  const defMarkerMatch = defSource.match(/println\("([^"]+)"\)/);
  assert.ok(defMarkerMatch, 'def.cj must print a marker line');
  const useMarkerMatch = useSource.match(/println\("([^"]+)"\)/);
  assert.ok(useMarkerMatch, 'use.cj must print a marker line');

  assert.match(useSource, new RegExp(`^\\s*import\\s+${declaredPkg}\\.\\*`, 'm'));
  assert.match(useSource, new RegExp(`@${declaredMacro}\\b`));

  await t.test('macro-definition artifact matches def.cj macro package', () => {
    const artifactMatch = macroInstallBody.match(
      /invoke\('macro-definition'[\s\S]*?artifact\(path\.join\(work,\s*'lib-macro_([^']+)'\s*\+\s*native\.shared\)\)/,
    );
    assert.ok(artifactMatch, 'macroInstall must assert the compiled macro artifact after macro-definition');
    assert.equal(
      artifactMatch[1],
      declaredPkg,
      `macroInstall macro-definition artifact package '${artifactMatch[1]}' must match def.cj macro package '${declaredPkg}'`,
    );
    assert.ok(
      macroInstallBody.includes(`'${defMarkerMatch[1]}'`),
      `macroInstall must assert def.cj marker '${defMarkerMatch[1]}'`,
    );
    assert.ok(
      macroInstallBody.includes(`'${useMarkerMatch[1]}'`),
      `macroInstall must assert use.cj marker '${useMarkerMatch[1]}'`,
    );
  });

  await t.test('chain.cj imports def.cj macro package and invokes its macro', () => {
    const chainMatch = macroInstallBody.match(/source\(\s*'chain\.cj',\s*`([\s\S]*?)`,\s*\)/);
    assert.ok(chainMatch, 'macroInstall must define inline chain.cj source');
    const chainSource = chainMatch[1];
    const chainImports = [...chainSource.matchAll(/^\s*import\s+([A-Za-z_][A-Za-z0-9_.]*)\.\*/gm)].map(
      (match) => match[1],
    );
    const importedMacroPkgs = chainImports.filter(
      (pkg) => !pkg.startsWith('std.') && pkg !== 'sdkhelper',
    );
    assert.deepEqual(
      importedMacroPkgs,
      [declaredPkg],
      `macroInstall chain.cj imports ${JSON.stringify(importedMacroPkgs)}, expected [${JSON.stringify(declaredPkg)}]`,
    );
    assert.match(chainSource, new RegExp(`@${declaredMacro}\\b`));
  });
});

test('inline packages and macro artifacts in build/sdk-checks/packages.mjs are self-consistent', () => {
  const source = fs.readFileSync(packagesCheckFile, 'utf8');

  // Every static URL fixture loaded by packages.mjs must exist.
  const baseUrl = pathToFileURL(packagesCheckFile);
  const urls = [...source.matchAll(/new URL\(\s*'([^']+)'\s*,\s*import\.meta\.url\s*\)/g)];
  assert.ok(urls.length >= 2, 'expected macro_same_runtime fixture URLs in packages.mjs');
  for (const [, rel] of urls) {
    const target = fileURLToPath(new URL(rel, baseUrl));
    assert.ok(fs.existsSync(target), `packages.mjs fixture URL '${rel}' resolved to missing file ${target}`);
  }

  // Every inline `macro package <pkg>` must correspond to a checked `lib-macro_<pkg>` artifact.
  const inlineMacroPkgs = [
    ...source.matchAll(/(?:^|[`'"])macro package ([A-Za-z_][A-Za-z0-9_.]*)\b/gm),
  ].map((match) => match[1]);
  assert.deepEqual(inlineMacroPkgs.sort(), ['sdkchain', 'sdkdynamic', 'sdkprobe']);
  for (const pkg of inlineMacroPkgs) {
    assert.ok(
      source.includes(`lib-macro_${pkg}`),
      `packages.mjs declares inline macro package '${pkg}' without checking lib-macro_${pkg}`,
    );
  }

  // macroInstall must resolve runtime tuples via native.tuple rather than stringifying raw platform input.
  const macroInstallBody = extractMacroInstallBody(source);
  assert.ok(
    !/platform\s*\+\s*'_cjnative'/.test(macroInstallBody),
    'macroInstall must use native.tuple instead of platform + "_cjnative"',
  );
});

test('precompiledStdxMacros aligns loader path and macro artifact naming across Linux, Darwin, and Windows', () => {
  const source = fs.readFileSync(packagesCheckFile, 'utf8');
  const start = source.indexOf('export async function precompiledStdxMacros');
  const end = source.indexOf('export async function macroInstall');
  assert.ok(start >= 0 && end > start);
  const body = source.slice(start, end);

  assert.match(body, /const modules = path\.join\(stdx, native\.tuple, 'static', 'stdx'\);/);
  assert.match(body, /const libraries = path\.join\(stdx, native\.tuple, 'dynamic', 'stdx'\);/);
  assert.match(body, /const inputs = \['chir\.to_string_macro', 'plugin'\]\.flatMap/);
  assert.match(body, /'lib-macro_stdx\.' \+ name \+ native\.shared/);
  assert.match(body, /\['-L', libraries, '-lstdx\.plugin\.manager', '-lstdx\.chir'\]/);

  for (const [key, loader, sep] of [
    ['linux-x64', 'LD_LIBRARY_PATH', ':'],
    ['linux-aarch64', 'LD_LIBRARY_PATH', ':'],
    ['darwin-arm64', 'DYLD_FALLBACK_LIBRARY_PATH', ':'],
    ['darwin-x64', 'DYLD_FALLBACK_LIBRARY_PATH', ':'],
    ['windows-x64', 'PATH', ';'],
  ]) {
    const native = sdkPlatform(key);
    assert.equal(native.loader, loader, key);
    const dynamicDir = `/stdx/${native.tuple}/dynamic/stdx`;
    const env = prependLoaderPath({ [loader]: '/sdk/runtime' }, native, dynamicDir);
    assert.equal(env[loader], `${dynamicDir}${sep}/sdk/runtime`, key);
  }
});

test('all repository test and fixture paths referenced by test-sdk.mjs and sdk-checks exist', () => {
  const refs = new Set();
  for (const file of [testSdkFile, toolsCheckFile, packagesCheckFile]) {
    const source = fs.readFileSync(file, 'utf8');
    for (const match of source.matchAll(/['"`](?:\.\.\/\.\.\/|\/)?((?:tests|runtime_shim\/tests)\/[A-Za-z0-9_./-]+\.(?:cj|mjs|py|sh))['"`]/g)) {
      refs.add(match[1]);
    }
  }
  assert.ok(refs.size >= 10, `expected at least 10 fixture/test references, found ${refs.size}`);
  for (const rel of refs) {
    assert.ok(fs.existsSync(path.join(repo, rel)), `referenced SDK check fixture does not exist: ${rel}`);
  }

  // Verify test-sdk.mjs smoke expectations match external .cj fixtures.
  const testSdk = fs.readFileSync(testSdkFile, 'utf8');
  const stackOverflowFixture = fs.readFileSync(
    path.join(repo, 'tests/native_programs/stack_overflow_alignment.cj'),
    'utf8',
  );
  assert.ok(stackOverflowFixture.includes('println("SOFE_CAUGHT_OK")'));
  assert.ok(testSdk.includes("'SOFE_CAUGHT_OK'"));
});
