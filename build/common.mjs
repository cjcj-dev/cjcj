#!/usr/bin/env node
/**
 * Shared helpers for the build/*.mjs entrypoints.
 *
 * This module is a stable facade: the implementation lives in focused modules
 * under build/lib/, and everything is re-exported here so that entrypoints,
 * tests, runtime_shim/build_shim.mjs and CI snippets keep importing from
 * './common.mjs'. Entrypoints should import shared helpers from this file
 * (not from build/lib directly) so test fixtures can substitute them.
 */

export {
  repo,
  loadPins,
  main,
  jobs,
  parseCliArgs,
  appendGithubEnv,
  appendGithubPath,
} from './lib/cli.mjs';
export { compilerInvocation, run, runCapture } from './lib/process.mjs';
export {
  ensureDir,
  rmrf,
  copyTree,
  copySource,
  sha256File,
  tar,
  extractArchive,
  extractSdkArchive,
  isElfBinary,
} from './lib/files.mjs';
export { downloadFile, gitFetchCommit } from './lib/download.mjs';
export {
  LINUX_MAX_GLIBC,
  LINUX_MAX_GLIBCXX,
  LINUX_MAX_CXXABI,
  compareDottedVersion,
  isExecutableOrSharedElf,
  parseVersionNeeds,
  readVersionNeeds,
  verifyLinuxElfGlibcCeiling,
} from './lib/elf-glibc.mjs';
export {
  PLATFORMS,
  sdkPlatform,
  crossTuples,
  RELEASE_TARGETS,
  darwinX64OnArm,
  winX64OnLinux,
  homebrewPrefix,
  checkDarwinX64,
} from './lib/platforms.mjs';
export { compilerHeap, parallelCompilerBudget, compilerStageBudget } from './lib/budget.mjs';
export {
  pathEnvironment,
  shimCompileEnvironment,
  shimCxx,
  sdkEnvironment,
  nativeBuildEnvironment,
  cleanSdkEnvironment,
  resolveHostPython,
} from './lib/environment.mjs';
export { withDarwinWorkSdk, overlayDarwinStdTuple, darwinStdTargetArgs } from './lib/work-sdk.mjs';
export {
  requireCompilerInclude,
  WINDOWS_DUPLICATE_LLVM_TOOL_DLLS,
  configureWindowsCpythonSccache,
  installCjdb,
  patchEnvsetupContent,
  installEnvsetup,
} from './lib/sdk-install.mjs';
export {
  RUNTIME_LAYOUT_FILES,
  computeLlvmFingerprint,
  parseRuntimeLayoutSources,
  resolvePriorPrepareRun,
  tryReuseLlvmNative,
  verifyNativeBaseRefs,
} from './lib/llvm-fingerprint.mjs';
