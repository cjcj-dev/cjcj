import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { resolveLinuxLlvmCompilers } from '../../build/lib/environment.mjs';
import { sdkPlatform } from '../../build/lib/platforms.mjs';
import {
  X64_FLOAT16_BUILTIN_SYMBOLS,
  assertX64BuiltinsFloat16Abi,
  assertX64SharedLibFloat16Abi,
  parseDynamicFloat16Symbols,
  verifyX64BuiltinsFloat16Abi,
  verifyX64SdkFloat16Abi,
  verifyX64SharedLibsFloat16Abi,
} from '../../build/lib/sdk-install.mjs';

const linuxX64 = sdkPlatform('linux-x64');
const linuxArm64 = sdkPlatform('linux-aarch64');
const windowsX64 = sdkPlatform('windows-x64');
const darwinArm64 = sdkPlatform('darwin-arm64');

const SSE2_DISASSEMBLY = [
  '0000000000000000 <__extendhfsf2>:',
  '       0: 66 0f c5 c0 00                pextrw $0x0, %xmm0, %eax',
  '      75: 66 0f 6e c6                   movd   %esi, %xmm0',
  '      79: c3                            retq',
  '',
  '0000000000000000 <__extendhfdf2>:',
  '       0: 66 0f c5 c0 00                pextrw $0x0, %xmm0, %eax',
  '      84: 66 48 0f 6e c2                movq   %rdx, %xmm0',
  '      89: c3                            retq',
  '',
  '0000000000000000 <__truncdfhf2>:',
  '       a: 66 48 0f 7e c2                movq   %xmm0, %rdx',
  '      bc: 66 0f c4 c0 00                pinsrw $0x0, %eax, %xmm0',
  '      c1: c3                            retq',
  '',
  '0000000000000000 <__truncsfhf2>:',
  '       0: 66 0f 7e c2                   movd   %xmm0, %edx',
  '      9c: 66 0f c4 c0 00                pinsrw $0x0, %eax, %xmm0',
  '      a1: c3                            retq',
].join('\n');

const INTEGER_ABI_BLOCKS = {
  __extendhfsf2: [
    '0000000000000000 <__extendhfsf2>:',
    '       0: 89 f9                         movl   %edi, %ecx',
    '      70: 66 0f 6e c2                   movd   %edx, %xmm0',
    '      74: c3                            retq',
  ].join('\n'),
  __extendhfdf2: [
    '0000000000000000 <__extendhfdf2>:',
    '       0: 89 f8                         movl   %edi, %eax',
    '      7f: 66 48 0f 6e c0                movq   %rax, %xmm0',
    '      84: c3                            retq',
  ].join('\n'),
  __truncsfhf2: [
    '0000000000000000 <__truncsfhf2>:',
    '       0: 66 0f 7e c2                   movd   %xmm0, %edx',
    '      9d: 09 c8                         orl    %ecx, %eax',
    '      9f: c3                            retq',
  ].join('\n'),
  __truncdfhf2: [
    '0000000000000000 <__truncdfhf2>:',
    '       a: 66 48 0f 7e c2                movq   %xmm0, %rdx',
    '      be: 09 c8                         orl    %ecx, %eax',
    '      c0: c3                            retq',
  ].join('\n'),
};

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'x64-f16-abi-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

test('resolveLinuxLlvmCompilers selects plain clang when it supports _Float16', () => {
  const calls = [];
  const resolved = resolveLinuxLlvmCompilers(linuxX64, {}, {
    spawnSync: (cmd, args) => {
      calls.push([cmd, args[0]]);
      if (cmd === 'clang' || cmd === 'clang++') return { status: 0, stdout: '', stderr: '' };
      return { status: 1, stdout: '', stderr: '' };
    },
  });
  assert.deepEqual(resolved, { cc: 'clang', cxx: 'clang++' });
  assert.deepEqual(calls, [['clang', '-x'], ['clang++', '--version']]);
});

