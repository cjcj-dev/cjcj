import fs from 'node:fs';
import path from 'node:path';
import { copyTree } from '../common.mjs';

// Compiler 29652e3e6f clones boundscheck at configure time unless third_party/boundscheck
// exists, and defines its targets even with CJC and CJDB disabled. The AST build compiles
// none of them, so its private source tree holds empty files under the names CMake needs.
// Prepare keeps the real checkout for LLVM and the debugger.
const BOUNDSCHECK_SOURCES = ['memset_s.c', 'snprintf_s.c', 'vsnprintf_s.c', 'secureprintoutput_a.c'];

export function stageCrossAstSource(compiler, dest) {
  copyTree(compiler, dest, {
    filter: file => path.basename(file) !== '.git' && file !== path.join(compiler, 'third_party/boundscheck'),
  });
  const placeholder = path.join(dest, 'third_party/boundscheck/src');
  fs.mkdirSync(placeholder, { recursive: true });
  for (const name of BOUNDSCHECK_SOURCES) fs.writeFileSync(path.join(placeholder, name), '');
}
