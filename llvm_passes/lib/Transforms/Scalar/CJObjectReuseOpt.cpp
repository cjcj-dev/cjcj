//===- CJObjectReuseOpt.cpp - -----------------------------------------*- C++
//-*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// This file provides interface to "Cangjie Object Reuse Optimization" pass.
//
// This pass will optimize the scene where intra-function heap objects are
// non-overlappping live range and no escaping. Reuse the allocated memory
// of dead object to reduce the frequency of memory management overhead.
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJObjectReuseOpt.h"

#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/CFG.h"
#include "llvm/Analysis/CaptureTracking.h"
#include "llvm/Analysis/MemoryLocation.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/Constant.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/InstrTypes.h"
#include "llvm/IR/Instruction.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/Pass.h"
#include "llvm/Transforms/Scalar.h"
#include "cjcj/Transforms/Scalar/CJFillMetadata.h"
#include "cjcj/Transforms/Utils/CJSimpleGraphColoring.h"

#include <set>
#include <unordered_map>

using namespace llvm;

#define DEBUG_TYPE "CJObjectReuseOpt"

void CJObjectReuseOpt::clearMap() {
  ReuseHeapVarMap.clear();
  ReuseStackVarMap.clear();
  HeapCJVarToLiveInterval.clear();
  StackCJVarToLiveInterval.clear();
  CJVarToMemEquivalenceVars.clear();
}

/*
  The pass reuses the same bit size of object memory which are
  not escape, lifetime disjoint and the same addrspace.

  Pseudo Code:
  IF sizeof(ClassA) == sizeof(ClassB) &&
     (%Addr0 NOT Escape) && (%Addr1 NOT Escape) &&
     (The AddrSpace of %Addr0 == The AddrSpace of %Addr1) &&
     (The CJLifetime of %Addr0) ∩ (The CJLifetime of %Addr1) == ∅ &&
     dominate(%Addr0, %Addr1)
  THEN During The CJLifetime of %Addr1:
    1. %Addr0 replace %Addr1
    2. %MemEquivalence_of_Addr0 replace The uses of %MemEquivalence_of_Addr0
       (Same Type replace directly, otherwise try to add BitCast Instruction)

  ============== Before CJObjectReuseOpt Pass ===============:

  %Addr0 = AddrSpaceCast %MemPtr, %MemPtrWithAddrSpaceInfo
  Call Ctor<init> %Addr0,  %ClassA_TypeInfo
  %MemEquivalence_Addr0 = BitCast %Addr0, %OtherPointerType_C
  ...
  Call Ctor<init> %Addr1,  %ClassB_TypeInfo
  %MemEquivalence_Addr1 = BitCast %Addr1, %OtherPointerType_C
  Call Foo %MemEquivalence_Addr1, %OtherParam (NOT Escape)

  ============== After CJObjectReuseOpt Pass ===============:

  %Addr0 = AddrSpaceCast %MemPtr, %MemPtrWithAddrSpaceInfo
  Call Ctor<init> %Addr0,  %ClassA_TypeInfo
  %MemEquivalence_Addr0 = BitCast %Addr0, %OtherPointerType_C
  ...
  Call Ctor<init> %Addr0,  %ClassB_TypeInfo
  %MemEquivalence_Addr1 = BitCast %Addr0, %OtherPointerType_C
  Call Foo %MemEquivalence_Addr0, %OtherParam (NOT Escape)

  Note:
  %MemEquivalence_Addr1 has empty uses and
  %MemEquivalence_Addr1 = BitCast %Addr0, %OtherPointerType_C
  will be remove by the DCE pass comes after CJObjectReuseOpt Pass
*/

