//===- CJInstanceOfOpt.cpp --------------------------------------*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// This pass mainly implements the generic intrinsics optimization of cangjie.
//
//===----------------------------------------------------------------------===//

#include "llvm/CodeGen/CangjieRuntimeLayout.h"
#include "cjcj/CJSupport.h"
#include "cjcj/Transforms/Scalar/CJGenericIntrinsicOpt.h"

#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/DenseMap.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/AssumptionCache.h"
#include "llvm/Analysis/CFG.h"
#include "llvm/Analysis/InlineCost.h"
#include "llvm/Analysis/MemoryLocation.h"
#include "llvm/Analysis/MemorySSAUpdater.h"
#include "llvm/Analysis/PostDominators.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/Analysis/TargetTransformInfo.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/CJIntrinsics.h"
#include "llvm/IR/DataLayout.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/GlobalVariable.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/PatternMatch.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/InitializePasses.h"
#include "llvm/Pass.h"
#include "llvm/Support/Casting.h"
#include "llvm/Support/ErrorHandling.h"
#include "llvm/Transforms/Scalar.h"
#include "cjcj/Transforms/Scalar/CJFillMetadata.h"
#include "cjcj/Transforms/Scalar/CJRSSCE.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/Local.h"
#include "llvm/Transforms/Utils/SSAUpdater.h"

#define DEBUG_TYPE "cj-generic-intrinsic-opt"

using namespace llvm;
using namespace cangjie;

static cl::opt<bool>
    EnableCopyOpt("enable-generic-copy-opt", cl::init(true), cl::Hidden,
                  cl::desc("Enable generic copy optimization"));

// Dynamic result slots are headered AS1 objects. Match the actual TypeInfo
// size load so a partial field read can never replace a whole-value copy.
static bool isInstanceSize(Value *Size, Value *TI) {
  using namespace PatternMatch;
  auto *LI = dyn_cast<LoadInst>(Size);
  if (!LI || !LI->isSimple() || !LI->hasMetadata(LLVMContext::MD_invariant_load))
    return false;
  auto *GEP = dyn_cast<GetElementPtrInst>(LI->getPointerOperand());
  return GEP && GEP->getPointerOperand() == TI &&
         GEP->getSourceElementType() == getTypeInfoLayout(LI->getContext()) &&
         GEP->getNumIndices() == 2 && match(GEP->getOperand(1), m_Zero()) &&
         match(GEP->getOperand(2), m_SpecificInt(CIT_SIZE));
}

static bool forwardGenericReturn(CallInst &Copy, Argument &Result) {
  if (Copy.getIntrinsicID() != Intrinsic::cj_assign_generic ||
      Copy.arg_size() != 3 || Copy.hasOperandBundles() ||
      Copy.getArgOperand(0) != &Result)
    return false;
  auto *Box = dyn_cast<IntrinsicInst>(Copy.getArgOperand(1));
  Value *TI = Copy.getArgOperand(2);
  if (!Box || Box->getIntrinsicID() != Intrinsic::cj_alloca_generic ||
      Box->arg_size() != 2 || Box->hasOperandBundles() ||
      Box->getArgOperand(0) != TI || !isInstanceSize(Box->getArgOperand(1), TI))
    return false;

  // Either the immediately preceding instruction fills the box, or every
  // incoming edge does so just before an unconditional jump to this copy.
  // No intervening access, exceptional exit or loop-carried value is allowed.
  SmallVector<Instruction *, 4> Writers;
  if (Instruction *Prev = Copy.getPrevNode()) {
    Writers.push_back(Prev);
  } else {
    for (BasicBlock *Pred : predecessors(Copy.getParent())) {
      auto *Br = dyn_cast<UncondBrInst>(Pred->getTerminator());
      if (!Br)
        return false;
      Writers.push_back(Br->getPrevNode());
    }
  }
  if (Writers.empty() || !Box->hasNUses(Writers.size() + 1))
    return false;
  for (Instruction *I : Writers) {
    auto *Write = dyn_cast_or_null<IntrinsicInst>(I);
    if (!Write || Write->hasOperandBundles() || Write->arg_empty() ||
        Write->getArgOperand(0) != Box)
      return false;
    if (Write->getIntrinsicID() == Intrinsic::cj_assign_generic) {
      if (Write->arg_size() != 3 || Write->getArgOperand(2) != TI)
        return false;
    } else if (Write->getIntrinsicID() == Intrinsic::cj_gcread_generic) {
      if (Write->arg_size() != 4 ||
          Write->getArgOperand(3) != Box->getArgOperand(1))
        return false;
    } else {
      return false;
    }
  }

  // Keep the barrier, including both the source owner and its field address.
  // Only the destination changes. Dropping the dead size computation can
  // expose another complete copy at a branch join.
  for (Instruction *I : Writers)
    cast<CallInst>(I)->setArgOperand(0, &Result);
  Value *Size = Box->getArgOperand(1);
  Copy.eraseFromParent();
  Box->eraseFromParent();
  RecursivelyDeleteTriviallyDeadInstructions(Size);
  return true;
}

PreservedAnalyses
CJGenericReturnOpt::run(Function &F, FunctionAnalysisManager &) const {
  if (!F.hasCangjieGC() || F.arg_empty())
    return PreservedAnalyses::all();
  Argument &Result = *F.getArg(0);
  if (!Result.hasStructRetAttr() || !Result.hasNoAliasAttr() ||
      !Result.getType()->isPointerTy() ||
      Result.getType()->getPointerAddressSpace() != 1)
    return PreservedAnalyses::all();

  auto *Layout = dyn_cast<StructType>(Result.getParamStructRetType());
  if (!Layout || !Layout->isOpaque() || Layout->getName() != "CJ.DynamicResult")
    return PreservedAnalyses::all();

  // The replacement must not turn a snapshot into a self-copy or make a
  // field read overlap its destination. No derived pointers or escapes of
  // the noalias slot, including via another operand of a writer.
  for (Use &U : Result.uses()) {
    auto *Call = dyn_cast<CallInst>(U.getUser());
    if (!Call || !Call->isArgOperand(&U) || Call->getArgOperandNo(&U) != 0)
      return PreservedAnalyses::all();
    if (Call->getIntrinsicID() != Intrinsic::cj_assign_generic &&
        !(Call->getParamStructRetType(0) == Layout &&
          isa_and_nonnull<ReturnInst>(Call->getNextNode())))
      return PreservedAnalyses::all();
  }

  bool Changed = false;
  for (BasicBlock &BB : F) {
    auto *Ret = dyn_cast<ReturnInst>(BB.getTerminator());
    if (!Ret)
      continue;
    while (auto *Copy = dyn_cast_or_null<CallInst>(Ret->getPrevNode())) {
      if (!forwardGenericReturn(*Copy, Result))
        break;
      Changed = true;
    }
  }
  return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
}

static void updateMSSA(MemorySSAUpdater &MSSAU, Instruction *Old,
                       Instruction *New) {
  auto *MA = cast<MemoryUseOrDef>(MSSAU.getMemorySSA()->getMemoryAccess(Old));
  auto *NewMA =
      MSSAU.createMemoryAccessBefore(New, MA->getDefiningAccess(), MA);
  MA->replaceAllUsesWith(NewMA);
  MSSAU.removeMemoryAccess(Old);
}

static bool isStackToStackCopy(Value *Src, Value *Dst) {
  Type *DstBaseTy = findMemoryBasePointer(Dst)->getType();
  Type *SrcBaseTy = findMemoryBasePointer(Src)->getType();
  if (!isGCPointerType(SrcBaseTy) && !isGCPointerType(DstBaseTy))
    return true;

  return false;
}

// A generic field pointer addresses a field (or array element) inside the
// object rooted at \p Base, not the payload start. It only inherits the object
// start alignment through a constant offset from \p Base, and never more than
// the payload side claims (\p MaxAlign). Otherwise only claim what can be
// proven about the field pointer itself.
static Align getFieldAlign(Value *Field, Value *Base, Align MaxAlign,
                           const DataLayout &DL, const Instruction *CxtI) {
  int64_t Offset = 0;
  const Value *FieldBase = GetPointerBaseWithConstantOffset(Field, Offset, DL);
  if (FieldBase->stripPointerCasts() == Base->stripPointerCasts())
    return commonAlignment(MaxAlign, static_cast<uint64_t>(Offset));
  return getKnownAlignment(Field, DL, CxtI);
}

