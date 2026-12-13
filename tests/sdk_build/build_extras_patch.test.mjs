import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {
  patchCjlintSdkAnalysisRoot, patchHleDtsparserPaths, patchCjpmReleaseOpt, patchWindowsFrontendCxxLibraries,
} from '../../build/extras/source-patches.mjs';
import { installToolLibraries, sdkProvidedSharedLibs } from '../../build/lib/sdk-install.mjs';
import { loadPins, repo } from '../../build/common.mjs';
import { sdkPlatform } from '../../build/lib/platforms.mjs';

function fixture(t){
  const dir=fs.mkdtempSync(path.join(os.tmpdir(),'cjcj-extras-patch-'));
  t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));
  return dir;
}

function put(file,content='fixture'){
  fs.mkdirSync(path.dirname(file),{recursive:true});
  fs.writeFileSync(file,content);
}

// Upstream cjcj-tools@a281997857ed:packages/cjpm/build/build.mjs:52-57,69
const CJPM_BUILD_ORIG=[
  "  const common=['-j'+jobs,'--trimpath='+build,'--import-path',path.join(build,'bin')];",
  "  if(o['build-type']==='debug')common.push('-g');",
  "  const packages=['toml','util','config','watcher','implement','command'];",
  "  for(const name of packages)run([cjc,...common,'-p',path.join(root,'src',name),'--import-path',stdx,'--output-type=staticlib','--output-dir',out,'-o','libcjpm.'+name+'.a']);",
  "  run([cjc,...common,'--import-path',stdx,...links,...extra,'-p',path.join(root,'src'),'-O2','--output-dir',out,'-o',binary]);",
  '',
].join('\n');

const CJPM_BUILD_EXPECTED=[
  "  const common=['-j'+jobs,'--trimpath='+build,'--import-path',path.join(build,'bin')];",
  "  common.push(o['build-type']==='debug'?'-g':'-O2');",
  "  const packages=['toml','util','config','watcher','implement','command'];",
  "  for(const name of packages)run([cjc,...common,'-p',path.join(root,'src',name),'--import-path',stdx,'--output-type=staticlib','--output-dir',out,'-o','libcjpm.'+name+'.a']);",
  "  run([cjc,...common,'--import-path',stdx,...links,...extra,'-p',path.join(root,'src'),'-O2','--output-dir',out,'-o',binary]);",
  '',
].join('\n');

test('tools pin matches the cjcj-tools revision patched by patchCjpmReleaseOpt',()=>{
  assert.equal(loadPins().repos.tools.sha,'544abbbe07724c2cfe46a83c2d7e07d93020ae0a');
});

test('patchCjpmReleaseOpt patches upstream cjpm build.mjs (LF, CRLF, and indentation) idempotently',t=>{
  // LF line endings + idempotency
  const lfDir=fixture(t),lfFile=path.join(lfDir,'packages/cjpm/build/build.mjs');
  put(lfFile,CJPM_BUILD_ORIG);
  assert.equal(patchCjpmReleaseOpt(lfDir),true);
  assert.equal(fs.readFileSync(lfFile,'utf8'),CJPM_BUILD_EXPECTED);
  assert.equal(patchCjpmReleaseOpt(lfDir),false);
  assert.equal(fs.readFileSync(lfFile,'utf8'),CJPM_BUILD_EXPECTED);

  // CRLF line endings + idempotency
  const crlfDir=fixture(t),crlfFile=path.join(crlfDir,'packages/cjpm/build/build.mjs');
  put(crlfFile,CJPM_BUILD_ORIG.replaceAll('\n','\r\n'));
  assert.equal(patchCjpmReleaseOpt(crlfDir),true);
  assert.equal(fs.readFileSync(crlfFile,'utf8'),CJPM_BUILD_EXPECTED.replaceAll('\n','\r\n'));
  assert.equal(patchCjpmReleaseOpt(crlfDir),false);
  assert.equal(fs.readFileSync(crlfFile,'utf8'),CJPM_BUILD_EXPECTED.replaceAll('\n','\r\n'));

  // Zero, 4-space, and tab indentation preservation
  for(const indent of ['','    ','\t']){
    const dir=fixture(t),file=path.join(dir,'packages/cjpm/build/build.mjs');
    const orig=`${indent}if(o['build-type']==='debug')common.push('-g');\n`;
    const expected=`${indent}common.push(o['build-type']==='debug'?'-g':'-O2');\n`;
    put(file,orig);
    assert.equal(patchCjpmReleaseOpt(dir),true);
    assert.equal(fs.readFileSync(file,'utf8'),expected);
    assert.equal(patchCjpmReleaseOpt(dir),false);
    assert.equal(fs.readFileSync(file,'utf8'),expected);
  }
});

