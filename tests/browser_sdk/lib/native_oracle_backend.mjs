// Native-oracle ABI v1 backend: implements the same contract as cjc-compiler.wasm but delegates to a
// host `cjc --target=wasm32-js` (the real compiler, real LLVM, real wasm-ld). It lets the SDK's compile ->
// validate -> instantiate -> run path be verified end-to-end with genuine compiler output. Node only (tests).
import { execFile } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const CANDIDATES = [
  process.env.CJC_SDK_HOME,
  '/root/cj_build/bench_v008/sdk_v008/cangjie',
  '/root/cj_build/bench_v008/sdk_v007/cangjie',
].filter(Boolean);

export function findNativeSdk() {
  for (const home of CANDIDATES) {
    if (fs.existsSync(path.join(home, 'envsetup.sh')) && fs.existsSync(path.join(home, 'modules/wasm32_js_cjnative'))) return home;
  }
  return null;
}

export function parseCjcDiagnostics(stderr) {
  const lines = stderr.split(/\r?\n/);
  const out = [];
  for (let i = 0; i < lines.length; i++) {
    const m = lines[i].match(/^(error|warning)(?:\[([^\]]+)\])?: (.*)$/);
    if (!m) continue;
    const d = { severity: m[1], message: m[3], code: m[2] ?? null, file: null, line: null, column: null };
    const loc = (lines[i + 1] ?? '').match(/==>\s+(.+?):(\d+):(\d+):?\s*$/);
    if (loc) { d.file = path.basename(loc[1]); d.line = Number(loc[2]); d.column = Number(loc[3]); }
    if (/^\d+ errors? generated/.test(d.message)) continue;
    out.push(d);
  }
  return out;
}

const run = (cmd, args, opts) => new Promise(resolve =>
  execFile(cmd, args, { maxBuffer: 64 << 20, ...opts }, (error, stdout, stderr) => resolve({ rc: error ? (error.code ?? 1) : 0, stdout, stderr })));

export function createNativeOracleBackend({ home = findNativeSdk(), name = 'native-oracle' } = {}) {
  if (!home) throw new Error('no native SDK with wasm32_js_cjnative found (set CJC_SDK_HOME)');
  let last = null;
  const vfs = new Map();
  return {
    home,
    version: () => JSON.stringify({ abi: 1, name, cjc: 'host cjc @ ' + home, target: 'wasm32-js', flags: {} }),
    vfsWrite: (p, b) => { vfs.set(p, b); },
    vfsRemove: p => vfs.delete(p),
    vfsList: prefix => JSON.stringify([...vfs.keys()].filter(k => k.startsWith(prefix))),
    async compile(json) {
      const req = JSON.parse(json);
      const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjc-oracle-'));
      try {
        const inputs = [];
        for (const f of req.files) {
          const p = path.join(dir, f.path);
          fs.mkdirSync(path.dirname(p), { recursive: true });
          fs.writeFileSync(p, f.content);
          inputs.push(f.path);
        }
        const t0 = performance.now();
        const script = 'source "$1/envsetup.sh" >/dev/null 2>&1; shift; exec cjc "$@"';
        const r = await run('bash', ['-c', script, 'x', home, ...req.args, ...inputs, '-o', 'out.wasm'], { cwd: dir });
        const diagnostics = parseCjcDiagnostics(r.stderr);
        const ok = r.rc === 0 && fs.existsSync(path.join(dir, 'out.wasm'));
        if (!ok && !diagnostics.some(d => d.severity === 'error')) diagnostics.push({ severity: 'error', message: `cjc exited ${r.rc}: ${r.stderr.slice(0, 400)}` });
        last = null;
        let jsGlue = null;
        if (ok) {
          jsGlue = fs.readFileSync(path.join(dir, 'out.mjs'), 'utf8');
          last = { wasm: new Uint8Array(fs.readFileSync(path.join(dir, 'out.wasm'))), mjs: new TextEncoder().encode(jsGlue) };
        }
        return JSON.stringify({ ok, diagnostics, stats: { backendMs: performance.now() - t0, argv: req.args }, jsGlue });
      } finally { fs.rmSync(dir, { recursive: true, force: true }); }
    },
    takeArtifact(n) { if (!last) throw new Error('no artifact'); return n === 'wasm' ? last.wasm : last.mjs; },
    dispose() {},
  };
}