static void lowerToMemcpy(CallInst *CI, Value *SizeOp,
                          MemorySSAUpdater &MSSAU) {
  IRBuilder<> IRB(CI);
  SmallVector<Value *> Idxs;
  Instruction *NewInst = CI;
  Type *I8Ty = IRB.getInt8Ty();
  Type *I32Ty = IRB.getInt32Ty();
  // The generic copy intrinsics address the payload right after the object
  // header, as the runtime fallbacks do. Every runtime reserves 8 bytes, also
  // where the TypeInfo pointer only takes 4 of them: ARM32
  // (sizeof(TypeInfo *) + 4) and Wasm32 (CJW_OBJECT_HEADER_SIZE).
  const uint32_t HeadSize = CangjieRuntimeLayout::ObjectHeaderSize;
  // The payload is only as aligned as the 8-byte object start allows.
  const Align PayloadAlign = commonAlignment(Align(8), HeadSize);
  const DataLayout &DL = CI->getModule()->getDataLayout();

  switch (CI->getIntrinsicID()) {
  default:
    report_fatal_error("Unsupported process type!");
    break;
  case Intrinsic::cj_assign_generic: {
    Idxs.push_back(ConstantInt::get(I32Ty, HeadSize));
    Value *DstPtr = IRB.CreateGEP(I8Ty, CI->getArgOperand(0), {Idxs});
    Value *SrcPtr = IRB.CreateGEP(I8Ty, CI->getArgOperand(1), {Idxs});
    NewInst = IRB.CreateMemCpy(DstPtr, PayloadAlign, SrcPtr, PayloadAlign,
                               SizeOp);
    break;
  }
  case Intrinsic::cj_gcread_generic: {
    Idxs.push_back(ConstantInt::get(I32Ty, HeadSize));
    Value *DstPtr = IRB.CreateGEP(I8Ty, CI->getArgOperand(0), {Idxs});
    Value *FieldPtr = CI->getArgOperand(2);
    Align FieldAlign = getFieldAlign(FieldPtr, CI->getArgOperand(1),
                                     PayloadAlign, DL, CI);
    NewInst = IRB.CreateMemCpy(DstPtr, PayloadAlign, FieldPtr, FieldAlign,
                               SizeOp);
    break;
  }
  case Intrinsic::cj_gcwrite_generic: {
    Idxs.push_back(ConstantInt::get(I32Ty, HeadSize));
    Value *SrcPtr = IRB.CreateGEP(I8Ty, CI->getArgOperand(2), {Idxs});
    Value *FieldPtr = CI->getArgOperand(1);
    Align FieldAlign = getFieldAlign(FieldPtr, CI->getArgOperand(0),
                                     PayloadAlign, DL, CI);
    NewInst = IRB.CreateMemCpy(FieldPtr, FieldAlign, SrcPtr, PayloadAlign,
                               SizeOp);
    break;
  }
  }
  if (MDNode *MD = CI->getMetadata(LLVMContext::MD_tbaa)) {
    NewInst->setMetadata(LLVMContext::MD_tbaa, MD);
  }
  NewInst->setDebugLoc(CI->getDebugLoc());
  updateMSSA(MSSAU, CI, NewInst);
  CI->replaceAllUsesWith(NewInst);
  CI->eraseFromParent();
}

static bool lowerToMemcpy(CallInst *CI, uint64_t Size,
                          MemorySSAUpdater &MSSAU) {
  if (Size == 0)
    return false;
  auto *SizeOp = ConstantInt::get(Type::getInt64Ty(CI->getContext()), Size);
  lowerToMemcpy(CI, SizeOp, MSSAU);
  return true;
}

// void @llvm.cj.copy.generic (i8 AS(1)* dst, i8 AS(1)* src, i8* typeinfo)
// void @llvm.cj.gcread.generic (i8 AS(1)* dstPtr, i8 AS(1)* basePtr, i8 AS(1)*
// fieldPtr, i32 size)
// void @llvm.cj.gcwrite.generic (i8 AS(1)* basePtr, i8 AS(1)* fieldPtr, i8
// AS(1)* srcPtr, i32 size)
// If the copied memory do not contain ref, we can safely replace with memcpy.
static bool lowerGenericBarrier(CallInst *CI, GlobalVariable *GV,
                                MemorySSAUpdater &MSSAU) {
  if (GV->hasInitializer()) {
    TypeInfo Klass(GV);
    // Reference type does not call a GenericBarrier in actual.
    if (Klass.isReferenceType()) {
      return false;
    }
    // If it contains ref field, need use barrier intrinsic.
    if (Klass.hasRefField())
      return false;

    return lowerToMemcpy(CI, Klass.getSize(), MSSAU);
  }

  if (isPrimitiveTypeInfo(GV))
    return lowerToMemcpy(CI, getValueTypeSize(GV), MSSAU);

  StructType *ST = getTypeLayoutType(GV);
  assert(ST && "typeinfo layout info missing!");
  if (containsGCPtrType(ST)) {
    return false;
  }

  const DataLayout &DL = CI->getModule()->getDataLayout();
  uint64_t MemSize = DL.getStructLayout(ST)->getSizeInBytes();
  return lowerToMemcpy(CI, MemSize, MSSAU);
}

// llvm.cj.gcread.generic (i8 AS(1)* dstPtr, i8 AS(1)* basePtr,
// i8 AS(1)* fieldPtr, i32 size)
// llvm.cj.gcwrite.generic (i8 AS(1)* basePtr, i8 AS(1)* fieldPtr,
// i8 AS(1)* srcPtr, i32 size)
static bool processGenericBarrier(CallInst *CI, Value *DstOp, Value *SrcOp,
                                  Value *GenericVar, MemorySSAUpdater &MSSAU) {
  if (isStackToStackCopy(SrcOp, DstOp)) {
    lowerToMemcpy(CI, getSize(CI), MSSAU);
    return true;
  }
  RefValue Ref(GenericVar);
  if (GlobalVariable *TI = Ref.findTypeInfoGV()) {
    return lowerGenericBarrier(CI, TI, MSSAU);
  }
  return false;
}

// void @llvm.cj.assign.generic (i8 AS(1)* dst, i8 AS(1)* src, i8* typeinfo)
static bool processAssignGeneric(CallInst *CI, MemorySSAUpdater &MSSAU) {
  Value *TIOp = CI->getArgOperand(2); // 2: TypeInfo operand
  if (isStackToStackCopy(getSource(CI), getDest(CI))) {
    if (GlobalVariable *TI = findTypeInfoGV(TIOp)) {
      uint64_t Size = 0;
      if (isPrimitiveTypeInfo(TI)) {
        Size = getValueTypeSize(TI);
      } else {
        StructType *ST = getTypeLayoutType(TI);
        assert(ST && "typeinfo layout info missing!");
        const DataLayout &DL = CI->getModule()->getDataLayout();
        Size = DL.getStructLayout(ST)->getSizeInBytes();
      }
      return lowerToMemcpy(CI, Size, MSSAU);
    } else {
      auto *TIType = getTypeInfoLayout(CI->getContext());
      IRBuilder<> IRB(CI);
      Value *TIPtr = IRB.CreateBitCast(TIOp, IRB.getPtrTy());
      SmallVector<Value *> Idxs;
      Idxs.push_back(IRB.getInt32(0));
      Idxs.push_back(IRB.getInt32(CIT_SIZE));
      Value *SizePtr = IRB.CreateGEP(TIType, TIPtr, Idxs);
      Value *Size = IRB.CreateLoad(IRB.getInt32Ty(), SizePtr);
      lowerToMemcpy(CI, Size, MSSAU);
    }
    return true;
  }
  if (auto *TI = findTypeInfoGV(TIOp))
    return lowerGenericBarrier(CI, TI, MSSAU);
  return false;
}

// Return the exact type kind of \p GV as an i8 constant if the TypeInfo is
// fully defined in this module, otherwise nullptr.
static Constant *getExactTypeKind(GlobalVariable *GV) {
  if (!GV->hasInitializer())
    return nullptr;
  auto *Data = dyn_cast<ConstantStruct>(GV->getInitializer());
  if (!Data || Data->getNumOperands() <= CIT_TYPE)
    return nullptr;
  auto *Kind = dyn_cast<ConstantInt>(Data->getOperand(CIT_TYPE));
  if (!Kind || !Kind->getType()->isIntegerTy(8))
    return nullptr;
  return Kind;
}

