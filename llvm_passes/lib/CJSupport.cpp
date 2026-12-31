#include "cjcj/CJSupport.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/CJIntrinsics.h"
#include "cjcj/Transforms/Scalar/CJFillMetadata.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/Module.h"
#include "llvm/ADT/StringSwitch.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Transforms/Utils/Local.h"
using namespace llvm;

bool llvm::isHandledGCPointerType(Type *T) { return isGCPointerType(T) || (T->isStructTy() && containsGCPtrType(T)); }

bool llvm::containsGCVector(Type *Ty) {
  if (auto *ST = dyn_cast<StructType>(Ty))
    return llvm::any_of(ST->elements(), containsGCVector);
  if (auto *AT = dyn_cast<ArrayType>(Ty))
    return containsGCVector(AT->getElementType());
  return Ty->isVectorTy() && isGCPointerType(Ty->getScalarType());
}

bool llvm::isMemoryContainsGCPtrType(Type *) {
  // Opaque pointers carry no pointee type. Aggregate layouts are recovered
  // from site metadata by CJGCLiveAnalysis before this query is needed.
  return false;
}

Align llvm::getBarrierCopyAlign(Value *Ptr, const Instruction *CxtI) {
  const Module &M = *CxtI->getModule();
  const DataLayout &DL = M.getDataLayout();
  // The struct and array barriers copy reference-carrying aggregates. With
  // 8-byte references those are 8-byte aligned.
  if (!Triple(M.getTargetTriple()).isWasm() && DL.getPointerSize(1) >= 8)
    return Align(8);
  // A 32-bit aggregate can be aligned to 4 bytes or less, and a field can sit at
  // any multiple of that. Promise only what the pointer itself proves.
  APInt Offset(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
  const Value *Base = Ptr->stripAndAccumulateConstantOffsets(
      DL, Offset, /*AllowNonInbounds=*/true);
  if (const auto *AI = dyn_cast<AllocaInst>(Base))
    return commonAlignment(AI->getAlign(),
                           static_cast<uint64_t>(Offset.getSExtValue()));
  return getKnownAlignment(Ptr, DL, CxtI);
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
namespace llvm {
// The cjc driver passes --cangjie-lto to the pre-link optimizer (ToolOptions.cj).
cl::opt<bool> CangjieLTOPreOpt("cangjie-lto", cl::Hidden, cl::init(false));
// Passed by the driver for LTO builds that neither link std.reflect nor keep
// reflection. Accepted so the option parse matches the driver; reflection
// metadata is still kept, which is the conservative behaviour.
cl::opt<bool> CJDisableLTOReflection("cj-disable-lto-reflection", cl::Hidden, cl::init(false));
cl::opt<bool> CJLTOOpt("cj-lto-opt", cl::Hidden, cl::init(false));
}
