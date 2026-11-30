#!/usr/bin/env node
// Offline integrity verifier for vendored microsoft/mimalloc sources.
import fs from 'node:fs';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {pathToFileURL} from 'node:url';

export const DEFAULT_VENDOR_DIR = path.resolve(import.meta.dirname, 'third_party/mimalloc');

function sha256File(filePath) {
  return createHash('sha256').update(fs.readFileSync(filePath)).digest('hex');
}

function collectFiles(rootDir) {
  const found = [];
  function walk(dir) {
    for (const entry of fs.readdirSync(dir, {withFileTypes: true}).sort((a, b) => a.name.localeCompare(b.name))) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        walk(full);
      } else if (entry.isFile()) {
        const rel = path.relative(rootDir, full).split(path.sep).join('/');
        if (rel !== 'UPSTREAM.json') found.push(rel);
      } else {
        throw new Error(`MIMALLOC_VENDOR_UNEXPECTED_ENTRY ${path.relative(rootDir, full)}`);
      }
    }
  }
  walk(rootDir);
  return found.sort();
}

export function verifyMimallocVendor(vendorDir = DEFAULT_VENDOR_DIR) {
  const manifestPath = path.join(vendorDir, 'UPSTREAM.json');
  if (!fs.existsSync(manifestPath)) {
    throw new Error(`MIMALLOC_VENDOR_MANIFEST_MISSING ${manifestPath}`);
  }
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  if (typeof manifest.version !== 'string' || !/^v\d+\.\d+\.\d+/.test(manifest.version)) {
    throw new Error(`MIMALLOC_VENDOR_INVALID_VERSION ${JSON.stringify(manifest.version)}`);
  }
  if (manifest.repo !== 'https://github.com/microsoft/mimalloc') {
    throw new Error(`MIMALLOC_VENDOR_INVALID_REPO ${JSON.stringify(manifest.repo)}`);
  }
  if (typeof manifest.commit !== 'string' || !/^[0-9a-f]{40}$/.test(manifest.commit)) {
    throw new Error(`MIMALLOC_VENDOR_INVALID_COMMIT ${JSON.stringify(manifest.commit)}`);
  }
  if (typeof manifest.tarballUrl !== 'string' || !manifest.tarballUrl.startsWith('https://')) {
    throw new Error(`MIMALLOC_VENDOR_INVALID_URL ${JSON.stringify(manifest.tarballUrl)}`);
  }
  if (typeof manifest.tarballSha256 !== 'string' || !/^[0-9a-f]{64}$/.test(manifest.tarballSha256)) {
    throw new Error(`MIMALLOC_VENDOR_INVALID_TARBALL_SHA256 ${JSON.stringify(manifest.tarballSha256)}`);
  }
  if (manifest.license !== 'MIT') {
    throw new Error(`MIMALLOC_VENDOR_INVALID_LICENSE ${JSON.stringify(manifest.license)}`);
  }
  if (!manifest.files || typeof manifest.files !== 'object' || Array.isArray(manifest.files)) {
    throw new Error('MIMALLOC_VENDOR_INVALID_FILES');
  }

  for (const required of ['LICENSE', 'src/static.c', 'include/mimalloc.h']) {
    if (!(required in manifest.files)) {
      throw new Error(`MIMALLOC_VENDOR_REQUIRED_MISSING ${required}`);
    }
  }

  const expectedFiles = Object.keys(manifest.files).sort();
  const actualFiles = collectFiles(vendorDir);

  for (const rel of expectedFiles) {
    const expectedHash = manifest.files[rel];
    if (typeof expectedHash !== 'string' || !/^[0-9a-f]{64}$/.test(expectedHash)) {
      throw new Error(`MIMALLOC_VENDOR_BAD_HASH_ENTRY ${rel}`);
    }
    const full = path.join(vendorDir, rel);
    if (!fs.existsSync(full)) {
      throw new Error(`MIMALLOC_VENDOR_FILE_MISSING ${rel}`);
    }
    const actualHash = sha256File(full);
    if (actualHash !== expectedHash) {
      throw new Error(`MIMALLOC_VENDOR_SHA256_MISMATCH ${rel}: expected ${expectedHash}, got ${actualHash}`);
    }
  }

  const expectedSet = new Set(expectedFiles);
  for (const rel of actualFiles) {
    if (!expectedSet.has(rel)) {
      throw new Error(`MIMALLOC_VENDOR_EXTRA_FILE ${rel}`);
    }
  }

  return {version: manifest.version, commit: manifest.commit, fileCount: expectedFiles.length};
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  const dir = process.argv[2] ? path.resolve(process.argv[2]) : DEFAULT_VENDOR_DIR;
  const result = verifyMimallocVendor(dir);
  console.log(`mimalloc vendor verified: ${result.version} (${result.commit}, ${result.fileCount} files)`);
}