// %x = icmp slt i8 %kind, 0
static bool isReferenceCheckingCmp(ICmpInst *ICMP, LoadInst *LI) {
  if (ICMP->getPredicate() != CmpInst::ICMP_SLT)
    return false;
  if (ICMP->getOperand(0) != LI)
    return false;
  auto *Var = dyn_cast<ConstantInt>(ICMP->getOperand(1));
  return Var && Var->isNullValue();
}

static bool eliminateReferenceChecking(Function &F, MemorySSAUpdater &MSSAU) {
  bool Changed = false;
  SmallVector<LoadInst *> LoadTIs;
  SmallVector<Instruction *> RemoveInsts;
  for (Instruction &I : instructions(F)) {
    if (LoadInst *LI = dyn_cast<LoadInst>(&I)) {
      if (LI->getMetadata("ti_load"))
        LoadTIs.push_back(LI);
      continue;
    }
  }
  for (LoadInst *LI : LoadTIs) {
    auto *Expr = dyn_cast<ConstantExpr>(LI->getPointerOperand());
    if (!Expr)
      continue;

    GlobalVariable *GV = dyn_cast<GlobalVariable>(Expr->getOperand(0));
    if (!GV || !GV->isCJTypeInfo())
      continue;

    Value *Res = TypeInfo::getReferenceType(GV);
    if (!Res)
      continue;

    // Fold the canonical `icmp slt i8 %kind, 0` users directly to the known
    // reference-ness result.
    for (User *U : make_early_inc_range(LI->users())) {
      ICmpInst *ICMP = dyn_cast<ICmpInst>(U);
      if (!ICMP || !isReferenceCheckingCmp(ICMP, LI))
        continue;
      ICMP->replaceAllUsesWith(Res);
      ICMP->eraseFromParent();
      Changed = true;
    }

    // Earlier passes (GVN PRE, LoopRotate, SimplifyCFG, ...) may have
    // forwarded the loaded kind into a phi/select or another compare instead
    // of the canonical icmp. If the TypeInfo is defined in this module the
    // kind is a compile-time constant, so just replace the load with it.
    // Otherwise leave the remaining users alone; the load is still valid.
    if (!LI->use_empty()) {
      Constant *Kind = getExactTypeKind(GV);
      if (!Kind || Kind->getType() != LI->getType())
        continue;
      LI->replaceAllUsesWith(Kind);
    }
    RemoveInsts.push_back(LI);
  }
  if (RemoveInsts.empty())
    return Changed;

  for (Instruction *I : RemoveInsts) {
    MSSAU.removeMemoryAccess(I);
    I->eraseFromParent();
  }
  return true;
}

static bool simplifyGenericInst(Function &F, MemorySSAUpdater &MSSAU) {
  bool Changed = false;
  if (!F.hasCangjieGC())
    return Changed;

  // Deleted the invalid reference type checking and unreachable branch
  // so that barrier optimization.
  Changed |= eliminateReferenceChecking(F, MSSAU);

  for (auto I = inst_begin(F); I != inst_end(F);) {
    auto *CI = dyn_cast<CallInst>(&*I++);
    if (!CI)
      continue;

    unsigned ID = CI->getIntrinsicID();
    switch (ID) {
    default:
      break;
    case Intrinsic::cj_assign_generic: {
      if (CI->arg_size() < 3)
        break;
      Changed |= processAssignGeneric(CI, MSSAU);
      break;
    }
    case Intrinsic::cj_gcread_generic: {
      if (CI->arg_size() < 4)
        break;
      Changed |= processGenericBarrier(CI, getDest(CI), getSource(CI),
                                       getDest(CI), MSSAU);
      break;
    }
    case Intrinsic::cj_gcwrite_generic: {
      if (CI->arg_size() < 4)
        break;
      Changed |= processGenericBarrier(CI, getDest(CI), getSource(CI),
                                       getSource(CI), MSSAU);
      break;
    }
    }
  }
  return Changed;
}

struct GenericCopyOpt {
  MemorySSA &MSSA;
  MemorySSAUpdater &MSSAU;
  DominatorTree &DT;
  AliasAnalysis &AA;
  const DataLayout &DL;

  DenseSet<Value *> Analyzed;

  Function *F;

  GenericCopyOpt(Function &F, MemorySSA &MSSA, MemorySSAUpdater &MSSAU,
                 DominatorTree &DT, AliasAnalysis &AA)
      : MSSA(MSSA), MSSAU(MSSAU), DT(DT), AA(AA),
        DL(F.getParent()->getDataLayout()), F(&F) {}

  bool canEnableDiffTIOpt(Value *TI0, Value *TI1) {
    auto *CI0 = dyn_cast_or_null<CallInst>(TI0 ? TI0->stripPointerCasts() : nullptr);
    auto *CI1 = dyn_cast_or_null<CallInst>(TI1 ? TI1->stripPointerCasts() : nullptr);
    if (!CI0 || !CI1 || CI0 == CI1)
      return false;
    Function *Callee = CI0->getCalledFunction();
    if (!Callee || Callee != CI1->getCalledFunction() ||
        !Callee->isDeclaration() ||
        Callee->getName() != "CJ_MCC_GetOrCreateTypeInfo")
      return false;
    if (CI0->arg_size() != 3 || CI1->arg_size() != 3 ||
        CI0->getType() != CI1->getType() ||
        CI0->getCallingConv() != CI1->getCallingConv() ||
        CI0->hasOperandBundles() || CI1->hasOperandBundles())
      return false;
    Value *TT0 = CI0->getArgOperand(0);
    Value *TT1 = CI1->getArgOperand(0);
    Value *N0 = CI0->getArgOperand(1);
    Value *N1 = CI1->getArgOperand(1);
    Value *A0 = CI0->getArgOperand(2);
    Value *A1 = CI1->getArgOperand(2);
    if (TT0 != TT1 || N0 != N1 || A0 != A1 || isa<UndefValue>(TT0) ||
        isa<UndefValue>(N0) || isa<UndefValue>(A0))
      return false;
    return true;
  }

  bool sameTIOpt(Value *&TI, Value *TI1) {
    if (canEnableDiffTIOpt(TI, TI1)) {
      auto *CI0 = cast<CallInst>(TI->stripPointerCasts());
      auto *CI1 = cast<CallInst>(TI1->stripPointerCasts());
      CallInst *DomCI = nullptr;
      CallInst *DeadCI = nullptr;
      if (DT.dominates(CI0, CI1)) {
        DomCI = CI0;
        DeadCI = CI1;
      } else if (DT.dominates(CI1, CI0)) {
        DomCI = CI1;
        DeadCI = CI0;
      }
      if (!DomCI || !DeadCI)
        return false;
      auto *NumArgs = dyn_cast<ConstantInt>(DomCI->getArgOperand(1));
      if (!NumArgs || !NumArgs->isZero()) {
        MemoryAccess *DeadMA = MSSA.getMemoryAccess(DeadCI);
        if (!DeadMA ||
            hasMemoryDefBetween(MSSA, DT, DL, DomCI->getArgOperand(2), DomCI,
                                DeadMA, /*LastClosure=*/false,
                                /*EnableDiffBB=*/true))
          return false;
      }
      DeadCI->replaceAllUsesWith(DomCI);
      TI = DomCI;
      MSSAU.removeMemoryAccess(DeadCI);
      DeadCI->eraseFromParent();
      return true;
    }
    return false;
  }

  std::pair<BasicBlock *, Value *>
  getPHINodeTranslate(MemoryPhi *Phi, unsigned Index, Value *V) {
    auto *BB = Phi->getIncomingBlock(Index);
    if (auto *PN = dyn_cast<PHINode>(V)) {
      for (unsigned I = 0, E = PN->getNumIncomingValues(); I != E; ++I) {
        if (PN->getIncomingBlock(I) == BB)
          return {BB, PN->getIncomingValue(I)};
      }
      return {nullptr, nullptr};
    }
    if (isa<Argument>(V) || isa<GlobalVariable>(V))
      return {BB, V};
    if (isa<Instruction>(V) &&
        DT.dominates(cast<Instruction>(V), BB->getTerminator()))
      return {BB, V};
    return {nullptr, nullptr};
  }

