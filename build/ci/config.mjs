/**
 * Single source of truth for CI/CD topology: runner images, host platform
 * tables, cross-std targets, workflow_dispatch modes and their defaults.
 *
 * Workflows never embed these tables (no inline fromJSON('{...}') maps); the
 * planners in ./plans.mjs and ../release-plan.mjs turn them into job matrices,
 * and tests/sdk_build/ci_modules.test.mjs keeps the workflow_dispatch
 * defaults/options in .github/workflows/*.yml in sync with this module.
 */

import { PLATFORMS, WASM_TARGETS } from '../lib/platforms.mjs';

/** Every host SDK the project ships, in release order. */
export const ALL_PLATFORMS = Object.freeze(Object.keys(PLATFORMS));

const runner = (platform) => {
  const entry = PLATFORMS[platform];
  if (!entry) throw Error(`unknown platform '${platform}'`);
  return entry.runner;
};

const DARWIN_ON_LINUX = Object.freeze({ 'darwin-arm64': 'ubuntu-24.04', 'darwin-x64': 'ubuntu-24.04' });

/**
 * Runner image overrides relative to PLATFORMS[*].runner. Every Darwin and iOS build and package
 * job is cross-compiled on Linux against the cached Apple SDKs; Release reserves macOS only for
 * smoke-darwin-arm64 and smoke-darwin-x64 (and for apple-sdks-pack when that cache is empty).
 * - prepare: every windows-x64 job is cross-built on Linux with llvm-mingw too.
 * - core: windows-x64 final std + stage 3 are cross-built on Linux too.
 * - cross: keyed by host or by cross-std target.
 */
export const RUNNER_OVERRIDES = Object.freeze({
  prepare: Object.freeze({ 'windows-x64': 'ubuntu-24.04', ...DARWIN_ON_LINUX }),
  core: Object.freeze({ 'windows-x64': 'ubuntu-24.04', ...DARWIN_ON_LINUX }),
  extras: DARWIN_ON_LINUX,
  cross: Object.freeze({
    ...DARWIN_ON_LINUX,
    'ios-aarch64': 'ubuntu-24.04',
    'ios-simulator-aarch64': 'ubuntu-24.04',
    'ios-simulator-x86_64': 'ubuntu-24.04',
  }),
  package: DARWIN_ON_LINUX,
});

/** macOS images Release uses to run (never build) the packaged Darwin SDKs. */
export const DARWIN_SMOKE_ARM64_RUNNER = 'macos-26';
export const DARWIN_SMOKE_X64_RUNNER = 'macos-15-intel';

/**
 * apple-sdks-pack only copies Xcode's SDKs and universal compiler-rt (Prepare also builds Intel cjbind),
 * so it stays off the Apple Silicon macOS pool that smoke-darwin-arm64 needs.
 */
export const APPLE_SDKS_PACK_RUNNER = 'macos-15-intel';

export const prepareRunner = (platform) => RUNNER_OVERRIDES.prepare[platform] ?? runner(platform);

/** Hosts whose native base feeds the CI SDKs built by Prepare. */
export const CI_SDK_PLATFORM = 'linux-x64';
export const CI_SDK_PLATFORMS = Object.freeze(['linux-x64', 'linux-aarch64']);

/** ci.yml build-and-smoke matrix. */
export const CI_HOSTS = Object.freeze(
  ['linux-x64', 'linux-aarch64'].map((platform) => Object.freeze({ platform, runner: runner(platform) })),
);

/**
 * Upper bound for `cjpm test --parallel <N>` on a CI test shard. std.unittest runs each
 * worker as a separate process and hands it whole @Test classes, and it caps workers at
 * five per test package. Each worker loads the full test binary, so the count is also
 * bounded by the runner's job count (os.availableParallelism) in test-sdk.mjs.
 */
export const CI_TEST_WORKER_LIMIT = 4;

/**
 * Balanced shards for `test-sdk.mjs --mode packages` in ci.yml.
 * testWorkers opts a shard into `cjpm test --parallel`. Only shards whose tests were
 * audited for cross-class sharing (fixed file paths outside TMPDIR or shared SDK files)
 * set it; the rest run every test class in one process.
 * Every workspace test-member in cjpm.toml appears in exactly one shard, and every
 * packages/compiler_unittest @Test class in exactly one compiler-unittest-* shard (verified by tests/sdk_build/ci_modules.test.mjs).
 */
