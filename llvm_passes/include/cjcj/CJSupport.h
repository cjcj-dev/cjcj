#ifndef CJCJ_SUPPORT_H
#define CJCJ_SUPPORT_H

#include "llvm/ADT/SmallSet.h"
#include "llvm/IR/InstrTypes.h"
#include "llvm/Support/Alignment.h"

namespace llvm {
bool isHandledGCPointerType(Type *T);
bool containsGCVector(Type *Ty);
bool isMemoryContainsGCPtrType(Type *T);
Value *findMemoryBasePointer(Value *V);
bool isCJWriteBarrierIntrinsic(Intrinsic::ID ID);
bool isCJReadBarrierIntrinsic(Intrinsic::ID ID);
bool isCJMemcpyIntrinsic(Intrinsic::ID ID);
bool isCJAtomicIntrinsic(Intrinsic::ID ID);
bool isSafepointCall(CallBase *CB);
bool isInt8AS1Pty(Type *T);
bool isInt8AS0Pty(Value *V);

/// Alignment that may be promised for one operand of the plain copy replacing
/// a struct or array barrier. \p CxtI is the barrier being replaced.
Align getBarrierCopyAlign(Value *Ptr, const Instruction *CxtI);
}

#endif
