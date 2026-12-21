import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { auditLlvmTree } from '../../build/ci/llvm-parity-audit.mjs';

function makeTree(t, files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cjcj-llvm-audit-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  for (const [rel, content] of Object.entries(files)) {
    const full = path.join(dir, rel);
    fs.mkdirSync(path.dirname(full), { recursive: true });
    fs.writeFileSync(full, content);
  }
  return dir;
}

test('llvm-parity-audit passes on a properly wired CJ tree', (t) => {
  const root = makeTree(t, {
    'llvm/include/llvm/CodeGen/MachineInstr.h':
      'unsigned peekCJStackSize() const { return CJStackSize; }\nvoid setCJStackSize(uint64_t S) { CJStackSize = S; }\n',
    'llvm/include/llvm/CodeGen/TargetFrameLowering.h':
      'MachineBasicBlock::iterator preCJStackCheck(MachineFunction &MF, MachineBasicBlock::iterator P, int32_t S) const;\n',
    'llvm/lib/CodeGen/TargetFrameLoweringImpl.cpp':
      'void f(MachineInstr *MI) { MI->setCJStackSize(32); }\n',
    'llvm/lib/Target/X86/CangjieX86MCInstLower.cpp':
      'void X86AsmPrinter::emitCJFoo(const MachineInstr &MI) { unsigned x = MI.peekCJStackSize(); (void)x; }\n',
    'llvm/lib/Target/X86/X86MCInstLower.cpp':
      'void X86AsmPrinter::Lower(const MachineInstr &MI) { emitCJFoo(MI); }\n',
  });
  assert.deepEqual(auditLlvmTree(root), []);
});

test('llvm-parity-audit catches unwritten peekCJStackSize, no-op preCJStackCheck stub, and unwired helper', (t) => {
  const root = makeTree(t, {
    'llvm/include/llvm/CodeGen/MachineInstr.h':
      'unsigned peekCJStackSize() const { return CJStackSize; }\nvoid setCJStackSize(uint64_t S) { CJStackSize = S; }\n',
    'llvm/include/llvm/CodeGen/TargetFrameLowering.h':
      'virtual MachineBasicBlock::iterator preCJStackCheck(MachineFunction &, MachineBasicBlock::iterator InsertPos, int32_t) const { return InsertPos; }\n',
    'llvm/lib/Target/AArch64/CangjieAArch64AsmPrinter.cpp':
      'void AArch64AsmPrinter::emitCJSafepointInlineCheck(const MachineInstr &MI) { unsigned x = MI.peekCJStackSize(); (void)x; }\n',
    'llvm/lib/Target/AArch64/AArch64AsmPrinter.cpp':
      'void AArch64AsmPrinter::LowerSTATEPOINT() {}\n',
    'llvm/lib/Target/X86/X86MachineFunctionInfo.h':
      'void setNeedCangjieReloadSP(bool V) { Need = V; }\nbool needCangjieReloadSP() const { return Need; }\nvoid addCJReturnRootReg(unsigned R) { Regs.push_back(R); }\nconst int *getCJReturnRootRegs() const { return nullptr; }\n',
    'llvm/lib/Target/X86/X86FrameLowering.cpp':
      'void f(X86MachineFunctionInfo *FI) { if (FI->needCangjieReloadSP()) (void)FI->getCJReturnRootRegs(); }\n',
  });
  const findings = auditLlvmTree(root);
  assert.ok(findings.some((f) => f.includes('unwritten-accessor: peekCJStackSize()')), findings.join('\n'));
  assert.ok(findings.some((f) => f.includes('unwritten-accessor: needCangjieReloadSP()')), findings.join('\n'));
  assert.ok(findings.some((f) => f.includes('unwritten-accessor: getCJReturnRootRegs()')), findings.join('\n'));
  assert.ok(findings.some((f) => f.includes('noop-header-stub:') && f.includes('preCJStackCheck()')), findings.join('\n'));
  assert.ok(findings.some((f) => f.includes('unwired-helper:') && f.includes('emitCJSafepointInlineCheck()')), findings.join('\n'));
});