export const CI_TEST_SHARDS = Object.freeze([
  Object.freeze({
    shard: 'frontend',
    testWorkers: CI_TEST_WORKER_LIMIT,
    modules: Object.freeze([
      'cjcj::basic',
      'cjcj::utils',
      'cjcj::flatbuffers',
      'cjcj::option',
      'cjcj::lex',
      'cjcj::ast',
      'cjcj::lltext',
    ]),
  }),
  Object.freeze({
    shard: 'frontend-parse',
    testWorkers: CI_TEST_WORKER_LIMIT,
    modules: Object.freeze([
      'cjcj::parse',
      'cjcj::conditional_compilation',
      'cjcj::modules',
      'cjcj::macro_pkg',
      'cjcj::mangle',
    ]),
  }),
  // sema is the largest frontend package (~109k source lines, 236 @TestCase) and was
  // the long pole of the old combined frontend shard (25m41s), so it runs on its own.
  Object.freeze({
    shard: 'sema',
    testWorkers: CI_TEST_WORKER_LIMIT,
    modules: Object.freeze(['cjcj::sema']),
  }),
  // chir carries ~2/3 of the backend @TestCase count (781 of ~1.2k), so it runs alone.
  Object.freeze({
    shard: 'chir',
    testWorkers: CI_TEST_WORKER_LIMIT,
    modules: Object.freeze(['cjcj::chir']),
  }),
  // The combined backend shard (codegen through cjc) was the CI long pole at 13m45s.
  // codegen carries 373 of its 618 @TestCase and the largest test build (~38k source
  // + ~17k test lines), so it runs on its own leg. Both legs test a subset of the old
  // shard's modules and build a subset of its dependency closure, so neither can be
  // slower than the combined shard was.
  Object.freeze({
    shard: 'codegen',
    testWorkers: CI_TEST_WORKER_LIMIT,
    modules: Object.freeze([
      'cjcj::codegen',
      // meta_transformation depends on cjcj::chir; codegen already builds chir here,
      // so keeping it out of 'frontend' stops that shard compiling sema and chir.
      'cjcj::meta_transformation',
    ]),
  }),
  // Split incremental_compilation + frontend + frontend_tool off backend so driver + cjc
  // run faster in parallel while 'backend' keeps 'cjc' for sccache saving.
  Object.freeze({
    shard: 'backend-frontend',
    modules: Object.freeze([
      'cjcj::incremental_compilation',
      'cjcj::frontend',
      'cjcj::frontend_tool',
    ]),
  }),
  // Keep the 'backend' name: ci.yml saves the sccache only from that shard.
  // No testWorkers yet: the driver and cjc tests (many write fixtures under the shared
  // cwd and spawn real link/tool processes) have not been audited for cross-class
  // sharing, so this shard keeps every test class in one process.
  Object.freeze({
    shard: 'backend',
    modules: Object.freeze([
      'cjcj::driver',
      'cjc',
    ]),
  }),
  // compiler_unittest is the slowest member (27m single shard), so its @Test
  // classes are split into two --filter shards balanced by @TestCase count.
  // Every @Test class must be listed in exactly one shard (ci_modules.test.mjs).
  Object.freeze({
    shard: 'compiler-unittest-1',
    testWorkers: CI_TEST_WORKER_LIMIT,
    member: 'packages/compiler_unittest',
    classes: Object.freeze([
      'ASTCABICompatibilityTest', 'ASTContextLookupTest', 'ASTTypeValidatorDiagnosticTest',
      'ArenaMonoSourceTest', 'BodyTypeckResultsTest', 'BoundMethodReferenceTest', 'CGModuleTest',
      'CallArgumentChoicesTest', 'CheckCjdTest', 'CjoValidationDiagnosticTest', 'CjoVersionTest',
      'ConditionalCompilationTest', 'ConstructorReceiverPipelineTest', 'DeadCodeWarningsTest',
      'DesugarFastPathsTest', 'DiagnosticRangeCollisionTest',
      'DriverToolOptionsTest', 'EngineTest', 'GIMResolverIntegrationTest', 'HltConformanceFixesTest',
      'InitializationControlFlowTest', 'LocalCaptureSourceTest', 'NumericAliasBackportTest',
      'ObjCPreambleTest', 'OverrideFunctionResolverTest', 'ParseIncrTest',
      'ReadOnlyAstDesugarTest', 'SemaHotspotContractsTest', 'TempFileManagerTest', 'ToStringTest',
      'TokenSerializationTest', 'UpstreamInferenceTest', 'UpstreamSemaFixesTest', 'WasmConditionsTest',
      'InstantiationFrontierDeterminismTest',
    ]),
  }),
  Object.freeze({
    shard: 'compiler-unittest-2',
    testWorkers: CI_TEST_WORKER_LIMIT,
    member: 'packages/compiler_unittest',
    classes: Object.freeze([
      'APILevelVersionTest', 'ASTToSourceTest', 'ArkTSInteropTest', 'ArrayCloneMetadataTest',
      'DeclarationScopesAndInferenceTest', 'JavaSetterDispatch', 'CanonicalizationOrderTest', 'CatchUnitAnyTest',
      'CfgAPILevelTest', 'ConditionalCompilationFixtureTest', 'CreateTest', 'DriverTest',
      'ErrorMessageTest', 'FrozenModalInstantiationTest', 'GetTopOverriddenFuncDeclTest',
      'ImportSearchPathTest', 'InstantiatedMemberDiagnosticsTest', 'MacroMsgFormatBindingsTest',
      'MockDefaultPrepareTest', 'MonoCollectorTest', 'OptionTrailingLambdaTest', 'OverloadScopeTest',
      'ParallelBodyOrderTest', 'ParseCommentTest', 'ParseJsonTest', 'PropertyReceiverModeTest',
      'ReentrantBindingsTest',
      'SearchTest', 'SemaTypeCheckerPortTest', 'SemaTypeCheckerTest', 'SpecFfiConstExtendTest',
      'TestA', 'ToolchainTest',
      'TypeManagerUsedExtendIndexTest', 'UtilsTest',
    ]),
  }),
]);

