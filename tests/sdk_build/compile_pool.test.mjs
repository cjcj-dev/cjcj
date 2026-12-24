import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { repo } from '../../build/common.mjs';
import { compilerStageBudget, parallelCompilerBudget } from '../../build/lib/budget.mjs';
import {
  RELOCATED_COMPILER_PACKAGES,
  RELOCATED_HEAVY_PACKAGES,
  relocatedCompileBudget,
  runCollected,
  runCompilePool,
  sharedCompilerEnv,
} from '../../build/sdk-checks/compile-pool.mjs';

const GiB = 1024 ** 3;
const tick = () => new Promise((resolve) => setImmediate(resolve));

// A fake compiler that records how many compiles overlap and which ones were alone.
function recorder({ fail = new Set(), steps = 3 } = {}) {
  const state = { active: new Set(), maxActive: 0, started: [], finished: [], overlaps: new Map() };
  state.compile = async (name, flags) => {
    state.started.push(name);
    state.active.add(name);
    state.maxActive = Math.max(state.maxActive, state.active.size);
    state.overlaps.set(name, { flags, others: new Set([...state.active].filter((n) => n !== name)) });
    for (let i = 0; i < steps; i++) {
      await tick();
      for (const other of state.active) if (other !== name) state.overlaps.get(name).others.add(other);
    }
    state.active.delete(name);
    state.finished.push(name);
    if (fail.has(name)) throw Error('compile failed: ' + name);
  };
  return state;
}

test('relocated compile pool never runs more light compiles than its slots', async () => {
  const names = Array.from({ length: 11 }, (_, i) => 'light' + i);
  for (const slots of [1, 2, 3, 5]) {
    const state = recorder();
    await runCompilePool(names, { slots, compile: state.compile });
    assert.equal(state.maxActive, slots, `slots=${slots}`);
    assert.deepEqual([...state.finished].sort(), [...names].sort(), 'every package compiles exactly once');
    assert.equal(state.started.length, names.length);
  }
});

test('heavy packages compile alone, one at a time, with their env unchanged', async () => {
  const names = ['a', 'codegen', 'b', 'ast', 'c', 'd', 'macro'];
  const heavy = ['codegen', 'ast', 'macro'];
  const state = recorder();
  await runCompilePool(names, { slots: 3, heavy, compile: state.compile });
  for (const name of heavy) {
    assert.equal(state.overlaps.get(name).others.size, 0, `${name} must not overlap any compile`);
    assert.deepEqual(state.overlaps.get(name).flags, { alone: true });
  }
  for (const name of ['a', 'b', 'c', 'd']) assert.deepEqual(state.overlaps.get(name).flags, { alone: false });
  assert.equal(state.maxActive, 3, 'the light packages still run side by side');
  // A single slot keeps the old fully serial behaviour, with no heap clamping anywhere.
  const serial = recorder();
  await runCompilePool(names, { slots: 1, heavy, compile: serial.compile });
  assert.equal(serial.maxActive, 1);
  for (const name of names) assert.deepEqual(serial.overlaps.get(name).flags, { alone: true });
});

test('a failed light compile stops new compiles, waits for running ones and rethrows', async () => {
  const names = ['l0', 'l1', 'l2', 'l3', 'l4', 'l5', 'l6', 'l7'];
  const state = recorder({ fail: new Set(['l1']) });
  await assert.rejects(runCompilePool(names, { slots: 2, compile: state.compile }), /compile failed: l1/);
  assert.equal(state.active.size, 0, 'in-flight compiles finish before the pool rejects');
  assert.deepEqual(state.finished.sort(), state.started.sort());
  assert.ok(state.started.length <= 3, `no compile starts after the failure (started ${state.started})`);
  assert.ok(!state.started.includes('l7'));
});

test('a failed heavy compile stops the pool before any light compile starts', async () => {
  const state = recorder({ fail: new Set(['codegen']) });
  await assert.rejects(
    runCompilePool(['x', 'codegen', 'y', 'ast'], { slots: 4, heavy: ['codegen', 'ast'], compile: state.compile }),
    /compile failed: codegen/,
  );
  assert.deepEqual(state.started, ['codegen']);
});

test('relocated compile budget stays within the stage3 host limits and caps each heap at 4 GiB', () => {
  const budget = (os, gib, cpus, explicitJobs) => relocatedCompileBudget({ os, totalMemory: gib * GiB, cpus, explicitJobs });
  // 16 GiB Linux runner (12 GiB swap file), 4 vCPU: 3 compilers sharing the 12 GiB budget.
  assert.deepEqual(budget('linux', 16, 4), { slots: 3, heapMiB: 4096 });
  // The same RAM without the Linux swap file gets 2, like compilerStageBudget.
  assert.deepEqual(budget('win32', 16, 4), { slots: 2, heapMiB: 4096 });
  // 14 GiB macOS runner keeps 4 GiB for the OS: 2 compilers within 10 GiB.
  assert.deepEqual(budget('darwin', 14, 4), { slots: 2, heapMiB: 4096 });
  assert.ok(2 * budget('darwin', 14, 4).heapMiB <= 14 * 1024 - 4096);
  // 7 GiB macOS runner: one slot, so every package compiles alone with its env unchanged.
  assert.equal(budget('darwin', 7, 3).slots, 1);
  assert.equal(budget('linux', 11, 4).slots, 1);
  // Never more compilers than CPUs; large hosts scale by 4 GiB per compiler.
  assert.equal(budget('linux', 64, 2).slots, 2);
  assert.equal(budget('linux', 64, 32).slots, 12);
  assert.deepEqual(budget('linux', 16, 4, '1'), { slots: 1, heapMiB: 4096 });
  assert.throws(() => budget('linux', 16, 4, '0'), /invalid relocated compile --compile-jobs/);
});