  // 0: base ptr, 1: derived ptr, 2: size
  std::tuple<Value *, Value *, Value *>
  processMemoryPhi(MemoryPhi *Phi, MemoryAccess *InitEnd,
                   MemoryLocation &Loc, Value *TI, bool IncludeEnd,
                   bool &Changed) {
    SmallVector<Value *, 4> Bases;
    SmallVector<Value *, 4> Deriveds;
    SmallVector<Value *, 4> Sizes;
    SmallVector<BasicBlock *, 4> BBs;
    for (unsigned I = 0, E = Phi->getNumIncomingValues(); I != E; ++I) {
      auto [BB, EQV] =
          getPHINodeTranslate(Phi, I, const_cast<Value *>(Loc.Ptr));
      if (!BB || !EQV)
        return {nullptr, nullptr, nullptr};
      BasicBlock *IncomingBB = Phi->getIncomingBlock(I);
      if (isPotentiallyReachable(Phi->getBlock(), IncomingBB))
        return {nullptr, nullptr, nullptr}; // Maybe this is a loop.
      auto [TmpB, TmpD, TmpS] = findPotentialEqualMem(
          IncomingBB->getTerminator(),
          cast<MemoryAccess>(Phi->getIncomingValue(I)),
          cast<MemoryAccess>(Phi->getIncomingValue(I)),
          MemoryLocation::getAfter(EQV), nullptr, TI, nullptr, Changed);
      if (TmpD) {
        // The incoming snapshot is proved only through its incoming edge.
        // Separately check the continuation from this Phi to the consumer:
        // writes on another incoming edge are before this boundary, whereas
        // any may-alias write after it invalidates the propagated source.
        auto *MUD = cast<MemoryUseOrDef>(InitEnd);
        MemoryAccess *TailEnd = IncludeEnd ? InitEnd : MUD->getDefiningAccess();
        SmallVector<const Value *, 8> Objects;
        getUnderlyingObjects(TmpB ? TmpB : TmpD, Objects);
        for (const Value *Object : Objects) {
          MemoryAccess *Clobber = MSSA.getWalker()->getClobberingMemoryAccess(
              TailEnd, MemoryLocation::getBeforeOrAfter(Object));
          if (!MSSA.isLiveOnEntryDef(Clobber) && Clobber != Phi &&
              !MSSA.dominates(Clobber, Phi)) {
            TmpD = nullptr;
            break;
          }
        }
      }
      if (!TmpD) {
        Bases.push_back(nullptr);
        Deriveds.push_back(EQV);
        Sizes.push_back(nullptr);
      } else {
        Bases.push_back(TmpB);
        Deriveds.push_back(TmpD);
        Sizes.push_back(TmpS);
      }
      BBs.push_back(BB);
    }
    // Check if all bases is nullptr, or non-null.
    Value *T = Bases.front();
    for (unsigned I = 1; I < Bases.size(); ++I)
      if ((T && !Bases[I]) || (!T && Bases[I]))
        return {nullptr, nullptr, nullptr};
    // Get available value for base, derived and size.
    SSAUpdater DerivedSSA, BaseSSA, SizeSSA;
    Value *AB = nullptr, *AS = nullptr;
    if (T) {
      assert(Sizes.front() != nullptr);
      BaseSSA.Initialize(Loc.Ptr->getType(), "");
      SizeSSA.Initialize(Sizes.front()->getType(), "");
      for (unsigned I = 0; I < Bases.size(); ++I) {
        BaseSSA.AddAvailableValue(BBs[I], Bases[I]);
        SizeSSA.AddAvailableValue(BBs[I], Sizes[I]);
      }
      AB = BaseSSA.GetValueInMiddleOfBlock(Phi->getBlock());
      AS = SizeSSA.GetValueInMiddleOfBlock(Phi->getBlock());
    }
    DerivedSSA.Initialize(Loc.Ptr->getType(), "");
    for (unsigned I = 0; I < Deriveds.size(); ++I)
      DerivedSSA.AddAvailableValue(BBs[I], Deriveds[I]);
    Value *AV = DerivedSSA.GetValueInMiddleOfBlock(Phi->getBlock());
    return {AB, AV, AS};
  }

  bool isConstantEqual(Value *LHS, Value *RHS) {
    if (!isa<ConstantInt>(LHS) || !isa<ConstantInt>(RHS))
      return false;
    unsigned Bits = DL.getIndexSizeInBits(1);
    return cast<ConstantInt>(LHS)->getValue().sextOrTrunc(Bits) ==
           cast<ConstantInt>(RHS)->getValue().sextOrTrunc(Bits);
  }

  bool hasSameOffsetValue(Value *LHS, Value *RHS) {
    return LHS == RHS || isConstantEqual(LHS, RHS);
  }

  bool hasSameOffsets(const ArrayRef<std::pair<Value *, bool>> LHS,
                      const ArrayRef<std::pair<Value *, bool>> RHS) {
    if (LHS.size() != RHS.size())
      return false;
    for (unsigned I = 0, E = LHS.size(); I != E; ++I) {
      if (LHS[I].second != RHS[I].second ||
          !hasSameOffsetValue(LHS[I].first, RHS[I].first))
        return false;
    }
    return true;
  }

  // Return the Value after strip.
  Value *getDerivedOffset(Value *Ptr,
                          SmallVector<std::pair<Value *, bool>, 4> &Offsets) {
    Ptr = Ptr->stripPointerCasts();
    if (auto *PN = dyn_cast<PHINode>(Ptr)) {
      SmallVector<std::pair<Value *, bool>, 4> PhiOffsets;
      SmallVector<std::pair<Value *, bool>, 4> IncomingOffsets;
      Value *Base = nullptr;
      for (unsigned I = 0, E = PN->getNumIncomingValues(); I != E; ++I) {
        Value *Incoming = PN->getIncomingValue(I)->stripPointerCasts();
        if (isa<PHINode>(Incoming))
          return nullptr;
        IncomingOffsets.clear();
        Value *IncomingBase = getDerivedOffset(Incoming, IncomingOffsets);
        if (!IncomingBase)
          return nullptr;
        IncomingBase = IncomingBase->stripPointerCasts();
        if (!Base) {
          Base = IncomingBase;
          PhiOffsets.append(IncomingOffsets.begin(), IncomingOffsets.end());
          continue;
        }
        if (Base != IncomingBase || !hasSameOffsets(PhiOffsets, IncomingOffsets))
          return nullptr;
      }
      Offsets.append(PhiOffsets.begin(), PhiOffsets.end());
      return Base;
    }

    auto *GEP = dyn_cast<GetElementPtrInst>(Ptr);
    if (!GEP || GEP->getNumIndices() != 1 ||
        !GEP->getSourceElementType()->isIntegerTy(8))
      return nullptr;

    Offsets.push_back({GEP->getOperand(1), true});
    return GEP->getPointerOperand();
  }

  // IsWrite: offset should be logical negation
  // For example:
  // gcwrite.generic(v1, v1.off, v0, s1)
  // gcread.generic(v2, v1, v1.off, s1)
  // When gcread.generic is analyzed, Offsets = {v1.off - v1}, then
  // gcwrite.generic is analyzed, and TmpOffsets = {v1.off - v1}. However, for
  // gcwrite.generic, the real TmpOffsets should be {-(v1.off - v1)}.
  void
  pushAndPopSameOffset(SmallVector<std::pair<Value *, bool>, 4> &Offsets,
                       const ArrayRef<std::pair<Value *, bool>> &TmpOffsets,
                       bool IsWrite = false) {
    for_each(TmpOffsets.begin(), TmpOffsets.end(),
             [&Offsets, IsWrite, this](const std::pair<Value *, bool> &VB) {
               bool Tag = IsWrite ? !VB.second : VB.second;
               if (!Offsets.empty() && VB.first == Offsets.back().first &&
                   Tag != Offsets.back().second)
                 Offsets.pop_back();
               else if (!Offsets.empty() &&
                        isConstantEqual(VB.first, Offsets.back().first) &&
                        Tag != Offsets.back().second)
                 Offsets.pop_back();
               else
                 Offsets.push_back({VB.first, Tag});
             });
  }

