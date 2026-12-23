#!/usr/bin/env node
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import {spawnSync} from 'node:child_process';

const shim = path.resolve(import.meta.dirname, '..');
const runtimeConfig = path.join(shim, 'cjc_runtime_config.c');

test('MinGW Clang registers CallRuntime in .ctors', t => {
  // Distro Clang installed under /usr/lib/llvm-* needs the MinGW sysroot explicitly.
  const sysroot = fs.existsSync('/usr/x86_64-w64-mingw32/include/windows.h') ? ['--sysroot=/usr'] : [];
  const result = spawnSync('clang', [
    '--target=x86_64-w64-mingw32', ...sysroot, '-std=c11', '-O2', '-Wall',
    '-Werror=unknown-attributes', '-S', runtimeConfig, '-o', '-',
  ], {encoding: 'utf8', timeout: 30000});
  if (result.error?.code === 'ENOENT') {
    t.skip('clang is not installed');
    return;
  }
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stderr, '');
  let section;
  const initializerSections = [];
  for (const line of result.stdout.split('\n')) {
    const directive = line.match(/^\s*\.section\s+"?([^,\s"]+)|^\s*(\.(?:text|data|bss))\s*$/);
    if (directive) section = directive[1] ?? directive[2];
    if (/^\s*\.quad\s+CallRuntime\s*(?:#.*)?$/.test(line)) initializerSections.push(section);
  }
  assert.deepEqual(initializerSections, ['.ctors']);
  assert.match(result.stdout, /^CJCJ_RegisterWindowsExceptionHandler:/m);
  assert.match(result.stdout, /^CJCJ_RegisterWindowsSignalHandler:/m);
});

test('Windows crash message formatters handle high-bit NTSTATUS and signals without allocation', t => {
  if (process.platform === 'win32') {
    t.skip('host C formatter unit test runs on POSIX CI');
    return;
  }
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'win-crash-fmt-'));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  const source = path.join(dir, 'main.c');
  const executable = path.join(dir, 'main');
  fs.writeFileSync(source, `
#include <assert.h>
#include <stdint.h>
#include <string.h>
extern size_t CJCJ_FormatWindowsExceptionMessage(uint32_t code, char* buf, size_t cap);
extern size_t CJCJ_FormatWindowsSignalMessage(int signum, char* buf, size_t cap);
int main(void) {
    char buf[128];
    assert(CJCJ_FormatWindowsExceptionMessage(0xC0000005u, buf, sizeof(buf)) > 0);
    assert(strcmp(buf, "Internal Compiler Error: Windows unexpected exception code (0xc0000005) received.\\n") == 0);
    assert(CJCJ_FormatWindowsExceptionMessage(0xC00000FDu, buf, sizeof(buf)) > 0);
    assert(strcmp(buf, "Internal Compiler Error: Windows unexpected exception code (0xc00000fd) received.\\n") == 0);
    assert(CJCJ_FormatWindowsExceptionMessage(0u, buf, sizeof(buf)) > 0);
    assert(strcmp(buf, "Internal Compiler Error: Windows unexpected exception code (0x00000000) received.\\n") == 0);
    assert(CJCJ_FormatWindowsExceptionMessage(0xC0000005u, buf, 16) == 0);
    assert(CJCJ_FormatWindowsExceptionMessage(0xC0000005u, NULL, sizeof(buf)) == 0);

    assert(CJCJ_FormatWindowsSignalMessage(6, buf, sizeof(buf)) > 0);
    assert(strcmp(buf, "Internal Compiler Error: Windows signal (6) received.\\n") == 0);
    assert(CJCJ_FormatWindowsSignalMessage(11, buf, sizeof(buf)) > 0);
    assert(strcmp(buf, "Internal Compiler Error: Windows signal (11) received.\\n") == 0);
    assert(CJCJ_FormatWindowsSignalMessage(0, buf, sizeof(buf)) > 0);
    assert(strcmp(buf, "Internal Compiler Error: Windows signal (0) received.\\n") == 0);
    assert(CJCJ_FormatWindowsSignalMessage(-1, buf, sizeof(buf)) > 0);
    assert(strcmp(buf, "Internal Compiler Error: Windows signal (-1) received.\\n") == 0);
    assert(CJCJ_FormatWindowsSignalMessage(6, buf, 10) == 0);
    assert(CJCJ_FormatWindowsSignalMessage(6, NULL, sizeof(buf)) == 0);
    return 0;
}
`);
  const flags = process.platform === 'linux' ? ['-ldl', '-pthread'] : [];
  const built = spawnSync(process.env.CC ?? 'cc',
    ['-std=c11', '-O2', '-D_POSIX_C_SOURCE=200809L', '-Wall', '-Wextra', '-Werror', source, runtimeConfig, '-o', executable, ...flags],
    {encoding: 'utf8', timeout: 30000});
  if (built.error?.code === 'ENOENT') {
    t.skip('C compiler is not installed');
    return;
  }
  assert.ifError(built.error);
  assert.equal(built.status, 0, built.stderr);
  const runResult = spawnSync(executable, [], {encoding: 'utf8', timeout: 10000});
  assert.ifError(runResult.error);
  assert.equal(runResult.status, 0, runResult.stderr);
});

