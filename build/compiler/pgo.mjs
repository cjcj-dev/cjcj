import fs from 'node:fs';
import crypto from 'node:crypto';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

// The compiler SDK uses LLVM 23. Newer llvm-profdata versions can write
// indexed profiles that the SDK's opt cannot read.
const LLVM_MAJOR = 23;
const INDEXED_PROFILE_MAGIC = 0x8169666f72706cffn;

export function pgoPath(value, option) {
  if (typeof value !== 'string' || !value.trim() || /[\0\r\n]/.test(value))
    throw Error(`--${option} requires a path`);
  return path.resolve(value);
}

export function pgoProfilePath(value, option) {
  const file = pgoPath(value, option);
  if (path.extname(file) !== '.profdata') throw Error(`--${option} requires a .profdata file`);
  return file;
}

export function findStaticPgoProfile(root, platformKey) {
  // A host-specific profile wins so one checked-in profile can cover hosts with
  // different workload and code-generation characteristics.
  const profiles = path.join(path.resolve(root), 'build', 'profiles');
  const candidates = [
    platformKey && path.join(profiles, `cjc-selfhost-${platformKey}.profdata`),
    path.join(profiles, 'cjc-selfhost.profdata'),
  ].filter(Boolean);
  return candidates.find((file) => fs.statSync(file, { throwIfNoEntry: false })?.isFile()) ?? null;
}

export function profileDigest(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

export function profilePattern(dir) {
  return path.join(dir, 'cjc-%p.profraw');
}

export function pgoBuildOptions(options, { repoRoot = process.cwd(), platformKey, env = process.env } = {}) {
  const { 'pgo-generate': generate, 'pgo-profile': explicitProfile } = options;
  const disabled = options['no-pgo-profile'] !== undefined;
  if (generate !== undefined && explicitProfile !== undefined)
    throw Error('--pgo-generate and --pgo-profile are mutually exclusive');
  if (disabled && explicitProfile !== undefined)
    throw Error('--no-pgo-profile cannot be combined with an explicit profile');
  let profile = explicitProfile;
  if (profile === undefined && !disabled && generate === undefined && options.stage === 'stage3') {
    profile = typeof env.CJCJ_PGO_PROFILE === 'string' && env.CJCJ_PGO_PROFILE.trim()
      ? env.CJCJ_PGO_PROFILE
      : undefined;
    // ThinLTO uses a different pre-link pipeline and partitioning. Its CFG
    // hashes can differ from the ordinary stage3 profile even at the same SHA.
    if (profile === undefined && !options.thinlto)
      profile = findStaticPgoProfile(repoRoot, platformKey) ?? undefined;
  }
  if (generate === undefined && profile === undefined) return null;
  if (options.stage !== 'stage3') throw Error('PGO requires --stage stage3');

  const generateDir = generate === undefined ? null : pgoPath(generate, 'pgo-generate');
  const profileFile = profile === undefined ? null : pgoProfilePath(profile, 'pgo-profile');
  const file = (profileFile ?? profilePattern(generateDir)).split(path.sep).join('/');
  const flag = `--pgo-instr-${generateDir ? 'gen' : 'use'}=${file}`;
  // CJPM splits unquoted key=value options. The optional argument of
  // --pgo-instr-gen has to reach cjc in the same token as the flag.
  return {
    generateDir,
    profileFile,
    profileDigest: profileFile && fs.statSync(profileFile, { throwIfNoEntry: false })?.isFile()
      ? profileDigest(profileFile)
      : null,
    compileOption: JSON.stringify(flag),
  };
}

export function resolveLlvmProfdata(explicit, sdkRoots) {
  const name = 'llvm-profdata';
  const exe = process.platform === 'win32' ? '.exe' : '';
  const candidates = explicit === undefined
    ? [
        ...sdkRoots.filter(Boolean).map((root) => path.resolve(root, 'third_party/llvm/bin', name + exe)),
        `${name}-${LLVM_MAJOR}${exe}`,
        name + exe,
      ]
    : [pgoPath(explicit, 'llvm-profdata')];
  for (const tool of new Set(candidates)) {
    const result = spawnSync(tool, ['merge', '--version'], { encoding: 'utf8' });
    if (result.status === 0 && new RegExp(`\\bLLVM version ${LLVM_MAJOR}(?:\\.|\\s|$)`).test(result.stdout))
      return tool;
  }
  throw Error(`llvm-profdata from LLVM ${LLVM_MAJOR} is required for PGO (searched ${candidates.join(', ')})`);
}

function runProfdata(tool, args, action) {
  const result = spawnSync(tool, args, { encoding: 'utf8' });
  if (result.error || result.status !== 0) {
    const detail = result.error?.message ?? (result.stderr.trim() || `exited ${result.signal || result.status}`);
    throw Error(`llvm-profdata ${action} failed: ${detail}`);
  }
  return result.stdout;
}

function requireProfileFile(file) {
  const stat = fs.statSync(file, { throwIfNoEntry: false });
  if (!stat?.isFile() || stat.size === 0) throw Error(`missing or empty PGO profile: ${file}`);
}

export function validatePgoProfile(file, tool) {
  requireProfileFile(file);
  const fd = fs.openSync(file, 'r');
  const header = Buffer.alloc(8);
  try {
    if (fs.readSync(fd, header) !== header.length || header.readBigUInt64LE() !== INDEXED_PROFILE_MAGIC)
      throw Error(`invalid PGO profile (expected indexed instrumentation data): ${file}`);
  } finally {
    fs.closeSync(fd);
  }
  const summary = runProfdata(tool, ['show', '--instr', file], `show ${file}`);
  if (!/^Instrumentation level: IR\b/m.test(summary))
    throw Error(`invalid PGO profile (expected IR instrumentation data): ${file}`);
  if (!/^Total functions: [1-9]\d*\s*$/m.test(summary) ||
      !/^Maximum (?:function|internal block) count: [1-9]\d*\s*$/m.test(summary))
    throw Error(`empty PGO profile (no executed counters): ${file}`);
}

export function mergePgoProfiles(rawDir, output, tool, { sparse = false } = {}) {
  const inputs = fs.readdirSync(rawDir, { withFileTypes: true })
    .filter((entry) => entry.isFile() && entry.name.endsWith('.profraw'))
    .map((entry) => path.join(rawDir, entry.name))
    .sort();
  if (!inputs.length) throw Error(`no .profraw files produced by PGO training in ${rawDir}`);
  for (const input of inputs) requireProfileFile(input);

  // Publish only after LLVM has read the result back. Keep any previous
  // profile usable if a new training run fails.
  fs.mkdirSync(path.dirname(output), { recursive: true });
  const work = fs.mkdtempSync(path.join(path.dirname(output), '.pgo-merge-'));
  const merged = path.join(work, path.basename(output));
  try {
    // Static profiles omit functions with no executed counters.
    const flags = sparse ? ['--sparse'] : [];
    runProfdata(tool, ['merge', '--instr', '--failure-mode=any', ...flags, '-output=' + merged, ...inputs], 'merge');
    validatePgoProfile(merged, tool);
    fs.renameSync(merged, output);
  } finally {
    fs.rmSync(work, { recursive: true, force: true });
  }
}
