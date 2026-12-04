import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {patchWindowsStdlibCmake} from '../../build/build-stdlib.mjs';
import {repo} from '../../build/common.mjs';

function fixture(t){
  const dir=fs.mkdtempSync(path.join(os.tmpdir(),'cjcj-win-stdlib-patch-'));
  t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));
  return dir;
}

function put(file,content='fixture'){
  fs.mkdirSync(path.dirname(file),{recursive:true});
  fs.writeFileSync(file,content);
}

const FLATC_ORIG=[
  'set(FLATC_EXECUTABLE ${FLATBUFFERS_TOOLCHAIN_DIR}/bin/flatc)',
  'if(NOT EXISTS ${FLATC_EXECUTABLE})',
  '  message(FATAL_ERROR "missing")',
  'endif()',
  '',
].join('\n');

const FLATC_EXPECTED=[
  'set(FLATC_EXECUTABLE ${FLATBUFFERS_TOOLCHAIN_DIR}/bin/flatc${CMAKE_EXECUTABLE_SUFFIX})',
  'if(NOT EXISTS ${FLATC_EXECUTABLE})',
  '  message(FATAL_ERROR "missing")',
  'endif()',
  '',
].join('\n');

const BOUNDS_ORIG=[
  'if (MINGW)',
  '    set(CMAKE_C_COMPILER x86_64-w64-mingw32-gcc)',
  '    set(CMAKE_CXX_COMPILER x86_64-w64-mingw32-g++)',
  '    set(WARNING_FLAGS "-w")',
  'endif()',
  '',
].join('\n');

const BOUNDS_EXPECTED=[
  'if (MINGW)',
  '    if(NOT CMAKE_C_COMPILER)',
  '        set(CMAKE_C_COMPILER x86_64-w64-mingw32-gcc)',
  '    endif()',
  '    if(NOT CMAKE_CXX_COMPILER)',
  '        set(CMAKE_CXX_COMPILER x86_64-w64-mingw32-g++)',
  '    endif()',
  '    set(WARNING_FLAGS "-w")',
  'endif()',
  '',
].join('\n');

const MINGW_TOOLCHAIN_ORIG=[
  'set(OTHER_FLAGS',
  '    "-fno-omit-frame-pointer -pipe"',
  ')',
  'set(WARNINGS_SETTINGS "-w -Wdate-time -Wno-int-conversion")',
  'set(C_FLAGS "${WARNINGS_SETTINGS} ${C_OTHER_FLAGS} ${OTHER_FLAGS} ${EXTRA_C_FLAGS}")',
  '',
].join('\n');

const CLANG_C99_COMPAT_FLAGS=[
  '-Wno-int-conversion',
  '-Wno-incompatible-pointer-types',
  '-Wno-implicit-function-declaration',
  '-Wno-implicit-int',
  '-Wno-incompatible-function-pointer-types',
  '-Wno-return-type',
];

const MINGW_TOOLCHAIN_EXPECTED=[
  'set(OTHER_FLAGS',
  '    "-fno-omit-frame-pointer -pipe"',
  ')',
  `set(WARNINGS_SETTINGS "-w -Wdate-time ${CLANG_C99_COMPAT_FLAGS.join(' ')}")`,
  'set(C_FLAGS "${WARNINGS_SETTINGS} ${C_OTHER_FLAGS} ${OTHER_FLAGS} ${EXTRA_C_FLAGS}")',
  '',
].join('\n');

const STDFFI_LIBS_ORIG=[
  '        set(runtime_lib cangjie-runtime)',
  '        if(MINGW)',
  '            set(runtime_lib -L${RUNTIME_COMMON_LIB_DIR} -l:libcangjie-runtime.dll.a)',
  '        endif()',
  '        target_link_libraries(${libname} ${runtime_lib})',
  '    endif()',
  '    if(MINGW)',
  '        target_link_libraries(${libname} crypt32)',
  '        target_link_libraries(${libname} ws2_32)',
  '    endif()',
  '    set(tmpdir "lib")',
  '',
].join('\n');

