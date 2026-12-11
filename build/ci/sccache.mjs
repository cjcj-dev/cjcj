/**
 * Helpers behind .github/actions/sccache (formerly two inline `node -e`
 * blocks): resolve the installed launcher and turn `--show-stats
 * --stats-format=json` into the job summary line and the `save` output.
 */

import fs from 'node:fs';

const isFile = (file) => fs.statSync(file, { throwIfNoEntry: false })?.isFile() ?? false;

/** SCCACHE_PATH may name the binary with or without Windows' `.exe`. */
export function resolveSccachePath(sccachePath, { exists = isFile } = {}) {
  if (!sccachePath) throw Error('SCCACHE_PATH is not set');
  const file = [sccachePath, sccachePath + '.exe'].find((candidate) => exists(candidate));
  if (!file) throw Error(`neither ${sccachePath} nor ${sccachePath}.exe is a file`);
  return file;
}

/** Summarizes sccache JSON statistics: hit/miss totals and a per-language breakdown. */
export function summarizeSccacheStats(json) {
  const stats = json?.stats;
  if (!stats || !Number.isInteger(stats.compile_requests)) throw Error('invalid sccache statistics');
  const counts = (bucket) => bucket?.counts ?? {};
  const total = (bucket) => Object.values(counts(bucket)).reduce((a, b) => a + b, 0);
  const hits = total(stats.cache_hits);
  const misses = total(stats.cache_misses);
  const langs = [...new Set([...Object.keys(counts(stats.cache_hits)), ...Object.keys(counts(stats.cache_misses))])].sort();
  const detail = langs.length
    ? ' (' +
      langs
        .map((lang) => {
          const hit = counts(stats.cache_hits)[lang] ?? 0;
          const miss = counts(stats.cache_misses)[lang] ?? 0;
          return `${lang.replace(/[^A-Za-z0-9_+.-]/g, '')}: ${hit}/${hit + miss}`;
        })
        .join(', ') +
      ')'
    : '';
  return {
    requests: stats.compile_requests,
    hits,
    misses,
    summary: `sccache: ${hits} hits, ${misses} misses${detail}`,
    save: stats.compile_requests > 0,
  };
}

/**
 * Appends the summary line, enforces `requireRequests` (a C/C++ build that ran
 * must have reached the launcher) and only then emits `save=<bool>`.
 */
export function sccacheReport({ statsFile, summaryFile, outputFile, requireRequests = false }) {
  if (!statsFile) throw Error('sccache-report requires --stats');
  const result = summarizeSccacheStats(JSON.parse(fs.readFileSync(statsFile, 'utf8')));
  if (summaryFile) fs.appendFileSync(summaryFile, result.summary + '\n');
  if (requireRequests && (!result.requests || !(result.hits + result.misses))) {
    throw Error('no cacheable compile requests');
  }
  if (outputFile) fs.appendFileSync(outputFile, `save=${result.save}\n`);
  return result;
}
