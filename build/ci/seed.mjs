import fs from 'node:fs';
import path from 'node:path';
import {
  cleanSdkEnvironment, compareDottedVersion, copyTree, downloadFile, parseVersionNeeds, run, runCapture, sdkPlatform,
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

export function needsPrivateLoader(versions, hostGlibc) {
  return parseVersionNeeds(versions).some(({ version }) =>
    /^GLIBC_\d/.test(version) && compareDottedVersion(version.slice(6), hostGlibc) > 0,
  );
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
  const compiler = path.join(sdk, 'bin/cjc');
  if (host.os === 'linux') {
    const versions = runCapture('readelf', ['-WV', compiler], { env: { ...process.env, LC_ALL: 'C' } });
    if (needsPrivateLoader(versions, process.report.getReport().header.glibcVersionRuntime))
      await installPrivateLoader(sdk, host);
  }
  run(compiler, ['--version'], { env: cleanSdkEnvironment(path.resolve(sdk), host.key) });
}