const STDFFI_LIBS_EXPECTED=[
  '        set(runtime_lib cangjie-runtime)',
  '        if(MINGW)',
  '            set(runtime_lib -L${RUNTIME_COMMON_LIB_DIR} -l:libcangjie-runtime.dll.a)',
  '        endif()',
  '        target_link_libraries(${libname} ${runtime_lib})',
  '    endif()',
  '    if(MINGW)',
  '        target_link_libraries(${libname} crypt32)',
  '        target_link_libraries(${libname} ws2_32)',
  '        target_link_libraries(${libname} pthread)',
  '    endif()',
  '    set(tmpdir "lib")',
  '',
].join('\n');

test('patchWindowsStdlibCmake idempotently appends Clang 16-23 C99/C11 compat flags to mingw_x86_64_toolchain.cmake on Windows only',t=>{
  const dir=fixture(t),toolchain=path.join(dir,'cmake/mingw_x86_64_toolchain.cmake');
  put(toolchain,MINGW_TOOLCHAIN_ORIG);

  // Negative controls: non-Windows platforms must not modify mingw_x86_64_toolchain.cmake.
  assert.equal(patchWindowsStdlibCmake(dir,'linux'),false);
  assert.equal(patchWindowsStdlibCmake(dir,'darwin'),false);
  assert.equal(fs.readFileSync(toolchain,'utf8'),MINGW_TOOLCHAIN_ORIG);

  // First Windows call appends all Clang 16-23 C99/C11 default-error compat flags.
  assert.equal(patchWindowsStdlibCmake(dir,'win32'),true);
  const patched=fs.readFileSync(toolchain,'utf8');
  assert.equal(patched,MINGW_TOOLCHAIN_EXPECTED);
  for(const flag of CLANG_C99_COMPAT_FLAGS)assert.ok(patched.includes(flag),`missing ${flag}`);

  // Second Windows call is idempotent (no-op, returns false, no duplicate flags).
  assert.equal(patchWindowsStdlibCmake(dir,'win32'),false);
  assert.equal(fs.readFileSync(toolchain,'utf8'),MINGW_TOOLCHAIN_EXPECTED);

  // CRLF line endings (common on Windows git checkouts) are preserved byte-for-byte.
  const crlfDir=fixture(t),crlfToolchain=path.join(crlfDir,'cmake/mingw_x86_64_toolchain.cmake');
  put(crlfToolchain,MINGW_TOOLCHAIN_ORIG.replaceAll('\n','\r\n'));
  assert.equal(patchWindowsStdlibCmake(crlfDir,'win32'),true);
  assert.equal(fs.readFileSync(crlfToolchain,'utf8'),MINGW_TOOLCHAIN_EXPECTED.replaceAll('\n','\r\n'));
  assert.equal(patchWindowsStdlibCmake(crlfDir,'win32'),false);

  // Commented-out lines and missing files are safe no-ops.
  const commentDir=fixture(t),commentFile=path.join(commentDir,'cmake/mingw_x86_64_toolchain.cmake');
  const commented='# set(WARNINGS_SETTINGS "-w -Wdate-time -Wno-int-conversion")\n';
  put(commentFile,commented);
  assert.equal(patchWindowsStdlibCmake(commentDir,'win32'),false);
  assert.equal(fs.readFileSync(commentFile,'utf8'),commented);
  assert.equal(patchWindowsStdlibCmake(path.join(dir,'nonexistent'),'win32'),false);
});