test('POSIX compiler constructor defaults and normalizes cjStackSize', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'compiler-stack-'));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  const source = path.join(dir, 'main.c');
  const executable = path.join(dir, 'main');
  fs.writeFileSync(source, `
#include <stdio.h>
#include <stdlib.h>
int main(void) {
    const char* size = getenv("cjStackSize");
    if (size == NULL) return 1;
    puts(size);
    return 0;
}
`);
  const flags = process.platform === 'linux' ? ['-ldl', '-pthread'] : [];
  const built = spawnSync(process.env.CC ?? 'cc',
    ['-std=c11', '-O2', source, runtimeConfig, '-o', executable, ...flags],
    {encoding: 'utf8', timeout: 30000});
  assert.ifError(built.error);
  assert.equal(built.status, 0, built.stderr);
  const env = {...process.env};
  delete env.cjStackSize;
  for (const [override, expected] of [[undefined, '4096kb'], ['8MB', '8192kb']]) {
    if (override !== undefined) env.cjStackSize = override;
    const result = spawnSync(executable, {env, encoding: 'utf8', timeout: 30000});
    assert.ifError(result.error);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout.trim(), expected);
  }
});

test('compiler init defaults are local, respect explicit sources, and survive retained naming', () => {
  assert.equal(process.platform, 'linux', 'this native --wrap contract requires Linux');
  const dir = fs.mkdtempSync(path.join(process.env.CJCJ_NATIVE_TEST_DIR ?? os.tmpdir(), 'compiler-heap-'));
  const records = [];
  function run(name, argv, env = process.env) {
    const started = new Date().toISOString();
    const r = spawnSync(argv[0], argv.slice(1), {env, encoding:'utf8', timeout:30000});
    fs.writeFileSync(path.join(dir, name + '.stdout'), r.stdout ?? '');
    fs.writeFileSync(path.join(dir, name + '.stderr'), r.stderr ?? '');
    records.push({name, argv, started, ended:new Date().toISOString(), rc:r.status,
      signal:r.signal, error:r.error?.message ?? null});
    fs.writeFileSync(path.join(dir, 'commands.json'), JSON.stringify(records, null, 2));
    assert.equal(r.error, undefined, name); assert.equal(r.status, 0, name + ': ' + r.stderr);
    return r.stdout;
  }
  // Separate translation units exercise real GNU link wrapping, not a direct
  // call to __wrap. The stand-in records exactly the existing V1 runtime ABI.
  fs.writeFileSync(path.join(dir, 'runtime.c'), `
#include <assert.h>
#include <stdlib.h>
#include <string.h>
#include <stddef.h>
typedef struct {const char* name; const char* value;} Entry;
const char* seen;
const char* seenHard;
const char* seenUncommit;
void CJ_MRT_CjRuntimeInitWithConfigV1(const Entry* e, size_t n) {
    // The runtime aborts on a duplicate name.
    for (size_t i=0; i<n; ++i) for (size_t j=0; j<i; ++j) assert(strcmp(e[i].name,e[j].name));
    seenUncommit = getenv("cjUncommit");
    for (size_t i=0; i<n; ++i) if (!seenUncommit && !strcmp(e[i].name,"cjUncommit")) seenUncommit=e[i].value;
    seenHard = getenv("cjHeapSize");
    seen = getenv("cjSoftMaxHeapSize");
    for (size_t i=0; i<n; ++i) if (!seenHard && !strcmp(e[i].name,"cjHeapSize")) seenHard=e[i].value;
    for (size_t i=0; i<n; ++i) if (!seen && !strcmp(e[i].name,"cjSoftMaxHeapSize")) seen=e[i].value;
    if (seenHard) seenHard=strdup(seenHard);
}
void CJ_MRT_CjRuntimeInit(void) {CJ_MRT_CjRuntimeInitWithConfigV1(NULL,0);}
`);
  fs.writeFileSync(path.join(dir, 'main.c'), `
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/wait.h>
typedef struct {const char* name; const char* value;} Entry;
extern const char* seen;
extern const char* seenHard;
extern const char* seenUncommit;
extern void CJ_MRT_CjRuntimeInit(void);
extern void CJ_MRT_CjRuntimeInitWithConfigV1(const Entry*, size_t);
int main(int argc,char** argv) {
    assert(argc==2);
    if (!strcmp(argv[1],"env-only-child")) {
        assert(!getenv("cjHeapSize")); assert(!getenv("cjSoftMaxHeapSize"));
        assert(!getenv("cjUncommit"));
        puts("CHILD_ENV_UNSET_OK"); return 0;
    }
    if (!strcmp(argv[1],"child")) {
        assert(!getenv("cjSoftMaxHeapSize"));
        CJ_MRT_CjRuntimeInit(); assert(!seen); puts("CHILD_LOW_HARD_OK"); return 0;
    }
    const char* expected=NULL;
    const char* hardExpected=getenv("cjHeapSize");
    if (!hardExpected || !strcmp(hardExpected,"2GB") || !strcmp(hardExpected,"256MB")) hardExpected="4GB";
    if (!strcmp(argv[1],"linked-soft")) {
        const Entry entries[]={{"cjSoftMaxHeapSize","12GB"}};
        CJ_MRT_CjRuntimeInitWithConfigV1(entries,1); expected="12GB";
    } else if (!strcmp(argv[1],"linked-invalid-hard")) {
        const Entry entries[]={{"cjHeapSize","invalid"}};
        CJ_MRT_CjRuntimeInitWithConfigV1(entries,1); hardExpected="invalid";
    } else if (!strcmp(argv[1],"linked-preserved-hard")) {
        const char* requested=getenv("CJCJ_TEST_TABLE_HARD"); assert(requested);
        const Entry entries[]={{"cjHeapSize",requested}};
        CJ_MRT_CjRuntimeInitWithConfigV1(entries,1); hardExpected=requested;
    } else if (!strcmp(argv[1],"linked-low-hard")) {
        const Entry entries[]={{"cjHeapSize","256MB"}};
        CJ_MRT_CjRuntimeInitWithConfigV1(entries,1); hardExpected="4GB";
    } else if (!strcmp(argv[1],"env-over-table")) {
        const Entry entries[]={{"cjHeapSize","16GB"}};
        CJ_MRT_CjRuntimeInitWithConfigV1(entries,1);
    } else if (!strcmp(argv[1],"linked-octal-hard")) {
        const Entry entries[]={{"cjHeapSize","010000MB"}};
        CJ_MRT_CjRuntimeInitWithConfigV1(entries,1); hardExpected="010000MB";
    } else if (!strcmp(argv[1],"linked-hard")) {
        const Entry entries[]={{"cjHeapSize","16GB"}};
        CJ_MRT_CjRuntimeInitWithConfigV1(entries,1); hardExpected="16GB";
    } else if (!strcmp(argv[1],"linked-uncommit")) {
        const Entry entries[]={{"cjUncommit","1"}};
        CJ_MRT_CjRuntimeInitWithConfigV1(entries,1);
    } else if (!strcmp(argv[1],"linked-uncommit-delay")) {
        const Entry entries[]={{"cjUncommitDelay","5s"}};
        CJ_MRT_CjRuntimeInitWithConfigV1(entries,1);
    } else if (!strcmp(argv[1],"linked-hard-explicit-soft")) {
        const Entry entries[]={{"cjHeapSize","16GB"},{"cjSoftMaxHeapSize","12GB"}};
        CJ_MRT_CjRuntimeInitWithConfigV1(entries,2); expected="12GB"; hardExpected="16GB";
    } else {
        CJ_MRT_CjRuntimeInit();
        if (!strcmp(argv[1],"explicit")) expected="12GB";
    }
    assert(seenHard && !strcmp(hardExpected,seenHard));
    if (!getenv("cjHeapSize") && !getenv("cjSoftMaxHeapSize") && !getenv("cjUncommit")) {
        assert(!getenv("cjHeapSize"));
        pid_t c=fork(); assert(c>=0);
        if (!c) {execl(argv[0],argv[0],"env-only-child",NULL); _exit(99);}
        int status; assert(waitpid(c,&status,0)==c); assert(WIFEXITED(status)&&WEXITSTATUS(status)==0);
    }
    assert((!expected&&!seen)||(expected&&seen&&!strcmp(expected,seen)));
    if (strcmp(argv[1],"explicit")) assert(!getenv("cjSoftMaxHeapSize"));
    if (!strcmp(argv[1],"parent")) {
        pid_t child=fork(); assert(child>=0);
        if (!child) {assert(!setenv("cjHeapSize","2GB",1)); execl(argv[0],argv[0],"child",NULL); _exit(99);}
        int status; assert(waitpid(child,&status,0)==child); assert(WIFEXITED(status)&&WEXITSTATUS(status)==0);
    }
    printf("CONFIG %s hard=%s soft=%s uncommit=%s\\n",argv[1],seenHard,seen?seen:"unset",
        seenUncommit?seenUncommit:"unset"); return 0;
}
`);
  const cc = process.env.CC ?? 'cc';
  const flags = ['-std=c11','-O2','-D_POSIX_C_SOURCE=200809L','-Wall','-Wextra','-Werror'];
  for (const [name, src] of [['main',dir+'/main.c'],['runtime',dir+'/runtime.c'],
    ['config',shim+'/cjc_runtime_config.c'],['defaults',shim+'/cjc_heap_defaults.c']])
    run('cc-'+name,[cc,...flags,'-c',src,'-o',dir+'/'+name+'.o']);
  const exe=dir+'/cjcj-stage1';
  run('link',[cc,dir+'/main.o',dir+'/runtime.o',dir+'/config.o',dir+'/defaults.o','-pthread',
    '-Wl,--wrap=CJ_MRT_CjRuntimeInit','-Wl,--wrap=CJ_MRT_CjRuntimeInitWithConfigV1','-o',exe]);
  const env={...process.env,cjHeapSize:'16GB'}; delete env.cjSoftMaxHeapSize;
  delete env.cjUncommit; delete env.cjUncommitDelay;
  // Unset cjSoftMaxHeapSize must remain unset even when cjHeapSize > 8 GiB,
  // so ZGC Automatic Heap Sizing stays enabled (zArguments.cpp:22-41).
  assert.match(run('default',[exe,'default'],env), /CONFIG default hard=16GB soft=unset/);
  assert.match(run('linked-soft',[exe,'linked-soft'],env), /CONFIG linked-soft hard=16GB soft=12GB/);
  assert.match(run('parent',[exe,'parent'],env), /CONFIG parent hard=16GB soft=unset/);
  assert.match(run('explicit',[exe,'explicit'],{...env,cjSoftMaxHeapSize:'12GB'}),
    /CONFIG explicit hard=16GB soft=12GB/);
  run('low',[exe,'low'],{...env,cjHeapSize:'2GB'});
  const linked={...env}; delete linked.cjHeapSize;
  assert.match(run('linked-hard',[exe,'linked-hard'],linked),
    /CONFIG linked-hard hard=16GB soft=unset/);
  assert.match(run('linked-hard-explicit-soft',[exe,'linked-hard-explicit-soft'],linked),
    /CONFIG linked-hard-explicit-soft hard=16GB soft=12GB/);
  for (const mode of ['unset','linked-soft','linked-low-hard','linked-invalid-hard']) {
    const stdout=run(mode,[exe,mode],linked);
    assert.match(stdout,/CHILD_ENV_UNSET_OK/, 'child must execute environment assertions');
  }
  run('env-over-table',[exe,'env-over-table'],{...linked,cjHeapSize:'2GB'});
  run('unset-explicit-soft',[exe,'explicit'],{...linked,cjSoftMaxHeapSize:'12GB'});
  for (const hard of ['', 'invalid', '256MB'])
    run('hard-'+(hard||'empty'),[exe,'low'],{...linked,cjHeapSize:hard});
  // The consumed runtime parses this legal leading-zero hard as 4096 MiB.
  // Neither environment nor embedded-table selection may add an 8 GiB soft.
  run('octal-hard',[exe,'low'],{...env,cjHeapSize:'010000MB'});
  run('linked-octal-hard',[exe,'linked-octal-hard'],linked);
  // Invalid zero/base-0/overflow requests must reach runtime validation
  // unchanged, through either configuration source. This ABI stand-in only
  // verifies forwarding; the generated-entry regression checks real rejection.
  for (const hard of ['0GB', '+0GB', '08GB', '17592186044416GB',
    '17592186044417GB', '18014398509481984MB', '18446744073709551616KB']) {
    run('preserve-env-'+hard,[exe,'low'],{...linked,cjHeapSize:hard});
    run('preserve-table-'+hard,[exe,'linked-preserved-hard'],
      {...linked,CJCJ_TEST_TABLE_HARD:hard});
  }
  // Uncommit is off by default whatever the heap size, and any explicit setting wins.
  for (const [name, mode, extra, uncommit] of [
    ['uncommit-default','unset',{},'0'],
    ['uncommit-explicit-heap','default',{cjHeapSize:'16GB'},'0'],
    ['uncommit-env','unset',{cjUncommit:'1'},'1'],
    ['uncommit-env-explicit-heap','default',{cjHeapSize:'16GB',cjUncommit:'1'},'1'],
    ['uncommit-env-delay','low',{cjHeapSize:'2GB',cjUncommitDelay:'5s'},'unset'],
    ['uncommit-table','linked-uncommit',{},'1'],
    ['uncommit-table-delay','linked-uncommit-delay',{},'unset'],
    ['uncommit-env-over-table','linked-uncommit',{cjHeapSize:'2GB',cjUncommit:'0'},'0'],
  ])
    assert.match(run(name,[exe,mode],{...linked,...extra}), new RegExp(`uncommit=${uncommit}\\n`), name);
  console.log('COMPILER_HEAP_DEFAULTS_EVIDENCE '+dir);
});

