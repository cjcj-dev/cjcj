import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  DARWIN_SPLIT_PLATFORMS,
  STATICLIBS_MANIFEST,
  checkStaticlibMembers,
  collectStaticlibArtifacts,
  packStaticlibs,
  rewriteBuildMembers,
  rewriteLinkPhasePackage,
  rewriteLinkPhaseWorkspace,
  staticlibMembers,
  staticlibPackageDirs,
  staticlibReleaseDir,
  unpackStaticlibs,
  validateStage3Phase,
  workspaceBuildMembers,
} from '../../build/compiler/darwin-split.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const workspace = fs.readFileSync(path.join(root, 'cjpm.toml'), 'utf8');

test('phase validation pins staticlibs to Linux and link to macOS for both Darwin targets', () => {
  assert.equal(validateStage3Phase({ stage: 'stage3' }), null);
  for (const [platform, triple] of Object.entries(DARWIN_SPLIT_PLATFORMS)) {
    assert.deepEqual(
      validateStage3Phase({ stage: 'stage3', platform, phase: 'staticlibs', 'staticlibs-out': 'o' }, 'linux'),
      { phase: 'staticlibs', triple },
    );
    assert.deepEqual(validateStage3Phase({ stage: 'stage3', platform, phase: 'link', staticlibs: 'i' }, 'darwin'), {
      phase: 'link',
      triple,
    });
    assert.throws(() => validateStage3Phase({ stage: 'stage3', platform, phase: 'staticlibs', 'staticlibs-out': 'o' }, 'darwin'), /Linux host/);
    assert.throws(() => validateStage3Phase({ stage: 'stage3', platform, phase: 'link', staticlibs: 'i' }, 'linux'), /macOS host/);
    assert.throws(() => validateStage3Phase({ stage: 'stage3', platform, phase: 'staticlibs' }, 'linux'), /--staticlibs-out/);
    assert.throws(() => validateStage3Phase({ stage: 'stage3', platform, phase: 'link' }, 'darwin'), /--staticlibs/);
  }
  assert.equal(DARWIN_SPLIT_PLATFORMS['darwin-arm64'], 'aarch64-apple-darwin');
  assert.equal(DARWIN_SPLIT_PLATFORMS['darwin-x64'], 'x86_64-apple-darwin');
  assert.throws(() => validateStage3Phase({ stage: 'stage2', platform: 'darwin-arm64', phase: 'link' }, 'darwin'), /stage3/);
  assert.throws(() => validateStage3Phase({ stage: 'stage3', platform: 'linux-x64', phase: 'staticlibs' }, 'linux'), /supports only/);
  assert.throws(() => validateStage3Phase({ stage: 'stage3', platform: 'darwin-arm64', phase: 'bogus' }, 'linux'), /invalid --phase/);
});

test('staticlibs phase compiles the 19 static build-members and leaves packages/cjc as the only executable', () => {
  const members = staticlibMembers(workspace);
  assert.equal(members.length, 19);
  assert.ok(!members.includes('packages/cjc'));
  assert.ok(!members.includes('packages/compiler_unittest'), 'compiler_unittest is not a build-member');
  assert.equal(checkStaticlibMembers(root, members).length, 19);
  const rewritten = rewriteBuildMembers(workspace, members);
  assert.deepEqual(workspaceBuildMembers(rewritten), members);
  const testMembersSection = rewritten.split('test-members')[1];
  assert.ok(testMembersSection && !testMembersSection.includes('"packages/cjc"'), 'test-members drops packages/cjc');
  assert.throws(() => staticlibMembers(rewritten), /must include packages\/cjc/);
});

test('none of the 19 staticlib packages declares or expands a macro package', () => {
  for (const member of staticlibMembers(workspace)) {
    const stack = [path.join(root, member, 'src')];
    while (stack.length) {
      const dir = stack.pop();
      for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
        const file = path.join(dir, entry.name);
        if (entry.isDirectory()) stack.push(file);
        else if (entry.name.endsWith('.cj') && !entry.name.endsWith('_test.cj')) {
          const code = fs.readFileSync(file, 'utf8').replace(/\/\/.*$/gm, '').replace(/"(?:\\.|[^"\\])*"/g, '""');
          assert.doesNotMatch(code, /^\s*macro\s+package\b/m, file);
          assert.doesNotMatch(code, /@(Derive|Test|TestCase|Assert|Expect)\b/, file);
        }
      }
    }
  }
});

function fakeRelease(dir, names) {
  for (const name of names) {
    fs.mkdirSync(path.join(dir, name), { recursive: true });
    fs.writeFileSync(path.join(dir, name, `lib${name}.a`), '!<arch>\n');
    fs.writeFileSync(path.join(dir, name, `${name}.cjo`), 'cjo');
  }
  fs.mkdirSync(path.join(dir, 'bin'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'bin', 'stale.a'), 'x');
}

