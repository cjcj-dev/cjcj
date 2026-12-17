// Backend selection for .github/actions/sccache.
//
// Default: sccache's local disk cache persisted through actions/cache (see the action's
// header for why sccache's own GHA backend is not used). When a bucket is configured
// (repo variable SCCACHE_BUCKET, optionally SCCACHE_ENDPOINT for R2/MinIO) AND the
// credentials are present, sccache talks to S3 directly. Every job of a platform then
// shares one cache, which is what lets Prepare's LLVM shards hand their objects to the
// assemble job without any artifact fan-in. Missing credentials (forks, a half-configured
// repo) fall back to the local backend with a warning rather than failing the build.
const SAFE = /^[A-Za-z0-9_.-]+$/;

export function sccacheBackend({ bucket = '', endpoint = '', region = '', keyPrefix = '', hasCredentials = false, platform = '' } = {}) {
  if (!bucket) return { backend: 'local', env: {}, warning: null };
  if (!hasCredentials) {
    return {
      backend: 'local', env: {},
      warning: `sccache bucket ${bucket} is configured but its credentials are not available to this job; using the local disk cache`,
    };
  }
  if (!SAFE.test(bucket)) throw Error('invalid sccache bucket name: ' + bucket);
  if (!SAFE.test(platform)) throw Error('invalid sccache platform: ' + platform);
  if (endpoint && !/^https?:\/\/[^\s/]+(?:\/[^\s]*)?$/.test(endpoint)) throw Error('invalid sccache endpoint: ' + endpoint);
  const prefix = (keyPrefix || 'cjcj').replace(/\/+$/, '');
  if (!/^[A-Za-z0-9_.\/-]+$/.test(prefix)) throw Error('invalid sccache key prefix: ' + prefix);
  const env = { SCCACHE_BUCKET: bucket };
  if (endpoint) env.SCCACHE_ENDPOINT = endpoint;
  // R2 and most S3-compatible endpoints ignore the region but the SDK requires one.
  env.SCCACHE_REGION = region || (endpoint ? 'auto' : 'us-east-1');
  if (endpoint) env.SCCACHE_S3_USE_SSL = String(endpoint.startsWith('https://'));
  // Keyed per platform only: compile keys already include the compiler and its arguments,
  // so shards, the assemble job and later runs of the same platform all share entries.
  env.SCCACHE_S3_KEY_PREFIX = `${prefix}/${platform}`;
  return { backend: 's3', env, warning: null };
}