test('resolveLinuxLlvmCompilers falls back to clang-15 when Ubuntu 22.04 clang-14 rejects _Float16', () => {
  const calls = [];
  const resolved = resolveLinuxLlvmCompilers(linuxX64, {}, {
    spawnSync: (cmd, args) => {
      calls.push([cmd, args[0]]);
      if (cmd === 'clang') {
        return { status: 1, stdout: '', stderr: 'error: _Float16 is not supported on this target' };
      }
      if (cmd === 'clang-15' || cmd === 'clang++-15') return { status: 0, stdout: '', stderr: '' };
      return { status: 1, stdout: '', stderr: 'not found' };
    },
  });
  assert.deepEqual(resolved, { cc: 'clang-15', cxx: 'clang++-15' });
  assert.ok(calls.some(([cmd]) => cmd === 'clang'));
  assert.ok(calls.some(([cmd]) => cmd === 'clang-15'));
  assert.ok(calls.some(([cmd]) => cmd === 'clang++-15'));
});

test('resolveLinuxLlvmCompilers skips a C compiler whose matching clang++ is missing', () => {
  const resolved = resolveLinuxLlvmCompilers(linuxX64, {}, {
    spawnSync: (cmd) => {
      if (cmd === 'clang-18') return { status: 0, stdout: '', stderr: '' };
      if (cmd === 'clang++-18') return { status: 1, stdout: '', stderr: 'ENOENT' };
      if (cmd === 'clang-15' || cmd === 'clang++-15') return { status: 0, stdout: '', stderr: '' };
      return { status: 1, stdout: '', stderr: '' };
    },
  });
  assert.deepEqual(resolved, { cc: 'clang-15', cxx: 'clang++-15' });
});

test('resolveLinuxLlvmCompilers fails closed when no Clang supports _Float16', () => {
  assert.throws(
    () =>
      resolveLinuxLlvmCompilers(linuxX64, {}, {
        spawnSync: () => ({ status: 1, stdout: '', stderr: '_Float16 is not supported' }),
      }),
    /Linux x64 LLVM\/compiler-rt build requires Clang with _Float16 support/,
  );
});

test('assertX64BuiltinsFloat16Abi accepts SSE2 xmm0 disassembly in llvm-objdump and GNU objdump syntax', () => {
  assert.deepEqual(
    assertX64BuiltinsFloat16Abi('/sdk/libclang_rt-builtins.a', SSE2_DISASSEMBLY),
    [...X64_FLOAT16_BUILTIN_SYMBOLS],
  );
  // GNU objdump omits spaces after commas (e.g. `pextrw $0x0,%xmm0,%eax`).
  const gnuSyntax = SSE2_DISASSEMBLY.replaceAll(', ', ',');
  assert.deepEqual(
    assertX64BuiltinsFloat16Abi('/sdk/libclang_rt-builtins.a', gnuSyntax),
    [...X64_FLOAT16_BUILTIN_SYMBOLS],
  );
});

for (const symbol of X64_FLOAT16_BUILTIN_SYMBOLS) {
  test(`assertX64BuiltinsFloat16Abi rejects integer-register ABI for ${symbol} individually`, () => {
    const mutated = SSE2_DISASSEMBLY.replace(
      new RegExp(`0000000000000000 <${symbol}>:[\\s\\S]*?retq`),
      INTEGER_ABI_BLOCKS[symbol],
    );
    assert.notEqual(mutated, SSE2_DISASSEMBLY);
    const expected = symbol.startsWith('__extend')
      ? new RegExp(`${symbol} does not read %xmm0`)
      : new RegExp(`${symbol} does not write %xmm0`);
    assert.throws(() => assertX64BuiltinsFloat16Abi('/sdk/libclang_rt-builtins.a', mutated), expected);
  });

  test(`assertX64BuiltinsFloat16Abi rejects missing disassembly for ${symbol}`, () => {
    const mutated = SSE2_DISASSEMBLY.replace(
      new RegExp(`0000000000000000 <${symbol}>:[\\s\\S]*?retq`),
      '',
    );
    assert.throws(
      () => assertX64BuiltinsFloat16Abi('/sdk/libclang_rt-builtins.a', mutated),
      new RegExp(`missing disassembly for ${symbol}`),
    );
  });
}

