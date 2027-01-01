/**
 * Network fetches with retry/backoff: pinned file downloads (size + sha256
 * verified, written atomically) and shallow git checkouts of pinned commits.
 */

import { randomUUID } from 'node:crypto';
import sync from 'node:fs';
import fs from 'node:fs/promises';
import path from 'node:path';
import { pipeline } from 'node:stream/promises';
import { setTimeout as delay } from 'node:timers/promises';
import { ensureDir, rmrf, run, sha256File } from '../common.mjs';

const retryableDownloadStatuses = new Set([408, 429, 500, 502, 503, 504]);

const retryBackoff = (attempt) => 2000 * 2 ** (attempt - 1);

function retryAfterDelay(header) {
  if (!header) return;
  const seconds = /^\d+$/.test(header);
  if (!seconds && !/^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun)/i.test(header)) return;
  const ms = seconds ? Number(header) * 1000 : Date.parse(header) - Date.now();
  if (!Number.isNaN(ms)) return Math.max(1000, Math.min(120000, ms));
}

export async function downloadFile(
  url,
  dest,
  { size, sha256, requireIntegrity = false, fetchImpl = fetch, sleepImpl = delay, maxAttempts = 6 } = {},
) {
  if (size != null && (!Number.isSafeInteger(size) || size <= 0))
    throw Error('invalid download size for ' + url);
  if (sha256 != null && !/^[0-9a-f]{64}$/.test(String(sha256)))
    throw Error('invalid download sha256 for ' + url);
  if (requireIntegrity && !sha256)
    throw Error('missing required sha256 for ' + url);
  const valid = async (file) =>
    (size == null || (await fs.stat(file)).size === size) &&
    (!sha256 || (await sha256File(file)) === sha256);
  if (sync.existsSync(dest) && (size != null || sha256) && (await valid(dest))) return dest;
  ensureDir(path.dirname(dest));
  const tmp = dest + '.part-' + randomUUID();
  for (let attempt = 1; ; attempt++) {
    let retry = true;
    let wait = retryBackoff(attempt);
    try {
      const res = await fetchImpl(url, {
        signal: AbortSignal.timeout(30 * 60 * 1000),
        headers: { 'User-Agent': 'cjcj-build/0.0.2' },
      });
      if (!res.ok) {
        retry = retryableDownloadStatuses.has(res.status);
        if (retry) wait = retryAfterDelay(res.headers.get('Retry-After')) ?? wait;
        await res.body?.cancel().catch(() => {});
        throw Error(url + ': HTTP ' + res.status);
      }
      await pipeline(res.body, sync.createWriteStream(tmp));
      if (!(await valid(tmp))) throw Error('size or sha256 mismatch: ' + url);
      await fs.rename(tmp, dest);
      return dest;
    } catch (error) {
      rmrf(tmp);
      if (!retry || attempt >= maxAttempts) throw error;
      await sleepImpl(wait);
    }
  }
}

export function gitFetchCommit(url, sha, dest, { sparseNoZoneId = false } = {}) {
  if (!/^[0-9a-f]{40}$/.test(sha)) throw Error('expected full source commit: ' + sha);
  ensureDir(dest);
  const git = (...args) => run('git', ['-C', dest, ...args]);
  git('init', '-q');
  // Assembly lowering and symbol lists in the pinned runtime require LF checkouts.
  if (process.platform === 'win32') git('config', 'core.autocrlf', 'false');
  git('config', 'remote.origin.url', url);
  if (sparseNoZoneId && process.platform === 'win32') {
    git('config', 'core.sparseCheckout', 'true');
    sync.writeFileSync(path.join(dest, '.git/info/sparse-checkout'), '/*\n!*:Zone.Identifier\n');
  }
  for (let attempt = 1; ; attempt++) {
    try {
      git('-c', 'http.version=HTTP/1.1', 'fetch', '--depth=1', 'origin', sha);
      break;
    } catch (error) {
      if (attempt === 3) throw error;
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, retryBackoff(attempt));
    }
  }
  git(
    ...(sparseNoZoneId && process.platform === 'win32' ? ['-c', 'core.protectNTFS=false'] : []),
    'checkout',
    '--detach',
    'FETCH_HEAD',
  );
}
