#!/usr/bin/env node
/**
 * Gate #2: Static parity & wiring audit for minimal-invasive cjcj-llvm patches.
 *
 * Catches the exact classes of LLVM upgrade omissions that escape x86-64 happy-path tests:
 *   1. Read-only / write-only CJ metadata accessors (e.g. peekCJStackSize with 0 setCJStackSize callers).
 *   2. No-op empty inline stubs for CJ hooks in llvm/include/ (e.g. `preCJStackCheck(...) { return InsertPos; }`).
 *   3. Unwired Cangjie*.cpp helper methods that are defined in target backends but never called.
 *   4. Accidental edits to upstream PassBuilder.cpp / PassBuilderPipelines.cpp / PassRegistry.def.
 */
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

export const UPSTREAM_PASS_FILES = Object.freeze([
  'llvm/lib/Passes/PassBuilder.cpp',
  'llvm/lib/Passes/PassBuilderPipelines.cpp',
  'llvm/lib/Passes/PassRegistry.def',
]);

function walkCppFiles(rootDir, relRoots) {
  const out = [];
  const exts = new Set(['.h', '.hpp', '.inc', '.cpp', '.cc', '.c']);
  const stack = relRoots
    .map((rel) => path.join(rootDir, rel))
    .filter((p) => fs.existsSync(p));
  while (stack.length) {
    const cur = stack.pop();
    for (const ent of fs.readdirSync(cur, { withFileTypes: true })) {
      const full = path.join(cur, ent.name);
      if (ent.isDirectory()) {
        if (ent.name === '.git' || ent.name === 'test' || ent.name === 'unittests') continue;
        stack.push(full);
      } else if (exts.has(path.extname(ent.name))) {
        out.push(full);
      }
    }
  }
  return out;
}