test('patchWindowsStdlibCmake idempotently links pthread for stdFFI in libs/CMakeLists.txt on Windows only',t=>{
  const dir=fixture(t),libsCmake=path.join(dir,'libs/CMakeLists.txt');
  put(libsCmake,STDFFI_LIBS_ORIG);

  // Negative controls: non-Windows platforms must not modify libs/CMakeLists.txt.
  assert.equal(patchWindowsStdlibCmake(dir,'linux'),false);
  assert.equal(patchWindowsStdlibCmake(dir,'darwin'),false);
  assert.equal(fs.readFileSync(libsCmake,'utf8'),STDFFI_LIBS_ORIG);

  // First Windows call inserts pthread right after ws2_32 inside the stdFFI if(MINGW) block.
  assert.equal(patchWindowsStdlibCmake(dir,'win32'),true);
  assert.equal(fs.readFileSync(libsCmake,'utf8'),STDFFI_LIBS_EXPECTED);

  // Second Windows call is idempotent (no-op, returns false, no duplicate pthread line).
  assert.equal(patchWindowsStdlibCmake(dir,'win32'),false);
  assert.equal(fs.readFileSync(libsCmake,'utf8'),STDFFI_LIBS_EXPECTED);

  // Pre-existing pthread entry anywhere inside if(MINGW) is a no-op.
  const preDir=fixture(t),preFile=path.join(preDir,'libs/CMakeLists.txt');
  const preContent=[
    '    if(MINGW)',
    '        target_link_libraries(${libname} pthread)',
    '        target_link_libraries(${libname} crypt32)',
    '        target_link_libraries(${libname} ws2_32)',
    '    endif()',
    '',
  ].join('\n');
  put(preFile,preContent);
  assert.equal(patchWindowsStdlibCmake(preDir,'win32'),false);
  assert.equal(fs.readFileSync(preFile,'utf8'),preContent);

  // CRLF line endings and tab indentation are preserved byte-for-byte.
  const crlfDir=fixture(t),crlfFile=path.join(crlfDir,'libs/CMakeLists.txt');
  put(crlfFile,STDFFI_LIBS_ORIG.replaceAll('\n','\r\n'));
  assert.equal(patchWindowsStdlibCmake(crlfDir,'win32'),true);
  assert.equal(fs.readFileSync(crlfFile,'utf8'),STDFFI_LIBS_EXPECTED.replaceAll('\n','\r\n'));
  assert.equal(patchWindowsStdlibCmake(crlfDir,'win32'),false);

  const tabDir=fixture(t),tabFile=path.join(tabDir,'libs/CMakeLists.txt');
  const tabOrig='if(MINGW)\n\ttarget_link_libraries(${libname} crypt32)\n\ttarget_link_libraries(${libname} ws2_32)\nendif()\n';
  const tabExpected='if(MINGW)\n\ttarget_link_libraries(${libname} crypt32)\n\ttarget_link_libraries(${libname} ws2_32)\n\ttarget_link_libraries(${libname} pthread)\nendif()\n';
  put(tabFile,tabOrig);
  assert.equal(patchWindowsStdlibCmake(tabDir,'win32'),true);
  assert.equal(fs.readFileSync(tabFile,'utf8'),tabExpected);
  assert.equal(patchWindowsStdlibCmake(tabDir,'win32'),false);

  // Negative controls: ws2_32 outside if(MINGW), commented-out ws2_32, or missing file are no-ops.
  const outsideDir=fixture(t),outsideFile=path.join(outsideDir,'libs/CMakeLists.txt');
  const outsideContent='if(UNIX)\n    target_link_libraries(${libname} ws2_32)\nendif()\n';
  put(outsideFile,outsideContent);
  assert.equal(patchWindowsStdlibCmake(outsideDir,'win32'),false);
  assert.equal(fs.readFileSync(outsideFile,'utf8'),outsideContent);

  const commentDir=fixture(t),commentFile=path.join(commentDir,'libs/CMakeLists.txt');
  const commentContent='if(MINGW)\n    # target_link_libraries(${libname} ws2_32)\nendif()\n';
  put(commentFile,commentContent);
  assert.equal(patchWindowsStdlibCmake(commentDir,'win32'),false);
  assert.equal(fs.readFileSync(commentFile,'utf8'),commentContent);

  assert.equal(patchWindowsStdlibCmake(path.join(dir,'nonexistent'),'win32'),false);
});

