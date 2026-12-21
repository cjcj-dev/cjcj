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

  // 1. Detect CJ/Cangjie read/write accessor pairing imbalances:
  //    - peekCJ<X> / setCJ<X> (e.g. peekCJStackSize <-> setCJStackSize)
  //    - addCJ<X> / getCJ<X> (e.g. addCJReturnRootReg <-> getCJReturnRootRegs)
  //    - set<X>Cangjie<Y> / need<X>Cangjie<Y> or get<X>Cangjie<Y> (e.g. setNeedCangjieReloadSP <-> needCangjieReloadSP)
  const accessors = new Map(); // stem -> { writers: Set<string>, readers: Set<string> }
  const ensureStem = (stem) => {
    if (!accessors.has(stem)) accessors.set(stem, { writers: new Set(), readers: new Set() });
    return accessors.get(stem);
  };
  const pairPatterns = [
    { re: /\b(set)(CJ[A-Z][A-Za-z0-9_]*)\s*\(/g, role: 'writers', stemOf: (m) => m[2].replace(/s$/, '') },
    { re: /\b(add)(CJ[A-Z][A-Za-z0-9_]*)\s*\(/g, role: 'writers', stemOf: (m) => m[2].replace(/s$/, '') },
    { re: /\b(peek)(CJ[A-Z][A-Za-z0-9_]*)\s*\(/g, role: 'readers', stemOf: (m) => m[2].replace(/s$/, '') },
    { re: /\b(get)(CJ[A-Z][A-Za-z0-9_]*)\s*\(/g, role: 'readers', stemOf: (m) => m[2].replace(/s$/, '') },
    { re: /\b(set)(NeedCangjie[A-Z][A-Za-z0-9_]*)\s*\(/g, role: 'writers', stemOf: (m) => m[2] },
    { re: /\b(need)(Cangjie[A-Z][A-Za-z0-9_]*)\s*\(/g, role: 'readers', stemOf: (m) => 'Need' + m[2] },
  ];
  for (const [file, text] of contents) {
    if (!file.includes(`${path.sep}include${path.sep}`) && !file.endsWith('.h')) continue;
    for (const { re, role, stemOf } of pairPatterns) {
      re.lastIndex = 0;
      let m;
      while ((m = re.exec(text)) !== null) {
        ensureStem(stemOf(m))[role].add(m[1] + m[2]);
      }
    }
  }
  for (const [stem, { writers, readers }] of accessors) {
    if (writers.size === 0 || readers.size === 0) continue;
    const countCallers = (names) => {
      let count = 0;
      const callRes = [...names].map((n) => new RegExp(`(?:\\.|->|\\b)${n}\\s*\\(`));
      // Definition lines in headers have a return type right before the identifier (e.g. `int getCJFoo(`).
      const defLineRes = [...names].map((n) => new RegExp(`\\b(?:void|bool|int|unsigned|uint64_t|int64_t|const\\s+[\\w:<>&*]+|[A-Z][\\w:<>&*]*\\s*[*&]?)\\s+${n}\\s*\\(`));
      for (const [file, text] of contents) {
        if (!file.includes(`${path.sep}lib${path.sep}`)) continue;
        if (!file.endsWith('.h')) {
          if (callRes.some((r) => r.test(text))) count++;
        } else {
          // For header files, count only non-definition call sites (e.g. inline helper methods).
          const hasCall = text.split(/\r?\n/).some(
            (line) => callRes.some((r) => r.test(line)) && !defLineRes.some((d) => d.test(line)),
          );
          if (hasCall) count++;
        }
      }
      return count;
    };
    const wCount = countCallers(writers);
    const rCount = countCallers(readers);
    if (rCount > 0 && wCount === 0) {
      findings.push(
        `unwritten-accessor: ${[...readers].join('/')}() is read in ${rCount} lib file(s) but ${[...writers].join('/')}() has 0 callers`,
      );
    }
    if (wCount > 0 && rCount === 0) {
      // Allow direct member reads of the backing field inside the owning class header
      // (e.g. `CJMachOPCContextFrameIdx` read directly in AArch64MachineFunctionInfo.h).
      const fieldRe = new RegExp(`\\b${stem}\\b`);
      const fieldReadInHeader = [...contents.entries()].some(([file, text]) => {
        if (!file.endsWith('.h')) return false;
        const hits = text.split(/\r?\n/).filter(
          (line) => fieldRe.test(line) && !/=\s*std::numeric_limits|=\s*0\b|=\s*false\b/.test(line) &&
            !new RegExp(`\\b(?:set|add|get|peek|need)${stem}`).test(line),
        );
        return hits.length > 0;
      });
      if (!fieldReadInHeader) {
        findings.push(
          `unread-accessor: ${[...writers].join('/')}() is written in ${wCount} lib file(s) but ${[...readers].join('/')}() has 0 callers`,
        );
      }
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
