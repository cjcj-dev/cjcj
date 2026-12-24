//===- CJFinalFieldCSE.cpp - CSE and LICM for !cj.final fields --*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// Eliminates redundant scalar loads of immutable (`let` / `const`) class fields
// tagged with `!cj.final` across ordinary function calls, and hoists
// loop-invariant `!cj.final` scalar loads out of loops containing calls.
//
// Unlike `!invariant.load`, this pass explicitly checks that no direct memory
// write (such as an inlined constructor's store, memcpy/memset, atomic RMW, or
// GC write intrinsic) may alias the field on any path between the dominating
// load and the redundant load (or anywhere inside a hoisted loop). Reference
// (addrspace(1) pointer) loads are strictly excluded so GC barriers and
// safepoint relocation invariants are never disturbed.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJFinalFieldCSE.h"

#include "llvm/ADT/APInt.h"
#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/STLExtras.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/AssumptionCache.h"
#include "llvm/Analysis/Loads.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/Analysis/MemoryLocation.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/CFG.h"
#include "llvm/IR/DataLayout.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Transforms/Utils/Local.h"
#include <algorithm>
#include <cstdint>
#include <optional>
#include <tuple>

#define DEBUG_TYPE "cj-final-field-cse"

using namespace llvm;

static cl::opt<bool> EnableCJFinalFieldCSE(
    "enable-cj-final-field-cse", cl::Hidden, cl::init(true),
    cl::desc("Enable CSE and loop hoisting of !cj.final scalar class fields"));

namespace {

constexpr unsigned MaxClobberSearchBlocks = 256;

struct FinalFieldKey {
  const Value *Base;
  int64_t Offset;
  const Type *Ty;

