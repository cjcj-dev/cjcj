#!/usr/bin/env node
/**
 * Stage3 bootstrap self-check: compile and run a tiny deterministic Cangjie probe with the
 * freshly built stage3 cjc before spending time on stdx/tools/packaging. A miscompiled stage3
 * (stage2 -O2 compiling itself) must fail here with a clear message, not later in stdx.
 * Entry point: `node build/ci.mjs stage3-smoke --sdk <stage3-sdk> --platform <key> [--require-run]`.
 */
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { rmrf } from '../common.mjs';
import { cleanSdkEnvironment } from '../lib/environment.mjs';
import { sdkPlatform } from '../lib/platforms.mjs';

export const STAGE3_PROBE_SOURCE = `interface Probe {
    func probe(): Int64
}

extend String <: Probe {
    public func probe(): Int64 { this.size * 10 }
}

func dispatch(p: Probe): Int64 { p.probe() }

func byteCount<T>(xs: Array<T>): Int64 { xs.size }

func steps<T>(r: Range<T>): Int64 where T <: Countable<T> & Comparable<T> & Equatable<T> {
    var n = 0
    for (_ in r) { n += 1 }
    n
}

main(): Int64 {
    let bytes: Array<UInt8> = [1u8, 2u8, 3u8, 4u8]
    println("array=\${bytes.size},\${byteCount<UInt8>(bytes)}")
    var sum = 0
    for (i in 0..3) { sum += i }
    let r: Range<Int64> = 0..3
    println("range=\${steps<Int64>(r)},\${sum}")
    let s = "cangjie"
    println("string=\${s.size}")
    println("extend=\${dispatch(s)}")
    return 0
}
`;

export const STAGE3_PROBE_EXPECTED = ['array=4,4', 'range=3,3', 'string=7', 'extend=70'].join('\n');

/** The probe runs only when this host can execute the produced stage3 cjc (native build). */
export function stage3ProbeSkipReason(platform, host = process) {
  if (platform.os !== host.platform || platform.arch !== host.arch)
    return `cross-target ${platform.key} on ${host.platform}-${host.arch} host`;
  return null;
}

function describe(result) {
  if (result.error) return result.error.message;
  const tail = [result.stdout, result.stderr]
    .map((text) => String(text ?? '').trim())
    .filter(Boolean)
    .join('\n');
  return `exited ${result.signal || result.status}${tail ? '\n' + tail : ''}`;
}

function fail(step, sdk, detail, work) {
  return Error(
    `stage3 bootstrap self-check failed (${step}) for ${sdk}: ${detail}` +
      (work ? `\nprobe files kept at ${work}` : ''),
  );
}

const DARWIN_LLDB_TIMEOUT_MS = 30_000;
const DARWIN_IPS_MAX_BYTES = 16 * 1024;

function readNewestDarwinCrashReport(exeName, reportsDir, sinceMs) {
  if (!reportsDir || !fs.existsSync(reportsDir)) return null;
  try {
    const prefix = `${exeName}-`;
    const matches = fs
      .readdirSync(reportsDir)
      .filter((name) => name.startsWith(prefix) && name.endsWith('.ips'))
      .map((name) => {
        const full = path.join(reportsDir, name);
        try {
          const stat = fs.statSync(full);
          return { full, mtimeMs: stat.mtimeMs };
        } catch {
          return null;
        }
      })
      .filter((entry) => entry && entry.mtimeMs >= sinceMs - 2000)
      .sort((a, b) => b.mtimeMs - a.mtimeMs);
    if (matches.length === 0) return null;
    const newest = matches[0].full;
    const raw = fs.readFileSync(newest, 'utf8');
    const excerpt =
      raw.length > DARWIN_IPS_MAX_BYTES
        ? raw.slice(0, DARWIN_IPS_MAX_BYTES) + '\n... [truncated]'
        : raw;
    return `--- macOS DiagnosticReport (${newest}) ---\n${excerpt.trim()}`;
  } catch {
    return null;
  }
}

