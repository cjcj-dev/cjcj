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

test('staticlibs phase compiles the 20 static build-members and leaves packages/cjc as the only executable', () => {
  const members = staticlibMembers(workspace);
  assert.equal(members.length, 20);
  assert.ok(!members.includes('packages/cjc'));
  assert.ok(!members.includes('packages/compiler_unittest'), 'compiler_unittest is not a build-member');
  assert.equal(checkStaticlibMembers(root, members).length, 20);
  const rewritten = rewriteBuildMembers(workspace, members);
  assert.deepEqual(workspaceBuildMembers(rewritten), members);
  const testMembersSection = rewritten.split('test-members')[1];
  assert.ok(testMembersSection && !testMembersSection.includes('"packages/cjc"'), 'test-members drops packages/cjc');
  assert.throws(() => staticlibMembers(rewritten), /must include packages\/cjc/);
});

test('none of the 20 staticlib packages declares or expands a macro package', () => {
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

test('Release builds each Darwin core in one Linux phase, without the staticlibs split', () => {
  const read = (name) => fs.readFileSync(path.join(root, '.github/workflows', name), 'utf8');
  const host = read('release-host-sdk.yml'), release = read('release.yml');
  for (const text of [host, release]) assert.doesNotMatch(text, /staticlibs|--phase\b|arm-host/i);
  // Stage 3 has a single build step for every platform; Darwin runs the Linux cjpm and compiler.
  assert.equal(host.match(/build-compiler\.mjs --stage stage3/g).length, 1);
  assert.match(host, /name: Build stage 3\n\s+run: \|-\n/);
  assert.match(host, /\[\[ "\$PLATFORM" != darwin-\* \]\] \|\| host_args=\(--platform "\$PLATFORM" --host-sdk \.\.\/linux-host\)/);
  assert.match(host, /windows-x64\|darwin-\*\) args\+=\(--platform "\$PLATFORM" --native \.\.\/base\/native\)/);
  assert.match(host, /name: Install Linux cjpm host SDK for cross builds\n\s+if: inputs\.platform != inputs\.seed_platform && runner\.os == 'Linux' && \(startsWith\(inputs\.platform, 'darwin-'\) \|\| inputs\.platform == 'windows-x64'\)\n\s+run: \|-\n\s+\[\[ -d \.\.\/linux-host \]\] \|\| node build\/setup\.mjs host-sdk --platform "\$SEED_PLATFORM" --out \.\.\/linux-host/);
  // Darwin asks setup.mjs for its own dependencies (Linux compilers plus the Mach-O tools).
  assert.equal(host.match(/\[\[ "\$PLATFORM" != darwin-\* \]\] \|\| deps_platform=\$PLATFORM/g).length, 2);
  // actions/cache hashes the literal path, so equivalent runner.temp paths would not share an entry.
  assert.match(host, /^ +path: &final_std_cache_path \.final-std-cache$/m);
  // An older seed or CI compiler gets this run's Linux native inputs, like the Windows build.
  assert.ok(host.includes("if: (inputs.bootstrap_mode == 'seed' || inputs.incremental) && inputs.platform != inputs.seed_platform"));
});
