import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {patchCjpmReleaseOpt,patchWindowsFrontendCxxLibraries} from '../../build/build-extras.mjs';
import {loadPins,repo} from '../../build/common.mjs';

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
  assert.equal(loadPins().repos.tools.sha,'a281997857edca6c367fdc294454d9e951f5d726');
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

test('build-extras CLI patches packages/cjpm/build/build.mjs before invoking tools/build.mjs for cjpm',t=>{
  if(process.platform!=='linux')return;
  const dir=fixture(t),src=path.join(dir,'src'),sdk=path.join(dir,'sdk'),host=path.join(dir,'host');
  const tools=path.join(src,'tools'),cjpmBuild=path.join(tools,'packages/cjpm/build/build.mjs');
  const log=path.join(dir,'cjpm-snapshot.json'),preload=path.join(dir,'preload.mjs');
  put(path.join(src,'compiler/utils/envsetup/llvm_linux.sh'));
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
  for(const ext of ['sh','bat','ps1'])put(path.join(src,'compiler/utils/envsetup/llvm_windows_x86_64.'+ext));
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
