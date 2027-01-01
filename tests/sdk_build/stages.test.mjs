import { peExports, runtimeFixture } from './fixtures/pure-runtime.mjs';
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
import test from 'node:test';
import { loadPins, repo } from '../../build/common.mjs';
import { compilerHeap, compilerStageBudget, parallelCompilerBudget } from '../../build/lib/budget.mjs';
import { darwinLlvmVersion } from '../../build/lib/darwin-cross.mjs';
import { downloadFile } from '../../build/lib/download.mjs';
import { cleanSdkEnvironment, sdkEnvironment } from '../../build/lib/environment.mjs';
import { RELEASE_TARGETS, homebrewPrefix, sdkPlatform } from '../../build/lib/platforms.mjs';
import { effectiveLinkOptions, stage1LinkOptions } from '../../build/compiler/link-options.mjs';
import { buildWindowsCompilerOverrideLinkOption, verifyWindowsCxxRuntimeImports } from '../../build/compiler/windows.mjs';
import {
  buildUnixCompilerOverrideLinkOption, cjpmBuildEnvironment, compilerCliOverrideArgs,
  installCompilerBinaries, requireCjpmCliOverrides, startStage,
} from '../../build/build-compiler.mjs';
import {
  findCompilerRtArchive, shouldInstallLldbLib, shouldInstallLlvmBin, shouldInstallLlvmLib,
} from '../../build/build-llvm.mjs';
import {stdlibBuildEnvironment,stdlibCmakePath,stdlibNativeTargetArgs} from '../../build/build-stdlib.mjs';
import {stageWindowsOpenSslPrefix,prepareJavaInteropClangShim} from '../../build/build-extras.mjs';
import {CROSS_STD_UPLOAD_SLOTS,computeReleasePlan} from '../../build/release-plan.mjs';
import {downloadOverlays} from '../../build/ci/artifacts.mjs';
import {elfHeader,fixtureNativeTools,versionNeeds} from './fixtures/elf.mjs';
import {windowsCpythonIdentity,windowsCpythonReady} from '../../build/lib/sdk-install.mjs';

test('sema only imports the ArkTS pass inside NativeFFI',()=>{
  const cwd=path.join(repo,'packages/sema/src');
  const sources=fs.globSync('**/*.cj',{cwd,exclude:['NativeFFI/**']});
  assert.ok(sources.includes('PreCheck.cj'));
  for(const file of sources){
    const source=fs.readFileSync(path.join(cwd,file),'utf8');
    assert.doesNotMatch(source,/\bimport\s+cjcj::sema\.NativeFFI\.ArkTS\b/,file);
  }
});

test('Wasm component tools are pinned for every SDK host', () => {
  const { wasmTools, wasmToolsP3 } = loadPins().crossSdks.wasip2;
  for (const [host, asset] of Object.entries({
    'linux-x64': 'x86_64-linux.tar.gz', 'linux-aarch64': 'aarch64-linux.tar.gz',
    'darwin-arm64': 'aarch64-macos.tar.gz', 'darwin-x64': 'x86_64-macos.tar.gz',
    'windows-x64': 'x86_64-windows.zip',
  })) {
    for (const [pins, version] of [[wasmTools, '1.217.0'], [wasmToolsP3, '1.264.0']]) {
      assert.equal(pins[host].url, `https://github.com/bytecodealliance/wasm-tools/releases/download/v${version}/wasm-tools-${version}-${asset}`);
      assert.match(pins[host].sha256, /^[0-9a-f]{64}$/);
    }
  }
});

test('source pins use full commit SHAs and select the expected tools revision',()=>{
  const pins=loadPins();
  assert.equal(Object.keys(pins.repos).length,12);
  for(const [name,pin] of Object.entries(pins.repos)){
    assert.match(pin.sha,/^[0-9a-f]{40}$/,name+' source SHA');
  }
  assert.equal(pins.repos.cjcjRuntime.url,'https://github.com/cjcj-dev/cjcj-runtime.git');
  assert.equal(pins.repos.cjcjRuntime.sha,'7e4405080735f591570309a2a7c48e920a155ec8');
  assert.equal(pins.repos.tools.sha,'3e994da773319894db1e29711d09c517246dcc2c');
});

test('standalone std and stdx source pins select the published commits',()=>{
  const {std,stdx}=loadPins().repos;
  assert.deepEqual(std,{url:'https://github.com/cjcj-dev/cjcj-std.git',sha:'0daf3b431ea1789246adc5288fb0819fb27174d4'});
  assert.deepEqual(stdx,{url:'https://github.com/cjcj-dev/cjcj-stdx.git',sha:'8960d75e96304c57fcc6660b4ec4d747607197ce'});
});

test('source pins select the expected LLVM revision',()=>{
  const pins=loadPins();
  assert.equal(pins.repos.llvm.sha,'ccb9994bd79d18250b992b9d863d4c12ef5d9932');
});

test('WASI sysroot pin selects the 21.0 release archive',()=>{
  const pin=loadPins().crossSdks.wasiSysroot;
  assert.equal(pin.version,'21.0');
  assert.equal(pin.url,'https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-21/wasi-sysroot-21.0.tar.gz');
  assert.equal(pin.sha256,'6aac42fc29474f052ac8fb92f45658a9fedf196857eba2493e14216667fff524');
});

test('Lombok pin identifies the annotation processor jar',()=>{
  const pin=loadPins().toolchains.lombok;
  assert.equal(pin.version,'1.18.36');
  assert.equal(pin.file,'lombok-'+pin.version+'.jar');
  assert.equal(pin.url,'https://repo1.maven.org/maven2/org/projectlombok/lombok/'+pin.version+'/'+pin.file);
  assert.equal(pin.size,2054266);
  assert.equal(pin.sha256,'73b6b05b6a2d365b700bab08d30f94de9d336490bc0acce5b6181fef48cbf18e');
});

test('Release downloads the pinned Lombok jar for interop',()=>{
  const yaml=fs.readFileSync(path.join(repo,'.github/workflows/release.yml'),'utf8');
  assert.match(yaml,/^\s*run: node build\/setup\.mjs lombok --out \.\.\/jars\s*$/m);
  assert.doesNotMatch(yaml,/\bmvn\b|--profile ci/);
  assert.match(yaml,/--only cjpm --sdk \.\.\/cjpm-host --host-sdk \.\.\/seed-host --sources \.\.\/src/);
  assert.ok(yaml.includes('--lombok ../jars/'+loadPins().toolchains.lombok.file));
  assert.match(yaml,/--repos tools,stdx,compiler/);
  assert.match(yaml,/repos\+=,javaInterop/);
});

test('Prepare packages and smoke tests only the CI SDK profile',()=>{
  const yaml=fs.readFileSync(path.join(repo,'.github/workflows/prepare.yml'),'utf8');
  assert.doesNotMatch(yaml,/lombok|setup-java|javaInterop/);
  assert.match(yaml,/build-extras\.mjs --only cjpm /);
  assert.match(yaml,/package-sdk\.mjs --profile ci /);
  assert.match(yaml,/test-sdk\.mjs .*--mode smoke --profile ci/);
});

test('setup lombok writes verified bytes and rejects incorrect pins',t=>{
  const dir=fixture(t),out=path.join(dir,'jars'),body=Buffer.from('offline jar fixture');
  fs.copyFileSync(path.join(repo,'build/setup.mjs'),path.join(dir,'setup.mjs'));
  fs.copyFileSync(path.join(repo,'build/common.mjs'),path.join(dir,'common.mjs'));
  fs.cpSync(path.join(repo,'build/lib'),path.join(dir,'lib'),{recursive:true});
  fs.cpSync(path.join(repo,'build/compiler'),path.join(dir,'compiler'),{recursive:true});
  fs.renameSync(path.join(dir,'lib/download.mjs'),path.join(dir,'lib/real-download.mjs'));
  put(path.join(dir,'lib/download.mjs'),`import {downloadFile as download} from './real-download.mjs';
export {gitFetchCommit} from './real-download.mjs';
export const downloadFile=(url,dest,pin)=>download(url,dest,{...pin,sleepImpl:async()=>{}});`);
  const pin={...loadPins().toolchains.lombok,url:'data:application/octet-stream;base64,'+body.toString('base64'),
    size:body.length,sha256:createHash('sha256').update(body).digest('hex')};
  const file=path.join(out,pin.file);
  function setup(overrides){
    put(path.join(dir,'pins.json'),JSON.stringify({toolchains:{lombok:{...pin,...overrides}}}));
    return spawnSync(process.execPath,[path.join(dir,'setup.mjs'),'lombok','--out',out],{encoding:'utf8'});
  }
  const ok=setup({});
  assert.equal(ok.status,0,ok.stderr);
  assert.deepEqual(fs.readFileSync(file),body);
  fs.unlinkSync(file);
  for(const overrides of [{sha256:'0'.repeat(64)},{size:body.length+1}]){
    const bad=setup(overrides);
    assert.equal(bad.status,1,bad.stderr);
    assert.match(bad.stderr,/size or sha256 mismatch/);
    assert.deepEqual(fs.readdirSync(out),[]);
  }
});

const downloadUrl='https://example.invalid/artifact';
const downloadBody=Buffer.from('verified artifact');
const downloadPin={size:downloadBody.length,sha256:createHash('sha256').update(downloadBody).digest('hex')};

test('downloadFile honors Retry-After on HTTP 429 and verifies the download',async t=>{
  const dir=fixture(t),dest=path.join(dir,'artifact');
  const now=Date.UTC(2026,0,1);
  t.mock.method(Date,'now',()=>now);
  for(const [header,expected] of [
    ['7',7000],
    [new Date(now+11000).toUTCString(),11000],
    ['0',1000],
    [new Date(now+180000).toUTCString(),120000],
    ['1.5',2000],
  ]){
    const waits=[];
    let attempts=0;
    const fetchImpl=async (url,{headers})=>{
      assert.equal(url,downloadUrl);
      assert.equal(headers['User-Agent'],'cjcj-build/0.0.2');
      if(++attempts===1)return new Response('rate limited',{status:429,headers:{'Retry-After':header}});
      return new Response(downloadBody);
    };
    assert.equal(await downloadFile(downloadUrl,dest,{...downloadPin,fetchImpl,sleepImpl:ms=>waits.push(ms)}),dest);
    assert.equal(attempts,2);
    assert.deepEqual(waits,[expected],header);
    assert.deepEqual(fs.readFileSync(dest),downloadBody);
    fs.unlinkSync(dest);
  }
});

test('downloadFile fails fast on HTTP 404',async t=>{
  const dir=fixture(t),dest=path.join(dir,'artifact'),waits=[];
  let attempts=0;
  const fetchImpl=async ()=>{
    attempts++;
    return new Response('missing',{status:404});
  };
  await assert.rejects(downloadFile(downloadUrl,dest,{fetchImpl,sleepImpl:ms=>waits.push(ms)}),/HTTP 404/);
  assert.equal(attempts,1);
  assert.deepEqual(waits,[]);
  assert.deepEqual(fs.readdirSync(dir),[]);
});

test('downloadFile backs off on HTTP 503 and stops at maxAttempts',async t=>{
  const dir=fixture(t),dest=path.join(dir,'artifact'),waits=[];
  let attempts=0;
  const fetchImpl=async ()=>{
    attempts++;
    return new Response('unavailable',{status:503});
  };
  await assert.rejects(downloadFile(downloadUrl,dest,{fetchImpl,sleepImpl:ms=>waits.push(ms),maxAttempts:4}),/HTTP 503/);
  assert.equal(attempts,4);
  assert.deepEqual(waits,[2000,4000,8000]);
  assert.deepEqual(fs.readdirSync(dir),[]);
});

test('downloadFile retries network failures and mismatched bytes within the default attempt limit',async t=>{
  const dir=fixture(t),dest=path.join(dir,'artifact'),waits=[];
  const badHash=Buffer.from(downloadBody);
  badHash[0]^=1;
  const responses=[
    ()=>{throw new TypeError('fetch failed');},
    ()=>new Response(new ReadableStream({start(controller){controller.error(new Error('connection closed'));}})),
    ()=>new Response('truncated'),
    ()=>new Response(badHash),
    ()=>new Response('unavailable',{status:503}),
    ()=>new Response(downloadBody),
  ];
  let attempts=0;
  const fetchImpl=async ()=>responses[attempts++]();
  await assert.doesNotReject(downloadFile(downloadUrl,dest,{...downloadPin,fetchImpl,sleepImpl:ms=>waits.push(ms)}));
  assert.equal(attempts,6);
  assert.deepEqual(waits,[2000,4000,8000,16000,32000]);
  assert.deepEqual(fs.readdirSync(dir),['artifact']);
  assert.deepEqual(fs.readFileSync(dest),downloadBody);
});

test('downloadFile rejects malformed digests, non-positive sizes, and missing required sha256 before fetching',async t=>{
  const dir=fixture(t),dest=path.join(dir,'artifact');
  let fetched=0;
  const fetchImpl=async ()=>{fetched++;return new Response(downloadBody);};
  await assert.rejects(downloadFile(downloadUrl,dest,{sha256:'not-hex',fetchImpl}),/invalid download sha256/);
  await assert.rejects(downloadFile(downloadUrl,dest,{sha256:'',fetchImpl}),/invalid download sha256/);
  await assert.rejects(downloadFile(downloadUrl,dest,{size:0,fetchImpl}),/invalid download size/);
  await assert.rejects(downloadFile(downloadUrl,dest,{size:-5,fetchImpl}),/invalid download size/);
  await assert.rejects(downloadFile(downloadUrl,dest,{requireIntegrity:true,fetchImpl}),/missing required sha256/);
  assert.equal(fetched,0,'invalid integrity pins must fail before any network request');
});

for(const workflow of ['prepare','release','ci']){
  test(workflow+' builds stage1 from its checkout',()=>{
    const yaml=fs.readFileSync(path.join(repo,'.github/workflows',workflow+'.yml'),'utf8');
    // Join shell continuations and YAML's indented, folded command arguments.
    const commands=yaml.replace(/\\\r?\n\s*|\r?\n[ \t]+(?=--)/g,' ').split('\n');
    const stages=commands.filter(line=>line.includes('build/build-compiler.mjs --stage stage1'));
    assert.ok(stages.length>0);
    for(const command of stages)assert.doesNotMatch(command,/--source\b/);
    assert.match(yaml,/rm -rf \.\.\/stage1 \.\.\/stage1\.target\b/);
  });
}

for(const workflow of ['prepare','release-host-sdk']){
  test(workflow+' builds final std with the native compiler headers',()=>{
    const yaml=fs.readFileSync(path.join(repo,'.github/workflows',workflow+'.yml'),'utf8');
    const commands=yaml.replace(/\\\r?\n\s*|\r?\n[ \t]+(?=--)/g,' ').split('\n');
    const stages=commands.filter(line=>/^\s*(?:node build\/build-stdlib\.mjs\b|args=\(\s*--stage)/.test(line) && /--stage final-stdlib\b/.test(line));
    assert.ok(stages.length>0,'missing final-stdlib command');
    for(const command of stages){
      const includes=Array.from(command.matchAll(/(?:^|\s)--include(?:=|\s+)([^\s)]+)/g),m=>m[1]);
      assert.deepEqual(includes,['../base/native/include']);
    }
  });
}

for(const workflow of ['prepare','release']){
  test(workflow+' builds extras with the native compiler headers',()=>{
    const yaml=fs.readFileSync(path.join(repo,'.github/workflows',workflow+'.yml'),'utf8');
    const commands=yaml.replace(/\\\r?\n\s*|\r?\n[ \t]+(?=--)/g,' ').split('\n');
    const extras=commands.filter(line=>/^\s*node build\/build-extras\.mjs\b/.test(line));
    assert.ok(extras.length>0,'missing extras command');
    for(const command of extras)assert.deepEqual(Array.from(command.matchAll(/(?:^|\s)--include(?:=|\s+)(\S+)/g),m=>m[1]),['../base/native/include']);
  });
}

for(const [workflow,jobs] of Object.entries({prepare:['bootstrap-x64','bootstrap-arm64','stdlib-shard-x64','stdlib-shard-arm64','ci-sdk-x64','ci-sdk-arm64'],ci:['build-and-smoke','package-tests'],release:['stage2-linux','host-sdk-extras-stdx-linux-x64','host-sdk-extras-tools-linux-x64','host-sdk-extras-stdx-linux-aarch64','host-sdk-extras-tools-linux-aarch64','host-sdk-extras-stdx-windows-x64','host-sdk-extras-tools-windows-x64','host-sdk-extras-stdx-darwin','host-sdk-extras-tools-darwin','host-sdk-extras-stdx-darwin-x64','host-sdk-extras-tools-darwin-x64']})){
  test(workflow+' sets the compiler heap for each SDK job',()=>{
    const yaml=fs.readFileSync(path.join(repo,'.github/workflows',workflow+'.yml'),'utf8');
    const blocks=yaml.split(/^  (?=[\w-]+:[ \t]*$)/m);
    for(const job of jobs){
      const block=blocks.find(b=>b.startsWith(job+':\n'));
      assert.ok(block,job);
      const env=block.match(/^    env:\n((?:      .*\n)+)/m)?.[1]||'';
      assert.ok(env.split('\n').includes('      CJCJ_HEAP_SIZE: ${{ vars.cjHeapSize }}'),job);
    }
    assert.doesNotMatch(yaml,/^\s*cjHeapSize:/m);
    assert.doesNotMatch(yaml,/^\s*CJCJ_HEAP_SIZE:.*\b(?:6|12|16|20)GB\b/m);
  });
}

for(const key of ['linux-x64','linux-aarch64','darwin-arm64','darwin-x64']){
  test('stage1 uses checkout link and heap inputs: '+key,{skip:process.platform==='win32'},()=>{
    const {platform,llvmDirectory,llvmLibrary,llvmVersion,os}=sdkPlatform(key);
    const workspaceText=fs.readFileSync(path.join(repo,'cjpm.toml'),'utf8');
    const packageText=fs.readFileSync(path.join(repo,'packages/cjc/cjpm.toml'),'utf8');
    const codegen=effectiveLinkOptions(fs.readFileSync(path.join(repo,'packages/codegen/cjpm.toml'),'utf8'),platform);
    assert.ok(codegen.includes('runtime_shim/cjc_llvm_backend.o'));
    assert.ok(codegen.includes('${CANGJIE_HOME}/third_party/llvm/'+llvmDirectory+'/'+llvmLibrary.replace(llvmVersion,'${LLVM_VERSION}')));
    const link='runtime_shim/stage1-'+llvmLibrary;
    const llvmLibraryFile=path.resolve(repo,'../native/third_party/llvm',llvmDirectory,llvmLibrary);
    for(const supports of [true,false]){
      const flags=stage1LinkOptions(packageText,sdkPlatform(key),link,path.dirname(llvmLibraryFile),supports);
      assert.ok(flags.includes(path.normalize(link)));
      assert.ok(flags.includes('runtime_shim/cjc_mimalloc.o'));
      assert.ok(flags.includes('runtime_shim/libcjselfhost_support.a'));
      assert.ok(flags.includes('runtime_shim/cjc_heap_defaults.o'),key+' must link cjc_heap_defaults.o');
      assert.equal(flags.includes('--wrap=CJ_MRT_CjRuntimeInit'),os==='linux');
      assert.ok(flags.includes('runtime_shim/cjc_llvm_backend.o'));
      assert.equal(flags.includes('--wrap=CJ_MRT_CjRuntimeInitWithConfigV1'),os==='linux'&&supports);
    }
    assert.ok(fs.existsSync(path.join(repo,'runtime_shim/cjc_heap_defaults.c')));
    assert.ok(fs.existsSync(path.join(repo,'runtime_shim/cjc_mimalloc.c')));
    assert.ok(!workspaceText.includes('cjc_mimalloc.o'),'workspace cjpm.toml must not link cjc_mimalloc.o');
    assert.ok(!workspaceText.includes('cjc_heap_defaults.o'),'workspace cjpm.toml must not link cjc_heap_defaults.o');
  });
}

test('Windows compiler links cjc_heap_defaults and --wrap for packages/cjc only, honoring supportsConfigV1',async t=>{
  const {source,sdk,mingw}=windowsCompilerLinkFixture(t,'mingw');
  const workspaceText=fs.readFileSync(path.join(repo,'cjpm.toml'),'utf8');
  assert.ok(!workspaceText.includes('cjc_heap_defaults.o'));
  assert.ok(!workspaceText.includes('--wrap=CJ_MRT_CjRuntimeInit'));
  for(const nonCompiler of ['packages/utils/cjpm.toml','packages/compiler_unittest/cjpm.toml']){
    const text=fs.readFileSync(path.join(repo,nonCompiler),'utf8');
    assert.ok(!text.includes('cjc_heap_defaults.o'),nonCompiler);
    assert.ok(!text.includes('--wrap=CJ_MRT_CjRuntimeInit'),nonCompiler);
  }
  for(const supportsConfigV1 of [true,false]){
    const override=await buildWindowsCompilerOverrideLinkOption(
      source,sdk,mingw,path.join(source,'.native-link'),{supportsConfigV1});
    const tokens=override.split(/\s+/);
    assert.ok(tokens.includes('runtime_shim/cjc_heap_defaults.o'));
    assert.ok(tokens.includes('--wrap=CJ_MRT_CjRuntimeInit'));
    assert.equal(tokens.includes('--wrap=CJ_MRT_CjRuntimeInitWithConfigV1'),supportsConfigV1);
  }
});

const tuple='linux_x86_64_cjnative';
// Every supported cjpm lists these flags; build-compiler refuses one that does not.
const cjpmHelp='case "$*" in "build --help") echo "--opt-level --override-compile-option --override-link-option"; exit 0;; esac\n';
function fixture(t){
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'sdk-stage-'));
  t.after(()=>fs.rmSync(root,{recursive:true,force:true}));
  return root;
}
function put(file,data='',mode=0o644){
  fs.mkdirSync(path.dirname(file),{recursive:true});
  fs.writeFileSync(file,data,{mode});
}
function cli(name,args,env={},options=[]){
  const child=spawnSync(process.execPath,[...options,path.join(repo,'build',name+'.mjs'),...args],
    {cwd:repo,env:{...process.env,...env},encoding:'utf8'});
  assert.equal(child.status,0,child.error?.message||child.stderr+child.stdout);
}
const linux={skip:process.platform!=='linux'};
const launcherNames=['CMAKE_C_COMPILER_LAUNCHER','CMAKE_CXX_COMPILER_LAUNCHER'];
const noLaunchers=Object.fromEntries(launcherNames.map(name=>[name,undefined]));
const mockLaunchers=Object.fromEntries(launcherNames.map((name,index)=>[name,'/mock cache/launcher '+index]));
function compilerFixture(t){
  const dir=fixture(t),src=dir+'/checkout',host=dir+'/host',native=dir+'/native',out=dir+'/stage1';
  const shim='runtime_shim/cjselfhost_llvmshim.o',selected=native+'/third_party/llvm/runtime_shim/cjselfhost_llvmshim.o';
  for(const file of ['.gitignore','cjpm.toml','cjpm.lock','packages/cjc/cjpm.toml','build/common.mjs','build/wasip2/layout.mjs','build/wasip3/layout.mjs',
    ...['lib','compiler','package'].flatMap(dir=>fs.readdirSync(path.join(repo,'build',dir)).map(name=>`build/${dir}/${name}`)),
    'packages/basic/src/Version.cj','schema/StdxChirFormat.fbs','schema/chir-attributes.txt','packages/chir/src/Enums.cj',
    'build/build-compiler.mjs','runtime_shim/build_shim.mjs','runtime_shim/cjselfhost_llvmshim.cpp','runtime_shim/cjc_llvm_backend.cpp','runtime_shim/cjc_heap_defaults.c','runtime_shim/cjc_runtime_config.c','runtime_shim/cjselfhost_support.c','runtime_shim/macro_runtime_binding.inc','runtime_shim/cjc_mimalloc.c','runtime_shim/cjc_mimalloc_win_shim.c'])
    put(src+'/'+file,fs.readFileSync(path.join(repo,file)));
  const env={...process.env,CC:dir+'/bin/cc',CXX:dir+'/bin/cc',CMAKE_CXX_COMPILER_LAUNCHER:'',CMAKE_C_COMPILER_LAUNCHER:'',
    PATH:dir+'/bin:'+process.env.PATH};
  function exec(cmd,args,extra={},expected=0){
    const child=spawnSync(cmd,args,{cwd:src,env:{...env,...extra},encoding:'utf8'});
    assert.equal(child.status,expected,child.error?.message||child.stderr+child.stdout);
    return expected?child.stderr:child.stdout.trim();
  }
  exec('git',['init','-q']);exec('git',['add','.']);
  exec('git',['-c','user.name=Test','-c','user.email=test@example.invalid','-c','commit.gpgSign=false','commit','-qm','fixture']);
  const commit=exec('git',['rev-parse','HEAD']);
  put(native+'/third_party/llvm/include/llvm/IR/Module.h');
  put(native+'/third_party/llvm/include/llvm/Config/llvm-config.h');
  put(selected,'stage1 shim');put(native+'/third_party/llvm/lib/libLLVM.so.23.1');
  put(native+'/third_party/llvm/lib/libcjcj-llvm-passes.a','passes');
  put(host+'/lib/'+tuple+'/host');put(host+'/runtime/lib/'+tuple+'/host');
  // Stand in for native tools: record which inputs the real stage scripts selected.
  put(dir+'/bin/cc','#!/bin/sh\nargs="$*"\nwhile [ "$1" != "-o" ]; do shift || exit 1; done\nprintf "%s" "$args" > "$2"\n',0o755);
  put(dir+'/bin/nm','#!/bin/sh\nprintf "0000000000000000 T CJCSetStoreCJStrength\\n0000000000000010 T CJCLLVMHasStoreCJStrength\\n"\n',0o755);
  put(dir+'/bin/llvm-nm','#!/bin/sh\nprintf "0000000000000000 T CJCSetStoreCJStrength\\n0000000000000010 T CJCLLVMHasStoreCJStrength\\n"\n',0o755);
  put(host+'/LICENSE');put(host+'/Open_Source_Software_Notice.docx');
  put(dir+'/std/lib/'+tuple+'/current');put(dir+'/std/runtime/lib/'+tuple+'/current');
  put(native+'/third_party/flatbuffers/bin/flatc','#!/bin/sh\nexit 0\n',0o755);
  return {dir,src,host,native,out,shim,selected,commit,exec};
}

test('stage1 compiles at -O2 only when the host cjc is cjcj',linux,async t=>{
  const {cjcIsSelfHosted}=await import('../../build/build-compiler.mjs');
  const {dir,src,host,native,exec}=compilerFixture(t);
  const cjc=host+'/bin/cjc',seen=dir+'/seen-args';
  put(host+'/tools/bin/cjpm','#!/bin/sh\n'+cjpmHelp+'set -eu\nprintf "%s\\n" "$@" > "$SEEN"\nmkdir -p "$3/release/bin"\necho stage1 > "$3/release/bin/cjc"\n',0o755);
  const original=fs.readFileSync(src+'/cjpm.toml','utf8');
  const help=(text,status=0)=>`#!/bin/sh\necho '${text}'\nexit ${status}\n`;
  for(const [name,script,selfHosted] of [
    ['missing',null,false],['upstream',help('--apc, --aggressive-parallel-compile'),false],
    ['broken',help('--apc-split-num <value>',1),false],['cjcj',help('--apc-split-num <value>'),true],
  ]){
    if(script)put(cjc,script,0o755);
    assert.equal(cjcIsSelfHosted(cjc,process.env),selfHosted,name);
    exec(process.execPath,['build/build-compiler.mjs','--stage','stage1','--host-sdk',host,'--native',native,'--out',dir+'/out-'+name],{SEEN:seen});
    const argv=fs.readFileSync(seen,'utf8').trim().split('\n');
    const options=argv[argv.indexOf('--override-compile-option')+1];
    assert.equal(argv.includes('--opt-level')?argv[argv.indexOf('--opt-level')+1]:'manifest',selfHosted?'manifest':'1',name);
    assert.match(options,/^--trimpath /,name);
    assert.doesNotMatch(options,/--fno-chir-devirtualization/,name);
    assert.doesNotMatch(options,/--apc/,name+' leaves partitioning to cjc');
    assert.equal(fs.readFileSync(src+'/cjpm.toml','utf8'),original,name);
  }
});

test('only a stage1 built by upstream cjc drops to -O1',async()=>{
  const {usesBootstrapO1}=await import('../../build/build-compiler.mjs');
  assert.equal(usesBootstrapO1('stage1'),true);
  assert.equal(usesBootstrapO1('stage1',{selfHostedHost:false}),true);
  assert.equal(usesBootstrapO1('stage1',{selfHostedHost:true}),false);
  for(const stage of ['stage2','stage3','installed'])for(const selfHostedHost of [false,true])
    assert.equal(usesBootstrapO1(stage,{selfHostedHost}),false,stage);
});

test('stage1 leaves a clean checkout for the stage2 shim build',linux,t=>{
  const {dir,src,host,native,out,shim,selected,commit,exec}=compilerFixture(t);
  const support=['cjselfhost_support.o','libcjselfhost_support.a','libcjselfhost_test.a'];
  for(const name of support)put(src+'/runtime_shim/'+name,'previous '+name);
  put(host+'/tools/bin/cjpm',`#!/bin/sh
${cjpmHelp}set -eu
test "$(cat runtime_shim/cjselfhost_llvmshim.o)" = 'stage1 shim'
test -f runtime_shim/stage1-libLLVM.so.23.1
case " $* " in *' --opt-level 1 '*) ;; *) exit 48;; esac
! grep -q -- '--apc' cjpm.toml || exit 49
test -s runtime_shim/cjc_llvm_backend.o
test -s runtime_shim/cjc_heap_defaults.o
test -s runtime_shim/cjc_mimalloc.o
grep -Fqx 'INPUT(cjselfhost_llvmshim.o cjc_llvm_backend.o -lstdc++)' runtime_shim/libcjselfhost_test.a
ar t runtime_shim/libcjselfhost_support.a | grep -Fx cjselfhost_support.o
ar t runtime_shim/libcjselfhost_support.a | grep -Fx cjc_runtime_config.o
grep -q -- '-DCJCJ_LEGACY_HOST_RUNTIME' runtime_shim/cjc_heap_defaults.o
grep -q -- '-DCJCJ_COMMIT=' runtime_shim/cjc_runtime_config.o
echo changed > cjpm.lock
[ "$FAIL_CJPM" = no ] || exit 42
mkdir -p "$3/release/bin"
echo stage1 > "$3/release/bin/cjc"
`,0o755);
  put(src+'/runtime_shim/cjc_llvm_backend.o','existing backend');
  put(src+'/'+shim,'existing shim');put(src+'/runtime_shim/cjc_runtime_config.o','existing config');
  const args=['build/build-compiler.mjs','--stage','stage1','--host-sdk',host,'--native',native,'--out',out];
  for(const fail of [true,false]){
    const result=exec(process.execPath,args,{FAIL_CJPM:fail?'yes':'no'},fail?1:0);
    if(fail)assert.match(result,/cjpm build .* exited 42/);
    assert.equal(fs.readFileSync(src+'/'+shim,'utf8'),'existing shim');
    assert.equal(fs.readFileSync(src+'/runtime_shim/cjc_llvm_backend.o','utf8'),'existing backend');
    assert.equal(fs.readFileSync(src+'/runtime_shim/cjc_runtime_config.o','utf8'),'existing config');
    for(const name of support)assert.equal(fs.readFileSync(src+'/runtime_shim/'+name,'utf8'),'previous '+name);
    assert.ok(!fs.existsSync(src+'/runtime_shim/cjc_heap_defaults.o'));
    assert.ok(!fs.existsSync(src+'/runtime_shim/cjc_mimalloc.o'));
    assert.deepEqual(fs.readdirSync(src+'/runtime_shim').filter(f=>f.startsWith('stage1-')),[]);
    assert.equal(exec('git',['status','--porcelain']),'');
  }
  assert.ok(!fs.existsSync(src+'/target'),'stage1 wrote into checkout/target');
  assert.equal(fs.readFileSync(out+'.target/release/bin/cjc','utf8').trim(),'stage1');
  // Build stage2 with a version that differs from the tracked source.
  for(const name of support)fs.unlinkSync(src+'/runtime_shim/'+name);
  put(selected,'stage2 shim');
  put(host+'/tools/bin/cjpm',`#!/bin/sh
${cjpmHelp}set -eu
! grep -F '9.8.7' packages/basic/src/Version.cj
test -z "\${CJCJ_CANGJIE_VERSION:-}"
mkdir -p "$3/release/bin"
echo stage2 > "$3/release/bin/cjc"
`,0o755);
  exec(process.execPath,['build/build-compiler.mjs','--stage','stage2','--sdk',out,'--native',native,
    '--std',dir+'/std','--host-sdk',host,'--version','9.8.7','--out',dir+'/stage2']);
  assert.equal(exec('git',['status','--porcelain']),'');
  assert.equal(fs.readFileSync(src+'/'+shim,'utf8'),'stage2 shim');
  const config=fs.readFileSync(src+'/runtime_shim/cjc_runtime_config.o','utf8');
  assert.match(config,new RegExp('-DCJCJ_COMMIT="'+commit+'"'));
  assert.ok(!config.includes('-DCJCJ_LEGACY_HOST_RUNTIME'));
  const heap=fs.readFileSync(src+'/runtime_shim/cjc_heap_defaults.o','utf8');
  assert.ok(heap.includes(src+'/runtime_shim/cjc_heap_defaults.c'));
  assert.ok(!heap.includes('-DCJCJ_LEGACY_HOST_RUNTIME'));
  assert.ok(fs.readFileSync(src+'/runtime_shim/cjc_mimalloc.o','utf8').includes(src+'/runtime_shim/cjc_mimalloc.c'));
});

const cmcDefaults={cjRegionSize:'2048KB',cjExemptionThreshold:'1.0',cjGarbageThreshold:'0.1'};
test('stage2 resolves each CMC setting independently',()=>{
  const input={cjRegionSize:' 1024KB ',cjExemptionThreshold:' \t',PATH:'/bin'};
  assert.deepEqual(cjpmBuildEnvironment('stage2',input),{...cmcDefaults,cjRegionSize:'1024KB',PATH:'/bin'});
});

test('other compiler stages preserve the caller CMC environment',()=>{
  for(const stage of ['stage1','stage3','installed']){
    for(const env of [{},{cjRegionSize:'512KB',cjGarbageThreshold:'0.4'}])
      assert.deepEqual(cjpmBuildEnvironment(stage,{...env}),env,stage);
  }
});

test('build-compiler CLI passes CMC settings to cjpm build',linux,async t=>{
  const {dir,host,native,out,exec}=compilerFixture(t);
  const keys=Object.keys(cmcDefaults);
  const unset=Object.fromEntries(keys.map(k=>[k,undefined]));
  put(host+'/tools/bin/cjpm',`#!${process.execPath}
const fs=require('node:fs'),[cmd,flag,target]=process.argv.slice(2);
if(flag==='--help'){console.log('--opt-level --override-compile-option --override-link-option');process.exit(0);}
if(cmd!=='build'||flag!=='--target-dir')process.exit(1);
fs.mkdirSync(target+'/release/bin',{recursive:true});
fs.writeFileSync(target+'/release/bin/cjc','fixture');
fs.writeFileSync(target+'/cmc.json',JSON.stringify(Object.fromEntries(${JSON.stringify(keys)}.map(k=>[k,process.env[k]]))));
`,0o755);
  const overrides={cjRegionSize:'1024KB',cjExemptionThreshold:'0.9',cjGarbageThreshold:'0.2'};
  for(const [stage,label,input,expected] of [
    ['stage1','unset',{},{}],
    ['stage2','unset',{},cmcDefaults],
    ['stage2','explicit',Object.fromEntries(Object.entries(overrides).map(([k,v])=>[k,' '+v+' '])),overrides],
    ['stage2','blank',{cjRegionSize:' \t',cjExemptionThreshold:'',cjGarbageThreshold:'  '},cmcDefaults],
    ['stage3','unset',{},{}],
    ['installed','unset',{},{}],
  ]){
    await t.test(stage+' '+label,()=>{
      const dest=stage==='stage1'?out:dir+'/'+stage+'-'+label;
      exec(process.execPath,['build/build-compiler.mjs','--stage',stage,'--host-sdk',host,'--native',native,
        '--sdk',stage==='stage1'?host:out,'--std',dir+'/std','--out',dest],{...unset,...input});
      assert.deepEqual(JSON.parse(fs.readFileSync(dest+'.target/cmc.json','utf8')),expected);
    });
  }
});

test('compiler stages build and ship the backend with the selected native LLVM headers',linux,t=>{
  const {dir,src,host,native,out,exec}=compilerFixture(t);
  put(host+'/tools/bin/cjpm',`#!/bin/sh
${cjpmHelp}set -eu
grep -Fq -- "-I$CJCJ_LLVM_INCLUDE_DIR" runtime_shim/cjc_llvm_backend.o
grep -Fq -- 'cjc_llvm_backend.cpp' runtime_shim/cjc_llvm_backend.o
mkdir -p "$3/release/bin"
echo built > "$3/release/bin/cjc"
`,0o755);
  exec(process.execPath,['build/build-compiler.mjs','--stage','stage1','--host-sdk',host,'--native',native,'--out',out]);
  let parent=out;
  for(const stage of ['stage2','stage3','installed']){
    const dest=dir+'/'+stage;
    exec(process.execPath,['build/build-compiler.mjs','--stage',stage,'--sdk',parent,'--native',native,
      '--host-sdk',host,'--std',dir+'/std','--out',dest]);
    const object='runtime_shim/cjc_llvm_backend.o';
    const args=fs.readFileSync(dest+'/share/cjcj/'+object,'utf8');
    assert.equal(args,fs.readFileSync(src+'/'+object,'utf8'));
    assert.deepEqual(
      fs.readFileSync(dest+'/share/cjcj/runtime_shim/libcjselfhost_support.a'),
      fs.readFileSync(src+'/runtime_shim/libcjselfhost_support.a'),
    );
    assert.ok(args.includes('-I'+(stage==='installed'?parent:native)+'/third_party/llvm/include'));
    assert.ok(args.includes('-c '+src+'/runtime_shim/cjc_llvm_backend.cpp'));
    assert.doesNotMatch(args,/flatbuffers|schema/i);
    parent=dest;
  }
});

test('compiler stages launch C and C++ shim compiles independently',linux,t=>{
  const {dir,host,native,out,exec}=compilerFixture(t);
  put(host+'/tools/bin/cjpm',`#!/bin/sh
${cjpmHelp}set -eu
mkdir -p "$3/release/bin"
echo built > "$3/release/bin/cjc"
`,0o755);
  for(const lang of ['C','CXX']){
    put(dir+'/cache '+lang,`#!/bin/sh
printf '%s\\n' "$*" >> "${dir}/${lang}.log"
exec "$@"
`,0o755);
  }
  let parent=host;
  for(const [stage,launchers] of [['stage1',true],['stage2',true],['installed',false]]){
    const dest=stage==='stage1'?out:dir+'/'+stage;
    exec(process.execPath,['build/build-compiler.mjs','--stage',stage,'--host-sdk',host,'--native',native,
      '--sdk',parent,'--std',dir+'/std','--out',dest],launchers?{
        CMAKE_C_COMPILER_LAUNCHER:dir+'/cache C',CMAKE_CXX_COMPILER_LAUNCHER:dir+'/cache CXX',
      }:noLaunchers);
    for(const [lang,source] of [['C','cjc_runtime_config.c'],['CXX','cjc_llvm_backend.cpp']]){
      const log=dir+'/'+lang+'.log';
      if(launchers){
        const commands=fs.readFileSync(log,'utf8').trim().split('\n');
        assert.ok(commands.every(command=>command.startsWith(dir+'/bin/cc ')),stage+' '+lang);
        assert.ok(commands.some(command=>command.includes(source)),stage+' '+lang);
        fs.unlinkSync(log);
      }else{
        assert.equal(fs.existsSync(log),false);
      }
    }
    parent=dest;
  }
});

test('stage 2, stage 3 and the relocated package exclude bootstrap tools',linux,t=>{
  const dir=fixture(t),host=dir+'/H',native=dir+'/N',src=dir+'/source';
  let parent=dir+'/bootstrap';
  const sentinel='tools/bin/LSPServer',git=spawnSync('git',['rev-parse','--absolute-git-dir'],{cwd:repo,encoding:'utf8'});
  assert.equal(git.status,0);
  put(host+'/'+sentinel,'official only');put(parent+'/'+sentinel,'official only');
  put(host+'/LICENSE','host license');put(host+'/Open_Source_Software_Notice.docx','notice');
  put(host+'/tools/bin/cjpm',`#!/bin/sh
${cjpmHelp}set -eu
test "$cjHeapSize" = "$EXPECTED_HEAP" || exit 44
test "$4" = -j && test "$5" = "$EXPECTED_JOBS" && test "$CANGJIE_BUILD_JOBS" = "$EXPECTED_JOBS" || exit 45
if [ "$EXPECTED_HEAP" = 6144MB ]; then
  test "$cjRegionSize/$cjExemptionThreshold/$cjGarbageThreshold" = 2048KB/1.0/0.1 || exit 46
fi
grep -F 'compile-option = "-O2' cjpm.toml >/dev/null || exit 47
! grep -q -- --apc cjpm.toml || exit 48
mkdir -p "$3/release/bin"
cat "$CANGJIE_HOME/modules/${tuple}/current" > "$3/release/bin/cjc"
`,0o755);
  const debuggerLib='/runtime/lib/'+tuple+'/libboundscheck.so';
  put(native+debuggerLib,'native cjdb');
  const attributeHeader='/include/cangjie/CHIR/IR/AttributeInfo.h';
  put(native+attributeHeader,'enum class Attribute { NATIVE };\nclass AttributeInfo {};\n');
  put(native+'/tools/bin/native-only','native');put(native+'/third_party/llvm/lib/libLLVM.so.23.1','N LLVM');
  put(native+'/third_party/llvm/bin/lldb');put(native+'/third_party/flatbuffers/bin/flatc','#!/bin/sh\nexit 0\n',0o755);
  put(src+'/cjpm.toml','[workspace]\ncompile-option = "-O2"\n');put(src+'/packages/cjc/cjpm.toml','[package]\n');
  put(src+'/runtime_shim/build_shim.mjs',`import fs from 'node:fs'; for(const n of ['cjselfhost_llvmshim','cjc_llvm_backend','cjc_runtime_config','cjc_heap_defaults','cjc_mimalloc'])fs.writeFileSync('runtime_shim/'+n+'.o','fixture'); fs.writeFileSync('runtime_shim/libcjselfhost_support.a','support-archive');`);
  put(src+'/schema/StdxChirFormat.fbs');put(src+'/schema/chir-attributes.txt');put(src+'/packages/chir/src/Enums.cj','public func AttributeIndex(attr: Attribute): Int64 {\ncase Attribute.Debug => 0\n}\n');
  put(parent+'/bin/cjc','old compiler');
  put(parent+'/bin/cjc-frontend','old compiler');
  put(parent+'/tools/bin/chir-dis','old compiler');
  for(const stage of ['stage2','stage3']){
    const std=dir+'/'+stage+'-std',out=dir+'/'+stage;
    put(std+'/modules/'+tuple+'/current',stage);put(std+'/lib/'+tuple+'/current',stage);
    put(std+'/runtime/lib/'+tuple+'/current','R');
    cli('build-compiler',['--stage',stage,'--sdk',parent,'--std',std,'--native',native,'--host-sdk',host,'--source',src,'--out',out],
      {PATH:dir+'/bin:'+process.env.PATH,GIT_DIR:git.stdout.trim(),cjHeapSize:stage==='stage2'?'':'4GB',CJCJ_HEAP_SIZE:'',
        cjRegionSize:'',cjExemptionThreshold:'',cjGarbageThreshold:'',
        EXPECTED_JOBS:stage==='stage2'?'2':'4',EXPECTED_HEAP:stage==='stage2'?'6144MB':'4GB'},hardware(dir,16,4));
    assert.equal(fs.readFileSync(src+'/cjpm.toml','utf8'),'[workspace]\ncompile-option = "-O2"\n',stage+' must restore cjpm.toml');
    assert.equal(fs.existsSync(out+'/'+sentinel),false,stage+' retained H/tools/bin/LSPServer');
    assert.equal(fs.readFileSync(out+'/tools/bin/native-only','utf8'),'native');
    assert.equal(fs.readFileSync(out+debuggerLib,'utf8'),'native cjdb');
    assert.equal(fs.readFileSync(out+attributeHeader,'utf8'),fs.readFileSync(native+attributeHeader,'utf8'));
    for(const rel of ['schema/StdxChirFormat.fbs','schema/chir-attributes.txt'])
      assert.equal(fs.readFileSync(out+'/'+rel,'utf8'),fs.readFileSync(src+'/'+rel,'utf8'),rel);
    assert.equal(fs.readFileSync(out+'/LICENSE','utf8'),'host license');
    assert.equal(fs.readFileSync(out+'/bin/cjc','utf8'),stage);
    assert.equal(fs.readFileSync(out+'/share/cjcj/runtime_shim/libcjselfhost_support.a','utf8'),'support-archive');
    assert.equal(fs.readlinkSync(out+'/bin/cjc-frontend'),'cjc');
    assert.equal(fs.readlinkSync(out+'/tools/bin/chir-dis'),'../../bin/cjc');
    assert.equal(fs.readlinkSync(out+'/tools/bin/LSPMacroServer'),'../../bin/cjc');
    assert.equal(fs.existsSync(out+'/.compiler-exec'),false);
    assert.equal(fs.existsSync(out+'/libexec'),false);
    assert.equal(fs.existsSync(out+'/bin/cjc.entry'),false);
    parent=out;
  }
  put(parent+'/.host/'+sentinel,'private');put(parent+'/envsetup.sh','export FIXTURE=1');
  const cjc=Buffer.concat([elfHeader(2),fs.readFileSync(parent+'/bin/cjc')]);
  put(parent+'/bin/cjc',cjc);
  put(parent+'/runtime/lib/'+tuple+'/libcangjie-runtime.so',elfHeader());
  put(parent+'/lib/'+tuple+'/libclang_rt-builtins.a','!<arch>\n');
  put(parent+'/third_party/llvm/lib/libLLVM.so.23.1',elfHeader());
  cli('package-sdk',['--sdk',parent,'--platform','linux-x64','--version','1.0.0','--out',dir+'/dist'],{},fixtureNativeTools(dir));
  cli('setup',['unpack','--archive',dir+'/dist/cjcj-1.0.0-linux-x64.tar.gz','--dir',dir+'/fresh']);
  const sdk=dir+'/fresh/cangjie';
  assert.deepEqual(fs.readFileSync(sdk+'/bin/cjc'),cjc);
  assert.equal(fs.existsSync(sdk+'/'+sentinel),false);assert.equal(fs.existsSync(sdk+'/.host'),false);
  assert.equal(fs.existsSync(sdk+'/.compiler-exec'),false);assert.equal(fs.existsSync(sdk+'/libexec'),false);
  assert.equal(fs.readlinkSync(sdk+'/tools/bin/cjdb'),'../../third_party/llvm/bin/lldb');
  assert.equal(fs.readFileSync(sdk+'/tools/bin/native-only','utf8'),'native');
  assert.equal(fs.readFileSync(sdk+debuggerLib,'utf8'),'native cjdb');
});

test('JS-only SDK overlay ships wasm-ld and the threaded stdlib',linux,t=>{
  const dir=fixture(t),sdk=dir+'/sdk',cross=dir+'/cross',wasiTuple='wasm32_js_cjnative';
  for(const name of ['LICENSE','envsetup.sh','third_party/llvm/bin/lldb'])put(sdk+'/'+name);
  for(const name of ['bin/cjc','runtime/lib/'+tuple+'/libcangjie-runtime.so','third_party/llvm/lib/libLLVM.so.23.1'])
    put(sdk+'/'+name,elfHeader());
  put(sdk+'/lib/'+tuple+'/libclang_rt-builtins.a','!<arch>\n');
  const linker='#!/bin/sh\necho wasm-linker-fixture\n';
  put(sdk+'/third_party/llvm/bin/lld',linker,0o755);
  for(const name of ['modules/'+wasiTuple+'/std/std.core.cjo','lib/'+wasiTuple+'/std.a','runtime/lib/'+wasiTuple+'/rt.a','install-ON/lib/'+wasiTuple+'/std.a'])put(cross+'/'+name);
  cli('package-sdk',['--sdk',sdk,'--cross-dir',cross,'--platform','linux-x64','--version','1.0.0','--out',dir+'/dist'],{},fixtureNativeTools(dir));
  cli('setup',['unpack','--archive',dir+'/dist/cjcj-1.0.0-linux-x64.tar.gz','--dir',dir+'/fresh']);
  const run=spawnSync(dir+'/fresh/cangjie/third_party/llvm/bin/wasm-ld',[],{encoding:'utf8'});
  assert.equal(run.status,0,run.error?.message);
  assert.equal(run.stdout,'wasm-linker-fixture\n');
  assert.ok(fs.existsSync(dir+'/fresh/cangjie/install-ON/lib/'+wasiTuple+'/std.a'));
});

function stdlibFixture(t,tuple,suffix,withAst=false){
  const dir=fixture(t),src=dir+'/src',sdk=dir+'/sdk',rt=dir+'/R',out=dir+'/out';
  const lib='lib/'+tuple,run='runtime/'+lib,runtimeLib='libcangjie-runtime'+suffix;
  put(src+'/pcre2/header');put(rt+'/'+lib+'/rt.a');put(rt+'/'+run+'/'+runtimeLib,'validated R');
  for(const rel of [lib+'/libcangjie-ast-support.a','schema/StdAstFormat.fbs','include/flatbuffers/StdAstFormat_generated.h',
    'third_party/flatbuffers/bin/flatc'+(suffix==='.dll'?'.exe':'')])put(sdk+'/'+rel,'native');
  const files=['modules/'+tuple+'/std/std.core.cjo','modules/'+tuple+'/std/libstd.core.bc',lib+'/libcangjie-std-core.a',
    run+'/libcangjie-std-core'+suffix,'lib/libstdFFI'+suffix,lib+'/libcangjie-ast-support.a',
    'schema/old','include/old','third_party/flatbuffers/bin/old','third_party/python/old','third_party/flatbuffers/modules/current'];
  if(withAst)files.push('modules/'+tuple+'/std/std.ast.cjo');
  if(tuple.startsWith('linux_ohos_'))files.push('modules/'+tuple+'/std/std.interop.arkts.cjo',lib+'/libcangjie-std-interop.arkts.a');
  put(src+'/std/build.py',`import json, os, pathlib, sys
with open('calls.jsonl','a') as f: print(json.dumps(sys.argv[1:]),file=f)
if sys.argv[1]=='build': pathlib.Path('build.heap').write_text(os.environ.get('cjHeapSize', ''))
if sys.argv[1]=='install':
 for rel in ${JSON.stringify(files)}:
  f=pathlib.Path(sys.argv[-1])/rel; f.parent.mkdir(exist_ok=True,parents=True); f.write_text('std')
`);
  return {dir,src,sdk,rt,out,lib,run,runtimeLib};
}

for(const [platform,tuple,suffix,osName,arch] of [
  ['linux-x64','linux_x86_64_cjnative','.so','linux','x86_64'],
  ['windows-x64','windows_x86_64_cjnative','.dll','windows','x86_64'],
  ['darwin-arm64','darwin_aarch64_cjnative','.dylib','darwin','aarch64'],
]){
  test('stdlib preserves runtime bytes and native inputs: '+platform,linux,t=>{
    const {src,sdk,rt,out,lib,run,runtimeLib}=stdlibFixture(t,tuple,suffix);
    cli('build-stdlib',['--stage','bootstrap-stdlib-rebuild','--platform',platform,'--sources',src,'--runtime',rt,'--sdk',sdk,'--out',out],
      {cjHeapSize:' ',CJCJ_HEAP_SIZE:''},hardware(path.dirname(src),16,4));
    assert.equal(fs.readFileSync(src+'/std/build.heap','utf8'),'3072MB');
    const build=JSON.parse(fs.readFileSync(src+'/std/calls.jsonl','utf8').split('\n')[1]);
    assert.equal(build[build.indexOf('-t')+1],'relwithdebinfo');
    assert.equal(build[build.indexOf('--jobs')+1],'4');
    assert.ok(fs.existsSync(out+'.work/runtime-input/common/'+osName+'_relwithdebinfo_'+arch+'/'+lib+'/rt.a'));
    assert.equal(fs.readFileSync(out+'/'+run+'/'+runtimeLib,'utf8'),'validated R',platform+' std overwrote R');
    assert.equal(fs.readFileSync(out+'/third_party/flatbuffers/modules/current','utf8'),'std');
    for(const f of [lib+'/libcangjie-ast-support.a','schema/old','include/old','third_party/flatbuffers/bin/old','third_party/python/old'])
      assert.equal(fs.existsSync(out+'/'+f),false,f);
    for(const base of [lib,run])assert.equal(fs.existsSync(out+'/'+base+'/libboundscheck'+suffix),false);
  });

  test('final std uses release build type and runtime-input layout: '+platform,linux,t=>{
    const {src,sdk,rt,out,lib}=stdlibFixture(t,tuple,suffix);
    cli('build-stdlib',['--stage','final-stdlib','--platform',platform,'--sources',src,'--runtime',rt,'--sdk',sdk,'--out',out],
      noHeap,hardware(path.dirname(src),16,4));
    const build=JSON.parse(fs.readFileSync(src+'/std/calls.jsonl','utf8').split('\n')[1]);
    assert.equal(build[build.indexOf('-t')+1],'release',platform);
    assert.ok(fs.existsSync(out+'.work/runtime-input/common/'+osName+'_release_'+arch+'/'+lib+'/rt.a'),platform+' release runtime-input');
    assert.equal(fs.existsSync(out+'.work/runtime-input/common/'+osName+'_relwithdebinfo_'+arch),false,platform+' stale relwithdebinfo runtime-input');
  });
}

test('bootstrap and final std pass the host budget to build.py',linux,t=>{
  for(const stage of ['bootstrap-stdlib','final-stdlib']){
    const expectedType=stage==='final-stdlib'?'release':'relwithdebinfo';
    for(const [gib,cpus,jobs,heap] of [[7,3,'2','2688MB'],[16,4,'4','3072MB'],[128,32,'32','3072MB']]){
      const {dir,src,sdk,rt,out}=stdlibFixture(t,tuple,'.so');
      cli('build-stdlib',['--stage',stage,'--sources',src,'--runtime',rt,'--sdk',sdk,'--out',out],noHeap,hardware(dir,gib,cpus));
      const build=JSON.parse(fs.readFileSync(src+'/std/calls.jsonl','utf8').split('\n')[1]);
      assert.equal(build[build.indexOf('-t')+1],expectedType,stage);
      assert.equal(build[build.indexOf('--jobs')+1],jobs,stage);
      assert.ok(fs.existsSync(out+'.work/runtime-input/common/linux_'+expectedType+'_x86_64/lib/'+tuple+'/rt.a'),stage);
      assert.equal(fs.readFileSync(src+'/std/build.heap','utf8'),heap,stage);
    }
  }
});

for(const kind of ['compiler','declaration','missing']){
  test('final std --include: '+kind+' header',linux,t=>{
    const {dir,src,sdk,rt,out}=stdlibFixture(t,tuple,'.so',true);
    const include=dir+'/include',header=include+'/cangjie/CHIR/IR/AttributeInfo.h';
    if(kind==='compiler')put(header,'namespace Cangjie::CHIR { class AttributeInfo {}; }');
    if(kind==='declaration')put(header,'class AttributeInfo;');
    const child=spawnSync(process.execPath,[path.join(repo,'build/build-stdlib.mjs'),'--stage','final-stdlib',
      '--platform','linux-x64','--sources',src,'--sdk',sdk,'--runtime',rt,'--include','include','--out',out],
      {cwd:dir,encoding:'utf8'});
    const log=src+'/std/calls.jsonl';
    if(kind==='compiler'){
      assert.equal(child.status,0,child.error?.message||child.stderr);
      const calls=fs.readFileSync(log,'utf8').trim().split('\n').map(JSON.parse);
      assert.deepEqual(calls.map(args=>args[0]),['clean','build','install']);
      assert.ok(calls[1].includes('--include='+include));
      assert.equal(fs.readFileSync(out+'/modules/'+tuple+'/std/std.ast.cjo','utf8'),'std');
    }else{
      assert.equal(fs.existsSync(log),false,'invalid header reached build.py');
      assert.equal(child.status,1,child.error?.message||child.stderr);
      assert.ok(child.stderr.includes(header),child.stderr);
      assert.match(child.stderr,kind==='declaration'?/defining class AttributeInfo/:/ENOENT/);
    }
  });
}

test('macOS installs Python dependencies from the formula union before the requested packages',{skip:process.platform==='win32'},t=>{
  const dir=fixture(t),log=dir+'/brew.log';
  put(dir+'/arch','#!/bin/sh\nexit 0\n',0o755);
  put(dir+'/brew',`#!${process.execPath}
const fs=require('node:fs'),args=process.argv.slice(2);
fs.appendFileSync(process.env.BREW_LOG,JSON.stringify(args)+'\\n');
if(args[0]==='deps' && args.includes('--union'))console.log('mpdecimal python@3.12');
// Stop after both installs, before the unrelated CMake download.
if(args[0]==='--prefix')process.exit(42);
`,0o755);
  put(dir+'/mac.mjs', "Object.defineProperty(process,'platform',{value:'darwin'});");
  const child=spawnSync(process.execPath,['--import',dir+'/mac.mjs',path.join(repo,'build/setup.mjs'),'deps','--platform','darwin-x64','--mode','prepare'],
    {env:{...process.env,PATH:dir,BREW_LOG:log},encoding:'utf8'});
  assert.equal(child.status,1,child.error?.message||child.stderr);
  assert.match(child.stderr,/brew --prefix python@3\.11 exited 42/);
  const calls=fs.readFileSync(log,'utf8').trim().split('\n').map(line=>JSON.parse(line));
  const pkgs=calls[2].slice(1);
  assert.ok(pkgs.length>1 && pkgs.includes('llvm@16'));
  assert.deepEqual(calls,[
    ['deps','--formula','--union',...pkgs],
    ['install','--skip-link','python@3.11','python@3.12'],
    ['install',...pkgs],
    ['--prefix','python@3.11'],
  ]);
});

test('Linux overlay contains physical files in just three target directories',linux,t=>{
  const dir=fixture(t),sdk=dir+'/host';
  put(sdk+'/tools/unrelated');put(sdk+'/runtime/lib/'+tuple+'/bounds','R');put(sdk+'/modules/'+tuple+'/std/core','std');
  fs.mkdirSync(sdk+'/lib/'+tuple,{recursive:true});fs.symlinkSync('../../runtime/lib/'+tuple+'/bounds',sdk+'/lib/'+tuple+'/bounds');
  cli('setup',['pack','--linux-overlay','--archive',dir+'/cross.tar','--dir',sdk]);
  cli('setup',['unpack','--archive',dir+'/cross.tar','--dir',dir+'/overlay']);
  const overlay=dir+'/overlay';
  assert.deepEqual(fs.readdirSync(overlay).sort(),['lib','modules','runtime']);
  assert.ok(fs.lstatSync(overlay+'/lib/'+tuple+'/bounds').isFile());assert.equal(fs.readFileSync(overlay+'/lib/'+tuple+'/bounds','utf8'),'R');
});

test('default compiler heap stays below runner RAM and within runtime limits',()=>{
  for(const [platform,gib,mb] of [
    ['darwin-arm64',7,5376], ['darwin-x64',14,10752], ['linux-x64',15.6,11980],
    ['windows-x64',16,12288], ['linux-aarch64',64,49152], ['linux-x64',24,19660],
  ]){
    const bytes=Math.floor(gib*1024**3);
    const heap=compilerHeap({},bytes);
    assert.deepEqual(heap,{cjHeapSize:`${mb}MB`},platform);
    assert.ok(parseInt(heap.cjHeapSize,10)*1024**2<bytes,platform);
  }
  const GiB=1024**3;
  assert.equal(compilerHeap({},4*1024**2).cjHeapSize,'4MB');
  assert.equal(compilerHeap({},20*GiB).cjHeapSize,'15360MB');
  assert.equal(compilerHeap({},20*GiB+1).cjHeapSize,'16384MB');
  for(const [gib,mb] of [[7,6737],[15.6,15015],[16,15360],[128,15360]])
    assert.equal(compilerHeap({},Math.floor(gib*GiB),true).cjHeapSize,mb+'MB');
});

test('SDK environments resolve overrides and replace blank runtime heap settings',()=>{
  const p=sdkPlatform('linux-x64');
  for(const blank of ['', '  ']){
    const env=cleanSdkEnvironment('/sdk',p.key,{cjHeapSize:blank,CJCJ_HEAP_SIZE:''});
    assert.equal(env.cjHeapSize,compilerHeap({}).cjHeapSize);
  }
  for(const platform of ['linux-x64','linux-aarch64','darwin-arm64','darwin-x64','windows-x64']){
    assert.equal(cleanSdkEnvironment('/sdk',platform,{cjHeapSize:'',CJCJ_HEAP_SIZE:' 5GB '}).cjHeapSize,'5GB');
    assert.equal(cleanSdkEnvironment('/sdk',platform,{cjHeapSize:' 4GB ',CJCJ_HEAP_SIZE:'5GB'}).cjHeapSize,'4GB');
  }
});

function stdxStage(t,kind='compiler',env={},platform='linux-x64'){
  const dir=fixture(t),src=dir+'/src',sdk=dir+'/sdk',host=dir+'/bootstrap',include=dir+'/native/include';
  const rel='/cangjie/CHIR/IR/AttributeInfo.h',sdkHeader='class AttributeInfo {}; // SDK\n';
  put(sdk+'/include'+rel,sdkHeader);
  if(kind==='compiler')put(include+rel,'class AttributeInfo {};');
  if(kind==='declaration')put(include+rel,'/* class AttributeInfo {} */\nclass AttributeInfo;');
  for(const home of [sdk,host])put(home+'/bin/cjc','',0o755);
  put(src+'/stdx/build.py',`import json, os, shutil, sys
with open('calls.jsonl','a') as f:
 print(json.dumps(dict(args=sys.argv[1:], home=os.environ['STDX_HOST_CANGJIE_HOME'], cjc=shutil.which('cjc'), heap=os.environ['cjHeapSize'],
    launchers={key: os.environ[key] for key in ${JSON.stringify(launcherNames)} if key in os.environ})),file=f)
`);
  const args=['--platform',platform,'--sdk',sdk,'--host-sdk',host,'--sources',src,'--only','stdx'];
  if(kind!=='omitted')args.push('--include','native/include');
  const child=spawnSync(process.execPath,[path.join(repo,'build/build-extras.mjs'),...args],{cwd:dir,env:{...process.env,...env},encoding:'utf8'});
  const log=src+'/stdx/calls.jsonl',calls=fs.existsSync(log)?fs.readFileSync(log,'utf8').trimEnd().split('\n').map(JSON.parse):[];
  return {sdk,include,sdkHeader,rel,child,calls};
}

test('native Darwin stdx passes --target-toolchain /usr/bin while Linux does not',linux,t=>{
  const mac=stdxStage(t,'compiler',{CJCJ_NATIVE_OPENSSL_LIB:'/opt/openssl/lib'},'darwin-arm64');
  assert.equal(mac.child.status,0,mac.child.stderr);
  const macBuild=mac.calls.find(c=>c.args[0]==='build').args;
  const macIdx=macBuild.indexOf('--target-toolchain');
  assert.ok(macIdx>=0,'expected --target-toolchain for darwin-arm64: '+JSON.stringify(macBuild));
  assert.equal(macBuild[macIdx+1],'/usr/bin');

  const lin=stdxStage(t,'compiler',{},'linux-x64');
  assert.equal(lin.child.status,0,lin.child.stderr);
  const linBuild=lin.calls.find(c=>c.args[0]==='build').args;
  assert.equal(linBuild.indexOf('--target-toolchain'),-1,'unexpected --target-toolchain for linux-x64: '+JSON.stringify(linBuild));
});

test('stdx macro host matches the cjc selected on PATH',linux,t=>{
  const {sdk,child,calls}=stdxStage(t);
  assert.equal(child.status,0,child.stderr);
  const build=calls.find(c=>c.args[0]==='build');
  assert.equal(build.cjc,sdk+'/bin/cjc');
  assert.equal(build.home,sdk);
});

test('extras passes both CMake launchers to stdx build.py when configured',linux,t=>{
  for(const env of [mockLaunchers,noLaunchers]){
    const {child,calls}=stdxStage(t,'compiler',env);
    assert.equal(child.status,0,child.stderr);
    assert.deepEqual(calls.find(c=>c.args[0]==='build').launchers,env===mockLaunchers?mockLaunchers:{});
  }
});

test('stdx build receives the native include and preserves the SDK header',linux,t=>{
  const {sdk,include,sdkHeader,rel,child,calls}=stdxStage(t);
  assert.equal(child.status,0,child.stderr);
  assert.deepEqual(calls.map(c=>c.args[0]),['clean','build','install']);
  assert.deepEqual(calls[1].args.filter(arg=>arg.startsWith('--include=')),['--include='+include]);
  assert.equal(fs.readFileSync(sdk+'/include'+rel,'utf8'),sdkHeader);
});

test('stdx rejects unusable compiler headers before clean',linux,t=>{
  for(const kind of ['omitted','missing','declaration']){
    const {child,calls,include,rel}=stdxStage(t,kind);
    assert.deepEqual(calls,[],kind+' reached build.py');
    assert.equal(child.status,1,child.stderr);
    assert.match(child.stderr,kind==='omitted'?/--include requires a compiler include directory/:kind==='missing'?/ENOENT/:/defining class AttributeInfo/);
    if(kind!=='omitted')assert.ok(child.stderr.includes(include+rel),child.stderr);
  }
});

function stdxBuildHeap(t,env){
  const {child,calls}=stdxStage(t,'compiler',env);
  assert.equal(child.status,0,child.stderr);
  return calls.find(c=>c.args[0]==='build').heap;
}

test('extras passes the repository heap override to the stdx build',linux,t=>{
  assert.equal(stdxBuildHeap(t,{cjHeapSize:'',CJCJ_HEAP_SIZE:'5GB'}),'5GB');
});

test('whitespace-only cjHeapSize preserves the trimmed repository override in stdx',linux,t=>{
  assert.equal(stdxBuildHeap(t,{cjHeapSize:'  ',CJCJ_HEAP_SIZE:' 5GB '}),'5GB');
});

// Drive the tools-only CLI and record its child commands for each LSP host.
// Stand in for git, npm and tools/build.mjs; the stage copies real fixture outputs.
for(const platform of ['linux-x64','windows-x64'])for(const passes of [true,false]){
  test(passes?'frontend tools link the backend with its LLVM passes and LSP selects the stdx JSON layout for '+platform:
    'frontend tools fail before any build without the LLVM passes archive for '+platform,linux,t=>{
    const dir=fixture(t),src=dir+'/src',sdk=dir+'/sdk',host=dir+'/bootstrap',p=sdkPlatform(platform);
    const windows=p.os==='win32',tools=src+'/tools',log=dir+'/tools.jsonl',preload=dir+'/children.mjs';
    put(tools+'/packages/hle/src/dtsparser/package.json','{}');put(dir+'/cjbind');put(dir+'/lombok.jar');
    const archive='codegen@cjcj/libcodegen@cjcj.a',backend=sdk+'/share/cjcj/runtime_shim/cjc_llvm_backend.o';
    const emptyArchive='!<arch>\n';
    put(sdk+'/share/cjcj/cjo/'+archive,emptyArchive);put(backend,'backend');
    put(dir+'/foundation-import.o','import record');
    if(passes){
      const lib=sdk+'/third_party/llvm/lib/libcjcj-llvm-passes.a';
      put(dir+'/passes-marker.o','cangjie passes');fs.mkdirSync(path.dirname(lib),{recursive:true});
      assert.equal(spawnSync('ar',['rcs',lib,dir+'/passes-marker.o']).status,0);
    }
    put(preload,`import fs from 'node:fs';
import cp from 'node:child_process';
const spawn=cp.spawnSync;
cp.spawnSync=(cmd,args,options)=>{
  if(cmd.endsWith('/gendef.exe')){
    if(args[0]!=='-'||args[1]!==${JSON.stringify(sdk+'/third_party/llvm/bin/libLLVM-Foundation-23.1.dll')})throw Error('wrong DLL');
    return {status:0,stdout:'EXPORTS'};
  }
  if(cmd.endsWith('/llvm-dlltool.exe'))return spawn('ar',['rcs',args.at(-1),${JSON.stringify(dir+'/foundation-import.o')}]);
  if(cmd===${JSON.stringify(sdk+'/third_party/llvm/bin/llvm-ar'+p.exe)}){
    if(args[0]==='qLs'){
      const tmp=fs.mkdtempSync(${JSON.stringify(dir+'/ar-')});
      const x=spawn('ar',['x',args[2]],{cwd:tmp});
      if(x.status!==0)return x;
      const members=fs.readdirSync(tmp).map(name=>tmp+'/'+name);
      const r=spawn('ar',['rs',args[1],...members]);
      fs.rmSync(tmp,{recursive:true,force:true});
      return r;
    }
    return spawn('ar',args);
  }
  if(cmd==='git')return {status:0,stdout:'fixture-ref'};
  if(cmd==='npm'||args[0].endsWith('/npm-cli.js'))return {status:0};
  if(cmd!==process.execPath||args[0]!==${JSON.stringify(tools)}+'/build.mjs')throw Error('unexpected command: '+cmd+' '+args);
  const tool=args[args.indexOf('--tool')+1];
  const launchers=Object.fromEntries(${JSON.stringify(launcherNames)}.map(key=>[key,options.env[key]]));
  const llvmBin=options.env.CJCJ_NATIVE_LLVM_BIN;
  if(args[1]==='build')fs.appendFileSync(${JSON.stringify(log)},JSON.stringify({tool,args,launchers,llvmBin})+'\\n');
  if(args[1]==='install'){
    const bin=args[args.indexOf('--prefix')+1]+'/bin';
    fs.mkdirSync(bin,{recursive:true});fs.writeFileSync(bin+'/'+(tool==='lsp'?'cangjie-lsp':tool)+${JSON.stringify(p.exe)},'');
  }
  return {status:0};
};`);
    const args=['--platform',platform,'--only','tools','--sdk',sdk,'--host-sdk',host,'--sources',src,
      '--lombok',dir+'/lombok.jar','--cjbind',dir+'/cjbind'];
    const env={...mockLaunchers,JAVA_HOME:dir+'/jdk',CJCJ_WINDOWS_TOOLCHAIN:dir+'/mingw'};
    if(!passes){
      const child=spawnSync(process.execPath,['--import',preload,repo+'/build/build-extras.mjs',...args],
        {cwd:repo,encoding:'utf8',env:{...process.env,...env}});
      assert.equal(child.status,1,child.stderr);
      assert.match(child.stderr,/ENOENT.*libcjcj-llvm-passes\.a/);
      assert.equal(fs.existsSync(log),false,'no tool build may start');
      return;
    }
    function buildTools(llvmBin){
      put(log);
      cli('build-extras',args,{...env,CJCJ_NATIVE_LLVM_BIN:llvmBin},['--import',preload]);
      return fs.readFileSync(log,'utf8').trimEnd().split('\n').map(JSON.parse);
    }
    const calls=buildTools();
    for(const {tool,llvmBin} of calls)assert.equal(llvmBin,windows?dir+'/mingw/bin':undefined,tool);
    if(windows)for(const {tool,llvmBin} of buildTools(dir+'/custom/bin'))assert.equal(llvmBin,dir+'/custom/bin',tool);
    for(const {tool,launchers} of calls)assert.deepEqual(launchers,mockLaunchers,tool);
    function option(tool,key){
      const {args}=calls.find(c=>c.tool===tool),i=args.indexOf(key);
      assert.notEqual(i,-1,tool+' '+key);return args[i+1];
    }
    assert.equal(option('lsp','--json-build'),windows?sdk+'/stdx':src+'/stdx/build_temp/build');
    for(const [tool,flag] of [['cjcompat','--compiler-libs'],['lsp','--frontend-packages'],
      ['cjhead','--frontend-dir'],['cjlint','--frontend-artifacts']]){
      const member=spawnSync('ar',['p',option(tool,flag)+'/'+archive,'cjc_llvm_backend.o'],{encoding:'utf8'});
      assert.equal(member.status,0,member.stderr);assert.equal(member.stdout,'backend',tool);
      const pass=spawnSync('ar',['p',option(tool,flag)+'/'+archive,'passes-marker.o'],{encoding:'utf8'});
      assert.equal(pass.status,0,pass.stderr);assert.equal(pass.stdout,'cangjie passes',tool);
      const members=spawnSync('ar',['t',option(tool,flag)+'/'+archive],{encoding:'utf8'});
      assert.equal(members.stdout.includes('foundation-import.o'),windows,tool);
      const shimFlag=['cjcompat','cjhead'].includes(tool)?'--shim':'--llvm-shim';
      assert.equal(option(tool,shimFlag),sdk+'/share/cjcj/runtime_shim/cjselfhost_llvmshim.o');
    }
    assert.equal(fs.readFileSync(sdk+'/share/cjcj/cjo/'+archive,'utf8'),emptyArchive);
    assert.equal(option('lsp','--cjpm'),sdk+'/tools/bin/cjpm'+p.exe);
    for(const tool of ['cjfmt','cjlint'])assert.equal(option(tool,'--cjpm-sdk'),sdk);
    assert.equal(fs.existsSync(sdk+'/.target-tools'),false);
    assert.equal(fs.existsSync(sdk+'/tools/bin/LSPServer'+p.exe),true);
    assert.equal(fs.existsSync(sdk+'/tools/bin/cjlint'+p.exe),true);
  });
}

test('Linux full and prepare dependencies install patchelf and binutils for SDK tool DT_RPATH',linux,t=>{
  const dir=fixture(t),log=dir+'/sudo.jsonl';
  put(dir+'/sudo',`#!${process.execPath}
require('node:fs').appendFileSync(${JSON.stringify(log)},JSON.stringify(process.argv.slice(2))+'\\n');
`,0o755);
  for(const mode of ['full','prepare']){
    put(log);
    cli('setup',['deps','--platform','linux-x64','--mode',mode],{PATH:dir});
    const calls=fs.readFileSync(log,'utf8').trimEnd().split('\n').map(JSON.parse);
    const install=calls.find(args=>args.includes('apt-get')&&args.includes('install'));
    assert.ok(install?.includes('cmake'),mode+' apt-get install');
    assert.equal(install.includes('patchelf'),true,mode+' patchelf');
    assert.equal(install.includes('binutils'),true,mode+' binutils');
  }
});

test('Windows runtime load probes preserve a Path-only host environment',linux,t=>{
  const dir=fixture(t),bin=dir+'/tools',rt=runtimeFixture(dir,'windows-x64');
  put(rt.sdk+'/bin/cjc.exe','',0o755);put(bin+'/python.exe','',0o755);
  const original=bin+':/usr/bin:/bin';
  const info=['  Machine: IMAGE_FILE_MACHINE_AMD64','  Magic: 0x20B',peExports,'Import {','  Name: KERNEL32.dll','}'].join('\n');
  const {child,calls}=darwinStage(dir,'build-runtime',rt.args,rt.respond+`
    if (cmd.endsWith('llvm-readobj.exe')) return {status:0,stdout:${JSON.stringify(info)}};
    if (cmd.endsWith('python.exe') && Object.keys(env).filter(key=>key.toUpperCase()==='PATH').length!==1)
      throw Error('duplicate Windows PATH');
  `,{PATH:undefined,Path:original,CJCJ_NATIVE_LLVM_BIN:bin},[],'x64','win32');
  assert.equal(child.status,0,child.stderr);
  const probe=calls.at(-1);
  assert.equal(probe.cmd,bin+'/python.exe');
  assert.equal(probe.args.at(-1),'CJ_MCC_HandleReturnSafepoint');
  assert.ok(probe.path.startsWith(dir+'/out/runtime/lib/windows_x86_64_cjnative'));
  assert.ok(probe.path.endsWith(original));
});

// Run the stage entry on a simulated host. Record the arguments at
// the subprocess boundary; these fixtures do not compile or execute Mach-O code.
function darwinStage(dir,name,args,respond,extra={},options=[],arch='arm64',host='darwin'){
  const preload=dir+'/host.mjs',log=dir+'/calls';
  put(preload,`
import fs from 'node:fs';
import cp from 'node:child_process';
const exists=fs.existsSync;
fs.existsSync=file=>file==='/opt/homebrew/bin/brew'||exists(file);
Object.defineProperty(process,'arch',{value:${JSON.stringify(arch)}});
Object.defineProperty(process,'platform',{value:${JSON.stringify(host)}});
if(process.platform==='linux')fs.existsSync=file=>file==='/fixture/compiler-rt/libclang_rt.osx.a'||/^\\/usr\\/bin\\/.*-19$/.test(file)||exists(file);
cp.spawnSync=(cmd,args,opts)=>{
  const env=opts?.env??process.env;
  fs.appendFileSync(${JSON.stringify(log)},JSON.stringify({cmd,args,cwd:opts?.cwd,path:env.PATH,home:env.CANGJIE_HOME,host:env.STDX_HOST_CANGJIE_HOME,lsp:env.CANGJIE_LSP_PATH,heap:env.cjHeapSize,jobs:env.CANGJIE_BUILD_JOBS,targetArch:env.CJCJ_TARGET_ARCH,passes:env.CJCJ_LLVM_PASSES_LIB,arch:env.CMAKE_OSX_ARCHITECTURES,processor:env.CMAKE_APPLE_SILICON_PROCESSOR,toolchain:env.CMAKE_TOOLCHAIN_FILE,toolTarget:env.CJCJ_DARWIN_TOOL_TARGET,cc:env.CC,strip:env.CMAKE_STRIP,linker:env.CMAKE_LINKER,sdk:env.SDKROOT,ldflags:env.LDFLAGS})+'\\n');
  ${respond}
  return {status:0,stdout:''};
};
`);
  const child=spawnSync(process.execPath,[...options,'--import',preload,path.join(repo,'build',name+'.mjs'),...args],{
    cwd:repo,encoding:'utf8',env:{...process.env,SDKROOT:'/fixture/MacOSX.sdk',...extra}
  });
  return {child,calls:fs.readFileSync(log,'utf8').trim().split('\n').map(JSON.parse)};
}

for (const [key,arch] of [['linux-x64','x64'],['linux-aarch64','arm64']]) {
  test(key+' checks the installed ELF after the runtime load probe',linux,t=>{
    const dir=fixture(t),rt=runtimeFixture(dir,key);
    const python=dir+'/bin/python3',runtime=dir+'/out/runtime/lib/'+sdkPlatform(key).tuple+'/libcangjie-runtime.so';
    put(python,'',0o755);
    const {child,calls}=darwinStage(dir,'build-runtime',rt.args,rt.respond+`
      if (cmd==='readelf' && args.join(' ')===${JSON.stringify('-W -V '+runtime)})
        return {status:0,stdout:${JSON.stringify(versionNeeds('GLIBC_2.38'))}};
    `,{PATH:dir+'/bin:'+process.env.PATH},[],arch,'linux');
    assert.equal(child.status,1,child.stderr);
    assert.ok(child.stderr.includes(runtime+' requires GLIBC_2.38'),child.stderr);
    const scan=calls.findIndex(({cmd})=>cmd==='readelf');
    assert.deepEqual(calls.slice(0,scan).filter(({cmd})=>cmd===python).map(({args})=>args.slice(-2)),
      [[runtime,'CJ_MCC_HandleReturnSafepoint']]);
  });
}

for (const key of ['android-aarch64','ohos-aarch64','ohos-x86_64']) {
  test(key+' stages the mobile Linux tuple using its sysroot',linux,t=>{
    const dir=fixture(t),rt=runtimeFixture(dir,key);
    const {child,calls}=darwinStage(dir,'build-runtime',rt.args,rt.respond+`
      if(cmd.endsWith('/llvm-readobj')) return {status:0,stdout:'Machine: ${key.endsWith('aarch64') ? 'EM_AARCH64' : 'EM_X86_64'}'};
      if(cmd==='cmake' && !env.RT_SYSROOT?.startsWith(${JSON.stringify(dir+'/target/')}))
        throw Error('missing target sysroot');
    `,{ANDROID_NDK_ROOT:dir+'/target',OHOS_SDK_HOME:dir+'/target'},[],'x64','linux');
    assert.equal(child.status,0,child.stderr);
    assert.ok(calls[0].args.includes('-DCJCJ_TARGET_PLATFORM='+key));
    assert.ok(!calls.some(c=>c.cmd.includes('python')||c.cmd==='readelf'));
    assert.ok(fs.existsSync(dir+'/out/modules/linux_'+key.replace('-','_')+'_cjnative/rt_obj.cjo'));
  });
}

// Populate realistic cmake --install outputs for direct LLVM, libxml2 and standalone LLDB.
function directInstallRespond(platform,{elfBytes=null,customLldb=''}={}){
  const win=platform==='windows-x64',mac=platform.startsWith('darwin-'),exe=win?'.exe':'';
  const rtFiles=mac
    ? ['darwin/libclang_rt.osx.a','darwin/libclang_rt.profile_osx.a','darwin/libclang_rt.fuzzer_no_main_osx.a']
    : win
    ? ['windows/libclang_rt.builtins-x86_64.a','windows/libclang_rt.profile-x86_64.a']
    : platform==='linux-x64'
    ? ['linux/libclang_rt.builtins-x86_64.a','linux/libclang_rt.profile-x86_64.a','linux/libclang_rt.fuzzer_no_main-x86_64.a']
    : ['linux/libclang_rt.profile-aarch64.a','linux/libclang_rt.fuzzer_no_main-aarch64.a'];
  return `
  if(cmd==='cmake' && args[0]==='--install'){
    const pIdx=args.indexOf('--prefix');
    const prefix=pIdx>=0?args[pIdx+1]:'';
    const writeBin=(f,d='')=>{fs.mkdirSync(f.slice(0,f.lastIndexOf('/')),{recursive:true});fs.writeFileSync(f,d);};
    const elfBuf=${elfBytes?`Buffer.from(${JSON.stringify([...elfBytes])})`:`''`};
    if(prefix.endsWith('/llvm-stage')){
      for(const n of ['opt','llc','lld','llvm-ar','llvm-ranlib','llvm-nm','wasm-ld','llvm-config','clang-format'])
        writeBin(prefix+'/bin/'+n+${JSON.stringify(exe)},elfBuf);
      if(${win}){
        for(const d of ['libLLVM-23.1.dll','libLLVM-Foundation-23.1.dll','libclang.dll','libclang-cpp.dll','libLTO.dll','libRemarks.dll'])
          writeBin(prefix+'/bin/'+d,'');
      }else if(${mac}){
        for(const l of ['libLLVM.dylib','libclang.dylib','libclang-cpp.dylib','libRemarks.dylib','libLLVMCore.a'])
          writeBin(prefix+'/lib/'+l,'');
      }else{
        for(const l of ['libLLVM.so.23.1','libclang-cpp.so.23.1','libRemarks.so.23.1','libLLVMCore.a'])
          writeBin(prefix+'/lib/'+l,l.endsWith('.a')?'':elfBuf);
      }
      for(const r of ${JSON.stringify(rtFiles)})writeBin(prefix+'/lib/clang/23/lib/'+r,'rt');
    }else if(prefix.endsWith('/xml2-stage')){
      if(${win}){writeBin(prefix+'/bin/libxml2.dll','');writeBin(prefix+'/lib/libxml2.dll.a','');}
      else if(${mac}){writeBin(prefix+'/lib/libxml2.dylib','');}
      else{writeBin(prefix+'/lib/libxml2.so.16',elfBuf);writeBin(prefix+'/lib/libxml2.so',elfBuf);}
    }else if(prefix.endsWith('/lldb-stage')){
      writeBin(prefix+'/bin/lldb'+${JSON.stringify(exe)},elfBuf);
      if(${win})writeBin(prefix+'/bin/liblldb.dll','');
      else if(${mac})writeBin(prefix+'/lib/liblldb.dylib','');
      else writeBin(prefix+'/lib/liblldb.so.23.1',elfBuf);
      writeBin(prefix+'/lib/python3.11/site-packages/lldb/__init__.py','');
      ${customLldb}
    }
  }`;
}

// Drive build-llvm.mjs to its first failing subprocess and return the recorded calls.
// The loader also hides host /usr/lib/<arch>-linux-gnu so Linux runs do not depend on the host.
function llvmStage(t,platform,extra={},respond="if(cmd==='lipo')return {status:0,stdout:'x86_64'}; if(cmd==='llvm-nm'||cmd.endsWith('/llvm-nm'))return {status:42};",{hideStatic=false,cjMimalloc=false,vendor=null,args=[],host='darwin',elfBytes=null,customLldb=''}={}){
  const dir=fixture(t),src=dir+'/sources',work=dir+'/work',out=dir+'/out',llvm=out+'/third_party/llvm';
  const win=platform==='windows-x64';
  if(win)for(const dll of ['libc++.dll','libunwind.dll'])put(dir+'/mingw/x86_64-w64-mingw32/bin/'+dll,'dll');
  put(llvm+'/lib/libcjcj-llvm-passes.a');
  put(llvm+'/lib/libcjcj-llvm-passes-plugin'+({'windows-x64':'.dll','darwin-arm64':'.dylib','darwin-x64':'.dylib'}[platform]??'.so'));
  put(work+'/llvm-build/CMakeCache.txt');
  if(cjMimalloc)put(src+'/llvm/llvm/cmake/modules/CJMimalloc.cmake');
  if(host==='linux')put(work+'/python/lib/libpython3.11.dylib','',0o555);
  const root=vendor===null?repo:path.join(dir,vendor);
  const vendorDir=path.join(root,'runtime_shim/third_party/mimalloc');
  if(vendor!==null)put(vendorDir+'/src/static.c');
  // Seed the call log so a run that fails before its first subprocess still parses.
  put(dir+'/calls',JSON.stringify({cmd:'<seed>',args:[]})+'\n');
  const loader=dir+'/archives.mjs',common=pathToFileURL(path.join(repo,'build/common.mjs')).href;
  put(dir+'/fixture-common.mjs',`export * from ${JSON.stringify(common)}; export const repo=${JSON.stringify(root)};`);
  put(loader,`import {registerHooks} from 'node:module';
import fs from 'node:fs';
const readdir=fs.readdirSync,exists=fs.existsSync;
fs.readdirSync=(dir,...rest)=>/^\\/usr\\/lib\\/[^/]+-linux-gnu$/.test(String(dir))?[]:readdir(dir,...rest);
${hideStatic?"fs.existsSync=file=>String(file).endsWith('/mimalloc/src/static.c')?false:exists(file);":''}
registerHooks({resolve(specifier,ctx,next){
  if(specifier==='./lib/download.mjs')return next('data:text/javascript,export const downloadFile=async()=>{}',ctx);
  return next(specifier==='./common.mjs' && ctx.parentURL?.endsWith('/build/build-llvm.mjs')
    ? new URL('./fixture-common.mjs',import.meta.url).href : specifier,ctx);
}});`);
  const fullRespond=directInstallRespond(platform,{elfBytes,customLldb})+'\n'+respond;
  const result=darwinStage(dir,'build-llvm',['--platform',platform,'--sources',src,'--work',work,'--out',out,...args],fullRespond,
    {CJCJ_WINDOWS_TOOLCHAIN:dir+'/mingw',...extra},['--import',loader],host==='linux'?'x64':'arm64',host);
  result.calls=result.calls.filter(c=>c.cmd!=='<seed>');
  const configure=result.calls.find(c=>c.cmd==='cmake'&&c.args.includes('-G')&&c.args.includes(work+'/llvm-build'));
  const xmlConfigure=result.calls.find(c=>c.cmd==='cmake'&&c.args.includes('-G')&&c.args.includes(work+'/xml2-build'));
  const lldbConfigure=result.calls.find(c=>c.cmd==='cmake'&&c.args.includes('-G')&&c.args.includes(work+'/lldb-build'));
  const childArgs=configure?configure.args:null;
  const xmlArgs=xmlConfigure?xmlConfigure.args:null;
  const lldbArgs=lldbConfigure?lldbConfigure.args:null;
  return {...result,childArgs,xmlArgs,lldbArgs,vendorDir,out,dir,work,configure,xmlConfigure,lldbConfigure};
}
// LLVM 15 --dyldinfo-only returns no symbols for an LC_DYLD_EXPORTS_TRIE-only dylib.
// Stripped ELF tools only have a dynamic symbol table. Mach-O tools still use nlist.
const nmRespond=(library,tools={},dyld='')=>`const file=args.at(-1),data=${JSON.stringify({library,tools,dyld})};
  if(cmd==='lipo')return {status:0,stdout:'x86_64'};
  if(cmd==='dyld_info')return {status:0,stdout:data.dyld};
  if(cmd==='llvm-nm'||cmd.endsWith('/llvm-nm')){
    const symbols=data.tools[file.split('/').at(-1)];
    if(symbols!==undefined){
      const table=data.dyld||args.includes('--dynamic')?symbols:'';
      const stdout=args.includes('--extern-only')?table.split('\\n').filter(line=>!/^\\s*\\S+\\s+[a-z]\\s/.test(line)).join('\\n'):table;
      return {status:0,stdout};
    }
    return {status:0,stdout:file.endsWith('.o')||args.includes('--dyldinfo-only')?'':data.library};
  }`;
const nmArgs=(calls,pattern)=>calls.filter(c=>c.cmd.endsWith('/llvm-nm')&&pattern.test(c.args.at(-1))).map(c=>c.args.slice(0,-1));
function shimNmSymbols(missing){
  const shim=fs.readFileSync(path.join(repo,'runtime_shim/cjselfhost_llvmshim.cpp'),'utf8');
  return [...shim.matchAll(/^[ \t]*extern "C" [^\n(]*?\b(\w+)\s*\(/gm)]
    .filter(match=>match[1]!==missing)
    .map(match=>'0000 T '+match[1]).join('\n');
}
function linuxShimNm(missing){
  const symbols=shimNmSymbols(missing);
  return `
    if(cmd.endsWith('/llvm-nm'))
      return {status:0,stdout:args.at(-1).endsWith('.o')?${JSON.stringify(symbols)}:
        '0000 T LLVMInitializeX86TargetInfo\\n0000 T LLVMInitializeWebAssemblyTargetInfo\\n'};
  `;
}
test('build-llvm rejects a shim missing an LLVM export',linux,t=>{
  const {child}=llvmStage(t,'linux-x64',{CJCJ_DISABLE_MIMALLOC:'1'},linuxShimNm('LLVMSelfhostCreateAtomicLoad'));
  assert.equal(child.status,1);
  assert.match(child.stderr,/^Error: missing shim export LLVMSelfhostCreateAtomicLoad$/m);
});
// LLVM 23 LLDB ships no six.py and puts the _lldb extension in lldb/native/, one level below the
// argument dumper. Unix installs links relative to the LLVM prefix; a Windows host installs copies.
for(const [platform,lib,ext] of [['linux-x64','liblldb.so','.cpython-311-x86_64-linux-gnu.so'],
  ['linux-aarch64','liblldb.so','.cpython-311-aarch64-linux-gnu.so'],['darwin-arm64','liblldb.dylib','.cpython-311-darwin.so'],
  ['windows-x64','liblldb.dll','.cp311-win_amd64.pyd']]){
  test('build-llvm bundles the LLVM 23 LLDB Python package: '+platform,{skip:process.platform==='win32'},t=>{
    const win=platform==='windows-x64',exe=win?'.exe':'';
    const customLldb=`
      const pkg=prefix+'/lib/python3.11/site-packages/lldb';
      for(const d of [prefix+'/bin',pkg+'/native',pkg+'/utils'])fs.mkdirSync(d,{recursive:true});
      fs.writeFileSync(pkg+'/native/__init__.py','');fs.writeFileSync(pkg+'/utils/__init__.py','');
      fs.writeFileSync(prefix+'/${win?'bin':'lib'}/${lib}','library');fs.writeFileSync(prefix+'/bin/lldb-argdumper${exe}','dumper');
      const place=(rel,target,data)=>${win}?fs.writeFileSync(pkg+'/'+rel,data):fs.symlinkSync(target,pkg+'/'+rel);
      place('native/_lldb${ext}','../../../../${lib}','library');
      place('lldb-argdumper${exe}','../../../../bin/lldb-argdumper','dumper');
    `;
    const {child,out}=llvmStage(t,platform,{},`
      // The Windows CPython is built from source; its layout step creates the prefix.
      if(cmd.endsWith('/PCbuild/amd64/python.exe'))fs.mkdirSync(args[args.indexOf('--copy')+1],{recursive:true});
      if(cmd==='lipo')return {status:0,stdout:'x86_64'};
      if(cmd==='dyld_info'||cmd.endsWith('llvm-nm')||/llvm-readobj/.test(cmd))return {status:42};
    `,{customLldb});
    // The run stops at the first symbol check, after bundling.
    assert.match(child.stderr,/exited 42/);
    assert.doesNotMatch(child.stderr,/six\.py|ENOENT/);
    const llvm=fs.realpathSync(out+'/third_party/llvm');
    const site=out+'/third_party/python/'+(win?'Lib':'lib/python3.11')+'/site-packages';
    assert.ok(!fs.existsSync(site+'/six.py'));
    for(const rel of ['__init__.py','native/__init__.py','utils/__init__.py'])assert.ok(fs.existsSync(site+'/lldb/'+rel),rel);
    for(const [rel,target,data] of [['native/_lldb'+ext,'lib/'+lib,'library'],['lldb-argdumper'+exe,'bin/lldb-argdumper','dumper']]){
      const file=site+'/lldb/'+rel;
      assert.equal(fs.lstatSync(file).isSymbolicLink(),!win,rel);
      if(!win){
        assert.ok(!path.isAbsolute(fs.readlinkSync(file)),rel);
        assert.ok(fs.existsSync(file),rel+' dangles: '+fs.readlinkSync(file));
        assert.equal(fs.realpathSync(file),llvm+'/'+target);
      }
      assert.equal(fs.readFileSync(file,'utf8'),data);
    }
  });
}

test('Linux LLVM checks both the installed library and embedded Python ELF',linux,t=>{
  const {child,calls,out}=llvmStage(t,'linux-x64',{CJCJ_DISABLE_MIMALLOC:'1'},`
    if(cmd==='tar' || cmd==='gtar'){
      const dest=args[args.indexOf('-C')+1];
      if(dest.endsWith('/work/python')){
        fs.mkdirSync(dest+'/bin',{recursive:true});
        fs.writeFileSync(dest+'/bin/python3.11',Buffer.from(${JSON.stringify([...elfHeader()])}));
      }
    }
    ${linuxShimNm()}
    if(cmd==='readelf' && args[0]==='-W' && args[1]==='-V')
      return {status:0,stdout:args[2].endsWith('/python3.11')?${JSON.stringify(versionNeeds('GLIBC_2.38'))}:
        ${JSON.stringify(versionNeeds('GLIBC_2.35'))}};
  `,{elfBytes:elfHeader()});
  assert.equal(child.status,1,child.stderr);
  assert.ok(child.stderr.includes(out+'/third_party/python/bin/python3.11 requires GLIBC_2.38'),child.stderr);
  assert.ok(!calls.some(({cmd})=>cmd.endsWith('/flatc')));
  const compile=calls.find(({args})=>args.includes(path.join(repo,'runtime_shim/cjselfhost_llvmshim.cpp')));
  assert.deepEqual(compile.args.filter(arg=>arg.startsWith('-I')),[
    '-I'+path.join(out,'../sources/llvm/llvm/include'),
    '-I'+path.join(out,'../work/llvm-build/include'),
  ]);
  assert.deepEqual(nmArgs(calls,/\/cjselfhost_llvmshim\.o$/),[['--defined-only','--extern-only']]);
  assert.ok(!calls.some(({cmd,args})=>cmd==='cmake' && args.includes('cangjie-ast-support')));
  assert.ok(calls.some(({cmd,args})=>cmd==='cmake' && args.includes('-DLLDB_ENABLE_CANGJIE_EXPR=OFF')));
  assert.ok(calls.some(({cmd,args})=>cmd==='readelf'&&args.join(' ')==='-W -V '+out+'/third_party/llvm/lib/libLLVM.so.23.1'));
});

const sse2BuiltinsDisassembly=[
  '0000000000000000 <__extendhfsf2>:',
  '       0: 66 0f c5 c0 00 pextrw $0x0, %xmm0, %eax',
  '      75: 66 0f 6e c6 movd %esi, %xmm0',
  '      79: c3 retq',
  '0000000000000000 <__extendhfdf2>:',
  '       0: 66 0f c5 c0 00 pextrw $0x0, %xmm0, %eax',
  '      84: 66 48 0f 6e c2 movq %rdx, %xmm0',
  '      89: c3 retq',
  '0000000000000000 <__truncsfhf2>:',
  '       0: 66 0f 7e c2 movd %xmm0, %edx',
  '      9c: 66 0f c4 c0 00 pinsrw $0x0, %eax, %xmm0',
  '      a1: c3 retq',
  '0000000000000000 <__truncdfhf2>:',
  '       a: 66 48 0f 7e c2 movq %xmm0, %rdx',
  '      bc: 66 0f c4 c0 00 pinsrw $0x0, %eax, %xmm0',
  '      c1: c3 retq',
].join('\n');

const intAbiBuiltinsDisassembly=[
  '0000000000000000 <__extendhfsf2>:',
  '       0: 89 f9 movl %edi, %ecx',
  '      70: 66 0f 6e c2 movd %edx, %xmm0',
  '      74: c3 retq',
  '0000000000000000 <__extendhfdf2>:',
  '       0: 89 f8 movl %edi, %eax',
  '      7f: 66 48 0f 6e c0 movq %rax, %xmm0',
  '      84: c3 retq',
  '0000000000000000 <__truncsfhf2>:',
  '       0: 66 0f 7e c2 movd %xmm0, %edx',
  '      9d: 09 c8 orl %ecx, %eax',
  '      9f: c3 retq',
  '0000000000000000 <__truncdfhf2>:',
  '       a: 66 48 0f 7e c2 movq %xmm0, %rdx',
  '      be: 09 c8 orl %ecx, %eax',
  '      c0: c3 retq',
].join('\n');

test('Linux build-llvm guards LLDB RPATH and launches native lldb --version without LD_LIBRARY_PATH',linux,t=>{
  const installStub=`
    if(cmd==='tar'){
      const dest=args[args.indexOf('-C')+1];
      if(dest.endsWith('/work/python')){
        fs.mkdirSync(dest+'/bin',{recursive:true});
        fs.writeFileSync(dest+'/bin/python3.11',Buffer.from(${JSON.stringify([...elfHeader()])}));
      }
    }
    ${linuxShimNm()}
    if(cmd==='readelf' && args[0]==='-W' && args[1]==='-V')
      return {status:0,stdout:${JSON.stringify(versionNeeds('GLIBC_2.35'))}};
  `;

  // RED: escaped \$ORIGIN/../lib fails closed before launching lldb --version.
  const bad=llvmStage(t,'linux-x64',{CJCJ_DISABLE_MIMALLOC:'1',LD_LIBRARY_PATH:'/poison/lib'},`
    ${installStub}
    if(cmd==='readelf' && args[0]==='-W' && args[1]==='-d')
      return {status:0,stdout:' 0x000000000000001d (RUNPATH) Library runpath: [\\\\$ORIGIN/../lib]\\n'};
  `,{host:'linux',elfBytes:elfHeader()});
  assert.equal(bad.child.status,1,bad.child.stderr);
  assert.match(bad.child.stderr,/backslash-escaped entry \[\\\$ORIGIN\/\.\.\/lib\]/);
  assert.ok(!bad.calls.some(({cmd})=>cmd.endsWith('/bin/lldb')));

  // GREEN: valid $ORIGIN/../lib passes and native lldb --version runs with LD_LIBRARY_PATH removed.
  const good=llvmStage(t,'linux-x64',{CJCJ_DISABLE_MIMALLOC:'1',LD_LIBRARY_PATH:'/poison/lib'},`
    ${installStub}
    if(cmd==='readelf' && args[0]==='-W' && args[1]==='-d')
      return {status:0,stdout:' 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN/../lib]\\n'};
    if(cmd.endsWith('/llvm-objdump'))
      return {status:0,stdout:${JSON.stringify(sse2BuiltinsDisassembly)}};
    if(cmd.endsWith('/third_party/llvm/bin/lldb')){
      if(env.LD_LIBRARY_PATH!==undefined)return {status:99,stdout:'',stderr:'LD_LIBRARY_PATH leaked: '+env.LD_LIBRARY_PATH};
      return {status:0,stdout:'lldb version 23.1.0\\n'};
    }
  `,{host:'linux',elfBytes:elfHeader()});
  assert.equal(good.child.status,0,good.child.stderr);
  assert.ok(good.lldbArgs.includes('-DCMAKE_INSTALL_RPATH=$ORIGIN/../lib'), good.lldbArgs.join(' '));
  assert.ok(good.calls.some(({cmd,args})=>cmd===good.out+'/third_party/llvm/bin/lldb' && args.join(' ')==='--version'));
  assert.ok(good.calls.some(({cmd,args})=>cmd==='readelf' && args[0]==='-W' && args[1]==='-d' && args[2]===good.out+'/third_party/llvm/bin/lldb'));
  assert.ok(good.calls.some(({cmd,args})=>cmd==='readelf' && args[0]==='-W' && args[1]==='-d' && args[2]===fs.realpathSync(good.out+'/third_party/llvm/lib/liblldb.so.23.1')));
});

test('Linux build-llvm selects clang-15 when clang lacks _Float16 and guards builtins Float16 ABI',linux,t=>{
  const baseStub=`
    if(cmd==='clang' && args.includes('-fsyntax-only'))
      return {status:1,stdout:'',stderr:'error: _Float16 is not supported on this target\\n'};
    if(/^clang-(?:21|20|19|18|17|16)$/.test(cmd))
      return {status:1,stdout:'',stderr:'not found'};
    if(cmd==='tar'){
      const dest=args[args.indexOf('-C')+1];
      if(dest.endsWith('/work/python')){
        fs.mkdirSync(dest+'/bin',{recursive:true});
        fs.writeFileSync(dest+'/bin/python3.11',Buffer.from(${JSON.stringify([...elfHeader()])}));
      }
    }
    ${linuxShimNm()}
    if(cmd==='readelf' && args[0]==='-W' && args[1]==='-V')
      return {status:0,stdout:${JSON.stringify(versionNeeds('GLIBC_2.35'))}};
    if(cmd==='readelf' && args[0]==='-W' && args[1]==='-d')
      return {status:0,stdout:' 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN/../lib]\\n'};
    if(cmd.endsWith('/third_party/llvm/bin/lldb'))
      return {status:0,stdout:'lldb version 23.1.0\\n'};
  `;

  // RED: integer-register ABI in libclang_rt-builtins.a fails closed.
  const bad=llvmStage(t,'linux-x64',{CJCJ_DISABLE_MIMALLOC:'1'},`
    ${baseStub}
    if(cmd.endsWith('/llvm-objdump'))
      return {status:0,stdout:${JSON.stringify(intAbiBuiltinsDisassembly)}};
  `,{host:'linux',elfBytes:elfHeader()});
  assert.equal(bad.child.status,1,bad.child.stderr);
  assert.match(bad.child.stderr,/__extendhfsf2 does not read %xmm0/);

  // GREEN: clang-15/clang++-15 is selected and SSE2 xmm0 builtins pass verification.
  const good=llvmStage(t,'linux-x64',{CJCJ_DISABLE_MIMALLOC:'1'},`
    ${baseStub}
    if(cmd.endsWith('/llvm-objdump'))
      return {status:0,stdout:${JSON.stringify(sse2BuiltinsDisassembly)}};
  `,{host:'linux',elfBytes:elfHeader()});
  assert.equal(good.child.status,0,good.child.stderr);
  assert.ok(good.configure.args.includes('-DCMAKE_C_COMPILER=clang-15'), good.configure.args.join(' '));
  assert.ok(good.configure.args.includes('-DCMAKE_CXX_COMPILER=clang++-15'), good.configure.args.join(' '));
  const passesConfigure=good.calls.find(({cmd,args})=>cmd==='cmake'&&args.some(a=>a.endsWith('/cjcj-llvm-passes')));
  assert.ok(passesConfigure.args.includes('-DCMAKE_C_COMPILER=clang-15'));
  assert.ok(passesConfigure.args.includes('-DCMAKE_CXX_COMPILER=clang++-15'));
  const shimCompile=good.calls.find(({args})=>args.includes(path.join(repo,'runtime_shim/cjselfhost_llvmshim.cpp')));
  assert.equal(shimCompile.cmd,'clang++-15');
});
const mimallocFlag='-DCJ_MIMALLOC_SOURCE_DIR=';
const vendoredMimalloc=path.join(repo,'runtime_shim','third_party','mimalloc');
for(const platform of ['linux-x64','linux-aarch64','darwin-arm64','darwin-x64']){
  test('build-llvm passes vendored mimalloc to cjcj-llvm on Unix: '+platform,{skip:process.platform==='win32'},t=>{
    const {childArgs}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:''});
    assert.ok(childArgs,'cmake configure was not reached');
    assert.deepEqual(childArgs.filter(a=>a.startsWith(mimallocFlag)),[mimallocFlag+vendoredMimalloc]);
  });
  test('build-llvm clears cached mimalloc with CJCJ_DISABLE_MIMALLOC=1: '+platform,{skip:process.platform==='win32'},t=>{
    const {childArgs}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:'1'},undefined,{hideStatic:true});
    assert.ok(childArgs,'cmake configure was not reached without src/static.c');
    assert.deepEqual(childArgs.filter(a=>a.startsWith(mimallocFlag)),[mimallocFlag]);
  });
  test('build-llvm requires vendored src/static.c when mimalloc is enabled: '+platform,{skip:process.platform==='win32'},t=>{
    const {child,childArgs}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:''},undefined,{hideStatic:true});
    assert.equal(child.status,1);assert.equal(childArgs,null);
    assert.match(child.stderr,/missing vendored mimalloc source: .*src\/static\.c/);
  });
}
for(const disable of ['','1']){
  test('build-llvm never passes mimalloc to Windows/MinGW cjcj-llvm: disable='+JSON.stringify(disable),{skip:process.platform==='win32'},t=>{
    const {childArgs}=llvmStage(t,'windows-x64',{CJCJ_DISABLE_MIMALLOC:disable},undefined,{hideStatic:true});
    assert.ok(childArgs,'cmake configure was not reached');
    assert.ok(!childArgs.some(a=>a.startsWith('-DCJ_MIMALLOC')),childArgs.join(' '));
  });
}
for(const platform of ['linux-x64','darwin-arm64']){
  for(const [label,vendor,error] of [['a backslash','in\\name',/mimalloc source path must not contain "\\" on Unix: \S*\/in\\name\/runtime_shim\/third_party\/mimalloc/],
    ['a semicolon','in;name',/mimalloc source path must not contain ";": \S*\/in;name\/runtime_shim\/third_party\/mimalloc/]]){
    test(`build-llvm rejects ${label} in the Unix mimalloc path: ${platform}`,{skip:process.platform==='win32'},t=>{
      const {child,childArgs}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:''},undefined,{vendor});
      assert.equal(child.status,1);assert.equal(childArgs,null);assert.match(child.stderr,error);
    });
  }
  test('build-llvm keeps a space in the Unix mimalloc path: '+platform,{skip:process.platform==='win32'},t=>{
    const {childArgs,vendorDir}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:''},undefined,{vendor:'with space'});
    assert.ok(childArgs,'cmake configure was not reached');
    assert.deepEqual(childArgs.filter(a=>a.startsWith(mimallocFlag)),[mimallocFlag+vendorDir]);
  });
}
const machoX86='  0x000002A8  _LLVMInitializeX86TargetInfo\n  0x000002B8  _LLVMInitializeWebAssemblyTargetInfo\n';
const machoNlistX86='00000000000002a8 T _LLVMInitializeX86TargetInfo\n00000000000002b8 T _LLVMInitializeWebAssemblyTargetInfo\n';
const dyldListing=rows=>'/fixture/libLLVM.dylib [arm64]:\n    -exports:\n        offset      symbol\n'+rows;
const missingX86Nlist='                 U _LLVMInitializeX86TargetInfo\n';
const leakCases={
  'linux-x64':[['mi_malloc',true],['mi_malloc@VER',true],['mi_malloc@@LLVM_15',true],
    ['_mi_malloc',false],['mi_malloc_helper',false],['my_mi_malloc',false]].map(([name,leaked])=>
    ({label:name,library:'0000 T LLVMInitializeX86TargetInfo\n0000 T LLVMInitializeWebAssemblyTargetInfo\n0000 T '+name+'\n',leaked})),
  'darwin-arm64':[
    {label:'public _mi_malloc',leaked:true,dyld:machoX86+'  0x00000298  _mi_malloc\n'},
    {label:'private external _mi_malloc',library:machoNlistX86+'00000000000002a0 T _mi_malloc\n',dyld:machoX86},
    {label:'localized _mi_malloc',library:machoNlistX86+'00000000000002a0 t _mi_malloc\n',dyld:machoX86},
    {label:'near names',dyld:machoX86+'  0x00000298  _mi_malloc_helper [weak-def]\n  0x000002A0  _my_mi_malloc\n  0x000002B0  mi_malloc\n'},
    {label:'public re-export _mi_malloc',leaked:true,dyld:machoX86+'  [re-export] _mi_malloc (_other_malloc from libfoo)\n'},
    {label:'public weak _mi_malloc',leaked:true,dyld:machoX86+'  0x00000298  _mi_malloc [weak_def]\n'},
    {label:'re-export dylib with undefined X86',missingX86:true,library:missingX86Nlist,
      dyld:'  [re-export] _other (_LLVMInitializeX86TargetInfo from libfoo)\n  [re-export] _mi_malloc (from libfoo)\n'},
    {label:'undefined-only X86',missingX86:true,library:missingX86Nlist,dyld:'  0x00000298  _other\n'},
    {label:'near X86 name',missingX86:true,dyld:'  0x00000298  _LLVMInitializeX86TargetInfo2\n  0x000002A0  __LLVMInitializeX86TargetInfo\n'}],
  'darwin-x64':[
    {label:'X86 in LC_DYLD_EXPORTS_TRIE',dyld:machoX86},
    {label:'re-exported X86',dyld:'  [re-export] _LLVMInitializeX86TargetInfo (from libfoo)\n  [re-export] _LLVMInitializeWebAssemblyTargetInfo (from libfoo)\n'}]
};
for(const platform of ['linux-x64','linux-aarch64','darwin-arm64','darwin-x64','windows-x64']){
  test('build-llvm enables WebAssembly target, standalone LLDB without CANGJIE_EXPR, and direct libxml2: '+platform,{skip:process.platform==='win32'},t=>{
    const {childArgs,xmlArgs,lldbArgs,calls,work}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:''});
    assert.ok(childArgs,'cmake configure was not reached');
    assert.ok(xmlArgs,'libxml2 cmake configure was not reached');
    assert.ok(lldbArgs,'standalone LLDB cmake configure was not reached');
    assert.ok(childArgs.includes('-DLLVM_TARGETS_TO_BUILD=AArch64;X86;WebAssembly'),childArgs.join(' '));
    assert.ok(childArgs.includes('-DLLVM_ENABLE_PROJECTS=lld;clang;compiler-rt'),childArgs.join(' '));
    assert.ok(childArgs.includes('-DLLVM_BUILD_LLVM_DYLIB=ON'),childArgs.join(' '));
    assert.ok(childArgs.includes('-DLLVM_LINK_LLVM_DYLIB=ON'),childArgs.join(' '));
    assert.ok(childArgs.includes('-DLLVM_ENABLE_RTTI=ON'),childArgs.join(' '));
    assert.ok(childArgs.includes('-DLLVM_ENABLE_BINDINGS=OFF'),childArgs.join(' '));
    assert.ok(childArgs.includes('-DLLVM_ENABLE_OCAMLDOC=OFF'),childArgs.join(' '));
    for (const flag of ['-DLIBXML2_WITH_PYTHON=OFF', '-DLIBXML2_WITH_ICONV=OFF', '-DLIBXML2_WITH_LZMA=OFF', '-DLIBXML2_WITH_ZLIB=OFF', '-DBUILD_SHARED_LIBS=ON'])
      assert.ok(xmlArgs.includes(flag), xmlArgs.join(' '));
    for (const flag of [
      '-DLLDB_ENABLE_CANGJIE_EXPR=OFF',
      '-DLLVM_DIR=' + work + '/llvm-build/lib/cmake/llvm',
      '-DClang_DIR=' + work + '/llvm-build/lib/cmake/clang',
      '-DLLDB_ENABLE_LIBEDIT=OFF', '-DLLDB_ENABLE_CURSES=OFF', '-DLLDB_ENABLE_LZMA=OFF',
      '-DLLDB_ENABLE_LIBXML2=ON', '-DLLDB_EMBED_PYTHON_HOME=ON', '-DLLDB_PYTHON_HOME=../../python',
    ])
      assert.ok(lldbArgs.includes(flag), lldbArgs.join(' '));
    // Zero repos.compiler / bounds / flatbuffers / CANGJIE_ROOT references across EVERY cmake call.
    for (const call of calls.filter(c=>c.cmd==='cmake')) {
      const joined = call.args.join(' ');
      assert.doesNotMatch(joined, /sources\/compiler|CANGJIE_ROOT|CANGJIE_FRONTEND_LIB|CANGJIE_LSP_LIB|boundscheck|flatbuffers|cangjie-ast-support/, joined);
    }
  });
}
test('build-llvm opts into the ARM32 backend only when requested', {skip:process.platform==='win32'}, t => {
  const {childArgs}=llvmStage(t, 'linux-x64', {CJCJ_DISABLE_MIMALLOC:''}, undefined, {args:['--arm32']});
  assert.ok(childArgs.includes('-DLLVM_TARGETS_TO_BUILD=ARM;AArch64;X86;WebAssembly'), childArgs.join(' '));
});
test('build-llvm accepts the ARM32 opt-in environment variable', {skip:process.platform==='win32'}, t => {
  const {childArgs}=llvmStage(t, 'linux-x64', {CJCJ_DISABLE_MIMALLOC:'', CJCJ_ENABLE_ARM32:'1'});
  assert.ok(childArgs.includes('-DLLVM_TARGETS_TO_BUILD=ARM;AArch64;X86;WebAssembly'), childArgs.join(' '));
});
// Windows CPython: LLVM shards never build it; native-base reuses a cached build.
const winPyPin=loadPins().toolchains.python['windows-x64-source'];
const cpythonBuildCalls=calls=>calls.filter(({cmd,args})=>/msbuild|where\.exe/i.test(cmd)||
  args.some(arg=>/get_externals\.bat|build\.bat|PC\/layout/.test(String(arg))));
const pythonExeArg=configure=>configure.args.filter(arg=>arg.startsWith('-DPython3_EXECUTABLE='));
function fakeCpython(root,identity=windowsCpythonIdentity(winPyPin)){
  for(const rel of ['python/python.exe','python/libs/python311.lib','python/include/Python.h'])put(root+'/'+rel);
  put(root+'/python.cjcj-cpython.json',identity+'\n');
}
const shardListings=`
  if(cmd==='ninja'&&args.at(-1)==='all')
    return {status:0,stdout:'lib/libLLVMCore.a: AR\\nlib/IR/CMakeFiles/LLVMCore.dir/Core.cpp.o: CXX\\n'};`;
test('Windows LLVM shard skips CPython and libxml2 and shards directly on work/llvm-build',{skip:process.platform==='win32'},t=>{
  const {child,calls,configure,xmlConfigure,lldbConfigure,work}=llvmStage(t,'windows-x64',{CJCJ_DISABLE_MIMALLOC:''},shardListings,{args:['--llvm-shard','1/1']});
  assert.equal(child.status,0,child.stderr);
  assert.match(child.stdout,/skipping the Windows CPython build/);
  assert.deepEqual(cpythonBuildCalls(calls),[]);
  // No EXT_SUFFIX probe: a 3.11 assertion would fail on a newer host Python.
  assert.ok(!calls.some(({args})=>args.some(arg=>String(arg).includes('sysconfig'))));
  const [python]=pythonExeArg(configure);
  assert.ok(python,'Python3_EXECUTABLE missing');
  assert.ok(!python.includes(work),python);
  assert.ok(!fs.existsSync(work+'/python'));
  // The shard still reaches its LLVM objects directly in work/llvm-build.
  assert.ok(calls.some(({cmd,args})=>cmd==='cmake'&&args.includes(work+'/llvm-build')&&args.includes('lib/IR/CMakeFiles/LLVMCore.dir/Core.cpp.o')));
  // ...and skips libxml2 and LLDB completely.
  assert.equal(xmlConfigure,undefined);
  assert.equal(lldbConfigure,undefined);
});
for(const platform of ['linux-x64','darwin-arm64']){
  test('LLVM shards outside Windows keep the pinned Python prefix: '+platform,{skip:process.platform==='win32'},t=>{
    const {configure,work}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:''},shardListings,{args:['--llvm-shard','1/1']});
    assert.ok(configure,'cmake configure was not reached');
    assert.deepEqual(pythonExeArg(configure),['-DPython3_EXECUTABLE='+work+'/python/bin/python3']);
  });
}
test('Windows native base builds CPython from source without a cache',{skip:process.platform==='win32'},t=>{
  const {calls,configure,work}=llvmStage(t,'windows-x64',{CJCJ_DISABLE_MIMALLOC:''});
  assert.ok(configure,'cmake configure was not reached');
  assert.ok(cpythonBuildCalls(calls).length>0);
  assert.deepEqual(pythonExeArg(configure),['-DPython3_EXECUTABLE='+work+'/python/python.exe']);
});
test('Windows native base restores a cached CPython instead of running MSBuild',{skip:process.platform==='win32'},t=>{
  const cache=fixture(t)+'/cpython';
  fakeCpython(cache);
  const {calls,configure,work}=llvmStage(t,'windows-x64',{CJCJ_DISABLE_MIMALLOC:'',CJCJ_WINDOWS_CPYTHON_CACHE:cache});
  assert.ok(configure,'cmake configure was not reached');
  assert.deepEqual(cpythonBuildCalls(calls),[]);
  assert.ok(fs.existsSync(work+'/python/libs/python311.lib'));
  assert.equal(fs.readFileSync(work+'/python.cjcj-cpython.json','utf8'),fs.readFileSync(cache+'/python.cjcj-cpython.json','utf8'));
  assert.deepEqual(pythonExeArg(configure),['-DPython3_EXECUTABLE='+work+'/python/python.exe']);
});
const fakeLayout=`
  if(cmd.endsWith('/PCbuild/amd64/python.exe')){
    const dst=args[args.indexOf('--copy')+1];
    for(const rel of ['python.exe','libs/python311.lib','include/Python.h']){
      const file=dst+'/'+rel;
      fs.mkdirSync(file.slice(0,file.lastIndexOf('/')),{recursive:true});
      fs.writeFileSync(file,'fresh');
    }
  }`;
const windowsLlvmDlls=['libLLVM-23.1.dll','libLLVM-Foundation-23.1.dll',
  'libclang.dll','libclang-cpp.dll','libLTO.dll','liblldb.dll'];

function windowsLlvmStage(t,missing){
  const exports=['X86','WebAssembly'].map((target,i)=>{
    const name='LLVMInitialize'+target+'TargetInfo'+(target===missing?'Extra':'');
    return 'Export {\r\n  Ordinal: '+(i+1)+'\r\n  Name: '+name+'\r\n  RVA: 0x1390\r\n}\r\n';
  }).join('');
  return llvmStage(t,'windows-x64',{CJCJ_DISABLE_MIMALLOC:'',LLVM_VERSION:'23.1'},`
    ${fakeLayout}
    if(cmd.endsWith('/llvm-readobj.exe')){
      fs.accessSync(args[1]);
      return {status:0,stdout:${JSON.stringify(exports)}};
    }
    if(cmd.endsWith('/llvm-nm.exe'))return {status:0,stdout:${JSON.stringify(shimNmSymbols())}};
    if(cmd.endsWith('/llvm-objdump.exe'))return {status:0,stdout:${JSON.stringify(sse2BuiltinsDisassembly)}};
  `,{cjMimalloc:true});
}

test('Windows native verification reads the installed MinGW DLL and checks the COFF shim',{skip:process.platform==='win32'},t=>{
  const {child,calls,out}=windowsLlvmStage(t);
  assert.equal(child.status,0,child.stderr);
  const llvm=out+'/third_party/llvm';
  assert.deepEqual(calls.filter(c=>c.cmd.endsWith('/llvm-readobj.exe')).map(c=>c.args),
    [['--coff-exports',llvm+'/bin/libLLVM-23.1.dll']]);
  assert.deepEqual(calls.filter(c=>c.cmd.endsWith('/llvm-nm.exe')).map(c=>c.args),
    [['--defined-only','--extern-only',llvm+'/runtime_shim/cjselfhost_llvmshim.o']]);
});

for(const target of ['X86','WebAssembly']){
  test('Windows native verification rejects a partial COFF export name for '+target,{skip:process.platform==='win32'},t=>{
    const {child}=windowsLlvmStage(t,target);
    assert.equal(child.status,1);
    assert.ok(child.stderr.includes('missing libLLVM '+target+' target export'),child.stderr);
  });
}

test('Windows native base fills a missing CPython cache directory after a source build',{skip:process.platform==='win32'},t=>{
  // First run or pin bump: actions/cache restored nothing, so the directory does not exist.
  const cache=fixture(t)+'/missing/cpython';
  const {calls,configure,work}=llvmStage(t,'windows-x64',{CJCJ_DISABLE_MIMALLOC:'',CJCJ_WINDOWS_CPYTHON_CACHE:cache},fakeLayout);
  assert.ok(configure,'cmake configure was not reached');
  assert.ok(cpythonBuildCalls(calls).length>0);
  assert.equal(windowsCpythonReady(cache,winPyPin),true);
  assert.equal(windowsCpythonReady(work,winPyPin),true);
  assert.equal(fs.readFileSync(cache+'/python/python.exe','utf8'),'fresh');
});
test('Windows native base rebuilds over a cached CPython of another pin and refreshes the cache',{skip:process.platform==='win32'},t=>{
  const cache=fixture(t)+'/cpython';
  const layout=`
    if(cmd.endsWith('/PCbuild/amd64/python.exe')){
      const dst=args[args.indexOf('--copy')+1];
      for(const rel of ['python.exe','libs/python311.lib','include/Python.h']){
        const file=dst+'/'+rel;
        fs.mkdirSync(file.slice(0,file.lastIndexOf('/')),{recursive:true});
        fs.writeFileSync(file,'fresh');
      }
    }`;
  fakeCpython(cache,JSON.stringify({recipe:0,version:'3.11.0',url:'https://example.invalid/Python.tgz',sha256:'0'.repeat(64)}));
  const {calls,configure}=llvmStage(t,'windows-x64',{CJCJ_DISABLE_MIMALLOC:'',CJCJ_WINDOWS_CPYTHON_CACHE:cache},layout);
  assert.ok(configure,'cmake configure was not reached');
  assert.ok(cpythonBuildCalls(calls).length>0);
  assert.equal(fs.readFileSync(cache+'/python/python.exe','utf8'),'fresh');
  assert.equal(fs.readFileSync(cache+'/python.cjcj-cpython.json','utf8').trim(),windowsCpythonIdentity(winPyPin));
});
// Tools the SDK installs (cangjie-compiler LLVM_BIN_INSTALL_PATTERN), compile_rtlib/build-llvm run,
// or other LLVM targets depend on. None of them may be switched off.
const requiredLlvmTools=['opt','llc','lli','llvm-ar','llvm-as','llvm-dis','llvm-link','llvm-lto','llvm-lto2','llvm-cov',
  'llvm-profdata','llvm-profgen','llvm-nm','llvm-objcopy','llvm-objdump','llvm-symbolizer','llvm-config',
  'lto','llvm-shlib','remarks-shlib','gold','llvm-driver','llvm-jitlistener'];
const requiredClangTools=['driver','libclang','clang-shlib'];
const unusedLlvmTools=['bugpoint','bugpoint-passes','dsymutil','dxil-dis','llvm-as-fuzzer','llvm-bcanalyzer','llvm-c-test',
  'llvm-cat','llvm-cfi-verify','llvm-cvtres','llvm-cxxdump','llvm-cxxfilt','llvm-cxxmap','llvm-debuginfod','llvm-debuginfod-find',
  'llvm-diff','llvm-dis-fuzzer','llvm-dlang-demangle-fuzzer','llvm-dwarfutil','llvm-dwp','llvm-exegesis','llvm-extract',
  'llvm-gsymutil','llvm-ifs','llvm-isel-fuzzer','llvm-itanium-demangle-fuzzer','llvm-jitlink','llvm-libtool-darwin','llvm-lipo',
  'llvm-mc','llvm-mc-assemble-fuzzer','llvm-mc-disassemble-fuzzer','llvm-mca','llvm-microsoft-demangle-fuzzer','llvm-ml',
  'llvm-modextract','llvm-mt','llvm-opt-fuzzer','llvm-opt-report','llvm-pdbutil','llvm-rc','llvm-reduce','llvm-remark-size-diff',
  'llvm-rtdyld','llvm-rust-demangle-fuzzer','llvm-sim','llvm-size','llvm-special-case-list-fuzzer','llvm-split','llvm-stress',
  'llvm-strings','llvm-tapi-diff','llvm-tli-checker','llvm-undname','llvm-xray','llvm-yaml-numeric-parser-fuzzer',
  'llvm-yaml-parser-fuzzer','obj2yaml','sancov','sanstats','split-file','verify-uselistorder','vfabi-demangle-fuzzer','yaml2obj',
  'llubi','llvm-cas','llvm-cas-fuzzer','llvm-cgdata','llvm-ctxprof-util','llvm-debuginfo-analyzer','llvm-dwarfdump',
  'llvm-gpu-loader','llvm-ir2vec','llvm-offload-binary','llvm-offload-wrapper','llvm-readtapi','llvm-remarkutil'];
const unusedClangTools=['amdgpu-arch','apinotes-test','c-index-test','clang-diff','clang-format','clang-format-vs','clang-fuzzer',
  'clang-import-test','clang-linker-wrapper','clang-nvlink-wrapper','clang-offload-bundler','clang-offload-packager',
  'clang-offload-wrapper','clang-refactor','clang-rename','clang-repl','clang-scan-deps','diagtool',
  'clang-check','clang-extdef-mapping','clang-installapi','clang-ssaf-analyzer','clang-ssaf-format','clang-ssaf-linker','clang-sycl-linker','offload-arch'];
const toolOption=(project,name)=>`-D${project}_TOOL_${name.toUpperCase().replaceAll('-','_')}_BUILD`;
test('build-llvm unused tool lists never overlap the required SDK tools',()=>{
  for(const name of [...requiredLlvmTools,'llvm-readobj'])assert.ok(!unusedLlvmTools.includes(name),name);
  for(const name of requiredClangTools)assert.ok(!unusedClangTools.includes(name),name);
  assert.equal(toolOption('LLVM','llvm-c-test'),'-DLLVM_TOOL_LLVM_C_TEST_BUILD');
  assert.equal(toolOption('CLANG','clang-offload-bundler'),'-DCLANG_TOOL_CLANG_OFFLOAD_BUNDLER_BUILD');
});
for(const platform of ['linux-x64','linux-aarch64','darwin-arm64','darwin-x64','windows-x64']){
  test('build-llvm disables only unused LLVM/Clang CLI tools: '+platform,{skip:process.platform==='win32'},t=>{
    const {childArgs}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:''});
    assert.ok(childArgs,'cmake configure was not reached');
    const win=platform==='windows-x64';
    const expected=[
      ...[...unusedLlvmTools,...(win?[]:['llvm-readobj'])].map(name=>toolOption('LLVM',name)+'=OFF'),
      ...unusedClangTools.map(name=>toolOption('CLANG',name)+'=OFF'),
    ].sort();
    assert.deepEqual(childArgs.filter(arg=>/^-D(LLVM|CLANG)_TOOL_[A-Z0-9_]+_BUILD=/.test(arg)).sort(),expected);
    // The Windows libLLVM export check runs llvm-readobj from the LLVM build tree.
    assert.equal(childArgs.includes(toolOption('LLVM','llvm-readobj')+'=OFF'),!win);
    for(const name of requiredLlvmTools)
      assert.ok(!childArgs.some(arg=>arg.startsWith(toolOption('LLVM',name)+'=')),'required LLVM tool disabled: '+name);
    for(const name of requiredClangTools)
      assert.ok(!childArgs.some(arg=>arg.startsWith(toolOption('CLANG',name)+'=')),'required Clang tool disabled: '+name);
    // LLVM_BUILD_TOOLS=OFF would also drop the install rules of opt, llc, llvm-ar and the other shipped tools.
    // llvm-locstats depends on llvm-dwarfdump, so dropping that tool needs the utilities off as well.
    for(const flag of ['-DLLVM_INCLUDE_UTILS=OFF','-DLLVM_BUILD_UTILS=OFF','-DLLVM_INCLUDE_TESTS=OFF'])assert.ok(childArgs.includes(flag),flag);
    assert.ok(!childArgs.some(arg=>/^-D(LLVM_BUILD_TOOLS|LLVM_INCLUDE_TOOLS|LLVM_INSTALL_TOOLCHAIN_ONLY)=/.test(arg)),childArgs.join(' '));
  });
}
for(const platform of ['linux-x64','darwin-arm64']){
  test('build-llvm rejects libLLVM missing WebAssembly target export: '+platform,{skip:process.platform==='win32'},t=>{
    const mac=platform.startsWith('darwin');
    const {child}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:''},nmRespond(
      mac?'00000000000002a8 T _LLVMInitializeX86TargetInfo\n':'0000 T LLVMInitializeX86TargetInfo\n',
      {},mac?dyldListing('  0x000002A8  _LLVMInitializeX86TargetInfo\n'):''));
    assert.equal(child.status,1);
    assert.match(child.stderr,/^Error: missing libLLVM WebAssembly target export$/m);
  });
}
for(const [platform,arch,size,sha256] of [
  ['linux-x64','x86_64',29713170,'f6e955dc9ddfcad74e77abe6f439dac48ebca14b101ed7c85a5bf3206ed2c53d'],
  ['linux-aarch64','aarch64',25922355,'4d17cf988abe24449d649aad3ef974091ab76807904d41839907061925b4c9e3'],
]){
  test('build-llvm extracts the pinned standalone Python with a stripped prefix: '+platform,{skip:process.platform==='win32'},t=>{
    const archive=`cpython-3.11.9+20240726-${arch}-unknown-linux-gnu-install_only.tar.gz`;
    assert.deepEqual(loadPins().toolchains.python[platform],{
      version:'3.11.9',
      url:'https://github.com/astral-sh/python-build-standalone/releases/download/20240726/'+archive,
      size,sha256,prefix:'python',
    });
    const {calls}=llvmStage(t,platform);
    const extract=calls.find(({args})=>args[0]==='-xf'&&args[1].endsWith('/'+archive));
    assert.ok(extract,'embedded Python archive was not extracted');
    assert.match(extract.args[3],/\/work\/python$/);
    assert.deepEqual(extract.args.slice(4),['--strip-components=1','python/bin','python/lib','python/include','python/share']);
    assert.ok(calls.some(({cmd,args})=>cmd===extract.args[3]+'/bin/python3'&&args.includes('-I')));
  });
}
for(const [platform,cases] of Object.entries(leakCases))for(const {label,library=machoNlistX86,dyld,leaked=false,missingX86=false} of cases){
  test(`build-llvm libLLVM mimalloc export guard: ${platform} ${label} leaked=${leaked}`,{skip:process.platform==='win32'},t=>{
    const mac=platform.startsWith('darwin');
    const {child,calls,out}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:''},nmRespond(library,{},mac?dyldListing(dyld):''));
    assert.equal(child.status,1);
    if(missingX86)assert.match(child.stderr,/^Error: missing libLLVM X86 target export$/m);
    else if(leaked)assert.match(child.stderr,/^Error: libLLVM must not export mimalloc symbol mi_malloc: \S+\/libLLVM[^/\r\n]*$/m);
    else{assert.doesNotMatch(child.stderr,/must not export mimalloc|mimalloc is not linked|missing libLLVM X86/);assert.match(child.stderr,/missing shim export/);}
    if(mac)assert.deepEqual(calls.filter(c=>c.cmd==='dyld_info').map(c=>c.args),[['-exports',out+'/third_party/llvm/lib/libLLVM.dylib']]);
    else assert.deepEqual(nmArgs(calls,/\/libLLVM[^/]*$/),[['--dynamic','--defined-only','--extern-only']]);
  });
}
// Verbatim llvm-nm-15 --defined-only output for ld64.lld-20 arm64 executables linking a hidden mi_malloc.
const machoTool={localized:'0000000100000000 T __mh_execute_header\n00000001000002f8 T _main\n00000001000002f0 t _mi_malloc\n',
  'private external':'0000000100000000 T __mh_execute_header\n00000001000002f8 T _main\n00000001000002f0 T _mi_malloc\n'};
const elfMimalloc={stripped:'0000000000081780 T mi_malloc\n'};
const elfUnlinked='0000000000081780 T mi_malloc_helper\n';
for(const [platform,linkedForms,unlinked] of [['linux-x64',elfMimalloc,elfUnlinked],['linux-aarch64',elfMimalloc,elfUnlinked],
  ['darwin-arm64',machoTool,'0000000100000000 T __mh_execute_header\n00000001000002f8 T _main\n00000001000002f0 t _mi_malloc_helper\n']]){
  const mac=platform.startsWith('darwin');
  const library=mac?machoNlistX86:'0000 T LLVMInitializeX86TargetInfo\n0000 T LLVMInitializeWebAssemblyTargetInfo\n';
  const respond=tools=>nmRespond(library,tools,mac?dyldListing(machoX86):'');
  const scanArgs=mac?['--defined-only']:['--dynamic','--defined-only','--extern-only'];
  const toolScans=calls=>calls.filter(c=>c.cmd.endsWith('/llvm-nm')&&/\/bin\/(opt|llc|lld)$/.test(c.args.at(-1))).map(c=>c.args.at(-1).split('/').at(-1));
  for(const [form,symbol] of Object.entries(linkedForms)){
    test(`build-llvm verifies opt/llc/lld link mimalloc with CJMimalloc.cmake: ${platform} ${form}`,{skip:process.platform==='win32'},t=>{
      const {child,calls}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:''},respond({opt:symbol,llc:symbol,lld:symbol}),{cjMimalloc:true});
      assert.doesNotMatch(child.stderr,/mimalloc is not linked/);assert.match(child.stderr,/missing shim export/);
      assert.deepEqual(toolScans(calls),['opt','llc','lld']);
      assert.deepEqual(nmArgs(calls,/\/bin\/(opt|llc|lld)$/),[scanArgs,scanArgs,scanArgs]);
    });
  }
  const linked=Object.fromEntries(['opt','llc','lld'].map(n=>[n,Object.values(linkedForms)[0]]));
  for(const missing of ['opt','llc','lld']){
    test(`build-llvm rejects ${missing} without mimalloc under CJMimalloc.cmake: ${platform}`,{skip:process.platform==='win32'},t=>{
      const {child,out}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:''},respond({...linked,[missing]:unlinked}),{cjMimalloc:true});
      assert.equal(child.status,1);
      assert.equal(child.stderr.split('\n').find(line=>line.startsWith('Error: ')),`Error: mimalloc is not linked into ${out}/third_party/llvm/bin/${missing}`);
    });
  }
  for(const [label,disable,cjMimalloc] of [['without CJMimalloc.cmake','',false],['with CJCJ_DISABLE_MIMALLOC=1','1',true]]){
    test(`build-llvm skips opt/llc/lld mimalloc scan ${label}: ${platform}`,{skip:process.platform==='win32'},t=>{
      const {child,calls}=llvmStage(t,platform,{CJCJ_DISABLE_MIMALLOC:disable},respond({}),{cjMimalloc});
      assert.deepEqual(toolScans(calls),[]);assert.match(child.stderr,/missing shim export/);
    });
  }
}

for(const platform of ['darwin-arm64','darwin-x64']){
  test('Apple Silicon LLVM stages: '+platform,{skip:process.platform==='win32'},t=>{
    const dir=fixture(t),src=dir+'/sources',work=dir+'/work',out=dir+'/out';
    const llvm=out+'/third_party/llvm';
    for(const rel of ['libcjcj-llvm-passes.a','libcjcj-llvm-passes-plugin.dylib'])put(llvm+'/lib/'+rel);
    put(work+'/llvm-build/CMakeCache.txt');

    // Skip downloading the pinned archives; the stage still constructs the real CMake commands.
    const loader=dir+'/archives.mjs';
    put(loader,`import {registerHooks} from 'node:module';
registerHooks({resolve(specifier,ctx,next){
  return next(specifier==='./lib/download.mjs' ? 'data:text/javascript,export const downloadFile=async()=>{}' : specifier,ctx);
}});`);
    const {child,calls}=darwinStage(dir,'build-llvm',['--platform',platform,'--sources',src,'--work',work,'--out',out],
      directInstallRespond(platform)+"\nif(cmd==='lipo')return {status:0,stdout:'x86_64'}; if(cmd==='dyld_info')return {status:42};",
      {CMAKE_CXX_COMPILER_LAUNCHER:'sccache'},['--import',loader]);
    assert.equal(child.status,1);assert.match(child.stderr,/dyld_info -exports .* exited 42/);
    const llvmCfg=calls.find(c=>c.cmd==='cmake'&&c.args.includes('-G')&&c.args.includes(work+'/llvm-build'));
    const lldbCfg=calls.find(c=>c.cmd==='cmake'&&c.args.includes('-G')&&c.args.includes(work+'/lldb-build'));
    assert.ok(llvmCfg && lldbCfg);
    assert.ok(llvmCfg.path.endsWith(':/opt/homebrew/opt/llvm@16/bin'));
    assert.ok(llvmCfg.args.includes('-DCMAKE_CXX_COMPILER=/usr/bin/clang++'));
    for (const flag of ['LLDB_USE_SYSTEM_DEBUGSERVER','LLDB_SKIP_DSYM','LLDB_SKIP_STRIP','LLDB_ENABLE_PYTHON'])
      assert.ok(lldbCfg.args.includes('-D'+flag+'=ON'));
    assert.ok(lldbCfg.args.includes('-DLLDB_ENABLE_CANGJIE_EXPR=OFF'));
    assert.ok(lldbCfg.args.includes('-DCMAKE_INSTALL_RPATH=@loader_path/../lib'));
    // LLVM 23 defaults to a separate Python plugin on Darwin that never looks at the bundled Python.
    assert.ok(lldbCfg.args.includes('-DLLDB_ENABLE_DYNAMIC_SCRIPTINTERPRETERS=OFF'));
    const tcArg=llvmCfg.args.find(a=>a.startsWith('-DCMAKE_TOOLCHAIN_FILE='));
    const intel=platform==='darwin-x64';
    if(intel){
      assert.ok(tcArg);
      const wrapper=tcArg.slice('-DCMAKE_TOOLCHAIN_FILE='.length);
      assert.equal(llvmCfg.arch,undefined);
      assert.equal(llvmCfg.processor,undefined);
      const tcLines=fs.readFileSync(wrapper,'utf8').trimEnd().split('\n');
      assert.ok(tcLines.includes('set(CMAKE_OSX_ARCHITECTURES "x86_64" CACHE STRING "" FORCE)'));
      assert.ok(!tcLines.some(l=>l.includes('/compiler/')),'standalone Darwin cross toolchain must not include repos.compiler');
      const configureHost=calls.find(c=>c.cmd==='cmake'&&c.args.includes('-DCMAKE_OSX_ARCHITECTURES=arm64'));
      assert.ok(configureHost && configureHost.args.includes('-DLLDB_ENABLE_CANGJIE_EXPR=OFF'));
      assert.ok(!configureHost.args.some(a=>a.startsWith('-DCANGJIE_ROOT=')));
      assert.ok(calls.find(c=>c.cmd==='cmake'&&c.args.includes('lldb-tblgen')));
      assert.ok(llvmCfg.args.includes('-DPython3_EXECUTABLE='+work+'/host-python/bin/python3'));
      assert.ok(lldbCfg.args.includes('-DPython3_LIBRARY='+work+'/python/lib/libpython3.11.dylib'));
      assert.ok(llvmCfg.args.includes('-DCLANG_TABLEGEN='+work+'/host-tablegen/bin/clang-tblgen'));
      assert.ok(lldbCfg.args.includes('-DLLDB_TABLEGEN_EXE='+work+'/host-tablegen/bin/lldb-tblgen'));
      assert.ok(llvmCfg.args.includes('-DLLVM_NATIVE_TOOL_DIR='+work+'/host-tablegen/bin'));
      assert.ok(calls.some(c=>c.cmd==='cmake'&&c.args.includes(work+'/host-tablegen')&&c.args.includes('llvm-config')));
      assert.ok(!calls.some(c=>c.cmd==='arch'||c.cmd===work+'/python/bin/python3'));
    }
    else assert.equal(tcArg,undefined);
    for(const cfg of [llvmCfg,lldbCfg]){
      assert.ok(cfg.args.includes('-DCMAKE_CXX_COMPILER_LAUNCHER=sccache'));
      for(const flag of ['-DCMAKE_OSX_ARCHITECTURES=x86_64','-DLLVM_HOST_TRIPLE=x86_64-apple-darwin',
        '-DLLVM_DEFAULT_TARGET_TRIPLE=x86_64-apple-darwin','-DCMAKE_SYSTEM_PROCESSOR=x86_64'])
        assert.equal(cfg.args.includes(flag),intel,flag);
    }
    const shim=calls.find(c=>c.cmd==='sccache').args,i=shim.indexOf('-arch');
    assert.equal(shim[0],'/usr/bin/clang++');assert.equal(i!==-1,intel);
    if(intel)assert.equal(shim[i+1],'x86_64');
    const slices=calls.filter(c=>c.cmd==='lipo').map(c=>c.args);
    assert.deepEqual(slices,intel?['lib/libLLVM.dylib','lib/liblldb.dylib','bin/llc','lib/libxml2.dylib',
      'lib/libcjcj-llvm-passes-plugin.dylib','runtime_shim/cjselfhost_llvmshim.o'].map(rel=>['-archs',path.join(llvm,rel)]):[]);
  });
}

test('Darwin cross tools prefer LLVM 19 and fall back to a complete LLVM 18 suite',()=>{
  assert.equal(darwinLlvmVersion(()=>true),19);
  assert.equal(darwinLlvmVersion(v=>v===18),18);
  assert.throws(()=>darwinLlvmVersion(()=>false),/requires clang/);
});

test('Darwin environment discovers a system debugserver and preserves explicit overrides',linux,t=>{
  const source=fs.readFileSync(path.join(repo,'build/templates/darwin.sh'),'utf8');
  assert.doesNotMatch(source,/codesign|third_party\/llvm\/bin\/debugserver/);
  const root=fixture(t),script=source.slice(source.indexOf('if [ -z "${LLDB_DEBUGSERVER_PATH+x}"'));
  const paths=script.match(/\/[^\s]+\/debugserver/g);
  assert.equal(paths.length,2);
  assert.ok(paths[0].startsWith('/Library/Developer/CommandLineTools/'));
  assert.ok(paths[1].startsWith('/Applications/Xcode.app/'));
  const discover=(override)=>{
    const env={LLDB_DEBUGSERVER_PATH:override};
    const result=spawnSync('sh',['-eu','-c',script.replaceAll('    /','    '+root+'/')+
      'printf "%s" "${LLDB_DEBUGSERVER_PATH-unset}"'],{env,encoding:'utf8'});
    assert.equal(result.status,0,result.stderr);
    return result.stdout;
  };
  assert.equal(discover(),'unset');
  put(root+paths[1],'',0o755);
  assert.equal(discover(),root+paths[1]);
  put(root+paths[0],'',0o755);
  assert.equal(discover(),root+paths[0]);
  assert.equal(discover(''),'');
  assert.equal(discover('/custom'),'/custom');
});

const appleEnv={MACOS_SDK_ROOT:'/fixture/MacOSX.sdk',MACOS_SDK_VERSION:'15.2'};
for(const [platform,arch,processor] of [['darwin-arm64','arm64','aarch64'],['darwin-x64','x86_64','x86_64']]){
  test('Linux configures Darwin LLVM, host TableGen and target Python for '+platform,linux,t=>{
    const {child,calls,childArgs,lldbArgs,work,configure}=llvmStage(t,platform,
      {...appleEnv,CMAKE_CXX_COMPILER_LAUNCHER:'sccache'},`
      if(cmd.endsWith('/llvm-otool-19')){
        if(args[0]==='-D')return {status:0,stdout:'/install/lib/libpython3.11.dylib'};
        if(args[0]==='-L')return {status:0,stdout:'lldb:\\n/install/lib/libpython3.11.dylib (compatibility version)'};
        return {status:0,stdout:'cmd LC_CODE_SIGNATURE'};
      }
      if(cmd.endsWith('/llvm-lipo-19'))return {status:0,stdout:'${arch}'};
      if(cmd.endsWith('/llvm-objdump-19'))return {status:0,stdout:
        '0x00000012  _LLVMInitializeX86TargetInfo\\n0x00000015  _LLVMInitializeWebAssemblyTargetInfo'};
      if(cmd.endsWith('/llvm-nm-19'))return {status:42};
    `,{host:'linux'});
    assert.equal(child.status,1);
    assert.match(child.stderr,/llvm-nm-19 --defined-only --extern-only .* exited 42/);
    const wrapper=work+'/linux_cross_darwin_'+sdkPlatform(platform).arch+'_toolchain.cmake';
    const toolchain=fs.readFileSync(wrapper,'utf8'),triple=arch+'-apple-macos12.0';
    for(const setting of ['SYSTEM_NAME Darwin','SYSTEM_PROCESSOR '+processor,'OSX_ARCHITECTURES '+arch,
      'OSX_DEPLOYMENT_TARGET 12.0','OSX_SYSROOT "'+appleEnv.MACOS_SDK_ROOT+'"','C_COMPILER /usr/bin/clang-19',
      'CXX_COMPILER /usr/bin/clang++-19','OBJCXX_COMPILER_TARGET '+triple,'ASM_COMPILER_TARGET '+triple,
      'LINKER /usr/bin/ld64.lld-19','AR /usr/bin/llvm-ar-19','RANLIB /usr/bin/llvm-ranlib-19',
      'EXE_LINKER_FLAGS_INIT "-fuse-ld=lld /fixture/compiler-rt/libclang_rt.osx.a"','FIND_ROOT_PATH_MODE_PROGRAM NEVER','FIND_ROOT_PATH_MODE_LIBRARY ONLY'])
      assert.ok(toolchain.includes('set(CMAKE_'+setting),setting);
    assert.ok(toolchain.includes('set(CMAKE_SHARED_LIBRARY_RUNTIME_C_FLAG "-Wl,-rpath,")'));
    assert.ok(!toolchain.includes('darwin_'+processor+'_toolchain.cmake'));
    assert.equal(fs.readlinkSync(work+'/darwin-tools-bin/lipo'),'/usr/bin/llvm-lipo-19');
    for(const [option,value] of [['path',appleEnv.MACOS_SDK_ROOT],['version','15.2']])
      assert.equal(spawnSync(work+'/darwin-tools-bin/xcrun',['--sdk','macosx','--show-sdk-'+option],
        {env:appleEnv,encoding:'utf8'}).stdout.trim(),value);
    assert.doesNotMatch(configure.path,/homebrew/);
    for(const args of [childArgs,lldbArgs])
      assert.ok(args.includes('-DCMAKE_TOOLCHAIN_FILE='+wrapper));
    const host=calls.find(c=>c.args.includes(work+'/host-tablegen') && c.args.includes('-G'));
    assert.ok(host && !host.args.some(a=>/OSX_ARCHITECTURES|TOOLCHAIN_FILE|CANGJIE_ROOT/.test(a)));
    assert.ok(host.args.includes('-DLLDB_ENABLE_CANGJIE_EXPR=OFF'));
    assert.ok(calls.some(c=>c.cmd==='tar'&&c.args.some(a=>a.includes('x86_64-unknown-linux-gnu'))));
    assert.ok(!calls.some(c=>c.cmd.startsWith(work+'/python/') || c.cmd==='dyld_info'));
    // Every host tool LLVM looks for must exist in this directory, or it builds a nested NATIVE/ tree.
    assert.ok(childArgs.includes('-DLLVM_NATIVE_TOOL_DIR='+work+'/host-tablegen/bin'));
    const hostTools=calls.find(c=>c.cmd==='cmake'&&c.args.includes('--build')&&c.args.includes(work+'/host-tablegen')).args;
    for(const name of ['llvm-tblgen','clang-tblgen','llvm-config'])assert.ok(hostTools.includes(name),name);
    for(const arg of ['DARWIN_osx_CACHED_SYSROOT='+appleEnv.MACOS_SDK_ROOT,'DARWIN_macosx_CACHED_SYSROOT='+appleEnv.MACOS_SDK_ROOT,
      'DARWIN_macosx_OVERRIDE_SDK_VERSION=15.2',
      'DARWIN_osx_ARCHS='+arch,'DARWIN_osx_BUILTIN_ARCHS='+arch,'CMAKE_LIPO=/usr/bin/llvm-lipo-19',
      'COMPILER_RT_ENABLE_IOS=OFF','COMPILER_RT_BUILD_SANITIZERS=OFF','COMPILER_RT_BUILD_BUILTINS=ON',
      'COMPILER_RT_BUILD_PROFILE=ON','COMPILER_RT_BUILD_LIBFUZZER=ON','CLANG_TABLEGEN='+work+'/host-tablegen/bin/clang-tblgen'])
      assert.ok(childArgs.includes('-D'+arg),arg);
    assert.ok(!childArgs.includes('-DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON'));
    for(const arg of ['LLDB_USE_SYSTEM_DEBUGSERVER=ON','LLDB_SKIP_DSYM=ON','LLDB_SKIP_STRIP=ON',
      'LLDB_ENABLE_PYTHON=ON','LLDB_ENABLE_SWIG=ON','LLDB_ENABLE_DYNAMIC_SCRIPTINTERPRETERS=OFF',
      'LLDB_ENABLE_CANGJIE_EXPR=OFF',
      'LLDB_PYTHON_EXT_SUFFIX=.cpython-311-darwin.so',
      'CMAKE_INSTALL_RPATH=@loader_path/../lib;@loader_path/../../python/lib',
      'Python3_EXECUTABLE='+work+'/host-python/bin/python3','Python3_INCLUDE_DIRS='+work+'/python/include/python3.11',
      'Python3_LIBRARIES='+work+'/python/lib/libpython3.11.dylib','SECURITY_FRAMEWORK:STRING=-framework Security'])
      assert.ok(lldbArgs.includes('-D'+arg),arg);
    assert.deepEqual(calls.find(c=>c.cmd==='sccache').args.slice(0,5),
      ['/usr/bin/clang++-19','--target='+triple,'-isysroot',appleEnv.MACOS_SDK_ROOT,'-stdlib=libc++']);
    const edits=calls.filter(c=>c.cmd.endsWith('/llvm-install-name-tool-19'));
    assert.deepEqual(edits.map(c=>c.args[0]),['-id','-change','-change']);
    assert.ok(calls.indexOf(edits[0])<calls.indexOf(configure));
    const signed=calls.filter(c=>c.cmd==='rcodesign').map(c=>c.args);
    assert.deepEqual(signed,arch==='arm64'?edits.map(c=>['sign',c.args.at(-1)]):[]);
    assert.equal(fs.statSync(work+'/python/lib/libpython3.11.dylib').mode&0o777,0o555);
    assert.ok(calls.some(c=>c.cmd.endsWith('/llvm-objdump-19')&&c.args.includes('--exports-trie')));
  });
}

test('build-llvm --host-tools-only passes LLDB_ENABLE_CANGJIE_EXPR=OFF without CANGJIE_ROOT',linux,t=>{
  const dir=fixture(t),src=dir+'/sources',work=dir+'/work',out=dir+'/out';
  const {child,calls}=darwinStage(dir,'build-llvm',['--host-tools-only','--sources',src,'--work',work,'--out',out],`
    if(cmd==='cmake' && args[0]==='--build'){
      for(const n of ['llvm-tblgen','clang-tblgen','llvm-config','lldb-tblgen']){
        const f=args[1]+'/bin/'+n;
        fs.mkdirSync(f.slice(0,f.lastIndexOf('/')),{recursive:true});
        fs.writeFileSync(f,n);
      }
    }
  `,{},[],'x64','linux');
  assert.equal(child.status,0,child.stderr);
  const cfg=calls.find(c=>c.cmd==='cmake'&&c.args.includes('-G'));
  assert.ok(cfg);
  assert.ok(cfg.args.includes('-DLLDB_ENABLE_CANGJIE_EXPR=OFF'),cfg.args.join(' '));
  assert.ok(cfg.args.includes('-DLLVM_ENABLE_PROJECTS=clang;lldb'),cfg.args.join(' '));
  assert.ok(!cfg.args.some(a=>/CANGJIE_ROOT|sources\/compiler/.test(a)),cfg.args.join(' '));
  for(const n of ['llvm-tblgen','clang-tblgen','llvm-config','lldb-tblgen'])
    assert.equal(fs.readFileSync(out+'/'+n,'utf8'),n);
});

test('direct LLVM/LLDB install filters and compiler-rt discovery handle Unix, Darwin and Windows layouts',t=>{
  // Binaries matching LLVM_BIN_INSTALL_PATTERN are kept; unused/byproduct binaries are excluded.
  for(const name of ['opt','llc','lld','ld.lld','ld64.lld','lld-link','wasm-ld','llvm-ar','llvm-ranlib','llvm-nm',
    'llvm-link','llvm-lto','llvm-lto2','llvm-cov','llvm-profdata','llvm-profgen','llvm-as','llvm-dis','lli',
    'llvm-addr2line','llvm-symbolizer','llvm-otool','llvm-objdump','llvm-objcopy','llvm-strip']){
    assert.equal(shouldInstallLlvmBin(name,false),true,name);
    assert.equal(shouldInstallLlvmBin(name+'.exe',true),true,name+'.exe');
  }
  for(const name of ['llvm-config','clang-format','diagtool','c-index-test','llvm-tblgen','libRemarks.so']){
    assert.equal(shouldInstallLlvmBin(name,false),false,name);
    assert.equal(shouldInstallLlvmBin(name+'.exe',true),false,name+'.exe');
  }
  for(const dll of ['libLLVM-23.1.dll','libLLVM-Foundation-23.1.dll','LLVM-23.1.dll','libclang.dll','libclang-cpp.dll','libLTO.dll'])
    assert.equal(shouldInstallLlvmBin(dll,true),true,dll);
  assert.equal(shouldInstallLlvmBin('libRemarks.dll',true),false);

  // Shared library filters preserve versioned/dylib products and exclude static archives and byproducts.
  assert.equal(shouldInstallLlvmLib('libLLVM.so.23.1',false),true);
  assert.equal(shouldInstallLlvmLib('libclang-cpp.so.23.1',false),true);
  assert.equal(shouldInstallLlvmLib('libclang.so.23.1',false),false);
  assert.equal(shouldInstallLlvmLib('libRemarks.so.23.1',false),false);
  assert.equal(shouldInstallLlvmLib('libLLVMCore.a',false),false);
  assert.equal(shouldInstallLlvmLib('libLLVM.dylib',true),true);
  assert.equal(shouldInstallLlvmLib('libclang.dylib',true),true);
  assert.equal(shouldInstallLlvmLib('libclang-cpp.23.1.dylib',true),true);
  assert.equal(shouldInstallLlvmLib('libRemarks.dylib',true),false);
  assert.equal(shouldInstallLldbLib('liblldb.so.23.1',false),true);
  assert.equal(shouldInstallLldbLib('liblldbIntelFeatures.so.23.1',false),false);
  assert.equal(shouldInstallLldbLib('liblldbCore.a',false),false);
  assert.equal(shouldInstallLldbLib('liblldb.dylib',true),true);

  // Compiler-rt archive lookup handles both legacy OS subdirs and per-target triple subdirs.
  const dir=fixture(t);
  put(dir+'/legacy/lib/clang/23/lib/linux/libclang_rt.builtins-x86_64.a','lx');
  put(dir+'/legacy/lib/clang/23/lib/linux/libclang_rt.builtins-i386.a','i386');
  put(dir+'/legacy/lib/clang/23/lib/darwin/libclang_rt.osx.a','osx');
  put(dir+'/legacy/lib/clang/23/lib/darwin/libclang_rt.profile_osx.a','prof');
  put(dir+'/legacy/lib/clang/23/lib/darwin/libclang_rt.profile_iossim.a','iossim');
  put(dir+'/pertarget/lib/clang/23/lib/x86_64-unknown-linux-gnu/libclang_rt.builtins.a','pt-lx');
  put(dir+'/pertarget/lib/clang/23/lib/x86_64-w64-windows-gnu/libclang_rt.profile.a','pt-win');
  assert.equal(findCompilerRtArchive(dir+'/legacy','builtins',sdkPlatform('linux-x64')),
    dir+'/legacy/lib/clang/23/lib/linux/libclang_rt.builtins-x86_64.a');
  assert.equal(findCompilerRtArchive(dir+'/legacy','osx',sdkPlatform('darwin-arm64')),
    dir+'/legacy/lib/clang/23/lib/darwin/libclang_rt.osx.a');
  assert.equal(findCompilerRtArchive(dir+'/legacy','profile',sdkPlatform('darwin-arm64')),
    dir+'/legacy/lib/clang/23/lib/darwin/libclang_rt.profile_osx.a');
  assert.equal(findCompilerRtArchive(dir+'/pertarget','builtins',sdkPlatform('linux-x64')),
    dir+'/pertarget/lib/clang/23/lib/x86_64-unknown-linux-gnu/libclang_rt.builtins.a');
  assert.equal(findCompilerRtArchive(dir+'/pertarget','profile',sdkPlatform('windows-x64')),
    dir+'/pertarget/lib/clang/23/lib/x86_64-w64-windows-gnu/libclang_rt.profile.a');
  assert.equal(findCompilerRtArchive(dir+'/legacy','missing',sdkPlatform('linux-x64')),null);
});

for(const [platform,arch,processor] of [['darwin-arm64','arm64','aarch64'],['darwin-x64','x86_64','x86_64']]){
  test('Linux validates the Darwin runtime without dlopen for '+platform,linux,t=>{
    const dir=fixture(t),rt=runtimeFixture(dir,platform);
    const {child,calls}=darwinStage(dir,'build-runtime',rt.args,rt.respond+`
      if(cmd.endsWith('/llvm-lipo-19'))return {status:0,stdout:'${arch}'};
      if(cmd.endsWith('/llvm-otool-19'))return {status:0,stdout:
        'cmd LC_ID_DYLIB name @rpath/libcangjie-runtime.dylib (offset 24) Load command 2 cmd LC_BUILD_VERSION platform 1 minos 12.0 ${arch==='arm64'?'Load command 3 cmd LC_CODE_SIGNATURE':''}'};
      if(cmd.endsWith('/llvm-nm-19'))return {status:0,stdout:'000000 T _CJ_MCC_HandleReturnSafepoint'};
    `,{...appleEnv,PATH:dir+'/bin'},[],'x64','linux');
    assert.equal(child.status,0,child.stderr);
    const build=calls.find(c=>c.cmd==='cmake'&&c.args.includes('-S'));
    assert.ok(build.args.includes('-DCJCJ_TARGET_PLATFORM='+platform));
    assert.ok(build.args.includes('-DCJCJ_AR=/usr/bin/llvm-ar-19'));
    assert.ok(build.args.includes('-D_cjcj_clang=/usr/bin/clang-19'));
    assert.equal(build.home,rt.sdk);
    assert.equal(build.sdk,appleEnv.MACOS_SDK_ROOT);
    assert.ok(fs.existsSync(dir+'/out/modules/'+sdkPlatform(platform).tuple+'/rt_obj.cjo'));
    assert.equal(calls.some(c=>c.cmd==='rcodesign'),arch==='arm64');
    assert.ok(!calls.some(c=>c.cmd.endsWith('/load') || c.cmd==='xcrun'));
    assert.equal(calls.at(-1).args[0],'-gU');
  });
}

test('Apple SDK packing prunes all three SDKs and unpack exports the archived version',linux,t=>{
  const dir=fixture(t),cache=dir+'/cache',github=dir+'/github';
  const versions={macosx:'15.3',iphoneos:'18.3',iphonesimulator:'18.3'};
  for(const [name,Version] of Object.entries(versions))
    put(dir+'/'+name+'/SDKSettings.json',JSON.stringify({Version}));
  for(const name of ['osx','ios','iossim'])put(dir+'/-print-resource-dir/lib/darwin/libclang_rt.'+name+'.a');
  const {child,calls}=darwinStage(dir,'setup',['apple-sdks','--dir',cache],`
    if(cmd==='xcrun')return {status:0,stdout:${JSON.stringify(dir)}+'/'+args[1]};
    if(cmd==='tar'&&env.COPYFILE_DISABLE!=='1')return {status:17};
    if(cmd==='zstd')fs.writeFileSync(args.at(-1)+'.zst','archive');
  `);
  assert.equal(child.status,0,child.stderr);
  assert.deepEqual(JSON.parse(fs.readFileSync(cache+'/sdk-versions.json')),versions);
  const copies=calls.filter(c=>c.cmd==='rsync');
  assert.equal(copies.length,3);
  for(const {args} of copies){
    for(const pattern of ['/usr/lib/swift','/usr/share','/usr/bin','/usr/libexec','*.swiftmodule',
      '*.swiftinterface','*.swiftdoc','*.abi.json','*.docc','Documentation','**/Resources/*'])
      assert.ok(args.includes('--exclude='+pattern),pattern);
    assert.ok(args.includes('--include=SDKSettings.*'));
  }
  const tar=calls.find(c=>c.cmd==='tar').args;
  assert.ok(tar.includes('--no-xattrs') && tar.includes('--no-mac-metadata'));
  assert.deepEqual(tar.slice(-5),['compiler-rt','sdk-versions.json','MacOSX.sdk','iPhoneOS.sdk','iPhoneSimulator.sdk']);
  assert.deepEqual(calls.find(c=>c.cmd==='zstd').args.slice(0,2),['-T0','-9']);
  put(cache+'/MacOSX.sdk/stale');
  const unpack=darwinStage(dir,'setup',['unpack-apple-sdks','--dir',cache],`
    const root=${JSON.stringify(cache)};
    if(cmd!=='tar'||args[1]!==root+'/apple-sdks.tar.zst'||fs.existsSync(root+'/MacOSX.sdk/stale'))
      return {status:17};
    fs.writeFileSync(root+'/sdk-versions.json',${JSON.stringify(JSON.stringify(versions))});
    for(const sdk of ['MacOSX','iPhoneOS','iPhoneSimulator']){
      fs.mkdirSync(root+'/'+sdk+'.sdk');
      fs.writeFileSync(root+'/'+sdk+'.sdk/SDKSettings.json','{}');
    }
    fs.mkdirSync(root+'/compiler-rt');
    for(const name of ['osx','ios','iossim'])fs.writeFileSync(root+'/compiler-rt/libclang_rt.'+name+'.a','rt');
  `,{GITHUB_ENV:github},[],'x64','linux');
  assert.equal(unpack.child.status,0,unpack.child.stderr);
  assert.equal(fs.readFileSync(github,'utf8'),'MACOS_SDK_ROOT='+cache+'/MacOSX.sdk\nMACOS_SDK_VERSION=15.3\n');
});

test('Darwin runtime rejects incorrect Mach-O metadata and missing exports',linux,t=>{
  for(const [bad,error] of [['arch',/expected only arm64/],['signature',/missing arm64 signature/],
    ['id',/wrong Darwin runtime install name/],['version',/expected macOS 12.0/],['symbol',/missing CJ_MCC/]]){
    const dir=fixture(t),rt=runtimeFixture(dir,'darwin-arm64');
    const {child}=darwinStage(dir,'build-runtime',rt.args,rt.respond+`
      const bad='${bad}';
      if(cmd.endsWith('/llvm-lipo-19'))return {status:0,stdout:bad==='arch'?'arm64 x86_64':'arm64'};
      if(cmd.endsWith('/llvm-otool-19'))return {status:0,stdout:
        'cmd '+(bad==='id'?'LC_LOAD_DYLIB':'LC_ID_DYLIB')+' name @rpath/libcangjie-runtime.dylib (offset 24) '+
        'Load command 2 cmd LC_BUILD_VERSION platform 1 minos '+(bad==='version'?'13.0':'12.0')+
        (bad==='signature'?'':' Load command 3 cmd LC_CODE_SIGNATURE')};
      if(cmd.endsWith('/llvm-nm-19'))return {status:0,stdout:'000000 T _CJ_MCC_HandleReturnSafepointHelper'};
    `,{...appleEnv,PATH:dir+'/bin'},[],'x64','linux');
    assert.equal(child.status,1,bad);
    assert.match(child.stderr,error,bad);
  }
});

test('Rosetta is probed before the first Intel binary runs',{skip:process.platform==='win32'},t=>{
  for(const installed of [true,false]){
    const dir=fixture(t);
    const {child,calls}=darwinStage(dir,'setup',['rosetta','--platform','darwin-x64'],`
      if(cmd==='arch')return {status:${installed} || fs.existsSync('${dir}/installed')?0:1};
      if(cmd==='softwareupdate')fs.writeFileSync('${dir}/installed','');`);
    assert.equal(child.status,0,child.stderr);
    const probe=['arch','-x86_64','/usr/bin/true'];
    assert.deepEqual(calls.map(({cmd,args})=>[cmd,...args]),
      installed?[probe]:[probe,['softwareupdate','--install-rosetta','--agree-to-license'],probe]);
  }
});

test('Apple Silicon can install Intel build dependencies before Rosetta is available',{skip:process.platform==='win32'},t=>{
  const dir=fixture(t);
  const {child,calls}=darwinStage(dir,'setup',['deps','--platform','darwin-x64','--mode','prepare'],
    "if(cmd==='brew')return {status:42};");
  assert.match(child.stderr,/brew deps .* exited 42/);
  assert.deepEqual(calls.map(c=>c.cmd),['brew']);
});

test('Rosetta setup on Linux is a repeatable no-op',linux,t=>{
  const dir=fixture(t),log=dir+'/calls';
  for(const tool of ['arch','softwareupdate'])
    put(dir+'/'+tool,'#!/bin/sh\necho called >> "$PROBE_LOG"\nexit 42\n',0o755);
  for(let i=0;i<2;i++)cli('setup',['rosetta','--platform','linux-x64'],{PATH:dir,PROBE_LOG:log});
  assert.ok(!fs.existsSync(log),'unexpected Rosetta command');
});

test('Apple Silicon stages a verified thin Intel Node payload without running it',linux,t=>{
  const dir=fixture(t),out=dir+'/node',preload=dir+'/download.mjs';
  const pins=loadPins().toolchains,stem='node-v'+pins.node+'-darwin-x64';
  put(preload,`import {registerHooks} from 'node:module';
registerHooks({resolve(specifier,ctx,next){
  if(specifier==='./lib/download.mjs') {
    const source=${JSON.stringify(`export function gitFetchCommit() {}
export async function downloadFile(url, dest, {sha256}) {
  if (url !== 'https://nodejs.org/dist/v${pins.node}/${stem}.tar.gz' ||
      dest !== '${out}.downloads/${stem}.tar.gz' ||
      sha256 !== '${pins.nodeDarwinX64Sha256}' || !/^[a-f0-9]{64}$/.test(sha256))
    throw Error('unexpected Node payload pin');
}`)};
    return next('data:text/javascript,'+encodeURIComponent(source),ctx);
  }
  return next(specifier,ctx);
}});`);
  for(const arch of ['x86_64','x86_64 arm64']){
    const {child,calls}=darwinStage(dir,'setup',['darwin-x64-node','--out',out],
      `if(cmd==='lipo')return {status:0,stdout:'${arch}'};`,{},['--import',preload]);
    assert.equal(child.status,arch==='x86_64'?0:1,child.stderr);
    if(arch!=='x86_64')assert.match(child.stderr,/node: expected only x86_64/);
    fs.unlinkSync(dir+'/calls');
    assert.deepEqual(calls.map(c=>[c.cmd,c.args[0]]),[['gtar','--version'],['gtar','-xf'],['lipo','-archs']]);
    assert.deepEqual(calls[1].args.slice(-2),['--strip-components=2',stem+'/bin/node']);
    assert.deepEqual(calls[2].args,['-archs',out+'/node']);
  }
});

test('Apple Silicon cjbind uses native Python and cjpm with the Intel SDK tuple',{skip:process.platform==='win32'},t=>{
  for(const arch of ['x86_64','arm64','x86_64 arm64']){
    const dir=fixture(t),out=dir+'/tools',sdk=dir+'/sdk',buildSdk=dir+'/arm-sdk';
    const triple='x86_64-apple-darwin';
    put(out+'.src/target/'+triple+'/release/bin/cjbind_cli');
    put(buildSdk+'/tools/bin/cjpm','arm');
    for(const rel of ['lib','modules','runtime/lib'])put(sdk+'/'+rel+'/'+macTuple+'/marker','intel');
    const {child,calls}=darwinStage(dir,'setup',['cjbind','--platform','darwin-x64','--host-sdk',sdk,
      '--build-sdk',buildSdk,'--out',out],`
      if(cmd==='uv'){
        if(fs.readFileSync(env.CANGJIE_HOME+'/tools/bin/cjpm','utf8')!=='arm')throw Error('cjpm architecture');
        if(fs.readFileSync(env.CANGJIE_HOME+'/lib/${macTuple}/marker','utf8')!=='intel')throw Error('target tuple');
      }
      if(cmd==='lipo')return {status:0,stdout:'${arch}'};`);
    assert.equal(child.status,arch==='x86_64'?0:1,child.stderr);
    if(arch!=='x86_64')assert.ok(child.stderr.includes('cjbind: expected only x86_64, got '+arch));
    const uv=calls.filter(c=>c.cmd==='uv');
    assert.deepEqual(uv.map(c=>c.args[3]),['./scripts/download.py','./scripts/cjpm.py']);
    for(const c of uv){
      assert.deepEqual(c.args.slice(0,3),['run','--python','3.13']);
      assert.ok(c.path.endsWith(':/opt/homebrew/opt/llvm@16/bin'));
    }
    assert.deepEqual(uv[1].args.slice(4),['--static','build','--cfg_verbose','-V','--target',triple]);
    assert.ok(!calls.some(c=>c.cmd==='arch'));
    assert.deepEqual(calls.at(-1).args,['-archs',out+'/cjbind']);
  }
});

test('Intel macOS builds cjbind natively without an ARM64 build SDK',{skip:process.platform==='win32'},t=>{
  const dir=fixture(t),out=dir+'/tools',sdk=dir+'/sdk';
  const uvBin=dir+'/setup-uv/bin';
  put(out+'.src/target/release/bin/cjbind_cli');
  const {child,calls}=darwinStage(dir,'setup',['cjbind','--platform','darwin-x64','--host-sdk',sdk,'--out',out],`
    if(cmd==='lipo')return {status:0,stdout:'x86_64'};`,{PATH:uvBin+':'+process.env.PATH},[],'x64');
  assert.equal(child.status,0,child.stderr);
  const uv=calls.filter(c=>c.cmd==='uv');
  assert.deepEqual(uv.map(c=>c.args[3]),['./scripts/download.py','./scripts/cjpm.py']);
  for(const c of uv){
    assert.equal(c.home,sdk);
    assert.ok(c.path.split(':').includes(uvBin),'cjbind must preserve setup-uv on PATH');
  }
  assert.deepEqual(uv[1].args.slice(4),['--static','build','--cfg_verbose','-V']);
  assert.deepEqual(calls.at(-1).args,['-archs',out+'/cjbind']);
});

test('Intel runtime loads thin runtime library without boundscheck',{skip:process.platform==='win32'},t=>{
  const dir=fixture(t),rt=runtimeFixture(dir,'darwin-x64');
  const lib=dir+'/out/runtime/lib/darwin_x86_64_cjnative';
  const python=dir+'/bin/python3';
  put(python,'',0o755);
  const {child,calls}=darwinStage(dir,'build-runtime',rt.args,rt.respond+`
    if(cmd==='lipo')return {status:0,stdout:'x86_64'};
    if(cmd==='otool')return {status:0,stdout:
      'cmd LC_ID_DYLIB name @rpath/libcangjie-runtime.dylib (offset 24) Load command 2 cmd LC_BUILD_VERSION platform 1 minos 12.0 '};
    if(cmd==='nm')return {status:0,stdout:'T _CJ_MCC_HandleReturnSafepoint'};
    if(cmd==='xcrun')return {status:0,stdout:'/fixture/MacOSX.sdk'};`,
    {PATH:dir+'/bin:'+process.env.PATH});
  assert.equal(child.status,0,child.stderr);
  assert.ok(calls[0].args.includes('-DCJCJ_TARGET_PLATFORM=darwin-x64'));
  assert.equal(fs.existsSync(lib+'/libboundscheck.dylib'),false);
  assert.deepEqual(calls.filter(c=>c.cmd==='lipo').map(c=>c.args),[
    ['-archs',lib+'/libcangjie-runtime.dylib']]);
  const probes=calls.filter(c=>c.cmd==='arch');
  assert.deepEqual(probes[0].args,['-x86_64','/usr/bin/true']);
  assert.deepEqual(probes[1].args.slice(0,2),['-x86_64',python]);
  assert.deepEqual(probes[1].args.slice(-2),[lib+'/libcangjie-runtime.dylib','CJ_MCC_HandleReturnSafepoint']);
});

test('driver toolchains omit boundscheck link arguments',()=>{
  const driverDir=path.join(repo,'packages/driver/src');
  const toolchains=['Android_CJNATIVE.cj','Darwin_CJNATIVE.cj','IOS_CJNATIVE.cj',
    'Linux_CJNATIVE.cj','MinGW_CJNATIVE.cj','Ohos_CJNATIVE.cj','Wasm_CJNATIVE.cj'];
  for(const file of toolchains){
    const text=fs.readFileSync(path.join(driverDir,file),'utf8');
    assert.equal(/boundscheck/i.test(text),false,file+' still references boundscheck');
  }
});

// Expectations from the pinned compiler toolchains and std/build.py.
const crossRows=[
  ['android-aarch64','linux_android_aarch64_cjnative','aarch64-linux-android23','android_aarch64'],
  ['ohos-aarch64','linux_ohos_aarch64_cjnative','aarch64-linux-ohos','ohos_aarch64_clang'],
  ['ohos-x86_64','linux_ohos_x86_64_cjnative','x86_64-linux-ohos','ohos_x86_64_clang'],
  ['ios-aarch64','ios_aarch64_cjnative','arm64-apple-ios11','ios_arm64'],
  ['ios-simulator-aarch64','ios_simulator_aarch64_cjnative','arm64-apple-ios11-simulator','ios_simulator_arm64'],
  ['ios-simulator-x86_64','ios_simulator_x86_64_cjnative','x86_64-apple-ios11-simulator','ios_simulator_x86_64'],
];
function parseYaml(file){
  const result=spawnSync('/usr/bin/python3',['-c','import json,sys,yaml; print(json.dumps(yaml.safe_load(sys.stdin)))'],
    {input:fs.readFileSync(path.join(repo,file)),encoding:'utf8'});
  assert.equal(result.status,0,result.stderr);return JSON.parse(result.stdout);
}
function releaseJobs(){return parseYaml('.github/workflows/release.yml').jobs;}
function releaseHosts(){return parseYaml('.github/workflows/release-host-sdk.yml');}
const setupRunner='./.github/actions/setup-runner';

test('release produces exactly one overlay for every package dependency',linux,async ()=>{
  const workflow=releaseJobs(),{plan,'stage2-linux':stage2Linux,'host-sdk-linux-x64':coreLinuxX64,'host-sdk-linux-aarch64':coreLinuxArm64,'host-sdk-windows-x64':coreWin,'host-sdk-core-darwin':coreDarwin,'host-sdk-extras-linux-x64':extrasLinuxX64,'host-sdk-extras-linux-aarch64':extrasLinuxArm64,'host-sdk-extras-windows-x64':extrasWin,'host-sdk-extras-darwin':extrasDarwin,'cross-std-linux':cross,'cross-std-darwin':crossDarwin,'package-windows-native':pkg}=workflow;
  assert.ok(plan?.steps.some(s=>s.run?.includes('build/release-plan.mjs')));
  assert.ok(stage2Linux&&!workflow['stage2-darwin']&&coreLinuxX64&&coreLinuxArm64&&coreWin&&coreDarwin&&extrasLinuxX64&&extrasLinuxArm64&&extrasWin&&extrasDarwin&&cross&&crossDarwin);
  // Packaging is split per upstream family; each family needs only its own producers.
  const packageNeeds={
    'package-windows-native':['host-sdk-extras-stdx-windows-x64','host-sdk-extras-tools-windows-x64','plan'],
    'package-windows-cross':['cross-std-linux','cross-std-linux-from-core','host-sdk-extras-linux-x64','host-sdk-extras-stdx-windows-x64','host-sdk-extras-tools-windows-x64','plan'],
    'package-linux-x64':['cross-std-linux','cross-std-linux-from-core','host-sdk-extras-linux-x64','host-sdk-windows-x64','plan'],
    'package-linux-aarch64':['host-sdk-extras-linux-aarch64','host-sdk-windows-x64','plan'],
    'package-darwin':['apple-sdks-pack','apple-sdks-probe','cross-std-darwin','cross-std-darwin-from-core','cross-std-linux','cross-std-linux-from-core','host-sdk-extras-darwin','plan'],
    'package-darwin-native':['apple-sdks-pack','apple-sdks-probe','host-sdk-extras-darwin','plan'],
    'package-darwin-x64':['apple-sdks-pack','apple-sdks-probe','host-sdk-extras-darwin-x64','plan'],
  };
  for(const [name,needs] of Object.entries(packageNeeds)){
    const job=workflow[name];
    assert.deepEqual([...job.needs].sort(),needs,name);
    assert.equal(job.strategy.matrix,`\${{ fromJSON(needs.plan.outputs.package_${name.slice('package-'.length).replaceAll('-','_')}_matrix) }}`,name);
    if(name.startsWith('package-darwin')){
      assert.equal(job.env.TARGETS,name==='package-darwin'?'${{ join(matrix.targets, \',\') }}':'${{ matrix.key }}',name);
      assert.deepEqual(job.steps,workflow['package-darwin'].steps,name);
      assert.equal(job.env.CROSS,pkg.env.CROSS,name);
      assert.equal(job.env.CROSS_RUN_IDS,pkg.env.CROSS_RUN_IDS,name);
      assert.ok(job.steps.some(s=>/for target in "\$\{targets\[@\]\}"; do/.test(s.run??'')),name);
    }else{
      assert.deepEqual(job.steps,pkg.steps,name);
      assert.deepEqual(job.env,pkg.env,name);
    }
  }
  assert.equal(workflow.package,undefined,'no global package barrier');
  assert.equal(workflow['package-non-darwin'],undefined,'no non-darwin package barrier');
  const fullPlan=computeReleasePlan({mode:'publish-release',prepareRunId:'12345'});
  const wasm=['wasm32-wasi','wasm32-wasip2','wasm32-wasip3','wasm32-js'];
  assert.deepEqual(fullPlan.cross_matrix.include.flatMap(r=>r.targets).sort(),[...crossRows.map(([t])=>t),...wasm].sort());
  const hosts=fullPlan.extras_matrix.include.map(r=>r.platform);
  const hostSdkCore=parseYaml('.github/workflows/release-host-sdk.yml').jobs['host-sdk-core'];
  const producers=[];
  for(const [platform,job,condition] of [
    ['windows-x64',hostSdkCore,"inputs.platform == 'windows-x64'"],
    ['linux-x64',extrasLinuxX64,"env.PLATFORM == 'linux-x64'"],
  ]){
    const upload=job.steps.find(s=>s.with?.name==='cross-std-'+platform);
    assert.equal(upload?.if,condition);assert.match(upload.uses,/actions\/upload-artifact@/);
    const flag=platform==='windows-x64'?'--windows-overlay':'--linux-overlay';
    const pack=job.steps.find(s=>s.run?.includes(flag));
    assert.equal(pack?.if,condition);
    assert.equal(pack.run,'node build/setup.mjs pack '+flag+' --archive '+upload.with.path+' --dir ../host-sdk --zstd');
    assert.equal(upload.with.path,'cross.tar');assert.ok(hosts.includes(platform));
    producers.push(platform);
  }
  assert.equal(extrasWin.steps.find(s=>s.with?.name==='cross-std-windows-x64'),undefined,'windows overlay published from host-sdk-core, not extras');
  const uploads=cross.steps.filter(s=>s.uses?.startsWith('actions/upload-artifact@'));
  assert.deepEqual(uploads,crossDarwin.steps.filter(s=>s.uses?.startsWith('actions/upload-artifact@')));
  // The planner gives every target its own leg, so one upload is sufficient.
  assert.equal(uploads.length,1);
  assert.equal(uploads[0].with.name,'cross-std-${{ matrix.targets[0] }}');
  for(const {targets,host:platform} of fullPlan.cross_matrix.include){
    assert.ok(hosts.includes(platform));
    assert.equal(targets.length,1);
    const expression='${{ matrix.targets[0] }}';
    assert.equal(uploads[0].with.name,'cross-std-'+expression);
    assert.equal(uploads[0].with.path,'cross-artifacts/'+expression+'/cross.tar');
    assert.equal(uploads[0].if,undefined);
    producers.push(targets[0]);
  }
  const expected={
    'linux-x64':['windows-x64'],'linux-arm64':['windows-x64'],'win32-x64':[],'darwin-arm64':[],'darwin-x64':[],
    'linux-x64-android':['android-aarch64'],'darwin-arm64-android':['android-aarch64'],'win32-x64-android':['android-aarch64','linux-x64'],
    'linux-x64-wasm':wasm,'darwin-arm64-wasm':wasm,'win32-x64-wasm':wasm,
    'linux-x64-ohos':['ohos-aarch64','ohos-x86_64','windows-x64'],'darwin-arm64-ohos':['ohos-aarch64'],
    'win32-x64-ohos':['ohos-aarch64','ohos-x86_64'],'darwin-arm64-ios':['ios-aarch64','ios-simulator-aarch64','ios-simulator-x86_64'],
  };
  assert.deepEqual(RELEASE_TARGETS.map(p=>p.key).sort(),Object.keys(expected).sort());
  assert.deepEqual([...new Set(Object.values(expected).flat())].sort(),producers.sort());
  for(const p of RELEASE_TARGETS){assert.ok(hosts.includes(p.host)||workflow['host-sdk-extras-'+p.host]?.env.PLATFORM===p.host&&workflow['host-sdk-extras-'+p.host].steps.some(s=>s.with?.name==='host-sdk-${{ env.PLATFORM }}'&&s.uses?.includes('upload-artifact')),p.key);assert.deepEqual(p.cross,expected[p.key],p.key);}
  assert.equal(pkg.env.CROSS,'${{ join(matrix.cross, \',\') }}');
  assert.equal(pkg.env.CROSS_RUN_IDS,'${{ needs.plan.outputs.cross_run_ids }}');
  const download=pkg.steps.find(s=>/^node build\/ci\.mjs overlays$/m.test(s.run??''));
  assert.ok(download,'package must fetch overlays through build/ci.mjs overlays');
  assert.equal(download.env.GH_TOKEN,'${{ github.token }}');
  // Drive the real downloader with every planned package row: exactly one cross-std-<dep> per dependency.
  for(const row of fullPlan.package_matrix.include){
    const calls=[],extracted=[];
    const plan=await downloadOverlays({cross:row.cross.join(','),runIds:JSON.stringify(fullPlan.cross_run_ids),currentRunId:'999',
      gh:args=>calls.push(args),extract:(archive,dir)=>extracted.push([archive,dir])});
    assert.deepEqual(plan.map(p=>p.target),row.cross,row.key);
    assert.deepEqual(calls,row.cross.map(t=>['run','download','999','--name','cross-std-'+t,'--dir',path.join('../downloads',t)]),row.key);
    assert.deepEqual(extracted,row.cross.map(t=>[path.join('../downloads',t,'cross.tar'),path.join('../overlays',t)]),row.key);
  }
  // Verify multi-overlay downloads execute concurrently via Promise.all.
  let inFlight=0,maxInFlight=0;
  await downloadOverlays({
    cross:'ohos-aarch64,ohos-x86_64,windows-x64',
    runIds:JSON.stringify({}),
    currentRunId:'999',
    gh:async ()=>{inFlight++;if(inFlight>maxInFlight)maxInFlight=inFlight;await new Promise(r=>setTimeout(r,20));inFlight--;},
    extract:()=>{},
  });
  assert.ok(maxInFlight>=3,`expected parallel overlay downloads, got maxInFlight=${maxInFlight}`);
});

test('release fetches cross compiler inputs only for native std targets and stdx only for wasm32',linux,t=>{
  const dir=fixture(t),jobs=releaseJobs(),steps=jobs['cross-std-linux'].steps,cwd=dir+'/checkout';
  assert.deepEqual(jobs['cross-std-darwin'].steps,steps);
  assert.deepEqual(jobs['cross-std-linux-from-core'].steps,steps);
  assert.deepEqual(jobs['cross-std-darwin-from-core'].steps,steps);
  fs.mkdirSync(cwd);put(dir+'/stage2/llvm.ref','selected-llvm');
  const script=steps.filter(s=>s.run?.includes('build/setup.mjs sources')||
    ['Install cross SDK','Build cross runtime and stdlib'].includes(s.name)).map(s=>s.run).join('\n');
  for (const target of ['wasm32-wasip2','wasm32-wasip3'])
    put(dir+'/cross/lib/'+target.replace('-','_')+'_cjnative/wasm-toolchain.id','cjw2-fixture');
  // Execute the actual bash branches; intercept only the external producers.
  const plan=computeReleasePlan({bootstrap:'full'});
  assert.equal(plan.cross_darwin_matrix.include.length,3);
  for(const {targets,kind} of plan.cross_matrix.include){
    assert.equal(targets.length,1);
    const target=targets[0];
    const result=spawnSync('bash',['-eu','-c',`node(){ printf '%s\\037' "$@"; printf '\\n'; }\n`+script],
      {cwd,env:{...process.env,TARGET:target,KIND:kind},encoding:'utf8'});
    assert.equal(result.status,0,result.stderr);
    const calls=result.stdout.trimEnd().split('\n').map(line=>line.split('\x1f').slice(0,-1));
    const [sources,...builds]=calls,native=kind!=='wasi';
    assert.equal(sources[1],'sources');
    assert.deepEqual(sources[sources.indexOf('--repos')+1].split(',').sort(),
      ['std','cjcjRuntime','pcre2',...(native?['compiler','llvm','flatbuffers']:['stdx'])].sort());
    assert.deepEqual(sources.flatMap((v,i)=>v==='--override'?[sources[i+1]]:[]),native?['llvm=selected-llvm']:[]);
    assert.deepEqual(builds,[
      /wasip[23]$/.test(target)
        ? ['build/setup.mjs','cross-sdk','--kind','wasip2','--sdk','../stage2','--out','../cross-sdk']
        : ['build/setup.mjs','cross-sdk','--kind',kind,'--out','../cross-sdk'],
      ['build/build-runtime.mjs','--sdk','../stage2','--host-sdk','../seed-host','--cross',target,'--sources','../src','--out','../runtime'],
      ['build/build-stdlib.mjs','--sdk','../stage2','--cross',target,'--sources','../src','--runtime','../runtime','--out','../cross',
        ...(native?['--include','../src/compiler/include']:[])],
      ...(native?[]:[['build/build-extras.mjs','--only','stdx','--target',target,'--sdk','../stage2','--cjpm-sdk','../cjpm-host','--sources','../src','--out','../cross']]),
      ['build/setup.mjs','pack','--dereference','--archive',`cross-artifacts/${target}/cross.tar`,'--dir','../cross'],
    ]);
  }
});

test('Windows overlay contains only physical tuple files and both root FFI libraries',linux,t=>{
  const root=fixture(t),sdk=root+'/sdk',out=root+'/unpacked',tuple='windows_x86_64_cjnative';
  const files=['modules/'+tuple+'/std/std.core.cjo','runtime/lib/'+tuple+'/runtime.dll','lib/'+tuple+'/std.a','lib/libstdFFI.dll','lib/libstdFFI.dll.a'];
  for(const rel of files){put(sdk+'/private/'+path.basename(rel),rel);fs.mkdirSync(path.dirname(sdk+'/'+rel),{recursive:true});
    fs.symlinkSync(path.relative(path.dirname(sdk+'/'+rel),sdk+'/private/'+path.basename(rel)),sdk+'/'+rel);}
  put(sdk+'/lib/unrelated');put(sdk+'/modules/other/mod');
  cli('setup',['pack','--windows-overlay','--archive',root+'/cross.tar','--dir',sdk]);
  cli('setup',['unpack','--archive',root+'/cross.tar','--dir',out]);
  const entries=fs.readdirSync(out,{recursive:true}).filter(f=>!fs.lstatSync(path.join(out,f)).isDirectory());
  assert.deepEqual(entries.sort(),files.sort());
  for(const rel of files){assert.ok(fs.lstatSync(out+'/'+rel).isFile(),rel);assert.equal(fs.readFileSync(out+'/'+rel,'utf8'),rel);}
});

test('cross tar materializes chained pcre2 links only when dereference is selected',linux,t=>{
  const root=fixture(t),sdk=root+'/sdk';put(sdk+'/libpcre2-8.so.0.12','target bytes');
  fs.symlinkSync('libpcre2-8.so.0.12',sdk+'/libpcre2-8.so.0');fs.symlinkSync('libpcre2-8.so.0',sdk+'/libpcre2-8.so');
  for(const follow of [false,true]){
    const out=root+'/out-'+follow,archive=out+'.tar';
    cli('setup',['pack',...(follow?['--dereference']:[]),'--archive',archive,'--dir',sdk]);
    cli('setup',['unpack','--archive',archive,'--dir',out]);
    for(const name of ['libpcre2-8.so','libpcre2-8.so.0']){
      assert.equal(fs.lstatSync(out+'/'+name).isSymbolicLink(),!follow);assert.equal(fs.readFileSync(out+'/'+name,'utf8'),'target bytes');
    }
  }
});

const sdkHeader='class AttributeInfo {}; // SDK\n';
function crossStage(t,row,{header='compiler',withAst=true}={}){
  const [target,tuple,triple,name]=row,ios=target.startsWith('ios-'),android=target.startsWith('android-');
  const {dir,src,sdk,rt,out}=stdlibFixture(t,tuple,ios?'.dylib':'.so',withAst);
  const include=src+'/compiler/include',rel='/cangjie/CHIR/IR/AttributeInfo.h';
  if(header==='compiler')put(include+rel,'namespace Cangjie::CHIR { class AttributeInfo {}; }');
  if(header==='declaration')put(include+rel,'class AttributeInfo;');
  put(sdk+'/include'+rel,sdkHeader);
  const bin=dir+'/bin',ndk=dir+'/NDK',ohos=dir+'/Harmony SDK',xcode=dir+'/Xcode Toolchain';
  const pre=ndk+'/toolchains/llvm/prebuilt/linux-x86_64';
  const tool=ios?xcode+'/bin':android?pre+'/bin':ohos+'/native/llvm/bin';
  const id=target.includes('simulator')?'iphonesimulator':'iphoneos';
  const sysroot=ios?dir+'/SDKs/'+id+'.sdk':android?pre+'/sysroot':ohos+'/native/sysroot';
  const resource=dir+'/clang resource/21';
  put(bin+'/xcrun',`#!/bin/sh
set -eu
case "$3" in
--show-sdk-path) echo "$FIXTURE/SDKs/$2.sdk";;
--find) echo "$FIXTURE/Xcode Toolchain/bin/$4";;
*) exit 3;;
esac\n`,0o755);
  put(tool+'/clang','#!/bin/sh\n[ "$1" = -print-resource-dir ] && echo "$RESOURCE"\n',0o755);
  // Run CMake and Ninja without target compilers. Each toolchain selects a
  // distinct install tuple. Capture effective variables after toolchain inclusion.
  const original=src+'/compiler/cmake/'+name+'_toolchain.cmake';
  put(original,`set(tuple ${tuple})\n`+(ios?'set(CMAKE_IOS_SDK_ROOT /old/17.5.sdk)\nset(CMAKE_OSX_SYSROOT /old/17.5.sdk)\n':''));
  const keys=['tuple','CMAKE_IOS_SDK_ROOT','CMAKE_OSX_SYSROOT','CMAKE_OSX_ARCHITECTURES','CMAKE_C_COMPILER','CMAKE_CXX_COMPILER',
    'CMAKE_AR','CMAKE_RANLIB','CANGJIE_TARGET_TOOLCHAIN','CANGJIE_TARGET_SYSROOT','CMAKE_C_COMPILER_TARGET','CMAKE_CXX_COMPILER_TARGET',
    'CMAKE_TRY_COMPILE_PLATFORM_VARIABLES','CMAKE_ANDROID_NDK','CMAKE_ANDROID_API','CANGJIE_CJNATIVE_SOURCE_DIR','FLATBUFFERS_BUILD_FLATC'];
  const project='cmake_minimum_required(VERSION 3.16)\nproject(fixture LANGUAGES NONE)\n'+
    'file(WRITE ${CMAKE_BINARY_DIR}/effective "'+keys.map(k=>k+'=${'+k+'}\\n').join('')+
    launcherNames.map(k=>k+'=$ENV{'+k+'}\\n').join('')+'hostSDK=$ENV{SDKROOT}\\n")\n';
  // The pinned compiler tries to clone and configure boundscheck even for AST-only builds.
  put(src+'/compiler/CMakeLists.txt',project+`set(CANGJIE_CODEGEN_CJNATIVE_BACKEND ON)
set(BOUNDSCHECK \${CMAKE_SOURCE_DIR}/third_party/boundscheck)
if(NOT EXISTS \${BOUNDSCHECK})
    message(FATAL_ERROR "unexpected boundscheck download")
endif()
configure_file(
    \${CMAKE_SOURCE_DIR}/third_party/cmake/BoundsCheck.cmake
    \${BOUNDSCHECK}/CMakeLists.txt
    COPYONLY
)
if(CANGJIE_CODEGEN_CJNATIVE_BACKEND)
    add_subdirectory(third_party/boundscheck)
endif()
add_subdirectory(src)
`);
  put(src+'/compiler/third_party/cmake/BoundsCheck.cmake',`foreach(name memset_s snprintf_s vsnprintf_s secureprintoutput_a)
    if(NOT EXISTS \${CMAKE_CURRENT_SOURCE_DIR}/src/\${name}.c)
        message(FATAL_ERROR "missing boundscheck source \${name}.c")
    endif()
endforeach()
`);
  put(src+'/flatbuffers/CMakeLists.txt',project);
  put(src+'/compiler/src/CMakeLists.txt',`add_custom_target(cangjie-ast-support COMMAND "\${CMAKE_COMMAND}" -E copy "\${CMAKE_CURRENT_SOURCE_DIR}/marker" libcangjie-ast-support.a)
install(FILES "\${CMAKE_CURRENT_BINARY_DIR}/libcangjie-ast-support.a" DESTINATION lib/\${tuple})\n`);
  put(src+'/compiler/src/marker','AST '+target);
  const stdlib=src+'/std',link=out+'.work/sdk/modules/'+tuple;
  fs.appendFileSync(stdlib+'/build.py',`if sys.argv[1]=='build':
 link=pathlib.Path(os.environ['CANGJIE_HOME'])/'modules'/'${tuple}'
 pathlib.Path('module-path').write_text(str(link.resolve()) if link.is_dir() and link.is_symlink() else 'missing')
 assert all(os.environ[key] == value for key, value in ${JSON.stringify(mockLaunchers)}.items())
`);
  const args=['--platform',ios?'darwin-arm64':'linux-x64','--cross',target,'--sources',src,'--runtime',rt,'--sdk',sdk,'--out',out];
  if(header!=='omitted')args.push('--include','src/compiler/include');
  const child=spawnSync(process.execPath,[...hardware(dir,16,4),path.join(repo,'build/build-stdlib.mjs'),...args],{cwd:dir,encoding:'utf8',
    env:{...process.env,...noHeap,...mockLaunchers,PATH:bin+':'+process.env.PATH,FIXTURE:dir,RESOURCE:resource,ANDROID_NDK_ROOT:ndk,OHOS_SDK_HOME:ohos,
      SDKROOT:'/inherited-sdk',CMAKE_TOOLCHAIN_FILE:'/inherited-toolchain'}});
  const log=stdlib+'/calls.jsonl',calls=fs.existsSync(log)?fs.readFileSync(log,'utf8').trim().split('\n').map(JSON.parse):[];
  return {child,calls,stdlib,out,sdk,include,tool,sysroot,resource,ndk,ios,android,link};
}

test('six cross targets reject omitted, missing and declaration-only compiler headers before clean',linux,t=>{
  for(const row of crossRows)for(const header of ['omitted','missing','declaration']){
    const {child,calls}=crossStage(t,row,{header});
    assert.deepEqual(calls,[],row[0]+' '+header+' reached build.py');
    assert.equal(child.status,1,child.stderr);
    assert.match(child.stderr,header==='omitted'?/--include requires a compiler include directory/:
      header==='missing'?/ENOENT.*AttributeInfo\.h/:/defining class AttributeInfo/);
  }
});

for(const row of crossRows){
  const [target,tuple,triple]=row;
  test('cross std builds and installs the selected target: '+target,linux,t=>{
    const {child,calls,stdlib,out,sdk,include,tool,sysroot,resource,ndk,ios,android,link}=crossStage(t,row);
    assert.equal(child.status,0,child.stderr+child.stdout);
    assert.deepEqual(calls.map(args=>args[0]),['clean','build','install']);
    const build=calls[1];
    assert.deepEqual(build.filter(arg=>arg.startsWith('--build-args=')),[
      ...(target.startsWith('ohos-')?['--build-args=--cfg=arkts_interop=on']:[]),'--build-args=--warn-off=deprecated',
    ]);
    assert.equal(build[build.indexOf('--jobs')+1],'4');
    assert.equal(fs.readFileSync(stdlib+'/build.heap','utf8'),'3072MB');
    assert.deepEqual(build.filter(v=>v.startsWith('--include=')),['--include='+include]);
    for(const [arg,value] of [['--target',target],['--target-toolchain',tool],['--target-sysroot',sysroot]])assert.equal(build[build.indexOf(arg)+1],value);
    const libs=build.filter(v=>v.startsWith('--target-lib=')).map(v=>v.slice(13));
    const rt=path.dirname(sdk)+'/R',source=path.dirname(include)+'/..';
    assert.deepEqual(libs,[rt+'/runtime/lib/'+tuple,rt+'/lib/'+tuple,
      ...(ios?[resource+'/lib/darwin']:android?[]:[resource+'/lib/'+triple,path.dirname(tool)+'/lib/'+triple])]);
    const moduleDir=stdlib+'/build/build-libs-'+triple+'/modules/'+tuple;
    assert.equal(fs.readFileSync(stdlib+'/module-path','utf8'),moduleDir);assert.equal(fs.realpathSync(link),moduleDir);
    for(const root of [out+'.work/sdk',out])assert.equal(fs.readFileSync(root+'/lib/'+tuple+'/libcangjie-ast-support.a','utf8'),'AST '+target);
    assert.equal(fs.readFileSync(out+'/modules/'+tuple+'/std/std.ast.cjo','utf8'),'std');
    assert.equal(fs.readFileSync(sdk+'/include/cangjie/CHIR/IR/AttributeInfo.h','utf8'),sdkHeader);
    const ast=out+'.work/ast.build';
    assert.ok(fs.existsSync(ast+'/third_party/boundscheck/cmake_install.cmake'),'boundscheck rules were not configured');
    assert.equal(fs.existsSync(path.dirname(include)+'/third_party/boundscheck'),false);
    assert.equal(fs.readFileSync(out+'.work/ast.source/CMakeLists.txt','utf8'),fs.readFileSync(path.dirname(include)+'/CMakeLists.txt','utf8'));
    for(const loc of [ast,ast+'/third_party/flatbuffers-prefix/src/flatbuffers-build']){
      const defs=Object.fromEntries(fs.readFileSync(loc+'/effective','utf8').trimEnd().split('\n').map(line=>line.split('=')));
      const expected={tuple,CMAKE_C_COMPILER:tool+'/clang',CMAKE_CXX_COMPILER:tool+'/clang++',CMAKE_AR:tool+(ios?'/ar':'/llvm-ar'),
        CMAKE_RANLIB:tool+(ios?'/ranlib':'/llvm-ranlib'),CANGJIE_TARGET_TOOLCHAIN:tool,CANGJIE_TARGET_SYSROOT:sysroot,hostSDK:'',...mockLaunchers};
      if(ios)Object.assign(expected,{CMAKE_IOS_SDK_ROOT:sysroot,CMAKE_OSX_SYSROOT:sysroot,CMAKE_OSX_ARCHITECTURES:triple.split('-')[0]});
      if(android)Object.assign(expected,{CMAKE_ANDROID_API:'23',CMAKE_ANDROID_NDK:ndk});
      else Object.assign(expected,{CMAKE_C_COMPILER_TARGET:triple,CMAKE_CXX_COMPILER_TARGET:triple});
      for(const [k,v] of Object.entries(expected))assert.equal(defs[k],v,k+' @ '+loc);
      assert.equal(loc===ast?defs.CANGJIE_CJNATIVE_SOURCE_DIR:defs.FLATBUFFERS_BUILD_FLATC,loc===ast?path.resolve(source,'llvm'):'OFF');
      for(const k of ['CANGJIE_TARGET_TOOLCHAIN','CANGJIE_TARGET_SYSROOT',...(android?['CMAKE_ANDROID_NDK','CMAKE_ANDROID_API']:[])])
        assert.ok(defs.CMAKE_TRY_COMPILE_PLATFORM_VARIABLES.split(';').includes(k),k+' in compiler probes');
    }
  });
}
test('cross install rejects a missing std.ast module for each native target',linux,t=>{
  for(const row of crossRows){
    const {child,calls}=crossStage(t,row,{withAst:false});
    assert.deepEqual(calls.map(args=>args[0]),['clean','build','install']);assert.equal(child.status,1,child.stderr);
    assert.match(child.stderr,/ENOENT.*std\.ast\.cjo/);
  }
});

test('manual WASI builds core and package native sources without bounds or compiler sources',linux,t=>{
  const dir=fixture(t),src=dir+'/src',sdk=dir+'/sdk',rt=dir+'/rt',out=dir+'/out',tuple='wasm32_wasi_cjnative';
  const core=src+'/std/libs/std/core',bin=sdk+'/third_party/llvm/bin';
  put(core+'/core.cj','package std.core');put(core+'/native/typetemplate.c');
  put(core+'/native/string.c');put(src+'/pcre2/p.h');
  put(src+'/std/libs/std/convert/convert.cj','package std.convert');
  put(src+'/std/libs/std/convert/native/format.c');
  put(dir+'/sysroot/marker');put(rt+'/runtime/lib/'+tuple+'/libcangjie-runtime.a','runtime');
  put(sdk+'/bin/cjc','#!/bin/sh\n[ "$cjHeapSize/$CANGJIE_BUILD_JOBS" = 3072MB/4 ] || exit 43\nfor a do case "$a" in --output=*) f=${a#*=}; echo core > "$f"; echo mod > "$f.cjo"; exit 0;; esac; done; exit 1\n',0o755);
  put(bin+'/clang','#!/bin/sh\nwhile [ "$1" != -o ]; do shift; done; echo obj > "$2"\n',0o755);
  put(bin+'/llvm-ar','#!/bin/sh\ntest -s "$2"\n',0o755);
  put(dir+'/cache wrapper',`#!/bin/sh
printf '%s\\n' "$*" >> "${dir}/launch.log"
exec "$@"
`,0o755);
  cli('build-stdlib',['--cross','wasm32-wasi','--sources',src,'--runtime',rt,'--sdk',sdk,'--out',out],{
    ...noHeap,CJCJ_WASI_SYSROOT:dir+'/sysroot',CMAKE_C_COMPILER_LAUNCHER:dir+'/cache wrapper',
  },hardware(dir,16,4));
  const commands=fs.readFileSync(dir+'/launch.log','utf8').trim().split('\n');
  assert.equal(commands.length,3);
  assert.ok(commands.every(command=>command.includes('/third_party/llvm/bin/clang --target=wasm32-wasi ')));
  assert.ok(commands.every(command=>!command.includes('-emit-llvm') && !command.includes('typetemplate.ll')));
  assert.doesNotMatch(commands.join('\n'),/bounds|bc_.*\.o/);
  assert.ok(commands[0].includes('-c ') && commands[0].includes('typetemplate.c') && commands[0].includes('-o typetemplate.o'));
  assert.ok(commands[1].includes('string.c') && commands[1].includes('-o string.o'));
  assert.ok(commands[2].includes('format.c') && commands[2].endsWith('/format.o'));
  assert.equal(fs.readFileSync(out+'/modules/'+tuple+'/std/std.core.cjo','utf8'),'mod\n');
  assert.match(fs.readFileSync(out+'/lib/'+tuple+'/wasm-toolchain.id','utf8'),/^cjw2-[0-9a-f]{32}\n$/);
});

for(const os of ['wasi','js']){
  test('Wasm std stage installs the '+os+' default and threaded libraries',linux,t=>{
    const dir=fixture(t),src=dir+'/src',sdk=dir+'/sdk',rt=dir+'/rt',out=dir+'/out';
    const profile='wasm32-'+os,tuple='wasm32_'+os+'_cjnative',stdlib=src+'/std';
    put(src+'/pcre2/p.h');
    put(stdlib+'/cmake/wasm32_toolchain.cmake','set(CMAKE_SYSTEM_NAME Generic)\n');
    put(stdlib+'/CMakeLists.txt',[
      'cmake_minimum_required(VERSION 3.16)','project(guest NONE)',
      'if(NOT TRIPLE STREQUAL "'+profile+'")','message(FATAL_ERROR "wrong guest")','endif()',
      'if(NOT IS_DIRECTORY "$ENV{CANGJIE_HOME}/modules/'+tuple+'")',
      'message(FATAL_ERROR "missing compiler module directory")','endif()',
      'install(FILES std.core.cjo DESTINATION modules/'+tuple+'/std)',
      'if(CANGJIE_BUILD_ARGS MATCHES "--wasm-threads")','set(mode threads)','else()','set(mode default)','endif()',
      'file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/libcangjie-std-core.a" "${mode}")',
      'install(FILES "${CMAKE_CURRENT_BINARY_DIR}/libcangjie-std-core.a" DESTINATION lib/'+tuple+')',
    ].join('\n'));
    put(stdlib+'/std.core.cjo',profile);
    put(dir+'/sysroot/lib/wasm32-wasi-threads/libc.a','threaded libc');
    const archive='runtime/lib/'+tuple+'/libcangjie-runtime.a';
    put(rt+'/'+archive,'default');put(rt+'/install-ON/'+archive,'threads');
    put(rt+'/modules/'+tuple+'/rt_wasm.cjo','default module');
    put(rt+'/install-ON/modules/'+tuple+'/rt_wasm.cjo','threads module');
    put(sdk+'/third_party/llvm/bin/llvm-ar','#!/bin/sh\ntest -s "$2"\n',0o755);
    cli('build-stdlib',['--cross',profile,'--sources',src,'--runtime',rt,'--sdk',sdk,'--out',out],
      {...noHeap,CJCJ_WASI_SYSROOT:dir+'/sysroot'},hardware(dir,16,4));
    assert.equal(fs.readFileSync(out+'/modules/'+tuple+'/std/std.core.cjo','utf8'),profile);
    assert.equal(fs.readFileSync(out+'/lib/'+tuple+'/libcangjie-std-core.a','utf8'),'default');
    assert.equal(fs.readFileSync(out+'/install-ON/lib/'+tuple+'/libcangjie-std-core.a','utf8'),'threads');
    assert.equal(fs.readFileSync(out+'/'+archive,'utf8'),'default');
    assert.equal(fs.readFileSync(out+'/install-ON/'+archive,'utf8'),'threads');
    for (const [prefix, mode] of [['', 'default'], ['install-ON/', 'threads']]) {
      assert.equal(fs.readFileSync(out+'/'+prefix+'modules/'+tuple+'/rt_wasm.cjo','utf8'),mode+' module');
      assert.equal(fs.readFileSync(out+'/'+prefix+'lib/'+tuple+'/libcangjie-runtime.a','utf8'),mode);
    }
    assert.match(fs.readFileSync(out+'/lib/'+tuple+'/wasm-toolchain.id','utf8'),/^cjw2-[0-9a-f]{32}\n$/);
    if(os==='js')assert.equal(fs.readFileSync(path.join(out,'install-ON',path.dirname(archive),'libc.a'),'utf8'),'threaded libc');
    assert.equal(fs.existsSync(out+'/tools/wasm/run_wasi.mjs'),os==='wasi');
  });
}

test('Homebrew follows the installed brew under x64 Node',t=>{
  const exists=fs.existsSync;
  t.mock.method(fs,'existsSync',file=>file==='/opt/homebrew/bin/brew'||exists(file));
  const arch=Object.getOwnPropertyDescriptor(process,'arch');
  try {
    Object.defineProperty(process,'arch',{value:'x64'});
    assert.equal(homebrewPrefix(),'/opt/homebrew');
    fs.existsSync.mock.mockImplementation(()=>false);
    assert.equal(homebrewPrefix(),'/usr/local');
  }finally{Object.defineProperty(process,'arch',arch);}
});

test('compiler budgets divide the host memory across active processes',()=>{
  const p=sdkPlatform('linux-x64'),GiB=1024**3;
  for(const [gib,cpus,jobs,mb,stage3Jobs,stage3Mb,stage2Jobs,stage2Mb] of [
    [7,3,2,2688,1,5376,1,6737],[16,4,4,3072,4,6144,2,6144],[128,32,32,3072,16,6144,16,6144]
  ]){
    const mem=gib*GiB;
    assert.deepEqual(parallelCompilerBudget(cpus,{},mem,undefined,'linux'),{jobs:String(jobs),cjHeapSize:mb+'MB'});
    assert.deepEqual(compilerStageBudget('stage3',p,undefined,{},mem,cpus),{jobs:String(stage3Jobs),cjHeapSize:stage3Mb+'MB'});
    assert.deepEqual(compilerStageBudget('stage2',p,undefined,{},mem,cpus),{jobs:String(stage2Jobs),cjHeapSize:stage2Mb+'MB'});
    assert.deepEqual(compilerStageBudget('stage1',p,undefined,{},mem,cpus),
      {jobs:String(cpus),cjHeapSize:(gib===7?6737:15360)+'MB'});
  }
  for(const stage of ['stage2','stage3'])
    assert.deepEqual(compilerStageBudget(stage,p,undefined,{},20*GiB,4),{jobs:'4',cjHeapSize:'3840MB'});
  const mem=16*GiB;
  for(const key of ['cjHeapSize','CJCJ_HEAP_SIZE']){
    // An explicit heap is a per-compiler ceiling: it must not serialize the stdlib (fcd148fbe1 regression).
    assert.deepEqual(parallelCompilerBudget(4,{[key]:' 6GB '},mem,undefined,'linux'),{jobs:'4',cjHeapSize:'6GB'});
    assert.deepEqual(parallelCompilerBudget(4,{[key]:'16GB'},mem,undefined,'linux'),{jobs:'4',cjHeapSize:'16GB'});
    for(const stage of ['stage2','stage3']){
      const auto=compilerStageBudget(stage,p,undefined,{},mem,4);
      const got=compilerStageBudget(stage,p,undefined,{[key]:'16GB'},mem,4);
      assert.equal(got.jobs,auto.jobs,stage);
      // stage3: at most two large chain packages overlap (codegen beside frontend/driver).
      const used=(stage==='stage3'?Math.min(Number(got.jobs),2):Number(got.jobs))*parseInt(got.cjHeapSize);
      assert.ok(used<=12288,stage+' must not oversubscribe 16 GiB');
    }
    for(const stage of ['stage2','stage3'])
      assert.deepEqual(compilerStageBudget(stage,p,'2',{[key]:'6GB'},mem,4),{jobs:'2',cjHeapSize:'6GB'});
  }
  assert.deepEqual(parallelCompilerBudget(4,{},mem,'2'),{jobs:'2',cjHeapSize:'12288MB'});
});

// Pin the simulated hardware, not the budget implementation. Assert what the child received.
function hardware(dir,gib,cpus){
  const file=dir+'/hardware.mjs';
  put(file,`import os from 'node:os'; os.totalmem=()=>${gib}*1024**3; os.availableParallelism=()=>${cpus};`);
  return ['--import',file];
}
const noHeap={cjHeapSize:'',CJCJ_HEAP_SIZE:''},macTuple='darwin_x86_64_cjnative';
const macros=['unittest.testmacro','unittest.mock.mockmacro','deriving'];
// The backend object needs the target SDK's pass archive in the same frontend archive: Darwin cjcompat force-loads it.
function assertPassesMerged(calls,sdk){
  const ar=calls.filter(c=>c.cmd.endsWith('/llvm-ar'));
  assert.deepEqual(ar.map(c=>[c.args[0],c.args[2]]),[
    ['rs',sdk+'/share/cjcj/runtime_shim/cjc_llvm_backend.o'],
    ['qLs',sdk+'/third_party/llvm/lib/libcjcj-llvm-passes.a']]);
  assert.match(ar[0].args[1],/\/frontend-cjo\/codegen@cjcj\/libcodegen@cjcj\.a$/);
  assert.equal(ar[1].args[1],ar[0].args[1]);
  assert.ok(calls.indexOf(ar[1])<calls.findIndex(c=>c.args[1]==='build'));
}
function macInputs(dir) {
  const parent=dir+'/stage2',src=dir+'/src',native=dir+'/native',rt=dir+'/runtime',out=dir+'/out';
  for(const bin of ['opt','llc','ld64.lld'])put(parent+'/third_party/llvm/bin/'+bin,'arm');
  for(const rel of ['bin/cjc','third_party/flatbuffers/bin/flatc','schema/StdAstFormat.fbs',
    'include/flatbuffers/StdAstFormat_generated.h','LICENSE','Open_Source_Software_Notice.docx'])put(parent+'/'+rel,'arm');
  put(native+'/lib/'+macTuple+'/builtins','x64');put(native+'/libcangjie-ast-support.a','ast-x64');
  put(native+'/include/cangjie/CHIR/IR/AttributeInfo.h','class AttributeInfo {};');
  put(rt+'/lib/'+macTuple+'/thread','x64');put(rt+'/runtime/lib/'+macTuple+'/runtime','x64');
  return {parent,src,native,rt,out};
}
test('ARM64 final std consumes prepared Intel AST, installs the target macros and budgets Ninja',linux,t=>{
  for(const [localApi,bad] of [[false,false],[true,false],[true,true]]){
    const dir=fixture(t),{parent,src,native,rt,out}=macInputs(dir);
    put(src+'/pcre2/p');put(src+'/std/build.py');
    const files=['lib/libstdFFI.dylib','modules/'+macTuple+'/std/std.core.cjo','modules/'+macTuple+'/std/std.ast.cjo',
      'lib/'+macTuple+'/libcangjie-std-core.a',...['core',...macros].map(n=>'runtime/lib/'+macTuple+'/libcangjie-std-'+n+'.dylib'),
      ...macros.map(n=>'modules/'+macTuple+'/std/std.'+n+'.cjo')];
    const {child,calls}=darwinStage(dir,'build-stdlib',['--platform','darwin-x64','--stage','final-stdlib','--sdk',parent,
      '--out',out,'--runtime',rt,'--native',native,'--include',native+'/include','--sources',src,...(localApi?['--local-mode-api']:[])],`
      if(cmd==='lipo')return {status:0,stdout:${bad}&&args[1].endsWith('deriving.dylib')?'arm64 x86_64':'x86_64'};
      if(args.includes('build')){
        for(const [rel,want] of ${JSON.stringify([['bin/cjc','arm'],['third_party/flatbuffers/bin/flatc','arm'],['lib/'+macTuple+'/libcangjie-ast-support.a','ast-x64'],['runtime/lib/'+macTuple+'/runtime','x64']])})
          if(fs.readFileSync(env.CANGJIE_HOME+'/'+rel,'utf8')!==want)throw Error(rel);
      }
      if(args.includes('install'))for(const rel of ${JSON.stringify(files)}){
        const f=args.at(-1)+'/'+rel;fs.mkdirSync(f.slice(0,f.lastIndexOf('/')),{recursive:true});fs.writeFileSync(f,'std');
      }`,noHeap,hardware(dir,7,3));
    assert.equal(child.status,bad?1:0,child.stderr);
    if(bad){assert.match(child.stderr,/deriving.dylib: expected only x86_64/);continue;}
    for(const rel of files)assert.ok(fs.existsSync(out+'/'+rel),rel);
    const py=calls.filter(c=>c.args.includes('build.py'));
    assert.deepEqual(py.map(c=>c.args[2]),['clean','build','install']);
    assert.deepEqual(py[2].args.slice(2,-1),['install','--prefix']);
    const b=py[1];assert.equal(b.heap,'2688MB');assert.equal(b.args[b.args.indexOf('--jobs')+1],'2');
    assert.equal(b.args.includes('--local_mode_api'),localApi);
    assert.equal(b.args[b.args.indexOf('-t')+1],'release');
    for(const arg of ['release','--include='+native+'/include'])assert.ok(b.args.includes(arg));
    assert.deepEqual(b.args.slice(b.args.indexOf('--target'),b.args.indexOf('--target')+6),
      ['--target','darwin-x86_64','--target-toolchain','/usr/bin','--target-sysroot','/fixture/MacOSX.sdk']);
    const targetLibs=b.args.filter(v=>v.startsWith('--target-lib='));
    const rtIdx=targetLibs.findIndex(v=>v.endsWith('/runtime/lib/'+macTuple));
    const libIdx=targetLibs.findIndex(v=>v.endsWith('/lib/'+macTuple)&&!v.endsWith('/runtime/lib/'+macTuple));
    assert.ok(rtIdx>=0&&libIdx>rtIdx,'runtime/lib must precede lib so ld64 resolves dynamic libcangjie-runtime.dylib: '+targetLibs.join(' '));
    assert.ok(!calls.some(c=>c.cmd==='cmake'));assert.ok(!fs.existsSync(parent+'/lib/'+macTuple));
  }
});

test('ARM64 stdx uses the stage2 compiler on PATH with the Intel std and budget',linux,t=>{
  const dylibs=['libstdx.syntax.dylib','libstdx.chir.dylib','libstdx.plugin.manager.dylib',
    'lib-macro_stdx.chir.to_string_macro.dylib','lib-macro_stdx.plugin.dylib'];
  for(const universal of [null,...dylibs]){
    const dir=fixture(t),{parent,src,native,out}=macInputs(dir);
    const tuples=['lib/'+macTuple,'modules/'+macTuple,'runtime/lib/'+macTuple];
    for(const rel of tuples)put(out+'/'+rel+'/target','x64');
    const fb='third_party/flatbuffers/modules/flatbuffers.cjo';
    put(parent+'/'+fb,'arm');put(out+'/'+fb,'x64');
    const {calls,child}=darwinStage(dir,'build-extras',['--platform','darwin-x64','--only','stdx','--sdk',out,'--host-sdk',parent,
      '--include',native+'/include','--sources',src],`
      if(cmd==='lipo')return {status:0,stdout:args[1].split('/').at(-1)===${JSON.stringify(universal)}?'arm64 x86_64':'x86_64'};
      if(fs.readFileSync(env.STDX_HOST_CANGJIE_HOME+'/bin/cjc','utf8')!=='arm'||
         fs.readFileSync(env.CANGJIE_HOME+'/${fb}','utf8')!=='arm')throw Error('overwrote host inputs');
      for(const rel of ${JSON.stringify(tuples)})
        if(fs.readFileSync(env.CANGJIE_HOME+'/'+rel+'/target','utf8')!=='x64')throw Error(rel);`,
      noHeap,hardware(dir,16,4));
    const libs=out+'/stdx/'+macTuple+'/dynamic/stdx/';
    assert.equal(child.status,universal?1:0,child.stderr);
    if(universal){
      assert.ok(child.stderr.includes(libs+universal+': expected only x86_64, got arm64 x86_64'),child.stderr);
      continue;
    }
    assert.deepEqual(calls.slice(0,3).map(c=>c.args[2]),['clean','build','install']);
    const b=calls[1];assert.equal(b.lsp,out+'/tools/lib');assert.equal(b.path.split(':')[0],b.host+'/bin');assert.equal(b.heap,'4096MB');
    assert.deepEqual(b.args.slice(2),['build','-t','release','--target','darwin-x86_64','--target-toolchain','/usr/bin',
      '--target-sysroot','/fixture/MacOSX.sdk','--include='+native+'/include','--target-lib=/opt/homebrew/opt/openssl@3/lib',
      '--build-args=--experimental','--build-args=--enable-local-mode','--build-args=--cfg','--build-args=local_mode_api=on','--jobs','3']);
    assert.deepEqual(calls[2].args.slice(2),['install','--prefix',out+'/stdx']);
    assert.deepEqual(calls.slice(3).map(c=>[c.cmd,...c.args]),dylibs.map(name=>['lipo','-archs',libs+name]));
    assert.ok(!fs.existsSync(parent+'/modules/'+macTuple));
  }
});

test('ARM64 stage3 keeps native tools, links Intel LLVM, leaves manifests alone and parallelizes cjpm',linux,t=>{
  for(const fail of [true,false]){
    const dir=fixture(t),{parent,native,out}=macInputs(dir),std=dir+'/std',source=dir+'/source',host=dir+'/arm-host';
    const triple='x86_64-apple-darwin',release=out+'.target/'+triple+'/release';
    const manifest=fs.readFileSync(repo+'/packages/cjc/cjpm.toml','utf8');
    put(source+'/packages/cjc/cjpm.toml',manifest);put(source+'/cjpm.toml','compile-option = "-O2"\n');
    put(source+'/packages/chir/src/Enums.cj',fs.readFileSync(repo+'/packages/chir/src/Enums.cj'));
    put(source+'/schema/StdxChirFormat.fbs');put(source+'/schema/chir-attributes.txt');
    const passes='third_party/llvm/lib/libcjcj-llvm-passes.a';
    put(parent+'/'+passes,'arm');
    for(const rel of ['third_party/llvm/lib/libLLVM.dylib',passes,'third_party/llvm/bin/opt','third_party/flatbuffers/bin/flatc'])
      put(native+'/'+rel,'intel');
    for(const dir of ['lib/'+macTuple,'runtime/lib/'+macTuple,'modules/'+macTuple,'third_party/flatbuffers/modules'])
      put(std+'/'+dir+'/current','final');
    const objects=['cjselfhost_llvmshim','cjc_llvm_backend','cjc_runtime_config','cjc_heap_defaults','cjc_mimalloc'];
    put(host+'/tools/bin/cjpm','#!/bin/sh\n'+cjpmHelp,0o755);
    const {child,calls}=darwinStage(dir,'build-compiler',['--platform','darwin-x64','--stage','stage3','--sdk',parent,
      '--native',native,'--std',std,'--source',source,'--out',out,'--host-sdk',host],`
      const put=(p,s)=>{fs.mkdirSync(p.slice(0,p.lastIndexOf('/')),{recursive:true});fs.writeFileSync(p,s)};
      if(cmd==='git')return {status:0,stdout:'12345'};
      if(cmd==='lipo'){if(args.some(a=>a.endsWith('.a')))return {status:139,stderr:'lipo segfault on archive'};return {status:0,stdout:'x86_64'};}
      if(args[0]?.endsWith('build_shim.mjs')){for(const name of ${JSON.stringify(objects)})put(opts.cwd+'/runtime_shim/'+name+'.o','intel');put(opts.cwd+'/runtime_shim/libcjselfhost_support.a','intel-archive');}
      if(cmd.endsWith('/cjpm')){
        const text=fs.readFileSync(opts.cwd+'/packages/cjc/cjpm.toml','utf8');
        fs.writeFileSync('${dir}/during',text);
        for(const rel of ['third_party/llvm/bin/opt','third_party/llvm/bin/llc','third_party/llvm/bin/ld64.lld','bin/cjc'])
          if(fs.readFileSync(env.CANGJIE_HOME+'/'+rel,'utf8')!=='arm')throw Error(rel);
        if(fs.readFileSync(env.CANGJIE_HOME+'/modules/${macTuple}/current','utf8')!=='final')throw Error('target modules');
        if(${fail})return {status:42};
        put('${release}/bin/cjc','intel');put('${release}/driver.cjo','intel');
      }`,noHeap,hardware(dir,16,4));
    assert.equal(child.status,fail?1:0,child.stderr);
    assert.equal(fs.readFileSync(source+'/packages/cjc/cjpm.toml','utf8'),manifest);
    assert.equal(fs.readFileSync(dir+'/during','utf8'),manifest);
    const build=calls.find(c=>c.cmd===host+'/tools/bin/cjpm');
    const duringFlags=build.args[build.args.indexOf('--override-link-option')+1].split(/\s+/);
    assert.ok(duringFlags.includes(native+'/third_party/llvm/lib/libLLVM.dylib'));
    assert.ok(duringFlags.includes('@executable_path/../runtime/lib/darwin_x86_64_cjnative'));
    assert.ok(duringFlags.includes('@executable_path/../third_party/llvm/lib'));
    assert.deepEqual(build.args.slice(0,7),['build','--target',triple,'--target-dir',out+'.target','-j','2']);assert.equal(build.heap,'6144MB');
    const shim=calls.find(c=>c.args[0]?.endsWith('build_shim.mjs'));
    assert.equal(shim.targetArch,'x86_64');
    // CANGJIE_HOME is the arm64 SDK, whose passes archive is arm64.
    assert.equal(shim.passes,native+'/'+passes);
    if(fail){assert.match(child.stderr,/exited 42/);continue;}
    assert.equal(fs.readFileSync(out+'/bin/cjc','utf8'),'intel');
    assert.equal(fs.readlinkSync(out+'/bin/cjc-frontend'),'cjc');
    assert.equal(fs.readlinkSync(out+'/tools/bin/chir-dis'),'../../bin/cjc');
    assert.equal(fs.readlinkSync(out+'/tools/bin/LSPMacroServer'),'../../bin/cjc');
    assert.equal(fs.existsSync(out+'/libexec'),false);
    assert.equal(fs.existsSync(out+'/.compiler-exec'),false);
    assert.equal(fs.readFileSync(out+'/share/cjcj/cjo/driver.cjo','utf8'),'intel');
    assert.equal(fs.readFileSync(out+'/share/cjcj/runtime_shim/libcjselfhost_support.a','utf8'),'intel-archive');
    assert.equal(fs.readFileSync(out+'/third_party/llvm/bin/opt','utf8'),'intel');
    assert.equal(calls.some(c=>c.cmd.endsWith('/flatc')),false);
    assert.equal(fs.existsSync(out+'/include/flatbuffers/StdxChirFormat_generated.h'),false);
    assert.equal(calls.some(c=>['otool','install_name_tool','codesign'].includes(c.cmd)),false);
    for(const rel of ['bin/cjc',...objects.map(n=>'share/cjcj/runtime_shim/'+n+'.o')])
      assert.ok(calls.some(c=>c.cmd==='lipo' && c.args[1]===out+'/'+rel),rel);
    assert.equal(calls.some(c=>c.cmd==='lipo' && c.args.some(a=>a.endsWith('.a'))),false,'lipo must never inspect .a archives');
  }
});

for(const [osName,platform,cxx] of [
  ['linux','linux-x64','clang++-15'],['darwin','darwin-arm64','/usr/bin/clang++'],
  ['win32','windows-x64','clang++'],
]){
  test('native shim compiler selection, PATH and PIC on '+platform,linux,t=>{
    const {dir,src,host,native,out,exec}=compilerFixture(t);
    put(host+'/third_party/llvm/include/llvm/IR/Module.h');
    put(host+'/third_party/llvm/include/llvm/Config/llvm-config.h');
    const log=dir+'/compile.jsonl',preload=dir+'/compilers.mjs',mingw=dir+'/mingw';
    const delimiter=osName==='win32'?';':':',hostBin=dir+'/bin';
    const shadow=[host+'/bin',host+'/tools/bin',native+'/third_party/llvm/bin/',hostBin].join(delimiter);
    const pollution=['LD_LIBRARY_PATH','DYLD_LIBRARY_PATH','CPATH','CPLUS_INCLUDE_PATH','C_INCLUDE_PATH','OBJC_INCLUDE_PATH'];
    // Stop stage1 at its backend compile, then rebuild the shim against the host SDK.
    put(preload,`import cp from 'node:child_process';
import fs from 'node:fs';
import {syncBuiltinESMExports} from 'node:module';
Object.defineProperty(process,'platform',{value:${JSON.stringify(osName)}});
const original=cp.spawnSync;
cp.spawnSync=(cmd,args,opts)=>{
  if(args.includes('-c')){
    const env=opts.env;
    fs.appendFileSync(${JSON.stringify(log)},JSON.stringify({cmd,args,path:env.PATH,
      leaked:${JSON.stringify(pollution)}.filter(k=>Object.hasOwn(env,k))})+'\\n');
    return {status:process.env.STOP_AT_COMPILE==='1'?42:0};
  }
  if(cmd==='git')return {status:0,stdout:args.includes('rev-parse')?'cafef00d':''};
  if(args[1]==='--help')return {status:0,stdout:'--opt-level --override-compile-option --override-link-option'};
  if(args.includes('--version'))return {status:0,stdout:''};
  if(/(?:^|[\\\\/])(?:llvm-)?ar(?:\\.exe)?$/.test(cmd))return {status:0,stdout:''};
  if(/(?:^|[\\\\/])(?:llvm-)?nm(?:\\.exe)?$/.test(cmd))return {status:0,stdout:'0000000000000000 T CJCSetStoreCJStrength\\n0000000000000010 T CJCLLVMHasStoreCJStrength\\n'};
  return original(cmd,args,opts);
};
syncBuiltinESMExports();`);
    const env={...Object.fromEntries(pollution.map(k=>[k,dir+'/polluted'])),CXX:'',CANGJIE_HOME:host,PATH:shadow,
      CJCJ_WINDOWS_TOOLCHAIN:mingw,CJCJ_LLVM_INCLUDE_DIR:'',CJCJ_LLVM_SHIM_O:'',SDKROOT:'/fixture/MacOSX.sdk'};
    const stopped=exec(process.execPath,['--import',preload,'build/build-compiler.mjs','--platform',platform,'--stage','stage1',
      '--host-sdk',host,'--native',native,'--out',out],{...env,STOP_AT_COMPILE:'1'},1);
    assert.match(stopped,/exited 42/);
    exec(process.execPath,['--import',preload,'runtime_shim/build_shim.mjs'],env);
    const [seed,...standalone]=fs.readFileSync(log,'utf8').trim().split('\n').map(JSON.parse);
    assert.equal(seed.cmd,osName==='win32'?mingw+'/bin/clang++.exe':cxx);
    assert.ok(seed.args.includes('runtime_shim/cjc_llvm_backend.cpp'));
    const cppCalls=standalone.filter(call=>call.args.includes('-std=c++17'));
    assert.deepEqual(cppCalls.map(call=>call.cmd),[cxx,cxx]);
    for(const call of cppCalls)assert.ok(call.args.includes('-I'+host+'/third_party/llvm/include'));
    for(const call of [seed,...standalone]){
      assert.equal(call.path,hostBin);
      assert.deepEqual(call.leaked,[]);
      assert.equal(call.args.includes('-fPIC'),osName!=='win32');
    }
  });
}

test('darwin_x86_64 stage1 compiles support for the target and restores the checkout',linux,t=>{
  const {src,host,native,out,exec}=compilerFixture(t);
  put(native+'/third_party/llvm/lib/libLLVM.dylib');
  put(src+'/runtime_shim/cjselfhost_support.c');
  put(host+'/tools/bin/cjpm',`#!/bin/sh
${cjpmHelp}set -e
grep -Fq -- '-arch x86_64' runtime_shim/cjselfhost_support.o
ar t runtime_shim/libcjselfhost_support.a | grep -Fx cjselfhost_support.o
exit 42
`,0o755);
  const error=exec(process.execPath,['build/build-compiler.mjs','--stage','stage1','--platform','darwin-x64',
    '--host-sdk',host,'--native',native,'--out',out],{SDKROOT:'/fixture/MacOSX.sdk'},1);
  assert.match(error,/cjpm build .* exited 42/);
  for(const name of ['cjselfhost_support.o','libcjselfhost_support.a','libcjselfhost_test.a'])
    assert.ok(!fs.existsSync(src+'/runtime_shim/'+name),name);
});

test('Windows shim uses MinGW llvm-ar and llvm-nm with the clean compile environment',linux,t=>{
  const {dir,src,native,selected,shim,exec}=compilerFixture(t);
  put(src+'/runtime_shim/cjselfhost_support.c');
  put(native+'/third_party/llvm/include/llvm/Config/llvm-config.h');
  for(const [root,suffix] of [[dir+'/mingw/bin',''],[dir+'/bin','.exe']]){
    for(const tool of ['llvm-ar','llvm-nm']){
      if(suffix)fs.rmSync(root+'/'+tool,{force:true});
      put(root+'/'+tool+suffix,`#!/bin/sh
test -z "$CPATH" || exit 3
echo "${tool} $*" >> "${root}/tools.log"
if [ "${tool}" = "llvm-nm" ]; then
  printf '0000000000000000 T CJCSetStoreCJStrength\\n0000000000000010 T CJCLLVMHasStoreCJStrength\\n'
fi
`,0o755);
    }
    const env={CJCJ_TARGET_OS:'win32',MINGW_PATH:root===dir+'/bin'?'':dir+'/mingw',
      CANGJIE_HOME:native,CJCJ_LLVM_SHIM_O:selected,AR:'/invalid/host/ar',CPATH:'/polluted'};
    exec(process.execPath,['runtime_shim/build_shim.mjs'],env);
    const log=fs.readFileSync(root+'/tools.log','utf8');
    assert.match(log,/llvm-ar rcs runtime_shim\/libcjselfhost_support\.a/);
    assert.ok(log.includes('llvm-nm '+selected+'\n'));
    assert.equal(fs.readFileSync(src+'/'+shim,'utf8'),'stage1 shim');
    assert.ok(fs.existsSync(src+'/runtime_shim/libcjselfhost_test.a'),'CJPM validates Linux host ffi.c during cross builds');
  }
});

test('Darwin shim passes -arch to all target compiles and selects zone override or disabled stub',linux,t=>{
  for(const disabled of [false,true]){
    const dir=fixture(t),src=dir+'/runtime_shim',cc=dir+'/cc';
    put(dir+'/build/common.mjs',fs.readFileSync(repo+'/build/common.mjs'));
    put(dir+'/build/compiler/support.mjs',fs.readFileSync(repo+'/build/compiler/support.mjs'));
    fs.cpSync(repo+'/build/lib',dir+'/build/lib',{recursive:true});
    put(src+'/build_shim.mjs',fs.readFileSync(repo+'/runtime_shim/build_shim.mjs'));
    put(dir+'/prebuilt','intel');
    put(dir+'/llvm-nm','#!/bin/sh\nprintf "0000000000000000 T _CJCSetStoreCJStrength\\n0000000000000010 T _CJCLLVMHasStoreCJStrength\\n"\n',0o755);
    put(dir+'/sdk/third_party/llvm/include/llvm/IR/Module.h');
    put(cc,'#!/bin/sh\nprintf "%s\\n" "$*" >> "$CC_LOG"\n',0o755);
    put(dir+'/darwin.mjs',"Object.defineProperty(process,'platform',{value:'darwin'});");
    const child=spawnSync(process.execPath,['--import',dir+'/darwin.mjs',src+'/build_shim.mjs'],{encoding:'utf8',
      env:{...process.env,CC:cc,CXX:cc,CC_LOG:dir+'/log',CMAKE_CXX_COMPILER_LAUNCHER:'',CMAKE_C_COMPILER_LAUNCHER:'',CANGJIE_HOME:dir+'/sdk',CJCJ_COMMIT:'fixture',
        CJCJ_TARGET_ARCH:'x86_64',CJCJ_LLVM_SHIM_O:dir+'/prebuilt',
        ...(disabled?{CJCJ_DISABLE_MIMALLOC:'1'}:{CJCJ_DISABLE_MIMALLOC:''})}});
    assert.equal(child.status,0,child.stderr);
    const lines=fs.readFileSync(dir+'/log','utf8').trim().split('\n');
    assert.equal(lines.length,4);
    assert.ok(lines[3].includes('-arch x86_64'));
    assert.ok(lines[3].includes('-I'+dir+'/sdk/third_party/llvm/include -I'+dir+'/llvm_passes/include -c '+src+'/cjc_llvm_backend.cpp'));
    for(const [i,name] of ['cjc_runtime_config','cjc_heap_defaults','cjc_mimalloc'].entries()){
      assert.ok(lines[i].includes('-arch x86_64'));assert.ok(lines[i].includes(name+'.c'));
    }
    if(disabled){
      assert.ok(lines[2].includes('-DCJCJ_DISABLE_MIMALLOC=1'));
      assert.ok(!lines[2].includes('-DMI_OSX_ZONE=1'));
    }else{
      assert.ok(lines[2].includes('-DMI_MALLOC_OVERRIDE=1'));
      assert.ok(lines[2].includes('-DMI_OSX_ZONE=1'));
      assert.ok(lines[2].includes('-DMI_OSX_INTERPOSE=0'));
    }
  }
});

test('build_shim selects the target LLVM pass archive over CANGJIE_HOME and rejects a missing explicit one',linux,t=>{
  const {dir,src,host,native,selected,exec}=compilerFixture(t);
  const archive='third_party/llvm/lib/libcjcj-llvm-passes.a',output=src+'/runtime_shim/libcjcj-llvm-passes.a';
  const explicit=dir+'/explicit/passes.a',missing=dir+'/missing/passes.a';
  put(host+'/'+archive,'host');put(native+'/'+archive,'native');put(explicit,'explicit');
  const env={CANGJIE_HOME:host,CJCJ_TARGET_OS:'',CJCJ_LLVM_INCLUDE_DIR:native+'/third_party/llvm/include',
    CJCJ_LLVM_LIBRARY_DIR:native+'/third_party/llvm/lib',CJCJ_LLVM_SHIM_O:selected,CJCJ_LLVM_PASSES_LIB:''};
  for(const [extra,source,contents] of [
    [{CJCJ_LLVM_PASSES_LIB:explicit},explicit,'explicit'],
    [{},native+'/'+archive,'native'],
    [{CJCJ_LLVM_LIBRARY_DIR:''},host+'/'+archive,'host'],
  ]){
    fs.rmSync(output,{force:true});
    const log=exec(process.execPath,['runtime_shim/build_shim.mjs'],{...env,...extra});
    assert.equal(fs.readFileSync(output,'utf8'),contents);
    assert.ok(log.split('\n').includes(`selected: ${output} (from ${source})`),log);
  }
  fs.rmSync(output);
  const error=exec(process.execPath,['runtime_shim/build_shim.mjs'],{...env,CJCJ_LLVM_PASSES_LIB:missing},1);
  assert.ok(error.includes('CJCJ_LLVM_PASSES_LIB does not exist: '+missing),error);
  assert.equal(fs.existsSync(output),false);
});

// Windows mimalloc wrapping needs the paired import library AND runtime DLL;
// each case is its own test so a cut guard reports exactly which case turned red.
async function windowsMimallocLinkArgs(t,{importLib,dll,disable}) {
  const dir=fixture(t),source=dir+'/src',sdk=dir+'/sdk',mingw=dir+'/mingw';
  put(source+'/cjpm.toml','[workspace]\nmembers = ["packages/cjc"]\n');
  put(source+'/packages/cjc/cjpm.toml',fs.readFileSync(repo+'/packages/cjc/cjpm.toml','utf8'));
  put(source+'/runtime_shim/cjselfhost_llvmshim.o','shim');
  put(source+'/runtime_shim/cjc_mimalloc_win_shim.o','win-shim');
  put(sdk+'/third_party/llvm/bin/libLLVM-23.1.dll','llvm');
  put(sdk+'/third_party/llvm/bin/libLLVM-Foundation-23.1.dll','llvm-f');
  if(importLib)put(sdk+'/third_party/llvm/lib/libmimalloc.dll.a','mimalloc-imp');
  if(dll)put(sdk+'/third_party/llvm/bin/libmimalloc.dll','mimalloc-dll');
  put(mingw+'/x86_64-w64-mingw32/lib/libc++.dll.a','cxx');
  put(mingw+'/x86_64-w64-mingw32/lib/libunwind.dll.a','unwind');
  const prev=process.env.CJCJ_DISABLE_MIMALLOC;
  if(disable)process.env.CJCJ_DISABLE_MIMALLOC='1';else delete process.env.CJCJ_DISABLE_MIMALLOC;
  try{
    return (await buildWindowsCompilerOverrideLinkOption(source,sdk,mingw,path.join(source,'.native-link'))).split(/\s+/);
  }finally{
    if(prev===undefined)delete process.env.CJCJ_DISABLE_MIMALLOC;else process.env.CJCJ_DISABLE_MIMALLOC=prev;
  }
}
function assertWindowsMimallocWrap(args,active) {
  assert.equal(args.includes('--wrap=malloc'),active);
  assert.equal(args.includes('--wrap=calloc'),active);
  assert.equal(args.includes('--wrap=realloc'),active);
  assert.equal(args.includes('--wrap=free'),active);
  assert.equal(args.includes('--wrap=_heapmin'),active);
  assert.equal(args.some(a=>a.endsWith('cjc_mimalloc_win_shim.o')),active);
  assert.equal(args.some(a=>a.endsWith('libmimalloc.dll.a')),active);
}
test('windows mimalloc: import lib and DLL both missing disables wrapping',linux,async t=>{
  assertWindowsMimallocWrap(await windowsMimallocLinkArgs(t,{importLib:false,dll:false}),false);
});
test('windows mimalloc: import lib present but runtime DLL missing fails closed (no wrap)',linux,async t=>{
  assertWindowsMimallocWrap(await windowsMimallocLinkArgs(t,{importLib:true,dll:false}),false);
});
test('windows mimalloc: import lib and runtime DLL both present enables wrapping',linux,async t=>{
  assertWindowsMimallocWrap(await windowsMimallocLinkArgs(t,{importLib:true,dll:true}),true);
});
test('windows mimalloc: both present with CJCJ_DISABLE_MIMALLOC=1 disables wrapping',linux,async t=>{
  assertWindowsMimallocWrap(await windowsMimallocLinkArgs(t,{importLib:true,dll:true,disable:true}),false);
});

test('Native Intel tools validate the copied Node and all six installed executables',linux,t=>{
  const dir=fixture(t),{src,out}=macInputs(dir);
  put(out+'/share/cjcj/cjo/codegen@cjcj/libcodegen@cjcj.a');
  put(out+'/third_party/llvm/lib/libcjcj-llvm-passes.a','intel passes');
  put(src+'/tools/packages/hle/src/dtsparser/package.json','{}');put(dir+'/cjbind');
  const {calls,child}=darwinStage(dir,'build-extras',['--only','tools','--platform','darwin-x64','--sdk',out,
    '--sources',src,'--cjbind',dir+'/cjbind'],`
    if(cmd==='lipo')return {status:0,stdout:'x86_64'};
    if(args[1]==='install'){
      const bin=args[args.indexOf('--prefix')+1]+'/bin';fs.mkdirSync(bin,{recursive:true});
      fs.writeFileSync(bin+'/'+args[args.indexOf('--tool')+1],'tool');
    }`,{},[],'x64');
  assert.equal(child.status,0,child.stderr);
  assert.deepEqual(calls.filter(c=>c.cmd==='lipo').map(c=>c.args),[
    out+'/tools/bin/node',...['cjpm','cjfmt','hle','cjcov','cjtrace-recover','cjcompat'].map(n=>out+'/tools/bin/'+n)
  ].map(f=>['-archs',f]));
  assertPassesMerged(calls,out);
  assert.equal(fs.existsSync(out+'/.target-tools'),false);
  assert.ok(!calls.some(c=>c.args.includes('build.py')));
});

test('Apple Silicon builds all Intel SDK tools with ARM64 executables and x64 link inputs',linux,t=>{
  const dir=fixture(t),{src,out,parent}=macInputs(dir),node=dir+'/target-node',cjpm=dir+'/arm-host';
  const tools=['cjpm','cjfmt','hle','cjcov','cjtrace-recover','cjcompat'];
  const triple='x86_64-apple-darwin';
  put(parent+'/third_party/llvm/bin/llvm-ar','arm');
  put(cjpm+'/tools/bin/cjpm','arm');
  put(out+'/bin/cjc','intel');
  for(const rel of ['lib','modules','runtime/lib'])put(out+'/'+rel+'/'+macTuple+'/marker','intel');
  put(out+'/share/cjcj/cjo/codegen@cjcj/libcodegen@cjcj.a');
  put(out+'/third_party/llvm/lib/libcjcj-llvm-passes.a','intel passes');
  put(src+'/tools/packages/hle/src/dtsparser/package.json','{}');
  put(dir+'/cjbind','intel');
  put(node,'intel node');
  const {calls,child}=darwinStage(dir,'build-extras',['--only','tools','--platform','darwin-x64','--sdk',out,
    '--host-sdk',parent,'--cjpm-sdk',cjpm,'--sources',src,'--cjbind',dir+'/cjbind','--target-node',node,'--jobs','1'],`
    if(cmd==='lipo')return {status:0,stdout:'x86_64'};
    if(args[0]==='${src}/tools/build.mjs'){
      if(fs.readFileSync(env.CANGJIE_HOME+'/bin/cjc','utf8')!=='arm')throw Error('wrong compiler');
      if(fs.readFileSync(env.CANGJIE_HOME+'/lib/${macTuple}/marker','utf8')!=='intel')throw Error('wrong target inputs');
      if(env.PATH.split(':')[0]!==env.CANGJIE_HOME+'/bin'||env.PATH.includes('${out}/bin'))throw Error('wrong tool PATH');
      if(env.CANGJIE_STDX_PATH!=='${out}/stdx/${macTuple}/static/stdx')throw Error('wrong stdx inputs');
      if(args[1]==='install'){
        const bin=args[args.indexOf('--prefix')+1]+'/bin';fs.mkdirSync(bin,{recursive:true});
        fs.writeFileSync(bin+'/'+args[args.indexOf('--tool')+1],'tool');
      }
    }`);
  assert.equal(child.status,0,child.stderr);
  assert.equal(calls.some(c=>c.cmd==='git'&&['init','apply'].includes(c.args[0])),false);
  const builds=calls.filter(c=>c.cmd===process.execPath&&c.args[1]==='build');
  assert.deepEqual(builds.map(c=>c.args[c.args.indexOf('--tool')+1]),tools);
  for(const c of builds)assert.equal(c.toolTarget,triple);
  const ar=calls.find(c=>c.cmd.endsWith('/llvm-ar'));
  assert.equal(ar.cmd,builds[0].home+'/third_party/llvm/bin/llvm-ar');
  assertPassesMerged(calls,out);
  assert.equal(builds[1].args[builds[1].args.indexOf('--cjpm-sdk')+1],cjpm);
  assert.deepEqual(builds[1].args.slice(-2),['--target',triple]);
  assert.match(fs.readFileSync(builds[4].toolchain,'utf8'),/set\(CANGJIE_TRIPLE x86_64-apple-darwin\)/);
  assert.equal(builds[5].args[builds[5].args.indexOf('--llvm')+1],out+'/third_party/llvm/lib/libLLVM.dylib');
  assert.ok(!calls.some(c=>c.cmd==='arch'||c.cmd===node||c.cmd.startsWith(out+'/bin/')));
  assert.equal(fs.readFileSync(out+'/tools/bin/node','utf8'),'intel node');
  assert.deepEqual(calls.filter(c=>c.cmd==='lipo').map(c=>c.args),
    ['node',...tools].map(name=>['-archs',out+'/tools/bin/'+name]));
  assert.ok(!fs.existsSync(builds[0].home));
  assert.ok(!fs.existsSync(parent+'/lib/'+macTuple));
});

test('Intel packaging installs direct cjdb symlink without entry wrappers and verifies the requested platform',linux,t=>{
  const dir=fixture(t),sdk=dir+'/sdk',out=dir+'/dist';
  for (const rel of [
    'bin/cjc', 'third_party/llvm/bin/lldb', 'LICENSE', 'envsetup.sh',
    'stdx/darwin_x86_64_cjnative/static/stdx/stdx.chir.cjo',
    'stdx/darwin_x86_64_cjnative/dynamic/stdx/libstdx.chir.dylib',
    'modules/darwin_x86_64_cjnative/std/std.core.cjo', 'tools/config/cangjie-repo.toml', 'tools/bin/node',
    'tools/dtsparser/analysis.js',
    ...['cjpm', 'cjfmt', 'hle', 'cjcov', 'cjtrace-recover', 'cjcompat'].map(tool => 'tools/bin/' + tool),
  ]) put(sdk + '/' + rel, 'fixture');
  const {child,calls}=darwinStage(dir,'package-sdk',['--sdk',sdk,'--target','darwin-x64','--out',out,'--version','1.0.0','--verify-relocated'],`
    if(cmd==='lipo')return {status:0,stdout:'x86_64'};
    if(args[0]==='-czf')fs.writeFileSync(args[1],'archive');
    if(cmd==='zip')fs.writeFileSync(args[3],'stdx');`,{PATH:''});
  assert.equal(child.status,0,child.stderr);
  assert.equal(calls.filter(c=>c.args.includes('-std=c++17')).length,0,'package-sdk must not compile entry wrappers');
  const verify=calls.find(c=>c.args[0]?.endsWith('test-sdk.mjs'));
  assert.match(verify.cmd,/\/sdk\.relocation-\d+\/tools\/bin\/node$/);
  const probe=calls.findIndex(c=>c.cmd==='arch');
  assert.ok(probe>calls.findIndex(c=>c.args[0]==='-czf')&&probe<calls.indexOf(verify));
  assert.equal(verify.args[verify.args.indexOf('--platform')+1],'darwin-x64');
  assert.ok(verify.args.includes('--stdx-dir'),'relocated verification must consume the standalone stdx archive');
  assert.ok(calls.some(c=>c.cmd==='unzip'&&c.args.includes(out+'/cjcj-stdx-1.0.0-darwin-x64.zip')));
  assert.equal(fs.readFileSync(out+'/cjcj-stdx-1.0.0-darwin-x64.zip.sha256','utf8').endsWith('  cjcj-stdx-1.0.0-darwin-x64.zip\n'),true);
});

for(const platform of ['linux-x64','linux-aarch64']){
  test('installed GC unit records the language toolchain identity on '+platform,linux,t=>{
    const dir=fixture(t),sdk=dir+'/sdk',inputs=dir+'/language',work=dir+'/work';
    const runtime=inputs+'/runtime',unit=runtime+'/tests/gc_unit',out=work+'/gc-unit';
    const {tuple}=sdkPlatform(platform);
    put(runtime+'/CMakebuild/gc-unit.status','GATE=PASS\nCPP_SUITE=PASS\nLANGUAGE_TESTS=LANGUAGE_DEFERRED\n');
    put(sdk+'/bin/cjc','#!/bin/sh\ntest "$1" = --version\n',0o755);
    for(const rel of [`runtime/lib/${tuple}/libcangjie-runtime.so`,
      'runtime/include/Cangjie.h',`lib/${tuple}/libcangjie-std-core.a`,'third_party/llvm/bin/llc','third_party/llvm/bin/opt'])put(sdk+'/'+rel);
    put(unit+'/language_toolchain.sh','return 99\n');
    const admission=`set -euo pipefail
source "$(dirname "$0")/language_toolchain.sh"
gc_unit_language_admit
`;
    put(unit+'/run_finalizer_trigger.sh',admission+`gc_unit_language_environment
test "$CJC_BIN" = "$CJC"
gc_unit_language_compile --version
`);
    put(unit+'/run_phase_entry_trigger.sh',admission+String.raw`printf '%s\n' "$GC_UNIT_LANGUAGE_IDENTITY" >"$GC_UNIT_OUT/toolchain.identity.json"
bash -u -c 'test "$GC_UNIT_LANGUAGE_IDENTITY" = "$(cat "$GC_UNIT_OUT/toolchain.identity.json")"'
`);
    const harness=`import {installedLanguage} from './build/test-sdk.mjs';
import { cleanSdkEnvironment } from './build/lib/environment.mjs';
import { sdkPlatform } from './build/lib/platforms.mjs';
const [inputs,sdk,platform,work]=process.argv.slice(1);
await installedLanguage(inputs,sdk,sdkPlatform(platform),work,cleanSdkEnvironment(sdk,platform));`;
    const child=spawnSync(process.execPath,['--input-type=module','-e',harness,inputs,sdk,platform,work],
      {cwd:repo,env:{PATH:process.env.PATH},encoding:'utf8'});
    assert.ifError(child.error);
    assert.equal(fs.readFileSync(out+'/compile.rc','utf8'),'0\n');
    assert.equal(child.status,0,child.stderr);
    assert.deepEqual(JSON.parse(fs.readFileSync(out+'/toolchain.identity.json','utf8')),{mode:'installed-sdk'});
  });
}

test('Release cross-builds and packages both Darwin SDKs on Linux and ships the Darwin node',linux,()=>{
  const jobs=releaseJobs(),intel=jobs['host-sdk-darwin-x64'],pkg=jobs['package-darwin-x64'];
  const fullPlan=computeReleasePlan({mode:'publish-release',prepareRunId:'12345'});
  assert.ok(!fullPlan.stage2_matrix.include.some(row=>row.platform.startsWith('darwin-')));
  assert.equal(intel.with.runner,'ubuntu-24.04');
  assert.equal(intel.with.sdk_artifact,'${{ needs.plan.outputs.linux_sdk_artifact }}');
  assert.equal(intel.with.sdk_run_id,'${{ needs.plan.outputs.linux_sdk_run_id || github.run_id }}');
  const steps=releaseHosts().jobs['host-sdk-core'].steps;
  // The core job builds only stage 3: stdx and tools belong to the extras jobs.
  assert.ok(!steps.some(s=>s.run?.includes('build-extras.mjs')));
  for(const [name,platform] of [['host-sdk-extras-tools-darwin','${{ matrix.platform }}'],['host-sdk-extras-tools-darwin-x64','darwin-x64']]){
    const extras=jobs[name],at=s=>extras.steps.indexOf(s),run=text=>extras.steps.find(s=>s.run?.includes(text));
    assert.equal(extras.env.PLATFORM,platform);
    const node=run('setup.mjs "$PLATFORM-node"'),openssl=run('setup.mjs darwin-openssl'),build=run('build-extras.mjs'),linuxHost=run('setup.mjs host-sdk');
    const cache=extras.steps.find(s=>s.id==='openssl_cache');
    const upload=extras.steps.find(s=>s.with?.name==='extras-tools-${{ env.PLATFORM }}');
    assert.match(node.run,/--out "\$RUNNER_TEMP\/darwin-node"$/);
    // cjfmt runs the cjpm of --cjpm-sdk on the Linux runner; the frontend it links comes from --sdk.
    assert.match(build.run,/build-extras\.mjs --only stdx,tools --stdx-subset minimal --platform "\$PLATFORM" --sdk \.\.\/host-sdk --host-sdk \.\.\/linux-sdk --cjpm-sdk \.\.\/linux-host .*--target-node "\$RUNNER_TEMP\/darwin-node\/node"$/);
    assert.equal(linuxHost.run,'node build/setup.mjs host-sdk --platform linux-x64 --out ../linux-host');
    assert.equal(linuxHost.if,"steps.extras_cache.outputs.cache-hit != 'true'");
    // One OpenSSL per architecture; a hit skips setup.mjs, so the build exports its library itself.
    assert.equal(cache.with.path,'.darwin-openssl');
    assert.match(cache.with.key,/^darwin-openssl-v1-\$\{\{ env\.PLATFORM \}\}-\$\{\{ hashFiles\('build\/setup\.mjs', 'build\/lib\/darwin-cross\.mjs', 'build\/pins\.json'\) \}\}$/);
    assert.equal(openssl.run,'node build/setup.mjs darwin-openssl --platform "$PLATFORM" --out .darwin-openssl');
    assert.match(openssl.if,/steps\.openssl_cache\.outputs\.cache-hit != 'true'/);
    assert.match(build.run,/export CJCJ_NATIVE_OPENSSL_LIB="\$PWD\/\.darwin-openssl\/lib"/);
    const order=[cache,openssl,node,linuxHost,build,upload].map(at);
    assert.deepEqual(order,[...order].sort((a,b)=>a-b));
    assert.ok(order[0]>=0);
  }
  const runner=pkg.steps.findIndex(s=>s.uses===setupRunner);
  assert.ok(runner>=0 && runner<pkg.steps.findIndex(s=>s.run?.includes('package-sdk.mjs')));
  assert.equal(pkg.steps[runner].with,undefined);
  const action=parseYaml('.github/actions/setup-runner/action.yml').runs.steps;
  const node=action.findIndex(s=>s.uses?.startsWith('actions/setup-node@'));
  assert.ok(node>=0);
  assert.equal(action[node].with.architecture,'${{ inputs.architecture }}');
  assert.equal(action[node].with['node-version'],'${{ steps.pins.outputs.node }}');
});

test('Release final stdlib shards and fan-in use the same platform flags and propagate failures',linux,()=>{
  const {env,jobs}=releaseHosts();
  assert.equal(env.CJCJ_HEAP_SIZE,'${{ vars.cjHeapSize }}');
  const shard=jobs['stdlib-shard'].steps.find(s=>s.name==='Build final stdlib shard');
  const core=jobs['host-sdk-core'].steps.find(s=>s.name==='Build final std');
  for(const platform of ['linux-x64','linux-aarch64','darwin-arm64','windows-x64','darwin-x64']){
    const runRaw=(step,settings)=>{
      const harness=`node(){
  printf '%s\\037' "$@"; printf '\\n'
  if [[ "$FAIL_REUSE" == true && " $* " == *' --package-shards '* ]]; then return 1; fi
}
rm(){ :; }
`;
      const result=spawnSync('bash',['-euo','pipefail','-c',harness+step.run],
        {env:{...process.env,PLATFORM:platform,SHARD:'',SHARDS_DOWNLOADED:'false',FAIL_REUSE:'false',RUNNER_TEMP:'/runner-temp',...settings},encoding:'utf8'});
      const calls=result.stdout.trimEnd()?result.stdout.trimEnd().split('\n').map(line=>line.split('\x1f').slice(0,-1)):[];
      return {status:result.status,stderr:result.stderr,calls};
    };
    const serialRes=runRaw(core,{});
    assert.equal(serialRes.status,0,platform+': '+serialRes.stderr);
    const [serial]=serialRes.calls;
    const sliceRes=runRaw(shard,{SHARD:'1/2'});
    assert.equal(sliceRes.status,0,platform+': '+sliceRes.stderr);
    const [slice]=sliceRes.calls;
    const reuseRes=runRaw(core,{SHARDS_DOWNLOADED:'true'});
    assert.equal(reuseRes.status,0,platform+': '+reuseRes.stderr);
    const [reuse]=reuseRes.calls;
    const failRes=runRaw(core,{SHARDS_DOWNLOADED:'true',FAIL_REUSE:'true'});
    assert.equal(failRes.status,1,platform+': expected fan-in failure to propagate without retry');
    assert.equal(failRes.calls.length,1,platform+': expected no retry after shard fan-in failure');
    assert.deepEqual(slice.slice(-4),['--package-shard','1/2','--out','/runner-temp/stdlib-shard']);
    assert.deepEqual(reuse.slice(-4),['--package-shards','/runner-temp/stdlib-shards','--out','../final-std']);
    assert.deepEqual(slice.slice(0,-4),serial.slice(0,-2));
    assert.deepEqual(reuse.slice(0,-4),serial.slice(0,-2));
    assert.equal(serial.includes('--local-mode-api'),true);
    assert.equal(serial[serial.indexOf('--stage')+1],'final-stdlib');
    if(['windows-x64','darwin-x64'].includes(platform)){
      assert.equal(serial[serial.indexOf('--platform')+1],platform);
      assert.equal(serial[serial.indexOf('--native')+1],'../base/native');
    }
  }
});

test('Windows stdlib build normalizes CANGJIE_HOME, --target-lib and --include to forward slashes',linux,t=>{
  const dir=fixture(t);
  const src=path.join(dir,'a\\cjcj\\src'),sdk=path.join(dir,'a\\cjcj\\stage1'),rt=path.join(dir,'a\\cjcj\\rt'),out=path.join(dir,'a\\cjcj\\out'),inc=path.join(dir,'a\\cjcj\\inc');
  const winTuple='windows_x86_64_cjnative',lib='lib/'+winTuple,run='runtime/'+lib,runtimeLib='libcangjie-runtime.dll';
  put(src+'/pcre2/header');put(rt+'/'+lib+'/rt.a');put(rt+'/'+run+'/'+runtimeLib,'validated R');
  put(inc+'/cangjie/CHIR/IR/AttributeInfo.h','namespace Cangjie::CHIR { class AttributeInfo {}; }');
  for(const rel of [lib+'/libcangjie-ast-support.a','schema/StdAstFormat.fbs','include/flatbuffers/StdAstFormat_generated.h',
    'third_party/flatbuffers/bin/flatc.exe'])put(sdk+'/'+rel,'native');
  const files=['modules/'+winTuple+'/std/std.core.cjo','modules/'+winTuple+'/std/std.ast.cjo',lib+'/libcangjie-std-core.a',
    run+'/libcangjie-std-core.dll','lib/libstdFFI.dll',lib+'/libcangjie-ast-support.a',
    'third_party/flatbuffers/modules/current'];
  put(src+'/std/build.py',`import json, os, pathlib, sys
with open('calls.jsonl','a') as f: print(json.dumps({'argv':sys.argv[1:],'home':os.environ.get('CANGJIE_HOME','')}),file=f)
if sys.argv[1]=='install':
 for rel in ${JSON.stringify(files)}:
  f=pathlib.Path(sys.argv[-1])/rel; f.parent.mkdir(exist_ok=True,parents=True); f.write_text('std')
`);
  cli('build-stdlib',['--stage','final-stdlib','--platform','windows-x64','--sources',src,'--runtime',rt,'--sdk',sdk,'--include',inc,'--out',out],
    noHeap,hardware(dir,16,4));
  const calls=fs.readFileSync(src+'/std/calls.jsonl','utf8').trim().split('\n').map(JSON.parse);
  const buildCall=calls.find(c=>c.argv[0]==='build');
  assert.ok(buildCall,'expected build invocation');
  assert.equal(buildCall.home.includes('\\'),false,'CANGJIE_HOME must not contain backslashes: '+buildCall.home);
  assert.ok(buildCall.home.endsWith('/a/cjcj/stage1'),buildCall.home);
  const targetLibs=buildCall.argv.filter(a=>a.startsWith('--target-lib='));
  assert.equal(targetLibs.length,2,JSON.stringify(targetLibs));
  for(const arg of targetLibs)assert.equal(arg.includes('\\'),false,'--target-lib must not contain backslashes: '+arg);
  const includeArg=buildCall.argv.find(a=>a.startsWith('--include='));
  assert.ok(includeArg,'expected --include arg');
  assert.equal(includeArg.includes('\\'),false,'--include must not contain backslashes: '+includeArg);
  assert.ok(includeArg.endsWith('/a/cjcj/inc'),includeArg);
  assert.equal(buildCall.argv.includes('--target-toolchain'),false,'Windows native stdlib must not pass --target-toolchain');
});

test('native Darwin stdlib passes --target-toolchain /usr/bin while Linux does not',linux,t=>{
  for(const [platform,winTuple,suffix,expectAppleToolchain] of [
    ['darwin-arm64','darwin_aarch64_cjnative','.dylib',true],
    ['linux-x64','linux_x86_64_cjnative','.so',false],
  ]){
    const {src,sdk,rt,out}=stdlibFixture(t,winTuple,suffix);
    cli('build-stdlib',['--stage','bootstrap-stdlib-rebuild','--platform',platform,'--sources',src,'--runtime',rt,'--sdk',sdk,'--out',out],
      noHeap,hardware(path.dirname(src),16,4));
    const build=JSON.parse(fs.readFileSync(src+'/std/calls.jsonl','utf8').split('\n')[1]);
    const idx=build.indexOf('--target-toolchain');
    if(expectAppleToolchain){
      assert.ok(idx>=0,'expected --target-toolchain for '+platform+': '+JSON.stringify(build));
      assert.equal(build[idx+1],'/usr/bin');
    }else{
      assert.equal(idx,-1,'unexpected --target-toolchain for '+platform+': '+JSON.stringify(build));
    }
  }
});

test('stdlib helpers normalize Windows drive paths for CMake and select Apple /usr/bin on native Darwin',()=>{
  const winEnv=stdlibBuildEnvironment('D:\\a\\cjcj\\stage1','windows-x64',{cjHeapSize:'4096MB',jobs:'4',base:{PATH:'C:\\Windows'}});
  assert.equal(winEnv.CANGJIE_HOME,'D:/a/cjcj/stage1');
  assert.equal(winEnv.CANGJIE_HOME.includes('\\'),false);
  assert.equal(winEnv.cjHeapSize,'4096MB');
  assert.equal(winEnv.CANGJIE_BUILD_JOBS,'4');
  // cleanSdkEnvironment stays untouched for non-stdlib callers.
  assert.equal(cleanSdkEnvironment('D:\\a\\cjcj\\stage1','windows-x64',{PATH:'C:\\Windows'}).CANGJIE_HOME,'D:\\a\\cjcj\\stage1');

  const winArgs=stdlibNativeTargetArgs({os:'win32',stdlib:'D:\\a\\cjcj\\src\\std',snap:'D:\\a\\cjcj\\out.work\\runtime-input'});
  assert.deepEqual(winArgs,[
    '--target-lib=D:/a/cjcj/src/std/build/build/lib',
    '--target-lib=D:/a/cjcj/out.work/runtime-input',
  ]);
  assert.equal(stdlibCmakePath('D:\\a\\cjcj\\include','win32'),'D:/a/cjcj/include');
  assert.equal(stdlibCmakePath('/opt/a\\b','linux'),'/opt/a\\b');

  assert.deepEqual(stdlibNativeTargetArgs({os:'darwin',stdlib:'/tmp/stdlib',snap:'/tmp/snap'}),[
    '--target-toolchain','/usr/bin',
    '--target-lib=/tmp/stdlib/build/build/lib',
    '--target-lib=/tmp/snap',
  ]);
  assert.deepEqual(stdlibNativeTargetArgs({os:'linux',stdlib:'/tmp/stdlib',snap:'/tmp/snap'}),[
    '--target-lib=/tmp/stdlib/build/build/lib',
    '--target-lib=/tmp/snap',
  ]);
});

const windowsLinkMembers=['cjc','codegen','compiler_unittest'];
const supportOnlyMembers=['sema','driver','frontend','frontend_tool'];

test('standalone Linux harness resolves both libraries from the member directory',()=>{
  const manifest=fs.readFileSync(path.join(repo,'packages/compiler_unittest/cjpm.toml'),'utf8');
  for(const arch of ['x86_64','aarch64']){
    const section='[target.'+arch+'-unknown-linux-gnu.ffi.c]';
    const ffi=manifest.split(section)[1].split('[')[0];
    assert.ok(ffi.includes('cjselfhost_test = { path = "../../runtime_shim" }'));
    const flags=effectiveLinkOptions(manifest,'linux_'+arch);
    assert.ok(flags.includes('-lcjselfhost_support'));
    assert.ok(flags.includes('runtime_shim/libcjcj-llvm-passes.a'));
    assert.ok(!flags.some(arg=>arg.startsWith('runtime_shim/')&&arg!=='runtime_shim/libcjcj-llvm-passes.a'));
  }
});

test('Darwin and MinGW link native test inputs for compiler_unittest and keep frontend packages independent',()=>{
  for(const platform of ['darwin_aarch64','darwin_x86_64','windows_x86_64']){
    const windows=platform==='windows_x86_64';
    const flags=windows
      ? ['--stack=0x4000000','${CANGJIE_HOME}/third_party/llvm/bin/libLLVM-${LLVM_VERSION}.dll',
        '${CANGJIE_HOME}/third_party/llvm/bin/libLLVM-Foundation-${LLVM_VERSION}.dll',
        '${CANGJIE_HOME}/bin/libc++.dll','${CANGJIE_HOME}/bin/libunwind.dll']
      : ['-export_dynamic','-lc++','${CANGJIE_HOME}/third_party/llvm/lib/libLLVM.dylib',
        '-rpath','${CANGJIE_HOME}/third_party/llvm/lib'];
    const harness=fs.readFileSync(path.join(repo,'packages/compiler_unittest/cjpm.toml'),'utf8');
    const options=effectiveLinkOptions(harness,platform);
    for(const input of ['runtime_shim/cjselfhost_llvmshim.o','runtime_shim/cjc_llvm_backend.o',...flags])
      assert.ok(options.includes(input),platform+' '+input);
    for(const member of supportOnlyMembers){
      const manifest=fs.readFileSync(path.join(repo,'packages',member,'cjpm.toml'),'utf8');
      assert.deepEqual(effectiveLinkOptions(manifest,platform),['runtime_shim/libcjselfhost_support.a'],platform+' '+member);
    }
  }
});

function windowsCompilerLinkFixture(t,toolchain='mingw toolchain'){
  const dir=fixture(t),source=dir+'/src',sdk=dir+'/sdk',mingw=dir+'/'+toolchain;
  put(source+'/cjpm.toml',fs.readFileSync(path.join(repo,'cjpm.toml'),'utf8'));
  put(source+'/packages/basic/src/Version.cj','package basic');
  const lib=path.join(mingw,'x86_64-w64-mingw32/lib');
  put(sdk+'/third_party/llvm/bin/libLLVM-23.1.dll','dll');
  put(sdk+'/third_party/llvm/bin/libLLVM-Foundation-23.1.dll','dll');
  for(const name of ['libc++','libunwind']){
    put(path.join(lib,name+'.a'),'static');
    put(path.join(lib,name+'.dll.a'),'import');
  }
  for(const member of [...windowsLinkMembers,...supportOnlyMembers]){
    const rel='packages/'+member+'/cjpm.toml';
    put(source+'/'+rel,fs.readFileSync(path.join(repo,rel),'utf8'));
  }
  return {source,sdk,mingw,lib};
}

test('MinGW pass archive links keep LLVM 23 system libraries in the CLI override',async t=>{
  const {source,sdk,mingw}=windowsCompilerLinkFixture(t);
  const archive='runtime_shim/libcjcj-llvm-passes.a';
  const libraries=['-lntdll','-lpsapi','-lshell32','-lole32','-luuid','-ladvapi32','-lws2_32'];
  function check(flags,name){
    const last=flags.lastIndexOf(archive);
    assert.ok(last>=0,name+' missing pass archive');
    for(const lib of libraries) assert.ok(flags.indexOf(lib)>last,name+' missing '+lib+' after pass archive');
  }
  const override=await buildWindowsCompilerOverrideLinkOption(source,sdk,mingw,path.join(source,'.native-link'));
  check(override.split(/\s+/),'--override-link-option');
});

test('Windows stages replace both LLVM version placeholders with the selected SDK DLLs',async t=>{
  const {source,sdk,mingw}=windowsCompilerLinkFixture(t,'mingw');
  const expected=['libLLVM-23.1.dll','libLLVM-Foundation-23.1.dll'].map(name=>
    fs.realpathSync(path.join(sdk,'third_party/llvm/bin',name)).replaceAll('\\','/'));
  const check=flags=>assert.deepEqual(flags.filter(arg=>arg.includes('/third_party/llvm/bin/')),expected);
  const override=await buildWindowsCompilerOverrideLinkOption(source,sdk,mingw,path.join(source,'.native-link'));
  check(override.split(/\s+/));
});

test('Windows compiler links fail closed when target.x86_64-w64-mingw32 is absent',async t=>{
  const {source,sdk,mingw}=windowsCompilerLinkFixture(t);
  const file=path.join(source,'packages/cjc/cjpm.toml');
  const before=fs.readFileSync(file,'utf8').replace(/\[target\.x86_64-w64-mingw32\]\n.*\n/,'');
  fs.writeFileSync(file,before);
  await assert.rejects(buildWindowsCompilerOverrideLinkOption(source,sdk,mingw,path.join(source,'.native-link')),/WINDOWS_COMPILER_LINK_INPUT/);
  assert.equal(fs.readFileSync(file,'utf8'),before);
});

test('Windows response files link both shim objects and the exact C++ runtime import libraries',async t=>{
  const {source,sdk,mingw,lib}=windowsCompilerLinkFixture(t);
  const file=path.join(source,'packages/cjc/cjpm.toml'),before=fs.readFileSync(file,'utf8');
  const flags=(await buildWindowsCompilerOverrideLinkOption(source,sdk,mingw,path.join(source,'.native-link'))).split(/\s+/);
  assert.equal(flags.at(-1),'@.native-link/cjc.rsp');
  for(const shim of ['cjc_llvm_backend.o','cjselfhost_llvmshim.o'])assert.ok(flags.includes('runtime_shim/'+shim),shim);
  const lines=fs.readFileSync(path.join(source,'.native-link/cjc.rsp'),'utf8').split('\n');
  assert.ok(lines.some(line=>line.endsWith('/libLLVM-23.1.dll"')));
  for(const dll of ['libc++.dll.a','libunwind.dll.a']){
    const library=fs.realpathSync(path.join(lib,dll));
    assert.ok(lines.includes('"'+library.replaceAll('\\','/')+'"'),library);
  }
  for(const bare of ['-lc++','-lunwind'])assert.ok(!flags.includes(bare)&&!lines.includes('"'+bare+'"'),bare);
  assert.equal(fs.readFileSync(file,'utf8'),before);
});

for(const missing of ['libc++.dll.a','libunwind.dll.a']){
  test('Windows response files require '+missing+' even when static runtimes exist',async t=>{
    const {source,sdk,mingw,lib}=windowsCompilerLinkFixture(t);
    const file=path.join(lib,missing);
    fs.unlinkSync(file);
    await assert.rejects(buildWindowsCompilerOverrideLinkOption(source,sdk,mingw,path.join(source,'.native-link')),error=>{
      assert.ok(error.message.includes('Windows C++ runtime import library required: '+file),error.message);
      return true;
    });
  });
}

test('Windows C++ runtime import verification checks cjc.exe -> libc++.dll and libc++.dll -> libunwind.dll',()=>{
  const binary='cjc.exe',cxxDll='libc++.dll';
  const coffImport=name=>`Import {\n  Name: ${name}\n  ImportLookupTableRVA: 0x1000\n  Symbol: fixture (0)\n}\n`;
  const header='\nFile: cjc.exe\nFormat: COFF-x86-64\nArch: x86_64\nAddressSize: 64bit\n';
  const cxx=coffImport('libc++.dll'),unwind=coffImport('libunwind.dll');
  // Real cjc.exe (-fno-exceptions) imports libc++.dll directly without a direct libunwind.dll entry.
  verifyWindowsCxxRuntimeImports(header+cxx,binary);
  verifyWindowsCxxRuntimeImports((header+coffImport('LiBc++.DlL')).replaceAll('\n','\r\n'),binary);
  verifyWindowsCxxRuntimeImports(header+cxx+unwind,binary);
  const badCjc=header+unwind+coffImport('libc++.dll.old')+`DelayImport {\n  Name: libc++.dll\n}\n`;
  assert.throws(()=>verifyWindowsCxxRuntimeImports(badCjc,binary),{
    message:`Missing Windows C++ runtime imports in ${binary}: libc++.dll`,
  });
  assert.throws(()=>verifyWindowsCxxRuntimeImports('',binary),{
    message:`Missing Windows C++ runtime imports in ${binary}: libc++.dll`,
  });
  // Staged libc++.dll carries the transitive dependency on libunwind.dll.
  verifyWindowsCxxRuntimeImports((header+coffImport('LIBUNWIND.DLL')).replaceAll('\n','\r\n'),cxxDll,['libunwind.dll']);
  assert.throws(()=>verifyWindowsCxxRuntimeImports(header+coffImport('libunwind.dll.old'),cxxDll,['libunwind.dll']),{
    message:`Missing Windows C++ runtime imports in ${cxxDll}: libunwind.dll`,
  });
  // Ordinal-only imports (e.g. msvcrt.dll#0 from unrecognized IMPORT_NAME_EXPORTAS) must fail closed.
  const namedZeroHint=header+cxx+`Import {\n  Name: msvcrt.dll\n  ImportLookupTableRVA: 0x2000\n  Symbol: atexit (0)\n  Symbol: exit (0)\n}\n`;
  verifyWindowsCxxRuntimeImports(namedZeroHint,binary);
  const badOrdSymbol=header+cxx+`Import {\n  Name: msvcrt.dll\n  ImportLookupTableRVA: 0x2000\n  Symbol:  (0)\n}\n`;
  assert.throws(()=>verifyWindowsCxxRuntimeImports(badOrdSymbol,binary),{
    message:`Unexpected Windows ordinal-only imports in ${binary}: msvcrt.dll#0`,
  });
  const badOrdField=header+cxx+`Import {\n  Name: msvcrt.dll\n  ImportLookupTableRVA: 0x2000\n  Ordinal: 42\n}\n`;
  assert.throws(()=>verifyWindowsCxxRuntimeImports(badOrdField,binary),{
    message:`Unexpected Windows ordinal-only imports in ${binary}: msvcrt.dll#42`,
  });
});

test('stage1 rebuilds cjselfhost_llvmshim.cpp when cached native-base shim lacks required CJC* exports',linux,t=>{
  const {dir,src,host,native,out,exec}=compilerFixture(t);
  // Simulate a stale native-base cached shim missing CJCLLVMHasStoreCJStrength.
  put(dir+'/bin/llvm-nm','#!/bin/sh\nprintf "0000000000000000 T LLVMSelfhostInitTargetComponent\\n"\n',0o755);
  put(host+'/tools/bin/cjpm',`#!/bin/sh
${cjpmHelp}set -eu
grep -Fq -- '-c runtime_shim/cjselfhost_llvmshim.cpp' runtime_shim/cjselfhost_llvmshim.o
grep -Fq -- '-I${native}/third_party/llvm/include' runtime_shim/cjselfhost_llvmshim.o
mkdir -p "$3/release/bin"
echo stage1 > "$3/release/bin/cjc"
`,0o755);
  exec(process.execPath,['build/build-compiler.mjs','--stage','stage1','--host-sdk',host,'--native',native,'--out',out]);
  assert.equal(fs.readFileSync(out+'/bin/cjc-stage1','utf8').trim(),'stage1');
});

test('build-runtime relies on runtime install for cjthread/aio archives without recursive salvage',()=>{
  const src=fs.readFileSync(path.join(repo,'build/build-runtime.mjs'),'utf8');
  assert.doesNotMatch(src,/cjthread-build/);
  assert.match(src,/missing pure-Cangjie runtime artifact/);
});

test('compilerCliOverrideArgs and buildUnixCompilerOverrideLinkOption emit CLI overrides without mutating manifests',async t=>{
  const dir=fixture(t);
  assert.deepEqual(
    compilerCliOverrideArgs({bootstrapO1:true,source:dir,linkOption:'-rpath $ORIGIN'}),
    ['--opt-level','1','--override-compile-option',`--trimpath ${JSON.stringify(path.resolve(dir).replaceAll('\\','/'))}`,'--override-link-option','-rpath $ORIGIN'],
  );
  assert.deepEqual(
    compilerCliOverrideArgs({source:dir,debug:true,linkOption:''}),
    [],
  );
  const workspaceToml='[workspace]\nlink-option = "runtime_shim/cjc_runtime_config.o"\n';
  put(path.join(dir,'cjpm.toml'),workspaceToml);
  const pkgText='[target.x86_64-unknown-linux-gnu]\nlink-option = "--export-dynamic -rpath /stale runtime_shim/cjselfhost_llvmshim.o"\n';
  const {linkOption,temp}=await buildUnixCompilerOverrideLinkOption(
    dir,pkgText,'linux_x86_64',sdkPlatform('linux-x64'),{stage1:false,host:dir+'/host',native:dir+'/native'},
  );
  assert.ok(temp&&fs.existsSync(path.join(temp,'linux-rpath.rsp')));
  assert.ok(linkOption.includes('runtime_shim/cjc_runtime_config.o'),linkOption);
  assert.match(linkOption,/runtime_shim\/cjselfhost_llvmshim\.o @\.native-link\/linux-rpath\.rsp$/);
  assert.doesNotMatch(linkOption,/\/stale/);

  const darwinPkgText='[target.aarch64-apple-darwin]\nlink-option = "runtime_shim/cjselfhost_llvmshim.o ${CANGJIE_HOME}/third_party/llvm/lib/libLLVM.dylib"\n';
  const darwinOverride=await buildUnixCompilerOverrideLinkOption(
    dir,darwinPkgText,'darwin_aarch64',sdkPlatform('darwin-arm64'),{stage1:false,host:dir+'/host',native:dir+'/native'},
  );
  assert.ok(darwinOverride.linkOption.includes('runtime_shim/cjc_runtime_config.o'),darwinOverride.linkOption);
  assert.match(darwinOverride.linkOption,/-rpath @executable_path\/\.\.\/third_party\/llvm\/lib/);

  const winSrc=path.join(dir,'win-src'),winSdk=path.join(dir,'win-sdk'),winMingw=path.join(dir,'win-mingw');
  put(path.join(winSrc,'cjpm.toml'),workspaceToml);
  put(path.join(winSrc,'packages/cjc/cjpm.toml'),
    '[target.x86_64-w64-mingw32]\nlink-option = "--stack=0x4000000 ${CANGJIE_HOME}/third_party/llvm/bin/libLLVM-23.1.dll ${CANGJIE_HOME}/third_party/llvm/bin/libLLVM-Foundation-23.1.dll ${CANGJIE_HOME}/bin/libc++.dll ${CANGJIE_HOME}/bin/libunwind.dll"\n');
  put(path.join(winSdk,'third_party/llvm/bin/libLLVM-23.1.dll'),'llvm');
  put(path.join(winSdk,'third_party/llvm/bin/libLLVM-Foundation-23.1.dll'),'llvmf');
  put(path.join(winMingw,'x86_64-w64-mingw32/lib/libc++.dll.a'),'cxx');
  put(path.join(winMingw,'x86_64-w64-mingw32/lib/libunwind.dll.a'),'unwind');
  const winLink=await buildWindowsCompilerOverrideLinkOption(winSrc,winSdk,winMingw,path.join(winSrc,'.native-link'));
  assert.ok(winLink.includes('runtime_shim/cjc_runtime_config.o'),winLink);
  assert.match(winLink,/--stack=0x4000000/);
  assert.match(winLink,/libLLVM-23\.1\.dll/);
  assert.match(winLink,/libc\+\+\.dll\.a/);

  // Non-zero cjpm build --help exit must fail closed even if output mentions flag names.
  const brokenCjpm=path.join(dir,'broken-cjpm');
  put(brokenCjpm,'#!/bin/sh\necho "--opt-level --override-compile-option --override-link-option"\nexit 2\n',0o755);
  assert.throws(()=>requireCjpmCliOverrides(brokenCjpm,process.env),/cannot run .*broken-cjpm build --help: exit 2/);
  assert.throws(()=>requireCjpmCliOverrides(path.join(dir,'no-cjpm'),process.env),/cannot run .*no-cjpm build --help: .*ENOENT/);
  const oldCjpm=path.join(dir,'old-cjpm');
  put(oldCjpm,'#!/bin/sh\necho "--opt-level --target-dir"\n',0o755);
  assert.throws(()=>requireCjpmCliOverrides(oldCjpm,process.env),
    /unsupported cjpm .*old-cjpm: no --override-compile-option, --override-link-option\. Use cjcj 0\.0\.7 or later/);
});

test('build-compiler uses CLI overrides and preserves release/bin when cjpm supports them',linux,t=>{
  const dir=fixture(t),host=dir+'/host',native=dir+'/native',parent=dir+'/parent',std=dir+'/std',src=dir+'/src';
  const tuple=sdkPlatform('linux-x64').tuple;
  const git=spawnSync('git',['rev-parse','--absolute-git-dir'],{cwd:repo,encoding:'utf8'});
  assert.equal(git.status,0);
  put(dir+'/bin/strip','#!/bin/sh\nexit 0\n',0o755);
  put(host+'/LICENSE','license');
  put(host+'/Open_Source_Software_Notice.docx','notice');
  put(host+'/tools/bin/cjpm',`#!/bin/sh
if [ "$1" = "build" ] && [ "$2" = "--help" ]; then
  printf '%s\\n' "--opt-level --override-compile-option --override-link-option"
  exit 0
fi
printf '%s\\n' "$@" > "$RECORD_ARGS"
cp "$PWD/cjpm.toml" "$RECORD_TOML"
cp "$PWD/packages/cjc/cjpm.toml" "$RECORD_PKG_TOML"
tdir=""
prev=""
for a in "$@"; do
  if [ "$prev" = "--target-dir" ]; then tdir="$a"; break; fi
  prev="$a"
done
if [ -f "$tdir/release/bin/stale-marker" ]; then
  printf 'preserved' > "$RECORD_BIN_STATE"
else
  printf 'deleted' > "$RECORD_BIN_STATE"
fi
mkdir -p "$tdir/release/bin"
printf 'built' > "$tdir/release/bin/cjc"
`,0o755);
  assert.doesNotThrow(()=>requireCjpmCliOverrides(host+'/tools/bin/cjpm',process.env));
  put(native+'/third_party/llvm/lib/libLLVM.so.23.1','LLVM');
  put(native+'/third_party/llvm/bin/lldb');
  put(native+'/third_party/flatbuffers/bin/flatc','#!/bin/sh\nexit 0\n',0o755);
  const origToml='[workspace]\ncompile-option = "-O2"\n';
  const origPkgToml='[package]\n[target.x86_64-unknown-linux-gnu]\nlink-option = "--export-dynamic runtime_shim/cjselfhost_llvmshim.o"\n';
  put(src+'/cjpm.toml',origToml);
  put(src+'/packages/cjc/cjpm.toml',origPkgToml);
  put(src+'/runtime_shim/build_shim.mjs',`import fs from 'node:fs'; for(const n of ['cjselfhost_llvmshim','cjc_llvm_backend','cjc_runtime_config','cjc_heap_defaults','cjc_mimalloc'])fs.writeFileSync('runtime_shim/'+n+'.o','fixture'); fs.writeFileSync('runtime_shim/libcjselfhost_support.a','support-archive');`);
  put(src+'/schema/StdxChirFormat.fbs');put(src+'/schema/chir-attributes.txt');
  put(src+'/packages/chir/src/Enums.cj','public func AttributeIndex(attr: Attribute): Int64 {\ncase Attribute.Debug => 0\n}\n');
  put(parent+'/bin/cjc','parent');
  put(parent+'/bin/cjc-frontend','parent');
  put(parent+'/tools/bin/chir-dis','parent');
  put(parent+'/third_party/flatbuffers/bin/flatc','#!/bin/sh\nexit 0\n',0o755);
  put(parent+'/third_party/llvm/lib/libLLVM.so.23.1','LLVM');
  put(parent+'/third_party/llvm/bin/lldb');
  put(std+'/modules/'+tuple+'/current','std');
  put(std+'/lib/'+tuple+'/current','std');
  put(std+'/runtime/lib/'+tuple+'/current','R');
  const targetDir=dir+'/inc-target';
  put(targetDir+'/release/bin/stale-marker','keep');
  const seenArgs=dir+'/args.txt',seenToml=dir+'/seen.toml',seenPkgToml=dir+'/seen-pkg.toml',binState=dir+'/bin-state.txt';
  cli('build-compiler',
    ['--stage','stage2','--incremental','--target-dir',targetDir,'--sdk',parent,'--std',std,
      '--native',native,'--host-sdk',host,'--source',src,'--out',dir+'/out-stage2'],
    {PATH:dir+'/bin:'+process.env.PATH,GIT_DIR:git.stdout.trim(),
      RECORD_ARGS:seenArgs,RECORD_TOML:seenToml,RECORD_PKG_TOML:seenPkgToml,RECORD_BIN_STATE:binState});
  const argv=fs.readFileSync(seenArgs,'utf8').trim().split('\n');
  assert.ok(!argv.includes('--opt-level'),'stage2 is built by our stage1 and keeps -O2');
  assert.match(argv[argv.indexOf('--override-compile-option')+1],/^--trimpath "[^"]*" --runtime-abi=legacy-c$/,'stage2 overrides only --trimpath and --runtime-abi=legacy-c');
  assert.ok(argv.includes('--override-link-option'),JSON.stringify(argv));
  assert.equal(fs.readFileSync(seenToml,'utf8'),origToml,'workspace cjpm.toml must not be mutated');
  assert.equal(fs.readFileSync(seenPkgToml,'utf8'),origPkgToml,'packages/cjc/cjpm.toml must not be mutated');
  assert.equal(fs.readFileSync(binState,'utf8'),'preserved','incremental build with CLI-capable cjpm must preserve release/bin');
});

test('test-sdk packages runs workspace and compiler_unittest with separate XML reports and an isolated tmp',linux,t=>{
  const dir=fixture(t),sdk=path.join(dir,'sdk'),fakeRepo=path.join(dir,'repo'),records=path.join(dir,'records.jsonl');
  put(fakeRepo+'/tests/gates/objc_preamble_unit.py',`import json, os, sys
out = sys.argv[sys.argv.index('--out') + 1]
tmp = os.environ.get('TMPDIR')
with open(${JSON.stringify(records)}, 'a') as f:
    print(json.dumps({
        'step': 'objc',
        'work': os.path.dirname(out),
        'TMPDIR': tmp, 'TEMP': os.environ.get('TEMP'), 'TMP': os.environ.get('TMP'),
        'exists': bool(tmp) and os.path.isdir(tmp),
    }), file=f)
`);
  put(sdk+'/tools/bin/cjpm',`#!/usr/bin/env python3
import json, os, sys
tmp = os.environ.get('TMPDIR')
target = sys.argv[sys.argv.index('--target-dir') + 1]
with open(${JSON.stringify(records)}, 'a') as f:
    print(json.dumps({
        'step': 'cjpm',
        'args': sys.argv[1:],
        'work': os.path.dirname(target),
        'imports': os.environ['OBJC_PREAMBLE_IMPORTS'],
        'TMPDIR': tmp, 'TEMP': os.environ.get('TEMP'), 'TMP': os.environ.get('TMP'),
        'exists': bool(tmp) and os.path.isdir(tmp),
    }), file=f)
`,0o755);
  for(const extra of [{},{TMPDIR:'',TEMP:'',TMP:''}]){
    fs.rmSync(records,{force:true});
    const child=spawnSync(process.execPath,[path.join(repo,'build/test-sdk.mjs'),'--mode','packages','--platform','linux-x64','--sdk',sdk,'--repo',fakeRepo],
      {cwd:repo,env:{PATH:process.env.PATH,HOME:dir,...extra},encoding:'utf8'});
    assert.equal(child.status,0,child.stderr);
    const rows=fs.readFileSync(records,'utf8').trim().split('\n').map(JSON.parse);
    assert.deepEqual(rows.map(r=>r.step),['objc','cjpm','cjpm']);
    const [fixture, workspace, compiler] = rows;
    assert.equal(workspace.args[0], 'test');
    assert.ok(!workspace.args.includes('-m'));
    assert.deepEqual(compiler.args.slice(0, 3), ['test', '-m', 'packages/compiler_unittest']);
    for (const run of [workspace, compiler]) {
      assert.equal(run.imports, path.join(fixture.work, 'objc/imports'));
      assert.ok(run.args.includes('--report-format=xml'));
    }
    const reports = '--report-path=' + path.join(fixture.work, 'reports');
    assert.ok(workspace.args.includes(reports));
    assert.ok(compiler.args.includes(reports + '/compiler_unittest'));
    for(const row of rows){
      const expected=path.join(row.work,'tmp');
      assert.equal(row.TMPDIR,expected);
      assert.equal(row.TEMP,expected);
      assert.equal(row.TMP,expected);
      assert.equal(row.exists,true);
    }
    assert.equal(fs.existsSync(rows[0].work),false,'work dir should be cleaned up on exit');
  }
});

test('test-sdk packages propagates failures from either cjpm test run', linux, t => {
  const dir = fixture(t);
  put(dir + '/tests/gates/objc_preamble_unit.py', '');
  put(dir + '/tools/bin/cjpm', `#!/usr/bin/env python3
import os, sys
suite = 'compiler_unittest' if '-m' in sys.argv else 'workspace'
if os.environ['FAIL_SUITE'] == suite:
    sys.exit(42)
`, 0o755);
  for (const suite of ['workspace', 'compiler_unittest']) {
    const child = spawnSync(process.execPath, [
      path.join(repo, 'build/test-sdk.mjs'), '--mode', 'packages', '--sdk', dir, '--repo', dir,
    ], { env: { PATH: process.env.PATH, HOME: dir, TMPDIR: dir, FAIL_SUITE: suite }, encoding: 'utf8' });
    assert.notEqual(child.status, 0);
    assert.match(child.stderr, /cjpm test .* exited 42/);
  }
});

const WINDOWS_CRT_OBJECTS=['crt2.o','dllcrt2.o','crtbegin.o','CRT_glob.o','crtend.o'];
function startStageFixture(t,platformKey){
  const dir=fixture(t),p=sdkPlatform(platformKey);
  const parent=path.join(dir,'parent'),host=path.join(dir,'host'),native=path.join(dir,'native');
  const std=path.join(dir,'std'),out=path.join(dir,'out');
  put(path.join(host,'LICENSE'),'host license');
  put(path.join(host,'Open_Source_Software_Notice.docx'),'notice');
  put(path.join(host,'tools/bin/LSPServer'+p.exe),'official only');
  put(path.join(native,'third_party/llvm',p.llvmDirectory,p.llvmLibrary),'native llvm');
  if(p.os==='win32'){
    put(path.join(native,'bin/libc++.dll'),'native libc++');
    put(path.join(native,'bin/libunwind.dll'),'native libunwind');
  }
  put(path.join(std,'modules',p.tuple,'std/std.core.cjo'),'std core');
  put(path.join(std,'runtime/lib',p.tuple,'libcangjie-runtime'+p.shared),'std runtime');
  put(path.join(parent,'bin/cjc'+p.exe),'prev compiler');
  put(path.join(parent,'bin/cjc-frontend'+p.exe),'prev compiler');
  put(path.join(parent,'tools/bin/chir-dis'+p.exe),'prev compiler');
  return {parent,host,native,std,out,p};
}
function seedMingw(root,tag,objects=WINDOWS_CRT_OBJECTS){
  for(const crt of objects)put(path.join(root,'third_party/mingw/lib',crt),tag+':'+crt);
  put(path.join(root,'third_party/mingw/bin/mingw-tool.exe'),tag+':tool');
}

test('native stages retain the seed package manager for subsequent SDK builds',t=>{
  const {parent,host,native,std,out,p}=startStageFixture(t,'linux-x64');
  for(const file of ['tools/bin/cjpm','tools/config/cangjie-repo.toml']){
    put(path.join(parent,file),'seed');
    put(path.join(host,file),'old host');
  }
  startStage(parent,host,native,std,out,p);
  for(const file of ['tools/bin/cjpm','tools/config/cangjie-repo.toml'])
    assert.equal(fs.readFileSync(path.join(out,file),'utf8'),'seed');
  assert.equal(fs.existsSync(path.join(out,'tools/bin/LSPServer')),false);
});

test('startStage with preferHostCjpm refreshes cjpm from host for full-bootstrap stage 2',t=>{
  const {parent,host,native,std,out,p}=startStageFixture(t,'linux-x64');
  for(const file of ['tools/bin/cjpm','tools/config/cangjie-repo.toml']){
    put(path.join(parent,file),'stale-0.0.7');
    put(path.join(host,file),'pinned-host');
  }
  startStage(parent,host,native,std,out,p,{preferHostCjpm:true});
  for(const file of ['tools/bin/cjpm','tools/config/cangjie-repo.toml'])
    assert.equal(fs.readFileSync(path.join(out,file),'utf8'),'pinned-host');
  assert.equal(fs.readFileSync(path.join(out,'bin/cjc'),'utf8'),'prev compiler');
});

test('schema/chir-attributes.txt lists the wire attributes in AttributeIndex bit order',()=>{
  const names=fs.readFileSync(path.join(repo,'schema/chir-attributes.txt'),'utf8').split('\n')
    .map(line=>line.trim()).filter(line=>line&&!line.startsWith('#'));
  const enums=fs.readFileSync(path.join(repo,'packages/chir/src/Enums.cj'),'utf8');
  const body=/public func AttributeIndex\(attr: Attribute\): Int64 \{([\s\S]*?)\n\}/.exec(enums)[1];
  const arms=[...body.matchAll(/case Attribute\.(\w+) => (\d+)\s*$/gm)].map(([,name,bit])=>[name,Number(bit)]);
  assert.equal(arms.length,body.match(/\bcase\b/g).length,'every AttributeIndex arm is parsed');
  // Bits from 64 up never reach the serialized 64-bit attribute word.
  const wire=arms.filter(([,bit])=>bit<64).sort((a,b)=>a[1]-b[1]);
  assert.deepEqual(names.map((name,bit)=>[name,bit]),wire);
});

test('startStage takes cjdb libraries from the native compiler without importing its runtime',t=>{
  for(const platform of ['linux-x64','linux-aarch64','darwin-x64','darwin-arm64','windows-x64']){
    const {parent,host,native,std,out,p}=startStageFixture(t,platform);
    const lib=path.join('runtime/lib',p.tuple,'libboundscheck'+p.shared);
    const files=[lib];
    if(p.os==='win32'){
      seedMingw(native,'native');
      files.push('third_party/llvm/bin/libboundscheck.dll');
    }
    for(const file of files)put(path.join(native,file),'cjdb');
    put(path.join(native,'runtime/lib',p.tuple,'unrelated'),'unused');
    startStage(parent,host,native,std,out,p,{winToolchain:''});
    for(const file of files)assert.equal(fs.readFileSync(path.join(out,file),'utf8'),'cjdb',platform);
    assert.equal(fs.existsSync(path.join(out,'runtime/lib',p.tuple,'unrelated')),false);
  }
});

test('startStage stages third_party/mingw on Windows from host, native (preferred), or parent',t=>{
  // Real CI stage2/stage3 path: official host SDK supplies third_party/mingw.
  {
    const {parent,host,native,std,out,p}=startStageFixture(t,'windows-x64');
    seedMingw(host,'host');
    put(path.join(host,'third_party/mingw/lib/libpthread.a'),'host:libpthread.a');
    startStage(parent,host,native,std,out,p,{winToolchain:''});
    for(const crt of WINDOWS_CRT_OBJECTS){
      assert.equal(fs.readFileSync(path.join(out,'third_party/mingw/lib',crt),'utf8'),'host:'+crt);
    }
    assert.equal(fs.readFileSync(path.join(out,'third_party/mingw/bin/mingw-tool.exe'),'utf8'),'host:tool');
    assert.equal(fs.readFileSync(path.join(out,'third_party/mingw/lib/libpthread.a'),'utf8'),'host:libpthread.a');
    assert.equal(fs.existsSync(path.join(out,'tools/bin/LSPServer.exe')),false,'bootstrap tools stay excluded');
    assert.equal(fs.readFileSync(path.join(out,'bin/libc++.dll'),'utf8'),'native libc++');
    assert.equal(fs.readFileSync(path.join(out,'bin/libunwind.dll'),'utf8'),'native libunwind');
  }
  // Native third_party/mingw takes precedence over host and parent when present.
  {
    const {parent,host,native,std,out,p}=startStageFixture(t,'windows-x64');
    seedMingw(native,'native');
    seedMingw(host,'host');
    seedMingw(parent,'parent');
    startStage(parent,host,native,std,out,p,{winToolchain:''});
    for(const crt of WINDOWS_CRT_OBJECTS){
      assert.equal(fs.readFileSync(path.join(out,'third_party/mingw/lib',crt),'utf8'),'native:'+crt);
    }
  }
  // Parent fallback supports stage3 when host omits third_party/mingw.
  {
    const {parent,host,native,std,out,p}=startStageFixture(t,'windows-x64');
    seedMingw(parent,'parent');
    startStage(parent,host,native,std,out,p,{winToolchain:''});
    for(const crt of WINDOWS_CRT_OBJECTS){
      assert.equal(fs.readFileSync(path.join(out,'third_party/mingw/lib',crt),'utf8'),'parent:'+crt);
    }
  }
});

test('startStage fails closed on Windows when third_party/mingw or required CRT objects are missing',t=>{
  {
    const {parent,host,native,std,out,p}=startStageFixture(t,'windows-x64');
    assert.throws(()=>startStage(parent,host,native,std,out,p,{winToolchain:''}),/missing Windows MinGW sysroot/);
  }
  for(const omitted of WINDOWS_CRT_OBJECTS){
    const {parent,host,native,std,out,p}=startStageFixture(t,'windows-x64');
    seedMingw(host,'host',WINDOWS_CRT_OBJECTS.filter(crt=>crt!==omitted));
    assert.throws(()=>startStage(parent,host,native,std,out,p,{winToolchain:''}),
      new RegExp('missing Windows MinGW CRT object: third_party/mingw/lib/'+omitted.replace('.','\\.')));
  }
});

test('startStage neither copies nor requires third_party/mingw on non-Windows platforms',t=>{
  for(const platformKey of ['linux-x64','darwin-arm64']){
    // Missing everywhere: succeeds without creating third_party/mingw.
    {
      const {parent,host,native,std,out,p}=startStageFixture(t,platformKey);
      startStage(parent,host,native,std,out,p,{winToolchain:path.join(path.dirname(out),'missing-toolchain')});
      assert.equal(fs.existsSync(path.join(out,'third_party/mingw')),false,platformKey+' absent');
    }
    // Present in native, host, and parent: still never copied on non-Windows.
    {
      const {parent,host,native,std,out,p}=startStageFixture(t,platformKey);
      seedMingw(native,'native');
      seedMingw(host,'host');
      seedMingw(parent,'parent');
      startStage(parent,host,native,std,out,p);
      assert.equal(fs.existsSync(path.join(out,'third_party/mingw')),false,platformKey+' present');
    }
  }
});

const WINDOWS_TOOLCHAIN_REQUIRED=['libpthread.a','libmsvcrt.a',...WINDOWS_CRT_OBJECTS,
  'libmingw32.a','libmingwex.a','libmoldname.a','libm.a'];
const WINDOWS_DYNAMIC_LIBS=[
  'libpthread.dll.a','libwinpthread.dll.a','pthread.dll.a','winpthread.dll.a','pthread.lib','libpthread.dll','pthread.dll',
  'libc++.dll.a','libunwind.dll.a','libomp.dll.a',
];

function seedMingwLibraries(lib,tag,files=WINDOWS_TOOLCHAIN_REQUIRED){
  for(const name of files)put(path.join(lib,name),tag+':'+name);
}

function setWindowsToolchainEnv(t,overrides){
  for(const [key,value] of Object.entries(overrides)){
    const previous=process.env[key];
    t.after(()=>{
      if(previous===undefined)delete process.env[key];
      else process.env[key]=previous;
    });
    if(value===undefined)delete process.env[key];
    else process.env[key]=value;
  }
}

test('startStage replaces the Windows SDK MinGW lib directory with a cohesive toolchain sysroot',t=>{
  const {parent,host,native,std,out,p}=startStageFixture(t,'windows-x64');
  const toolchain=path.join(path.dirname(out),'win-toolchain');
  const toolchainLib=path.join(toolchain,'x86_64-w64-mingw32/lib');
  const hostLib=path.join(host,'third_party/mingw/lib');
  const stagedLib=path.join(out,'third_party/mingw/lib');
  const shipped=[...WINDOWS_TOOLCHAIN_REQUIRED,'libwinpthread.a','libc++.a','libunwind.a','libomp.a','libkernel32.a'];
  seedMingw(host,'host');
  seedMingwLibraries(hostLib,'host',[...shipped,...WINDOWS_DYNAMIC_LIBS,'libstale_2022.a']);
  const staleArchive=path.join(hostLib,'libstale_2022.a');
  fs.chmodSync(staleArchive,0o444);
  seedMingwLibraries(toolchainLib,'toolchain',[...shipped,...WINDOWS_DYNAMIC_LIBS]);
  seedMingwLibraries(path.join(toolchain,'lib'),'flat decoy',shipped);
  setWindowsToolchainEnv(t,{CJCJ_WINDOWS_TOOLCHAIN:toolchain,MINGW_PATH:path.join(path.dirname(out),'ignored-mingw')});

  startStage(parent,host,native,std,out,p);

  for(const name of shipped){
    const file=path.join(stagedLib,name);
    assert.ok(fs.lstatSync(file).isFile(),name);
    assert.equal(fs.readFileSync(file,'utf8'),'toolchain:'+name,name);
  }
  assert.deepEqual(fs.readdirSync(stagedLib).sort(),shipped.sort());
  assert.equal(fs.readFileSync(path.join(out,'third_party/mingw/bin/mingw-tool.exe'),'utf8'),'host:tool');
  assert.equal(fs.statSync(staleArchive).mode&0o200,0,'host archive stays read-only');
  for(const name of WINDOWS_DYNAMIC_LIBS)assert.ok(fs.statSync(path.join(toolchainLib,name)).isFile(),name);
});

test('startStage accepts a flat MINGW_PATH and materializes the static libpthread.a alias',t=>{
  const {parent,host,native,std,out,p}=startStageFixture(t,'windows-x64');
  const toolchain=path.join(path.dirname(out),'flat-toolchain'),toolchainLib=path.join(toolchain,'lib');
  seedMingw(host,'host');
  seedMingwLibraries(toolchainLib,'flat',[...WINDOWS_TOOLCHAIN_REQUIRED.filter(name=>name!=='libpthread.a'),'libwinpthread.a']);
  const pthread=path.join(toolchainLib,'libpthread.a');
  if(process.platform==='win32')put(pthread,'flat:libwinpthread.a');
  else fs.symlinkSync('libwinpthread.a',pthread);
  setWindowsToolchainEnv(t,{CJCJ_WINDOWS_TOOLCHAIN:undefined,MINGW_PATH:toolchain});

  startStage(parent,host,native,std,out,p);

  const staged=path.join(out,'third_party/mingw/lib/libpthread.a');
  assert.ok(fs.lstatSync(staged).isFile());
  assert.equal(fs.readFileSync(staged,'utf8'),'flat:libwinpthread.a');
  assert.equal(fs.readFileSync(path.join(out,'third_party/mingw/lib/crt2.o'),'utf8'),'flat:crt2.o');
});

test('startStage installs the configured Windows sysroot when SDK MinGW libraries are absent',t=>{
  for(const hasTools of [false,true]){
    const {parent,host,native,std,out,p}=startStageFixture(t,'windows-x64');
    const toolchain=path.join(path.dirname(out),'win-toolchain');
    seedMingwLibraries(path.join(toolchain,'x86_64-w64-mingw32/lib'),'toolchain');
    if(hasTools)put(path.join(host,'third_party/mingw/bin/mingw-tool.exe'),'host:tool');

    startStage(parent,host,native,std,out,p,{winToolchain:toolchain});

    const staged=path.join(out,'third_party/mingw');
    assert.deepEqual(fs.readdirSync(path.join(staged,'lib')).sort(),[...WINDOWS_TOOLCHAIN_REQUIRED].sort());
    if(hasTools)assert.equal(fs.readFileSync(path.join(staged,'bin/mingw-tool.exe'),'utf8'),'host:tool');
  }
});

test('startStage rejects a configured Windows toolchain missing both MinGW lib layouts',t=>{
  const {parent,host,native,std,out,p}=startStageFixture(t,'windows-x64');
  const winToolchain=path.join(path.dirname(out),'missing-toolchain');
  seedMingw(host,'host');
  assert.throws(()=>startStage(parent,host,native,std,out,p,{winToolchain}),{
    message:'missing Windows toolchain MinGW lib directory under: '+winToolchain,
  });
});

test('startStage rejects each missing toolchain CRT object and core archive even when the host has it',t=>{
  for(const omitted of WINDOWS_TOOLCHAIN_REQUIRED){
    const {parent,host,native,std,out,p}=startStageFixture(t,'windows-x64');
    const winToolchain=path.join(path.dirname(out),'win-toolchain');
    const toolchainLib=path.join(winToolchain,'x86_64-w64-mingw32/lib');
    seedMingwLibraries(path.join(host,'third_party/mingw/lib'),'host');
    seedMingwLibraries(toolchainLib,'toolchain',WINDOWS_TOOLCHAIN_REQUIRED.filter(name=>name!==omitted));
    assert.throws(()=>startStage(parent,host,native,std,out,p,{winToolchain}),{
      message:'missing Windows toolchain MinGW file: '+path.join(toolchainLib,omitted),
    });
  }
});

test('stageWindowsOpenSslPrefix isolates OpenSSL headers and libraries from MSYS2 MinGW CRT archives',t=>{
  const dir=fixture(t);
  const msys=path.join(dir,'msys64/mingw64');
  const srcLib=path.join(msys,'lib');
  const stage=path.join(dir,'openssl-win');
  put(path.join(msys,'include/openssl/opensslv.h'),'#define OPENSSL_VERSION_NUMBER 0x30000000L\n');
  put(path.join(msys,'include/openssl/ssl.h'),'/* ssl */\n');
  put(path.join(msys,'include/stdio.h'),'/* non-openssl header */\n');
  put(path.join(srcLib,'libcrypto.dll.a'),'crypto-dll-a');
  put(path.join(srcLib,'libssl.dll.a'),'ssl-dll-a');
  put(path.join(srcLib,'libcrypto.a'),'crypto-a');
  put(path.join(srcLib,'libmingw32.a'),'msys2-mingw32-poison');
  put(path.join(srcLib,'libmsvcrt.a'),'msys2-msvcrt-poison');

  const stagedLib=stageWindowsOpenSslPrefix(srcLib,stage);

  assert.equal(stagedLib,path.join(stage,'lib'));
  assert.deepEqual(fs.readdirSync(stagedLib).sort(),['libcrypto.a','libcrypto.dll.a','libssl.dll.a']);
  assert.equal(fs.existsSync(path.join(stagedLib,'libmingw32.a')),false);
  assert.equal(fs.existsSync(path.join(stagedLib,'libmsvcrt.a')),false);
  assert.equal(fs.existsSync(path.join(stage,'include/openssl/opensslv.h')),true);
  assert.equal(fs.existsSync(path.join(stage,'include/openssl/ssl.h')),true);
  assert.equal(fs.existsSync(path.join(stage,'include/stdio.h')),false);
});

test('stageWindowsOpenSslPrefix rejects missing OpenSSL directory, headers, or libraries',t=>{
  const dir=fixture(t);
  assert.throws(()=>stageWindowsOpenSslPrefix(path.join(dir,'missing/lib'),path.join(dir,'stage1')),
    /missing Windows OpenSSL lib dir/);

  const noHeaders=path.join(dir,'no-headers/lib');
  put(path.join(noHeaders,'libcrypto.dll.a'),'crypto');
  put(path.join(noHeaders,'libssl.dll.a'),'ssl');
  assert.throws(()=>stageWindowsOpenSslPrefix(noHeaders,path.join(dir,'stage2')),
    /missing Windows OpenSSL headers/);

  const noSsl=path.join(dir,'no-ssl/lib');
  put(path.join(dir,'no-ssl/include/openssl/opensslv.h'),'hdr');
  put(path.join(noSsl,'libcrypto.dll.a'),'crypto');
  assert.throws(()=>stageWindowsOpenSslPrefix(noSsl,path.join(dir,'stage3')),
    /missing OpenSSL crypto\/ssl libraries/);
});

test('Version.cj reports mingw32 Windows target triples matching cjpm.toml conventions',()=>{
  const src=fs.readFileSync(path.join(repo,'packages/basic/src/Version.cj'),'utf8');
  assert.match(src,/@When\[arch == "x86_64" && os == "Windows"\]\r?\nprivate let VERSION_TAIL: String = " \(cjcj\)\\nTarget: x86_64-w64-mingw32"/);
  assert.match(src,/@When\[arch == "aarch64" && os == "Windows"\]\r?\nprivate let VERSION_TAIL: String = " \(cjcj\)\\nTarget: aarch64-w64-mingw32"/);
  assert.doesNotMatch(src,/unknown-windows-gnu/);
});

test('sdkEnvironment, envsetup, and package-sdk expose standard SDK library paths without entry wrappers',t=>{
  const winEnv=sdkEnvironment('/sdk','windows-x64',{PATH:'/sys'});
  assert.ok(winEnv.PATH.split(';').includes('/sdk/stdx/windows_x86_64_cjnative/dynamic/stdx'),
    'expected Windows sdkEnvironment PATH to include stdx dynamic dir: '+winEnv.PATH);
  assert.ok(winEnv.PATH.split(';').includes('/sdk/third_party/python'));
  const linEnv=sdkEnvironment('/sdk','linux-x64',{PATH:'/sys'});
  assert.equal(linEnv.LD_LIBRARY_PATH.split(':').includes('/sdk/stdx/linux_x86_64_cjnative/dynamic/stdx'),false);
  assert.equal(linEnv.LD_LIBRARY_PATH.split(':').includes('/sdk/third_party/llvm/lib'),false,
    'Linux LD_LIBRARY_PATH must not expose third_party/llvm/lib (hijacks system clang-15 libclang-cpp.so.15)');
  assert.equal(linEnv.LD_LIBRARY_PATH.split(':').includes('/sdk/third_party/python/lib'),false,
    'Linux LD_LIBRARY_PATH must not expose third_party/python/lib');
  assert.ok(linEnv.LD_LIBRARY_PATH.split(':').includes('/sdk/runtime/lib/linux_x86_64_cjnative'));
  assert.ok(linEnv.LD_LIBRARY_PATH.split(':').includes('/sdk/lib/linux_x86_64_cjnative'));
  assert.ok(linEnv.LD_LIBRARY_PATH.split(':').includes('/sdk/tools/lib'));
  const macEnv=sdkEnvironment('/sdk','darwin-arm64',{PATH:'/sys'});
  assert.equal(macEnv.DYLD_LIBRARY_PATH,undefined);
  assert.ok(macEnv.DYLD_FALLBACK_LIBRARY_PATH.split(':').includes('/sdk/third_party/llvm/lib'));

  if(process.platform!=='linux')return;
  const dir=fixture(t),sdk=path.join(dir,'sdk'),out=path.join(dir,'dist'),checkLog=path.join(dir,'win-pack.json'),preload=path.join(dir,'preload.mjs');
  for(const rel of ['bin/cjc.exe','lib/windows_x86_64_cjnative/libclang_rt-builtins.a','third_party/llvm/bin/lldb.exe','tools/bin/libxml2.dll','LICENSE'])put(path.join(sdk,rel));
  for(const name of windowsLlvmDlls){
    put(path.join(sdk,'third_party/llvm/bin',name));
    put(path.join(sdk,'tools/bin',name));
  }
  const winF16Disasm=[
    '0000000000000000 <__extendhfsf2>:\n 0: 66 0f c5 c0 00 pextrw $0x0, %xmm0, %eax',
    '0000000000000000 <__extendhfdf2>:\n 0: 66 0f c5 c0 00 pextrw $0x0, %xmm0, %eax',
    '0000000000000000 <__truncsfhf2>:\n 0: 66 0f c4 c0 00 pinsrw $0x0, %eax, %xmm0',
    '0000000000000000 <__truncdfhf2>:\n 0: 66 0f c4 c0 00 pinsrw $0x0, %eax, %xmm0',
  ].join('\n');
  put(preload,`import fs from 'node:fs';
import path from 'node:path';
import cp from 'node:child_process';
cp.spawnSync=(cmd,args)=>{
  if((cmd==='llvm-objdump'||cmd==='objdump')&&args[0]==='-d')return {status:0,stdout:${JSON.stringify(winF16Disasm)}};
  if(args.includes('--format')&&args.includes('zip')){
    const work=args[args.indexOf('-C')+1];
    const root=path.join(work,'cangjie');
    fs.writeFileSync(${JSON.stringify(checkLog)},JSON.stringify({
      bat:fs.readFileSync(path.join(root,'envsetup.bat'),'utf8'),
      ps1:fs.readFileSync(path.join(root,'envsetup.ps1'),'utf8'),
      sh:fs.readFileSync(path.join(root,'envsetup.sh'),'utf8'),
      cjdb:fs.existsSync(path.join(root,'tools/bin/cjdb.exe')),
      xmlInLlvm:fs.existsSync(path.join(root,'third_party/llvm/bin/libxml2.dll')),
      xmlInTools:fs.existsSync(path.join(root,'tools/bin/libxml2.dll')),
      llvmBin:fs.readdirSync(path.join(root,'third_party/llvm/bin')),
      toolsBin:fs.readdirSync(path.join(root,'tools/bin')),
      hasEntry:fs.existsSync(path.join(root,'bin/cjc.exe.entry')),
      hasLibexec:fs.existsSync(path.join(root,'libexec')),
      hasTargetTools:fs.existsSync(path.join(root,'.target-tools')),
    }));
    fs.writeFileSync(args[args.indexOf('-cf')+1],'zip-bytes');
    return {status:0};
  }
  throw Error('unexpected command: '+cmd+' '+args);
};`);
  const child=spawnSync(process.execPath,[
    '--import',preload,
    path.join(repo,'build/package-sdk.mjs'),
    '--sdk',sdk,'--platform','windows-x64','--version','0.0.2','--out',out,
  ],{cwd:dir,encoding:'utf8'});
  assert.equal(child.status,0,child.stderr);
  const pack=JSON.parse(fs.readFileSync(checkLog,'utf8'));
  assert.equal(pack.cjdb,true);
  assert.equal(pack.xmlInLlvm,true);
  assert.equal(pack.xmlInTools,false);
  for(const name of windowsLlvmDlls){
    assert.ok(pack.llvmBin.includes(name),name);
    assert.ok(!pack.toolsBin.includes(name),name);
  }
  assert.equal(pack.hasEntry,false);
  assert.equal(pack.hasLibexec,false);
  assert.equal(pack.hasTargetTools,false);
  assert.ok(pack.bat.includes('%CANGJIE_HOME%third_party\\llvm\\bin'));
  assert.ok(pack.bat.includes('%CANGJIE_HOME%third_party\\python'));
  assert.equal(pack.bat.includes('stdx'),false,'stdx ships as a standalone archive');
  assert.ok(pack.ps1.includes('\\third_party\\llvm\\bin;'));
  assert.ok(pack.ps1.includes('\\third_party\\python;'));
  assert.equal(pack.ps1.includes('stdx'),false,'stdx ships as a standalone archive');
  assert.ok(pack.sh.includes('${CANGJIE_HOME}/third_party/llvm/bin'));
  assert.ok(pack.sh.includes('${CANGJIE_HOME}/third_party/python'));
  assert.equal(pack.sh.includes('stdx'),false,'stdx ships as a standalone archive');

  // Legacy entry recipes and stage1 binaries are copied from the allowlisted bin
  // directory and must still fail closed during packaging.
  for(const legacy of ['bin/cjc.exe.entry','bin/cjc-stage1','bin/cjc-stage1.exe']){
    const badSdk=path.join(dir,'bad-'+legacy.replace(/[^a-z0-9]/gi,'_'));
    fs.cpSync(sdk,badSdk,{recursive:true});
    put(path.join(badSdk,legacy),'legacy');
    const bad=spawnSync(process.execPath,[
      '--import',preload,
      path.join(repo,'build/package-sdk.mjs'),
      '--sdk',badSdk,'--platform','windows-x64','--version','0.0.2','--out',path.join(dir,'dist-'+legacy.replace(/[^a-z0-9]/gi,'_')),
    ],{cwd:dir,encoding:'utf8'});
    assert.equal(bad.status,1,'expected package-sdk to reject legacy '+legacy);
    assert.match(bad.stderr,/unexpected legacy (?:SDK directory|entry recipe)/);
  }
  // Internal handoff directories are outside the install manifest and are
  // silently absent from the staged package.
  for(const legacy of ['.compiler-exec/x','.target-tools/x','libexec/x']){
    const cleanSdk=path.join(dir,'clean-'+legacy.replace(/[^a-z0-9]/gi,'_'));
    fs.cpSync(sdk,cleanSdk,{recursive:true});
    put(path.join(cleanSdk,legacy),'legacy');
    const clean=spawnSync(process.execPath,[
      '--import',preload,
      path.join(repo,'build/package-sdk.mjs'),
      '--sdk',cleanSdk,'--platform','windows-x64','--version','0.0.2','--out',path.join(dir,'clean-dist-'+legacy.replace(/[^a-z0-9]/gi,'_')),
    ],{cwd:dir,encoding:'utf8'});
    assert.equal(clean.status,0,'expected allowlisted package to omit '+legacy);
  }
});


test('installCjdb links Linux libpython3.11 into third_party/llvm/lib and ensureLinuxToolRunpath sets RUNPATH for LLVM-linked tools',async t=>{
  if(process.platform!=='linux')return;
  const {installCjdb,ensureLinuxToolRunpath}=await import('../../build/lib/sdk-install.mjs');
  const dir=fixture(t),sdk=path.join(dir,'sdk');
  put(path.join(sdk,'third_party/llvm/bin/lldb'),'lldb',0o755);
  put(path.join(sdk,'third_party/llvm/lib/libLLVM.so.23.1'),'llvm');
  put(path.join(sdk,'third_party/python/lib/libpython3.11.so.1.0'),'py10');
  put(path.join(sdk,'third_party/python/lib/libpython3.11.so'),'py');
  put(path.join(sdk,'third_party/python/lib/libpython3.11.so.1.0.bak'),'bak');
  put(path.join(sdk,'third_party/python/lib/README.txt'),'ignore');
  const frontendSo=path.join(sdk,'tools/lib/libcangjie-frontend.so');
  const lspSo=path.join(sdk,'tools/lib/libcangjie-lsp.so');
  fs.mkdirSync(path.dirname(frontendSo),{recursive:true});
  fs.writeFileSync(frontendSo,Buffer.from([0x7f,0x45,0x4c,0x46,2,1,1,0]));
  fs.writeFileSync(lspSo,Buffer.from([0x7f,0x45,0x4c,0x46,2,1,1,0]));
  const cjdbPatchCalls=[];
  installCjdb(sdk,sdkPlatform('linux-x64'),{
    readelfCapture:(_cmd,args)=>args[1]===frontendSo
      ? ' 0x0000000000000001 (NEEDED) Shared library: [libLLVM.so.23.1]\n'
      : ' 0x0000000000000001 (NEEDED) Shared library: [libstdc++.so.6]\n',
    patchelfRun:(cmd,args)=>cjdbPatchCalls.push([cmd,args]),
  });
  assert.equal(fs.readlinkSync(path.join(sdk,'tools/bin/cjdb')),'../../third_party/llvm/bin/lldb');
  assert.equal(fs.readlinkSync(path.join(sdk,'third_party/llvm/lib/libpython3.11.so.1.0')),'../../python/lib/libpython3.11.so.1.0');
  assert.equal(fs.readlinkSync(path.join(sdk,'third_party/llvm/lib/libpython3.11.so')),'../../python/lib/libpython3.11.so');
  assert.equal(fs.existsSync(path.join(sdk,'third_party/llvm/lib/libpython3.11.so.1.0.bak')),false);
  assert.equal(fs.existsSync(path.join(sdk,'third_party/llvm/lib/README.txt')),false);
  assert.deepEqual(cjdbPatchCalls,[['patchelf',['--force-rpath','--set-rpath','$ORIGIN:$ORIGIN/../../runtime/lib/linux_x86_64_cjnative:$ORIGIN/../../third_party/llvm/lib',frontendSo]]]);
  // Idempotent second call must not throw EEXIST on existing symlinks and must skip patchelf when DT_RPATH already matches (package runner lacks patchelf).
  const expectedToolsLibRpath='$ORIGIN:$ORIGIN/../../runtime/lib/linux_x86_64_cjnative:$ORIGIN/../../third_party/llvm/lib';
  installCjdb(sdk,sdkPlatform('linux-x64'),{
    readelfCapture:(_cmd,args)=>args[1]===frontendSo
      ? ` 0x0000000000000001 (NEEDED) Shared library: [libLLVM.so.23.1]\n 0x000000000000000f (RPATH) Library rpath: [${expectedToolsLibRpath}]\n`
      : '',
    patchelfRun:()=>{throw Error('must not invoke patchelf when DT_RPATH already matches');},
  });

  const elfBin=path.join(dir,'LSPServer'),nonLlvmElf=path.join(dir,'cjpm'),scriptTool=path.join(dir,'cjprof');
  fs.writeFileSync(elfBin,Buffer.from([0x7f,0x45,0x4c,0x46,2,1,1,0]));
  fs.writeFileSync(nonLlvmElf,Buffer.from([0x7f,0x45,0x4c,0x46,2,1,1,0]));
  fs.writeFileSync(scriptTool,'#!/bin/sh\nexec java -jar cjprof.jar "$@"\n');
  const calls=[];
  const patchelfRun=(cmd,args)=>calls.push([cmd,args]);
  assert.equal(ensureLinuxToolRunpath(elfBin,sdkPlatform('linux-x64'),{
    readelfCapture:()=>' 0x0000000000000001 (NEEDED) Shared library: [libLLVM.so.23.1]\n',
    patchelfRun,
  }),true);
  assert.deepEqual(calls,[['patchelf',['--force-rpath','--set-rpath','$ORIGIN/../lib:$ORIGIN/../../runtime/lib/linux_x86_64_cjnative:$ORIGIN/../../lib/linux_x86_64_cjnative:$ORIGIN/../../third_party/llvm/lib',elfBin]]]);

  calls.length=0;
  assert.equal(ensureLinuxToolRunpath(nonLlvmElf,sdkPlatform('linux-x64'),{
    readelfCapture:()=>' 0x0000000000000001 (NEEDED) Shared library: [libcangjie-runtime.so]\n',
    patchelfRun,
  }),false);
  assert.equal(calls.length,0);

  assert.equal(ensureLinuxToolRunpath(scriptTool,sdkPlatform('linux-x64'),{
    readelfCapture:()=>{throw Error('must not run readelf on non-ELF script tools');},
    patchelfRun,
  }),false);

  assert.equal(ensureLinuxToolRunpath(elfBin,sdkPlatform('darwin-arm64'),{
    readelfCapture:()=>{throw Error('must not run readelf on non-linux');},
    patchelfRun,
  }),false);
});

test('buildUnixCompilerOverrideLinkOption injects linker-time rpath without patchelf or install_name_tool',async t=>{
  const dir=fixture(t),src=path.join(dir,'src'),pkg=path.join(src,'packages/cjc/cjpm.toml');
  const manifest=fs.readFileSync(path.join(repo,'packages/cjc/cjpm.toml'),'utf8');
  put(pkg,manifest);
  const host=path.join(dir,'host'),native=path.join(dir,'native');

  // Linux stage1 (seed) and stage3 (relocatable $ORIGIN): response file + non-@ leading token.
  for(const [seed,expectedRpath] of [
    [true,path.join(host,'runtime/lib/linux_x86_64_cjnative')+':'+path.join(native,'third_party/llvm/lib')],
    [false,'$ORIGIN/../runtime/lib/linux_x86_64_cjnative:$ORIGIN/../third_party/llvm/lib'],
  ]){
    const {linkOption,temp}=await buildUnixCompilerOverrideLinkOption(
      src,manifest,'linux_x86_64',sdkPlatform('linux-x64'),{stage1:seed,host,native});
    assert.equal(fs.readFileSync(path.join(temp,'linux-rpath.rsp'),'utf8'),`--disable-new-dtags\n-rpath\n"${expectedRpath}"\n`);
    const flags=linkOption.split(/\s+/);
    assert.equal(flags.at(-1),'@.native-link/linux-rpath.rsp');
    assert.notEqual(flags[0]?.[0],'@','link-option must never start with @');
    assert.equal(flags.includes('-rpath'),false,'Linux link override must strip pre-existing -rpath');
    assert.equal(flags.includes('--disable-new-dtags'),false,'Linux link override must strip pre-existing --disable-new-dtags');
    assert.equal(flags.includes('${CANGJIE_HOME}/third_party/llvm/lib'),false);
    assert.equal(fs.readFileSync(pkg,'utf8'),manifest);
  }

  // Every workspace package linking Linux libLLVM.so.${LLVM_VERSION} must embed DT_RPATH to
  // ${CANGJIE_HOME}/third_party/llvm/lib so cjpm test works without LD_LIBRARY_PATH pollution.
  for(const entry of fs.readdirSync(path.join(repo,'packages'),{withFileTypes:true})){
    if(!entry.isDirectory())continue;
    const tomlPath=path.join(repo,'packages',entry.name,'cjpm.toml');
    if(!fs.existsSync(tomlPath))continue;
    const text=fs.readFileSync(tomlPath,'utf8');
    const seenTables=new Set();
    for(const m of text.matchAll(/^[ \t]*\[([^\]]+)\][ \t]*(?:#.*)?$/gm)){
      const table=m[1].trim();
      assert.equal(seenTables.has(table),false,entry.name+' duplicate TOML table ['+table+']');
      seenTables.add(table);
    }
    if(!text.includes('/libLLVM.so.'))continue;
    for(const plat of ['linux_x86_64','linux_aarch64']){
      const flags=effectiveLinkOptions(text,plat);
      assert.ok(flags.includes('${CANGJIE_HOME}/third_party/llvm/lib/libLLVM.so.${LLVM_VERSION}'),entry.name+' '+plat);
      assert.ok(flags.includes('--disable-new-dtags'),entry.name+' '+plat+' missing --disable-new-dtags');
      const rpathIdx=flags.indexOf('-rpath');
      assert.ok(rpathIdx>=0&&flags[rpathIdx+1]==='${CANGJIE_HOME}/third_party/llvm/lib',entry.name+' '+plat+' missing -rpath');
    }
  }

  // Darwin stage1 (seed) and stage3 (native arm64): exact LC_RPATH entries at link time.
  for(const [seed,expected] of [
    [true,[path.join(host,'runtime/lib/darwin_aarch64_cjnative'),path.join(native,'third_party/llvm/lib')]],
    [false,['@executable_path/../runtime/lib/darwin_aarch64_cjnative','@executable_path/../third_party/llvm/lib']],
  ]){
    const {linkOption}=await buildUnixCompilerOverrideLinkOption(
      src,manifest,'darwin_aarch64',sdkPlatform('darwin-arm64'),{stage1:seed,host,native});
    const flags=linkOption.split(/\s+/);
    const rpaths=[];
    for(let i=0;i<flags.length;i++)if(flags[i]==='-rpath')rpaths.push(flags[++i]);
    assert.deepEqual(rpaths,expected);
    assert.equal(flags.includes('${CANGJIE_HOME}/third_party/llvm/lib'),false);
    assert.equal(fs.readFileSync(pkg,'utf8'),manifest);
  }
});

test('Java interop compiles against the SDK runtime header and keeps the vendored one',linux,t=>{
  const dir=fixture(t),sdk=path.join(dir,"it's sdk"),work=path.join(dir,'work'),bin=path.join(dir,'clang bin');
  const header=path.join(sdk,'runtime/include/Cangjie.h'),shimDir=path.join(work,'java-cjc-bin');
  const search=[shimDir,path.join(dir,'none'),bin].join(':');
  assert.throws(()=>prepareJavaInteropClangShim(sdk,work,search),/missing SDK runtime header/);
  put(header,'/* current runtime ABI */\n');
  assert.throws(()=>prepareJavaInteropClangShim(sdk,work,search),/Java interop needs clang on PATH/);
  put(path.join(bin,'clang'),'#!/bin/sh\nprintf "%s\\n" "$0" "$@"\n',0o755);
  for(let pass=0;pass<2;pass++){
    prepareJavaInteropClangShim(sdk,work,search);
    const shim=spawnSync(path.join(shimDir,'clang'),['-c','c_core.c'],{encoding:'utf8'});
    assert.equal(shim.status,0,shim.stderr);
    assert.deepEqual(shim.stdout.trimEnd().split('\n'),[path.join(bin,'clang'),'-include',header,'-c','c_core.c']);
  }
  assert.doesNotMatch(fs.readFileSync(path.join(repo,'build/build-extras.mjs'),'utf8'),/interoplib/);
});

test('installCompilerBinaries isolates stage1 under cjc-stage1 and cleans it in stage2/stage3',linux,t=>{
  const dir=fixture(t),out=path.join(dir,'sdk'),prod0=path.join(dir,'stage1-bin'),prod2=path.join(dir,'stage2-bin');
  const p=sdkPlatform('linux-x64');
  put(prod0,'stage1-elf',0o755);put(prod2,'stage2-elf',0o755);

  installCompilerBinaries(out,prod0,p,{stage1:true});
  assert.equal(fs.lstatSync(path.join(out,'bin/cjc-stage1')).isFile(),true);
  assert.equal(fs.readFileSync(path.join(out,'bin/cjc-stage1'),'utf8'),'stage1-elf');
  assert.equal(fs.readlinkSync(path.join(out,'bin/cjc')),'cjc-stage1');
  assert.equal(fs.readlinkSync(path.join(out,'bin/cjc-frontend')),'cjc-stage1');
  assert.equal(fs.readlinkSync(path.join(out,'tools/bin/chir-dis')),'../../bin/cjc-stage1');
  assert.equal(fs.readlinkSync(path.join(out,'tools/bin/LSPMacroServer')),'../../bin/cjc-stage1');

  // startStage carries cjc-stage1 + symlinks even when native ships regular tools/bin/{chir-dis,LSPMacroServer}.
  const next=path.join(dir,'stage2'),host=path.join(dir,'host'),native=path.join(dir,'native'),std=path.join(dir,'std');
  put(host+'/LICENSE');put(host+'/Open_Source_Software_Notice.docx');
  put(native+'/third_party/llvm/lib/libLLVM.so.23.1');
  put(native+'/tools/bin/chir-dis','native-chir-dis',0o755);
  put(native+'/tools/bin/LSPMacroServer','native-macro-server',0o755);
  put(std+'/runtime/lib/'+tuple+'/libcangjie-runtime.so');
  startStage(out,host,native,std,next,p);
  assert.equal(fs.readFileSync(path.join(next,'bin/cjc-stage1'),'utf8'),'stage1-elf');
  assert.equal(fs.readlinkSync(path.join(next,'bin/cjc')),'cjc-stage1');
  assert.equal(fs.readlinkSync(path.join(next,'tools/bin/chir-dis')),'../../bin/cjc-stage1');
  assert.equal(fs.readlinkSync(path.join(next,'tools/bin/LSPMacroServer')),'../../bin/cjc-stage1');

  // stage2/stage3 replaces with direct bin/cjc and deletes bin/cjc-stage1.
  installCompilerBinaries(next,prod2,p,{stage1:false});
  assert.equal(fs.lstatSync(path.join(next,'bin/cjc-stage1'),{throwIfNoEntry:false}),undefined);
  assert.equal(fs.lstatSync(path.join(next,'bin/cjc')).isFile(),true);
  assert.equal(fs.readFileSync(path.join(next,'bin/cjc'),'utf8'),'stage2-elf');
  assert.equal(fs.readlinkSync(path.join(next,'bin/cjc-frontend')),'cjc');
  assert.equal(fs.readlinkSync(path.join(next,'tools/bin/chir-dis')),'../../bin/cjc');
  assert.equal(fs.readlinkSync(path.join(next,'tools/bin/LSPMacroServer')),'../../bin/cjc');
});

test('self-hosting compiler jobs respect memory tiers, CPU caps and overrides', () => {
  const GiB = 1024 ** 3;
  for (const platform of ['linux-x64', 'darwin-arm64', 'windows-x64']) {
    for (const stage of ['stage2', 'stage3']) {
      const budget = (ram, cpu, jobs, env = {}) =>
        compilerStageBudget(stage, sdkPlatform(platform), jobs, env, ram * GiB, cpu);
      for (const [ram, cpu, jobs] of [[11,4,1], [12,4,2], [13,2,2], [16,2,2], [16,1,1], [24,8,4]]) {
        const result = budget(ram, cpu);
        assert.equal(result.jobs, String(jobs));
        // Linux stage3 sizes the ceiling for the (at most two) overlapping large chain packages.
        const large = platform === 'linux-x64' && stage === 'stage3' ? Math.min(jobs, 2) : jobs;
        if (jobs > 1) assert.ok(parseInt(result.cjHeapSize) * large <= ram * 768);
      }
      assert.deepEqual(budget(14, 4), platform === 'darwin-arm64'
        ? { jobs: '2', cjHeapSize: '5120MB' }
        : { jobs: '2', cjHeapSize: '5376MB' });
      assert.deepEqual(budget(16, 4), platform === 'linux-x64' && stage === 'stage3'
        ? { jobs: '4', cjHeapSize: '6144MB' }
        : { jobs: '2', cjHeapSize: '6144MB' });
      if (platform === 'linux-x64') {
        // GitHub 16 GiB Linux runners report ~15.6 GiB totalmem and mount 12 GiB swap:
        // stage3 runs slim ZGC stage2 at -j 4; stage2 runs heavier official CMC stage1 at -j 2.
        assert.deepEqual(
          budget(15.6, 4),
          stage === 'stage3' ? { jobs: '4', cjHeapSize: '5990MB' } : { jobs: '2', cjHeapSize: '5990MB' },
        );
      }
      assert.deepEqual(budget(16, 4, '4'), { jobs: '4', cjHeapSize: platform === 'linux-x64' && stage === 'stage3' ? '6144MB' : '3072MB' });
      assert.deepEqual(budget(16, 4, '20000'), { jobs: '20000', cjHeapSize: platform === 'linux-x64' && stage === 'stage3' ? '6144MB' : '4MB' });
      assert.deepEqual(budget(16, 4, undefined, { cjHeapSize: '4GB' }),
        { jobs: platform === 'linux-x64' && stage === 'stage3' ? '4' : '2', cjHeapSize: '4GB' });
      { // An explicit heap is a ceiling: keep the parallel tier and clamp each compiler's share.
        const got = budget(14, 4, undefined, { cjHeapSize: '8GB' });
        assert.equal(got.jobs, '2');
        assert.ok(['5120MB', '5376MB'].includes(got.cjHeapSize), got.cjHeapSize);
      }
      assert.throws(() => budget(16, 4, '0'), /invalid compiler --jobs/);
    }
  }
});

test('staged extras wait for both builds and propagate child failures before install', async t => {
  const { buildStagedExtras } = await import('../../build/build-extras.mjs');
  const root = fixture(t);
  const command = (cwd, script) => ({ opts: { cwd }, args: ['-e', script] });
  const later = command(root, "setTimeout(() => require('fs').writeFileSync('finished', 'yes'), 50)");
  await assert.rejects(buildStagedExtras(process.execPath, [command(root, 'process.exit(42)'), later]), /exited 42/);
  assert.equal(fs.readFileSync(path.join(root, 'finished'), 'utf8'), 'yes');
  await assert.rejects(buildStagedExtras(process.execPath, [
    command(root, 'process.exit(42)'), command(root, 'process.exit(43)'),
  ]), error => {
    assert.ok(error instanceof AggregateError);
    assert.deepEqual(error.errors.map(e => e.message), [42, 43].map(code => `build in ${root} exited ${code}`));
    return true;
  });
  await buildStagedExtras(process.execPath, [command(root, ''), command(root, '')]);
});

test('installCompilerBinaries strips non-seed Linux ELF bin/cjc and Linux cjc uses explicit dynamic-list', linux, t => {
  const dir = fixture(t);
  const out = path.join(dir, 'sdk');
  const elfStub = path.join(dir, 'cjc-elf');
  fs.writeFileSync(elfStub, Buffer.from([0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01, 0x01, 0x00]), { mode: 0o755 });
  const p = sdkPlatform('linux-x64');

  const seedCalls = [];
  installCompilerBinaries(out, elfStub, p, { stage1: true, exec: (cmd, args) => seedCalls.push([cmd, ...args]) });
  assert.deepEqual(seedCalls, []);

  const stage2Calls = [];
  installCompilerBinaries(out, elfStub, p, { stage1: false, exec: (cmd, args) => stage2Calls.push([cmd, ...args]) });
  assert.equal(stage2Calls.length, 1);
  assert.deepEqual(stage2Calls[0].slice(1), ['--strip-unneeded', path.join(out, 'bin/cjc')]);

  const dynlist = fs.readFileSync(path.join(repo, 'runtime_shim/cjc_exports.dynlist'), 'utf8');
  for (const sym of ['CJ_AST_*', 'CJ_CheckAddSpace', 'malloc', 'free', 'malloc_trim', 'mi_malloc', '_Znwm*']) {
    assert.ok(dynlist.includes(sym + ';'), `missing dynamic export ${sym} in cjc_exports.dynlist`);
  }
  const cjcManifest = fs.readFileSync(path.join(repo, 'packages/cjc/cjpm.toml'), 'utf8');
  assert.ok(cjcManifest.includes('--dynamic-list=runtime_shim/cjc_exports.dynlist'));
  assert.ok(!cjcManifest.includes('--export-dynamic'));
});

test('stage2 and installed build at the manifest -O2 and leave cjpm.toml alone, even when cjpm build fails', linux, async t => {
  const dir = fixture(t), host = dir + '/host', native = dir + '/native', src = dir + '/src';
  const parent = dir + '/parent', std = dir + '/std';
  const git = spawnSync('git', ['rev-parse', '--absolute-git-dir'], { cwd: repo, encoding: 'utf8' });
  assert.equal(git.status, 0);
  put(dir + '/bin/strip', '#!/bin/sh\nexit 0\n', 0o755);
  put(host + '/LICENSE', 'license');
  put(host + '/Open_Source_Software_Notice.docx', 'notice');
  put(host + '/tools/bin/cjpm', `#!/bin/sh
${cjpmHelp}set -eu
cp cjpm.toml "$RECORD_TOML"
printf '%s\\n' "$@" > "$RECORD_TOML.args"
if [ "$FAIL_CJPM" = 1 ]; then exit 77; fi
mkdir -p "$3/release/bin"
printf 'built' > "$3/release/bin/cjc"
`, 0o755);
  put(native + '/third_party/llvm/lib/libLLVM.so.23.1', 'LLVM');
  put(native + '/third_party/llvm/bin/lldb');
  put(native + '/third_party/flatbuffers/bin/flatc', '#!/bin/sh\nexit 0\n', 0o755);
  const origToml = '[workspace]\ncompile-option = "-O2"\n';
  put(src + '/cjpm.toml', origToml);
  put(src + '/packages/cjc/cjpm.toml', '[package]\n');
  put(src + '/runtime_shim/build_shim.mjs', `import fs from 'node:fs'; for(const n of ['cjselfhost_llvmshim','cjc_llvm_backend','cjc_runtime_config','cjc_heap_defaults','cjc_mimalloc'])fs.writeFileSync('runtime_shim/'+n+'.o','fixture'); fs.writeFileSync('runtime_shim/libcjselfhost_support.a','support-archive');`);
  put(src + '/schema/StdxChirFormat.fbs');
  put(src + '/schema/chir-attributes.txt');
  put(src + '/packages/chir/src/Enums.cj', 'public func AttributeIndex(attr: Attribute): Int64 {\ncase Attribute.Debug => 0\n}\n');
  put(parent + '/bin/cjc', 'parent');
  put(parent + '/bin/cjc-frontend', 'parent');
  put(parent + '/tools/bin/chir-dis', 'parent');
  put(parent + '/third_party/flatbuffers/bin/flatc', '#!/bin/sh\nexit 0\n', 0o755);
  put(parent + '/third_party/llvm/lib/libLLVM.so.23.1', 'LLVM');
  put(parent + '/third_party/llvm/bin/lldb');
  put(std + '/modules/' + tuple + '/current', 'std');
  put(std + '/lib/' + tuple + '/current', 'std');
  put(std + '/runtime/lib/' + tuple + '/current', 'R');

  const checkBuild = seen => {
    assert.equal(fs.readFileSync(seen, 'utf8'), origToml);
    const args = fs.readFileSync(seen + '.args', 'utf8').trim().split('\n');
    assert.ok(!args.includes('--opt-level'));
    assert.match(args[args.indexOf('--override-compile-option') + 1], /^--trimpath (?!.*--apc)/);
    assert.equal(fs.readFileSync(src + '/cjpm.toml', 'utf8'), origToml);
  };

  // stage2 fails mid-build.
  const seenStage2 = dir + '/seen-stage2.toml';
  const failed = spawnSync(
    process.execPath,
    [path.join(repo, 'build/build-compiler.mjs'), '--stage', 'stage2', '--sdk', parent, '--std', std,
      '--native', native, '--host-sdk', host, '--source', src, '--out', dir + '/out-stage2'],
    {
      cwd: dir,
      env: { ...process.env, PATH: dir + '/bin:' + process.env.PATH, GIT_DIR: git.stdout.trim(), RECORD_TOML: seenStage2, FAIL_CJPM: '1' },
      encoding: 'utf8',
    },
  );
  assert.notEqual(failed.status, 0);
  checkBuild(seenStage2);

  // installed stage succeeds.
  const seenInstalled = dir + '/seen-installed.toml';
  cli(
    'build-compiler',
    ['--stage', 'installed', '--sdk', parent, '--native', native, '--host-sdk', host, '--source', src, '--out', dir + '/out-installed'],
    { PATH: dir + '/bin:' + process.env.PATH, GIT_DIR: git.stdout.trim(), RECORD_TOML: seenInstalled, FAIL_CJPM: '0' },
  );
  checkBuild(seenInstalled);
});

test('copyHost and installNative share one list of native-replaced host trees', async () => {
  const bc = await import('../../build/build-compiler.mjs');
  const { sdkPlatform } = await import('../../build/lib/platforms.mjs');
  assert.deepEqual(bc.NATIVE_REPLACED_HOST_TREES, ['third_party/llvm', 'third_party/python', 'third_party/flatbuffers', 'schema']);
  assert.ok(Object.isFrozen(bc.NATIVE_REPLACED_HOST_TREES) && Object.isFrozen(bc.NATIVE_SDK_TREES));
  for (const rel of bc.NATIVE_REPLACED_HOST_TREES) assert.ok(bc.NATIVE_SDK_TREES.includes(rel), rel);
  const linux = sdkPlatform('linux-x64');
  const win = sdkPlatform('windows-x64');
  for (const platform of [linux, win]) {
    const skip = bc.copyHostExclusions(platform);
    for (const rel of bc.NATIVE_REPLACED_HOST_TREES) assert.ok(skip.includes(rel), platform.key + ': ' + rel);
    assert.ok(skip.includes('bin/cjc' + platform.exe) && skip.includes('tools/lib'));
  }
  assert.ok(bc.copyHostExclusions(win).includes('tools/bin/' + win.llvmLibrary));
  // One Windows LLVM tool-DLL list: copyHost never copies what installCjdb would drop, and the
  // hardcoded names track the platform's LLVM major.
  const { windowsDuplicateLlvmToolDlls } = await import('../../build/lib/sdk-install.mjs');
  const WINDOWS_DUPLICATE_LLVM_TOOL_DLLS = windowsDuplicateLlvmToolDlls(win);
  assert.ok(WINDOWS_DUPLICATE_LLVM_TOOL_DLLS.includes(win.llvmLibrary));
  assert.ok(WINDOWS_DUPLICATE_LLVM_TOOL_DLLS.includes(win.llvmFoundationLibrary));
  for (const dll of WINDOWS_DUPLICATE_LLVM_TOOL_DLLS)
    assert.ok(bc.copyHostExclusions(win).includes('tools/bin/' + dll), dll);
  assert.ok(!bc.copyHostExclusions(linux).some((rel) => rel.endsWith('.dll')));

  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-copyhost-'));
  try {
    const host = path.join(root, 'host');
    const out = path.join(root, 'out');
    const files = ['bin/cjc', 'bin/cjpm', 'tools/bin/cjdb', 'tools/bin/cjfmt', 'tools/lib/libx.so',
      'third_party/llvm/bin/clang', 'third_party/python/x.py', 'third_party/flatbuffers/f.h',
      'third_party/other/keep.txt', 'schema/s.json', 'lib/keep.a', 'envsetup.sh'];
    for (const rel of files) {
      fs.mkdirSync(path.dirname(path.join(host, rel)), { recursive: true });
      fs.writeFileSync(path.join(host, rel), rel);
    }
    bc.copyHost(host, out, linux);
    const copied = files.filter((rel) => fs.existsSync(path.join(out, rel)));
    assert.deepEqual(copied, ['bin/cjpm', 'tools/bin/cjfmt', 'third_party/other/keep.txt', 'lib/keep.a', 'envsetup.sh']);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('cross-compiled compiler stages use the budget of the Linux build host, not of the target', async () => {
  const { stageHostPlatformKey } = await import('../../build/build-compiler.mjs');
  const { compilerStageBudget } = await import('../../build/lib/budget.mjs');
  const { sdkPlatform } = await import('../../build/lib/platforms.mjs');
  // A "16 GB" hosted runner reports slightly less, which a macOS host would treat as a small Mac.
  const memory = 15.6 * 1024 ** 3;
  const budget = (key) => compilerStageBudget('stage3', sdkPlatform(key), undefined, {}, memory, 4);
  const linux = budget('linux-x64');
  const cross = {
    'darwin-arm64': { staticlibsSdk: '../stage2' },
    'darwin-x64': { staticlibsSdk: '../stage2' },
    'windows-x64': { winCrossSdk: '../stage2' },
  };
  for (const [target, options] of Object.entries(cross)) {
    const key = stageHostPlatformKey(target, { ...options, arch: 'x64' });
    assert.equal(key, 'linux-x64', target);
    assert.deepEqual(budget(key), linux, target);
    assert.notDeepEqual(budget(target), linux, `${target}: the target budget differs, so this test can fail`);
  }
  // Every key must be one sdkPlatform accepts, including on an ARM64 Linux host.
  const arm = stageHostPlatformKey('darwin-arm64', { staticlibsSdk: '../stage2', arch: 'arm64' });
  assert.equal(sdkPlatform(arm).os, sdkPlatform('linux-x64').os);
  // Apple Silicon builds Intel stage 3 under its own budget; native builds keep their platform.
  assert.equal(stageHostPlatformKey('darwin-x64', { darwinSdk: '../stage2' }), 'darwin-arm64');
  for (const native of ['linux-x64', 'darwin-arm64', 'windows-x64']) assert.equal(stageHostPlatformKey(native), native);
  const source = fs.readFileSync(new URL('../../build/build-compiler.mjs', import.meta.url), 'utf8');
  assert.deepEqual(source.match(/compilerStageBudget\(options.*$/gm),
    ['compilerStageBudget(options.stage, sdkPlatform(hostPlatformKey), options.jobs);']);
});
