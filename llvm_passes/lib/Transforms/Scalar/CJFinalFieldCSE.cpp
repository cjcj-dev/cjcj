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

#include "cjcj/CJDirectRuntime.h"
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
#include <utility>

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

// Cache only the location-independent part of the decision. Even loads with
// the same field key can carry different alias metadata.
struct DirectWrite {
  const Instruction *Inst;
  const CallBase *Constructor = nullptr;

  bool clobbers(const MemoryLocation &Loc, AAResults &AA) const {
    // Constructors may also modify unrelated global state. Check for an
    // argument pointing into the object, including interior pointers.
    if (Constructor && !any_of(Constructor->args(), [&](const Value *Arg) {
          return Arg->getType()->isPointerTy() &&
                 !AA.isNoAlias(MemoryLocation::getBeforeOrAfter(Arg), Loc);
        }))
      return false;
    return isModSet(AA.getModRefInfo(Inst, Loc));
  }
};

std::optional<DirectWrite> classifyWrite(const Instruction &I) {
  if (!I.mayWriteToMemory())
    return std::nullopt;

  // Indirect calls can target runtime helpers. Even a helper named ReadGeneric
  // writes its destination, so let ModRef decide whether the field is modified.
  const auto *CB = dyn_cast<CallBase>(&I);
  const auto *Callee = CB ? CB->getCalledFunction() : nullptr;
  if (!Callee || Callee->isIntrinsic())
    return DirectWrite{&I};
  StringRef Name = Callee->getName();
  if (Name.starts_with("CJ_MCC_") || Name.starts_with("MCC_") ||
      cjcj::direct_runtime::isNativeEntry(Name))
    return DirectWrite{&I};

  // Ordinary Cangjie calls cannot update a constructed object's let fields.
  if (Name.contains("6<init>") || Name == "init")
    return DirectWrite{&I, CB};
  return std::nullopt;
}

// Consecutive fields often share the same pair of blocks. Keep just the last
// backward walk, bounding storage independently of the number of load pairs.
// CSE only removes simple loads and does not move any writes or change the CFG.
class ClobberSearch {
  const BasicBlock *DomBB = nullptr;
  const BasicBlock *CurBB = nullptr;
  SmallVector<DirectWrite, 8> Writes;
  bool TooLarge = false;
  bool ReentersCur = false;

  void collectWrites(const BasicBlock *BB) {
    for (const Instruction &I : *BB)
      if (auto W = classifyWrite(I))
        Writes.push_back(*W);
  }

  void collect(const BasicBlock *Dom, const BasicBlock *Cur) {
    DomBB = Dom;
    CurBB = Cur;
    Writes.clear();
    TooLarge = ReentersCur = false;
    collectWrites(Cur);

    // Leave Cur unmarked. A backedge can execute writes *after* the load
    // before reaching it again, so the whole block then participates.
    SmallVector<const BasicBlock *, 16> Worklist;
    SmallPtrSet<const BasicBlock *, 32> Visited;
    auto EnqueuePreds = [&](const BasicBlock *BB) {
      for (const BasicBlock *Pred : predecessors(BB))
        if (Visited.insert(Pred).second)
          Worklist.push_back(Pred);
    };
    EnqueuePreds(Cur);
    while (!Worklist.empty()) {
      if (Visited.size() > MaxClobberSearchBlocks) {
        TooLarge = true;
        return;
      }
      const BasicBlock *BB = Worklist.pop_back_val();
      if (BB == Cur)
        ReentersCur = true;
      else
        collectWrites(BB);
      if (BB != Dom)
        EnqueuePreds(BB);
    }
  }

public:
  bool hasClobber(const LoadInst *DomLoad, const LoadInst *Load,
                  const MemoryLocation &Loc, AAResults &AA) {
    // A local query needs only the open interval, often just one instruction.
    if (DomLoad->getParent() == Load->getParent()) {
      for (auto It = std::next(DomLoad->getIterator()), End = Load->getIterator();
           It != End; ++It)
        if (auto W = classifyWrite(*It); W && W->clobbers(Loc, AA))
          return true;
      return false;
    }
    if (DomBB != DomLoad->getParent() || CurBB != Load->getParent())
      collect(DomLoad->getParent(), Load->getParent());
    if (TooLarge)
      return true;
    for (const DirectWrite &W : Writes) {
      const BasicBlock *BB = W.Inst->getParent();
      if (BB == DomBB && W.Inst->comesBefore(DomLoad))
        continue;
      if (BB == CurBB && !ReentersCur && Load->comesBefore(W.Inst))
        continue;
      if (W.clobbers(Loc, AA))
        return true;
    }
    return false;
  }
};

bool runDominatingCSE(Function &F, DominatorTree &DT, AAResults &AA,
                      unsigned FinalKind) {
  const DataLayout &DL = F.getDataLayout();
  DenseMap<FinalFieldKey, SmallVector<LoadInst *, 4>, FinalFieldKeyInfo>
      Available;
  SmallVector<LoadInst *, 16> DeadLoads;
  ClobberSearch Search;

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
            if (!Search.hasClobber(*RIt, LI, Loc, AA)) {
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

    SmallVector<std::pair<LoadInst *, bool>, 8> Candidates;
    SmallVector<DirectWrite, 8> Writes;
    for (BasicBlock *BB : L->blocks()) {
      bool MustReach = BB == L->getHeader();
      for (Instruction &I : *BB) {
        if (auto W = classifyWrite(I))
          Writes.push_back(*W);
        // Only instructions preceding the candidate affect its guarantee.
        bool Guaranteed = MustReach;
        MustReach = MustReach && isGuaranteedToTransferExecutionToSuccessor(&I);
        auto *Load = dyn_cast<LoadInst>(&I);
        if (!isEligibleFinalScalarLoad(Load, FinalKind))
          continue;
        if (!L->isLoopInvariant(Load->getPointerOperand()))
          continue;
        auto KeyOpt = getFinalFieldKey(DL, Load);
        if (!KeyOpt ||
            !L->isLoopInvariant(const_cast<Value *>(KeyOpt->Base)))
          continue;
        Candidates.emplace_back(Load, Guaranteed);
      }
    }
    if (Candidates.empty())
      continue;

    Instruction *InsertPt = Preheader->getTerminator();
    SimplifyQuery SQ(DL, /*TLI=*/nullptr, &DT, &AC, InsertPt);
    for (auto [Load, Guaranteed] : Candidates) {
      bool Speculatable =
          Guaranteed ||
          isDereferenceableAndAlignedPointer(Load->getPointerOperand(),
                                             Load->getType(), Load->getAlign(),
                                             SQ);
      if (!Speculatable)
        continue;

      MemoryLocation Loc = MemoryLocation::get(Load);
      if (any_of(Writes, [&](const DirectWrite &W) {
            return W.clobbers(Loc, AA);
          }))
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