/** Prepare artifacts ci.yml consumes: one native base per CI host plus the CI SDK. */
export const CI_PREPARE_ARTIFACTS = Object.freeze([
  ...CI_HOSTS.map(({ platform }) => `native-base-${platform}`),
  `ci-sdk-${CI_SDK_PLATFORM}`,
]);

/** Hosts sharing the matrix lanes; darwin-x64 has its own jobs so neither Darwin lane blocks the other. */
export const NATIVE_HOSTS = Object.freeze(
  ['linux-x64', 'linux-aarch64', 'darwin-arm64', 'windows-x64'].map((platform) =>
    Object.freeze({ platform, runner: runner(platform) }),
  ),
);

/** Extras (stdx + tools) runners: Darwin extras are cross-built on Linux. */
export const EXTRAS_HOSTS = Object.freeze(
  NATIVE_HOSTS.map((host) =>
    Object.freeze({ ...host, runner: RUNNER_OVERRIDES.extras[host.platform] ?? host.runner }),
  ),
);

// Core (final-std + stage3) builds windows-x64 and both Darwin hosts on Linux using linux-x64's
// stage2/seed SDK (with llvm-mingw or the Apple SDKs), eliminating their own bootstrap passes.
export const CORE_SEED = Object.freeze({
  'windows-x64': 'linux-x64',
  'darwin-arm64': 'linux-x64',
  'darwin-x64': 'linux-x64',
});
const coreHost = (platform) =>
  Object.freeze({
    platform,
    runner: RUNNER_OVERRIDES.core[platform] ?? runner(platform),
    seed_platform: CORE_SEED[platform] ?? platform,
  });
export const CORE_HOSTS = Object.freeze(NATIVE_HOSTS.map(({ platform }) => coreHost(platform)));
/** Row built by release.yml's dedicated host-sdk-darwin-x64 job (sync-tested). */
export const DARWIN_X64_CORE_HOST = coreHost('darwin-x64');

/** RELEASE_TARGETS runner for the packaging job of a target. */
export const packageRunner = (target) => RUNNER_OVERRIDES.package[target.host] ?? target.runner;

/**
 * `host` is the SDK whose compiler builds the target; `release_host` is the host whose packages
 * ship it, so selecting that platform schedules the build.
 */
export const CROSS_STD_BUILDS = Object.freeze(
  [
    // Android uses the newer image's preinstalled ANDROID_HOME.
    [['android-aarch64'], 'linux-x64', 'android-ndk', 'ubuntu-24.04'],
    [['ohos-aarch64'], 'linux-x64', 'ohos', 'ubuntu-24.04'],
    [['ohos-x86_64'], 'linux-x64', 'ohos', 'ubuntu-24.04'],
    [WASM_TARGETS, 'linux-x64', 'wasi', 'ubuntu-24.04'],
    [
      ['ios-aarch64', 'ios-simulator-aarch64', 'ios-simulator-x86_64'],
      'linux-x64', 'xcode-ios', RUNNER_OVERRIDES.cross['ios-aarch64'], 'darwin-arm64',
    ],
  ].map(([targets, host, kind, image, releaseHost = host]) =>
    Object.freeze({ targets: Object.freeze(targets), host, runner: image, kind, release_host: releaseHost }),
  ),
);

/**
 * Release workflow_dispatch `mode` choices. Every non-verify mode is either a
 * dev shortcut (fast) or a publish mode; publish modes require a clean,
 * all-platform build (enforced by computeReleasePlan, fail closed).
 */