  std::tuple<Value *, Value *, Value *>
  findPotentialEqualMem(Instruction *Inst, MemoryAccess *End,
                        MemoryAccess *InitEnd, MemoryLocation Loc, Value *Base,
                        Value *TI, Value *Size, bool &Changed) {
    // MemoryPhi may appear in gcread.ref
    if (isa<MemoryPhi>(End))
      return {nullptr, nullptr, nullptr};
    // Every copy snapshots its source at the intrinsic, before the following
    // instruction can write it. A reference read includes its preceding end
    // definition; a generic copy excludes its own end definition.
    bool IsRef = isa<IntrinsicInst>(Inst) &&
                 cast<IntrinsicInst>(Inst)->getIntrinsicID() ==
                     Intrinsic::cj_gcread_ref;
    // Recursive Phi queries end at the edge's last definition, which belongs
    // to the interval. Ordinary copies exclude their own destination write.
    bool IncludeEnd = IsRef || Inst->isTerminator();
    // Offset of Loc.Ptr relative to Base, true: positive, false: negative
    SmallVector<std::pair<Value *, bool>, 4> Offsets;
    auto *BV = getDerivedOffset(const_cast<Value *>(Loc.Ptr), Offsets);
    if (BV && BV != Base)
      return {nullptr, nullptr, nullptr};
    // An unrecognized field address cannot be treated as byte offset zero.
    if (Base && !BV &&
        Loc.Ptr->stripPointerCasts() != Base->stripPointerCasts())
      return {nullptr, nullptr, nullptr};
    const Value *InitPtr = Loc.Ptr;
    bool LastBase = Base != nullptr;
#ifndef NDEBUG
    Value *InitSize = Size;
#endif
    Value *LastSize = Size;
    while (true) {
      auto *Clobber = MSSA.getWalker()->getClobberingMemoryAccess(End, Loc);
      if (auto *Phi = dyn_cast<MemoryPhi>(Clobber)) {
        // Currently, when memoryphi is encountered, progressive processing of
        // gcread.generic is not expected, so Base can only be nullptr.
        if (Base || !TI)
          break;
        auto [AB, AV, AS] =
            processMemoryPhi(Phi, InitEnd, Loc, TI, IncludeEnd, Changed);
        if (AV && AV->stripPointerCasts() != Loc.Ptr->stripPointerCasts()) {
          Base = AB;
          Loc = MemoryLocation::getAfter(AV);
          Size = AS;
          if (!LastSize)
            LastSize = Size;
        }
        break;
      }
      if (!isa<MemoryDef>(Clobber) || MSSA.isLiveOnEntryDef(Clobber))
        break;

      auto *Def = cast<MemoryDef>(Clobber);
      if (!isa_and_nonnull<IntrinsicInst>(Def->getMemoryInst()))
        break;
      auto *II = cast<IntrinsicInst>(Def->getMemoryInst());

      if (IsRef) {
        // A ref read's InitEnd is a preceding definition, rather than the
        // read itself. Keep this separate guard against may-reach definitions
        // between that boundary and the copy being considered.
        bool HasMemoryPhi = false;
        for (MemoryAccess *MA = InitEnd;
             MA != Def && !MSSA.isLiveOnEntryDef(MA);
             MA = cast<MemoryUseOrDef>(MA)->getDefiningAccess()) {
          if (isa<MemoryPhi>(MA)) {
            HasMemoryPhi = true;
            break;
          }
        }
        if (HasMemoryPhi)
          break;
      }

      bool Stop = false;
      switch (II->getIntrinsicID()) {
      default:
        Stop = true;
        break;
      case Intrinsic::cj_assign_generic: {
        auto *Ptr = getDest(II);
        const Value *V = Base ? Base : Loc.Ptr;
        if (Ptr->stripPointerCasts() != V->stripPointerCasts() ||
            // Obviously, define source connot be changed in between.
            hasMemoryDefBetween(MSSA, DT, DL, getSource(II),
                                II, InitEnd, IncludeEnd,
                                true))
          Stop = true;
        else {
          Value *StepTI = II->getArgOperand(2);
          if (TI && TI->stripPointerCasts() != StepTI->stripPointerCasts()) {
            if (!sameTIOpt(TI, StepTI)) {
              Stop = true;
              break;
            }
            Changed = true;
          }
          // If Offset is set, keep it.
          Loc = MemoryLocation::getAfter(getSource(II));
          Base = nullptr;
          TI = II->getArgOperand(2);
        }
      } break;
      case Intrinsic::cj_gcread_generic: {
        auto *Ptr = getDest(II);
        if (!isa<LoadInst>(getSize(II))) {
          Stop = true;
          break;
        }
        auto *SizeFrom = getUnderlyingObject(
            cast<LoadInst>(getSize(II))->getPointerOperand(), 0);
        const Value *V = Base ? Base : Loc.Ptr;
        bool IsPointerNotMatch =
            (TI && SizeFrom != TI->stripPointerCasts()) ||
            Ptr->stripPointerCasts() != V->stripPointerCasts();
        if (IsPointerNotMatch ||
            hasMemoryDefBetween(MSSA, DT, DL, getSource(II),
                                II, InitEnd, IncludeEnd,
                                true))
          Stop = true;
        else {
          SmallVector<std::pair<Value *, bool>, 4> TmpOffsets;
          auto *BV = getDerivedOffset(getSource(II), TmpOffsets);
          // TmpOffsets is empty means we cannot get the offset from source,
          // which is not expected, so conservatively break.
          if ((BV && BV != getBaseObj(II)) || TmpOffsets.empty()) {
            Stop = true;
            break;
          }
          Offsets.append(TmpOffsets.begin(), TmpOffsets.end());
          // -8: This is special because we need to consider skipping typeinfo
          // when we meet two derived ptr. For example:
          //   call void @cj.gcread.generic(%1, %0, %0.off)
          //   call void @cj.gcread.generic(%2, %1, %1.off)
          //   call void @cj.copy.generic(%3, %2)
          //   call void @cj.gcread.generic(%4, %3, %3.off)
          // And we known the last offset is %off.3 - 8 + %off.1 - 8 + %off.0
          if (LastBase)
            pushAndPopSameOffset(
                Offsets,
                {{ConstantInt::get(Type::getInt64Ty(Inst->getContext()), 8),
                  false}});
          LastBase = true;
          Loc = MemoryLocation::getAfter(getSource(II));
          Base = getBaseObj(II);
          Size = getSize(II);
          // gcread.generic(%1, %0, %0.off, %size0)
          // gcread.generic(%2, %1, %1.off, %size1)
          // At last, we need to keep size1.
          if (!LastSize)
            LastSize = Size;
          // TypeInfo for gcread.generic base is different from current TI, TI
          // is sub of TI(base).
          TI = nullptr;
        }
      } break;
      case Intrinsic::cj_gcwrite_generic: {
        auto *BP = getBaseObj(II);
        auto *Derived = getDest(II);
        // This is different from copy.generic and gcread.generic where we can
        // always make sure that we write the full T. But with gcwrite.generic,
        // we don't know when to fill T. For example:
        //  call void @gcread.generic(%m0, %base, %ptr, %size0)
        //  Then we meet gcwrite.generic and its associated define.
        //    store xxx -> %base.off0
        //    gcwrite.generic(%base, %base.off1, %m1, %size1)
        // Since the size of T is unknown, it is not possible to determine when
        // T is written done. Conservatively optimization.
        bool IsPointerNotMatch =
            getSize(II) != Size || BP != Base ||
            Derived->stripPointerCasts() != Loc.Ptr->stripPointerCasts();
        if (IsPointerNotMatch ||
            hasMemoryDefBetween(MSSA, DT, DL, getSource(II),
                                II, InitEnd, IncludeEnd,
                                true))
          Stop = true;
        else {
          SmallVector<std::pair<Value *, bool>, 4> TmpOffsets;
          auto *BV = getDerivedOffset(getDest(II), TmpOffsets);
          if ((BV && BV != BP) || TmpOffsets.empty()) {
            Stop = true;
            break;
          }
          pushAndPopSameOffset(Offsets, TmpOffsets, true);
          if (LastBase)
            LastBase = false;
          Base = nullptr;
          TI = nullptr;
          Loc = MemoryLocation::getAfter(getSource(II));
        }
      } break;
      }
      if (Stop || Analyzed.count(II))
        break;
      End = Def->getDefiningAccess();
    }

    if (InitPtr == Loc.Ptr)
      return {nullptr, nullptr, nullptr};

    // Last, get equal value.
    Value *Ptr = const_cast<Value *>(Loc.Ptr);
    if (Base || !Offsets.empty()) {
      // If Inst is gcread.ref, then InitSize is nullptr.
      assert(LastSize == InitSize ||
             LastSize != nullptr && "create gcread.generic need size.");
      IRBuilder<> IRB(Inst);
      if (Offsets.empty())
        Ptr = const_cast<Value *>(Loc.Ptr);
      else {
        Base = Base ? Base : const_cast<Value *>(Loc.Ptr);
        auto *BC =
            IRB.CreateBitOrPointerCast(Base, IRB.getPtrTy(1));
        // GEP sign-extends or truncates its index before address arithmetic.
        // Compose byte offsets in that same width, including the box header.
        Type *IndexTy = DL.getIndexType(BC->getType());
        Value *Offset = IRB.CreateSExtOrTrunc(Offsets.front().first, IndexTy);
        assert(Offsets.front().second == true);
        for (unsigned I = 1; I < Offsets.size(); ++I) {
          Value *Term = IRB.CreateSExtOrTrunc(Offsets[I].first, IndexTy);
          Offset = Offsets[I].second ? IRB.CreateAdd(Offset, Term)
                                     : IRB.CreateSub(Offset, Term);
        }
        Ptr = IRB.CreateGEP(IRB.getInt8Ty(), BC, {Offset});
        Changed = true;
      }
    }
    // gcread.generic(...) process by phi
    // copy.generic(...)
    // If we break in process phi, then Base may not be null, and because of
    // Offsets is empty, Ptr is equal to Loc.Ptr. However, for normal case,
    // Offsets is not empty, so Ptr is not equal to Loc.Ptr.
    return {Ptr == Loc.Ptr && !Base ? nullptr : Base, Ptr, LastSize};
  }

