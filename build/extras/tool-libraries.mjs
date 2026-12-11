/**
 * Shared-library installation for extra tools (cjpm, cjlint, ...): copies only
 * libraries the SDK does not already ship and, on Linux, gives LLVM-linked ELF
 * tools a DT_RPATH so they never need third_party/llvm/lib on LD_LIBRARY_PATH.
 */

import fs from 'node:fs';
import path from 'node:path';
import { copyTree, ensureDir, isElfBinary, run, runCapture } from '../common.mjs';

const SHARED_LIB_FILE = /\.(?:dll|dylib|so(?:\.\d+)*)$/i;

export function sdkProvidedSharedLibs(sdk, platform) {
  const normalize = (name) => (platform.os === 'win32' ? name.toLowerCase() : name);
  const provided = new Set();
  const dirs = [
    'runtime/lib/' + platform.tuple,
    'lib/' + platform.tuple,
    'third_party/llvm/' + platform.llvmDirectory,
    // stdx ships as a standalone archive, never inside the packaged SDK: a tool
    // that loads a stdx DLL at runtime must carry it in tools/lib.
    ...(platform.os === 'win32' ? ['bin'] : []),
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
