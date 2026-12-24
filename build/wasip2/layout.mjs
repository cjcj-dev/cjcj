// Only overlay P2 directories. SDK 25 also contains P1 files that would replace
// the separate wasi-sysroot 21 payload when both targets ship together.
const root = 'third_party/wasi-sysroot/';
export const wasip2Directories = ['include', 'lib', 'share'].map(dir => root + dir + '/wasm32-wasip2');
export const wasip2LinkInputs = [
  'libc.a',
  'crt1-command.o',
  'libcjcj-network.a',
  'wasi_snapshot_preview1.command.wasm',
  'wasi_snapshot_preview1.reactor.wasm',
].map(file => root + 'lib/wasm32-wasip2/' + file);
export const wasip2Files = [
  ...wasip2LinkInputs,
  root + 'include/wasm32-wasip2/cjcj_network.h',
  root + 'share/wasm32-wasip2/wit/network.wit',
  root + 'share/wasm32-wasip2/wit/deps/http/handler.wit',
  root + 'share/wasm32-wasip2/wit/deps/sockets/world.wit',
];