  // 0: base pointer, 1: derived pointer, 2: typeinfo, 3: size
  static std::tuple<Value *, Value *, Value *, Value *>
  getFromPointerInfo(CallInst *CI) {
    switch (CI->getIntrinsicID()) {
    default:
      report_fatal_error("unreachable");
    case Intrinsic::cj_assign_generic:
      return {nullptr, getSource(CI), CI->getArgOperand(2), nullptr};
    case Intrinsic::cj_gcread_generic:
      return {getBaseObj(CI), getSource(CI), nullptr, getSize(CI)};
    case Intrinsic::cj_gcwrite_generic:
      return {nullptr, getSource(CI), nullptr, getSize(CI)};
    case Intrinsic::cj_gcread_ref:
      return {getBaseObj(CI), getPointerArg(CI), nullptr, nullptr};
    }
  }

  MemoryAccess *findPreviousMemoryPhiOrDef(MemoryUseOrDef *MUD) {
    if (!isa<MemoryUse>(MUD))
      return MUD;
    auto *BB = MUD->getMemoryInst()->getParent();
    // Unreachable blocks can form a cycle with no memory definitions.
    if (!DT.isReachableFromEntry(BB))
      return nullptr;
    auto *DefLists = MSSA.getBlockDefs(BB);
    while (!DefLists) {
      if (auto *Pred = BB->getUniquePredecessor()) {
        DefLists = MSSA.getBlockDefs(Pred);
        BB = Pred;
      } else
        return nullptr;
    }
    for (auto I = DefLists->rbegin(), E = DefLists->rend(); I != E; ++I)
      if (MSSA.dominates(&*I, MUD))
        return &const_cast<MemoryAccess &>(*I);
    return nullptr;
  }

  bool processGenericCopy(CallInst *CI) {
    // Base: It is valid at gcread/gcwrite.
    // Size: Also valid at gcread/gcwrite.
    // TI: TypeInfo.
    auto IID = CI->getIntrinsicID();
    if ((IID == Intrinsic::cj_assign_generic && CI->arg_size() < 3) ||
        ((IID == Intrinsic::cj_gcread_generic ||
          IID == Intrinsic::cj_gcwrite_generic) && CI->arg_size() < 4) ||
        (IID == Intrinsic::cj_gcread_ref && CI->arg_size() < 2))
      return false;
    auto [Base, FPtr, TI, Size] = getFromPointerInfo(CI);
    if (!FPtr)
      return false;
    MemoryLocation Loc = MemoryLocation::getAfter(FPtr);
    bool Changed = false;
    MemoryAccess *MA =
        IID == Intrinsic::cj_gcread_ref
            ? findPreviousMemoryPhiOrDef(MSSA.getMemoryAccess(CI))
            : MSSA.getMemoryAccess(CI);
    if (!MA)
      return false;
    // 0: base ptr, 1: derived ptr, 2: size
    auto [RB, RP, RS] =
        findPotentialEqualMem(CI, MA, MA, Loc, Base, TI, Size, Changed);
    if (!RP || RP == Loc.Ptr || (IID == Intrinsic::cj_gcwrite_generic && RB))
      return Changed;
    Analyzed.insert(CI);
    Function *Callee = nullptr;
    SmallVector<Value *, 4> Args;
    if (RB) {
      if (IID == Intrinsic::cj_assign_generic ||
          IID == Intrinsic::cj_gcread_generic) {
        assert(RS && "analysis error");
        Callee = getOrInsertCJBarrier(CI->getModule(), Intrinsic::cj_gcread_generic);
        Args = {CI->getOperand(0), RB, RP, RS};
      } else if (IID == Intrinsic::cj_gcread_ref) {
        IRBuilder<> IRB(CI);
        auto *BC =
            IRB.CreateBitOrPointerCast(RP, CI->getArgOperand(1)->getType());
        CI->setArgOperand(0, RB);
        CI->setArgOperand(1, BC);
      }
    } else {
      if (IID == Intrinsic::cj_assign_generic) {
        Callee = getOrInsertCJBarrier(CI->getModule(), Intrinsic::cj_assign_generic);
        Args = {CI->getOperand(0), RP, CI->getArgOperand(2)};
      } else if (IID == Intrinsic::cj_gcwrite_generic) {
        assert(CI->getArgOperand(3) == RS);
        Callee = getOrInsertCJBarrier(CI->getModule(), Intrinsic::cj_gcwrite_generic);
        Args = {CI->getArgOperand(0), CI->getArgOperand(1), RP,
                CI->getArgOperand(3)};
      } else if (IID == Intrinsic::cj_gcread_generic &&
                 isa<LoadInst>(getUnderlyingObject(Size, 0))) {
        Callee = getOrInsertCJBarrier(CI->getModule(), Intrinsic::cj_assign_generic);
        TI = getUnderlyingObject(
            cast<LoadInst>(getUnderlyingObject(Size, 0))->getPointerOperand());
        IRBuilder<> IRB(CI);
        Args = {CI->getArgOperand(0), RP,
                IRB.CreateBitOrPointerCast(TI, Callee->getArg(2)->getType())};
      }
    }
    if (Callee) {
      IRBuilder<> IRB(CI);
      auto *New = IRB.CreateCall(Callee, Args);
      New->setDebugLoc(CI->getDebugLoc());
      // Update MSSA.
      auto *MA = MSSA.getMemoryAccess(CI);
      auto *NewMA =
          MSSAU.createMemoryAccessBefore(New, MA->getDefiningAccess(), MA);
      MA->replaceAllUsesWith(NewMA);
      MSSAU.removeMemoryAccess(CI);

      CI->replaceAllUsesWith(New);
      CI->eraseFromParent();
      Changed = true;
    }
    return Changed;
  }

  bool runImpl() {
    if (!EnableCopyOpt)
      return false;
    MSSA.ensureOptimizedUses();
    bool Changed = false;
    for (auto I = inst_begin(F), E = inst_end(F); I != E;) {
      auto *CI = dyn_cast<CallInst>(&*I++);
      if (!CI || (CI->getIntrinsicID() != Intrinsic::cj_assign_generic &&
                  CI->getIntrinsicID() != Intrinsic::cj_gcread_generic &&
                  CI->getIntrinsicID() != Intrinsic::cj_gcwrite_generic &&
                  CI->getIntrinsicID() != Intrinsic::cj_gcread_ref))
        continue;
      Changed |= processGenericCopy(CI);
    }
    return Changed;
  }
};

