import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  LINUX_MAX_CXXABI, LINUX_MAX_GLIBC, LINUX_MAX_GLIBCXX,
  cleanSdkEnvironment, compareDottedVersion, copyTree, downloadFile, parseVersionNeeds, readVersionNeeds,
  rmrf, run, runCapture, sdkPlatform,
} from '../common.mjs';

// Release #93 ran on Noble. Its compiler needs GLIBC_2.38, while new Linux
// products must link against Jammy. Pin the loader and C++ runtime from the
// Ubuntu noble/main signed package indices, exclusively for the seed process.
const noble = {
  x64: {
    mirror: 'https://archive.ubuntu.com/ubuntu',
    arch: 'amd64',
    triplet: 'x86_64-linux-gnu',
    loader: 'ld-linux-x86-64.so.2',
    libc: 'af36c7ac770770fe3d3c10e85d6bc538e76e57570ba7db7d397fb9f654783ef3',
    cxx: '4863e880d6ee538e4734c430c5579c1ac933b88a42c25bc9980d0f148c54b21e',
  },
  arm64: {
    mirror: 'https://ports.ubuntu.com/ubuntu-ports',
    arch: 'arm64',
    triplet: 'aarch64-linux-gnu',
    loader: 'ld-linux-aarch64.so.1',
    libc: '04d7cb73e608b41713b63ef915577f7f5d75e95b1b33174e82e05687fdb6cfaf',
    cxx: 'cd9ad360c8eee25e1fd9869303f4782eeaa47723594e85631c3def7ec42c3b08',
  },
};

export function needsPrivateLoader(versions, hostGlibc = LINUX_MAX_GLIBC) {
  const ceilings = { GLIBC: hostGlibc, GLIBCXX: LINUX_MAX_GLIBCXX, CXXABI: LINUX_MAX_CXXABI };
  return parseVersionNeeds(versions).some(({ version }) => {
    if (version === 'GLIBC_PRIVATE' || version.startsWith('GLIBC_ABI_')) return true;
    const [family, required] = version.split('_');
    return compareDottedVersion(required, ceilings[family]) > 0;
  });
}

export function seedNeedsPrivateLoader(sdk, tuple, readelf = readVersionNeeds) {
  const runtime = path.join(sdk, 'runtime/lib', tuple);
  const libraries = ['libcangjie-runtime.so', 'libboundscheck.so']
    .map(name => path.join(runtime, name)).filter(file => fs.existsSync(file));
  return [path.join(sdk, 'bin/cjc'), ...libraries].some(file => needsPrivateLoader(readelf(file)));
}

async function installPrivateLoader(sdk, host) {
  const pin = noble[host.arch];
  const root = path.resolve(sdk) + '.loader';
  for (const [pkg, sha256] of [
    ['g/glibc/libc6_2.39-0ubuntu8', pin.libc],
    ['g/gcc-14/libstdc++6_14-20240412-0ubuntu1', pin.cxx],
  ]) {
    const file = path.join(root, path.basename(pkg) + '.deb');
    await downloadFile(`${pin.mirror}/pool/main/${pkg}_${pin.arch}.deb`, file, { sha256 });
    run('dpkg-deb', ['-x', file, root]);
  }
  const lib = path.join(root, 'usr/lib', pin.triplet);
  const compiler = path.join(sdk, 'bin/cjc');
  // cjc uses /proc/self/cmdline. A shell wrapper invoking ld.so would pass
  // loader arguments to the compiler. Relocate just its disposable working copy.
  const rpath = runCapture('patchelf', ['--print-rpath', compiler]).trim();
  const working = path.join(root, 'working-cjc');
  copyTree(compiler, working);
  run('patchelf', [
    '--set-interpreter', path.join(lib, pin.loader), '--force-rpath',
    '--set-rpath', [lib, rpath].filter(Boolean).join(':'), working,
  ]);
  const original = path.join(root, 'original-cjc');
  if (!fs.existsSync(original)) fs.linkSync(compiler, original);
  fs.renameSync(working, compiler);
}

// For native stage3-std the static AST library, schema, flatc and LLVM tools
// must come from the current native base. Cross stages overlay their own tuple.
export async function prepareNativeSeed(sdk, native, host = sdkPlatform()) {
  const ast = 'libcangjie-ast-support.a';
  const relative = path.join('lib', host.tuple, ast);
  copyTree(path.join(native, fs.existsSync(path.join(native, ast)) ? ast : relative), path.join(sdk, relative));
  for (const rel of ['schema', 'include/flatbuffers', 'third_party/flatbuffers/bin', 'third_party/llvm']) {
    const dest = path.join(sdk, rel);
    fs.rmSync(dest, { recursive: true, force: true });
    copyTree(path.join(native, rel), dest, { mode: fs.constants.COPYFILE_FICLONE });
  }
  if (host.os === 'linux' && seedNeedsPrivateLoader(sdk, host.tuple))
    await installPrivateLoader(sdk, host);

  // Exercise code generation without linking against the seed's older runtime.
  const compiler = path.resolve(sdk, 'bin/cjc');
  const env = cleanSdkEnvironment(path.resolve(sdk), host.key);
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), 'native-seed-'));
  try {
    run(compiler, ['--version'], { env, cwd });
    fs.writeFileSync(path.join(cwd, 'probe.cj'), 'main() {}\n');
    run(compiler, ['probe.cj', '--experimental', '--output-type=obj', '-O2', '-o', 'probe.o'], {
      env, cwd, timeout: 120_000,
    });
    const object = fs.statSync(path.join(cwd, 'probe.o'), { throwIfNoEntry: false });
    if (!object?.isFile() || !object.size) throw Error('seed compiler produced no object');
  } finally {
    rmrf(cwd);
  }
}
