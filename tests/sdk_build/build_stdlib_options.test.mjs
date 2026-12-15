import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {patchStdlibOptLevel,requiredStdOutputs,stdlibBuildFlags,stdlibDisposableOptimization} from '../../build/build-stdlib.mjs';
import { loadPins, repo } from '../../build/common.mjs';
import { crossTuples } from '../../build/lib/platforms.mjs';

const tuple='linux_x86_64_cjnative';
const modules=`modules/${tuple}/std`;
const coreOutputs=[`${modules}/std.core.cjo`,`lib/${tuple}/libcangjie-std-core.a`,
  `runtime/lib/${tuple}/libcangjie-std-core.so`,'lib/libstdFFI.so'];
const bc=`${modules}/libstd.core.bc`,ast=`${modules}/std.ast.cjo`;
const fastFlags=['--stdlib-debug-info','off','--stdlib-build-lto-bc','off'];
const deprecatedFlag='--build-args=--warn-off=deprecated';

// Run the real build wrapper with a Python stand-in that records argv and installs only the requested fixture files.
const launcherNames=['CMAKE_C_COMPILER_LAUNCHER','CMAKE_CXX_COMPILER_LAUNCHER'];

function runStd(t,stage,outputs,{include=false,cross,launchers={},cmakeSource,failBuild=false}={}){
  const dir=fs.mkdtempSync(path.join(os.tmpdir(),'cjcj-std-options-'));
  t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));
  const put=(file,content='fixture',mode)=>{
    const dest=path.join(dir,file);
    fs.mkdirSync(path.dirname(dest),{recursive:true});
    fs.writeFileSync(dest,content,{mode});
  };
  for(const file of ['sources/bounds/header','sources/pcre2/header',`sdk/lib/${tuple}/libcangjie-ast-support.a`,
    'sdk/schema/StdAstFormat.fbs','sdk/include/flatbuffers/StdAstFormat_generated.h',
    'sdk/third_party/flatbuffers/bin/flatc',`runtime/lib/${tuple}/input.a`,
    `runtime/runtime/lib/${tuple}/libboundscheck.so`])put(file);
  const args=['--stage',stage,'--platform','linux-x64','--sources','sources','--sdk','sdk','--runtime','runtime','--out','out','--jobs','1'];
  const env={...process.env,CANGJIE_HOME:''};
  for(const name of launcherNames)delete env[name];
  Object.assign(env,launchers);
  if(include){
    put('include/cangjie/CHIR/IR/AttributeInfo.h','class AttributeInfo {};');
    args.push('--include','include');
  }
  if(cross){
    args.push('--cross',cross);
    put('sources/flatbuffers/header');
    env.PATH=path.join(dir,'bin')+path.delimiter+env.PATH;
    env.ANDROID_NDK_ROOT=path.join(dir,'ndk');
    env.AST_ARCHIVE=path.join(dir,`out.work/ast/lib/${crossTuples[cross]}/libcangjie-ast-support.a`);
    put('bin/cmake',`#!/bin/sh
set -eu
if [ "$1" = --install ]; then
  mkdir -p "$(dirname "$AST_ARCHIVE")"
  printf ast > "$AST_ARCHIVE"
fi
`,0o755);
  }
  const stdlib='sources/runtime/stdlib';
  if(cmakeSource!==undefined)put(`${stdlib}/cmake/modules/AddCangjieSource.cmake`,cmakeSource);
  put(`${stdlib}/build.py`,`import json, os, pathlib, sys
with open('argv.jsonl', 'a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
if sys.argv[1] == 'build':
    pathlib.Path('launchers.json').write_text(json.dumps({
        key: os.environ[key] for key in ${JSON.stringify(launcherNames)} if key in os.environ
    }))
    cmake_mod = pathlib.Path('cmake/modules/AddCangjieSource.cmake')
    if cmake_mod.exists():
        pathlib.Path('seen_cmake.txt').write_text(cmake_mod.read_text())
    if ${failBuild ? 'True' : 'False'}:
        sys.exit(73)
if sys.argv[1] == 'install':
    for rel in ${JSON.stringify(outputs)}:
        dest = pathlib.Path(sys.argv[-1]) / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text('fixture')
`);
  const child=spawnSync(process.execPath,[path.join(repo,'build/build-stdlib.mjs'),...args],{cwd:dir,env,encoding:'utf8'});
  assert.ifError(child.error);
  assert.equal(child.signal,null,child.stderr);
  const log=path.join(dir,stdlib,'argv.jsonl');
  assert.ok(fs.existsSync(log),child.stderr);
  const calls=fs.readFileSync(log,'utf8').trim().split('\n').map(JSON.parse);
  if(!failBuild)assert.deepEqual(calls.map(call=>call[0]),['clean','build','install'],child.stderr);
  const buildLaunchers=JSON.parse(fs.readFileSync(path.join(dir,stdlib,'launchers.json'),'utf8'));
  const seenCmakePath=path.join(dir,stdlib,'seen_cmake.txt');
  const seenCmake=fs.existsSync(seenCmakePath)?fs.readFileSync(seenCmakePath,'utf8'):null;
  const finalCmakePath=path.join(dir,stdlib,'cmake/modules/AddCangjieSource.cmake');
  const finalCmake=fs.existsSync(finalCmakePath)?fs.readFileSync(finalCmakePath,'utf8'):null;
  return {child,buildArgs:calls[1],buildLaunchers,seenCmake,finalCmake};
}