test('patchWindowsStdlibCmake patches flatc, BoundsCheck.cmake, mingw_x86_64_toolchain.cmake, and libs/CMakeLists.txt without short-circuiting',t=>{
  // All four files unpatched -> single call patches all four.
  const allDir=fixture(t);
  const astFile=path.join(allDir,'libs/std/ast/native/CMakeLists.txt');
  const boundsFile=path.join(allDir,'cmake/modules/BoundsCheck.cmake');
  const toolchainFile=path.join(allDir,'cmake/mingw_x86_64_toolchain.cmake');
  const libsFile=path.join(allDir,'libs/CMakeLists.txt');
  put(astFile,FLATC_ORIG);
  put(boundsFile,BOUNDS_ORIG);
  put(toolchainFile,MINGW_TOOLCHAIN_ORIG);
  put(libsFile,STDFFI_LIBS_ORIG);

  assert.equal(patchWindowsStdlibCmake(allDir,'win32'),true);
  assert.equal(fs.readFileSync(astFile,'utf8'),FLATC_EXPECTED);
  assert.equal(fs.readFileSync(boundsFile,'utf8'),BOUNDS_EXPECTED);
  assert.equal(fs.readFileSync(toolchainFile,'utf8'),MINGW_TOOLCHAIN_EXPECTED);
  assert.equal(fs.readFileSync(libsFile,'utf8'),STDFFI_LIBS_EXPECTED);
  assert.equal(patchWindowsStdlibCmake(allDir,'win32'),false);

  // Partial state: flatc, BoundsCheck, and libs/CMakeLists.txt already patched, only mingw_x86_64_toolchain.cmake needs patching.
  const partialDir=fixture(t);
  const partialAst=path.join(partialDir,'libs/std/ast/native/CMakeLists.txt');
  const partialBounds=path.join(partialDir,'cmake/modules/BoundsCheck.cmake');
  const partialToolchain=path.join(partialDir,'cmake/mingw_x86_64_toolchain.cmake');
  const partialLibs=path.join(partialDir,'libs/CMakeLists.txt');
  put(partialAst,FLATC_EXPECTED);
  put(partialBounds,BOUNDS_EXPECTED);
  put(partialToolchain,MINGW_TOOLCHAIN_ORIG);
  put(partialLibs,STDFFI_LIBS_EXPECTED);

  assert.equal(patchWindowsStdlibCmake(partialDir,'win32'),true);
  assert.equal(fs.readFileSync(partialAst,'utf8'),FLATC_EXPECTED);
  assert.equal(fs.readFileSync(partialBounds,'utf8'),BOUNDS_EXPECTED);
  assert.equal(fs.readFileSync(partialToolchain,'utf8'),MINGW_TOOLCHAIN_EXPECTED);
  assert.equal(fs.readFileSync(partialLibs,'utf8'),STDFFI_LIBS_EXPECTED);
  assert.equal(patchWindowsStdlibCmake(partialDir,'win32'),false);

  // Partial state: first three already patched, only libs/CMakeLists.txt needs patching.
  const partialLibsDir=fixture(t);
  const plAst=path.join(partialLibsDir,'libs/std/ast/native/CMakeLists.txt');
  const plBounds=path.join(partialLibsDir,'cmake/modules/BoundsCheck.cmake');
  const plToolchain=path.join(partialLibsDir,'cmake/mingw_x86_64_toolchain.cmake');
  const plLibs=path.join(partialLibsDir,'libs/CMakeLists.txt');
  put(plAst,FLATC_EXPECTED);
  put(plBounds,BOUNDS_EXPECTED);
  put(plToolchain,MINGW_TOOLCHAIN_EXPECTED);
  put(plLibs,STDFFI_LIBS_ORIG);

  assert.equal(patchWindowsStdlibCmake(partialLibsDir,'win32'),true);
  assert.equal(fs.readFileSync(plAst,'utf8'),FLATC_EXPECTED);
  assert.equal(fs.readFileSync(plBounds,'utf8'),BOUNDS_EXPECTED);
  assert.equal(fs.readFileSync(plToolchain,'utf8'),MINGW_TOOLCHAIN_EXPECTED);
  assert.equal(fs.readFileSync(plLibs,'utf8'),STDFFI_LIBS_EXPECTED);
  assert.equal(patchWindowsStdlibCmake(partialLibsDir,'win32'),false);
});

