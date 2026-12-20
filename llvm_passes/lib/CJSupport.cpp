#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/CJIntrinsics.h"
#include "llvm/Transforms/Scalar/CJFillMetadata.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/Module.h"
#include "llvm/ADT/StringSwitch.h"
#include "llvm/Support/CommandLine.h"
using namespace llvm;

bool llvm::isHandledGCPointerType(Type *T) { return isGCPointerType(T) || (T->isStructTy() && containsGCPtrType(T)); }
bool llvm::isMemoryContainsGCPtrType(Type *T) {
  // Opaque pointers carry no pointee type. Aggregate layouts are recovered
  // from site metadata by CJGCLiveAnalysis before this query is needed.
  return false;
}
Value *llvm::findMemoryBasePointer(Value *V) {
  Value *Cur = V;
  for (;;) {
    if (auto *GEP = dyn_cast<GetElementPtrInst>(Cur)) { Cur = GEP->getPointerOperand(); continue; }
    if (auto *CE = dyn_cast<ConstantExpr>(Cur)) { Cur = CE->getOperand(0); continue; }
    if (auto *Cast = dyn_cast<CastInst>(Cur)) {
      if (Cast->getOperand(0)->getType()->isPointerTy()) { Cur = Cast->getOperand(0); continue; }
    }
    if (auto *Freeze = dyn_cast<FreezeInst>(Cur)) { Cur = Freeze->getOperand(0); continue; }
    if (auto *II = dyn_cast<IntrinsicInst>(Cur)) {
      if (II->getIntrinsicID() == Intrinsic::ptrmask) { Cur = II->getArgOperand(0); continue; }
    }
    return Cur;
  }
}
bool llvm::isCJWriteBarrierIntrinsic(Intrinsic::ID ID) { return ID==Intrinsic::cj_gcwrite_ref||ID==Intrinsic::cj_gcwrite_struct||ID==Intrinsic::cj_gcwrite_static_ref||ID==Intrinsic::cj_gcwrite_static_struct||ID==Intrinsic::cj_array_copy_ref||ID==Intrinsic::cj_array_copy_struct; }
bool llvm::isCJReadBarrierIntrinsic(Intrinsic::ID ID) { return ID==Intrinsic::cj_gcread_ref||ID==Intrinsic::cj_gcread_struct||ID==Intrinsic::cj_gcread_static_ref||ID==Intrinsic::cj_gcread_static_struct; }
bool llvm::isCJMemcpyIntrinsic(Intrinsic::ID ID) { return ID==Intrinsic::memcpy||ID==Intrinsic::memset||ID==Intrinsic::memmove||ID==Intrinsic::cj_memset; }
bool llvm::isCJAtomicIntrinsic(Intrinsic::ID ID) { return ID==Intrinsic::cj_atomic_store||ID==Intrinsic::cj_atomic_load||ID==Intrinsic::cj_atomic_swap||ID==Intrinsic::cj_atomic_compare_swap; }
bool llvm::isSafepointCall(CallBase *CB) { return !CB->getCalledFunction() || !CB->getCalledFunction()->hasFnAttribute("gc-leaf-function"); }
bool llvm::isInt8AS1Pty(Type *T) { auto *P=dyn_cast<PointerType>(T); return P&&P->getAddressSpace()==1; }
bool llvm::isInt8AS0Pty(Value *V) { auto *P=dyn_cast<PointerType>(V->getType()); return P&&P->getAddressSpace()==0; }
Type *llvm::getUniqueActualType(Value *V) {
  Type *Common = nullptr;
  for (Value *U : V->users()) {
    auto *BC = dyn_cast<BitCastInst>(U);
    auto *PT = BC ? dyn_cast<PointerType>(BC->getDestTy()) : nullptr;
    Type *Pointee = PT ? getCJTypedPointeeType(PT) : nullptr;
    if (!Pointee) continue;
    if (!Common) Common = Pointee;
    else if (Common != Pointee) return nullptr;
  }
  return Common;
}
StructType *llvm::getLastStructTypeContain(Value *V) {
  if (auto *AI = dyn_cast<AllocaInst>(V->stripPointerCasts()))
    return dyn_cast<StructType>(AI->getAllocatedType());
  return nullptr;
}
void llvm::getAllStructTypes(Value *V, SmallSet<StructType *,8> &STs) {
  SmallVector<Value *, 8> Work{V};
  SmallPtrSet<Value *, 8> Seen;
  while (!Work.empty()) {
    Value *Cur = Work.pop_back_val();
    if (!Seen.insert(Cur).second) continue;
    if (auto *GEP = dyn_cast<GEPOperator>(Cur)) {
      if (auto *ST = dyn_cast<StructType>(GEP->getSourceElementType())) STs.insert(ST);
      Work.push_back(GEP->getPointerOperand());
    } else if (auto *BC = dyn_cast<BitCastInst>(Cur)) Work.push_back(BC->getOperand(0));
  }
}

namespace llvm {
cl::opt<bool> CangjieLTOPreOpt("cangjie-lto-pre-opt", cl::Hidden, cl::init(false));
cl::opt<bool> CJLTOOpt("cj-lto-opt", cl::Hidden, cl::init(false));
cl::opt<bool> CangjieJIT("cangjie-jit", cl::Hidden, cl::init(false));
}