  bool operator==(const FinalFieldKey &Other) const {
    return Base == Other.Base && Offset == Other.Offset && Ty == Other.Ty;
  }
};

struct FinalFieldKeyInfo {
  static inline FinalFieldKey getEmptyKey() {
    return {reinterpret_cast<const Value *>(static_cast<uintptr_t>(-1)), 0,
            reinterpret_cast<const Type *>(static_cast<uintptr_t>(-1))};
  }
  static inline FinalFieldKey getTombstoneKey() {
    return {reinterpret_cast<const Value *>(static_cast<uintptr_t>(-2)), 0,
            reinterpret_cast<const Type *>(static_cast<uintptr_t>(-2))};
  }
  static unsigned getHashValue(const FinalFieldKey &K) {
    return hash_combine(K.Base, K.Offset, K.Ty);
  }
  static bool isEqual(const FinalFieldKey &LHS, const FinalFieldKey &RHS) {
    return LHS == RHS;
  }
};

// Strictly require a non-volatile, non-atomic scalar load from a heap object
// (addrspace(1)) tagged with !cj.final. Managed GC pointer loads are never
// eligible.
bool isEligibleFinalScalarLoad(const LoadInst *LI, unsigned FinalKind) {
  if (!LI || !LI->isSimple() || LI->getMetadata(FinalKind) == nullptr)
    return false;
  if (LI->getPointerAddressSpace() != 1)
    return false;
  Type *Ty = LI->getType();
  return Ty->isIntegerTy() || Ty->isFloatingPointTy();
}

std::optional<FinalFieldKey> getFinalFieldKey(const DataLayout &DL,
                                              const LoadInst *LI) {
  const Value *Ptr = LI->getPointerOperand();
  unsigned BitWidth = DL.getIndexSizeInBits(1);
  APInt Offset(BitWidth, 0);
  const Value *Base = Ptr->stripAndAccumulateConstantOffsets(
      DL, Offset, /*AllowNonInbounds=*/true);
  if (!Base || !Base->getType()->isPointerTy() ||
      Base->getType()->getPointerAddressSpace() != 1)
    return std::nullopt;
  // Never optimize loads whose underlying object is a stack alloca (e.g. from
  // PEA stackification or a struct slot).
  const Value *Under = getUnderlyingObject(Base);
  if (isa<AllocaInst>(Under))
    return std::nullopt;
  return FinalFieldKey{Base, Offset.getSExtValue(), LI->getType()};
}

// Ordinary Cangjie calls cannot update a constructed object's let fields.
// Constructors and lowered runtime helpers can still write through arguments.
bool isInitializationOrWriteHelper(StringRef Name) {
  if (Name.contains("6<init>") || Name == "init")
    return true;
  if (!Name.consume_front("CJ_MCC_"))
    return false;
  return Name.contains("Write") || Name.contains("Assign") ||
         Name.contains("Store") || Name.contains("Copy") ||
         Name.contains("Init") || Name.contains("Swap") ||
         Name.contains_insensitive("memset") ||
         Name.contains_insensitive("memcpy") ||
         Name.contains_insensitive("memmove");
}

bool isDirectMemoryWrite(const Instruction *I, const MemoryLocation &Loc,
                         AAResults &AA) {
  if (!I->mayWriteToMemory())
    return false;
  const auto *CB = dyn_cast<CallBase>(I);
  if (!CB || CB->isInlineAsm())
    return true;

  const auto *Callee =
      dyn_cast<Function>(CB->getCalledOperand()->stripPointerCastsAndAliases());
  if (!Callee)
    return false;
  // Include every writing intrinsic, even those with vector destinations.
  if (Callee->isIntrinsic())
    return true;
  if (!isInitializationOrWriteHelper(Callee->getName()))
    return false;

  // Helpers may also modify unrelated global state. Check for an argument
  // pointing into the object, including its base and interior pointers.
  return any_of(CB->args(), [&](const Value *Arg) {
    return Arg->getType()->isPointerTy() &&
           !AA.isNoAlias(MemoryLocation::getBeforeOrAfter(Arg), Loc);
  });
}

bool directWriteClobbers(const Instruction *I, const MemoryLocation &Loc,
                         AAResults &AA) {
  return isDirectMemoryWrite(I, Loc, AA) && isModSet(AA.getModRefInfo(I, Loc));
}

// Check whether any direct memory write aliasing Loc can execute on any path
// between the most recent execution of DomLoad and RedundantLoad.
// Precondition: DT.dominates(DomLoad, RedundantLoad) and DomLoad != RedundantLoad.
bool hasDirectClobberBetween(const LoadInst *DomLoad,
                             const LoadInst *RedundantLoad,
                             const MemoryLocation &Loc, AAResults &AA) {
  const BasicBlock *DomBB = DomLoad->getParent();
  const BasicBlock *CurBB = RedundantLoad->getParent();

  if (DomBB == CurBB) {
    for (auto It = std::next(DomLoad->getIterator()),
              End = RedundantLoad->getIterator();
         It != End; ++It) {
      if (directWriteClobbers(&*It, Loc, AA))
        return true;
    }
    return false;
  }

  // Scan instructions strictly before RedundantLoad in CurBB.
  for (auto It = CurBB->begin(), End = RedundantLoad->getIterator(); It != End;
       ++It) {
    if (directWriteClobbers(&*It, Loc, AA))
      return true;
  }

  // Backward CFG walk from predecessors of CurBB up to DomBB.
  // CurBB is intentionally not pre-marked in Visited so backedges returning to
  // CurBB scan the full body of CurBB (including instructions after
  // RedundantLoad).
  SmallVector<const BasicBlock *, 16> Worklist;
  SmallPtrSet<const BasicBlock *, 32> Visited;
  for (const BasicBlock *Pred : predecessors(CurBB)) {
    if (Visited.insert(Pred).second)
      Worklist.push_back(Pred);
  }

  while (!Worklist.empty()) {
    if (Visited.size() > MaxClobberSearchBlocks)
      return true; // Fail closed on huge CFGs.
    const BasicBlock *BB = Worklist.pop_back_val();
    if (BB == DomBB) {
      for (auto It = std::next(DomLoad->getIterator()), End = BB->end();
           It != End; ++It) {
        if (directWriteClobbers(&*It, Loc, AA))
          return true;
      }
      continue;
    }
    for (const Instruction &I : *BB) {
      if (directWriteClobbers(&I, Loc, AA))
        return true;
    }
    for (const BasicBlock *Pred : predecessors(BB)) {
      if (Visited.insert(Pred).second)
        Worklist.push_back(Pred);
    }
  }

  return false;
}

bool isGuaranteedToExecuteInLoopHeader(const LoadInst *LI, const Loop *L) {
  const BasicBlock *Header = L->getHeader();
  if (LI->getParent() != Header)
    return false;
  for (const Instruction &I : *Header) {
    if (&I == LI)
      return true;
    if (!isGuaranteedToTransferExecutionToSuccessor(&I))
      return false;
  }
  return false;
}

bool runDominatingCSE(Function &F, DominatorTree &DT, AAResults &AA,
                      unsigned FinalKind) {
  const DataLayout &DL = F.getDataLayout();
  DenseMap<FinalFieldKey, SmallVector<LoadInst *, 4>, FinalFieldKeyInfo>
      Available;
  SmallVector<LoadInst *, 16> DeadLoads;

  struct Frame {
    DomTreeNode *Node;
    DomTreeNode::const_iterator ChildIt;
    DomTreeNode::const_iterator ChildEnd;
    bool VisitedSelf;
    SmallVector<FinalFieldKey, 4> PushedKeys;
  };

  DomTreeNode *Root = DT.getRootNode();
  if (!Root)
    return false;

  SmallVector<Frame, 32> Stack;
  Stack.push_back({Root, Root->begin(), Root->end(), false, {}});

  while (!Stack.empty()) {
    Frame &Top = Stack.back();
    if (!Top.VisitedSelf) {
      Top.VisitedSelf = true;
      BasicBlock *BB = Top.Node->getBlock();
      for (Instruction &I : *BB) {
        auto *LI = dyn_cast<LoadInst>(&I);
        if (!isEligibleFinalScalarLoad(LI, FinalKind))
          continue;
        auto KeyOpt = getFinalFieldKey(DL, LI);
        if (!KeyOpt)
          continue;
        FinalFieldKey Key = *KeyOpt;
        MemoryLocation Loc = MemoryLocation::get(LI);
        LoadInst *Replacement = nullptr;
        auto It = Available.find(Key);
        if (It != Available.end()) {
          // Search from nearest dominating load first.
          for (auto RIt = It->second.rbegin(), REnd = It->second.rend();
               RIt != REnd; ++RIt) {
            if (!hasDirectClobberBetween(*RIt, LI, Loc, AA)) {
              Replacement = *RIt;
              break;
            }
          }
        }
        if (Replacement) {
          combineMetadataForCSE(Replacement, LI, /*DoesKMove=*/false);
          // LLVM drops unknown metadata. Both loads describe this final field.
          Replacement->setMetadata(FinalKind, LI->getMetadata(FinalKind));
          LI->replaceAllUsesWith(Replacement);
          DeadLoads.push_back(LI);
        } else {
          Available[Key].push_back(LI);
          Top.PushedKeys.push_back(Key);
        }
      }
    }

    if (Top.ChildIt != Top.ChildEnd) {
      DomTreeNode *Child = *Top.ChildIt++;
      Stack.push_back({Child, Child->begin(), Child->end(), false, {}});
    } else {
      for (const FinalFieldKey &Key : Top.PushedKeys) {
        auto It = Available.find(Key);
        if (It != Available.end() && !It->second.empty())
          It->second.pop_back();
      }
      Stack.pop_back();
    }
  }

  for (LoadInst *Dead : DeadLoads)
    Dead->eraseFromParent();

  return !DeadLoads.empty();
}

bool runLoopHoisting(Function &F, DominatorTree &DT, LoopInfo &LI,
                     AssumptionCache &AC, AAResults &AA,
                     unsigned FinalKind) {
  const DataLayout &DL = F.getDataLayout();
  SmallVector<Loop *, 8> Loops = LI.getLoopsInPreorder();
  // Process innermost loops first so a load can bubble out of nested loops.
  std::reverse(Loops.begin(), Loops.end());

  bool Changed = false;
  for (Loop *L : Loops) {
    BasicBlock *Preheader = L->getLoopPreheader();
    if (!Preheader)
      continue;

    SmallVector<LoadInst *, 8> Candidates;
    for (BasicBlock *BB : L->blocks()) {
      for (Instruction &I : *BB) {
        auto *Load = dyn_cast<LoadInst>(&I);
        if (!isEligibleFinalScalarLoad(Load, FinalKind))
          continue;
        if (!L->isLoopInvariant(Load->getPointerOperand()))
          continue;
        auto KeyOpt = getFinalFieldKey(DL, Load);
        if (!KeyOpt ||
            !L->isLoopInvariant(const_cast<Value *>(KeyOpt->Base)))
          continue;
        Candidates.push_back(Load);
      }
    }
    if (Candidates.empty())
      continue;

    Instruction *InsertPt = Preheader->getTerminator();
    SimplifyQuery SQ(DL, /*TLI=*/nullptr, &DT, &AC, InsertPt);
    for (LoadInst *Load : Candidates) {
      bool Guaranteed = isGuaranteedToExecuteInLoopHeader(Load, L);
      bool Speculatable =
          Guaranteed ||
          isDereferenceableAndAlignedPointer(Load->getPointerOperand(),
                                             Load->getType(), Load->getAlign(),
                                             SQ);
      if (!Speculatable)
        continue;

      MemoryLocation Loc = MemoryLocation::get(Load);
      bool Clobbered = false;
      for (BasicBlock *BB : L->blocks()) {
        for (const Instruction &I : *BB) {
          if (directWriteClobbers(&I, Loc, AA)) {
            Clobbered = true;
            break;
          }
        }
        if (Clobbered)
          break;
      }
      if (Clobbered)
        continue;

      if (!Guaranteed) {
        // The field is still final, but the loop body may never execute.
        Load->dropUBImplyingAttrsAndMetadata({FinalKind});
        Load->setMetadata(LLVMContext::MD_range, nullptr);
      }
      Load->moveBefore(InsertPt->getIterator());
      Changed = true;
    }
  }
  return Changed;
}

} // namespace