test('LLP64 CompilerHeapKilobytes parses >32-bit KB counts with strtoull on host and MinGW', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'heap-llp64-'));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  const source = path.join(dir, 'main.c');
  const executable = path.join(dir, 'main');
  fs.writeFileSync(source, `
#include <assert.h>
#include <stddef.h>
#include <stdint.h>
extern int CJCJ_CompilerHeapKilobytes(const char* hard, size_t* result);
extern int CJCJ_CompilerHeapBelowMinimum(const char* hard);
int main(void) {
    size_t kb = 0;
    // > UINT32_MAX (4294967295) KB: fails with ERANGE under 32-bit strtoul on LLP64 Windows.
    assert(CJCJ_CompilerHeapKilobytes("5000000000KB", &kb) == 1);
    assert(kb == (size_t)5000000000ULL);
    assert(CJCJ_CompilerHeapBelowMinimum("5000000000KB") == 0);

    assert(CJCJ_CompilerHeapKilobytes("4294967296KB", &kb) == 1);
    assert(kb == (size_t)4294967296ULL);
    assert(CJCJ_CompilerHeapBelowMinimum("4294967296KB") == 0);

    // Exact 4 GiB boundary (4 * 1024 * 1024 = 4194304 KB).
    assert(CJCJ_CompilerHeapKilobytes("4194303KB", &kb) == 1);
    assert(kb == 4194303u);
    assert(CJCJ_CompilerHeapBelowMinimum("4194303KB") == 1);

    assert(CJCJ_CompilerHeapKilobytes("4194304KB", &kb) == 1);
    assert(kb == 4194304u);
    assert(CJCJ_CompilerHeapBelowMinimum("4194304KB") == 0);

    // Base-0 octal and invalid inputs.
    assert(CJCJ_CompilerHeapKilobytes("010000MB", &kb) == 1);
    assert(kb == 4194304u);
    assert(CJCJ_CompilerHeapBelowMinimum("010000MB") == 0);
    assert(CJCJ_CompilerHeapKilobytes("08GB", &kb) == 0);
    assert(CJCJ_CompilerHeapKilobytes("", &kb) == 0);
    assert(CJCJ_CompilerHeapBelowMinimum("") == 0);
    assert(CJCJ_CompilerHeapBelowMinimum(NULL) == 1);
    return 0;
}
`);
  const flags = process.platform === 'linux' ? ['-ldl', '-pthread'] : [];
  const built = spawnSync(process.env.CC ?? 'cc',
    ['-std=c11', '-O2', '-D_POSIX_C_SOURCE=200809L', '-Wall', '-Wextra', '-Werror', source, runtimeConfig, '-o', executable, ...flags],
    {encoding: 'utf8', timeout: 30000});
  assert.ifError(built.error);
  assert.equal(built.status, 0, built.stderr);
  const runResult = spawnSync(executable, [], {encoding: 'utf8', timeout: 10000});
  assert.ifError(runResult.error);
  assert.equal(runResult.status, 0, runResult.stderr);

  // Verify MinGW Clang emits CJCJ_CompilerHeapKilobytes/BelowMinimum using 64-bit strtoull, not 32-bit strtoul.
  const sysroot = fs.existsSync('/usr/x86_64-w64-mingw32/include/windows.h') ? ['--sysroot=/usr'] : [];
  const asm = spawnSync('clang', [
    '--target=x86_64-w64-mingw32', ...sysroot, '-std=c11', '-O2', '-D_POSIX_C_SOURCE=200809L',
    '-Wall', '-Wextra', '-Werror', '-S', runtimeConfig, '-o', '-',
  ], {encoding: 'utf8', timeout: 30000});
  if (asm.error?.code !== 'ENOENT') {
    assert.ifError(asm.error);
    assert.equal(asm.status, 0, asm.stderr);
    assert.equal(asm.stderr, '');
    assert.match(asm.stdout, /^CJCJ_CompilerHeapKilobytes:/m);
    assert.match(asm.stdout, /^CJCJ_CompilerHeapBelowMinimum:/m);
    const fnBody = asm.stdout.slice(asm.stdout.indexOf('CJCJ_CompilerHeapKilobytes:'), asm.stdout.indexOf('CJCJ_CompilerHeapBelowMinimum:'));
    assert.match(fnBody, /\bstrtoull\b/, 'LLP64 Windows build must parse heap sizes with 64-bit strtoull');
    assert.doesNotMatch(fnBody, /\bstrtoul\b/, 'LLP64 Windows build must not truncate heap sizes through 32-bit strtoul');
  }
});

