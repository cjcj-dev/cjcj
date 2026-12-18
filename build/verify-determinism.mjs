#!/usr/bin/env node
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { main, parseCliArgs } from './common.mjs';

function sha256(bytes) {
  return crypto.createHash('sha256').update(bytes).digest('hex');
}

function entries(root) {
  const result = [];
  function visit(current, relative = '') {
    for (const entry of fs.readdirSync(current, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
      const file = path.join(current, entry.name);
      const rel = path.posix.join(relative.split(path.sep).join('/'), entry.name);
      if (entry.isDirectory()) visit(file, rel);
      else if (entry.isFile()) result.push({ rel, type: 'file', digest: sha256(fs.readFileSync(file)) });
      else if (entry.isSymbolicLink()) result.push({ rel, type: 'symlink', digest: sha256(Buffer.from(fs.readlinkSync(file))) });
      else result.push({ rel, type: entry.isBlockDevice() ? 'block' : entry.isCharacterDevice() ? 'character' : 'other', digest: null });
    }
  }
  visit(root);
  return result;
}

function treeDigest(files) {
  const hash = crypto.createHash('sha256');
  for (const file of files) hash.update(`${file.type}\0${file.rel}\0${file.digest ?? ''}\n`);
  return hash.digest('hex');
}

export function compareTrees(leftRoot, rightRoot) {
  const left = path.resolve(leftRoot);
  const right = path.resolve(rightRoot);
  for (const [label, root] of [['left', left], ['right', right]]) {
    if (!fs.statSync(root, { throwIfNoEntry: false })?.isDirectory())
      throw Error(`${label} stage output is not a directory: ${root}`);
  }
  const leftFiles = entries(left);
  const rightFiles = entries(right);
  const byPath = (files) => new Map(files.map((file) => [file.rel, file]));
  const leftByPath = byPath(leftFiles);
  const rightByPath = byPath(rightFiles);
  const differences = [];
  for (const rel of [...new Set([...leftByPath.keys(), ...rightByPath.keys()])].sort()) {
    const a = leftByPath.get(rel);
    const b = rightByPath.get(rel);
    if (!a || !b) {
      differences.push({ rel, left: a ?? null, right: b ?? null });
      continue;
    }
    if (a.type !== b.type || a.digest !== b.digest) differences.push({ rel, left: a, right: b });
  }
  return {
    equal: differences.length === 0,
    leftDigest: treeDigest(leftFiles),
    rightDigest: treeDigest(rightFiles),
    differences,
  };
}

function describe(file) {
  if (!file) return 'missing';
  return `${file.type} sha256=${file.digest ?? 'unavailable'}`;
}

export function verifyDeterminism(leftRoot, rightRoot, { log = console.log } = {}) {
  const result = compareTrees(leftRoot, rightRoot);
  if (result.equal) {
    log(`Determinism verified: ${path.resolve(leftRoot)} == ${path.resolve(rightRoot)}`);
    log(`tree sha256=${result.leftDigest}`);
    return result;
  }
  log(`Determinism mismatch: ${path.resolve(leftRoot)} != ${path.resolve(rightRoot)}`);
  log(`left tree sha256=${result.leftDigest}`);
  log(`right tree sha256=${result.rightDigest}`);
  for (const difference of result.differences)
    log(`${difference.rel}: left ${describe(difference.left)}, right ${describe(difference.right)}`);
  const error = Error(`determinism check failed with ${result.differences.length} differing file(s)`);
  error.result = result;
  throw error;
}

function cli(options) {
  if (options._.length === 2) return options._;
  if (typeof options.left === 'string' && typeof options.right === 'string') return [options.left, options.right];
  throw Error('usage: node build/verify-determinism.mjs <left-stage> <right-stage>');
}

if (main(import.meta.url)) {
  try {
    const options = parseCliArgs();
    const [left, right] = cli(options);
    verifyDeterminism(left, right);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