export const RELEASE_MODES = Object.freeze({
  verify: Object.freeze({ publish: false, prerelease: false, draft: false }),
  fast: Object.freeze({ publish: false, prerelease: false, draft: false }),
  'publish-prerelease': Object.freeze({ publish: true, prerelease: true, draft: false }),
  'publish-release': Object.freeze({ publish: true, prerelease: false, draft: false }),
  'publish-draft': Object.freeze({ publish: true, prerelease: true, draft: true }),
  'publish-draft-release': Object.freeze({ publish: true, prerelease: false, draft: true }),
});

/**
 * Release `resume` CSV keys (`key=<run_id>`), all dev-only and forbidden in
 * publish modes:
 *   seed   prior green Release supplying host-sdk-* seeds (required by mode=fast)
 *   stage2 reuse stage2-sdk-* artifacts
 *   core   reuse host-sdk-core-* artifacts
 *   host   reuse host-sdk-* (+ cross-std-{linux,windows}-x64) artifacts
 *   cross  reuse cross-std-* artifacts
 *   ci     rehearse the CI attestation against an explicit ci.yml run
 *          (publish modes always resolve the attestation themselves)
 */
export const RESUME_KEYS = Object.freeze(['seed', 'stage2', 'core', 'host', 'cross', 'ci']);

/** Prepare `source_refs` CSV keys (`key=<40-hex sha>`). */
export const SOURCE_REF_KEYS = Object.freeze(['llvm', 'runtime']);

export const PREPARE_BOOTSTRAPS = Object.freeze(['auto', 'seed', 'full']);
export const RELEASE_BOOTSTRAPS = Object.freeze(['seed', 'incremental', 'full']);
export const RELEASE_SEEDS = Object.freeze(
  [...new Set(CORE_HOSTS.map((host) => host.seed_platform))].map((platform) => `host-sdk-${platform}`),
);

/**
 * Published cjcj release whose host SDKs seed bootstrap=seed (build/ci/release-seed.mjs).
 * release-plan.mjs applies it only when it is strictly older than the version being built
 * and the release is published with every seed archive; otherwise Release falls back to a
 * green master Release run seed, then to the full bootstrap. Override with --seed-version
 * (INPUT_SEED_VERSION); bootstrap=full / bootstrap=incremental never use it.
 */
export const DEFAULT_SEED_RELEASE = Object.freeze({ repo: 'cjcj-dev/cjcj', version: '0.0.7' });

/** Final-stdlib package shards per Release host: 5 hosts x 4 fill GitHub's 20 concurrent runners in one wave. */
export const RELEASE_STDLIB_SHARDS = Object.freeze([1, 2, 3, 4]);
/** Final-stdlib package shards of Prepare's CI SDK lane. */
export const PREPARE_STDLIB_SHARDS = Object.freeze([1, 2, 3, 4, 5, 6, 7, 8]);
/**
 * Concurrent runner budget for Prepare's LLVM shard fan-out (GitHub standard pool = 20).
 * Sizing shards to floor(20 / platforms) clamped to [4, 8] runs all 5 platforms in one
 * wave of 20 (instead of 40 jobs across 2.5 waves) while keeping 8 shards for 1-2 platforms.
 */
export const PREPARE_LLVM_SHARD_BUDGET = 20;
export const PREPARE_LLVM_MIN_SHARDS = 4;
export const PREPARE_LLVM_MAX_SHARDS = 8;

export function prepareLlvmShards(platformCount) {
  const platforms = Math.max(1, Number(platformCount) || 1);
  const count = Math.max(
    PREPARE_LLVM_MIN_SHARDS,
    Math.min(PREPARE_LLVM_MAX_SHARDS, Math.floor(PREPARE_LLVM_SHARD_BUDGET / platforms)),
  );
  return Object.freeze(Array.from({ length: count }, (_, i) => i + 1));
}

/** workflow_dispatch defaults mirrored by the workflow YAML (sync-tested). */
export const DISPATCH_DEFAULTS = Object.freeze({
  release: Object.freeze({
    version: '0.0.2', mode: 'verify', bootstrap: RELEASE_BOOTSTRAPS[0],
    seed_run_id: '', prepare_run_id: 'auto', platforms: '', resume: '', promote_run_id: '',
  }),
  prepare: Object.freeze({
    version: '0.0.2', bootstrap_mode: PREPARE_BOOTSTRAPS[0], platforms: '', source_refs: '',
    native_only: 'false',
  }),
  ci: Object.freeze({ prepare_run_id: '', full_bootstrap: 'false' }),
});

/** Workflow files referenced by run validation. */
export const WORKFLOW_PATHS = Object.freeze({
  ci: '.github/workflows/ci.yml',
  prepare: '.github/workflows/prepare.yml',
  release: '.github/workflows/release.yml',
});
