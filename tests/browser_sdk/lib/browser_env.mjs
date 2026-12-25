// Browser-like host emulation for Node tests + a static HTTP server (the playground is served the same way).
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';

const MIME = { '.wasm': 'application/wasm', '.mjs': 'text/javascript', '.js': 'text/javascript', '.json': 'application/json', '.html': 'text/html', '.cjo': 'application/octet-stream', '.d.ts': 'text/plain' };
const mimeOf = p => MIME[path.extname(p)] ?? 'application/octet-stream';

/** Make the generated glue take its *browser main thread* branches (`typeof document !== 'undefined'`). */
export function installBrowserGlobals(baseUrl = 'http://localhost/') {
  const saved = { document: Object.getOwnPropertyDescriptor(globalThis, 'document'), location: Object.getOwnPropertyDescriptor(globalThis, 'location') };
  globalThis.document = { title: 'cjc-browser-sdk-test' };
  Object.defineProperty(globalThis, 'location', { value: { href: baseUrl }, configurable: true, writable: true });
  return () => {
    for (const [k, d] of Object.entries(saved)) { if (d) Object.defineProperty(globalThis, k, d); else delete globalThis[k]; }
  };
}

/**
 * Serve `dir` (read-only). `overrides` maps request path -> {status, headers, body} for fault injection.
 * Returns { url, close, requests } where requests records {method, path, range}.
 */
export async function startStaticServer(dir, { overrides = {}, extraHeaders = {} } = {}) {
  const requests = [];
  const server = http.createServer((req, res) => {
    const url = new URL(req.url, 'http://x');
    requests.push({ method: req.method, path: url.pathname });
    const o = overrides[url.pathname];
    if (o) { res.writeHead(o.status ?? 200, o.headers ?? {}); res.end(o.body ?? ''); return; }
    const file = path.join(dir, path.normalize(decodeURIComponent(url.pathname)).replace(/^(\.\.[/\\])+/, ''));
    if (!file.startsWith(path.resolve(dir)) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) { res.writeHead(404); res.end('not found'); return; }
    const body = fs.readFileSync(file);
    res.writeHead(200, { 'content-type': mimeOf(file), 'content-length': body.length, 'cache-control': 'no-store', ...extraHeaders });
    res.end(body);
  });
  await new Promise(r => server.listen(0, '127.0.0.1', r));
  const { port } = server.address();
  return { url: `http://127.0.0.1:${port}/`, requests, close: () => new Promise(r => { server.closeAllConnections?.(); server.close(r); }) };
}
