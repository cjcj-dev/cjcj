//===- CJBoolSlotOpt.cpp - Promote Bool slots of local aggregates ---------===//
//
// Codegen reads and writes Bool fields as i1. When an aggregate that holds one
// is copied, SROA splits the copy into i8 pieces, and it cannot forward an i1
// store to an i8 load. The slot then stays in memory and hides a constant flag,
// such as the bound flags of a Range literal, from the optimizer.
//
// Both types occupy one byte, and an i1 store already writes 0 or 1 to all of
// it. This pass therefore changes only the access width. The layout of the
// aggregate, and with it the C ABI and TypeInfo, stays as it is.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJBoolSlotOpt.h"

#include "llvm/ADT/STLExtras.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/Transforms/Scalar/SROA.h"

using namespace llvm;

// Collects the i1 accesses of AI. Returns false unless AI also has accesses of
// another width and every use is one that SROA can rewrite. SROA has already
// promoted the slots that are only accessed as i1, and memory that escapes or
// lives elsewhere keeps its accesses.
static bool collectFlagAccesses(AllocaInst &AI,
                                SmallVectorImpl<Instruction *> &Flags) {
  bool HasOtherWidth = false;
  SmallVector<Value *, 8> Worklist{&AI};
  while (!Worklist.empty()) {
    Value *Pointer = Worklist.pop_back_val();
    for (User *U : Pointer->users()) {
      Type *AccessTy = nullptr;
      if (auto *GEP = dyn_cast<GetElementPtrInst>(U)) {
        if (!GEP->hasAllConstantIndices())
          return false;
        Worklist.push_back(GEP);
        continue;
      }
      if (auto *LI = dyn_cast<LoadInst>(U)) {
        if (!LI->isSimple())
          return false;
        AccessTy = LI->getType();
      } else if (auto *SI = dyn_cast<StoreInst>(U)) {
        if (!SI->isSimple() || SI->getValueOperand() == Pointer)
          return false;
        AccessTy = SI->getValueOperand()->getType();
      } else if (auto *MI = dyn_cast<MemIntrinsic>(U)) {
        if (MI->isVolatile())
          return false;
      } else if (auto *II = dyn_cast<IntrinsicInst>(U);
                 !II || !II->isLifetimeStartOrEnd()) {
        return false;
      } else {
        continue;
      }
      if (AccessTy && AccessTy->isIntegerTy(1))
        Flags.push_back(cast<Instruction>(U));
      else
        HasOtherWidth = true;
    }
  }
  return HasOtherWidth && !Flags.empty();
}

static void widenAccess(Instruction *I) {
  IRBuilder<> Builder(I);
  if (auto *SI = dyn_cast<StoreInst>(I)) {
    Value *Byte =
        Builder.CreateZExt(SI->getValueOperand(), Builder.getInt8Ty());
    StoreInst *Wide = Builder.CreateAlignedStore(Byte, SI->getPointerOperand(),
                                                 SI->getAlign());
    Wide->copyMetadata(*SI);
  } else {
    auto *LI = cast<LoadInst>(I);
    LoadInst *Wide = Builder.CreateAlignedLoad(
        Builder.getInt8Ty(), LI->getPointerOperand(), LI->getAlign());
    // Value metadata such as !range describes an i1.
    Wide->setAAMetadata(LI->getAAMetadata());
    Value *Flag = Builder.CreateTrunc(Wide, LI->getType());
    Flag->takeName(LI);
    LI->replaceAllUsesWith(Flag);
  }
  I->eraseFromParent();
}

PreservedAnalyses CJBoolSlotOpt::run(Function &F,
                                     FunctionAnalysisManager &AM) const {
  SmallVector<Instruction *, 16> Flags;
  for (Instruction &I : instructions(F)) {
    auto *AI = dyn_cast<AllocaInst>(&I);
    if (!AI)
      continue;
    SmallVector<Instruction *, 8> SlotFlags;
    if (collectFlagAccesses(*AI, SlotFlags))
      append_range(Flags, SlotFlags);
  }
  if (Flags.empty())
    return PreservedAnalyses::all();
  for (Instruction *I : Flags)
    widenAccess(I);
  SROAPass(SROAOptions::PreserveCFG).run(F, AM);
  PreservedAnalyses PA;
  PA.preserveSet<CFGAnalyses>();
  return PA;
}