PreservedAnalyses
CJGenericIntrinsicOpt::run(Function &F, FunctionAnalysisManager &AM) const {
  auto &AA = AM.getResult<AAManager>(F);
  auto &MSSA = AM.getResult<MemorySSAAnalysis>(F).getMSSA();
  auto &DT = AM.getResult<DominatorTreeAnalysis>(F);
  MemorySSAUpdater MSSAU(&MSSA);
  bool Changed = simplifyGenericInst(F, MSSAU);
  Changed |= GenericCopyOpt(F, MSSA, MSSAU, DT, AA).runImpl();
  if (Changed) {
    return PreservedAnalyses::none();
  }
  return PreservedAnalyses::all();
}

namespace {
// A context is a type expression, not the address of its temporary args array.
// Only a private, single-assignment array can supply that expression. Reject
// both writes and escapes anywhere in its lifetime (including after the query).
static bool getContextArgs(CallInst &CI, DominatorTree &DT,
                           SmallVectorImpl<Value *> &Args) {
  // Malformed or partially lowered type-info queries can reach this module
  // pass while the frontend is still constructing their context operands.
  // Treat them as non-matching instead of indexing absent operands.
  if (CI.arg_size() < 3)
    return false;
  auto *Count = dyn_cast<ConstantInt>(CI.getArgOperand(1));
  if (!Count || Count->getZExtValue() == 0 || Count->getZExtValue() > 8)
    return false;
  const DataLayout &DL = CI.getModule()->getDataLayout();
  int64_t BaseOffset = 0;
  auto *AI = dyn_cast<AllocaInst>(GetPointerBaseWithConstantOffset(
      CI.getArgOperand(2), BaseOffset, DL));
  if (!AI || BaseOffset != 0 || !AI->isStaticAlloca())
    return false;
  SmallVector<Value *, 16> Work{AI};
  SmallPtrSet<Value *, 16> Seen;
  SmallDenseMap<int64_t, StoreInst *, 8> Stores;
  while (!Work.empty()) {
    Value *V = Work.pop_back_val();
    if (!Seen.insert(V).second)
      continue;
    for (User *U : V->users()) {
      if (isa<BitCastInst>(U) || isa<GetElementPtrInst>(U)) {
        Work.push_back(cast<Value>(U));
        continue;
      }
      if (auto *SI = dyn_cast<StoreInst>(U)) {
        int64_t Offset = 0;
        if (!SI->isSimple() || SI->getValueOperand() == V ||
            GetPointerBaseWithConstantOffset(SI->getPointerOperand(), Offset,
                                             DL) != AI ||
            !DT.dominates(SI, &CI) || Stores.count(Offset))
          return false;
        Stores[Offset] = SI;
        continue;
      }
      auto *II = dyn_cast<IntrinsicInst>(U);
      if (!II || (II->getIntrinsicID() != Intrinsic::cj_get_type_info &&
                  !II->isLifetimeStartOrEnd()))
        return false;
      if (II->getIntrinsicID() == Intrinsic::cj_get_type_info &&
          (II->getArgOperand(2) != V || II != &CI))
        return false;
    }
  }
  unsigned N = Count->getZExtValue();
  if (Stores.size() != N)
    return false;
  for (unsigned I = 0; I != N; ++I) {
    auto It = Stores.find(I * DL.getPointerSize());
    if (It == Stores.end() || !It->second->getValueOperand()->getType()->isPointerTy())
      return false;
    Args.push_back(It->second->getValueOperand());
  }
  return true;
}

static bool isTypeQuery(Value *V) {
  auto *II = dyn_cast<IntrinsicInst>(V);
  return II && II->getIntrinsicID() == Intrinsic::cj_get_type_info;
}

// Compare the callee expression with its actual caller arguments. Loads may be
// compared across the call only when codegen already declares them invariant.
// No name matching, general load CSE, memory attributes or runtime summaries.
static bool sameContextValue(Value *L, Value *R, CallInst &Site,
                             DominatorTree &CallerDT, DominatorTree &CalleeDT,
                             unsigned Depth = 0) {
  if (Depth > 24)
    return false;
  L = L->stripPointerCasts();
  R = R->stripPointerCasts();
  if (auto *A = dyn_cast<Argument>(L))
    if (A->getParent() == Site.getCalledFunction() &&
        A->getArgNo() < Site.arg_size())
      // Actual metadata values are opaque identities in this context. Do not
      // recursively compare two caller queries with the callee's DT or infer
      // an equivalence between independently acquired runtime contexts.
      return Site.getArgOperand(A->getArgNo())->stripPointerCasts() == R;
  if (L == R)
    return true;
  if (auto *LI = dyn_cast<LoadInst>(L)) {
    auto *RI = dyn_cast<LoadInst>(R);
    return RI && LI->isSimple() && RI->isSimple() &&
           LI->getType() == RI->getType() &&
           LI->getMetadata(LLVMContext::MD_invariant_load) &&
           RI->getMetadata(LLVMContext::MD_invariant_load) &&
           sameContextValue(LI->getPointerOperand(), RI->getPointerOperand(),
                            Site, CallerDT, CalleeDT, Depth + 1);
  }
  if (auto *LG = dyn_cast<GetElementPtrInst>(L)) {
    auto *RG = dyn_cast<GetElementPtrInst>(R);
    if (!RG || LG->getSourceElementType() != RG->getSourceElementType() ||
        LG->getNumOperands() != RG->getNumOperands())
      return false;
    for (unsigned I = 0; I != LG->getNumOperands(); ++I)
      if (!sameContextValue(LG->getOperand(I), RG->getOperand(I), Site,
                            CallerDT, CalleeDT, Depth + 1))
        return false;
    return true;
  }
  if (!isTypeQuery(L) || !isTypeQuery(R))
    return false;
  auto &LQ = *cast<CallInst>(L), &RQ = *cast<CallInst>(R);
  // The template itself must be an exact global identity, not a mutable load.
  if (LQ.arg_size() < 3 || RQ.arg_size() < 3 ||
      !isa<GlobalVariable>(LQ.getArgOperand(0)->stripPointerCasts()) ||
      LQ.getArgOperand(0)->stripPointerCasts() !=
          RQ.getArgOperand(0)->stripPointerCasts())
    return false;
  SmallVector<Value *, 8> LA, RA;
  if (!getContextArgs(LQ, CalleeDT, LA) ||
      !getContextArgs(RQ, CallerDT, RA) || LA.size() != RA.size())
    return false;
  for (unsigned I = 0; I != LA.size(); ++I)
    if (!sameContextValue(LA[I], RA[I], Site, CallerDT, CalleeDT, Depth + 1))
      return false;
  return true;
}

// Limit substitutions to the unconditional metadata prologue. In particular,
// do not skip an initializer, unknown call, poll, barrier, or observable store.
static SmallVector<CallInst *, 8> contextPrologue(Function &F) {
  SmallVector<CallInst *, 8> Queries;
  BasicBlock *BB = &F.getEntryBlock();
  unsigned Budget = 128;
  while (BB) {
    for (Instruction &I : *BB) {
      if (!Budget--)
        return Queries;
      if (isTypeQuery(&I)) {
        Queries.push_back(cast<CallInst>(&I));
        continue;
      }
      if (auto *SI = dyn_cast<StoreInst>(&I)) {
        if (SI->isSimple() && isa<AllocaInst>(getUnderlyingObject(SI->getPointerOperand())))
          continue;
      } else if (auto *LI = dyn_cast<LoadInst>(&I)) {
        if (LI->isSimple() && LI->getMetadata(LLVMContext::MD_invariant_load))
          continue;
      } else if (isa<AllocaInst>(I) || isa<CastInst>(I) ||
                 isa<GetElementPtrInst>(I) || isa<DbgInfoIntrinsic>(I) ||
                 isa<CondBrInst, UncondBrInst>(I)) {
        continue;
      }
      return Queries;
    }
    auto *BI = dyn_cast<UncondBrInst>(BB->getTerminator());
    if (!BI || BI->getSuccessor()->getSinglePredecessor() != BB)
      break;
    BB = BI->getSuccessor();
  }
  return Queries;
}

static bool remainsLiveAcross(CallInst &Query, CallInst &Site,
                              PostDominatorTree &PDT) {
  // This is context propagation of metadata which the original caller already
  // needs after the call. It must not extend a TI's lifetime, including through
  // a safepoint/unload. A fresh query with no such live context is left alone.
  SmallVector<Value *, 8> Work{&Query};
  SmallPtrSet<Value *, 8> Seen;
  while (!Work.empty()) {
    Value *V = Work.pop_back_val();
    if (!Seen.insert(V).second)
      continue;
    for (User *U : V->users()) {
      if (isa<BitCastInst>(U) || isa<GetElementPtrInst>(U)) {
        Work.push_back(cast<Value>(U));
        continue;
      }
      auto *I = dyn_cast<Instruction>(U);
      auto *LI = dyn_cast<LoadInst>(U);
      auto *II = dyn_cast<IntrinsicInst>(U);
      // An arbitrary pointer use (comparison, store, return, opaque call) is
      // not a metadata-lifetime witness. Require an existing layout consumer.
      bool LayoutUse =
          (LI && LI->isSimple() && LI->getPointerOperand() == V &&
           LI->getMetadata(LLVMContext::MD_invariant_load)) ||
          (II && II->getIntrinsicID() == Intrinsic::cj_get_field_offset &&
           II->arg_size() >= 1 &&
           II->getArgOperand(0) == V);
      if (LayoutUse && I != &Site &&
          (I->getParent() == Site.getParent()
               ? Site.comesBefore(I)
               : PDT.dominates(I->getParent(), Site.getParent())))
        return true;
    }
  }
  return false;
}

static bool forwardTypeContext(CallInst &Site, FunctionAnalysisManager &AM) {
  Function *Callee = Site.getCalledFunction();
  if (!Callee || !Callee->hasLocalLinkage() || Callee->isDeclaration() ||
      Callee == Site.getFunction() || Callee->isVarArg() ||
      !Callee->hasCangjieGC() ||
      Site.hasFnAttr(Attribute::NoInline) ||
      Site.getFunction()->hasOptNone() || Callee->hasOptNone() ||
      Callee->hasFnAttribute(Attribute::NoInline) ||
      Callee->hasPrefixData() || Callee->hasPrologueData() ||
      Callee->getInstructionCount() > 512 ||
      Site.hasOperandBundles() || Site.isMustTailCall())
    return false;
  Function &Caller = *Site.getFunction();
  if (!isInlineViable(*Callee).isSuccess() ||
      !AttributeFuncs::areInlineCompatible(Caller, *Callee) ||
      !AM.getResult<TargetIRAnalysis>(Caller).areInlineCompatible(&Caller,
                                                                Callee) ||
      !AM.getResult<TargetLibraryAnalysis>(Caller).areInlineCompatible(
          AM.getResult<TargetLibraryAnalysis>(*Callee), false))
    return false;
  auto Queries = contextPrologue(*Callee);
  if (Queries.empty())
    return false;
  DominatorTree CallerDT(*Site.getFunction()), CalleeDT(*Callee);
  PostDominatorTree CallerPDT(*Site.getFunction());
  SmallVector<std::pair<CallInst *, CallInst *>, 8> Matches;
  for (CallInst *Q : Queries) {
    for (Instruction &I : instructions(*Site.getFunction())) {
      if (!isTypeQuery(&I) || !CallerDT.dominates(&I, &Site) ||
          !remainsLiveAcross(*cast<CallInst>(&I), Site, CallerPDT))
        continue;
      if (sameContextValue(Q, &I, Site, CallerDT, CalleeDT)) {
        Matches.emplace_back(Q, cast<CallInst>(&I));
        break;
      }
    }
  }
  if (Matches.empty())
    return false;

  // Check the real call before creating the temporary specialization. A
  // single-use internal clone would receive the last-call-to-static bonus
  // even when the real callee has other live callers. Use the conservative
  // original cost, retaining the normal attribute and cost policy.
  auto GetAC = [&AM](Function &F) -> AssumptionCache & {
    return AM.getResult<AssumptionAnalysis>(F);
  };
  auto GetTLI = [&AM](Function &F) -> const TargetLibraryInfo & {
    return AM.getResult<TargetLibraryAnalysis>(F);
  };
  if (!getInlineCost(Site, getInlineParams(),
                     AM.getResult<TargetIRAnalysis>(*Callee), GetAC, GetTLI))
    return false;

  // Use a temporary internal specialization only as an inlining vehicle. It
  // never reaches codegen, so no managed ABI or hidden-outerTI convention is
  // changed. On inlining failure the original call is kept exactly as it was.
  auto Params = Callee->getFunctionType()->params();
  SmallVector<Type *, 16> Types(Params.begin(), Params.end());
  SmallVector<Value *, 16> Args(Site.arg_begin(), Site.arg_end());
  for (auto Pair : Matches) {
    Types.push_back(Pair.first->getType());
    Args.push_back(Pair.second);
  }
  auto *FT = FunctionType::get(Callee->getReturnType(), Types, false);
  Function *Clone = Function::Create(FT, GlobalValue::InternalLinkage,
                                    Callee->getName() + ".ti.context", Callee->getParent());
  Clone->copyAttributesFrom(Callee);
  ValueToValueMapTy VMap;
  auto NewArg = Clone->arg_begin();
  for (Argument &A : Callee->args()) {
    NewArg->setName(A.getName());
    VMap[&A] = &*NewArg++;
  }
  SmallVector<ReturnInst *, 8> Returns;
  CloneFunctionInto(Clone, Callee, VMap, CloneFunctionChangeType::LocalChangesOnly, Returns);
  for (auto Pair : Matches) {
    auto *Q = cast<Instruction>(VMap[Pair.first]);
    NewArg->setName("ti.context");
    Q->replaceAllUsesWith(&*NewArg++);
    Q->eraseFromParent();
  }
  auto *Call = CallInst::Create(Clone, Args, "", Site.getIterator());
  Call->setCallingConv(Site.getCallingConv());
  Call->setAttributes(Site.getAttributes());
  Call->setDebugLoc(Site.getDebugLoc());
  InlineFunctionInfo IFI;
  // Do not redirect the original call until the temporary call has inlined.
  Site.replaceAllUsesWith(Call);
  if (!InlineFunction(*Call, IFI).isSuccess()) {
    Call->replaceAllUsesWith(&Site);
    Call->eraseFromParent();
    AM.clear(*Clone, Clone->getName());
    Clone->eraseFromParent();
    return false;
  }
  Site.eraseFromParent();
  AM.clear(*Clone, Clone->getName());
  Clone->eraseFromParent();
  return true;
}
} // namespace