test('verifyX64BuiltinsFloat16Abi checks x64 Linux/Windows archives and skips arm64/Darwin', (t) => {
  const sdk = fixture(t);
  for (const platform of [linuxX64, windowsX64]) {
    const archive = path.join(sdk, 'lib', platform.tuple, 'libclang_rt-builtins.a');
    fs.mkdirSync(path.dirname(archive), { recursive: true });
    fs.writeFileSync(archive, '');
    const seen = [];
    const checked = verifyX64BuiltinsFloat16Abi(sdk, platform, {
      objdump: '/tools/llvm-objdump',
      objdumpCapture: (cmd, args, opts) => {
        seen.push({ cmd, args, lcAll: opts.env.LC_ALL });
        return SSE2_DISASSEMBLY;
      },
    });
    assert.deepEqual(checked, [...X64_FLOAT16_BUILTIN_SYMBOLS]);
    assert.deepEqual(seen, [
      {
        cmd: '/tools/llvm-objdump',
        args: ['-d', archive],
        lcAll: 'C',
      },
    ]);
  }
  for (const platform of [linuxArm64, darwinArm64]) {
    assert.deepEqual(
      verifyX64BuiltinsFloat16Abi(sdk, platform, {
        objdumpCapture: () => assert.fail('must not invoke objdump on ' + platform.key),
      }),
      [],
    );
  }
});

const hasLinuxX64ClangAndObjdump =
  process.platform === 'linux' &&
  process.arch === 'x64' &&
  spawnSync('ar', ['--version']).status === 0 &&
  spawnSync('objdump', ['--version']).status === 0;

test(
  'verifyX64BuiltinsFloat16Abi agrees with real Clang and objdump on real x86-64 archives (red-green)',
  { skip: !hasLinuxX64ClangAndObjdump },
  (t) => {
    const { cc } = resolveLinuxLlvmCompilers(linuxX64);
    const work = fixture(t);
    const sdk = path.join(work, 'sdk');
    const archive = path.join(sdk, 'lib', linuxX64.tuple, 'libclang_rt-builtins.a');
    fs.mkdirSync(path.dirname(archive), { recursive: true });

    const source = `
#include <stdint.h>
#ifdef USE_FLOAT16
typedef _Float16 half_t;
#else
typedef uint16_t half_t;
#endif
static uint16_t to_bits(half_t h) { union { half_t f; uint16_t i; } u = { .f = h }; return u.i; }
static half_t from_bits(uint16_t i) { union { half_t f; uint16_t i; } u = { .i = i }; return u.f; }
float __extendhfsf2(half_t a) { uint32_t b = (uint32_t)to_bits(a) << 13; union { uint32_t i; float f; } u = { .i = b }; return u.f; }
double __extendhfdf2(half_t a) { return (double)__extendhfsf2(a); }
half_t __truncsfhf2(float a) { union { float f; uint32_t i; } u = { .f = a }; return from_bits((uint16_t)(u.i >> 13)); }
half_t __truncdfhf2(double a) { return __truncsfhf2((float)a); }
`;
    const srcPath = path.join(work, 'f16.c');
    const objPath = path.join(work, 'f16.o');
    fs.writeFileSync(srcPath, source);

    const buildArchive = (extraFlags) => {
      fs.rmSync(archive, { force: true });
      const ccRes = spawnSync(cc, ['-O2', '-c', ...extraFlags, srcPath, '-o', objPath], { encoding: 'utf8' });
      assert.equal(ccRes.status, 0, ccRes.stderr);
      const arRes = spawnSync('ar', ['rcs', archive, objPath], { encoding: 'utf8' });
      assert.equal(arRes.status, 0, arRes.stderr);
    };

    // RED: uint16_t fallback (same ABI as Clang 14 without COMPILER_RT_HAS_FLOAT16) fails closed.
    buildArchive([]);
    assert.throws(
      () => verifyX64BuiltinsFloat16Abi(sdk, linuxX64, { objdump: 'objdump' }),
      /__extendhfsf2 does not read %xmm0/,
    );

    // GREEN: _Float16 SSE2 ABI (COMPILER_RT_HAS_FLOAT16) passes.
    buildArchive(['-DUSE_FLOAT16']);
    assert.deepEqual(
      verifyX64BuiltinsFloat16Abi(sdk, linuxX64, { objdump: 'objdump' }),
      [...X64_FLOAT16_BUILTIN_SYMBOLS],
    );
  },
);

