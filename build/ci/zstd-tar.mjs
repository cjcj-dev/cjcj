/**
 * Streams a tar through Node's own zstd, for hosts whose tar cannot run the zstd program (see
 * zstdPackCommand in build/common.mjs). A child process because those helpers are synchronous.
 *
 *   node build/ci/zstd-tar.mjs pack <archive> <tar> <tar arguments writing to ->
 *   node build/ci/zstd-tar.mjs extract <archive> <tar> <tar arguments reading from ->
 */
import childProcess from 'node:child_process';
import fs from 'node:fs';
import { pipeline } from 'node:stream/promises';
import zlib from 'node:zlib';

const CHUNK = 4 << 20;

function exited(child, label) {
  return new Promise((resolve, reject) => {
    child.on('error', (error) => reject(Error(`${label} failed to start: ${error.message}`)));
    child.on('close', (code, signal) =>
      code === 0 ? resolve() : reject(Error(`${label} exited ${signal || code}`)));
  });
}

export async function packZstd(archive, tar, args) {
  // Level 1: the reader is a runner a few MB/s of network away, not long-term storage.
  const compress = zlib.createZstdCompress({
    chunkSize: CHUNK,
    params: { [zlib.constants.ZSTD_c_compressionLevel]: 1 },
  });
  const child = childProcess.spawn(tar, args, { stdio: ['ignore', 'pipe', 'inherit'] });
  const done = exited(child, tar);
  const out = fs.createWriteStream(archive);
  const closed = new Promise((resolve) => out.once('close', resolve));
  const pipe = pipeline(child.stdout, compress, out);
  try {
    await Promise.all([done, pipe]);
  } catch (error) {
    // Windows cannot delete the archive while it is open, and an open still in flight would recreate
    // it afterwards: let everything that touches the file finish first.
    child.kill();
    out.destroy();
    await Promise.allSettled([done, pipe, closed]);
    try {
      fs.rmSync(archive, { force: true, maxRetries: 5, retryDelay: 200 });
    } catch (cleanup) {
      console.error(`cannot remove the partial ${archive}: ${cleanup.message}`);
    }
    throw error;
  }
}

async function extractZstd(archive, tar, args) {
  const child = childProcess.spawn(tar, args, { stdio: ['pipe', 'inherit', 'inherit'] });
  const done = exited(child, tar);
  done.catch(() => {});
  // tar may stop reading at the end-of-archive marker, before the trailing padding. Decompress the
  // rest anyway: only the end of the zstd stream shows whether the archive arrived whole.
  let open = true;
  child.stdin.on('error', () => { open = false; });
  child.stdin.on('close', () => { open = false; });
  try {
    await pipeline(
      fs.createReadStream(archive, { highWaterMark: CHUNK }),
      zlib.createZstdDecompress({ chunkSize: CHUNK }),
      async (chunks) => {
        for await (const chunk of chunks)
          if (open) await new Promise((resolve) => child.stdin.write(chunk, () => resolve()));
      },
    );
  } catch (error) {
    child.kill();
    throw Error(`${archive}: ${error.message}`);
  }
  child.stdin.end();
  await done;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fs.realpathSync(import.meta.filename)) {
  const [mode, archive, tar, ...args] = process.argv.slice(2);
  if (mode === 'pack') await packZstd(archive, tar, args);
  else if (mode === 'extract') await extractZstd(archive, tar, args);
  else throw Error('usage: zstd-tar.mjs pack|extract <archive> <tar> <args>');
}
