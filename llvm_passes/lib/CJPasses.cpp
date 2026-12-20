#include "llvm/Transforms/Scalar/CJPasses.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Statepoint.h"
#include <iterator>
#include <optional>
using namespace llvm;

PreservedAnalyses PlaceSafepoints::run(Module &, ModuleAnalysisManager &) const {
  // LLVM 21 keeps the generic pass available, but its GC-strategy registry does
  // not know the Cangjie strategy. Cangjie call rewriting is therefore handled
  // by CJRewriteStatepoint below.
  return PreservedAnalyses::all();
}

PreservedAnalyses CJRewriteStatepoint::run(Module &M, ModuleAnalysisManager &) const {
  bool Changed = false;
  for (Function &F : M) {
    if (F.isDeclaration() || F.empty() || F.getGC() != "cangjie")
      continue;
    SmallVector<CallInst *, 16> Calls;
    for (BasicBlock &BB : F)
      for (Instruction &I : BB)
        if (auto *CI = dyn_cast<CallInst>(&I)) {
          if (CI->getIntrinsicID() != Intrinsic::not_intrinsic &&
              CI->getIntrinsicID() != Intrinsic::experimental_gc_statepoint)
            continue;
          if (CI->getIntrinsicID() == Intrinsic::experimental_gc_statepoint)
            continue;
          if (CI->getCalledFunction() &&
              CI->getCalledFunction()->getName().starts_with("llvm."))
            continue;
          Calls.push_back(CI);
        }
    for (CallInst *CI : Calls) {
      IRBuilder<> B(CI);
      SmallVector<Value *, 8> Args(CI->args());
      SmallVector<Value *, 8> GCArgs;
      for (Value *Arg : Args)
        if (Arg->getType()->isPointerTy() &&
            cast<PointerType>(Arg->getType())->getAddressSpace() == 1)
          GCArgs.push_back(Arg);
      FunctionCallee Callee(CI->getFunctionType(), CI->getCalledOperand());
      CallInst *SP = B.CreateGCStatepointCall(
          0, 0, Callee, Args, std::nullopt, GCArgs, CI->getName() + ".statepoint");
      SP->setCallingConv(CI->getCallingConv());
      IRBuilder<> After(SP->getParent(), std::next(BasicBlock::iterator(SP)));
      if (!CI->getType()->isVoidTy()) {
        CallInst *Result = After.CreateGCResult(SP, CI->getType(), CI->getName());
        CI->replaceAllUsesWith(Result);
      }
      for (unsigned I = 0; I < GCArgs.size(); ++I) {
        Value *Old = GCArgs[I];
        CallInst *Reloc = After.CreateGCRelocate(SP, I, I, Old->getType(),
                                                  Old->getName() + ".relocated");
        SmallVector<Use *, 8> Uses;
        for (Use &U : Old->uses())
          if (U.getUser() != SP && U.getUser() != Reloc)
            Uses.push_back(&U);
        for (Use *U : Uses)
          U->set(Reloc);
      }
      CI->eraseFromParent();
      Changed = true;
    }
  }
  return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
}