test('build-stdlib CLI patches mingw_x86_64_toolchain.cmake and libs/CMakeLists.txt alongside flatc and BoundsCheck.cmake on Windows',{skip:process.platform!=='linux'},t=>{
  const dir=fixture(t);
  const src=path.join(dir,'src'),sdk=path.join(dir,'stage0'),rt=path.join(dir,'rt'),out=path.join(dir,'out'),inc=path.join(dir,'inc');
  const winTuple='windows_x86_64_cjnative',lib='lib/'+winTuple,run='runtime/'+lib,bounds='libboundscheck.dll';
  put(src+'/bounds/header');
  put(src+'/pcre2/header');
  put(rt+'/'+lib+'/rt.a');
  put(rt+'/'+run+'/'+bounds,'validated R');
  put(src+'/runtime/stdlib/libs/std/ast/native/CMakeLists.txt',FLATC_ORIG);
  put(src+'/runtime/stdlib/cmake/modules/BoundsCheck.cmake',BOUNDS_ORIG);
  put(src+'/runtime/stdlib/cmake/mingw_x86_64_toolchain.cmake',MINGW_TOOLCHAIN_ORIG);
  put(src+'/runtime/stdlib/libs/CMakeLists.txt',STDFFI_LIBS_ORIG);
  put(inc+'/cangjie/CHIR/IR/AttributeInfo.h','namespace Cangjie::CHIR { class AttributeInfo {}; }');
  for(const rel of [lib+'/libcangjie-ast-support.a','schema/StdAstFormat.fbs','include/flatbuffers/StdAstFormat_generated.h',
    'third_party/flatbuffers/bin/flatc.exe'])put(sdk+'/'+rel,'native');
  const outputs=['modules/'+winTuple+'/std/std.core.cjo','modules/'+winTuple+'/std/std.ast.cjo',lib+'/libcangjie-std-core.a',
    run+'/libcangjie-std-core.dll','lib/libstdFFI.dll',lib+'/'+bounds,run+'/'+bounds,lib+'/libcangjie-ast-support.a',
    'third_party/flatbuffers/modules/current'];
  put(src+'/runtime/stdlib/build.py',`import json, pathlib, sys
ast_cmake = pathlib.Path('libs/std/ast/native/CMakeLists.txt').read_text()
bounds_cmake = pathlib.Path('cmake/modules/BoundsCheck.cmake').read_text()
mingw_cmake = pathlib.Path('cmake/mingw_x86_64_toolchain.cmake').read_text()
libs_cmake = pathlib.Path('libs/CMakeLists.txt').read_text()
with open('calls.jsonl', 'a') as f:
    print(json.dumps({'argv': sys.argv[1:], 'ast_cmake': ast_cmake, 'bounds_cmake': bounds_cmake, 'mingw_cmake': mingw_cmake, 'libs_cmake': libs_cmake}), file=f)
if sys.argv[1] == 'install':
    for rel in ${JSON.stringify(outputs)}:
        dest = pathlib.Path(sys.argv[-1]) / rel
        dest.parent.mkdir(exist_ok=True, parents=True)
        dest.write_text('std')
`);
  const env={...process.env,CANGJIE_HOME:'',CJCJ_HEAP_SIZE:'4096MB'};
  const child=spawnSync(process.execPath,[
    path.join(repo,'build/build-stdlib.mjs'),
    '--stage','stage3-std','--platform','windows-x64',
    '--sources',src,'--runtime',rt,'--sdk',sdk,'--include',inc,'--out',out,'--jobs','1',
  ],{cwd:dir,env,encoding:'utf8'});
  assert.ifError(child.error);
  assert.equal(child.status,0,child.stderr);
  const calls=fs.readFileSync(src+'/runtime/stdlib/calls.jsonl','utf8').trim().split('\n').map(JSON.parse);
  const buildCall=calls.find(c=>c.argv[0]==='build');
  assert.ok(buildCall,'expected build invocation');
  assert.equal(buildCall.ast_cmake,FLATC_EXPECTED);
  assert.equal(buildCall.bounds_cmake,BOUNDS_EXPECTED);
  assert.equal(buildCall.mingw_cmake,MINGW_TOOLCHAIN_EXPECTED);
  assert.equal(buildCall.libs_cmake,STDFFI_LIBS_EXPECTED);
});
