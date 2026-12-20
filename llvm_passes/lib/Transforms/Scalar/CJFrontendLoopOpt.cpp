//===- CJFrontendLoopOpt.cpp - Cangjie loop & string-literal opts ---------===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//

#include "llvm/Transforms/Scalar/CJFrontendLoopOpt.h"

#include "llvm/ADT/DenseMap.h"
#include <optional>
using std::optional;
#include "llvm/ADT/ScopeExit.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/Analysis/AssumptionCache.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/Analysis/ScalarEvolution.h"
#include "llvm/Analysis/ScalarEvolutionExpressions.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/Transforms/Utils/LCSSA.h"
#include "llvm/Transforms/Utils/LoopPeel.h"
#include "llvm/Transforms/Utils/LoopSimplify.h"
#include "llvm/Transforms/Utils/LoopUtils.h"
#include <algorithm>
#include <cstdint>
#include <limits>
#include <utility>
#include <vector>

using namespace llvm;

#define DEBUG_TYPE "cj-frontend-loop-opt"

namespace {

//===----------------------------------------------------------------------===//
// String literal backing-read CSE and read-only slot deduplication
//===----------------------------------------------------------------------===//

bool isCjStringBackingRead(const Instruction *Inst,
                           const GlobalVariable *BackingGV) {
  const auto *Call = dyn_cast_or_null<CallInst>(Inst);
  if (!Call || Call->arg_size() < 1)
    return false;
  if (Call->getIntrinsicID() != Intrinsic::cj_gcread_static_ref) {
    const Function *Callee = Call->getCalledFunction();
    if (!Callee || Callee->getName() != "llvm.cj.gcread.static.ref")
      return false;
  }
  return Call->getArgOperand(0)->stripPointerCasts() == BackingGV;
}

bool getStringStructFieldIndex(const Value *Ptr, const AllocaInst *AI,
                               int &FieldIdx) {
  if (Ptr == AI) {
    FieldIdx = 0;
    return true;
  }
  const auto *GEP = dyn_cast<GetElementPtrInst>(Ptr);
  if (!GEP || GEP->getPointerOperand()->stripPointerCasts() != AI ||
      GEP->getSourceElementType() != AI->getAllocatedType())
    return false;
  if (GEP->getNumIndices() == 1) {
    const auto *Idx0 = dyn_cast<ConstantInt>(GEP->getOperand(1));
    if (!Idx0 || !Idx0->isZero())
      return false;
    FieldIdx = 0;
    return true;
  }
  if (GEP->getNumIndices() != 2)
    return false;
  const auto *Idx0 = dyn_cast<ConstantInt>(GEP->getOperand(1));
  const auto *Idx1 = dyn_cast<ConstantInt>(GEP->getOperand(2));
  if (!Idx0 || !Idx0->isZero() || !Idx1)
    return false;
  const uint64_t Field = Idx1->getZExtValue();
  if (Field > 2)
    return false;
  FieldIdx = static_cast<int>(Field);
  return true;
}

GlobalVariable *extractConstStringStartGV(const Value *Val,
                                          LoadInst *&StartLoadOut) {
  auto *Load = dyn_cast<LoadInst>(const_cast<Value *>(Val));
  if (!Load || !Load->isSimple())
    return nullptr;
  const Value *Ptr = Load->getPointerOperand();
  const GlobalVariable *GV = nullptr;
  if (const auto *CE = dyn_cast<ConstantExpr>(Ptr)) {
    if (CE->getOpcode() == Instruction::GetElementPtr &&
        CE->getNumOperands() == 3) {
      const auto *Idx0 = dyn_cast<ConstantInt>(CE->getOperand(1));
      const auto *Idx1 = dyn_cast<ConstantInt>(CE->getOperand(2));
      if (Idx0 && Idx0->isZero() && Idx1 && Idx1->getZExtValue() == 1)
        GV = dyn_cast<GlobalVariable>(CE->getOperand(0)->stripPointerCasts());
    }
  } else if (const auto *GEP = dyn_cast<GetElementPtrInst>(Ptr)) {
    if (GEP->getNumIndices() == 2) {
      const auto *Idx0 = dyn_cast<ConstantInt>(GEP->getOperand(1));
      const auto *Idx1 = dyn_cast<ConstantInt>(GEP->getOperand(2));
      if (Idx0 && Idx0->isZero() && Idx1 && Idx1->getZExtValue() == 1)
        GV = dyn_cast<GlobalVariable>(
            GEP->getPointerOperand()->stripPointerCasts());
    }
  }
  if (!GV || !GV->isConstant() || !GV->hasPrivateLinkage())
    return nullptr;
  StartLoadOut = Load;
  return const_cast<GlobalVariable *>(GV);
}

bool isReadOnlyCjStringCallee(const CallBase *CB, unsigned ArgNo) {
  return CB->onlyReadsMemory(ArgNo) || CB->onlyReadsMemory();
}

struct VerifiedStringLiteralSlot {
  AllocaInst *AI = nullptr;
  CallInst *MemsetCall = nullptr;
  StoreInst *Store0 = nullptr;
  StoreInst *Store1 = nullptr;
  StoreInst *Store2 = nullptr;
  StoreInst *LastInitStore = nullptr;
  LoadInst *StartLoad = nullptr;
  GlobalVariable *ConstStringGV = nullptr;
  uint64_t ByteCount = 0;
  SmallVector<Instruction *, 4> InitHelpers;
};

bool analyzeStringLiteralSlot(AllocaInst *AI, const GlobalVariable *BackingGV,
                              const DominatorTree &DT,
                              VerifiedStringLiteralSlot &Out) {
  if (!AI->isStaticAlloca())
    return false;
  const auto *ST = dyn_cast<StructType>(AI->getAllocatedType());
  if (!ST || !ST->hasName() || ST->getName() != "record.std.core:String" ||
      ST->getNumElements() != 3)
    return false;

  Out.AI = AI;
  SmallVector<Instruction *, 8> NonInitUsers;
  SmallVector<Value *, 8> Worklist{AI};
  SmallPtrSet<const Value *, 16> Visited{AI};

  while (!Worklist.empty()) {
    Value *Cur = Worklist.pop_back_val();
    for (Use &U : Cur->uses()) {
      auto *Inst = dyn_cast<Instruction>(U.getUser());
      if (!Inst)
        return false;
      if (auto *BC = dyn_cast<BitCastInst>(Inst)) {
        if (Visited.insert(BC).second)
          Worklist.push_back(BC);
        continue;
      }
      if (auto *GEP = dyn_cast<GetElementPtrInst>(Inst)) {
        if (GEP->getPointerOperand() != Cur)
          return false;
        if (Visited.insert(GEP).second)
          Worklist.push_back(GEP);
        continue;
      }
      if (auto *SI = dyn_cast<StoreInst>(Inst)) {
        if (!SI->isSimple() || SI->getPointerOperand() != Cur ||
            SI->getValueOperand() == Cur)
          return false;
        int FieldIdx = -1;
        if (!getStringStructFieldIndex(Cur, AI, FieldIdx))
          return false;
        if (FieldIdx == 0) {
          if (Out.Store0 ||
              !isCjStringBackingRead(dyn_cast<Instruction>(SI->getValueOperand()),
                                     BackingGV))
            return false;
          Out.Store0 = SI;
        } else if (FieldIdx == 1) {
          LoadInst *Load = nullptr;
          GlobalVariable *GV =
              extractConstStringStartGV(SI->getValueOperand(), Load);
          if (Out.Store1 || !GV)
            return false;
          Out.Store1 = SI;
          Out.ConstStringGV = GV;
          Out.StartLoad = Load;
        } else if (FieldIdx == 2) {
          const auto *CI = dyn_cast<ConstantInt>(SI->getValueOperand());
          if (Out.Store2 || !CI)
            return false;
          Out.Store2 = SI;
          Out.ByteCount = CI->getZExtValue();
        } else {
          return false;
        }
        if (auto *Helper = dyn_cast<Instruction>(Cur)) {
          if (Helper != AI && !llvm::is_contained(Out.InitHelpers, Helper))
            Out.InitHelpers.push_back(Helper);
        }
        continue;
      }
      if (auto *LI = dyn_cast<LoadInst>(Inst)) {
        if (!LI->isSimple())
          return false;
        NonInitUsers.push_back(Inst);
        continue;
      }
      if (auto *MC = dyn_cast<MemCpyInst>(Inst)) {
        if (MC->getRawDest() == Cur)
          return false;
        NonInitUsers.push_back(Inst);
        continue;
      }
      if (auto *CB = dyn_cast<CallBase>(Inst)) {
        const Function *Callee = CB->getCalledFunction();
        if (Callee && (Callee->getName() == "llvm.cj.memset" ||
                       Callee->getName().starts_with("llvm.cj.memset."))) {
          if (Out.MemsetCall || Inst->getParent() != AI->getParent() ||
              U.getOperandNo() != 0)
            return false;
          Out.MemsetCall = dyn_cast<CallInst>(CB);
          if (!Out.MemsetCall)
            return false;
          if (auto *Helper = dyn_cast<Instruction>(Cur)) {
            if (Helper != AI && !llvm::is_contained(Out.InitHelpers, Helper))
              Out.InitHelpers.push_back(Helper);
          }
          continue;
        }
        unsigned ArgNo = U.getOperandNo();
        if (ArgNo >= CB->arg_size() ||
            CB->paramHasAttr(ArgNo, Attribute::StructRet) ||
            !isReadOnlyCjStringCallee(CB, ArgNo))
          return false;
        NonInitUsers.push_back(Inst);
        continue;
      }
      return false;
    }
  }

  if (!Out.Store0 || !Out.Store1 || !Out.Store2 || !Out.ConstStringGV)
    return false;
  BasicBlock *InitBB = Out.Store0->getParent();
  if (Out.Store1->getParent() != InitBB || Out.Store2->getParent() != InitBB)
    return false;
  if (Out.MemsetCall && (!DT.dominates(Out.MemsetCall, Out.Store0) ||
                         !DT.dominates(Out.MemsetCall, Out.Store1) ||
                         !DT.dominates(Out.MemsetCall, Out.Store2)))
    return false;
  StoreInst *Last = Out.Store0;
  if (Last->comesBefore(Out.Store1))
    Last = Out.Store1;
  if (Last->comesBefore(Out.Store2))
    Last = Out.Store2;
  Out.LastInitStore = Last;
  for (Instruction *UserInst : NonInitUsers) {
    if (!DT.dominates(Out.LastInitStore, UserInst))
      return false;
  }
  return true;
}

bool cseCjStringBackingInDomSubtree(DomTreeNode *Node,
                                    GlobalVariable *BackingGV, Value *DomRead) {
  bool Changed = false;
  for (Instruction &Inst : make_early_inc_range(*Node->getBlock())) {
    if (isCjStringBackingRead(&Inst, BackingGV)) {
      if (DomRead) {
        Inst.replaceAllUsesWith(DomRead);
        Inst.eraseFromParent();
        Changed = true;
      } else {
        DomRead = &Inst;
      }
    }
  }
  for (DomTreeNode *Child : Node->children())
    Changed |= cseCjStringBackingInDomSubtree(Child, BackingGV, DomRead);
  return Changed;
}

using StringLitKey = std::pair<GlobalVariable *, uint64_t>;

void collectStringLiteralDedupInDomSubtree(
    DomTreeNode *Node,
    const DenseMap<Instruction *, VerifiedStringLiteralSlot *> &ByLastStore,
    DenseMap<StringLitKey, AllocaInst *> &ActiveSlots,
    SmallVectorImpl<std::pair<VerifiedStringLiteralSlot *, AllocaInst *>>
        &Replacements) {
  SmallVector<StringLitKey, 8> Inserted;
  for (Instruction &Inst : *Node->getBlock()) {
    auto It = ByLastStore.find(&Inst);
    if (It == ByLastStore.end())
      continue;
    VerifiedStringLiteralSlot *Slot = It->second;
    StringLitKey Key{Slot->ConstStringGV, Slot->ByteCount};
    auto Active = ActiveSlots.find(Key);
    if (Active != ActiveSlots.end()) {
      Replacements.push_back({Slot, Active->second});
    } else {
      ActiveSlots[Key] = Slot->AI;
      Inserted.push_back(Key);
    }
  }
  for (DomTreeNode *Child : Node->children())
    collectStringLiteralDedupInDomSubtree(Child, ByLastStore, ActiveSlots,
                                          Replacements);
  for (const auto &Key : Inserted)
    ActiveSlots.erase(Key);
}

//===----------------------------------------------------------------------===//
// ArrayView loop peeling and checked-sum loop folding
//===----------------------------------------------------------------------===//

const Value *getArrayViewBackingReadSlot(const Instruction &Inst) {
  const Value *Base = nullptr;
  const Value *SlotVal = nullptr;
  if (const auto *Call = dyn_cast<IntrinsicInst>(&Inst)) {
    if (Call->getIntrinsicID() != Intrinsic::cj_gcread_ref)
      return nullptr;
    Base = Call->getArgOperand(0);
    SlotVal = Call->getArgOperand(1);
  } else if (const auto *Load = dyn_cast<LoadInst>(&Inst)) {
    if (!isManagedAS1RefLoad(*Load))
      return nullptr;
    SlotVal = Load->getPointerOperand();
    Base = getUnderlyingObject(SlotVal);
  } else {
    return nullptr;
  }

  // A native Array argument exposes the view storage to alias analysis.
  // A view fetched from a mutable field may need another read each trip.
  const auto *Backing = dyn_cast<LoadInst>(Base);
  const auto *View =
      Backing
          ? dyn_cast<Argument>(getUnderlyingObject(Backing->getPointerOperand()))
          : nullptr;
  if (!View || View->getDereferenceableBytes() == 0)
    return nullptr;
  const auto *ParamLayout = getCJParamLayout(View->getParent(), View->getArgNo());
  if (!ParamLayout || !ParamLayout->hasName() ||
      ParamLayout->getName() != "record.std.core:Array<T>")
    return nullptr;
  const auto *Slot = dyn_cast<GetElementPtrInst>(SlotVal);
  const auto *Layout =
      Slot ? dyn_cast<StructType>(Slot->getSourceElementType()) : nullptr;
  if (!Layout || !Layout->hasName())
    return nullptr;
  // After InstCombine the zero-offset backing field GEP can disappear.
  if (Layout->getName() == "ArrayLayout.std.core:Array<T>")
    return SlotVal;
  if (Layout->getName() != "record.std.core:Array<T>")
    return nullptr;
  const auto *Element = dyn_cast<GetElementPtrInst>(Slot->getPointerOperand());
  const auto *Array =
      Element ? dyn_cast<StructType>(Element->getSourceElementType()) : nullptr;
  return (Array && Array->hasName() &&
          Array->getName() == "ArrayLayout.std.core:Array<T>")
             ? SlotVal
             : nullptr;
}

bool isArrayViewBackingRead(const Instruction &Inst) {
  return getArrayViewBackingReadSlot(Inst) != nullptr;
}

// This is a profitability test. Loads through an invariant address can still
// change in the loop. LLVM's LICM must independently prove memory invariance.
bool hasInvariantInputs(const Value *Val, const Loop &L, bool CheckedSum,
                        unsigned Depth = 0) {
  if (L.isLoopInvariant(Val))
    return true;
  constexpr unsigned MaxAddressDepth = 8;
  if (Depth == MaxAddressDepth)
    return false;
  const auto *Inst = dyn_cast<Instruction>(Val);
  const auto *Load = dyn_cast_or_null<LoadInst>(Inst);
  const auto *Call = dyn_cast_or_null<IntrinsicInst>(Inst);
  const bool Pure =
      CheckedSum && (isa_and_nonnull<ExtractValueInst>(Inst) ||
                     (Call && Call->getIntrinsicID() ==
                                  Intrinsic::sadd_with_overflow));
  if (!Inst || !(isa<GetElementPtrInst>(Inst) || isa<CastInst>(Inst) ||
                 isa<BinaryOperator>(Inst) || (Load && Load->isSimple()) ||
                 Pure))
    return false;
  return llvm::all_of(Inst->operand_values(), [&](const Value *Operand) {
    return hasInvariantInputs(Operand, L, CheckedSum, Depth + 1);
  });
}

bool canPeelFrontendLoop(Loop &L) {
  if (!L.isInnermost() || !canPeel(&L) || !L.isSafeToClone() ||
      hasDisableAllTransformsHint(&L) ||
      getOptionalIntLoopAttribute(&L, "llvm.loop.peeled.count"))
    return false;
  return llvm::none_of(L.blocks(), [](const BasicBlock *BB) {
    return llvm::any_of(*BB, [](const Instruction &Inst) {
      const auto *Call = dyn_cast<CallBase>(&Inst);
      return Call && Call->isConvergent();
    });
  });
}

bool shouldPeelArrayViewLoop(Loop &L, const DominatorTree &DT,
                             ScalarEvolution &SE) {
  constexpr unsigned MaxBlocks = 16;
  if (L.getNumBlocks() > MaxBlocks || !canPeelFrontendLoop(L))
    return false;
  // Leave short counted loops for normal unrolling. A first-iteration
  // copy is most valuable when the removed reads repeat many times.
  auto *Count = dyn_cast<SCEVConstant>(SE.getExitCount(&L, L.getLoopLatch()));
  if (Count && Count->getAPInt().ult(7))
    return false;
  for (const auto *BB : L.blocks()) {
    if (!DT.dominates(BB, L.getLoopLatch()))
      continue;
    for (const auto &Inst : *BB) {
      if (const Value *Slot = getArrayViewBackingReadSlot(Inst)) {
        if (hasInvariantInputs(Slot, L, /*CheckedSum=*/false))
          return true;
      }
    }
  }
  return false;
}

bool isSignedInt64CheckedAdd(const Instruction &Inst) {
  const auto *Call = dyn_cast<IntrinsicInst>(&Inst);
  return Call && Call->getIntrinsicID() == Intrinsic::sadd_with_overflow &&
         Call->getArgOperand(0)->getType()->isIntegerTy(64);
}

bool mayFoldCheckedSum(const Loop &L) {
  if (!L.isInnermost() || L.getNumBlocks() > 32)
    return false;
  bool HasCheckedAdd = false;
  bool HasConstantExit = false;
  for (const auto *BB : L.blocks()) {
    for (const auto &Inst : *BB) {
      if (const auto *Call = dyn_cast<IntrinsicInst>(&Inst)) {
        if (isSignedInt64CheckedAdd(Inst))
          HasCheckedAdd = true;
        else if (Call->getIntrinsicID() != Intrinsic::expect &&
                 !isa<DbgInfoIntrinsic>(Inst))
          return false;
      } else if (const auto *Store = dyn_cast<StoreInst>(&Inst)) {
        if (!Store->isSimple() || !isa<AllocaInst>(Store->getPointerOperand()))
          return false;
      } else if (Inst.mayHaveSideEffects()) {
        return false;
      }
    }
    const auto *Branch = dyn_cast<BranchInst>(BB->getTerminator());
    if (Branch && Branch->isConditional() && L.isLoopExiting(BB)) {
      const auto *Compare = dyn_cast<ICmpInst>(Branch->getCondition());
      HasConstantExit |=
          Compare && (isa<ConstantInt>(Compare->getOperand(0)) ||
                      isa<ConstantInt>(Compare->getOperand(1)));
    }
  }
  return HasCheckedAdd && HasConstantExit;
}

Value *singleIncomingValue(Value *Val) {
  for (unsigned I = 0; I < 8; ++I) {
    auto *PHI = dyn_cast<PHINode>(Val);
    if (!PHI || PHI->getNumIncomingValues() != 1 ||
        PHI->getIncomingValue(0) == PHI)
      break;
    Val = PHI->getIncomingValue(0);
  }
  return Val;
}

IntrinsicInst *getCheckedAdd(Value *Val, unsigned Component) {
  auto *Extract = dyn_cast<ExtractValueInst>(singleIncomingValue(Val));
  if (!Extract || Extract->getNumIndices() != 1 ||
      *Extract->idx_begin() != Component)
    return nullptr;
  auto *Call = dyn_cast<IntrinsicInst>(Extract->getAggregateOperand());
  return Call && isSignedInt64CheckedAdd(*Call) ? Call : nullptr;
}

BasicBlock *latchExit(Loop &L) {
  auto *Latch = L.getLoopLatch();
  auto *Branch =
      dyn_cast_or_null<BranchInst>(Latch ? Latch->getTerminator() : nullptr);
  if (!Branch || !Branch->isConditional() || !L.isLoopExiting(Latch))
    return nullptr;
  auto *First = Branch->getSuccessor(0);
  auto *Second = Branch->getSuccessor(1);
  if (L.contains(First) == L.contains(Second))
    return nullptr;
  return L.contains(First) ? Second : First;
}

struct CheckedSum {
  PHINode *Accumulator;
  uint64_t RemainingIterations;
  SmallVector<Value *, 8> Terms;
};

std::optional<CheckedSum> matchCheckedSum(Loop &L, ScalarEvolution &SE,
                                     DominatorTree &DT) {
  constexpr unsigned MaxBlocks = 20;
  constexpr unsigned MinRemainingIterations = 16;
  constexpr unsigned MaxTerms = 8;
  if (L.getNumBlocks() > MaxBlocks || !canPeelFrontendLoop(L))
    return std::nullopt;

  auto *Latch = L.getLoopLatch();
  auto *Exit = latchExit(L);
  if (!Exit)
    return std::nullopt;
  // The latch count describes executions that complete the body. A checked
  // arithmetic exit can still throw earlier on the original path.
  const auto *Count = dyn_cast<SCEVConstant>(SE.getExitCount(&L, Latch));
  if (!Count || Count->getAPInt().getActiveBits() > 31 ||
      Count->getAPInt().getZExtValue() < MinRemainingIterations)
    return std::nullopt;

  IntrinsicInst *LastAdd = nullptr;
  if (!Exit->phis().empty()) {
    auto *ExitIncoming =
        singleIncomingValue(Exit->phis().begin()->getIncomingValueForBlock(Latch));
    LastAdd = getCheckedAdd(ExitIncoming, 0);
    if (!LastAdd) {
      auto *Inst = dyn_cast<IntrinsicInst>(ExitIncoming);
      if (Inst && isSignedInt64CheckedAdd(*Inst))
        LastAdd = Inst;
    }
  } else {
    // Earlier IndVarSimplify / SCEV exit-value rewriting may replace the exit
    // PHI with a closed-form expression while leaving the loop alive solely for
    // overflow checks. Recover the unique checked-add accumulator from the
    // loop header PHIs.
    for (auto &PHI : L.getHeader()->phis()) {
      if (!PHI.getType()->isIntegerTy(64))
        continue;
      auto *Inc = singleIncomingValue(PHI.getIncomingValueForBlock(Latch));
      IntrinsicInst *Cand = getCheckedAdd(Inc, 0);
      if (!Cand) {
        auto *Inst = dyn_cast<IntrinsicInst>(Inc);
        if (Inst && isSignedInt64CheckedAdd(*Inst))
          Cand = Inst;
      }
      if (Cand) {
        if (LastAdd)
          return std::nullopt;
        LastAdd = Cand;
      }
    }
  }
  if (!LastAdd)
    return std::nullopt;

  SmallVector<Value *, MaxTerms> Terms;
  SmallPtrSet<const IntrinsicInst *, MaxTerms> Updates;
  Value *Cur = nullptr;
  for (IntrinsicInst *Add = LastAdd; Add; Add = getCheckedAdd(Cur, 0)) {
    if (!L.contains(Add) || !DT.dominates(Add->getParent(), Latch) ||
        Terms.size() == MaxTerms || !Updates.insert(Add).second)
      return std::nullopt;
    Value *LHS = Add->getArgOperand(0);
    Value *RHS = Add->getArgOperand(1);
    Value *Term = nullptr;
    Value *Next = nullptr;
    if (hasInvariantInputs(RHS, L, /*CheckedSum=*/true)) {
      Term = RHS;
      Next = LHS;
    } else if (hasInvariantInputs(LHS, L, /*CheckedSum=*/true)) {
      Term = LHS;
      Next = RHS;
    } else {
      return std::nullopt;
    }
    Terms.push_back(Term);
    Cur = singleIncomingValue(Next);
  }
  auto *Accumulator = dyn_cast<PHINode>(Cur);
  if (!Accumulator || Accumulator->getParent() != L.getHeader() ||
      Terms.empty() ||
      getCheckedAdd(Accumulator->getIncomingValueForBlock(Latch), 0) != LastAdd)
    return std::nullopt;
  for (auto &PHI : Exit->phis()) {
    Value *Inc = singleIncomingValue(PHI.getIncomingValueForBlock(Latch));
    if (Inc != LastAdd && getCheckedAdd(Inc, 0) != LastAdd)
      return std::nullopt;
  }
  for (auto *BB : L.blocks()) {
    const auto *Branch = dyn_cast<BranchInst>(BB->getTerminator());
    if (!Branch)
      return std::nullopt;
    if (BB != Latch && Branch->isConditional()) {
      auto *Flag = Branch->getCondition();
      auto *Expect = dyn_cast<IntrinsicInst>(Flag);
      if (Expect && Expect->getIntrinsicID() == Intrinsic::expect)
        Flag = Expect->getArgOperand(0);
      const auto *Add = getCheckedAdd(Flag, 1);
      if (!Add || L.contains(Branch->getSuccessor(0)) ||
          !L.contains(Branch->getSuccessor(1)) ||
          (!Updates.count(Add) &&
           !hasInvariantInputs(Add, L, /*CheckedSum=*/true)))
        return std::nullopt;
    }
    for (const auto &Inst : *BB) {
      if (const auto *Load = dyn_cast<LoadInst>(&Inst)) {
        if (!Load->isSimple() ||
            !hasInvariantInputs(Load->getPointerOperand(), L,
                                /*CheckedSum=*/false))
          return std::nullopt;
      } else if (const auto *Call = dyn_cast<IntrinsicInst>(&Inst)) {
        if (!isSignedInt64CheckedAdd(Inst) &&
            Call->getIntrinsicID() != Intrinsic::expect &&
            !isa<DbgInfoIntrinsic>(Inst))
          return std::nullopt;
      } else if (Inst.mayHaveSideEffects() || Inst.mayReadFromMemory() ||
                 Inst.isIntDivRem() || isa<AllocaInst>(Inst) ||
                 (!isa<PHINode>(Inst) && !Inst.isTerminator() &&
                  !isSafeToSpeculativelyExecute(&Inst))) {
        return std::nullopt;
      }
    }
  }
  std::reverse(Terms.begin(), Terms.end());
  return CheckedSum{Accumulator, Count->getAPInt().getZExtValue(), Terms};
}

bool foldCheckedSum(Loop &L, const CheckedSum &Sum, LoopInfo &LI,
                    ScalarEvolution &SE, DominatorTree &DT,
                    AssumptionCache &AC, bool &Changed) {
  if (!latchExit(L))
    return false;

  auto &F = *L.getHeader()->getParent();
  auto &Ctx = F.getContext();
  // LLVM's peeler owns the clone map. Use temporary markers to identify the
  // values actually computed by the original first iteration.
  const auto Kind = Ctx.getMDKindID("cj.checked.sum.term");
  DenseMap<Value *, MDNode *> Markers;
  for (auto *Term : Sum.Terms) {
    if (!L.isLoopInvariant(Term) && !Markers.count(Term)) {
      auto *Marker = MDNode::getDistinct(Ctx, {});
      Markers[Term] = Marker;
      cast<Instruction>(Term)->setMetadata(Kind, Marker);
    }
  }
  auto ClearMarkers = make_scope_exit([&] {
    for (auto &Inst : instructions(F)) {
      if (Inst.getMetadata(Kind))
        Inst.setMetadata(Kind, nullptr);
    }
  });
  ValueToValueMapTy PeelMap;
  if (!peelLoop(&L, 1, /*PeelLast=*/false, &LI, &SE, DT, &AC,
                /*PreserveLCSSA=*/true, PeelMap))
    return false;
  Changed = true;

  auto *Exit = latchExit(L);
  if (!Exit)
    return false;
  auto *Preheader = L.getLoopPreheader();
  auto *Branch = Preheader->getTerminator();
  DenseMap<MDNode *, Value *> Copies;
  for (auto &Inst : instructions(F)) {
    auto *Marker = Inst.getMetadata(Kind);
    if (Marker && !L.contains(&Inst) && DT.dominates(&Inst, Branch))
      Copies[Marker] = &Inst;
  }
  SmallVector<Value *, 8> Terms;
  for (auto *Term : Sum.Terms) {
    auto *Marker = Markers.lookup(Term);
    auto *Copy = Marker ? Copies.lookup(Marker) : Term;
    if (!Copy)
      return false;
    Terms.push_back(Copy);
  }
  // Each prefix follows an affine sequence across iterations. Checking its
  // first and last value bounds every intermediate checked addition,
  // including mixed-sign additions whose complete sum fits.
  IRBuilder<> Builder(Branch);
  auto *Wide = Builder.getInt128Ty();
  auto *Start =
      Builder.CreateSExt(Sum.Accumulator->getIncomingValueForBlock(Preheader),
                         Wide);
  Value *Step = ConstantInt::get(Wide, 0);
  SmallVector<Value *, 8> Prefixes;
  for (auto *Term : Terms) {
    Step = Builder.CreateAdd(Step, Builder.CreateSExt(Term, Wide));
    Prefixes.push_back(Step);
  }
  // Eight signed 64-bit terms times fewer than 2^31 iterations fit in i128.
  auto *Tail =
      Builder.CreateMul(Step, ConstantInt::get(Wide, Sum.RemainingIterations - 1));
  auto *MinVal = ConstantInt::getSigned(Wide, std::numeric_limits<int64_t>::min());
  auto *MaxVal = ConstantInt::getSigned(Wide, std::numeric_limits<int64_t>::max());
  Value *Valid = Builder.getTrue();
  for (auto *Prefix : Prefixes) {
    auto *First = Builder.CreateAdd(Start, Prefix);
    auto *Last = Builder.CreateAdd(First, Tail);
    for (auto *Bound : {First, Last}) {
      auto *Fits = Builder.CreateAnd(Builder.CreateICmpSGE(Bound, MinVal),
                                     Builder.CreateICmpSLE(Bound, MaxVal));
      Valid = Builder.CreateAnd(Valid, Fits);
    }
  }
  auto *Total = Builder.CreateTrunc(
      Builder.CreateAdd(Start, Builder.CreateAdd(Tail, Step)),
      Builder.getInt64Ty());
  auto *Fast = BasicBlock::Create(Ctx, "checked.sum.fast", &F, Exit);
  auto *Slow = BasicBlock::Create(Ctx, "checked.sum.loop", &F, L.getHeader());
  Builder.CreateCondBr(Valid, Fast, Slow);
  Branch->eraseFromParent();
  BranchInst::Create(L.getHeader(), Slow);
  BranchInst::Create(Exit, Fast);
  for (auto &PHI : L.getHeader()->phis())
    PHI.setIncomingBlock(PHI.getBasicBlockIndex(Preheader), Slow);
  Value *FastAgg = nullptr;
  for (auto &PHI : Exit->phis()) {
    if (PHI.getType()->isIntegerTy(64)) {
      PHI.addIncoming(Total, Fast);
    } else {
      if (!FastAgg) {
        IRBuilder<> FastBuilder(Fast->getTerminator());
        FastAgg = FastBuilder.CreateInsertValue(
            ConstantAggregateZero::get(PHI.getType()), Total, 0);
      }
      PHI.addIncoming(FastAgg, Fast);
    }
  }
  return true;
}

} // namespace