test('parseDynamicFloat16Symbols extracts defined T/W Float16 helpers and ignores undefined/unrelated symbols', () => {
  const nmOutput = [
    '                 U __extendhfsf2@GCC_12.0.0',
    '000000000011b850 T __extendhfsf2@@Base',
    '0000000000042400 T __truncdfhf2',
    '0000000000042570 W __truncsfhf2@Base',
    '00000000000426a0 T __gnu_f2h_ieee',
    '0000000000001000 t __extendhfdf2',
  ].join('\n');
  assert.deepEqual(parseDynamicFloat16Symbols(nmOutput), [
    '__extendhfsf2',
    '__truncsfhf2',
    '__truncdfhf2',
  ]);
});

test('assertX64SharedLibFloat16Abi parses GNU @@Base headers and checks partial symbol subsets', () => {
  const gnuCoreSo = [
    '/sdk/libcangjie-std-core.so:     file format elf64-x86-64',
    'Disassembly of section .text:',
    '000000000011b850 <__extendhfsf2@@Base>:',
    '  11b850: 66 0f c5 c0 00        pextrw $0x0,%xmm0,%eax',
    '  11b8c0: 66 0f 6e c2           movd   %edx,%xmm0',
    '  11b8c4: c3                    ret',
  ].join('\n');
  assert.deepEqual(assertX64SharedLibFloat16Abi('/sdk/libcangjie-std-core.so', gnuCoreSo, ['__extendhfsf2']), [
    '__extendhfsf2',
  ]);

  const brokenCoreSo = [
    '000000000011b850 <__extendhfsf2@@Base>:',
    '  11b850: 89 f9                 mov    %edi,%ecx',
    '  11b8c0: 66 0f 6e c2           movd   %edx,%xmm0',
    '  11b8c4: c3                    ret',
  ].join('\n');
  assert.throws(
    () => assertX64SharedLibFloat16Abi('/sdk/libcangjie-std-core.so', brokenCoreSo, ['__extendhfsf2']),
    /libcangjie-std-core\.so: __extendhfsf2 does not read %xmm0/,
  );

  const brokenMathSo = [
    '0000000000042400 <__truncdfhf2@@Base>:',
    '   4240a: 66 48 0f 7e c2        movq   %xmm0,%rdx',
    '   424be: 09 c8                 or     %ecx,%eax',
    '   424c0: c3                    ret',
  ].join('\n');
  assert.throws(
    () => assertX64SharedLibFloat16Abi('/sdk/libcangjie-std-math.so', brokenMathSo, ['__truncdfhf2']),
    /libcangjie-std-math\.so: __truncdfhf2 does not write %xmm0/,
  );
});

const hasLinuxX64SharedLibTools =
  hasLinuxX64ClangAndObjdump &&
  spawnSync('nm', ['--version']).status === 0;

