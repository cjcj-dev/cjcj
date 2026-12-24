#include "cjcj/Transforms/Instrumentation/CJThreadSanitizer.h"

#include "cjcj/CJSupport.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/Module.h"
#include "llvm/ADT/SmallString.h"
#include "llvm/Support/MathExtras.h"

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
  IRBuilder<> B(&I);
  auto Hook = getHook(M, IsWrite ? "CJ_MCC_TsanWriteMemory"
                                : "CJ_MCC_TsanReadMemory",
                     B.getInt64Ty());
  auto *Call = B.CreateCall(Hook, {castToI8(B, Address), B.getInt64(Bytes)});
  markGenerated(*Call);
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

static FunctionCallee getAtomic(Module &M, unsigned Bits, StringRef Suffix,
                                Type *Result, ArrayRef<Type *> Params) {
  SmallString<64> Name("__tsan_atomic");
  Name += Twine(Bits).str();
  Name += Suffix;
  auto *FT = FunctionType::get(Result, Params, false);
  return M.getOrInsertFunction(Name, FT);
}

static Value *castAtomicValue(IRBuilder<> &B, Value *V, Type *Ty) {
  if (V->getType() == Ty)
    return V;
  if (V->getType()->isPointerTy() || Ty->isPointerTy())
    return B.CreateBitOrPointerCast(V, Ty);
  return B.CreateIntCast(V, Ty, false);
}

static bool rewriteAtomic(Module &M, CallInst &CI) {
  auto *II = dyn_cast<IntrinsicInst>(&CI);
  if (!II || !isCJAtomicIntrinsic(II->getIntrinsicID()))
    return false;
  LLVMContext &C = M.getContext();
  IRBuilder<> B(&CI);
  Type *ValueTy = nullptr;
  Value *Address = nullptr;
  unsigned Bits = 0;
  auto order = [&](Value *V) { return castAtomicValue(B, V, B.getInt32Ty()); };

  switch (II->getIntrinsicID()) {
  case Intrinsic::cj_atomic_load: {
    ValueTy = CI.getType();
    Address = CI.getArgOperand(1);
    Bits = M.getDataLayout().getTypeStoreSizeInBits(ValueTy);
    auto *IntTy = IntegerType::get(C, Bits);
    // The __tsan_atomic* ABI takes a native AS0 pointer. Managed AS1 pointers
    // are explicitly cast at the boundary so the declaration has the runtime
    // ABI type rather than inheriting Cangjie's managed address space.
    auto *PtrTy = PointerType::get(C, 0);
    auto Callee = getAtomic(M, Bits, "_load", IntTy,
                            {PtrTy, B.getInt32Ty()});
    auto *Call = B.CreateCall(Callee, {castAtomicValue(B, Address, PtrTy),
                                       order(CI.getArgOperand(2))});
    markGenerated(*Call);
    CI.replaceAllUsesWith(castAtomicValue(B, Call, ValueTy));
    CI.eraseFromParent();
    return true;
  }
  case Intrinsic::cj_atomic_store:
  case Intrinsic::cj_atomic_swap: {
    Value *Val = CI.getArgOperand(0);
    ValueTy = Val->getType();
    Address = CI.getArgOperand(2);
    Bits = M.getDataLayout().getTypeStoreSizeInBits(ValueTy);
    auto *IntTy = IntegerType::get(C, Bits);
    auto *PtrTy = PointerType::get(C, 0);
    if (II->getIntrinsicID() == Intrinsic::cj_atomic_store) {
      auto Callee = getAtomic(M, Bits, "_store", Type::getVoidTy(C),
                              {PtrTy, IntTy, B.getInt32Ty()});
      auto *Call = B.CreateCall(Callee,
                                {castAtomicValue(B, Address, PtrTy),
                                 castAtomicValue(B, Val, IntTy),
                                 order(CI.getArgOperand(3))});
      markGenerated(*Call);
      CI.replaceAllUsesWith(Call);
    } else {
      auto Callee = getAtomic(M, Bits, "_exchange", IntTy,
                              {PtrTy, IntTy, B.getInt32Ty()});
      auto *Call = B.CreateCall(Callee,
                                {castAtomicValue(B, Address, PtrTy),
                                 castAtomicValue(B, Val, IntTy),
                                 order(CI.getArgOperand(3))});
      markGenerated(*Call);
      CI.replaceAllUsesWith(castAtomicValue(B, Call, ValueTy));
    }
    CI.eraseFromParent();
    return true;
  }
  case Intrinsic::cj_atomic_compare_swap: {
    Value *Compare = CI.getArgOperand(0);
    Value *NewValue = CI.getArgOperand(1);
    Address = CI.getArgOperand(3);
    ValueTy = NewValue->getType();
    Bits = M.getDataLayout().getTypeStoreSizeInBits(ValueTy);
    auto *IntTy = IntegerType::get(C, Bits);
    auto *PtrTy = PointerType::get(C, 0);
    auto Callee = getAtomic(M, Bits, "_compare_exchange_val", IntTy,
                            {PtrTy, IntTy, IntTy, B.getInt32Ty(), B.getInt32Ty()});
    auto *Call = B.CreateCall(Callee,
                              {castAtomicValue(B, Address, PtrTy),
                               castAtomicValue(B, Compare, IntTy),
                               castAtomicValue(B, NewValue, IntTy),
                               order(CI.getArgOperand(4)),
                               order(CI.getArgOperand(5))});
    markGenerated(*Call);
    Value *Old = castAtomicValue(B, Call, ValueTy);
    Value *Success = B.CreateICmpEQ(Old, Compare);
    if (auto *ST = dyn_cast<StructType>(CI.getType())) {
      Value *Result = UndefValue::get(ST);
      Result = B.CreateInsertValue(Result, Old, {0});
      Result = B.CreateInsertValue(Result, Success, {1});
      CI.replaceAllUsesWith(Result);
    } else {
      CI.replaceAllUsesWith(Success);
    }
    CI.eraseFromParent();
    return true;
  }
  default:
    return false;
  }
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
            II && isCJAtomicIntrinsic(II->getIntrinsicID()))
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
    if (CI->getParent())
      Changed |= rewriteAtomic(M, *CI);
  return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
}

} // namespace cjcj