test('Windows cjc_heap_defaults compiles cleanly and links via MinGW ld.lld --wrap for V1 and legacy hosts', t => {
  const mingwLib = '/usr/x86_64-w64-mingw32/lib';
  const hasMingw = fs.existsSync('/usr/x86_64-w64-mingw32/include/windows.h') &&
    fs.existsSync(path.join(mingwLib, 'libmsvcrt.a')) &&
    fs.existsSync(path.join(mingwLib, 'libkernel32.a'));
  if (!hasMingw) {
    t.skip('MinGW sysroot not installed');
    return;
  }
  for (const tool of ['clang', 'ld.lld', 'llvm-readobj', 'llvm-objdump']) {
    if (spawnSync(tool, ['--version'], {encoding: 'utf8'}).error?.code === 'ENOENT') {
      t.skip(`${tool} not installed`);
      return;
    }
  }
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'win-heap-defaults-'));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  const heapDefaults = path.join(shim, 'cjc_heap_defaults.c');
  const runTool = (cmd, args) => {
    const r = spawnSync(cmd, args, {encoding: 'utf8', timeout: 30000});
    assert.ifError(r.error);
    assert.equal(r.status, 0, `${cmd} ${args.join(' ')}:\n${r.stderr}`);
    return r;
  };
  const ccFlags = ['--target=x86_64-w64-mingw32', '--sysroot=/usr', '-std=c11', '-O2', '-ffunction-sections', '-Wall', '-Wextra', '-Werror'];

  // Build a stand-in libcangjie-runtime.dll exporting both init ABIs, matching real Windows SDK linking.
  fs.writeFileSync(path.join(dir, 'rt.c'), `
#include <stddef.h>
__declspec(dllexport) void CJ_MRT_CjRuntimeInit(void) {}
__declspec(dllexport) void CJ_MRT_CjRuntimeInitWithConfigV1(const void* e, size_t n) { (void)e; (void)n; }
int DllMain(void* h, unsigned r, void* p) { (void)h; (void)r; (void)p; return 1; }
`);
  fs.writeFileSync(path.join(dir, 'rt_legacy.c'), `
__declspec(dllexport) void CJ_MRT_CjRuntimeInit(void) {}
int DllMain(void* h, unsigned r, void* p) { (void)h; (void)r; (void)p; return 1; }
`);
  fs.writeFileSync(path.join(dir, 'main.c'), `
extern void CJ_MRT_CjRuntimeInit(void);
void ___chkstk_ms(void) {}
int entry(void) { CJ_MRT_CjRuntimeInit(); return 0; }
`);
  runTool('clang', [...ccFlags, '-c', path.join(dir, 'rt.c'), '-o', path.join(dir, 'rt.o')]);
  runTool('ld.lld', ['-m', 'i386pep', '-shared', '-e', 'DllMain', path.join(dir, 'rt.o'), '-o', path.join(dir, 'libcangjie-runtime.dll')]);
  runTool('clang', [...ccFlags, '-c', path.join(dir, 'rt_legacy.c'), '-o', path.join(dir, 'rt_legacy.o')]);
  runTool('ld.lld', ['-m', 'i386pep', '-shared', '-e', 'DllMain', path.join(dir, 'rt_legacy.o'), '-o', path.join(dir, 'libcangjie-runtime-legacy.dll')]);
  runTool('clang', [...ccFlags, '-c', path.join(dir, 'main.c'), '-o', path.join(dir, 'main.o')]);
  runTool('clang', [...ccFlags, '-D_POSIX_C_SOURCE=200809L', '-c', runtimeConfig, '-o', path.join(dir, 'config.o')]);
  runTool('clang', [...ccFlags, '-c', heapDefaults, '-o', path.join(dir, 'defaults_v1.o')]);
  runTool('clang', [...ccFlags, '-DCJCJ_LEGACY_HOST_RUNTIME', '-c', heapDefaults, '-o', path.join(dir, 'defaults_legacy.o')]);

  // Verify V1 link when main() only references CJ_MRT_CjRuntimeInit (real cjc.exe shape).
  const v1Exe = path.join(dir, 'cjc_v1.exe');
  runTool('ld.lld', [
    '-m', 'i386pep', '--gc-sections', '-e', 'entry', '-o', v1Exe,
    path.join(dir, 'main.o'), path.join(dir, 'config.o'), path.join(dir, 'defaults_v1.o'),
    '--wrap=CJ_MRT_CjRuntimeInit', '--wrap=CJ_MRT_CjRuntimeInitWithConfigV1',
    '-L' + dir, '-l:libcangjie-runtime.dll',
    '-L' + mingwLib, '-lmingwex', '-lmingw32', '-lmsvcrt', '-lkernel32',
  ]);
  const v1Imports = runTool('llvm-readobj', ['--coff-imports', v1Exe]).stdout;
  assert.match(v1Imports, /Name: libcangjie-runtime\.dll[\s\S]*Symbol: CJ_MRT_CjRuntimeInitWithConfigV1 /,
    'COFF --wrap must pull CJ_MRT_CjRuntimeInitWithConfigV1 from libcangjie-runtime.dll');
  const v1Disasm = runTool('llvm-objdump', ['-d', v1Exe]).stdout;
  assert.match(v1Disasm, /<entry>:[\s\S]*?callq\s+\S+\s+<__wrap_CJ_MRT_CjRuntimeInit>/);
  assert.match(v1Disasm, /<__wrap_CJ_MRT_CjRuntimeInit>:[\s\S]*?<__wrap_CJ_MRT_CjRuntimeInitWithConfigV1>/);
  assert.match(v1Disasm, /<CJ_MRT_CjRuntimeInitWithConfigV1>:\n\s*[0-9a-f]+:\s+ff 25[\s\S]*<__imp_CJ_MRT_CjRuntimeInitWithConfigV1>/,
    'V1 wrapper must jump to a real IAT import thunk, not a zero relocation');

  // Verify legacy stage1 link against a host DLL without CJ_MRT_CjRuntimeInitWithConfigV1.
  const legacyExe = path.join(dir, 'cjc_legacy.exe');
  runTool('ld.lld', [
    '-m', 'i386pep', '--gc-sections', '-e', 'entry', '-o', legacyExe,
    path.join(dir, 'main.o'), path.join(dir, 'config.o'), path.join(dir, 'defaults_legacy.o'),
    '--wrap=CJ_MRT_CjRuntimeInit',
    '-L' + dir, '-l:libcangjie-runtime-legacy.dll',
    '-L' + mingwLib, '-lmingwex', '-lmingw32', '-lmsvcrt', '-lkernel32',
  ]);
  const legacyImports = runTool('llvm-readobj', ['--coff-imports', legacyExe]).stdout;
  assert.match(legacyImports, /Name: libcangjie-runtime-legacy\.dll[\s\S]*Symbol: CJ_MRT_CjRuntimeInit /);
  const legacyDisasm = runTool('llvm-objdump', ['-d', legacyExe]).stdout;
  assert.match(legacyDisasm, /<entry>:[\s\S]*?callq\s+\S+\s+<__wrap_CJ_MRT_CjRuntimeInit>/);
  assert.match(legacyDisasm, /<CJ_MRT_CjRuntimeInit>:\n\s*[0-9a-f]+:\s+ff 25[\s\S]*<__imp_CJ_MRT_CjRuntimeInit>/);
});