function captureDarwinCrashDiagnostics({
  cmd,
  args,
  options,
  host,
  spawn,
  log,
  reportsDir,
  startedAt,
}) {
  if (host.platform !== 'darwin') return '';
  const sections = [];
  try {
    const lldbArgs = [
      '--batch',
      '-o',
      'run',
      '-k',
      'bt all',
      '-k',
      'register read',
      '--',
      cmd,
      ...args,
    ];
    const lldb = spawn('lldb', lldbArgs, {
      ...options,
      timeout: Math.min(options.timeout ?? DARWIN_LLDB_TIMEOUT_MS, DARWIN_LLDB_TIMEOUT_MS),
    });
    const body = [lldb?.stdout, lldb?.stderr]
      .map((text) => String(text ?? '').trim())
      .filter(Boolean)
      .join('\n');
    if (body) {
      sections.push(`--- macOS lldb crash trace (${path.basename(cmd)}) ---\n${body}`);
    } else if (lldb?.error) {
      sections.push(`--- macOS lldb crash trace unavailable: ${lldb.error.message} ---`);
    }
  } catch (err) {
    sections.push(`--- macOS lldb crash trace error: ${err.message} ---`);
  }
  const dir =
    reportsDir ??
    path.join(host.env?.HOME ?? os.homedir(), 'Library/Logs/DiagnosticReports');
  const ips = readNewestDarwinCrashReport(path.basename(cmd), dir, startedAt);
  if (ips) sections.push(ips);
  if (sections.length === 0) return '';
  const report = sections.join('\n');
  log(report);
  return '\n' + report;
}

/**
 * Compile and run the probe with <sdk>/bin/cjc. Returns 'passed' or 'skipped'; throws on any
 * compile, run or output failure (fail-closed). `spawn` and `host` are injectable for tests.
 */
export function runStage3Probe({
  sdk,
  platform = sdkPlatform(),
  host = process,
  env,
  spawn = spawnSync,
  log = console.log,
  tmp = os.tmpdir(),
  diagnosticReportsDir,
}) {
  const skip = stage3ProbeSkipReason(platform, host);
  if (skip) {
    log(`SKIP stage3 bootstrap self-check: ${skip}`);
    return 'skipped';
  }
  sdk = path.resolve(sdk);
  const cjc = path.join(sdk, 'bin/cjc' + platform.exe);
  if (!fs.existsSync(cjc)) throw fail('missing compiler', sdk, cjc + ' does not exist');
  const runEnv = env ?? cleanSdkEnvironment(sdk, platform.key);
  if (platform.os === 'win32' && !runEnv.cjStackSize) runEnv.cjStackSize = '64MB';
  const work = fs.mkdtempSync(path.join(tmp, 'cjcj-stage3-probe-'));
  const source = path.join(work, 'probe.cj');
  const binary = path.join(work, 'probe' + platform.exe);
  fs.writeFileSync(source, STAGE3_PROBE_SOURCE);
  const options = { cwd: work, env: runEnv, encoding: 'utf8', timeout: 300_000 };
  const compileStartedAt = Date.now();
  const compileArgs = [source, '-o', binary];
  const compiled = spawn(cjc, compileArgs, options);
  if (compiled.error || compiled.status !== 0) {
    const diag = compiled.signal
      ? captureDarwinCrashDiagnostics({
          cmd: cjc,
          args: compileArgs,
          options,
          host,
          spawn,
          log,
          reportsDir: diagnosticReportsDir,
          startedAt: compileStartedAt,
        })
      : '';
    throw fail('compile', sdk, describe(compiled) + diag, work);
  }
  const runStartedAt = Date.now();
  const ran = spawn(binary, [], options);
  if (ran.error || ran.status !== 0) {
    const diag = ran.signal
      ? captureDarwinCrashDiagnostics({
          cmd: binary,
          args: [],
          options,
          host,
          spawn,
          log,
          reportsDir: diagnosticReportsDir,
          startedAt: runStartedAt,
        })
      : '';
    throw fail('run', sdk, describe(ran) + diag, work);
  }
  const actual = String(ran.stdout ?? '').replaceAll('\r\n', '\n').trim();
  if (actual !== STAGE3_PROBE_EXPECTED)
    throw fail(
      'output mismatch',
      sdk,
      `expected:\n${STAGE3_PROBE_EXPECTED}\nactual:\n${actual}`,
      work,
    );
  rmrf(work);
  log('PASS stage3 bootstrap self-check (Array<UInt8>.size, Range<Int64>, String.size, extend dispatch)');
  return 'passed';
}