PreservedAnalyses CJTypeInfoContext::run(Module &M,
                                       ModuleAnalysisManager &AM) const {
  // Reusing a TI across the inlined body requires its owning native images to
  // remain loaded. The supported x86-64 GNU/Linux ELF runtime pins each image
  // and namespace with NODELETE before publishing metadata and keeps them on
  // logical close (ElfUnloadQuiescence::RetainsNativeImages). Linux alone does
  // not imply that contract: musl, Android and OHOS do not retain images.
  // Keep other architectures, ABIs and unspecified targets unchanged until
  // their runtime retention contract is supported here. Check the module's
  // target, not the compiler host, including for explicit pass invocation.
  const Triple T(M.getTargetTriple());
  if (T.getArch() != Triple::x86_64 || !T.isOSLinux() ||
      T.getEnvironment() != Triple::GNU || !T.isOSBinFormatELF())
    return PreservedAnalyses::all();

  auto &FAM = AM.getResult<FunctionAnalysisManagerModuleProxy>(M).getManager();
  SmallVector<WeakTrackingVH, 32> Sites;
  for (Function &F : M)
    if (!F.isDeclaration() && F.hasGC() && F.getGC() == "cangjie")
      for (Instruction &I : instructions(F))
        if (auto *CI = dyn_cast<CallInst>(&I))
          if (CI->getCalledFunction() && !CI->getCalledFunction()->isIntrinsic())
            Sites.push_back(CI);
  bool Changed = false;
  for (auto &V : Sites)
    if (auto *CI = dyn_cast_or_null<CallInst>(V)) {
      Function *Caller = CI->getFunction();
      if (forwardTypeContext(*CI, FAM)) {
        FAM.invalidate(*Caller, PreservedAnalyses::none());
        Changed = true;
      }
    }
  return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
}