function toggleArgs(args){
  return args.flatMap((arg,i)=>{
    if(!/^--stdlib-(debug-info|build-lto-bc)(=|$)/.test(arg))return [];
    return arg.includes('=')?[arg]:args.slice(i,i+2);
  });
}

test('runtime pin supplies the stdlib build switches',()=>{
  assert.equal(loadPins().repos.runtime.sha,'d44666227fab610ed39d58258fde333fd7adeab4');
});

test('stdlib passes both CMake launchers to build.py when configured',{skip:process.platform!=='linux'},t=>{
  const launchers={
    CMAKE_C_COMPILER_LAUNCHER:'/mock cache/c launcher',
    CMAKE_CXX_COMPILER_LAUNCHER:'/mock cache/cxx launcher',
  };
  for(const expected of [launchers,{}]){
    const {child,buildLaunchers}=runStd(t,'std-bootstrap',[...coreOutputs,bc],{launchers:expected});
    assert.equal(child.status,0,child.stderr);
    assert.deepEqual(buildLaunchers,expected);
  }
});

for(const [stage,flags] of [['std-bootstrap',fastFlags],['stage1-std',fastFlags],['stage3-std',[]]]){
  test(`${stage}: build.py receives the expected stdlib switches`,t=>{
    if(process.platform==='linux'){
      const {child,buildArgs}=runStd(t,stage,[...coreOutputs,bc,ast],{include:true});
      assert.equal(child.status,0,child.stderr);
      assert.deepEqual(toggleArgs(buildArgs),flags);
      assert.deepEqual(buildArgs.filter(arg=>arg.startsWith('--build-args=')),[deprecatedFlag]);
    }
    assert.deepEqual(stdlibBuildFlags(stage),[...flags,deprecatedFlag]);
  });

  test(`${stage}: validates the expected Linux stdlib outputs`,t=>{
    const final=stage==='stage3-std';
    if(process.platform==='linux'){
      const {child}=runStd(t,stage,[...coreOutputs,ast],{include:true});
      assert.equal(child.status,final?1:0,child.stderr);
      if(final)assert.match(child.stderr,/ENOENT.*modules\/linux_x86_64_cjnative\/std\/libstd\.core\.bc/);
    }
    const inputs={stage,tuple,shared:'.so',os:'linux'};
    const expected=final?[...coreOutputs,bc]:coreOutputs;
    assert.deepEqual(requiredStdOutputs(inputs),expected);
    assert.deepEqual(requiredStdOutputs({...inputs,include:'/headers'}),[...expected,ast]);
  });
}

test('stage3-std: Darwin validation requires dylibs without Linux bitcode',()=>{
  const tuple='darwin_aarch64_cjnative';
  assert.deepEqual(requiredStdOutputs({stage:'stage3-std',tuple,os:'darwin',shared:'.dylib'}),[
    `modules/${tuple}/std/std.core.cjo`,`lib/${tuple}/libcangjie-std-core.a`,
    `runtime/lib/${tuple}/libcangjie-std-core.dylib`,'lib/libstdFFI.dylib',
  ]);
});

