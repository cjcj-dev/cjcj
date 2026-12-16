import fs from 'node:fs';
import path from 'node:path';
import { repo, run } from '../common.mjs';
import { mergePgoProfiles, pgoPath, pgoProfilePath, profilePattern, resolveLlvmProfdata } from '../compiler/pgo.mjs';
import { cleanSdkEnvironment } from '../lib/environment.mjs';
import { sdkPlatform } from '../lib/platforms.mjs';
import { runStage3Probe, stage3ProbeSkipReason } from './smoke.mjs';

export function trainStage3Pgo(options) {
  const sdk = pgoPath(options.sdk, 'sdk');
  const rawDir = pgoPath(options['profraw-dir'], 'profraw-dir');
  const output = pgoProfilePath(options.out, 'out');
  const source = pgoPath(options.source ?? repo, 'source');
  const platform = sdkPlatform(options.platform || process.env.PLATFORM);
  const skip = stage3ProbeSkipReason(platform);
  if (skip) throw Error(`PGO training requires a runnable stage3 compiler: ${skip}`);

  const tool = resolveLlvmProfdata(options['llvm-profdata'], [sdk]);
  const chir = path.join(source, 'packages/chir/src');
  const imports = path.join(sdk, 'share/cjcj/cjo');
  for (const dir of [chir, imports]) {
    if (!fs.statSync(dir, { throwIfNoEntry: false })?.isDirectory())
      throw Error(`missing PGO training input directory: ${dir}`);
  }
  // A new session keeps profiles from previous runs and other compilers out of
  // the merge even when callers reuse the same raw profile directory.
  fs.mkdirSync(rawDir, { recursive: true });
  const profiles = fs.mkdtempSync(path.join(rawDir, 'training-'));
  const work = fs.mkdtempSync(path.join(profiles, 'build-'));
  const env = { ...cleanSdkEnvironment(sdk, platform.key), LLVM_PROFILE_FILE: profilePattern(profiles) };
  try {
    runStage3Probe({ sdk, platform, env, tmp: work });
    run(path.join(sdk, 'bin/cjc' + platform.exe), [
      '-O2', '--package', chir, '--module-name', 'cjcj',
      '--import-path', imports, '--output-type=staticlib', '-o', path.join(work, 'libchir.a'),
    ], { cwd: work, env });
    mergePgoProfiles(profiles, output, tool);
  } finally {
    fs.rmSync(work, { recursive: true, force: true });
  }
  console.log(`PGO profile written to ${output} from ${profiles}`);
}