bool CJObjectReuseOpt::runImpl(Function &F,
                               FunctionVarLifeTimeResult &LifeTimeResult,
                               AliasAnalysis &AA, DominatorTree &DT,
                               LoopInfo &) {
  clearMap();
  CandidateReuseMap HeapVars;
  CandidateReuseMap StackVars;
  SmallPtrSet<const Value *, 32> EphValues;
  BatchAAResults BatchAA(AA);
#ifndef NDEBUG
  LLVM_DEBUG(dbgs() << "CJObjectReuseOpt start in : " << F.getName().str()
                    << "\n");
#endif
  collectNoEscapeValue(F, HeapVars, StackVars);
  adjustForReuseByLiveInterval(F, HeapVars, StackVars, LifeTimeResult, BatchAA);
  bool Changed = transformForMemReuse(DT, LifeTimeResult);
#ifndef NDEBUG
  if (Changed) {
    LLVM_DEBUG(dbgs() << "CJObjectReuseOpt changed in : " << F.getName().str()
                      << "\n");
  }
  LLVM_DEBUG(dbgs() << "CJObjectReuseOpt end in : " << F.getName().str()
                    << "\n");
#endif
  return Changed;
}

PreservedAnalyses CJObjectReuseOpt::run(Function &F,
                                        FunctionAnalysisManager &FAM) {
  auto &LifeTimeResult = FAM.getResult<CJFunctionVarLifeTime>(F);
  auto &AA = FAM.getResult<AAManager>(F);
  auto &DT = FAM.getResult<DominatorTreeAnalysis>(F);
  auto &LI = FAM.getResult<LoopAnalysis>(F);
  if (runImpl(F, LifeTimeResult, AA, DT, LI)) {
    return PreservedAnalyses::none();
  }
  return PreservedAnalyses::all();
}

inline static bool isTypeHasPadding(Type *AddrElemType, const DataLayout &DL) {
  if (auto *ST = dyn_cast<StructType>(AddrElemType)) {
    auto *SL = DL.getStructLayout(ST);
    if (SL->hasPadding()) {
      return true;
    }
    uint64_t EndOffset = SL->getSizeInBytes();
    uint64_t Offset = 0;
    while (Offset < EndOffset) {
      unsigned Index = SL->getElementContainingOffset(Offset);
      Type *ElementTy = ST->getElementType(Index);
      uint64_t ElementSize = DL.getTypeAllocSize(ElementTy).getFixedValue();
      if (isTypeHasPadding(ElementTy, DL)) {
        return true;
      }
      Offset += ElementSize;
    }
  } else if (auto *AT = dyn_cast<ArrayType>(AddrElemType)) {
    Type *ElementTy = AT->getArrayElementType();
    return isTypeHasPadding(ElementTy, DL);
  } else if (auto *VT = dyn_cast<VectorType>(AddrElemType)) {
    Type *ElementTy = VT->getScalarType();
    return isTypeHasPadding(ElementTy, DL);
  }

  return false;
}

static const Instruction *getObjectAllocation(const Value *V) {
  SmallPtrSet<const Value *, 8> Visited;
  while (auto *I = dyn_cast<Instruction>(V)) {
    if (!Visited.insert(I).second)
      return nullptr;
    if (isa<AllocaInst>(I))
      return I;
    if (auto *CB = dyn_cast<CallBase>(I))
      return CB->getIntrinsicID() == Intrinsic::cj_malloc_object ? I : nullptr;

    // These operations preserve the base address of the entire allocation.
    if (isa<BitCastInst, AddrSpaceCastInst>(I))
      V = I->getOperand(0);
    else if (auto *Phi = dyn_cast<PHINode>(I);
             Phi && Phi->getNumIncomingValues() == 1)
      V = Phi->getIncomingValue(0);
    else
      return nullptr;
  }
  return nullptr;
}