PreservedAnalyses CJStringLiteralOptPass::run(Function &F,
                                              FunctionAnalysisManager &FAM) {
  if (F.isDeclaration())
    return PreservedAnalyses::all();
  GlobalVariable *BackingGV =
      F.getParent()->getNamedGlobal(".cjstring.backing");
  if (!BackingGV)
    return PreservedAnalyses::all();
  if (F.hasFnAttribute("cjinit") || F.hasFnAttribute("cj.string.materialize"))
    return PreservedAnalyses::all();

  unsigned BackingReads = 0;
  for (const Instruction &Inst : instructions(F)) {
    if (isCjStringBackingRead(&Inst, BackingGV) && ++BackingReads >= 2)
      break;
  }
  if (BackingReads < 2)
    return PreservedAnalyses::all();

  auto &DT = FAM.getResult<DominatorTreeAnalysis>(F);
  bool Changed =
      cseCjStringBackingInDomSubtree(DT.getRootNode(), BackingGV, nullptr);

  std::vector<VerifiedStringLiteralSlot> Slots;
  for (Instruction &Inst : F.getEntryBlock()) {
    if (auto *AI = dyn_cast<AllocaInst>(&Inst)) {
      VerifiedStringLiteralSlot Slot;
      if (analyzeStringLiteralSlot(AI, BackingGV, DT, Slot))
        Slots.push_back(std::move(Slot));
    }
  }
  if (Slots.size() >= 2) {
    DenseMap<Instruction *, VerifiedStringLiteralSlot *> ByLastStore;
    ByLastStore.reserve(Slots.size());
    for (auto &Slot : Slots)
      ByLastStore[Slot.LastInitStore] = &Slot;

    DenseMap<StringLitKey, AllocaInst *> ActiveSlots;
    SmallVector<std::pair<VerifiedStringLiteralSlot *, AllocaInst *>, 32>
        Replacements;
    collectStringLiteralDedupInDomSubtree(DT.getRootNode(), ByLastStore,
                                          ActiveSlots, Replacements);

    for (const auto &Entry : Replacements) {
      VerifiedStringLiteralSlot *Slot = Entry.first;
      AllocaInst *DomAI = Entry.second;
      Changed = true;
      Slot->Store0->eraseFromParent();
      Slot->Store1->eraseFromParent();
      Slot->Store2->eraseFromParent();
      if (Slot->MemsetCall)
        Slot->MemsetCall->eraseFromParent();
      if (Slot->StartLoad && Slot->StartLoad->use_empty())
        Slot->StartLoad->eraseFromParent();
      for (Instruction *Helper : Slot->InitHelpers) {
        if (Helper->use_empty())
          Helper->eraseFromParent();
      }
      if (Slot->AI->getParent() == DomAI->getParent() &&
          Slot->AI->comesBefore(DomAI))
        DomAI->moveBefore(Slot->AI);
      if (Slot->AI->getAlign() > DomAI->getAlign())
        DomAI->setAlignment(Slot->AI->getAlign());
      Slot->AI->replaceAllUsesWith(DomAI);
      if (Slot->AI->use_empty())
        Slot->AI->eraseFromParent();
    }
  }

  if (!Changed)
    return PreservedAnalyses::all();
  PreservedAnalyses PA;
  PA.preserveSet<CFGAnalyses>();
  return PA;
}