for(const cross of Object.keys(crossTuples)){
  test(`${cross}: cross stdlib leaves debug and LTO defaults in place`,t=>{
    const tuple=crossTuples[cross],modules=`modules/${tuple}/std`;
    const shared=cross.startsWith('ios-')?'.dylib':'.so';
    const outputs=[`${modules}/std.core.cjo`,`lib/${tuple}/libcangjie-std-core.a`,
      `runtime/lib/${tuple}/libcangjie-std-core${shared}`,
      ...(cross.startsWith('ohos-')?[`${modules}/std.interop.arkts.cjo`,`lib/${tuple}/libcangjie-std-interop.arkts.a`]:[]),
      `${modules}/std.ast.cjo`];
    if(cross==='android-aarch64'&&process.platform==='linux'){
      const {child,buildArgs}=runStd(t,'stage1-std',outputs,{cross,include:true});
      assert.equal(child.status,0,child.stderr);
      assert.deepEqual(toggleArgs(buildArgs),[]);
      assert.deepEqual(buildArgs.filter(arg=>arg.startsWith('--build-args=')),[deprecatedFlag]);
    }
    for(const stage of [undefined,'std-bootstrap','stage1-std','stage3-std']){
      const interopFlags=cross.startsWith('ohos-')?['--build-args=--cfg=arkts_interop=on']:[];
      assert.deepEqual(stdlibBuildFlags(stage,cross),[...interopFlags,deprecatedFlag]);
    }
    // WASI uses its own producer. Windows/Linux release overlays come from prebuilt SDKs.
    if(!['wasm32-wasi','windows-x64','linux-x64'].includes(cross)){
      assert.deepEqual(requiredStdOutputs({stage:'stage3-std',cross,tuple,os:'linux',shared:'.so',include:'/headers'}),outputs);
    }
  });
}

test('disposable stdlib stages compile at -O1 and restore AddCangjieSource.cmake; stage3-std and cross stay -O2',t=>{
  assert.equal(stdlibDisposableOptimization('std-bootstrap'),'-O1');
  assert.equal(stdlibDisposableOptimization('stage1-std'),'-O1');
  assert.equal(stdlibDisposableOptimization('stage3-std'),null);
  assert.equal(stdlibDisposableOptimization('std-bootstrap','android-aarch64'),null);
  assert.equal(stdlibDisposableOptimization('stage1-std','ohos-aarch64'),null);

  const cmakeOriginal=[
    '    if(CANGJIE_CODEGEN_CJNATIVE_BACKEND)',
    '        if(TRIPLE STREQUAL "arm-linux-ohos")',
    '            list(APPEND COMPILE_CMD "$<IF:$<CONFIG:MinSizeRel>,-Os,-O0>")',
    '            list(APPEND COMPILE_BC_CMD "-O0")',
    '        else()',
    '            list(APPEND COMPILE_CMD "$<IF:$<CONFIG:MinSizeRel>,-Os,-O2>")',
    '            list(APPEND COMPILE_BC_CMD "-O2")',
    '        endif()',
    '    endif()',
    '',
  ].join('\n');
  const patched=patchStdlibOptLevel(cmakeOriginal,'-O1');
  assert.ok(patched.includes('list(APPEND COMPILE_CMD "$<IF:$<CONFIG:MinSizeRel>,-Os,-O1>")'));
  assert.ok(patched.includes('list(APPEND COMPILE_BC_CMD "-O2")'));
  assert.equal(patchStdlibOptLevel(cmakeOriginal,null),cmakeOriginal);

  if(process.platform!=='linux')return;
  for(const stage of ['std-bootstrap','stage1-std']){
    const {child,seenCmake,finalCmake}=runStd(t,stage,[...coreOutputs,bc],{cmakeSource:cmakeOriginal});
    assert.equal(child.status,0,child.stderr);
    assert.ok(seenCmake.includes('list(APPEND COMPILE_CMD "$<IF:$<CONFIG:MinSizeRel>,-Os,-O1>")'),`${stage} must see -O1`);
    assert.equal(finalCmake,cmakeOriginal,`${stage} must restore AddCangjieSource.cmake`);
  }
  // Failure path must still restore AddCangjieSource.cmake byte-for-byte.
  const failed=runStd(t,'stage1-std',[...coreOutputs,bc],{cmakeSource:cmakeOriginal,failBuild:true});
  assert.notEqual(failed.child.status,0);
  assert.ok(failed.seenCmake.includes('list(APPEND COMPILE_CMD "$<IF:$<CONFIG:MinSizeRel>,-Os,-O1>")'));
  assert.equal(failed.finalCmake,cmakeOriginal,'failed disposable stdlib must restore AddCangjieSource.cmake');

  // Final stage3-std must stay at -O2 throughout.
  const finalRun=runStd(t,'stage3-std',[...coreOutputs,bc,ast],{include:true,cmakeSource:cmakeOriginal});
  assert.equal(finalRun.child.status,0,finalRun.stderr);
  assert.equal(finalRun.seenCmake,cmakeOriginal,'stage3-std must keep -O2');
  assert.equal(finalRun.finalCmake,cmakeOriginal);
});