test('Darwin cjc_heap_defaults compiles cleanly and overrides libcangjie-runtime via private external + dlsym(RTLD_NEXT)', t => {
  const ld64 = [
    'ld64.lld',
    '/usr/lib/llvm-20/bin/ld64.lld',
    '/usr/lib/llvm-19/bin/ld64.lld',
  ].find((bin) => spawnSync(bin, ['--version'], {encoding: 'utf8'}).status === 0);
  if (!ld64 || spawnSync('clang', ['--version'], {encoding: 'utf8'}).error?.code === 'ENOENT') {
    t.skip('clang or ld64.lld not installed');
    return;
  }
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'darwin-heap-defaults-'));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  const inc = path.join(dir, 'inc');
  fs.mkdirSync(inc);
  fs.writeFileSync(path.join(inc, 'stddef.h'), 'typedef unsigned long size_t;\n#define NULL ((void*)0)\n');
  fs.writeFileSync(path.join(inc, 'stdint.h'), '#define SIZE_MAX ((size_t)-1)\n');
  fs.writeFileSync(path.join(inc, 'stdlib.h'),
    '#include <stddef.h>\nvoid abort(void);\nvoid* malloc(size_t);\nvoid free(void*);\nchar* getenv(const char*);\nint setenv(const char*, const char*, int);\nint unsetenv(const char*);\n');
  fs.writeFileSync(path.join(inc, 'string.h'),
    '#include <stddef.h>\nint strcmp(const char*, const char*);\nsize_t strlen(const char*);\nvoid* memcpy(void*, const void*, size_t);\n');
  fs.writeFileSync(path.join(inc, 'dlfcn.h'),
    '#ifndef _DARWIN_C_SOURCE\n#error "_DARWIN_C_SOURCE must be defined for RTLD_NEXT on Darwin"\n#endif\n#define RTLD_NEXT ((void*)-1)\nvoid* dlsym(void*, const char*);\n');
  fs.writeFileSync(path.join(dir, 'main.c'),
    'extern void CJ_MRT_CjRuntimeInit(void);\nextern void CJ_MRT_CjRuntimeStart(void*);\nint main(void) { CJ_MRT_CjRuntimeInit(); CJ_MRT_CjRuntimeStart(0); return 0; }\n');
  fs.writeFileSync(path.join(dir, 'stub_cfg.c'),
    '__attribute__((visibility("hidden"))) int CJCJ_CompilerHeapBelowMinimum(const char* h) { return h == 0; }\n');
  fs.writeFileSync(path.join(dir, 'libSystem.tbd'), `--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-macos ]
install-name:    '/usr/lib/libSystem.B.dylib'
exports:
  - targets:         [ arm64-macos ]
    symbols:         [ dyld_stub_binder, _dlsym, _abort, _getenv, _setenv, _unsetenv, _malloc, _free, _strcmp, _strlen, _memcpy ]
...
`);
  fs.writeFileSync(path.join(dir, 'libcangjie-runtime.tbd'), `--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-macos ]
install-name:    '@rpath/libcangjie-runtime.dylib'
exports:
  - targets:         [ arm64-macos ]
    symbols:         [ _CJ_MRT_CjRuntimeInit, _CJ_MRT_CjRuntimeInitWithConfigV1, _CJ_MRT_CjRuntimeStart ]
...
`);
  const runTool = (cmd, args) => {
    const r = spawnSync(cmd, args, {encoding: 'utf8', timeout: 30000});
    assert.ifError(r.error);
    assert.equal(r.status, 0, `${cmd} ${args.join(' ')}:\n${r.stderr}`);
    return r;
  };
  const darwinCc = ['--target=arm64-apple-macos12', '-nostdinc', '-isystem', inc, '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror'];
  runTool('clang', [...darwinCc, '-c', path.join(dir, 'main.c'), '-o', path.join(dir, 'main.o')]);
  runTool('clang', [...darwinCc, '-c', path.join(dir, 'stub_cfg.c'), '-o', path.join(dir, 'stub_cfg.o')]);
  runTool('clang', [...darwinCc, '-c', path.join(shim, 'cjc_heap_defaults.c'), '-o', path.join(dir, 'defaults.o')]);
  const exe = path.join(dir, 'cjc');
  runTool(ld64, [
    '-arch', 'arm64', '-platform_version', 'macos', '12.0', '12.0',
    '-export_dynamic', '-dead_strip', '-pie', '-o', exe,
    path.join(dir, 'main.o'), path.join(dir, 'stub_cfg.o'), path.join(dir, 'defaults.o'),
    path.join(dir, 'libcangjie-runtime.tbd'), path.join(dir, 'libSystem.tbd'),
  ]);
  const nm = runTool('llvm-nm', ['-m', exe]).stdout;
  assert.match(nm, /non-external \(was a private external\) _CJ_MRT_CjRuntimeInit\b/);
  assert.match(nm, /\(undefined\) external _dlsym \(from libSystem\)/);
  assert.doesNotMatch(nm, /\(undefined\) external _CJ_MRT_CjRuntimeInit\b/);
});
