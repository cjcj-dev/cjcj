// Local integration test. Supply an installed P2 SDK, wasm-tools and an EH-capable Wasmtime.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';

const sdk = path.resolve(process.argv[2] || process.env.CANGJIE_HOME);
const sysroot = path.join(sdk, 'third_party/wasi-sysroot');
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'wasip2 test-'));
const run = (cmd, args) => promisify(execFile)(cmd, args, {
  cwd: work, timeout: 120000, env: { ...process.env, CANGJIE_HOME: sdk },
});
const requests = [];
const tcp = net.createServer(socket => {
  socket.once('data', data => socket.end(data.toString() === 'a' ? 'b' : '?'));
});
const server = http.createServer((req, res) => {
  requests.push([req.method, req.url]);
  res.writeHead(204).end();
});
try {
  for (const listener of [tcp, server])
    await new Promise((resolve, reject) => listener.once('error', reject).listen(0, '127.0.0.1', resolve));
  const target = '--target=wasm32-wasip2';
  await run(path.join(sdk, 'third_party/llvm/bin/clang'), [
    target, '--sysroot=' + sysroot, '-O2', '-DAUTHORITY="127.0.0.1:' + server.address().port + '"',
    '-DTCP_PORT=' + tcp.address().port, '-c', path.join(import.meta.dirname, 'network.c'), '-o', 'network.o',
  ]);
  const output = path.join(work, 'app.wasm');
  const compile = world => run(path.join(sdk, 'bin/cjc'), [
    target, path.join(import.meta.dirname, 'main.cj'), 'network.o', '--wasm-wit',
    path.join(import.meta.dirname, 'demo.wit'), '--wasm-world', world, '-o', output,
  ]);
  await compile('demo');
  const component = fs.readFileSync(output);
  assert.deepEqual([...component.subarray(0, 8)], [0, 97, 115, 109, 13, 0, 1, 0]);
  const { stdout: wit } = await run('wasm-tools', ['component', 'wit', output]);
  assert.match(wit, /import wasi:http\/outgoing-handler@0\.2\.1/);
  assert.match(wit, /import wasi:sockets\/tcp-create-socket@0\.2\.1/);
  assert.match(wit, /export ping: func\(\) -> u32/);
  assert.match(wit, /export wasi:cli\/run@0\.2\.1/);
  const { stdout } = await run('wasmtime', ['run', '-W', 'exceptions=y', '-S', 'http=y',
    '-S', 'inherit-network=y', output]);
  assert.equal(stdout.trim(), 'wasip2 network result = 0');
  assert.deepEqual(requests, [['GET', '/wasip2']]);
  await assert.rejects(compile('incompatible'), error => error.code !== 0 && /missing/.test(error.stderr));
  assert.deepEqual(fs.readFileSync(output), component);
  console.log('PASS wasm32-wasip2 command, WIT export, TCP round trip, HTTP 204 and rejected incompatible world');

  fs.writeFileSync(path.join(work, 'lib.cj'), 'package example\npublic func add(a: Int32, b: Int32): Int32 { a + b }\n');
  await run(path.join(sdk, 'bin/cjc'), [
    '--target=wasm32-unknown-wasip2', '--output-type=dylib', '--wasm-wit',
    path.join(import.meta.dirname, 'demo.wit'), '--wasm-world', 'demo', 'lib.cj', 'network.o', '-o', 'lib.wasm',
  ]);
  const reactor = await run('wasmtime', ['run', '-W', 'exceptions=y', '-S', 'http=y', '--invoke', 'ping()', 'lib.wasm']);
  assert.equal(reactor.stdout.trim(), '42');
  console.log('PASS wasm32-unknown-wasip2 reactor ping() = 42');

  fs.writeFileSync(path.join(work, 'hello.cj'), `
func fail(): Int32 { throw Exception("p2 caught") }
main() {
    try {
        println(fail())
    } catch (e: Exception) {
        println(e.message)
    }
}
`);
  await run(path.join(sdk, 'bin/cjc'), [target, 'hello.cj', '-o', 'hello.wasm']);
  const hello = await run('wasm-tools', ['component', 'wit', 'hello.wasm']);
  // wasi-libc 25's descriptor cleanup imports tcp/udp even for plain stdio.
  assert.doesNotMatch(hello.stdout, /import wasi:(http\/|sockets\/tcp-create-socket)/);
  const plain = await run('wasmtime', ['run', '-W', 'exceptions=y', 'hello.wasm']);
  assert.equal(plain.stdout.trim(), 'p2 caught');
  console.log('PASS standard Wasm EH without WIT, HTTP imports or network permissions');
} finally {
  tcp.close();
  server.close();
  fs.rmSync(work, { recursive: true, force: true });
}