test('patchCjpmReleaseOpt returns false without mutation for missing, already-patched, or unrelated files',t=>{
  const base=fixture(t);
  assert.equal(patchCjpmReleaseOpt(path.join(base,'nonexistent')),false);
  assert.equal(patchCjpmReleaseOpt(base),false);

  for(const content of [
    CJPM_BUILD_EXPECTED,
    "  if(o['build-type']==='debug')common.push('-g');\n  else common.push('-O2');\n",
    "  if(o['build-type']==='debug')common.push('-g');else common.push('-O2');\n",
    "  if(o['build-type']==='debug')common.push('-g');\n  if(o['build-type']==='release')common.push('-O2');\n",
    "  // if(o['build-type']==='debug')common.push('-g');\n",
    "  const common=['-j4'];\n",
  ]){
    const dir=fixture(t),file=path.join(dir,'packages/cjpm/build/build.mjs');
    put(file,content);
    assert.equal(patchCjpmReleaseOpt(dir),false);
    assert.equal(fs.readFileSync(file,'utf8'),content);
  }
});

test('patched cjpm build.mjs expression selects -g for debug and -O2 for release',t=>{
  const evalCommon=(line,buildType)=>{
    const fn=new Function('o',`const common=[];\n${line}\nreturn common;`);
    return fn({'build-type':buildType});
  };
  const origLine=CJPM_BUILD_ORIG.split('\n')[1];
  // Negative control: upstream line omits -O2 in release mode.
  assert.deepEqual(evalCommon(origLine,'debug'),['-g']);
  assert.deepEqual(evalCommon(origLine,'release'),[]);

  const dir=fixture(t),file=path.join(dir,'packages/cjpm/build/build.mjs');
  put(file,CJPM_BUILD_ORIG);
  assert.equal(patchCjpmReleaseOpt(dir),true);
  const patchedLine=fs.readFileSync(file,'utf8').split('\n')[1];
  assert.equal(patchedLine,"  common.push(o['build-type']==='debug'?'-g':'-O2');");
  assert.deepEqual(evalCommon(patchedLine,'debug'),['-g']);
  assert.deepEqual(evalCommon(patchedLine,'release'),['-O2']);
});