test(
  'verifyX64SdkFloat16Abi agrees with real Clang, nm, and objdump on real x86-64 archives + shared libraries (red-green)',
  { skip: !hasLinuxX64SharedLibTools },
  (t) => {
    const { cc } = resolveLinuxLlvmCompilers(linuxX64);
    const work = fixture(t);
    const sdk = path.join(work, 'sdk');
    const archive = path.join(sdk, 'lib', linuxX64.tuple, 'libclang_rt-builtins.a');
    const rtDir = path.join(sdk, 'runtime/lib', linuxX64.tuple);
    const coreSo = path.join(rtDir, 'libcangjie-std-core.so');
    const mathSo = path.join(rtDir, 'libcangjie-std-math.so');
    const emptySo = path.join(rtDir, 'libcangjie-runtime.so');
    fs.mkdirSync(path.dirname(archive), { recursive: true });
    fs.mkdirSync(rtDir, { recursive: true });

    const allSrc = path.join(work, 'all.c');
    const coreSrc = path.join(work, 'core.c');
    const mathSrc = path.join(work, 'math.c');
    const emptySrc = path.join(work, 'empty.c');
    const helperBody = `
#include <stdint.h>
#ifdef USE_FLOAT16
typedef _Float16 half_t;
#else
typedef uint16_t half_t;
#endif
static uint16_t to_bits(half_t h) { union { half_t f; uint16_t i; } u = { .f = h }; return u.i; }
static half_t from_bits(uint16_t i) { union { half_t f; uint16_t i; } u = { .i = i }; return u.f; }
`;
    fs.writeFileSync(
      allSrc,
      helperBody +
        `float __extendhfsf2(half_t a) { uint32_t b = (uint32_t)to_bits(a) << 13; union { uint32_t i; float f; } u = { .i = b }; return u.f; }
double __extendhfdf2(half_t a) { return (double)__extendhfsf2(a); }
half_t __truncsfhf2(float a) { union { float f; uint32_t i; } u = { .f = a }; return from_bits((uint16_t)(u.i >> 13)); }
half_t __truncdfhf2(double a) { return __truncsfhf2((float)a); }
`,
    );
    fs.writeFileSync(
      coreSrc,
      helperBody +
        `float __extendhfsf2(half_t a) { uint32_t b = (uint32_t)to_bits(a) << 13; union { uint32_t i; float f; } u = { .i = b }; return u.f; }\n`,
    );
    fs.writeFileSync(
      mathSrc,
      helperBody +
        `half_t __truncsfhf2(float a) { union { float f; uint32_t i; } u = { .f = a }; return from_bits((uint16_t)(u.i >> 13)); }
half_t __truncdfhf2(double a) { return __truncsfhf2((float)a); }
`,
    );
    fs.writeFileSync(emptySrc, 'int unrelated_helper(int x) { return x + 1; }\n');

    const runTool = (cmd, args) => {
      const res = spawnSync(cmd, args, { encoding: 'utf8' });
      assert.equal(res.status, 0, `${cmd} ${args.join(' ')}: ${res.stderr}`);
    };
    const objPath = path.join(work, 'all.o');
    runTool(cc, ['-O2', '-c', '-DUSE_FLOAT16', allSrc, '-o', objPath]);
    runTool('ar', ['rcs', archive, objPath]);
    runTool(cc, ['-O2', '-fPIC', '-shared', emptySrc, '-o', emptySo]);
    runTool(cc, ['-O2', '-fPIC', '-shared', '-DUSE_FLOAT16', mathSrc, '-o', mathSo]);

    // RED: fixed archive + stale uint16_t libcangjie-std-core.so fails closed.
    runTool(cc, ['-O2', '-fPIC', '-shared', coreSrc, '-o', coreSo]);
    assert.throws(
      () => verifyX64SdkFloat16Abi(sdk, linuxX64, { nm: 'nm', objdump: 'objdump' }),
      /libcangjie-std-core\.so: __extendhfsf2 does not read %xmm0/,
    );

    // GREEN: fixed archive + SSE2 _Float16 libcangjie-std-core.so + libcangjie-std-math.so passes.
    runTool(cc, ['-O2', '-fPIC', '-shared', '-DUSE_FLOAT16', coreSrc, '-o', coreSo]);
    const verified = verifyX64SdkFloat16Abi(sdk, linuxX64, { nm: 'nm', objdump: 'objdump' });
    assert.deepEqual(verified.archiveSymbols, [...X64_FLOAT16_BUILTIN_SYMBOLS]);
    assert.deepEqual(verified.sharedLibraries, [
      { file: coreSo, symbols: ['__extendhfsf2'] },
      { file: mathSo, symbols: ['__truncsfhf2', '__truncdfhf2'] },
    ]);
  },
);