static bool hasMatchingAllocationSize(const Instruction *Allocation,
                                      uint64_t ByteSize, const DataLayout &DL) {
  if (auto *AI = dyn_cast<AllocaInst>(Allocation)) {
    auto *Count = dyn_cast<ConstantInt>(AI->getArraySize());
    TypeSize ElemSize = DL.getTypeAllocSize(AI->getAllocatedType());
    if (!Count || ElemSize.isScalable())
      return false;
    uint64_t ElemBytes = ElemSize.getFixedValue();
    // Check the element count without overflowing a byte-size product.
    return ElemBytes && ByteSize % ElemBytes == 0 &&
           Count->equalsInt(ByteSize / ElemBytes);
  }

  auto *Malloc = cast<CallBase>(Allocation);
  auto *Size = dyn_cast<ConstantInt>(Malloc->getArgOperand(1));
  auto *TI = dyn_cast<GlobalVariable>(
      Malloc->getArgOperand(0)->stripPointerCasts());
  // Runtime lowering may reload the size from mutable allocation TypeInfo or
  // select a specialized allocator when MallocType is present.
  return Size && Size->equalsInt(ByteSize) &&
         !Malloc->getMetadata("MallocType") &&
         (Malloc->getMetadata("TrustedSize") ||
          (TI && TI->hasAttribute("NotModifiableClass")));
}

namespace {
// Capture tracker for stack-backed objects. Constructor receivers are usually
// not marked nocapture, so a call that passes the object as the receiver of a
// constructor is accepted only when the constructor body itself is known not
// to capture it. Every other capture rejects the object.
struct StackObjectCaptureTracker : public CaptureTracker {
  bool Captured = false;

  void tooManyUses() override { Captured = true; }

  Action captured(const Use *U, UseCaptureInfo) override {
    if (isNonCapturingConstructorReceiver(*U))
      return Continue;
    Captured = true;
    return Stop;
  }

private:
  static bool isNonCapturingConstructorReceiver(const Use &U) {
    const auto *CB = dyn_cast<CallBase>(U.getUser());
    if (!CB || !CB->isArgOperand(&U) || CB->getArgOperandNo(&U) != 0)
      return false;
    const Function *Callee = CB->getCalledFunction();
    if (!Callee || !Callee->getName().contains("<init>") ||
        !Callee->hasExactDefinition() || Callee->isVarArg() ||
        Callee->arg_empty() ||
        CB->getFunctionType() != Callee->getFunctionType())
      return false;
    // Only look one level deep: a receiver passed on to another call without
    // nocapture counts as captured.
    return !PointerMayBeCaptured(Callee->getArg(0), /*ReturnCaptures=*/true,
                                 /*StoreCaptures=*/true);
  }
};
} // namespace

static bool mayBeCapturedStackObject(const AllocaInst *Allocation) {
  StackObjectCaptureTracker Tracker;
  PointerMayBeCaptured(Allocation, &Tracker);
  return Tracker.Captured;
}

void CJObjectReuseOpt::collectNoEscapeValue(Function &F,
                                          CandidateReuseMap &HeapVars,
                                          CandidateReuseMap &StackVars) {
  constexpr StringRef CONSTRUCTOR_KEY_WORD = "<init>";
  constexpr unsigned BYTE_BIT_WIDTH = 8;
  const DataLayout &DL = F.getParent()->getDataLayout();
  for (auto &I : instructions(F)) {
    if (auto *CB = dyn_cast<CallBase>(&I)) {
      Function *Callee = CB->getCalledFunction();
      // Argument promotion can leave the constructor name on a function
      // whose receiver and TypeInfo are no longer separate operands.
      if (Callee && CB->arg_size() >= 2 &&
          Callee->getName().contains(CONSTRUCTOR_KEY_WORD)) {
        Value *Addr = CB->getArgOperand(0);
        // Class receivers are managed pointers, including those backed by
        // native stack allocations.
        if (!Addr->getType()->isPointerTy() ||
            Addr->getType()->getPointerAddressSpace() != 1) {
          continue;
        }
        auto *GV =
            dyn_cast<GlobalVariable>(CB->getArgOperand(CB->arg_size() - 1));
        if (!GV || !GV->hasInitializer() ||
            !GV->hasAttribute("NotModifiableClass")) {
          continue;
        }
        auto *ClassInfo = GV->getInitializer();
        if (ClassInfo->getNumOperands() <= ClassInfoFieldType::CIT_SIZE) {
          continue;
        }
        auto *SizeCI = dyn_cast<ConstantInt>(
            ClassInfo->getOperand(ClassInfoFieldType::CIT_SIZE));
        if (!SizeCI) {
          continue;
        }
        uint64_t ByteSize = SizeCI->getValue().getLimitedValue();
        if (ByteSize == 0 || ByteSize > UINT64_MAX / BYTE_BIT_WIDTH) {
          continue;
        }
        const Instruction *Allocation = getObjectAllocation(Addr);
        if (!Allocation || !hasMatchingAllocationSize(Allocation, ByteSize, DL))
          continue;

        // Reuse rewrites the whole allocation, so every pointer derived from
        // it must stay local, not just the receiver: the allocation itself or
        // a sibling cast of it may be stored, returned or passed to a
        // capturing call while the receiver only reaches the constructor.
        auto *StackAllocation = dyn_cast<AllocaInst>(Allocation);
        bool IsStack = StackAllocation != nullptr;
        if (IsStack ? mayBeCapturedStackObject(StackAllocation)
                    : PointerMayBeCaptured(Allocation, /*ReturnCaptures=*/true,
                                           /*StoreCaptures=*/true))
          continue;

        uint64_t BitSize = ByteSize * BYTE_BIT_WIDTH;
        (IsStack ? StackVars : HeapVars)[BitSize].push_back(CB);
#ifndef NDEBUG
        LLVM_DEBUG(dbgs() << "BitSize: " << std::to_string(BitSize)
                          << ", no escape CB:" << *CB << "\n");
#endif
      }
    }
  }
}

