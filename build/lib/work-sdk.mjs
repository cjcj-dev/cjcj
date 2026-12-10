/**
 * Temporary "work SDK" support for stage builds whose target binaries cannot run
 * on the build host (darwin-x64 on arm64, windows-x64 on linux-x64): the host
 * SDK is cloned and only target resources are overlaid on top of it.
 */

import sync from 'node:fs';
import path from 'node:path';
import { copyTree, ensureDir, rmrf } from './files.mjs';

// Copy the host SDK and overlay only target resources, keeping host binaries intact.
export async function withDarwinWorkSdk(parent, prefix, build) {
  ensureDir(path.dirname(prefix));
  const sdk = sync.mkdtempSync(prefix);
  try {
    copyTree(parent, sdk, { mode: sync.constants.COPYFILE_FICLONE });
    return await build(sdk);
  } finally {
    rmrf(sdk);
  }
}

export function overlayDarwinStdTuple(source, sdk, tuple) {
  for (const dir of ['lib/' + tuple, 'runtime/lib/' + tuple, 'modules/' + tuple])
    copyTree(path.join(source, dir), path.join(sdk, dir));
}

export const darwinStdTargetArgs = (env) => [
  '--target',
  'darwin-x86_64',
  '--target-toolchain',
  '/usr/bin',
  '--target-sysroot',
  env.SDKROOT,
];
