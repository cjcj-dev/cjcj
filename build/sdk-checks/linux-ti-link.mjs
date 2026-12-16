// Run after configuring stdx with the SDK under test. Pass the Ninja build directory.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const build = resolve(process.argv[2]);
const tuple = `linux_${process.arch === 'arm64' ? 'aarch64' : 'x86_64'}_cjnative`;
const cjc = join(process.env.CANGJIE_HOME, 'bin/cjc');
const symbols = (file, dynamic = false) => execFileSync('readelf', ['-W', dynamic ? '--dyn-syms' : '-s', file],
  { encoding: 'utf8', maxBuffer: 16 << 20 }).split('\n');
for (const pkg of ['encoding.base64', 'crypto.keys', 'net.tls']) {
  const target = `lib/${tuple}/libstdx.${pkg}.so`;
  console.log('Linking', target);
  execFileSync('ninja', ['-C', build, '-j', '4', target], { stdio: 'inherit' });
  const table = symbols(join(build, 'modules', tuple, 'stdx', `${pkg}.o`));
  if (pkg === 'crypto.keys') {
    const exports = symbols(join(build, target), true);
    for (const [name, count] of [['Curve', 8], ['PadOption', 3]]) {
      for (let i = 0; i < count; i++) {
        const symbol = `stdx.crypto.keys:${name}:${i}.ti`;
        assert(exports.some(line => line.endsWith(` ${symbol}`) && /GLOBAL\s+DEFAULT\s+\d+/.test(line)), symbol);
      }
    }
  } else {
    const symbol = pkg === 'net.tls' ? 'std.collection.concurrent:FindKey:0<stdx.net.tls:SessionHolder>.ti' : 'RawArray<UInt8>.ti';
    assert(table.some(line => line.endsWith(` ${symbol}`) && /WEAK\s+HIDDEN\s+\d+/.test(line)), symbol);
  }
}

const cwd = mkdtempSync(join(tmpdir(), 'ti-link-'));
const compile = (...args) => execFileSync(cjc, args, { cwd, stdio: 'inherit' });
try {
  for (const name of ['left', 'right']) {
    writeFileSync(join(cwd, `${name}.cj`), `package ${name}
public func ${name}Bytes(): Array<UInt8> { Array<UInt8>(3, repeat: 0) }
public func ${name}Words(): Array<Int64> { Array<Int64>(3, repeat: 0) }
`);
    // RawArray is private to std.core. Reference the emitted storage TI inside each DSO.
    const accessors = ['UInt8', 'Int64'].map(type => {
      const symbol = `"RawArray<${type}>.ti"`;
      const load = process.arch === 'arm64'
        ? `adrp x0, ${symbol}\nadd x0, x0, :lo12:${symbol}`
        : `lea ${symbol}(%rip), %rax`;
      return `.globl ${name}${type}\n${name}${type}:\n${load}\nret`;
    });
    execFileSync('clang', ['-x', 'assembler', '-c', '-', '-o', `${name}.o`], { cwd,
      input: `.text\n${accessors.join('\n')}\n.section .note.GNU-stack,"",%progbits\n` });
    const so = `lib${name}.so`;
    compile(`${name}.cj`, '--output-type=dylib', '--apc=1', `--link-options=${cwd}/${name}.o`, '-o', so);
    const table = symbols(join(cwd, so));
    for (const type of ['UInt8', 'Int64']) {
      assert(table.some(line => line.endsWith(` RawArray<${type}>.ti`) && /LOCAL\s+\w+\s+\d+/.test(line)), `${so} ${type}`);
    }
  }
  writeFileSync(join(cwd, 'main.cj'), `foreign {
    func leftUInt8(): CPointer<Unit>
    func leftInt64(): CPointer<Unit>
    func rightUInt8(): CPointer<Unit>
    func rightInt64(): CPointer<Unit>
    func CJ_MCC_IsSubType(a: CPointer<Unit>, b: CPointer<Unit>): Bool
}
main(): Int64 {
    unsafe {
        let a = leftUInt8()
        let b = rightUInt8()
        let c = leftInt64()
        let d = rightInt64()
        if (a.toUIntNative() == b.toUIntNative() || c.toUIntNative() == d.toUIntNative()) { return 5 }
        if (!CJ_MCC_IsSubType(a, b)) { return 1 }
        if (!CJ_MCC_IsSubType(d, c)) { return 2 }
        if (CJ_MCC_IsSubType(a, d)) { return 3 }
        if (CJ_MCC_IsSubType(d, a)) { return 4 }
    }
    return 0
}
`);
  compile('main.cj', '-L.', '-lleft', '-lright', '-o', 'identity');
  execFileSync('./identity', [], { cwd, stdio: 'inherit', env: { ...process.env,
    LD_LIBRARY_PATH: `${cwd}:${process.env.LD_LIBRARY_PATH || ''}` } });
  console.log('RawArray identity passed across left and right DSOs');
} finally {
  rmSync(cwd, { recursive: true, force: true });
}
