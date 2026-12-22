import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {requiredStdOutputs,stdlibBuildFlags,stdlibDisposableOptimization} from '../../build/build-stdlib.mjs';
import { loadPins, repo } from '../../build/common.mjs';
import { crossTuples } from '../../build/lib/platforms.mjs';

const tuple='linux_x86_64_cjnative';
const modules=`modules/${tuple}/std`;
const coreOutputs=[`${modules}/std.core.cjo`,`lib/${tuple}/libcangjie-std-core.a`,
  `runtime/lib/${tuple}/libcangjie-std-core.so`,'lib/libstdFFI.so'];
const bc=`${modules}/libstd.core.bc`,ast=`${modules}/std.ast.cjo`;
const fastFlags=['--stdlib-debug-info','off','--stdlib-build-lto-bc','off','--stdlib-opt-level=-O1'];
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
    if(!/^--stdlib-(debug-info|build-lto-bc|opt-level)(=|$)/.test(arg))return [];
    return arg.includes('=')?[arg]:args.slice(i,i+2);
  });
}

test('runtime pin supplies the stdlib build switches',()=>{
  assert.equal(loadPins().repos.runtime.sha,'6160ea6d2336606a38526ccb6d5fd1210c300ee1');
});

test('stdlib passes both CMake launchers to build.py when configured',{skip:process.platform!=='linux'},t=>{
  const launchers={
    CMAKE_C_COMPILER_LAUNCHER:'/mock cache/c launcher',
    CMAKE_CXX_COMPILER_LAUNCHER:'/mock cache/cxx launcher',
  };
  for(const expected of [launchers,{}]){
    const {child,buildLaunchers}=runStd(t,'bootstrap-stdlib',[...coreOutputs,bc],{launchers:expected});
    assert.equal(child.status,0,child.stderr);
    assert.deepEqual(buildLaunchers,expected);
  }
});

