#ifndef CJCJ_FRESH_ALLOC_H
#define CJCJ_FRESH_ALLOC_H

#include "llvm/ADT/STLExtras.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/IR/Instructions.h"

namespace llvm {
// For a forward scan along single-predecessor edges. Pointer-only underlying
// object queries lose provenance across aggregates, vectors and integers.
// Propagate through every pure SSA operation (including PHIs, casts, GEPs,
// insert/extract, select and integer arithmetic). The caller models memory
// operations and stops at escapes, so loads cannot recover a published alias.
class CJFreshAlloc {
  SmallPtrSet<const Value *, 16> Derived;

public:
  explicit CJFreshAlloc(const Value *Alloc) { Derived.insert(Alloc); }

  bool contains(const Value *V) const { return Derived.contains(V); }

  bool touches(const Instruction &I) const {
    return llvm::any_of(I.operands(), [&](const Value *V) { return contains(V); });
  }

  void track(const Instruction &I) {
    if (!I.getType()->isVoidTy() && !isa<CallBase>(I) &&
        !I.mayReadOrWriteMemory() && touches(I))
      Derived.insert(&I);
  }
};
} // namespace llvm

#endif
