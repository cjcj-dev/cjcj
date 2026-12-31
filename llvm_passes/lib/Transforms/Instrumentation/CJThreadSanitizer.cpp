#include "cjcj/Transforms/Instrumentation/CJThreadSanitizer.h"

#include "cjcj/CJSupport.h"
#include "llvm/IR/CJIntrinsics.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/Module.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"

using namespace llvm;

namespace cjcj {
namespace {

static constexpr StringLiteral InstrumentedMD = "cj.tsan.instrumented";

static bool isCangjieFunction(const Function &F) {
  return F.hasGC() && F.getGC() == "cangjie";
}

static bool isRaceableAddress(const Value *V) {
  if (!V)
    return false;
  if (auto *PT = dyn_cast<PointerType>(V->getType()))
    if (PT->getAddressSpace() == 1)
      return true;
  if (isa<GlobalVariable>(V) || isa<GlobalAlias>(V) || isa<ConstantExpr>(V))
    return true;

  auto *I = dyn_cast<Instruction>(V);
  if (!I || I->getNumOperands() == 0)
    return false;
  if (isa<BitCastInst, AddrSpaceCastInst, IntToPtrInst, PtrToIntInst,
          TruncInst>(I))
    return isRaceableAddress(I->getOperand(0));
  if (auto *GEP = dyn_cast<GetElementPtrInst>(I))
    return GEP->getPointerAddressSpace() == 1 ||
           isRaceableAddress(GEP->getPointerOperand());
  return false;
}

static bool isAlreadyInstrumented(const Instruction &I) {
  return I.getMetadata(InstrumentedMD) != nullptr;
}

static void markGenerated(CallBase &Call) {
  Call.setMetadata(InstrumentedMD, MDNode::get(Call.getContext(), {}));
  Call.setCallingConv(CallingConv::C);
}

static FunctionCallee getHook(Module &M, StringRef Name, Type *SizeTy) {
  LLVMContext &C = M.getContext();
  auto *I8Ptr = PointerType::get(C, 0);
  auto *Ty = FunctionType::get(Type::getVoidTy(C), {I8Ptr, SizeTy}, false);
  return M.getOrInsertFunction(Name, Ty);
}

static Value *castToI8(IRBuilder<> &B, Value *V) {
  return B.CreatePointerCast(V, PointerType::get(B.getContext(), 0));
}

static void instrumentAccess(Module &M, Instruction &I, Value *Address,
                             uint64_t Bytes, bool IsWrite) {
  IRBuilder<> B(&I);
  auto Hook = getHook(M, IsWrite ? "CJ_MCC_TsanWriteMemory"
                                : "CJ_MCC_TsanReadMemory",
                     B.getInt64Ty());
  auto *Call = B.CreateCall(Hook, {castToI8(B, Address), B.getInt64(Bytes)});
  markGenerated(*Call);
}

static bool instrumentMemoryInstruction(Module &M, Instruction &I) {
  Value *Address = nullptr;
  bool IsWrite = false;
  Type *AccessTy = nullptr;
  if (auto *SI = dyn_cast<StoreInst>(&I)) {
    Address = SI->getPointerOperand();
    IsWrite = true;
    AccessTy = SI->getValueOperand()->getType();
  } else if (auto *LI = dyn_cast<LoadInst>(&I)) {
    Address = LI->getPointerOperand();
    AccessTy = LI->getType();
  } else {
    return false;
  }
  if (!isRaceableAddress(Address))
    return false;

  const DataLayout &DL = M.getDataLayout();
  uint64_t Bytes = DL.getTypeStoreSize(AccessTy);
  if (Bytes == 0)
    return false;
  instrumentAccess(M, I, Address, Bytes, IsWrite);
  I.setMetadata(InstrumentedMD, MDNode::get(I.getContext(), {}));
  return true;
}

static bool instrumentMemIntrinsic(Module &M, MemIntrinsic &MI) {
  Value *WriteAddress = nullptr;
  Value *ReadAddress = nullptr;
  if (auto *MS = dyn_cast<MemSetInst>(&MI)) {
    WriteAddress = MS->getRawDest();
  } else if (auto *MT = dyn_cast<MemTransferInst>(&MI)) {
    WriteAddress = MT->getRawDest();
    ReadAddress = MT->getRawSource();
  }
  if (!WriteAddress && !ReadAddress)
    return false;

  IRBuilder<> B(&MI);
  auto emit = [&](Value *Address, StringRef Name) {
    if (!isRaceableAddress(Address))
      return;
    auto Hook = getHook(M, Name, B.getInt64Ty());
    auto *Call = B.CreateCall(Hook, {castToI8(B, Address),
                                     B.CreateZExtOrTrunc(MI.getLength(),
                                                         B.getInt64Ty())});
    markGenerated(*Call);
  };
  emit(WriteAddress, "CJ_MCC_TsanWriteMemoryRange");
  emit(ReadAddress, "CJ_MCC_TsanReadMemoryRange");
  MI.setMetadata(InstrumentedMD, MDNode::get(MI.getContext(), {}));
  return true;
}

// All four CJ atomic intrinsics operate on managed references. Keep the
// operation and its memory orders intact for GC barrier lowering. Only the
// slot address crosses the native instrumentation boundary.
static void instrumentAtomic(Module &M, CallInst &CI) {
  using namespace cangjie;
  const uint64_t Bytes = M.getDataLayout().getPointerSize(1);
  auto Report = [&](unsigned Field, bool IsWrite) {
    instrumentAccess(M, CI, CI.getArgOperand(Field), Bytes, IsWrite);
  };
  switch (CI.getIntrinsicID()) {
  case Intrinsic::cj_atomic_load:
    Report(AtomicLoad::Field, false);
    break;
  case Intrinsic::cj_atomic_store:
    Report(AtomicStore::Field, true);
    break;
  case Intrinsic::cj_atomic_swap:
    Report(AtomicSwap::Field, false);
    Report(AtomicSwap::Field, true);
    break;
  case Intrinsic::cj_atomic_compare_swap: {
    Report(AtomicCompareSwap::Field, false);
    // A failed comparison is only a read.
    auto *Then = SplitBlockAndInsertIfThen(&CI, CI.getNextNode(), false);
    instrumentAccess(M, *Then, CI.getArgOperand(AtomicCompareSwap::Field),
                     Bytes, true);
    break;
  }
  default:
    llvm_unreachable("unexpected CJ atomic");
  }
  CI.setMetadata(InstrumentedMD, MDNode::get(CI.getContext(), {}));
}

} // namespace

PreservedAnalyses CJThreadSanitizerPass::run(Module &M,
                                             ModuleAnalysisManager &) {
  bool Changed = false;
  SmallVector<CallInst *, 16> Atomics;
  for (Function &F : M) {
    if (!isCangjieFunction(F) || F.isDeclaration())
      continue;
    for (Instruction &I : instructions(F)) {
      if (auto *CI = dyn_cast<CallInst>(&I)) {
        if (auto *II = dyn_cast<IntrinsicInst>(CI);
            II && isCJAtomicIntrinsic(II->getIntrinsicID()) &&
            !isAlreadyInstrumented(*II))
          Atomics.push_back(CI);
        continue;
      }
      if (isAlreadyInstrumented(I))
        continue;
      if (auto *MI = dyn_cast<MemIntrinsic>(&I))
        Changed |= instrumentMemIntrinsic(M, *MI);
      else
        Changed |= instrumentMemoryInstruction(M, I);
    }
  }
  for (CallInst *CI : Atomics)
    instrumentAtomic(M, *CI);
  return Changed || !Atomics.empty() ? PreservedAnalyses::none()
                                     : PreservedAnalyses::all();
}

} // namespace cjcj
