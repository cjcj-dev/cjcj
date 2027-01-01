import fs from 'node:fs';
import path from 'node:path';
import { elfHeader } from './elf.mjs';

// The runtime repository's CMake install names differ from SDK names on Apple ARM and mobile Linux.
const tuples = {
  'linux-x64': 'linux_x86_64', 'linux-aarch64': 'linux_aarch64',
  'darwin-arm64': 'darwin_arm64', 'darwin-x64': 'darwin_x86_64', 'windows-x64': 'windows_x86_64',
  'ios-aarch64': 'ios_arm64', 'ios-simulator-aarch64': 'ios_simulator_arm64',
};

const abi = ['CJ_MCC_HandleReturnSafepoint', '_CN6rt_obj16rtObjGetObjClassHPu', '_CN7rt_sync18syncLiveFutureInitHm'];
export const peExports = abi.map(name => 'Export {\n  Name: ' + name + '\n}').join('\n');

export function runtimeFixture(dir, key, { omit = '', omitImport = '' } = {}) {
  const sdk = dir + '/sdk';
  for (const rel of ['sdk/bin/cjc', 'sdk/third_party/llvm/bin/llvm-nm', 'sdk/third_party/llvm/bin/llvm-nm.exe', 'src/cjcj-runtime/packages/rt_obj/object_header.cj']) {
    fs.mkdirSync(path.dirname(dir + '/' + rel), { recursive: true });
    fs.writeFileSync(dir + '/' + rel, '', { mode: 0o755 });
  }
  const tuple = (tuples[key] ?? key.replaceAll('-', '_')) + '_cjnative';
  const wasm = key.startsWith('wasm32');
  const suffix = key === 'windows-x64' ? 'dll' : /^(ios|darwin)/.test(key) ? 'dylib' : 'so';
  const files = [
    'runtime/include/Cangjie.h',
    'modules/' + tuple + (wasm ? '/rt_wasm.cjo' : '/rt_obj.cjo'),
    'lib/' + tuple + '/libcangjie-runtime.a',
  ];
  if (!wasm) {
    files.push('runtime/lib/' + tuple + '/libcangjie-runtime.' + suffix);
    if (suffix === 'dll') files.push('runtime/lib/' + tuple + '/libcangjie-runtime.dll.a');
    for (const lib of ['thread', 'aio']) files.push('lib/' + tuple + '/libcangjie-' + lib + '.a');
    files.push('lib/' + tuple + '/cjstart.o');
    if (suffix === 'dll') files.push('lib/' + tuple + '/cjstartdllentry.o');
    else if (suffix === 'so') files.push('lib/' + tuple + '/cjpgo.o', 'lib/' + tuple + '/cjNativeStartAndEnd.o');
  }
  const symbols = abi.map(name => 'T ' + (suffix === 'dylib' ? '_' : '') + name + (suffix === 'so' ? '@@CANGJIE' : '')).join('\n');
  const imports = abi.filter(name => name !== omitImport).map(name => 'I __imp_' + name).join('\n');
  const respond = `
    if (cmd === 'cmake' && args.includes('-S')) {
      globalThis.prefix = args.find(arg => arg.startsWith('-DCMAKE_INSTALL_PREFIX=')).split('=')[1];
      globalThis.mode = args.find(arg => arg.startsWith('-DCJW_THREADS=')).split('=')[1];
    }
    if (cmd === 'cmake' && args.includes('--install')) {
      for (const rel of ${JSON.stringify(files.filter(file => path.basename(file) !== omit))}) {
        const file = globalThis.prefix + '/' + rel;
        fs.mkdirSync(file.slice(0, file.lastIndexOf('/')), { recursive: true });
        fs.writeFileSync(file, rel.endsWith('.so') ? Buffer.from(${JSON.stringify([...elfHeader()])}) : globalThis.mode);
      }
    }
    if (cmd === ${JSON.stringify(sdk + '/third_party/llvm/bin/llvm-nm')} + (process.platform === 'win32' ? '.exe' : ''))
      return { status: 0, stdout: args.at(-1).endsWith('.dll.a') ? ${JSON.stringify(imports)} : ${JSON.stringify(symbols)} };
  `;
  const args = ['--sdk', sdk, '--sources', dir + '/src', '--out', dir + '/out'];
  if (/^(wasm32|ios|android|ohos)-/.test(key)) args.push('--platform', 'linux-x64', '--cross', key);
  else args.push('--platform', key);
  return { args, respond, sdk };
}