PreservedAnalyses CJFrontendLoopOptPass::run(Function &F,
                                             FunctionAnalysisManager &FAM) {
  if (F.isDeclaration())
    return PreservedAnalyses::all();

  bool HasArrayView = false;
  bool HasCheckedAdd = false;
  for (const Instruction &Inst : instructions(F)) {
    HasArrayView |= isArrayViewBackingRead(Inst);
    HasCheckedAdd |= isSignedInt64CheckedAdd(Inst);
    if (HasArrayView && HasCheckedAdd)
      break;
  }
  if (!HasArrayView && !HasCheckedAdd)
    return PreservedAnalyses::all();

  auto &DT = FAM.getResult<DominatorTreeAnalysis>(F);
  auto &LI = FAM.getResult<LoopAnalysis>(F);
  if (LI.empty())
    return PreservedAnalyses::all();

  const bool CheckedSum =
      HasCheckedAdd && llvm::any_of(LI.getLoopsInPreorder(), [](const Loop *L) {
        return mayFoldCheckedSum(*L);
      });
  const bool ArrayView =
      HasArrayView && llvm::any_of(instructions(F), [&](const Instruction &I) {
        return isArrayViewBackingRead(I) && LI.getLoopFor(I.getParent());
      });
  if (!CheckedSum && !ArrayView)
    return PreservedAnalyses::all();

  auto &SE = FAM.getResult<ScalarEvolutionAnalysis>(F);
  auto &AC = FAM.getResult<AssumptionAnalysis>(F);
  bool Changed = false;

  for (auto *L : LI.getLoopsInPreorder()) {
    if (!L->isInnermost())
      continue;
    const bool LoopCheckedSum = CheckedSum && mayFoldCheckedSum(*L);
    const bool LoopArrayView =
        ArrayView && llvm::any_of(L->blocks(), [](const BasicBlock *BB) {
          return llvm::any_of(*BB, isArrayViewBackingRead);
        });
    if (!LoopCheckedSum && !LoopArrayView)
      continue;

    if (!L->isLoopSimplifyForm())
      Changed |= simplifyLoop(L, &DT, &LI, &SE, &AC, nullptr,
                              /*PreserveLCSSA=*/false);
    if (!L->isLCSSAForm(DT))
      Changed |= formLCSSARecursively(*L, DT, &LI, &SE);

    if (LoopCheckedSum) {
      auto Sum = matchCheckedSum(*L, SE, DT);
      if (Sum) {
        bool PeeledOrFolded = false;
        if (foldCheckedSum(*L, *Sum, LI, SE, DT, AC, PeeledOrFolded) ||
            PeeledOrFolded)
          return PreservedAnalyses::none();
      }
    }
    if (LoopArrayView && shouldPeelArrayViewLoop(*L, DT, SE)) {
      ValueToValueMapTy PeelMap;
      if (peelLoop(L, 1, /*PeelLast=*/false, &LI, &SE, DT, &AC,
                   /*PreserveLCSSA=*/true, PeelMap))
        Changed = true;
    }
  }

  return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
}