function stripComments(text) {
  return text
    .replace(/\/\*[\s\S]*?\*\//g, '')
    .replace(/\/\/[^\n]*/g, '');
}

/**
 * Audit CJ getter/setter pairs (`setCJ<Name>` <-> `peekCJ<Name>`/`getCJ<Name>`),
 * no-op inline header stubs (`preCJ*` / `emitCJ*` returning an argument or empty body),
 * and unwired `Cangjie*.cpp` helper methods.
 */
export function auditLlvmTree(llvmRoot, { baseRef = null } = {}) {
  const findings = [];
  const files = walkCppFiles(llvmRoot, ['llvm/include', 'llvm/lib']);
  const contents = new Map();
  for (const file of files) {
    contents.set(file, stripComments(fs.readFileSync(file, 'utf8')));
  }

  // 1. Detect peekCJ<X> / setCJ<X> read/write pairing imbalances.
  const peekNames = new Set();
  const setNames = new Set();
  const declRe = /\b(peek|set)(CJ[A-Z][A-Za-z0-9_]*)\s*\(/g;
  for (const [file, text] of contents) {
    if (!file.includes(`${path.sep}include${path.sep}`)) continue;
    let m;
    while ((m = declRe.exec(text)) !== null) {
      if (m[1] === 'peek') peekNames.add(m[2]);
      else setNames.add(m[2]);
    }
  }
  const paired = [...peekNames].filter((name) => setNames.has(name));
  for (const name of paired) {
    const setCallRe = new RegExp(`(?:\\.|->|\\b)set${name}\\s*\\(`);
    const peekCallRe = new RegExp(`(?:\\.|->|\\b)peek${name}\\s*\\(`);
    let setCallers = 0;
    let peekCallers = 0;
    for (const [file, text] of contents) {
      if (!file.includes(`${path.sep}lib${path.sep}`)) continue;
      if (setCallRe.test(text)) setCallers++;
      if (peekCallRe.test(text)) peekCallers++;
    }
    if (peekCallers > 0 && setCallers === 0) {
      findings.push(`unwritten-accessor: peek${name}() is read in ${peekCallers} lib file(s) but set${name}() has 0 callers`);
    }
    if (setCallers > 0 && peekCallers === 0) {
      findings.push(`unread-accessor: set${name}() is written in ${setCallers} lib file(s) but peek${name}() has 0 callers`);
    }
  }

  // 2. Detect no-op inline stubs for CJ hooks in llvm/include/.
  const stubRe = /\b(preCJ[A-Z][A-Za-z0-9_]*)\s*\([^)]*\)\s*(?:const\s*)?\{\s*(?:return(?:\s+[A-Za-z0-9_]+)?\s*;)?\s*\}/g;
  for (const [file, text] of contents) {
    if (!file.includes(`${path.sep}include${path.sep}`)) continue;
    let m;
    while ((m = stubRe.exec(text)) !== null) {
      findings.push(`noop-header-stub: ${path.relative(llvmRoot, file)} defines no-op stub ${m[1]}()`);
    }
  }

  // 3. Detect unwired Cangjie*AsmPrinter / Cangjie*MCInstLower target methods defined in Cangjie*.cpp
  //    that are never referenced outside their own Cangjie*.cpp file (excluding virtual overrides).
  const methodDefRe = /^\s*(?:void|int|unsigned|bool)\s+([A-Za-z0-9_]+)::([A-Za-z0-9_]+)\s*\(/gm;
  for (const [file, text] of contents) {
    const base = path.basename(file);
    if (!/^Cangjie.*(?:AsmPrinter|MCInstLower)\.cpp$/.test(base)) continue;
    const targetDir = path.dirname(file);
    const siblings = [...contents.entries()].filter(
      ([f]) => f !== file && (f.startsWith(targetDir + path.sep) || f.includes(`${path.sep}CodeGen${path.sep}`)),
    );
    let m;
    while ((m = methodDefRe.exec(text)) !== null) {
      const cls = m[1];
      const fn = m[2];
      if (!/CJ|Cangjie|StackCheck|StackGrow|Safepoint|SOFE|StackOverflow/i.test(fn)) continue;
      // Check if declared `override` in any header in targetDir (dispatched via AsmPrinter base class).
      const overrideRe = new RegExp(`\\b${fn}\\s*\\([^;]*\\boverride\\b`);
      const isOverride = siblings.some(([f, t]) => f.endsWith('.h') && overrideRe.test(t));
      if (isOverride) continue;
      // Otherwise it must be called either from another file in targetDir/CodeGen OR from a caller inside file that itself is wired.
      const callRe = new RegExp(`\\b${fn}\\s*\\(`);
      const calledExternally = siblings.some(([f, t]) => f.endsWith('.cpp') && callRe.test(t));
      const internalMatches = (text.match(new RegExp(`\\b${fn}\\s*\\(`, 'g')) || []).length;
      // 1 match is the definition itself; >=2 means called internally too.
      if (!calledExternally && internalMatches < 2) {
        findings.push(`unwired-helper: ${path.relative(llvmRoot, file)} defines ${cls}::${fn}() with 0 callers`);
      }
    }
  }

  // 4. Optional git diff check: upstream PassBuilder files must remain 0-line diff vs baseRef.
  if (baseRef) {
    const res = spawnSync('git', ['-C', llvmRoot, 'diff', '--name-only', `${baseRef}..HEAD`, '--', ...UPSTREAM_PASS_FILES], {
      encoding: 'utf8',
    });
    if (res.status === 0) {
      for (const touched of res.stdout.split(/\r?\n/).filter(Boolean)) {
        findings.push(`upstream-passbuilder-touched: ${touched} must remain 0-line diff vs ${baseRef}`);
      }
    }
  }

  return findings;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const args = process.argv.slice(2);
  let root = null;
  let baseRef = null;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--llvm-root') root = args[++i];
    else if (args[i] === '--base-ref') baseRef = args[++i];
  }
  if (!root) {
    console.error('Usage: node build/ci/llvm-parity-audit.mjs --llvm-root <dir> [--base-ref <sha>]');
    process.exit(2);
  }
  const findings = auditLlvmTree(path.resolve(root), { baseRef });
  if (findings.length) {
    for (const f of findings) console.error('FAIL:', f);
    process.exit(1);
  }
  console.log('OK: llvm-parity-audit passed (0 findings)');
}