PreservedAnalyses CJFinalFieldCSEPass::run(Function &F,
                                           FunctionAnalysisManager &AM) {
  if (!EnableCJFinalFieldCSE || F.isDeclaration() || F.empty())
    return PreservedAnalyses::all();

  const unsigned FinalKind = F.getContext().getMDKindID("cj.final");
  bool HasCandidate = false;
  for (const BasicBlock &BB : F) {
    for (const Instruction &I : BB) {
      if (const auto *LI = dyn_cast<LoadInst>(&I);
          isEligibleFinalScalarLoad(LI, FinalKind)) {
        HasCandidate = true;
        break;
      }
    }
    if (HasCandidate)
      break;
  }
  if (!HasCandidate)
    return PreservedAnalyses::all();

  auto &DT = AM.getResult<DominatorTreeAnalysis>(F);
  auto &AA = AM.getResult<AAManager>(F);
  auto &LI = AM.getResult<LoopAnalysis>(F);
  auto &AC = AM.getResult<AssumptionAnalysis>(F);

  bool Changed = false;
  Changed |= runDominatingCSE(F, DT, AA, FinalKind);
  Changed |= runLoopHoisting(F, DT, LI, AC, AA, FinalKind);
  if (Changed)
    Changed |= runDominatingCSE(F, DT, AA, FinalKind);

  if (!Changed)
    return PreservedAnalyses::all();

  PreservedAnalyses PA;
  PA.preserveSet<CFGAnalyses>();
  PA.preserve<DominatorTreeAnalysis>();
  PA.preserve<LoopAnalysis>();
  return PA;
}
