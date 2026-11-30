#!/usr/bin/env node
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {DEFAULT_VENDOR_DIR, verifyMimallocVendor} from '../verify_mimalloc_vendor.mjs';

const shimDir = path.resolve(import.meta.dirname, '..');

function copyDir(src, dst) {
  fs.mkdirSync(dst, {recursive: true});
  for (const entry of fs.readdirSync(src, {withFileTypes: true})) {
    const from = path.join(src, entry.name);
    const to = path.join(dst, entry.name);
    if (entry.isDirectory()) copyDir(from, to);
    else fs.copyFileSync(from, to);
  }
}

test('vendored mimalloc passes offline UPSTREAM.json integrity verification', () => {
  const result = verifyMimallocVendor(DEFAULT_VENDOR_DIR);
  assert.match(result.version, /^v\d+\.\d+\.\d+/);
  assert.match(result.commit, /^[0-9a-f]{40}$/);
  assert.ok(result.fileCount >= 30, `expected >= 30 vendored files, got ${result.fileCount}`);
});

test('UPSTREAM.json verifier fails closed on 1-byte tamper, missing file, or extra file', (t) => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'mimalloc-vendor-'));
  t.after(() => fs.rmSync(tmp, {recursive: true, force: true}));

  // 1. Cut-knife: flip 1 byte in src/static.c -> must fail with SHA-256 mismatch
  const tampered = path.join(tmp, 'tampered');
  copyDir(DEFAULT_VENDOR_DIR, tampered);
  const staticC = path.join(tampered, 'src/static.c');
  const bytes = fs.readFileSync(staticC);
  bytes[bytes.length - 1] ^= 0x01;
  fs.writeFileSync(staticC, bytes);
  assert.throws(() => verifyMimallocVendor(tampered), /MIMALLOC_VENDOR_SHA256_MISMATCH src\/static\.c/);

  // 2. Cut-knife: delete LICENSE -> must fail with file missing
  const missingLicense = path.join(tmp, 'missing-license');
  copyDir(DEFAULT_VENDOR_DIR, missingLicense);
  fs.unlinkSync(path.join(missingLicense, 'LICENSE'));
  assert.throws(() => verifyMimallocVendor(missingLicense), /MIMALLOC_VENDOR_FILE_MISSING LICENSE/);

  // 3. Cut-knife: drop an untracked extra file -> must fail with extra file
  const extraFile = path.join(tmp, 'extra-file');
  copyDir(DEFAULT_VENDOR_DIR, extraFile);
  fs.writeFileSync(path.join(extraFile, 'src/rogue.c'), 'int rogue = 1;\n');
  assert.throws(() => verifyMimallocVendor(extraFile), /MIMALLOC_VENDOR_EXTRA_FILE src\/rogue\.c/);
});

test('cjc_mimalloc.c sets compiler defaults, respects MIMALLOC_* overrides, exports malloc_trim, and supports disabled stub', {skip: process.platform !== 'linux'}, (t) => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'cjc-mimalloc-native-'));
  t.after(() => fs.rmSync(tmp, {recursive: true, force: true}));
  const cc = process.env.CC || 'cc';
  const inc = path.join(DEFAULT_VENDOR_DIR, 'include');

  function run(argv, env = process.env) {
    const r = spawnSync(argv[0], argv.slice(1), {env, encoding: 'utf8', timeout: 30000});
    assert.equal(r.error, undefined, argv.join(' '));
    assert.equal(r.status, 0, `${argv.join(' ')} failed:\n${r.stderr}\n${r.stdout}`);
    return r;
  }

  const probeSrc = path.join(tmp, 'probe.c');
  fs.writeFileSync(probeSrc, `
#include <assert.h>
#include <malloc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include "mimalloc.h"

int main(void) {
    void* p = malloc(4096);
    assert(p != NULL);
    memset(p, 0x5a, 4096);
    assert(mi_is_in_heap_region(p));
    free(p);
    assert(malloc_trim(0) == 1);
    int thp_disabled = prctl(PR_GET_THP_DISABLE, 0, 0, 0, 0);
    assert(thp_disabled == 0);
    printf("OPT version=%d purge_delay=%ld purge_decommits=%ld allow_large_os_pages=%ld allow_thp=%ld arena_eager_commit=%ld thp_disabled=%d\\n",
        mi_version(),
        mi_option_get(mi_option_purge_delay),
        mi_option_get(mi_option_purge_decommits),
        mi_option_get(mi_option_allow_large_os_pages),
        mi_option_get(mi_option_allow_thp),
        mi_option_get(mi_option_arena_eager_commit),
        thp_disabled);
    return 0;
}
`);

  const miObj = path.join(tmp, 'cjc_mimalloc.o');
  run([cc, '-std=gnu11', '-O2', '-fPIC', '-DMI_MALLOC_OVERRIDE=1', `-I${inc}`, '-c', path.join(shimDir, 'cjc_mimalloc.c'), '-o', miObj]);

  const exe = path.join(tmp, 'probe');
  run([cc, '-std=gnu11', '-O2', `-I${inc}`, '-Wl,--export-dynamic', probeSrc, miObj, '-lpthread', '-o', exe]);

  // Verify dynamic exports include malloc, malloc_trim, and mi_malloc
  const nmOut = run(['nm', '-D', '--defined-only', exe]).stdout;
  for (const sym of ['malloc', 'free', 'malloc_trim', 'mi_malloc']) {
    assert.match(nmOut, new RegExp(`\\b${sym}$`, 'm'), `missing dynamic export ${sym}`);
  }

  // Default tuning options (strip any MIMALLOC_* env)
  const cleanEnv = {...process.env};
  for (const k of Object.keys(cleanEnv)) {
    if (k.toUpperCase().startsWith('MIMALLOC_')) delete cleanEnv[k];
  }
  const defOut = run([exe], cleanEnv).stdout;
  assert.match(defOut, /OPT version=30701 purge_delay=50 purge_decommits=1 allow_large_os_pages=0 allow_thp=1 arena_eager_commit=2 thp_disabled=0/);

  // Env override preserves user control
  const ovrOut = run([exe], {...cleanEnv, MIMALLOC_PURGE_DELAY: '175', MIMALLOC_SHOW_STATS: '1'});
  assert.match(ovrOut.stdout, /OPT version=30701 purge_delay=175 purge_decommits=1 allow_large_os_pages=0 allow_thp=1 arena_eager_commit=2 thp_disabled=0/);
  assert.match(ovrOut.stderr, /peak rss:.*peak commit:/);

  // Disabled stub compiles cleanly and exports zero mi_malloc symbols
  const stubObj = path.join(tmp, 'cjc_mimalloc_disabled.o');
  run([cc, '-std=gnu11', '-O2', '-fPIC', '-DCJCJ_DISABLE_MIMALLOC=1', '-Wall', '-Wextra', '-Werror',
    '-c', path.join(shimDir, 'cjc_mimalloc.c'), '-o', stubObj]);
  const stubNm = run(['nm', '--defined-only', '-g', stubObj]).stdout;
  assert.equal(stubNm.trim(), '', 'disabled stub must export zero global symbols');
});