for(const [stage,flags] of [['bootstrap-stdlib',fastFlags],['bootstrap-stdlib-rebuild',fastFlags],['final-stdlib',[]]]){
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
    const final=stage==='final-stdlib';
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

test('final-stdlib: Darwin validation requires dylibs without Linux bitcode',()=>{
  const tuple='darwin_aarch64_cjnative';
  assert.deepEqual(requiredStdOutputs({stage:'final-stdlib',tuple,os:'darwin',shared:'.dylib'}),[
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
      const {child,buildArgs}=runStd(t,'bootstrap-stdlib-rebuild',outputs,{cross,include:true});
      assert.equal(child.status,0,child.stderr);
      assert.deepEqual(toggleArgs(buildArgs),[]);
      assert.deepEqual(buildArgs.filter(arg=>arg.startsWith('--build-args=')),[deprecatedFlag]);
    }
    for(const stage of [undefined,'bootstrap-stdlib','bootstrap-stdlib-rebuild','final-stdlib']){
      const interopFlags=cross.startsWith('ohos-')?['--build-args=--cfg=arkts_interop=on']:[];
      assert.deepEqual(stdlibBuildFlags(stage,cross),[...interopFlags,deprecatedFlag]);
    }
    // WASI uses its own producer. Windows/Linux release overlays come from prebuilt SDKs.
    if(!['wasm32-wasi','windows-x64','linux-x64'].includes(cross)){
      assert.deepEqual(requiredStdOutputs({stage:'final-stdlib',cross,tuple,os:'linux',shared:'.so',include:'/headers'}),outputs);
    }
  });
}

test('disposable stdlib stages pass --stdlib-opt-level -O1 without mutating AddCangjieSource.cmake; final-stdlib and cross stay -O2',t=>{
  assert.equal(stdlibDisposableOptimization('bootstrap-stdlib'),'-O1');
  assert.equal(stdlibDisposableOptimization('bootstrap-stdlib-rebuild'),'-O1');
  assert.equal(stdlibDisposableOptimization('final-stdlib'),null);
  assert.equal(stdlibDisposableOptimization('bootstrap-stdlib','android-aarch64'),null);
  assert.equal(stdlibDisposableOptimization('bootstrap-stdlib-rebuild','ohos-aarch64'),null);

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

  if(process.platform!=='linux')return;
  for(const stage of ['bootstrap-stdlib','bootstrap-stdlib-rebuild']){
    const {child,buildArgs,seenCmake,finalCmake}=runStd(t,stage,[...coreOutputs,bc],{cmakeSource:cmakeOriginal});
    assert.equal(child.status,0,child.stderr);
    assert.ok(buildArgs.includes('--stdlib-opt-level=-O1'),`${stage} must pass --stdlib-opt-level=-O1: ${JSON.stringify(buildArgs)}`);
    assert.equal(buildArgs.includes('--stdlib-opt-level'),false,`${stage} must not split --stdlib-opt-level and -O1 into two argparse tokens`);
    assert.equal(seenCmake,cmakeOriginal,`${stage} must not mutate AddCangjieSource.cmake`);
    assert.equal(finalCmake,cmakeOriginal,`${stage} must leave AddCangjieSource.cmake untouched`);
  }
  const failed=runStd(t,'bootstrap-stdlib-rebuild',[...coreOutputs,bc],{cmakeSource:cmakeOriginal,failBuild:true});
  assert.notEqual(failed.child.status,0);
  assert.equal(failed.seenCmake,cmakeOriginal);
  assert.equal(failed.finalCmake,cmakeOriginal);

  // Final final-stdlib must stay at default -O2 with no --stdlib-opt-level override.
  const finalRun=runStd(t,'final-stdlib',[...coreOutputs,bc,ast],{include:true,cmakeSource:cmakeOriginal});
  assert.equal(finalRun.child.status,0,finalRun.stderr);
  assert.equal(finalRun.buildArgs.includes('--stdlib-opt-level'),false,'final-stdlib must not pass --stdlib-opt-level');
  assert.equal(finalRun.seenCmake,cmakeOriginal,'final-stdlib must keep -O2');
  assert.equal(finalRun.finalCmake,cmakeOriginal);
});

test('isolated Ninja shards install the same final stdlib as the serial build', {
  skip: process.platform !== 'linux' || process.arch !== 'x64',
}, async t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj stdlib shards-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const stdlib = path.join(dir, 'sources/runtime/stdlib');
  const put = (file, content = 'fixture') => {
    const dest = path.join(dir, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, content);
  };
  for (const file of [
    'sources/pcre2/README', `sdk/lib/${tuple}/libcangjie-ast-support.a`,
    'sdk/schema/StdAstFormat.fbs', 'sdk/include/flatbuffers/StdAstFormat_generated.h',
    'sdk/third_party/flatbuffers/bin/flatc', `runtime/lib/${tuple}/input.a`,
    `runtime/runtime/lib/${tuple}/input.so`,
  ]) put(file);
  put('sources/runtime/stdlib/build.py', `import shutil, subprocess, sys
from pathlib import Path
args = sys.argv[1:]
fault = Path('fault')
if fault.exists() and fault.read_text() == args[0]:
    fault.unlink()
    sys.exit('injected ' + args[0])
if args[0] == "clean":
    shutil.rmtree("build", ignore_errors=True)
elif args[0] == "build":
    bc = "OFF" if "--stdlib-build-lto-bc" in args else "ON"
    cmake_build_dir = "build/build"
    subprocess.run(["cmake", "-G", "Ninja", "-S", ".", "-B", cmake_build_dir,
                    "-DCANGJIE_STDLIB_BUILD_LTO_BC=" + bc], check=True)
    import os
    from subprocess import PIPE
    env = os.environ.copy()
    build_cmd = ["ninja"]
    output = subprocess.Popen(build_cmd, cwd=cmake_build_dir, stdout=PIPE, env=env)
    sys.stdout.buffer.write(output.communicate()[0])
    sys.exit(output.returncode)
elif args[0] == "install":
    subprocess.run(["cmake", "--install", "build/build", "--prefix", args[-1]], check=True)
    if fault.exists() and fault.read_text() == 'check':
        fault.unlink()
        (Path(args[-1]) / 'lib/libstdFFI.so').unlink()
`);
  put('sources/runtime/stdlib/input.cj', 'equal across runners');
  put('sources/runtime/stdlib/CMakeLists.txt', `cmake_minimum_required(VERSION 3.16)
project(shards LANGUAGES NONE)
option(CANGJIE_STDLIB_BUILD_LTO_BC "" ON)
foreach(pkg core ast collection math net unittest deriving)
    set(native "\${CMAKE_CURRENT_BINARY_DIR}/${modules}/std.\${pkg}.a")
    set(compiler "${process.execPath}" "\${CMAKE_CURRENT_SOURCE_DIR}/fake-cjc.mjs")
    if(NOT pkg STREQUAL "core")
        set(dependency "\${CMAKE_CURRENT_BINARY_DIR}/${modules}/std.core.a")
    endif()
    add_custom_command(OUTPUT "\${native}"
        COMMAND $ENV{CMAKE_CANGJIE_COMPILER_LAUNCHER} \${compiler} --output "\${native}"
        DEPENDS \${CMAKE_CURRENT_SOURCE_DIR}/input.cj \${dependency} VERBATIM)
    add_custom_target(\${pkg} ALL DEPENDS "\${native}")
    install(FILES "\${native}" "\${CMAKE_CURRENT_BINARY_DIR}/${modules}/std.\${pkg}.cjo" DESTINATION "${modules}")
    if(CANGJIE_STDLIB_BUILD_LTO_BC)
        set(bitcode "\${CMAKE_CURRENT_BINARY_DIR}/modules/${tuple}_bc/std/libstd.\${pkg}.bc")
        add_custom_command(OUTPUT "\${bitcode}"
            COMMAND $ENV{CMAKE_CANGJIE_COMPILER_LAUNCHER} \${compiler} --output "\${bitcode}"
            DEPENDS "\${native}" VERBATIM)
        add_custom_target(\${pkg}_bc ALL DEPENDS "\${bitcode}")
        install(FILES "\${bitcode}" DESTINATION "${modules}")
    endif()
endforeach()
${coreOutputs.slice(1).map(file => `file(WRITE "\${CMAKE_CURRENT_BINARY_DIR}/${file}" "fixture")
install(FILES "\${CMAKE_CURRENT_BINARY_DIR}/${file}" DESTINATION "${path.dirname(file)}")`).join('\n')}
`);
  put('sources/runtime/stdlib/fake-cjc.mjs', `
import fs from 'node:fs';
import path from 'node:path';
const output = process.argv.at(-1);
fs.appendFileSync(new URL('./invocations', import.meta.url), path.basename(output) + '\\n');
fs.mkdirSync(path.dirname(output), { recursive: true });
fs.copyFileSync(new URL('./input.cj', import.meta.url), output);
if (output.endsWith('.a')) fs.copyFileSync(output, output.slice(0, -2) + '.cjo');
`);
  const run = (command, args, encoding = 'utf8') => {
    const result = spawnSync(command, args, { cwd: dir, encoding });
    assert.ifError(result.error);
    return result;
  };
  const build = (...extra) => run(process.execPath, [
    path.join(repo, 'build/build-stdlib.mjs'), '--stage', 'final-stdlib', '--sources', 'sources',
    '--runtime', 'runtime', '--sdk', 'sdk', '--jobs', '2', ...extra,
  ]);
  const ok = ({ status, stdout, stderr }) => assert.equal(status, 0, stdout + stderr);
  ok(build('--out', 'serial'));
  const files = (root) => fs.readdirSync(path.join(dir, root), { recursive: true, withFileTypes: true })
    .filter(entry => entry.isFile())
    .map(entry => {
      const file = path.join(entry.parentPath, entry.name);
      return [path.relative(path.join(dir, root), file), fs.readFileSync(file, 'utf8')];
    }).sort();
  for (const index of [1, 2, 3]) {
    const output = 'packages-' + index;
    ok(build('--out', output, '--package-shard', index + '/3'));
    fs.cpSync(path.join(dir, output), path.join(dir, 'packages'), { recursive: true });
  }
  assert.equal(fs.existsSync(path.join(stdlib, '.build-shard.py')), false);
  const invocations = path.join(stdlib, 'invocations');
  fs.writeFileSync(invocations, '');
  ok(build('--out', 'reused', '--package-shards', 'packages'));
  assert.equal(fs.readFileSync(invocations, 'utf8'), '', 'all package compiles came from shards');
  assert.deepEqual(files('reused'), files('serial'));

  // Execute the seed cache-miss steps with the real wrapper and a stage 3 sentinel.
  const workflow = run('/usr/bin/python3', ['-c',
    'import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))["jobs"]["host-sdk-core"]["steps"]))',
    path.join(repo, '.github/workflows/release-host-sdk.yml')]);
  ok(workflow);
  const steps = JSON.parse(workflow.stdout);
  const cacheDir = 'checkout/.final-std-cache';
  const restore = steps.find(s => s.id === 'std_cache');
  const saveAtCore = steps.findIndex(s => s.name === 'Save final std');
  const save = steps[saveAtCore];
  const cleanup = steps[saveAtCore + 1];
  assert.equal(restore.uses, 'actions/cache/restore@v6.1.0');
  assert.equal(save.uses, 'actions/cache/save@v6.1.0');
  assert.deepEqual(save.with, restore.with);
  assert.equal(save.if, steps[saveAtCore - 1].if);
  assert.equal(cleanup.if, 'always()');
  const commands = ['Build final std', 'Stage final std for caching', 'Build stage 3'].map(name => {
    const step = steps.find(s => s.name === name);
    assert.ok(!step['continue-on-error']);
    assert.doesNotMatch(step.if, /always\(|failure\(|cancelled\(/);
    return step.run;
  });
  // Stand in for actions/cache/save, then run the workflow cleanup before stage 3.
  commands.splice(2, 0, 'test -d .final-std-cache', cleanup.run);
  put('checkout/build/build-compiler.mjs', `import fs from 'node:fs'; fs.writeFileSync('../stage3', 'ran');`);
  put('checkout/build/build-stdlib.mjs', `import { spawnSync } from 'node:child_process';
const child = spawnSync(process.execPath, [${JSON.stringify(path.join(repo, 'build/build-stdlib.mjs'))}, ...process.argv.slice(2)], { stdio: 'inherit' });
console.error('stdlib rc=' + child.status);
process.exit(child.status ?? 1);`);
  put('base/native/include/cangjie/CHIR/IR/AttributeInfo.h', 'class AttributeInfo {};');
  // CMake canonicalizes the build root. Keep the launcher and generated paths identical.
  fs.renameSync(path.join(dir, 'sources'), path.join(dir, 'src'));
  for (const [target, link] of [['src', 'sources'], ['../runtime', 'base/runtime'], ['packages', 'stdlib-shards']])
    fs.symlinkSync(target, path.join(dir, link));
  for (const mode of ['unavailable', 'complete', 'build', 'install', 'check', 'partial']) {
    await t.test('Release final std: ' + mode, () => {
      for (const file of ['stage2', 'final-std', 'final-std.work', cacheDir, 'stage3'])
        fs.rmSync(path.join(dir, file), { recursive: true, force: true });
      fs.symlinkSync('sdk', path.join(dir, 'stage2'));
      fs.writeFileSync(invocations, '');
      const failure = ['build', 'install', 'check'].includes(mode);
      put('sources/runtime/stdlib/fault', failure ? mode : '');
      const missing = path.join(dir, 'packages', modules, 'std.core.cjo');
      const original = fs.readFileSync(missing);
      if (mode === 'partial') fs.rmSync(missing);
      const result = spawnSync('bash', ['-eo', 'pipefail', '-c', commands.join('\n')], {
        cwd: path.join(dir, 'checkout'), encoding: 'utf8',
        env: { ...process.env, RUNNER_TEMP: dir, PLATFORM: 'linux-x64', SHARD: '',
          SHARDS_DOWNLOADED: String(mode !== 'unavailable') },
      });
      if (mode === 'partial') fs.writeFileSync(missing, original);
      const compiled = fs.readFileSync(invocations, 'utf8');
      const cache = fs.existsSync(path.join(dir, cacheDir));
      const stage3 = fs.existsSync(path.join(dir, 'stage3'));
      const exits = result.stderr.match(/stdlib rc=\d+/g);
      t.diagnostic(`${mode} ${exits} rc=${result.status} cache=${cache} stage3=${stage3} compiles=${compiled.split('\n').length - 1}`);
      if (failure) assert.match(result.stderr, mode === 'check' ? /ENOENT.*libstdFFI\.so/ : new RegExp('injected ' + mode));
      assert.equal(result.status, failure ? 1 : 0, result.stderr);
      assert.deepEqual(exits, ['stdlib rc=' + result.status]);
      assert.equal(cache, false, 'cache staging directory must be removed');
      assert.equal(stage3, !failure);
      if (mode === 'unavailable') assert.match(compiled, /std.core.a/);
      else assert.equal(compiled, mode === 'partial' ? 'std.core.a\n' : '');
    });
  }

  // darwin-x64 has one shard. Its job finishes the std, exports the packages and only then saves
  // the cache that lets host-sdk-core skip the sources and the final build.
  const single = run('/usr/bin/python3', ['-c',
    'import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))["jobs"]["stdlib-shard"]["steps"]))',
    path.join(repo, '.github/workflows/release-host-sdk.yml')]);
  ok(single);
  const shardSteps = JSON.parse(single.stdout);
  const at = (match) => {
    const found = shardSteps.filter(match);
    assert.equal(found.length, 1);
    return shardSteps.indexOf(found[0]);
  };
  const buildAt = at(s => s.name === 'Build final stdlib shard');
  const uploadAt = at(s => s.uses?.startsWith('actions/upload-artifact@'));
  const stageAt = at(s => s.name === 'Stage the complete final std for caching');
  const saveAt = at(s => s.uses?.startsWith('actions/cache/save@'));
  assert.ok(buildAt < uploadAt && uploadAt < stageAt && stageAt < saveAt);
  for (const i of [buildAt, uploadAt, stageAt, saveAt]) {
    // No status function and no continue-on-error: a failed step stops everything after it.
    assert.equal(shardSteps[i]['continue-on-error'], undefined);
    assert.doesNotMatch(String(shardSteps[i].if ?? ''), /always\(|failure\(|cancelled\(/);
  }
  for (const i of [stageAt, saveAt])
    assert.equal(shardSteps[i].if, "strategy.job-total == 1 && needs.stdlib-cache-probe.outputs.key != ''");
  assert.deepEqual(shardSteps[saveAt + 1], cleanup);
  assert.equal(shardSteps[saveAt].with.path, restore.with.path);
  assert.equal(shardSteps[saveAt].with.key, restore.with.key);
  for (const name of ['Fetch stdlib sources', 'Build final std'])
    assert.equal(steps.find(s => s.name === name).if, "steps.std_cache.outputs.cache-hit != 'true'");
  for (const mode of ['complete', 'build', 'install', 'check']) {
    await t.test('Release single stdlib shard: ' + mode, () => {
      for (const file of ['stage2', 'final-std', 'final-std.work', cacheDir, 'stdlib-shard'])
        fs.rmSync(path.join(dir, file), { recursive: true, force: true });
      fs.symlinkSync('sdk', path.join(dir, 'stage2'));
      const failure = mode !== 'complete';
      put('sources/runtime/stdlib/fault', failure ? mode : '');
      const result = spawnSync('bash', ['-eo', 'pipefail', '-c', [buildAt, stageAt].map(i => shardSteps[i].run).join('\n')], {
        cwd: path.join(dir, 'checkout'), encoding: 'utf8',
        env: { ...process.env, RUNNER_TEMP: dir, PLATFORM: 'linux-x64', SHARD: '1/1' },
      });
      assert.equal(result.status, failure ? 1 : 0, result.stderr);
      assert.deepEqual(result.stderr.match(/stdlib rc=\d+/g), ['stdlib rc=' + result.status]);
      // Nothing to upload and nothing to cache unless the whole std was verified.
      for (const file of ['stdlib-shard', cacheDir])
        assert.equal(fs.existsSync(path.join(dir, file)), !failure, file);
      if (failure) return;
      assert.deepEqual(files(cacheDir), files('serial'));
      assert.deepEqual(files('stdlib-shard'), files('packages'), 'same artifact as the sharded build');
    });
  }
  const both = build('--out', 'both', '--package-shard', '1/3', '--package-shard-out', 'exported');
  assert.notEqual(both.status, 0);
  assert.match(both.stderr, /choose one stdlib shard option/);

  fs.unlinkSync(path.join(dir, 'sources'));
  fs.renameSync(path.join(dir, 'src'), path.join(dir, 'sources'));
  fs.writeFileSync(invocations, '');
  // A partial native package must fall back as a unit. The dependent bitcode can still be reused.
  fs.rmSync(path.join(dir, 'packages', modules, 'std.core.cjo'));
  ok(build('--out', 'partial', '--package-shards', 'packages'));
  assert.equal(fs.readFileSync(invocations, 'utf8'), 'std.core.a\n');
  assert.deepEqual(files('partial'), files('serial'));
});

test('partitionStdlibTargets keeps real CMake .a/.bc pairs together and spreads the non-core heavyweights', async () => {
  const { packageStem, partitionStdlibTargets } = await import('../../build/ci/stdlib-shards.mjs');
  const tuple = 'linux_x86_64_cjnative';
  // The names stdlib/cmake/modules/AddCangjieSource.cmake declares: only the bitcode has a lib prefix.
  const native = (stem) => `modules/${tuple}/std/${stem}.a`;
  const bitcode = (stem) => `modules/${tuple}_bc/std/lib${stem}.bc`;
  const stems = [
    'std.core', 'std.unittest', 'std.net', 'std.unittest.mock', 'std.unittest.testmacro',
    'std.ast', 'std.database.sql', 'std.collection', 'std.reflect', 'std.unittest.common',
    'std.unittest.prop_test', 'std.sync', 'std.io', 'std.fs', 'std.time', 'std.math',
  ];
  for (const stem of stems) {
    for (const target of [native(stem), bitcode(stem), `x/lib${stem}.a`, `x/${stem}.bc`])
      assert.equal(packageStem(target), stem, target);
  }
  const packages = stems.flatMap((stem) => [native(stem), bitcode(stem)]).sort();
  for (const count of [1, 2, 3, 4, 5]) {
    const shards = Array.from({ length: count }, (_, i) => partitionStdlibTargets(packages, count, i + 1));
    assert.deepEqual(shards.flat().sort(), packages, `${count} shards: exact partition with no drops or duplicates`);
    for (const stem of stems) {
      const owner = shards.findIndex((shard) => shard.includes(native(stem)));
      assert.ok(owner >= 0 && shards[owner].includes(bitcode(stem)),
        `${count} shards: ${stem} .a and .bc must stay on the same shard`);
    }
    if (count < 4) continue;
    const heavy = ['std.unittest', 'std.net', 'std.unittest.mock', 'std.unittest.testmacro'];
    const owners = new Set(heavy.map((stem) => shards.findIndex((shard) => shard.includes(native(stem)))));
    assert.equal(owners.size, 4, `${count} shards: the top 4 non-core heavyweights must land on 4 distinct shards`);
    // Every shard builds std.core anyway, so owning it must not cost a shard its other packages.
    const coreOwner = shards.find((shard) => shard.includes(native('std.core')));
    assert.ok(coreOwner.length > 2, `${count} shards: the std.core owner must also own other packages`);
  }
});