test('staticlib archives round-trip from the cross <triple>/release dir into the native release dir', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'darwin-split-'));
  try {
    const names = ['basic', 'macro_pkg', 'driver'];
    const triple = 'aarch64-apple-darwin';
    const cross = staticlibReleaseDir(path.join(tmp, 'linux.target'), triple, { cross: true });
    assert.equal(cross, path.join(tmp, 'linux.target', triple, 'release'));
    fakeRelease(cross, names);
    const out = path.join(tmp, 'pack');
    const manifest = packStaticlibs({ releaseDir: cross, outDir: out, platform: 'darwin-arm64', triple, packages: names });
    assert.equal(manifest.files.length, 6);
    assert.ok(manifest.files.every((rel) => !rel.startsWith('bin/')));
    assert.ok(fs.existsSync(path.join(out, STATICLIBS_MANIFEST)));
    const native = staticlibReleaseDir(path.join(tmp, 'mac.target'), triple, { cross: false });
    assert.equal(native, path.join(tmp, 'mac.target', 'release'));
    const unpacked = unpackStaticlibs({ archiveDir: out, releaseDir: native, platform: 'darwin-arm64', triple });
    assert.deepEqual(collectStaticlibArtifacts(native, names), manifest.files);
    const pkgDirs = staticlibPackageDirs(out, unpacked);
    assert.deepEqual(pkgDirs, names.slice().sort().map((n) => path.resolve(out, n)));
    const linkWs = rewriteLinkPhaseWorkspace(workspace);
    assert.deepEqual(workspaceBuildMembers(linkWs), ['packages/cjc']);
    assert.doesNotMatch(linkWs, /"packages\/sema"/);
    const cjcToml = fs.readFileSync(path.join(root, 'packages/cjc/cjpm.toml'), 'utf8');
    const linkPkg = rewriteLinkPhasePackage(cjcToml, triple, pkgDirs);
    assert.doesNotMatch(linkPkg, /^\[dependencies\]/m);
    assert.doesNotMatch(linkPkg, /^\[test-dependencies\]/m);
    assert.match(linkPkg, /\[target\.aarch64-apple-darwin\.bin-dependencies\]/);
    assert.match(linkPkg, /path-option = \[/);
    assert.match(linkPkg, /\[target\.aarch64-apple-darwin\]/);
    assert.throws(
      () => unpackStaticlibs({ archiveDir: out, releaseDir: native, platform: 'darwin-x64', triple: 'x86_64-apple-darwin' }),
      /built for darwin-arm64/,
    );
    fs.rmSync(path.join(out, 'driver', 'driver.cjo'));
    assert.throws(() => unpackStaticlibs({ archiveDir: out, releaseDir: path.join(tmp, 'n2'), platform: 'darwin-arm64', triple }), /missing driver\/driver.cjo/);
    fs.rmSync(path.join(cross, 'basic', 'libbasic.a'));
    assert.throws(() => packStaticlibs({ releaseDir: cross, outDir: path.join(tmp, 'p2'), platform: 'darwin-arm64', triple, packages: names }), /basic: \.a/);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('build-compiler wires --phase staticlibs and --phase link through the split helpers', () => {
  const text = fs.readFileSync(path.join(root, 'build/build-compiler.mjs'), 'utf8');
  assert.match(text, /const split = validateStage3Phase\(options\)/);
  assert.match(text, /split\?\.phase === 'staticlibs'\)\s*return withDarwinWorkSdk/);
  assert.match(text, /else if \(staticlibsSdk\) crossTarget = split\.triple/);
  assert.match(text, /rewriteBuildMembers\(await fs\.readFile\(manifest, 'utf8'\), members\)/);
  assert.match(text, /unpackStaticlibs\(\{/);
  assert.match(text, /rewriteLinkPhaseWorkspace\(/);
  assert.match(text, /rewriteLinkPhasePackage\(/);
  assert.match(text, /if \(split\?\.phase !== 'staticlibs'\)\s*run\(process\.execPath, \[source \+ '\/runtime_shim\/build_shim\.mjs'\]/);
  const packAt = text.indexOf('packStaticlibs({');
  assert.ok(packAt > 0 && packAt < text.indexOf("const product = await resolveProductBinary(release + '/bin'"), 'staticlibs returns before linking bin/cjc');
});

test('MachO STATIC_LIB output archives directly and only OBJ uses Apple ld -r', () => {
  const machO = fs.readFileSync(path.join(root, 'packages/driver/src/MachO.cj'), 'utf8');
  assert.match(machO, /driverOptions\.outputMode == OutputMode\.OBJ && !driverOptions\.IsLTOEnabled\(\)\) \{\s*return PerformPartialLinkAndContinue/);
  assert.match(machO, /OutputMode\.STATIC_LIB\) \{\s*return GenerateArchiveTool\(objFiles\)/);
});

test('assemble passes the stage 3 phase through the darwin-x64-on-arm64 cross path', async () => {
  const fsMod = await import('node:fs');
  const text = fsMod.readFileSync(new URL('../../build/build-compiler.mjs', import.meta.url), 'utf8');
  const calls = [...text.matchAll(/\(sdk\) => assembleStage\(([^)]*)\)/g)].map((m) => m[1]);
  assert.ok(calls.length >= 2);
  for (const args of calls) assert.equal(args, 'options, sdk, pgo, split');
});

test('macOS and Linux share a workspace-relative final std cache path', () => {
  const text = fs.readFileSync(path.join(root, '.github/workflows/release-host-sdk.yml'), 'utf8');
  // actions/cache hashes the literal path, so even equivalent runner.temp paths differ by OS.
  assert.match(text, /^ +path: &final_std_cache_path \.final-std-cache$/m);
  const restore = text.slice(text.indexOf('id: darwin_std_cache'), text.indexOf('- name: Stage cached Darwin final std'));
  assert.match(restore, /^ +path: \*final_std_cache_path$/m);
});

test('release-host-sdk wires phase staticlibs on Linux and phase link on macOS with a fallback', async () => {
  const fsMod = await import('node:fs');
  const text = fsMod.readFileSync(new URL('../../.github/workflows/release-host-sdk.yml', import.meta.url), 'utf8');
  assert.match(text, /--phase staticlibs --staticlibs-out \.\.\/darwin-staticlibs/);
  assert.match(text, /host_args\+=\(--platform "\$PLATFORM" --phase link --staticlibs \.\.\/darwin-staticlibs\)/);
  assert.match(text, /inc\+=\(--phase link --staticlibs \.\.\/darwin-staticlibs\)/);
  assert.match(text, /DARWIN_STATICLIBS: \$\{\{ needs\.darwin-staticlibs\.outputs\.ready == 'true' \}\}/);
  assert.match(text, /name: darwin-staticlibs-\$\{\{ inputs\.platform \}\}/);
  assert.match(text, /cjcj-stage3-v3-\$\{\{ inputs\.platform \}\}-staticlibs-/);
  assert.match(text, /needs: \[stdlib-cache-probe, stdlib-shard, darwin-staticlibs\]/);
  // The single-phase build steps (and their self-check gates) stay unconditional fallbacks.
  assert.match(text, /name: Build stage 3\n\s+if: inputs\.platform != 'darwin-x64'\n/);
  assert.match(text, /name: Cross-build stage 3 with the ARM64 compiler\n\s+if: inputs\.platform == 'darwin-x64'\n/);
  assert.match(text, /Self-check the Intel stage 3 compiler under Rosetta/);
  // Full bootstrap stage2 lacks tools/bin/cjpm; darwin-staticlibs must install linux-host and pass --host-sdk.
  const staticlibsBlock = text.slice(text.indexOf('\n  darwin-staticlibs:\n'));
  assert.match(staticlibsBlock, /if: inputs\.bootstrap_mode != 'seed'\n\s+run: node build\/setup\.mjs host-sdk --platform linux-x64 --out \.\.\/linux-host/);
  assert.match(staticlibsBlock, /if \[\[ "\$BOOTSTRAP_MODE" != seed \]\]; then\n\s+host_args=\(--host-sdk \.\.\/linux-host\)/);
  assert.match(staticlibsBlock, /--sdk \.\.\/stage2 "\$\{host_args\[@\]\}"/);
  assert.match(staticlibsBlock, /needs\.stdlib-cache-probe\.outputs\.hit == 'true' \|\| needs\.stdlib-shard\.result == 'success'/);
  assert.match(staticlibsBlock, /name: Restore cached Darwin final std/);
  // Fast and incremental runs feed an older Linux SDK: accept the fast seed and stage this run's
  // Linux native inputs, exactly like the Linux and Windows stage 3 builds do.
  assert.match(staticlibsBlock, /unpack-sdk --archives stage2\.tar,host-sdk\.tar,ci-sdk\.tar\.gz,release-sdk\.tar\.gz --dir \.\.\/stage2 --verify required --fast-seed "\$INCREMENTAL"\n/);
  for (const name of ['Download Linux native base', 'Stage current Linux tools'])
    assert.match(staticlibsBlock, new RegExp(`name: ${name} for the seed or incremental compiler\\n\\s+if: inputs\\.bootstrap_mode == 'seed' \\|\\| inputs\\.incremental\\n`));
});
