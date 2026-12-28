// The Linux x64 cross builder produces target-independent guest archives.
// Keep the host executables outside the sysroot and the guest artifacts.
import fs from 'node:fs';
import path from 'node:path';
import { appendGithubEnv, appendGithubPath, copyTree, loadPins, repo, rmrf, run } from '../common.mjs';
import { downloadFile } from '../lib/download.mjs';

export async function setupWasiP2(out, sdk, unpack) {
  if (process.platform !== 'linux' || process.arch !== 'x64')
    throw Error('the pinned wasip2 cross builder requires Linux x64');
  if (!sdk) throw Error('wasip2 needs --sdk <host SDK with LLVM 23>');
  const llvm = path.resolve(sdk, 'third_party/llvm/bin');
  const pins = loadPins().crossSdks.wasip2;
  const sysroot = path.join(out, 'wasi-sysroot');
  const lib = path.join(sysroot, 'lib/wasm32-wasip2');
  const include = path.join(sysroot, 'include/wasm32-wasip2');
  const share = path.join(sysroot, 'share/wasm32-wasip2');
  const wit = path.join(share, 'wit');
  const work = fs.mkdtempSync(path.join(out, 'bindings-'));
  const bin = path.join(out, 'bin');
  try {
    await unpack(pins.sysroot, sysroot, true);
    for (const name of ['libc.a', 'crt1-command.o']) fs.accessSync(path.join(lib, name));
    for (const kind of ['command', 'reactor']) {
      const pin = pins[kind];
      await downloadFile(pin.url, path.join(lib, 'wasi_snapshot_preview1.' + kind + '.wasm'), pin);
    }
    await unpack(pins.wasiHttp, work + '/http', true);
    await unpack(pins.witBindgen, work + '/bindgen', true);
    await unpack(pins.wasmTools['linux-x64'], bin, true);
    copyTree(work + '/http/wit/deps', wit + '/deps');
    for (const file of fs.readdirSync(work + '/http/wit').filter(f => f.endsWith('.wit')))
      copyTree(work + '/http/wit/' + file, wit + '/deps/http/' + file);
    copyTree(repo + '/build/wasip2/network.wit', wit + '/network.wit');
    run(work + '/bindgen/wit-bindgen', ['c', wit, '--out-dir', work]);
    copyTree(work + '/cjcj_network.h', include + '/cjcj_network.h');
    run(llvm + '/clang', ['--target=wasm32-wasip2', '--sysroot=' + sysroot, '-O2',
      '-c', work + '/cjcj_network.c', '-o', work + '/network.o']);
    // The generated C references a force-link symbol in the WIT metadata object.
    run(llvm + '/llvm-ar', ['rcs', work + '/libcjcj-network.a', work + '/network.o',
      work + '/cjcj_network_component_type.o']);
    copyTree(work + '/libcjcj-network.a', lib + '/libcjcj-network.a');
    appendGithubEnv('CJCJ_WASI_SYSROOT', sysroot);
    appendGithubPath(bin);
  } finally {
    rmrf(work);
  }
}
