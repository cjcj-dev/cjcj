#!/usr/bin/env zx
// C-layout gate: validate one legal layout and all invalid @C diagnostics with the selected self-host compiler.

import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import {configureToolchain} from './zx_gate_lib.mjs';

const root = path.resolve(import.meta.dirname, '../..');
const fixtures = path.join(root, 'tests/calign');
const self = argv._[0] || `${root}/target/release/bin/cjc`;
const work = await fs.mkdtemp(path.join(os.tmpdir(), 'calign-gate-'));
configureToolchain(process.env.CANGJIE_HOME || '/root/.cjv/toolchains/nightly-1.2.0-alpha.20260721165458');
try {
  const layoutBuild = await $({stdio: 'inherit', nothrow: true})`${self} ${fixtures}/calign_layout.cj -o ${work}/calign --set-runtime-rpath`;
  if (layoutBuild.exitCode !== 0) {
    process.exitCode = layoutBuild.exitCode;
  } else {
    const layout = await $({quiet: true})`${work}/calign`;
    if (layout.stdout !== 'calign layout ok\n') process.exitCode = 1;
    const naturalBuild = await $({stdio: 'inherit', nothrow: true})`${self} ${fixtures}/alignof_cstruct.cj -o ${work}/natural --set-runtime-rpath`;
    if (naturalBuild.exitCode !== 0) {
      process.exitCode = naturalBuild.exitCode;
    } else {
      const natural = await $({nothrow: true, quiet: true})`${work}/natural`;
      console.log(natural.stdout);
      if (natural.exitCode !== 0 || !natural.stdout.includes('ALIGNOF_FAILURES=0\n')) process.exitCode = 1;
    }
    for (const opt of ['-O0', '-O2']) {
      const cjoDir = path.join(work, `cjo_${opt.slice(1)}`);
      await fs.mkdir(cjoDir, {recursive: true});
      const defLib = path.join(cjoDir, 'libcalign_cjo_def.a');
      const defBuild = await $({cwd: cjoDir, stdio: 'inherit', nothrow: true})`${self} ${fixtures}/calign_cjo_def.cj --output-type=staticlib ${opt} -o ${defLib}`;
      if (defBuild.exitCode !== 0) {
        process.exitCode = defBuild.exitCode;
        break;
      }
      const useBin = path.join(cjoDir, 'calign_cjo_use');
      const useBuild = await $({stdio: 'inherit', nothrow: true})`${self} ${fixtures}/calign_cjo_use.cj --import-path ${cjoDir} ${defLib} ${opt} -o ${useBin} --set-runtime-rpath`;
      if (useBuild.exitCode !== 0) {
        process.exitCode = useBuild.exitCode;
        break;
      }
      const useRun = await $({nothrow: true, quiet: true})`${useBin}`;
      if (useRun.exitCode !== 0 || useRun.stdout !== 'calign cjo layout ok\n') {
        console.error(`FAIL: calign_cjo (${opt}) rc=${useRun.exitCode} stdout=${JSON.stringify(useRun.stdout)}`);
        process.exitCode = 1;
        break;
      }
    }
    const invalid = (await fs.readdir(fixtures)).filter(name => name.startsWith('calign_invalid_') && name.endsWith('.cj')).sort();
    for (const file of invalid) {
      const name = path.basename(file, '.cj');
      const result = await $({nothrow: true, quiet: true})`${self} ${fixtures}/${file} -o ${work}/${name} --set-runtime-rpath`;
      await fs.writeFile(`${work}/${name}.log`, result.stdout + result.stderr);
      if (result.exitCode === 0) {
        console.error(`FAIL: ${name} unexpectedly compiled`);
        process.exitCode = 1;
        break;
      }
      if (!(result.stdout + result.stderr).includes('@C')) { process.exitCode = 1; break; }
    }
    if (!process.exitCode) console.log('calign: PASS layout=4 diagnostics=5');
  }
} finally {
  await fs.rm(work, {recursive: true, force: true});
}