void CJObjectReuseOpt::adjustForReuseByLiveInterval(
    Function &F, CandidateReuseMap &HeapVars, CandidateReuseMap &StackVars,
    FunctionVarLifeTimeResult &LifeTimeResult, BatchAAResults &AARes) {
  // Note in SSA form, one CJ var can map to multiple SSA vars
  // The CJVarLifeTime = ∪ {The SSA Var lifetime of memEquivalence}
  auto CalculateLiveIntervalForCJVar =
      [this, &F, &LifeTimeResult,
       &AARes](CandidateReuseMap &InputMap) -> CJVarToLiveIntervalMap {
    CJVarToLiveIntervalMap CJVarToLiveInterval;
    for (auto &[BitSize, VarArr] : InputMap) {
      std::set<CallBase *> SkipCB;
      for (auto *CJVar : VarArr) {
        if (!LifeTimeResult.InstrsToIndex.count(CJVar)) {
          SkipCB.insert(CJVar);
          continue;
        }
        bool AddCJVarToLiveIntervalMap = true;
        auto CJVarLiveInterval =
            LifeTimeResult.SSAVarToLiveInterval.lookup(CJVar->getArgOperand(0));
        MemoryLocation CJVarLoc = MemoryLocation(
            CJVar->getArgOperand(0), LocationSize::precise(BitSize));
        for (auto &Instr : instructions(F)) {
          if (!LifeTimeResult.SSAVarToLiveInterval.count(&Instr)) {
            continue;
          }
          if (&Instr != CJVar) {
            AliasResult AliasRes =
                AARes.alias(CJVarLoc, MemoryLocation::getAfter(&Instr));
            // MayAlias means we couldn't decide whether to replace mem or not,
            // PartialAlias means we should replace mem partly, currently not
            // support.
            // The rewrite below substitutes memory-equivalent addresses only;
            // it cannot preserve an interior field offset. In particular, SROA
            // may hoist a field GEP before the constructor's live interval, so
            // replacing the constructor receiver does not redirect that GEP.
            // CJ alias analysis can report NoAlias for scalar fields of a GC
            // record. Check the common allocation independently of that result
            // before accepting a whole-object reuse candidate.
            Value *Receiver = CJVar->getArgOperand(0);
            bool HasInteriorAddress =
                getUnderlyingObject(&Instr) == getUnderlyingObject(Receiver) &&
                Instr.stripPointerCasts() != Receiver->stripPointerCasts();
            if (HasInteriorAddress || AliasRes == AliasResult::MayAlias ||
                AliasRes == AliasResult::PartialAlias) {
              AddCJVarToLiveIntervalMap = false;
              SkipCB.insert(CJVar);
              break;
            }
            if (AliasRes == AliasResult::MustAlias &&
                LifeTimeResult.SSAVarToLiveInterval[&Instr].second >=
                    LifeTimeResult.InstrsToIndex[CJVar]) {
              this->CJVarToMemEquivalenceVars[CJVar].insert(&Instr);
#ifndef NDEBUG
        LLVM_DEBUG({
          dbgs() << "CJ Var: " << *CJVar << "\n";
          dbgs() << "MemEquivalenceVar: " << Instr << "\n"
                 << "MemEquivalenceVar LiveInterval = {"
                 << std::to_string(LifeTimeResult.SSAVarToLiveInterval[&Instr].first) << ", "
                 << std::to_string(LifeTimeResult.SSAVarToLiveInterval[&Instr].second) << "}"
                 << "\n";
        });
#endif
              CJVarLiveInterval =
                  FunctionVarLifeTimeResult::combineLifeInterval(
                      CJVarLiveInterval,
                      LifeTimeResult.SSAVarToLiveInterval[&Instr]);
            }
          }
        }
        if (!AddCJVarToLiveIntervalMap) {
          continue;
        }
        CJVarLiveInterval.first = LifeTimeResult.InstrsToIndex[CJVar];
        if (CJVarLiveInterval.second < CJVarLiveInterval.first) {
          SkipCB.insert(CJVar);
          continue;
        }
        CJVarToLiveInterval[CJVar] = CJVarLiveInterval;
#ifndef NDEBUG
        LLVM_DEBUG({
          dbgs() << "CJ Var: " << *CJVar << "\n";
          dbgs() << "CJVarLiveInterval = {"
                 << std::to_string(CJVarLiveInterval.first) << ", "
                 << std::to_string(CJVarLiveInterval.second) << "}"
                 << "\n";
        });
#endif
      }
      // remove skip CB from candidateReuseMap
      for (auto *CB : SkipCB) {
        VarArr.erase(std::remove(VarArr.begin(), VarArr.end(), CB),
                     VarArr.end());
      }
    }
    return CJVarToLiveInterval;
  };

  HeapCJVarToLiveInterval = CalculateLiveIntervalForCJVar(HeapVars);
  StackCJVarToLiveInterval = CalculateLiveIntervalForCJVar(StackVars);

  auto SplitNonOverlappingCJVar =
      [](CandidateReuseMap &InputMap, ReuseMultiMap &OutputMap,
         CJVarToLiveIntervalMap &CJVarToLiveInterval) {
        // Split the CJ var in the fixed bitsize VarArr by disjoint live
        // interval
        for (auto &[BitSize, VarArr] : InputMap) {
          bool AllCJVarsHaveLiveInterval = true;
          for (auto *CB : VarArr) {
            if (CJVarToLiveInterval.count(CB) == 0) {
              AllCJVarsHaveLiveInterval = false;
              break;
            }
          }
          if (!AllCJVarsHaveLiveInterval) {
            continue;
          }
          // Use graph color algorithm to collect CJVars which can be reused
          InstrLiveIntervalConflictGraph ILICG =
              InstrLiveIntervalConflictGraph(VarArr, CJVarToLiveInterval);
          SimpleGraphColoring<InstrLiveIntervalConflictGraph *> GraphColoring(
              &ILICG);
          GraphColoring.color();
          std::vector<SmallVector<CallBase *, 4>> Temp(
              GraphColoring.getColorNum(), SmallVector<CallBase *, 4>{});
          for (auto &[Node, Color] : GraphColoring.getColorMapRes()) {
            Temp[Color - 1].push_back(dyn_cast<CallBase>(Node->getInstr()));
          }
          for (auto &ReuseGroup : Temp) {
            if (ReuseGroup.size() > 1) {
              OutputMap.insert({BitSize, ReuseGroup});
            }
#ifndef NDEBUG
            LLVM_DEBUG({
              dbgs() << "SameColorGroup BitSize: " << std::to_string(BitSize)
                     << "\n";
              for (auto *CB : ReuseGroup) {
                dbgs() << *CB << "\n";
              }
            });
#endif
          }
        }
      };

  SplitNonOverlappingCJVar(HeapVars, ReuseHeapVarMap, HeapCJVarToLiveInterval);
  SplitNonOverlappingCJVar(StackVars, ReuseStackVarMap,
                           StackCJVarToLiveInterval);
}

