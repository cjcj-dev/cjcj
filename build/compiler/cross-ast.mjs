import fs from 'node:fs';
import path from 'node:path';
import { copyTree } from '../common.mjs';

// Compiler 29652e3e6f clones boundscheck at configure time even with CJC and CJDB
// disabled. Omit its download and install rules only in the AST build's private
// source tree. Prepare needs the unmodified compiler for LLVM and the debugger.
export function stageCrossAstSource(compiler, dest) {
  copyTree(compiler, dest, {
    filter: file => path.basename(file) !== '.git' && file !== path.join(compiler, 'third_party/boundscheck'),
  });
  const file = path.join(dest, 'CMakeLists.txt');
  const original = fs.readFileSync(file, 'utf8');
  if (!/boundscheck/i.test(original)) return;

  let ast = original.replaceAll('\r\n', '\n');
  function omitBlock(start, end) {
    const from = ast.indexOf(start);
    const to = ast.indexOf(end, from);
    if (from < 0 || to < 0) throw Error('Unrecognized compiler boundscheck rules in ' + file);
    ast = ast.slice(0, from) + ast.slice(to + end.length);
  }
  omitBlock('if(NOT EXISTS ${BOUNDSCHECK})', '${BOUNDSCHECK}/CMakeLists.txt\n    COPYONLY\n)');
  omitBlock('if(CANGJIE_CODEGEN_CJNATIVE_BACKEND)\n    add_subdirectory(third_party/boundscheck)', '\nendif()');
  fs.writeFileSync(file, ast);
}