test('Linux runners get four compilers without the heap ceilings exceeding 75% of RAM', () => {
  const parallel = (gib, cpus, platform) => {
    const { jobs, cjHeapSize } = parallelCompilerBudget(cpus, {}, gib * GiB, undefined, platform);
    return { jobs: Number(jobs), heap: parseInt(cjHeapSize) };
  };
  // A hosted "16 GB" runner reports ~15.6 GiB; 4 GiB shares gave it -j 2.
  assert.deepEqual(parallel(15.6, 4, 'linux'), { jobs: 3, heap: 3993 });
  assert.deepEqual(parallel(16, 4, 'linux'), { jobs: 4, heap: 3072 });
  // No swap file elsewhere: keep 4 GiB per compiler.
  for (const platform of ['darwin', 'win32']) {
    assert.deepEqual(parallel(15.6, 4, platform), { jobs: 2, heap: 5990 });
    assert.deepEqual(parallel(16, 4, platform), { jobs: 3, heap: 4096 });
  }
  for (const platform of ['linux', 'darwin', 'win32'])
    for (let gib = 4; gib <= 64; gib += 0.4)
      for (const cpus of [1, 3, 4, 16]) {
        const { jobs, heap } = parallel(gib, cpus, platform);
        assert.ok(jobs >= 1 && jobs <= cpus, `${platform} ${gib} GiB ${cpus} CPUs: ${jobs} jobs`);
        assert.ok(jobs * heap <= gib * 768, `${platform} ${gib} GiB: ${jobs} x ${heap} MiB`);
      }
  // stage3 keeps all four vCPUs busy on the 15..20 GiB Linux runners only.
  const stage3Jobs = (os, gib) => compilerStageBudget('stage3', { os }, undefined, {}, gib * GiB, 4).jobs;
  for (const gib of [15, 15.6, 16, 19.9]) assert.equal(stage3Jobs('linux', gib), '4', `linux ${gib} GiB`);
  assert.equal(stage3Jobs('linux', 14.9), '2');
  for (const os of ['darwin', 'win32']) assert.equal(stage3Jobs(os, 16), '2', os);
  // On runner-sized hosts the relocated-package pool starts no more compilers than stage3.
  for (const os of ['linux', 'darwin', 'win32'])
    for (const gib of [7, 11, 12, 14, 15.6, 16]) {
      const { slots } = relocatedCompileBudget({ os, totalMemory: gib * GiB, cpus: 4 });
      const stage3 = Number(compilerStageBudget('stage3', { os }, undefined, {}, gib * GiB, 4).jobs);
      assert.ok(slots <= stage3, `${os} ${gib} GiB: ${slots} slots, stage3 ${stage3}`);
    }
});

test('shared compiler env clamps the heap ceiling and keeps a smaller explicit one', () => {
  assert.equal(sharedCompilerEnv({ PATH: '/bin' }, 4096).cjHeapSize, '4096MB');
  assert.equal(sharedCompilerEnv({ cjHeapSize: '12GB' }, 4096).cjHeapSize, '4096MB');
  const small = { cjHeapSize: '2GB' };
  assert.equal(sharedCompilerEnv(small, 4096), small);
  const base = { PATH: '/bin' };
  sharedCompilerEnv(base, 4096);
  assert.equal(base.cjHeapSize, undefined, 'the caller env is not mutated');
});

test('runCollected prints one block per command and rejects on failure', { skip: process.platform === 'win32' }, async () => {
  let printed = '';
  const print = (text) => { printed += text; };
  const ok = await runCollected('sh', ['-c', 'echo out; echo err >&2'], { label: 'cjc demo', print });
  assert.equal(ok.output.split('\n').sort().join(' ').trim(), 'err out');
  assert.match(printed, /^== cjc demo: ok in \d+\.\ds ==\n/);
  printed = '';
  await assert.rejects(runCollected('sh', ['-c', 'echo boom; exit 3'], { label: 'cjc bad', print }), /exited 3/);
  assert.match(printed, /== cjc bad: failed \(3\) in [\d.]+s ==\nboom\n/);
  await assert.rejects(runCollected('sh', ['-c', 'exec sleep 5'], { timeout: 100, print }), /exited SIGTERM/);
});

test('the relocated package list matches the compiler packages and the heavy list is a subset', () => {
  assert.equal(RELOCATED_COMPILER_PACKAGES.length, 15);
  assert.equal(new Set(RELOCATED_COMPILER_PACKAGES).size, 15);
  for (const pkg of RELOCATED_COMPILER_PACKAGES)
    assert.ok(fs.existsSync(path.join(repo, 'packages', pkg, 'cjpm.toml')), pkg);
  for (const pkg of RELOCATED_HEAVY_PACKAGES) assert.ok(RELOCATED_COMPILER_PACKAGES.includes(pkg), pkg);
  assert.ok(RELOCATED_HEAVY_PACKAGES.includes('codegen'), 'codegen (14.9 GB RSS measured) always runs alone');
  const source = fs.readFileSync(path.join(repo, 'build/test-sdk.mjs'), 'utf8');
  assert.match(source, /runCompilePool\(RELOCATED_COMPILER_PACKAGES, \{[\s\S]*?heavy: RELOCATED_HEAVY_PACKAGES/);
});