bool CJObjectReuseOpt::transformForMemReuse(
    DominatorTree &DT, FunctionVarLifeTimeResult &LifeTimeResult) {
  bool Changed = false;

  auto ReplaceUseBetweenCJValLifeTime =
      [&LifeTimeResult](Value *Replacee, Value *Replacer, CallBase *CJVar,
                        CJVarToLiveIntervalMap &CJVarLifeTimeMap) {
        Value *FinalReplacer = Replacer;
        if (Replacer->getType() != Replacee->getType()) {
          IRBuilder<> IRB(CJVar);
          bool SameAddrSpace = getUnderlyingObject(Replacer)
                                   ->getType()
                                   ->getPointerAddressSpace() ==
                               Replacee->getType()->getPointerAddressSpace();
          if (!SameAddrSpace) {
            FinalReplacer =
                IRB.CreateBitCast(getUnderlyingObject(Replacer),
                                  getUnderlyingObject(Replacee)->getType());
            FinalReplacer =
                IRB.CreateAddrSpaceCast(FinalReplacer, Replacee->getType());
          } else {
            FinalReplacer = IRB.CreateBitCast(getUnderlyingObject(Replacer),
                                              Replacee->getType());
          }
        }
        Replacee->replaceUsesWithIf(
            FinalReplacer,
            [&LifeTimeResult, &CJVarLifeTimeMap, &CJVar
#ifndef NDEBUG
             ,
             &FinalReplacer
#endif
        ](Use &U) -> bool {
              auto *Instr = dyn_cast<Instruction>(U.getUser());
              bool DoReplace = LifeTimeResult.InstrsToIndex[Instr] >=
                                   CJVarLifeTimeMap[CJVar].first &&
                               LifeTimeResult.InstrsToIndex[Instr] <=
                                   CJVarLifeTimeMap[CJVar].second;
#ifndef NDEBUG
              if (DoReplace) {
                LLVM_DEBUG({
                  dbgs() << "FinalReplacer : "
                         << *dyn_cast<Instruction>(FinalReplacer) << "\n";
                  dbgs() << "BeReplaced : " << *Instr << "\n";
                  dbgs() << "=================================" << "\n";
                });
              }
#endif
              return DoReplace;
            });
      };

  auto ReplaceValueForReuse =
      [this, &Changed, &DT, &LifeTimeResult, &ReplaceUseBetweenCJValLifeTime](
          ReuseMultiMap &InputMap, CJVarToLiveIntervalMap &CJVarLifeTimeMap) {
        for (auto &[BitSize, VarArr] : InputMap) {
          std::sort(VarArr.begin(), VarArr.end(),
                    [&LifeTimeResult](CallBase *LHS, CallBase *RHS) {
                      return LifeTimeResult.InstrsToIndex[LHS] <
                             LifeTimeResult.InstrsToIndex[RHS];
                    });
          std::set<size_t> HaveBeenReplacedIndex;
          for (size_t ReplacerIndex = 0; ReplacerIndex < VarArr.size() - 1;
               ++ReplacerIndex) {
            if (HaveBeenReplacedIndex.count(ReplacerIndex)) {
              continue;
            }
            auto *ReplacerCB = VarArr[ReplacerIndex];
            std::unordered_map<Type *, Value *> ReplacerTypeToValue;
            auto &ReplacerMemEquivalence =
                this->CJVarToMemEquivalenceVars[ReplacerCB];
            for (auto *E : ReplacerMemEquivalence) {
              if (ReplacerTypeToValue.count(E->getType())) {
                continue;
              }
              ReplacerTypeToValue[E->getType()] = E;
            }
            for (size_t BeReplacedIndex = ReplacerIndex + 1;
                 BeReplacedIndex < VarArr.size(); ++BeReplacedIndex) {
              auto *BeReplacedCB = VarArr[BeReplacedIndex];
              if (HaveBeenReplacedIndex.count(BeReplacedIndex)) {
                continue;
              }
              Value *ReuseAddr = ReplacerCB->getArgOperand(0);
              Value *BeReplacedAddr = BeReplacedCB->getArgOperand(0);
              // when addr type isn't the same and one of them has padding,
              // the replacement is not allowed for SROA pass may generates
              // undef behavior instruction caused by using padding data.
              const auto &DL = dyn_cast<Instruction>(ReuseAddr)->getModule()->getDataLayout();
              Type *ReplaceElemType =
                  getCJPointeeType(getObjectAllocation(ReuseAddr));
              Type *BeReplaceElemType =
                  getCJPointeeType(getObjectAllocation(BeReplacedAddr));
              if (!ReplaceElemType || !BeReplaceElemType ||
                  !ReplaceElemType->isSized() || !BeReplaceElemType->isSized() ||
                  (ReplaceElemType != BeReplaceElemType &&
                   (isTypeHasPadding(ReplaceElemType, DL) ||
                    isTypeHasPadding(BeReplaceElemType, DL)))) {
                continue;
              }
              if (ReuseAddr->getType()->getPointerAddressSpace() !=
                  BeReplacedAddr->getType()->getPointerAddressSpace()) {
                continue;
              }
              if (!DT.dominates(ReplacerCB->getParent(),
                                BeReplacedCB->getParent())) {
                continue;
              }
#ifndef NDEBUG
              LLVM_DEBUG({
                dbgs() << "ReplacerCB : " << *ReplacerCB << "\n";
                dbgs() << "BeReplacedCB : " << *BeReplacedCB << "\n";
                dbgs() << "=================================" << "\n";
              });
#endif
              // Reusing an allocation across two object lifetimes invalidates
              // single-lifetime !cj.final immutability on loads derived from
              // either allocation.
              auto StripFinalMD = [](Value *Root) {
                const unsigned FinalKind =
                    Root->getContext().getMDKindID("cj.final");
                SmallVector<Value *, 8> Worklist = {Root};
                SmallPtrSet<Value *, 16> Seen;
                while (!Worklist.empty()) {
                  Value *V = Worklist.pop_back_val();
                  if (!Seen.insert(V).second)
                    continue;
                  for (User *U : V->users()) {
                    auto *UI = dyn_cast<Instruction>(U);
                    if (!UI)
                      continue;
                    if (auto *LI = dyn_cast<LoadInst>(UI)) {
                      if (LI->getMetadata(FinalKind))
                        LI->setMetadata(FinalKind, nullptr);
                    } else if (isa<GetElementPtrInst, BitCastInst,
                                   AddrSpaceCastInst, PHINode, SelectInst>(UI)) {
                      Worklist.push_back(UI);
                    }
                  }
                }
              };
              StripFinalMD(ReuseAddr);
              StripFinalMD(BeReplacedAddr);
              ReplaceUseBetweenCJValLifeTime(BeReplacedAddr, ReuseAddr,
                                             BeReplacedCB, CJVarLifeTimeMap);
              auto &BeReplacedMemEquivalence =
                  this->CJVarToMemEquivalenceVars[BeReplacedCB];
              for (auto *V : BeReplacedMemEquivalence) {
                if (V == BeReplacedAddr) {
                  continue;
                }
                Value *ReplacerMemEquivalenceAddr = ReuseAddr;
                if (ReplacerTypeToValue.count(V->getType())) {
                  ReplacerMemEquivalenceAddr =
                      ReplacerTypeToValue[V->getType()];
                }
                ReplaceUseBetweenCJValLifeTime(V, ReplacerMemEquivalenceAddr,
                                               BeReplacedCB, CJVarLifeTimeMap);
              }
              HaveBeenReplacedIndex.insert(BeReplacedIndex);
              Changed = true;
            }
          }
        }
      };

  ReplaceValueForReuse(ReuseHeapVarMap, HeapCJVarToLiveInterval);
  ReplaceValueForReuse(ReuseStackVarMap, StackCJVarToLiveInterval);

  return Changed;
}