test('the cjpm-only fallback builds reduced stdx and invokes only the pinned cjpm producer', t => {
  const dir = fixture(t);
  const sdk = dir + '/sdk';
  const src = dir + '/src';
  put(sdk + '/include/cangjie/CHIR/IR/AttributeInfo.h', 'class AttributeInfo {};');
  put(src + '/tools/packages/cjpm/build/build.mjs', CJPM_BUILD_ORIG);
  put(dir + '/preload.mjs', `
    import fs from 'node:fs';
    import cp from 'node:child_process';
    cp.spawnSync = (cmd, args, opts) => {
      fs.appendFileSync('calls', JSON.stringify({ args, stdx: opts.env.CANGJIE_STDX_PATH }) + '\\n');
      if (args[1] === 'install') {
        const prefix = args[args.indexOf('--prefix') + 1];
        fs.mkdirSync(prefix + '/bin', { recursive: true });
        fs.mkdirSync(prefix + '/config', { recursive: true });
        fs.writeFileSync(prefix + '/bin/cjpm', 'cjpm');
        fs.writeFileSync(prefix + '/config/cangjie-repo.toml', 'config');
      }
      return { status: 0 };
    };
  `);
  const result = spawnSync(process.execPath, [
    '--import', dir + '/preload.mjs', repo + '/build/build-extras.mjs', '--only', 'cjpm',
    '--platform', 'linux-x64', '--sdk', sdk, '--sources', src, '--include', sdk + '/include',
  ], { cwd: dir, encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  const calls = fs.readFileSync(dir + '/calls', 'utf8').trim().split('\n').map(JSON.parse);
  assert.equal(calls.length, 5);
  assert.deepEqual(calls.slice(0, 3).map(c => c.args[2]), ['clean', 'build', 'install']);
  assert.ok(calls[1].args.includes('--skip-chir') && calls[1].args.includes('--skip-syntax'));
  for (const [i, phase] of ['build', 'install'].entries()) {
    const { args, stdx } = calls[i + 3];
    assert.deepEqual(args.slice(0, 4), [src + '/tools/build.mjs', phase, '--tool', 'cjpm']);
    assert.equal(stdx, sdk + '/stdx/linux_x86_64_cjnative/static/stdx');
  }
  assert.equal(fs.readFileSync(sdk + '/tools/config/cangjie-repo.toml', 'utf8'), 'config');
  assert.equal(fs.readFileSync(sdk + '/tools/bin/cjpm', 'utf8'), 'cjpm');
});

test('build-extras CLI patches packages/cjpm/build/build.mjs before invoking tools/build.mjs for cjpm',t=>{
  if(process.platform!=='linux')return;
  const dir=fixture(t),src=path.join(dir,'src'),sdk=path.join(dir,'sdk'),host=path.join(dir,'host');
  const tools=path.join(src,'tools'),cjpmBuild=path.join(tools,'packages/cjpm/build/build.mjs');
  const log=path.join(dir,'cjpm-snapshot.json'),preload=path.join(dir,'preload.mjs');
  put(path.join(tools,'packages/hle/src/dtsparser/package.json'),'{}');
  put(cjpmBuild,CJPM_BUILD_ORIG);
  put(sdk+'/share/cjcj/cjo/codegen@cjcj/libcodegen@cjcj.a');
  put(path.join(dir,'cjbind'));
  put(preload,`import fs from 'node:fs';
import cp from 'node:child_process';
cp.spawnSync=(cmd,args)=>{
  if(cmd==='git')return {status:0,stdout:'fixture-ref'};
  if(cmd.endsWith('/llvm-ar'))return {status:0};
  if(cmd==='npm')return {status:0};
  if(cmd!==process.execPath||args[0]!==${JSON.stringify(tools)}+'/build.mjs')throw Error('unexpected command: '+cmd+' '+args);
  const tool=args[args.indexOf('--tool')+1];
  if(args[1]==='build'&&tool==='cjpm'){
    fs.writeFileSync(${JSON.stringify(log)},JSON.stringify({
      args,
      cjpmBuildContent:fs.readFileSync(${JSON.stringify(cjpmBuild)},'utf8'),
    }));
  }
  if(args[1]==='install'){
    const bin=args[args.indexOf('--prefix')+1]+'/bin';
    fs.mkdirSync(bin,{recursive:true});
    fs.writeFileSync(bin+'/'+tool,'');
  }
  return {status:0};
};`);
  const child=spawnSync(process.execPath,[
    '--import',preload,
    path.join(repo,'build/build-extras.mjs'),
    '--platform','linux-aarch64','--only','tools',
    '--sdk',sdk,'--host-sdk',host,'--sources',src,'--cjbind',path.join(dir,'cjbind'),
  ],{cwd:dir,encoding:'utf8'});
  assert.equal(child.status,0,child.stderr);
  const snapshot=JSON.parse(fs.readFileSync(log,'utf8'));
  assert.equal(snapshot.cjpmBuildContent,CJPM_BUILD_EXPECTED);
});

// Upstream cjcj-tools@a281997857ed:packages/build/native-host.mjs:40-45
const NATIVE_HOST_ORIG=[
  "export function frontendCxxLibraries(platform = process.platform, mingw = process.env.MINGW_PATH) {",
  "  if (platform === 'darwin') return ['-lc++'];",
  "  if (platform !== 'win32') return ['-lstdc++'];",
  "  if (!mingw) throw Error('MINGW_PATH is required for the selected Windows C++ runtime');",
  "  return ['-L'+path.join(mingw,'x86_64-w64-mingw32/lib'),'-lc++','-lunwind'];",
  "}",
  '',
].join('\n');

const NATIVE_HOST_EXPECTED=[
  "export function frontendCxxLibraries(platform = process.platform, mingw = process.env.MINGW_PATH) {",
  "  if (platform === 'darwin') return ['-lc++'];",
  "  if (platform !== 'win32') return ['-lstdc++'];",
  "  if (!mingw) throw Error('MINGW_PATH is required for the selected Windows C++ runtime');",
  "  return ['-L'+path.join(mingw,'x86_64-w64-mingw32/lib'),path.join(mingw,'x86_64-w64-mingw32/lib/libc++.dll.a'),path.join(mingw,'x86_64-w64-mingw32/lib/libunwind.dll.a')];",
  "}",
  '',
].join('\n');

test('patchWindowsFrontendCxxLibraries patches native-host.mjs (LF, CRLF, indentation) idempotently',t=>{
  const lfDir=fixture(t),lfFile=path.join(lfDir,'packages/build/native-host.mjs');
  put(lfFile,NATIVE_HOST_ORIG);
  assert.equal(patchWindowsFrontendCxxLibraries(lfDir),true);
  assert.equal(fs.readFileSync(lfFile,'utf8'),NATIVE_HOST_EXPECTED);
  assert.equal(patchWindowsFrontendCxxLibraries(lfDir),false);

  const crlfDir=fixture(t),crlfFile=path.join(crlfDir,'packages/build/native-host.mjs');
  put(crlfFile,NATIVE_HOST_ORIG.replaceAll('\n','\r\n'));
  assert.equal(patchWindowsFrontendCxxLibraries(crlfDir),true);
  assert.equal(fs.readFileSync(crlfFile,'utf8'),NATIVE_HOST_EXPECTED.replaceAll('\n','\r\n'));
  assert.equal(patchWindowsFrontendCxxLibraries(crlfDir),false);

  for(const indent of ['','    ','\t']){
    const dir=fixture(t),file=path.join(dir,'packages/build/native-host.mjs');
    const orig=`${indent}return ['-L'+path.join(mingw,'x86_64-w64-mingw32/lib'),'-lc++','-lunwind'];\n`;
    const expected=`${indent}return ['-L'+path.join(mingw,'x86_64-w64-mingw32/lib'),path.join(mingw,'x86_64-w64-mingw32/lib/libc++.dll.a'),path.join(mingw,'x86_64-w64-mingw32/lib/libunwind.dll.a')];\n`;
    put(file,orig);
    assert.equal(patchWindowsFrontendCxxLibraries(dir),true);
    assert.equal(fs.readFileSync(file,'utf8'),expected);
    assert.equal(patchWindowsFrontendCxxLibraries(dir),false);
  }
});

test('patchWindowsFrontendCxxLibraries returns false for missing, already-patched, or unrelated files and evaluates to dynamic import archives',t=>{
  const base=fixture(t);
  assert.equal(patchWindowsFrontendCxxLibraries(path.join(base,'missing')),false);
  assert.equal(patchWindowsFrontendCxxLibraries(base),false);

  for(const content of [
    NATIVE_HOST_EXPECTED,
    "  // return ['-L'+path.join(mingw,'x86_64-w64-mingw32/lib'),'-lc++','-lunwind'];\n",
    "  export function other(){ return []; }\n",
  ]){
    const d=fixture(t),f=path.join(d,'packages/build/native-host.mjs');
    put(f,content);
    assert.equal(patchWindowsFrontendCxxLibraries(d),false);
    assert.equal(fs.readFileSync(f,'utf8'),content);
  }

  // Comment mentioning .dll.a must not suppress patching the actual return line.
  const commentedDir=fixture(t),commentedFile=path.join(commentedDir,'packages/build/native-host.mjs');
  put(commentedFile,"// libc++.dll.a and libunwind.dll.a\n"+NATIVE_HOST_ORIG);
  assert.equal(patchWindowsFrontendCxxLibraries(commentedDir),true);
  assert.equal(fs.readFileSync(commentedFile,'utf8'),"// libc++.dll.a and libunwind.dll.a\n"+NATIVE_HOST_EXPECTED);

  const dir=fixture(t),file=path.join(dir,'packages/build/native-host.mjs');
  put(file,NATIVE_HOST_ORIG);
  assert.equal(patchWindowsFrontendCxxLibraries(dir),true);
  const patchedLine=fs.readFileSync(file,'utf8').split('\n')[4];
  const evalFn=(pathImpl,mingw,line)=>new Function('path','mingw',line)(pathImpl,mingw);
  assert.deepEqual(evalFn(path.posix,'/mingw-root',NATIVE_HOST_ORIG.split('\n')[4]),['-L/mingw-root/x86_64-w64-mingw32/lib','-lc++','-lunwind']);
  assert.deepEqual(evalFn(path.posix,'/mingw-root',patchedLine),[
    '-L/mingw-root/x86_64-w64-mingw32/lib',
    '/mingw-root/x86_64-w64-mingw32/lib/libc++.dll.a',
    '/mingw-root/x86_64-w64-mingw32/lib/libunwind.dll.a',
  ]);
  assert.deepEqual(evalFn(path.win32,'C:\\mingw-root',NATIVE_HOST_ORIG.split('\n')[4]),['-LC:\\mingw-root\\x86_64-w64-mingw32\\lib','-lc++','-lunwind']);
  assert.deepEqual(evalFn(path.win32,'C:\\mingw-root',patchedLine),[
    '-LC:\\mingw-root\\x86_64-w64-mingw32\\lib',
    'C:\\mingw-root\\x86_64-w64-mingw32\\lib\\libc++.dll.a',
    'C:\\mingw-root\\x86_64-w64-mingw32\\lib\\libunwind.dll.a',
  ]);
});

test('build-extras CLI patches native-host.mjs before invoking Windows tools',t=>{
  if(process.platform!=='linux')return;
  const dir=fixture(t),src=path.join(dir,'src'),sdk=path.join(dir,'sdk'),host=path.join(dir,'host');
  const tools=path.join(src,'tools'),nativeHost=path.join(tools,'packages/build/native-host.mjs');
  const log=path.join(dir,'win-tools-snapshot.json'),preload=path.join(dir,'preload.mjs');
  const mingw=path.join(dir,'mingw'),lombok=path.join(dir,'lombok.jar');
  put(path.join(tools,'packages/hle/src/dtsparser/package.json'),'{}');
  put(nativeHost,NATIVE_HOST_ORIG);
  put(sdk+'/share/cjcj/cjo/codegen@cjcj/libcodegen@cjcj.a');
  put(path.join(dir,'cjbind.exe'));
  put(lombok,'jar');
  put(preload,`import fs from 'node:fs';
import cp from 'node:child_process';
cp.spawnSync=(cmd,args)=>{
  if(cmd==='git')return {status:0,stdout:'fixture-ref'};
  if(cmd.endsWith('/gendef.exe'))return {status:0,stdout:'EXPORTS\\n'};
  if(cmd.endsWith('/llvm-dlltool.exe')||cmd.endsWith('/llvm-ar.exe'))return {status:0};
  if(cmd===process.execPath&&args[0].endsWith('npm-cli.js'))return {status:0};
  if(cmd!==process.execPath||args[0]!==${JSON.stringify(tools)}+'/build.mjs')throw Error('unexpected command: '+cmd+' '+args);
  const tool=args[args.indexOf('--tool')+1];
  if(args[1]==='build'&&tool==='cjcompat'){
    fs.writeFileSync(${JSON.stringify(log)},JSON.stringify({
      nativeHostContent:fs.readFileSync(${JSON.stringify(nativeHost)},'utf8'),
    }));
  }
  if(args[1]==='install'){
    const bin=args[args.indexOf('--prefix')+1]+'/bin';
    fs.mkdirSync(bin,{recursive:true});
    const binName=tool==='lsp'?'cangjie-lsp.exe':tool+'.exe';
    fs.writeFileSync(bin+'/'+binName,'');
  }
  return {status:0};
};`);
  const child=spawnSync(process.execPath,[
    '--import',preload,
    path.join(repo,'build/build-extras.mjs'),
    '--platform','windows-x64','--only','tools',
    '--sdk',sdk,'--host-sdk',host,'--sources',src,'--cjbind',path.join(dir,'cjbind.exe'),
    '--lombok',lombok,
  ],{cwd:dir,encoding:'utf8',env:{...process.env,CJCJ_WINDOWS_TOOLCHAIN:mingw,JAVA_HOME:path.join(dir,'jdk')}});
  assert.equal(child.status,0,child.stderr);
  const snapshot=JSON.parse(fs.readFileSync(log,'utf8'));
  assert.equal(snapshot.nativeHostContent,NATIVE_HOST_EXPECTED);
});

test('patchCjlintSdkAnalysisRoot patches cjlint FrontendPipeline.cj idempotently',t=>{
  const dir=fixture(t),file=path.join(dir,'packages/cjlint/src/FrontendPipeline.cj');
  const orig=[
    '    let configuration = invocation.globalOptions',
    '    configuration.executablePath = executable',
    "    // Keep the frontend's standard and third-party modules on the same SDK.",
    '    let analysisRoot = if (options.modules.isEmpty()) { options.applicationRoot } else { options.modules }',
    '    configuration.cangjieHome = analysisRoot',
    '',
  ].join('\n');
  put(file,orig);
  assert.equal(patchCjlintSdkAnalysisRoot(dir),true);
  const patched=fs.readFileSync(file,'utf8');
  assert.match(patched,/getVariable\("CANGJIE_HOME"\)/);
  assert.match(patched,/FileUtil\.GetDirPath\(options\.applicationRoot\)/);
  assert.match(patched,/let sdkCompiler = FileUtil\.JoinPath\(FileUtil\.JoinPath\(analysisRoot, "bin"\), "cjc"\)/);
  assert.equal(patchCjlintSdkAnalysisRoot(dir),false,'patch must be idempotent');
});

test('installToolLibraries copies only tool-private shared libs and skips SDK-provided libs',t=>{
  const dir=fixture(t),sdk=path.join(dir,'sdk'),win=sdkPlatform('windows-x64');
  put(path.join(sdk,'bin/libc++.dll'),'sdk-cxx');
  put(path.join(sdk,'runtime/lib',win.tuple,'libcangjie-runtime.dll'),'sdk-rt');
  put(path.join(sdk,'runtime/lib',win.tuple,'libcangjie-std-core.dll'),'sdk-std');
  put(path.join(sdk,'runtime/lib',win.tuple,'libboundscheck.dll'),'sdk-bc');
  put(path.join(sdk,'third_party/llvm/bin/libLLVM-15.dll'),'sdk-llvm');
  put(path.join(sdk,'third_party/llvm/bin/libLLVM-Foundation-15.dll'),'sdk-llvm-f');
  put(path.join(sdk,'stdx',win.tuple,'dynamic/stdx/libstdx.chir.dll'),'sdk-stdx');
  if(process.platform!=='win32'){
    fs.mkdirSync(path.join(sdk,'runtime/lib',win.tuple),{recursive:true});
    fs.symlinkSync('missing-target.dll',path.join(sdk,'runtime/lib',win.tuple,'libbroken.dll'));
  }
  const provided=sdkProvidedSharedLibs(sdk,win);
  assert.ok(provided.has('libc++.dll'));
  assert.ok(provided.has('libllvm-15.dll'));
  assert.ok(provided.has('libcangjie-std-core.dll'));
  // stdx ships as a standalone archive, so the SDK never provides stdx DLLs to tools.
  assert.equal(provided.has('libstdx.chir.dll'),false);
  assert.equal(provided.has('libbroken.dll'),false);

  const profLib=path.join(dir,'install/cjprof/lib');
  put(path.join(profLib,'libllvm-15.dll'),'dup');
  put(path.join(profLib,'libc++.dll'),'dup');
  put(path.join(profLib,'libcangjie-runtime.dll'),'dup');
  put(path.join(profLib,'libcjprof-cangjie.dll'),'priv-cj');
  put(path.join(profLib,'cjprof-jni.dll'),'priv-jni');
  installToolLibraries(profLib,sdk,win);
  assert.equal(fs.existsSync(path.join(sdk,'tools/lib/libcjprof-cangjie.dll')),true);
  assert.equal(fs.existsSync(path.join(sdk,'tools/lib/cjprof-jni.dll')),true);
  assert.equal(fs.existsSync(path.join(sdk,'tools/lib/libllvm-15.dll')),false);
  assert.equal(fs.existsSync(path.join(sdk,'tools/lib/libc++.dll')),false);
  assert.equal(fs.existsSync(path.join(sdk,'tools/lib/libcangjie-runtime.dll')),false);

  const lin=sdkPlatform('linux-x64'),linSdk=path.join(dir,'lin-sdk');
  put(path.join(linSdk,'runtime/lib',lin.tuple,'libcangjie-runtime.so'),'rt-so');
  put(path.join(linSdk,'runtime/lib',lin.tuple,'pcre2/libpcre2-8.so.0'),'pcre2-so');
  put(path.join(linSdk,'third_party/llvm/lib/libLLVM-15.so'),'llvm-so');
  const lintLib=path.join(dir,'install/cjlint/lib');
  put(path.join(lintLib,'libcangjie-runtime.so'),'dup');
  put(path.join(lintLib,'pcre2/libpcre2-8.so.0'),'dup-pcre2');
  put(path.join(lintLib,'libLLVM-15.so'),'dup');
  put(path.join(lintLib,'liblint-private.so'),'priv');
  installToolLibraries(lintLib,linSdk,lin);
  assert.equal(fs.existsSync(path.join(linSdk,'tools/lib/liblint-private.so')),true);
  assert.equal(fs.existsSync(path.join(linSdk,'tools/lib/libcangjie-runtime.so')),false);
  assert.equal(fs.existsSync(path.join(linSdk,'tools/lib/libLLVM-15.so')),false);
  assert.equal(fs.existsSync(path.join(linSdk,'tools/lib/pcre2')),false,'nested SDK pcre2 subdir must not leak into tools/lib');
});

// Verbatim cjcj-tools@12f7377e packages/hle/src/main.cj:215-243.
const HLE_MAIN_PINNED = `// Resolve installed defaults from the executable, never the caller's cwd.
// Explicit -b/-j/-r retain std.argopt's original value and precedence.
func installedHlePath(relative: String): String {
    return canonicalize(Path(getCommand())).parent.parent.join(relative).toString()
}

func parseCommandLine(pa: ParsedArguments): Unit {
    let currentPath = getHomeDirectory().toString()

    cla.arkpath = (pa.options.get("i") ?? "") //  输入的 d.ts 或 d.ets 文件路径
    cla.outDir = (pa.options.get("o") ?? currentPath) //   输出的Cangjie文件目录
    if (!cla.outDir.endsWith("/")) {
        cla.outDir += "/"
    }
    cla.jsASTPath = (pa.options.get("j") ?? installedHlePath("share/hle/dtsparser/analysis.js")) //  ArkTS文件分析器路径
    cla.bindingsPath = (pa.options.get("b") ?? installedHlePath("share/hle/dtsparser/node_modules/.bin/" + if (OS == OS_WINDOWS) { "cjbind.exe" } else { "cjbind" }))
    cla.cjModuleName = (pa.options.get("module-name") ?? "")
    cla.is3rd = pa.options.contains("lib")
    cla.autoDect = pa.options.contains("no-detect-include-path")
    cla.bindings2C = pa.options.contains("c")
    cla.clangArgs = (pa.options.get("clang-args") ?? "")

    @When[cjc_version < "0.59.4"]
    let pathName = pa.options.get("r") ?? installedHlePath("share/hle/dtsparser/node_modules/typescript")

    @When[cjc_version >= "0.59.4"]
    let pathName = Path(pa.options.get("r") ?? installedHlePath("share/hle/dtsparser/node_modules/typescript")).normalize().toString()

    cla.tsPath = pathName
`;

test('patchHleDtsparserPaths resolves hle parser defaults from tools/dtsparser', t => {
  for (const eol of ['\n', '\r\n']) {
    const dir = fixture(t);
    const file = path.join(dir, 'packages/hle/src/main.cj');
    assert.equal(patchHleDtsparserPaths(dir), false, 'absent main.cj is not an error');
    put(file, HLE_MAIN_PINNED.replace(/\n/g, eol));
    assert.equal(patchHleDtsparserPaths(dir), true);
    const patched = fs.readFileSync(file, 'utf8');
    assert.equal(patched.match(/installedHlePath\("share\/hle\/dtsparser\//g).length, 1, 'only the legacy fallback remains');
    assert.equal(patched.match(/installedDtsparserPath\("/g).length, 4);
    for (const rel of ['analysis.js', 'node_modules/.bin/', 'node_modules/typescript'])
      assert.ok(patched.includes('installedDtsparserPath("' + rel), rel);
    assert.match(patched, /let official = installedHlePath\("dtsparser\/" \+ relative\)/);
    assert.match(patched, /return if \(!exists\(official\) && exists\(legacy\)\) \{ legacy \} else \{ official \}/);
    if (eol === '\r\n') assert.doesNotMatch(patched, /[^\r]\n/, 'CRLF is preserved');
    assert.equal(patchHleDtsparserPaths(dir), false, 'patch must be idempotent');
    assert.equal(fs.readFileSync(file, 'utf8'), patched);
  }
  const drifted = fixture(t);
  put(path.join(drifted, 'packages/hle/src/main.cj'), HLE_MAIN_PINNED.replaceAll('share/hle/dtsparser/', 'parser/'));
  assert.equal(patchHleDtsparserPaths(drifted), false, 'upstream drift is left untouched');
});
