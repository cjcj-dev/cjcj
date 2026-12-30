//===- CJBarrierOpt.cpp - optimize cangjie write barriers -----------------===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// This pass optimizes cangjie write barriers, including barrier split,
// barrier remove and barrier verifier.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJBarrierOpt.h"
#include "cjcj/CJSupport.h"

#include "llvm/ADT/DenseMap.h"
#include <optional>
#include "llvm/ADT/PostOrderIterator.h"
#include "llvm/ADT/SetVector.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/Analysis/CFG.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/CJIntrinsics.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/GetElementPtrTypeIterator.h"
#include "llvm/IR/GlobalValue.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Operator.h"
#include "llvm/IR/PassManager.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/IR/ValueHandle.h"
#include "llvm/InitializePasses.h"
#include "llvm/Pass.h"
#include "llvm/Support/Casting.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/Transforms/Scalar.h"
#include "cjcj/Transforms/Scalar/CJFillMetadata.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include <cstdint>

using namespace llvm;

namespace llvm {
// Lower a barrier intrinsic that CJBarrierOpt has proven to touch only
// non-heap memory into the equivalent plain memory operation. The memory
// operand is the field/slot pointer of the intrinsic, never its base-object
// operand: for stack records the base object is null, and storing through it
// writes to address 0.
Instruction *createStoreOrMems(CallBase *CI, IRBuilder<> &Builder) {
  if (!CI)
    return nullptr;
  const DataLayout &DL = CI->getModule()->getDataLayout();
  auto ABIAlign = [&DL](Type *Ty) {
    if (auto *VecTy = dyn_cast<VectorType>(Ty))
      return DL.getABITypeAlign(VecTy->getElementType());
    return DL.getABITypeAlign(Ty);
  };
  Instruction *NewInst = nullptr;
  switch (CI->getIntrinsicID()) {
  case Intrinsic::cj_gcwrite_ref:
  case Intrinsic::cj_gcwrite_static_ref: {
    Value *Val = cangjie::getValueArg(CI);
    NewInst = Builder.CreateAlignedStore(Val, cangjie::getPointerArg(CI),
                                         ABIAlign(Val->getType()));
    break;
  }
  case Intrinsic::cj_gcread_ref:
  case Intrinsic::cj_gcread_static_ref:
    NewInst = Builder.CreateAlignedLoad(CI->getType(),
                                        cangjie::getPointerArg(CI),
                                        ABIAlign(CI->getType()));
    NewInst->takeName(CI);
    CI->replaceAllUsesWith(NewInst);
    break;
  case Intrinsic::cj_gcwrite_struct:
  case Intrinsic::cj_gcread_struct:
  case Intrinsic::cj_gcwrite_static_struct:
  case Intrinsic::cj_gcread_static_struct:
    NewInst = Builder.CreateMemCpy(cangjie::getDest(CI), Align(8),
                                   cangjie::getSource(CI), Align(8),
                                   cangjie::getSize(CI));
    break;
  case Intrinsic::cj_array_copy_ref:
  case Intrinsic::cj_array_copy_struct:
    NewInst = Builder.CreateMemMove(
        CI->getArgOperand(cangjie::ArrayCopy::DstPtr), Align(8),
        CI->getArgOperand(cangjie::ArrayCopy::SrcPtr), Align(8),
        CI->getArgOperand(cangjie::ArrayCopy::Size));
    break;
  default:
    return nullptr;
  }
  NewInst->setDebugLoc(CI->getDebugLoc());
  return NewInst;
}
} // namespace llvm

static cl::opt<bool> EnableStaticRefCSE(
    "cj-static-ref-cse",
    cl::desc("Forward dominating and merged gcread.static.ref values"),
    cl::init(true), cl::Hidden);

static cl::opt<bool> EnableHeapRefReadCSE(
    "cj-heap-ref-read-cse",
    cl::desc("Remove gcread.ref barriers made redundant by a dominating "
             "gcread.ref of the same slot with no intervening safepoint or "
             "potential write on any path"),
    cl::init(true), cl::Hidden);

static cl::opt<bool> EnableHeapRefStoreForward(
    "cj-heap-ref-store-forward",
    cl::desc("Forward the value stored by a dominating gcwrite.ref to a "
             "gcread.ref of the same slot when no path between them contains "
             "a safepoint or a potential write of the slot"),
    cl::init(true), cl::Hidden);

static cl::opt<unsigned> HeapRefReadCSEBlockBudget(
    "cj-heap-ref-read-cse-block-budget",
    cl::desc("Maximum number of blocks scanned per gcread.ref CSE query"),
    cl::init(64), cl::Hidden);

static cl::opt<bool> EnableHeapParamProvenance(
    "cj-heap-param-provenance",
    cl::desc("Propagate post-PEA managed-heap provenance across local "
             "function parameters and exact return values to emit "
             "!cj.heap.slot metadata"),
    cl::init(true), cl::Hidden);

const static DenseSet<StringRef> NewMallocArrayFunc {
    "CJ_MCC_NewArray", "CJ_MCC_NewArray8", "CJ_MCC_NewArray16",
    "CJ_MCC_NewArray32", "CJ_MCC_NewArray64", "CJ_MCC_NewObjArray"
};

const static DenseSet<StringRef> NewMallocObjFunc {
    "CJ_MCC_NewObject",
    "CJ_MCC_NewPinnedObject"};

static bool isNewMallocCall(const CallBase *CB) {
  if (CB->getCalledFunction() == nullptr) {
    return false;
  }
  return NewMallocArrayFunc.find(CB->getCalledFunction()->getName()) !=
             NewMallocArrayFunc.end() ||
         NewMallocObjFunc.find(CB->getCalledFunction()->getName()) !=
             NewMallocObjFunc.end();
}

// A newly allocated object is zeroed and cannot have been relocated or
// promoted before the first safepoint after the allocation. Keep this proof
// separate from the runtime-name helper so all allocation forms used by the
// frontend share the same barrier-elision guard.
static bool isFreshAllocCall(const CallBase *CB) {
  Intrinsic::ID ID = CB->getIntrinsicID();
  switch (ID) {
  case Intrinsic::cj_malloc_object:
  case Intrinsic::cj_malloc_array:
  case Intrinsic::cj_malloc_array_generic:
  case Intrinsic::cj_malloc_local_object:
  case Intrinsic::cj_malloc_local_array:
  case Intrinsic::cj_malloc_local_array_generic:
    return true;
  default:
    break;
  }
  const Function *Callee = CB->getCalledFunction();
  if (!Callee)
    return false;
  StringRef Name = Callee->getName();
  return Callee->hasFnAttribute("cj-heapmalloc") ||
         isNewMallocCall(CB) || Name == "CJ_MCC_NewWeakRefObject" ||
         Name == "CJ_MCC_NewAndInitEnumTupleObject" ||
         Name == "CJ_MCC_NewArrayGeneric" || Name == "CJ_MCC_NewLocalObject" ||
         Name == "CJ_MCC_NewLocalArray" ||
         Name == "CJ_MCC_NewLocalArrayGeneric";
}

enum class FreshZgcAllocKind { Object, Array };

// Freshness alone (including "cj-heapmalloc") does not prove ZGC range
// membership. Local-region objects are native roots. NewPinnedObject, on
// the other hand, uses pinned pages in the ZGC heap.
static std::optional<FreshZgcAllocKind>
isFreshZgcHeapAllocCall(const CallBase *CB) {
  if (!CB || !isGCPointerType(CB->getType()))
    return std::nullopt;

  switch (CB->getIntrinsicID()) {
  case Intrinsic::cj_malloc_object:
    return FreshZgcAllocKind::Object;
  case Intrinsic::cj_malloc_array:
  case Intrinsic::cj_malloc_array_generic:
    return FreshZgcAllocKind::Array;
  case Intrinsic::cj_malloc_local_object:
  case Intrinsic::cj_malloc_local_array:
  case Intrinsic::cj_malloc_local_array_generic:
    return std::nullopt;
  default:
    break;
  }

  const Function *Callee = CB->getCalledFunction();
  if (!Callee)
    return std::nullopt;
  StringRef Name = Callee->getName();

  // Keep the exclusion name-based as well as intrinsic-based: runtime-lowered
  // local calls are ordinary calls by the time this pass sees them.
  if (Name.starts_with("CJ_MCC_NewLocal"))
    return std::nullopt;

  if (NewMallocArrayFunc.contains(Name) || Name == "CJ_MCC_NewArrayGeneric")
    return FreshZgcAllocKind::Array;
  if (NewMallocObjFunc.contains(Name) || Name == "CJ_MCC_NewWeakRefObject" ||
      Name == "CJ_MCC_NewAndInitEnumTupleObject" ||
      Name == "CJ_MCC_NewGenericObject")
    return FreshZgcAllocKind::Object;
  return std::nullopt;
}

// Return a constant byte offset from Alloc through a chain of GEPs and pointer
// casts. Any unknown arithmetic, non-constant GEP, or negative step fails
// closed; same-base provenance alone is deliberately not sufficient.
static std::optional<uint64_t>
constantFreshAllocOffset(Value *Ptr, const CallBase *Alloc,
                         const DataLayout &DL) {
  if (!Ptr || !Alloc || !Ptr->getType()->isPointerTy() ||
      !Alloc->getType()->isPointerTy())
    return std::nullopt;

  const unsigned BitWidth = DL.getIndexTypeSizeInBits(Alloc->getType());
  APInt Total(BitWidth, 0);
  Value *Cur = Ptr;
  for (unsigned Depth = 0; Depth < 64 && Cur; ++Depth) {
    if (Cur == Alloc) {
      if (Total.isNegative() || !Total.isIntN(64))
        return std::nullopt;
      return Total.getZExtValue();
    }

    if (auto *GEP = dyn_cast<GEPOperator>(Cur)) {
      APInt Step(BitWidth, 0);
      if (!GEP->accumulateConstantOffset(DL, Step) || Step.isNegative())
        return std::nullopt;
      Total += Step;
      Cur = GEP->getPointerOperand();
      continue;
    }

    auto *Op = dyn_cast<Operator>(Cur);
    if (Op && (Op->getOpcode() == Instruction::BitCast ||
               Op->getOpcode() == Instruction::AddrSpaceCast)) {
      Cur = Op->getOperand(0);
      continue;
    }
    return std::nullopt;
  }
  return std::nullopt;
}

static bool isFreshZgcHeapSlot(const CallBase *Alloc, Value *Slot) {
  auto Kind = isFreshZgcHeapAllocCall(Alloc);
  if (!Kind)
    return false;
  auto Offset = constantFreshAllocOffset(Slot, Alloc,
                                         Alloc->getModule()->getDataLayout());
  if (!Offset)
    return false;

  const uint64_t HeaderSize =
      *Kind == FreshZgcAllocKind::Object ? ObjectHeadSize : ArrayHeadSize;
  return *Offset >= HeaderSize;
}

class BarrierNeed {
public:
  explicit BarrierNeed(Instruction *Begin, Instruction *End, LoopInfo *LI,
                       DenseMap<BasicBlock *, bool> &BBSafepointMaps)
      : Begin(Begin), End(End), BeginLoop(LI->getLoopFor(Begin->getParent())),
        EndLoop(LI->getLoopFor(End->getParent())), LI(LI),
        BBSafepointMaps(BBSafepointMaps) {
    SameParentLoop = getSameParentLoop(BeginLoop);
  };
  ~BarrierNeed() = default;

  bool run() {
    if (isBeginSingleLoop()) {
      return true;
    }
    SmallVector<BasicBlock *> LoopLatches;
    if (SameParentLoop != nullptr) {
      SameParentLoop->getLoopLatches(LoopLatches);
    }
    Worklist.insert(Begin->getParent());
    BasicBlock *EndBB = End->getParent();
    while (!Worklist.empty()) {
      BasicBlock *BB = Worklist.pop_back_val();
      if (BBSafepointFlow.count(EndBB) > 0) {
        return BBSafepointFlow[EndBB];
      }
      if (BBSafepointFlow.count(BB) > 0) {
        continue;
      }
      if ((BB == End->getParent()) && (scanEndBB())) {
        return BBSafepointFlow[EndBB];
      } else if (BB == Begin->getParent()) {
        scanBeginBB();
      } else {
        if (!calculateSafepoint(BB, BBSafepointMaps[BB])) {
          continue;
        }
      }
      if (SameParentLoop != nullptr && isLoopLatch(BB, LoopLatches)) {
        continue;
      }
      scanSuccPath(BB);
    }
    return (BBSafepointFlow.find(End->getParent()) == BBSafepointFlow.end());
  }

private:
  Instruction *Begin;
  Instruction *End;
  Loop *BeginLoop;
  Loop *EndLoop;
  Loop *SameParentLoop;
  LoopInfo *LI;
  SetVector<BasicBlock *> Worklist;
  // Calculate if path have a safepoint.
  // If this BB has safepoint depends on himself and its predecessors in path.
  DenseMap<BasicBlock *, bool> BBSafepointFlow;
  DenseMap<BasicBlock *, bool> BBSafepointMaps;

  // Judge if Begin is in a loop alone or Beginloop is a subloop of Endloop.
  // In these cases, we need to judge if Beginloop has safepoint.
  bool isBeginSingleLoop() {
    // Begin is not in a loop.
    if (BeginLoop == nullptr) {
      return false;
    }
    // Begin is in a loop, End is not in a loop.
    if (EndLoop == nullptr) {
      return true;
    }
    // Endloop is a subloop of Beginloop.
    if (BeginLoop->contains(EndLoop)) {
      return false;
    }
    // Beginloop is subloop of Endloop.
    // Or Beginloop and Endloop are two completely unrelated loops.
    return true;
  }

  // Judge if BeginLoop and EndLoop are in a same parent loop.
  // In this case, we only need to scan the parent loop,
  // and when we meet the looplatch of the parent loop, break.
  Loop *getSameParentLoop(Loop *L) {
    if (L == nullptr) {
      return nullptr;
    }
    if (L->contains(EndLoop)) {
      return L;
    }
    return getSameParentLoop(L->getParentLoop());
  }

  // Judge if we have deal with this BB or this BB is in path to End.
  bool isNotDealPathSucc(BasicBlock *BB) {
    BasicBlock *EndBB = End->getParent();
    if (BB->isLandingPad()) {
      return false;
    }
    if (Worklist.contains(BB)) {
      return false;
    }
    if (BBSafepointFlow.count(BB) > 0) {
      return false;
    }
    return isPotentiallyReachable(BB, EndBB);
  }

  void scanSuccPath(BasicBlock *BB) {
    for (auto Succ : successors(BB)) {
      if (!isNotDealPathSucc(Succ)) {
        continue;
      }
      Loop *SuccLoop = LI->getLoopFor(Succ);
      // Judge if Succ is a node of the same big loop.
      // If Succ is a node of the same big loop, Succ is a node of path.
      // Otherwise, SuccLoop is a loop node of path.
      if ((SuccLoop != nullptr && SameParentLoop != nullptr &&
           SuccLoop != SameParentLoop) ||
          (SuccLoop != nullptr && SameParentLoop == nullptr)) {
        scanPathLoop(SuccLoop);
        continue;
      }
      Worklist.insert(Succ);
    }
  }

  void scanBeginBB() {
    bool IsSafepoint = false;
    BasicBlock *BeginBB = Begin->getParent();
    for (auto It = Begin->getIterator(), E = BeginBB->end(); It != E; ++It) {
      if (auto CB = dyn_cast<CallBase>(&*It)) {
        if (isSafepointCall(CB)) {
          IsSafepoint = true;
        }
      }
      if (It->isTerminator()) {
        calculateSafepoint(BeginBB, IsSafepoint);
      }
    }
  }

  bool scanEndBB() {
    bool IsSafepoint = false;
    BasicBlock *BeginBB = Begin->getParent();
    BasicBlock *EndBB = End->getParent();
    for (auto It = EndBB == BeginBB ? Begin->getIterator() : EndBB->begin(),
              E = EndBB->end();
         It != E; ++It) {
      if (It == End->getIterator()) {
        return calculateSafepoint(End->getParent(), IsSafepoint);
      }
      if (auto CB = dyn_cast<CallBase>(&*It)) {
        if (isSafepointCall(CB)) {
          IsSafepoint = true;
        }
      }
    }
    return false;
  }

  void scanPathLoop(Loop *CurLoop) {
    bool IsSafepointLoop = false;
    for (auto BB : CurLoop->getBlocks()) {
      IsSafepointLoop |= BBSafepointMaps[BB];
    }
    scanPreForSafepoint(CurLoop->getHeader(), IsSafepointLoop, CurLoop);
    for (auto BB : CurLoop->getBlocks()) {
      BBSafepointFlow[BB] = IsSafepointLoop;
      Worklist.insert(BB);
    }
    SmallVector<BasicBlock *> ExitBlocks;
    CurLoop->getExitBlocks(ExitBlocks);
    for (auto Exit : ExitBlocks) {
      if (!isNotDealPathSucc(Exit)) {
        continue;
      }
      Worklist.insert(Exit);
    }
  }

  bool calculateSafepoint(BasicBlock *BB, bool &IsSafepoint) {
    BasicBlock *BeginBB = Begin->getParent();
    if (BB == BeginBB) {
      BBSafepointFlow[BB] = IsSafepoint;
      return true;
    }
    if (!scanPreForSafepoint(BB, IsSafepoint, nullptr)) {
      return false;
    }
    BBSafepointFlow[BB] = IsSafepoint;
    return true;
  }

  bool scanPreForSafepoint(BasicBlock *BB, bool &IsSafepoint, Loop *L) {
    BasicBlock *BeginBB = Begin->getParent();
    for (auto Pre : predecessors(BB)) {
      if (L != nullptr && L->contains(Pre)) {
        continue;
      }
      if (!isPotentiallyReachable(BeginBB, Pre)) {
        continue;
      }
      if (BBSafepointFlow.find(Pre) == BBSafepointFlow.end()) {
        return false;
      }
      IsSafepoint |= BBSafepointFlow[Pre];
    }
    return true;
  }

  bool isLoopLatch(BasicBlock *BB, SmallVector<BasicBlock *> &LoopLatches) {
    for (auto LoopLatch : LoopLatches) {
      if (BB == LoopLatch) {
        return true;
      }
    }
    return false;
  }
};

class BarriersCheck {
public:
  BarriersCheck(Function *F, LoopInfo *LI) : F(F), LI(LI),
      DL(F->getParent()->getDataLayout()) {};
  ~BarriersCheck() = default;

  bool run() {
    bool Changed = false;
    initData();

    for (auto SI : StoreSet) {
      Type *Ty = SI->getValueOperand()->stripPointerCasts()->getType();
      if (!isGCPointerType(Ty))
        continue;
      // Simple managed AS1 ref stores lower directly through ZGC store
      // barriers in CJBarrierLowering.
      if (isManagedAS1RefStore(*SI))
        continue;

      if (barriersCheckFail(SI->getPointerOperand(), SI)) {
        reportMissingBarrier(SI);
      }
    }

    for (auto Mem : MemSet) {
      if (barriersCheckFail(Mem->getArgOperand(0), Mem)) {
        reportMissingBarrier(Mem);
      }
    }

    for (auto Barrier : BarrierSet) {
      if (optFreshHeapRefBarrier(Barrier) || optStructBarrier(Barrier) ||
          optStackBarrier(Barrier)) {
        Changed = true;
        continue;
      }
    }

    for (auto *Access : NativeAccessSet) {
      if (auto *SI = dyn_cast<StoreInst>(Access);
          SI && optFreshHeapRefStore(SI)) {
        Changed = true;
        continue;
      }
      if (optNativeStackAccess(Access))
        Changed = true;
    }

    return Changed;
  }

private:
  // Name the offending access and its pointer operands, so that a failure in a
  // large package can be diagnosed from the build log alone.
  [[noreturn]] void reportMissingBarrier(Instruction *I) {
    std::string Msg;
    raw_string_ostream OS(Msg);
    OS << "Need write barrier in function: " << F->getName() << "!!!\n"
       << "  instruction:" << *I;
    for (Value *Op : I->operands())
      if (isa<Instruction>(Op) && Op->getType()->isPointerTy())
        OS << "\n  operand:" << *Op;
    report_fatal_error(Twine(Msg));
  }

  Function *F;
  LoopInfo *LI;
  const DataLayout &DL;
  // Record gcwrite and gcwrite.agg
  DenseSet<CallBase *> BarrierSet;
  // Record managed AS1 load/store instructions eligible for stack elision
  DenseSet<Instruction *> NativeAccessSet;
  // Record store insts
  DenseSet<StoreInst *> StoreSet;
  // Record memcpy and memmove insts
  DenseSet<CallBase *> MemSet;
  // Record defs and users
  DenseMap<Value *, SetVector<Value *>> UsesMaps;
  // Record if there is safepoint in each BB
  DenseMap<BasicBlock *, bool> BBSafepointMaps;

  bool isStackBarrier(CallBase *Barrier) {
    switch (Barrier->getIntrinsicID()) {
    case Intrinsic::cj_gcwrite_ref:
    case Intrinsic::cj_gcread_struct:
      return isa<AllocaInst>(Barrier->getArgOperand(1)->stripPointerCasts());
    case Intrinsic::cj_gcwrite_struct:
    case Intrinsic::cj_gcread_ref:
      return isa<AllocaInst>(Barrier->getArgOperand(0)->stripPointerCasts());
    case Intrinsic::cj_array_copy_ref:
    case Intrinsic::cj_array_copy_struct:
      return isa<AllocaInst>(Barrier->getArgOperand(0)->stripPointerCasts()) &&
             isa<AllocaInst>(Barrier->getArgOperand(2)->stripPointerCasts());
    default:
      return false;
    }
  }

  bool optStackBarrier(CallBase *Barrier) {
    if (!isStackBarrier(Barrier))
      return false;
    return replaceBarrier(Barrier);
  }

  bool optFreshHeapRefBarrier(CallBase *Barrier) {
    using namespace cangjie;
    if (Barrier->getIntrinsicID() != Intrinsic::cj_gcwrite_ref ||
        Barrier->arg_size() != 4)
      return false;

    // Unknown strength must retain the runtime accessor: its field strength is
    // resolved dynamically, and the backend only treats explicit strengths as
    // eligible for the inline store-good path.
    auto *Strength =
        dyn_cast<ConstantInt>(Barrier->getArgOperand(GCWriteRef::Strength));
    if (!Strength ||
        (Strength->getZExtValue() != GCWriteRef::Strong &&
         Strength->getZExtValue() != GCWriteRef::NoKeepAlive))
      return false;

    Value *Base = Barrier->getArgOperand(GCWriteRef::BaseObj);
    auto *Alloc = dyn_cast<CallBase>(Base->stripPointerCasts());
    if (!Alloc || !isFreshZgcHeapAllocCall(Alloc))
      return false;

    // Prove both same-allocation provenance and a slot past the object/array
    // header. A stripped same-base pointer without this offset proof is not
    // enough to license the colored store-good path.
    if (!isFreshZgcHeapSlot(Alloc,
                            Barrier->getArgOperand(GCWriteRef::FieldPtr)))
      return false;

    Instruction *Begin = getNextNode(Alloc);
    if (!Begin)
      return false;
    BarrierNeed BN(Begin, Barrier, LI, BBSafepointMaps);
    if (BN.run())
      return false;

    Barrier->setMetadata(BarrierElidedMD,
                         MDNode::get(Barrier->getContext(), {}));
    return true;
  }

  bool optFreshHeapRefStore(StoreInst *Store) {
    if (!isManagedAS1RefStore(*Store))
      return false;

    // Raw managed stores are materialized as gcwrite.ref by the LLVM backend.
    // Carry the same proof through that lowering boundary instead of trying to
    // replace the store with an uncolored plain store.
    auto *Alloc = dyn_cast<CallBase>(
        findMemoryBasePointer(Store->getPointerOperand()));
    if (!Alloc || !isFreshZgcHeapAllocCall(Alloc) ||
        !isFreshZgcHeapSlot(Alloc, Store->getPointerOperand()))
      return false;

    Instruction *Begin = getNextNode(Alloc);
    if (!Begin)
      return false;
    BarrierNeed BN(Begin, Store, LI, BBSafepointMaps);
    if (BN.run())
      return false;

    Store->setMetadata(cangjie::BarrierElidedMD,
                       MDNode::get(Store->getContext(), {}));
    return true;
  }

  // Returns false (and keeps the barrier) when the intrinsic has no plain
  // memory equivalent, so an unhandled barrier is never silently dropped.
  bool replaceBarrier(CallBase *Barrier) {
    IRBuilder<> Builder(Barrier);
    Builder.SetInsertPoint(Barrier);
    Instruction *NewInst = createStoreOrMems(Barrier, Builder);
    if (!NewInst)
      return false;
    if (isa<LoadInst>(NewInst) || isa<StoreInst>(NewInst)) {
      NewInst->setMetadata("cj.plain.slot",
                           MDNode::get(Barrier->getContext(), {}));
    }
    Barrier->eraseFromParent();
    return true;
  }

  bool optNativeStackAccess(Instruction *Access) {
    Value *FieldPtr = nullptr;
    if (auto *LI = dyn_cast<LoadInst>(Access))
      FieldPtr = LI->getPointerOperand();
    else if (auto *SI = dyn_cast<StoreInst>(Access))
      FieldPtr = SI->getPointerOperand();
    else
      return false;

    auto PtrCheck = [this](Value *Ptr,
                           const std::function<bool(Value *)> &Check) {
      if (Check(Ptr))
        return true;
      auto *Arg = dyn_cast<Argument>(findMemoryBasePointer(Ptr));
      if (Arg == nullptr || !F->hasLocalLinkage())
        return false;
      DenseSet<std::pair<CallBase *, unsigned>> CallSets;
      return argumentCheck(F, Arg->getArgNo(), CallSets, Check);
    };

    bool IsFieldNotGV = PtrCheck(FieldPtr, [this](Value *Ptr) {
      return !hasGlobalOrArgumentOrigin(Ptr);
    });
    bool IsFieldNonHeap = PtrCheck(FieldPtr, [this](Value *Ptr) {
      return hasProvenNonHeapDestination(Ptr);
    });
    if (IsFieldNotGV && IsFieldNonHeap) {
      Access->setMetadata("cj.plain.slot",
                          MDNode::get(Access->getContext(), {}));
      return true;
    }
    return false;
  }

  bool argumentCheck(Function *Callee, unsigned ArgNo,
                     DenseSet<std::pair<CallBase *, unsigned>> &CallSets,
                     const std::function<bool(Value *)> &Check) {
    for (Use &U : Callee->uses()) {
      CallBase *CB = dyn_cast<CallBase>(U.getUser());
      // Must be a direct call.
      if (CB == nullptr || !CB->isCallee(&U) ||
          CB->getFunctionType() != F->getFunctionType())
        return false;

      if (CallSets.contains({CB, ArgNo})) {
        continue;
      }
      CallSets.insert({CB, ArgNo});
      if (Check(CB->getArgOperand(ArgNo)))
        continue;

      auto Arg =
          dyn_cast<Argument>(findMemoryBasePointer(CB->getArgOperand(ArgNo)));
      if (Arg == nullptr || !CB->getFunction()->hasLocalLinkage()) {
        return false;
      }
      unsigned CallerArgNo = Arg->getArgNo();
      if (argumentCheck(CB->getFunction(), CallerArgNo, CallSets, Check)) {
        continue;
      }
      return false;
    }
    return true;
  }

  std::pair<Value *, Value *> getBaseAndFieldPtrByBarrier(CallBase *Barrier) {
    Value *BasePtr = nullptr;
    Value *FieldPtr = nullptr;
    switch (Barrier->getIntrinsicID()) {
    default:
      report_fatal_error("Unsupported Cangjie Barrier Intrinsic!");
      break;
    // Value, BaseObj, FieldPtr
    case Intrinsic::cj_gcwrite_ref:
    // DstPtr, BaseObj, SrcPtr, Size
    case Intrinsic::cj_gcread_struct:
      BasePtr = Barrier->getArgOperand(1);
      FieldPtr = Barrier->getArgOperand(2);
      break;
    // BaseObj, FieldPtr
    case Intrinsic::cj_gcread_ref:
    // BaseObj, DstPtr, SrcPtr, Size
    case Intrinsic::cj_gcwrite_struct:
      BasePtr = Barrier->getArgOperand(0);
      FieldPtr = Barrier->getArgOperand(1);
      break;
    // DstBaseObj, DstFieldPtr, SrcBaseObj, SrcFieldPtr, Size
    case Intrinsic::cj_array_copy_ref:
    case Intrinsic::cj_array_copy_struct:
      BasePtr = Barrier->getArgOperand(0);
      break;
    }
    return {BasePtr, FieldPtr};
  }

  bool hasGlobalOrArgumentOriginInInt(Value *V,
                                      SmallPtrSetImpl<Value *> &Visited) {
    if (!Visited.insert(V).second) {
      return false;
    }

    auto *Op = dyn_cast<Operator>(V);
    if (Op == nullptr) {
      return false;
    }

    switch (Op->getOpcode()) {
    case Instruction::PtrToInt:
      return hasGlobalOrArgumentOrigin(Op->getOperand(0), Visited);
    case Instruction::Add:
    case Instruction::Or:
    case Instruction::And:
    case Instruction::Xor:
      for (Value *Operand : Op->operands()) {
        if (isa<ConstantInt>(Operand)) {
          continue;
        }
        if (hasGlobalOrArgumentOriginInInt(Operand, Visited)) {
          return true;
        }
      }
      return false;
    case Instruction::Sub:
      return isa<ConstantInt>(Op->getOperand(1)) &&
             hasGlobalOrArgumentOriginInInt(Op->getOperand(0), Visited);
    case Instruction::ZExt:
    case Instruction::SExt:
    case Instruction::Trunc:
      return hasGlobalOrArgumentOriginInInt(Op->getOperand(0), Visited);
    default:
      return false;
    }
  }

  bool hasGlobalOrArgumentOrigin(Value *Ptr,
                                 SmallPtrSetImpl<Value *> &Visited) {
    Ptr = Ptr->stripPointerCasts();
    if (!Visited.insert(Ptr).second) {
      return false;
    }

    if (isa<GlobalValue>(Ptr) || isa<Argument>(Ptr)) {
      return true;
    }

    if (auto *GEP = dyn_cast<GEPOperator>(Ptr)) {
      return hasGlobalOrArgumentOrigin(GEP->getPointerOperand(), Visited);
    }

    if (auto *GA = dyn_cast<GlobalAlias>(Ptr)) {
      if (GA->isInterposable()) {
        return true;
      }
      return hasGlobalOrArgumentOrigin(GA->getAliasee(), Visited);
    }

    auto *Op = dyn_cast<Operator>(Ptr);
    if (Op == nullptr) {
      return false;
    }

    switch (Op->getOpcode()) {
    case Instruction::IntToPtr:
      return hasGlobalOrArgumentOriginInInt(Op->getOperand(0), Visited);
    case Instruction::PHI:
    case Instruction::Select:
      for (Value *Operand : Op->operands()) {
        if (Operand->getType()->isPointerTy() &&
            hasGlobalOrArgumentOrigin(Operand, Visited)) {
          return true;
        }
      }
      return false;
    default:
      return false;
    }
  }

  bool hasGlobalOrArgumentOrigin(Value *Ptr) {
    SmallPtrSet<Value *, 8> Visited;
    return hasGlobalOrArgumentOrigin(Ptr, Visited);
  }

  // A null base object is not a storage-class proof. Raw barrier replacement
  // is valid only when the destination itself is rooted in an alloca or AS0;
  // an allocation-derived AS1 destination may be a heap reference slot.
  bool hasProvenNonHeapDestination(Value *Dst) {
    auto *DstTy = dyn_cast<PointerType>(Dst->getType());
    if (DstTy && DstTy->getAddressSpace() == 0)
      return true;

    Value *Base = findMemoryBasePointer(Dst);
    if (isa<AllocaInst>(Base))
      return true;
    auto *BaseTy = dyn_cast<PointerType>(Base->getType());
    return BaseTy && BaseTy->getAddressSpace() == 0;
  }

  bool optStructBarrier(CallBase *Barrier) {
    auto PtrCheck = [this](Value *Ptr,
                           const std::function<bool(Value *)> &Check) {
      if (Check(Ptr))
        return true;

      // Ptr is argument, check the parameters transferred by the caller.
      auto *Arg = dyn_cast<Argument>(findMemoryBasePointer(Ptr));
      if (Arg == nullptr || !F->hasLocalLinkage())
        return false;
      DenseSet<std::pair<CallBase *, unsigned>> CallSets;
      if (!argumentCheck(F, Arg->getArgNo(), CallSets, Check)) {
        return false;
      }
      return true;
    };

    auto [BasePtr, FieldPtr] = getBaseAndFieldPtrByBarrier(Barrier);
    if (BasePtr && FieldPtr) {
      bool IsBaseNull = PtrCheck(BasePtr, [](Value *Ptr) {
        Value *BP = Ptr->stripPointerCasts();
        auto *Const = dyn_cast<Constant>(BP);
        if (Const != nullptr && Const->isNullValue())
          return true;
        return false;
      });
      bool IsFieldNotGV = PtrCheck(FieldPtr, [this](Value *Ptr) {
        return !hasGlobalOrArgumentOrigin(Ptr);
      });
      bool IsFieldNonHeap = PtrCheck(FieldPtr, [this](Value *Ptr) {
        return hasProvenNonHeapDestination(Ptr);
      });
      // gcread/gcwrite to static pointer cannot be replace, even if base is
      // nullptr.
      if (IsBaseNull && IsFieldNotGV && IsFieldNonHeap) {
        return replaceBarrier(Barrier);
      }
    }

    if (Barrier->getIntrinsicID() == Intrinsic::cj_gcwrite_struct) {
      Value *Src = Barrier->getArgOperand(2);
      auto *Size = dyn_cast<ConstantInt>(Barrier->getArgOperand(3));
      if (!Size)
        return false;

      if (copyRangeContainsRef(Src, Barrier, Size->getZExtValue()) == false) {
        return replaceBarrier(Barrier);
      }
    }

    return false;
  }

  // Normally, we need to scan from the next node of CB.
  // When CB is terminator, it does not have next node,
  // so we need to scan from the begin of next BB.
  Instruction *getNextNode(Instruction *Origin) {
    if (Origin->isTerminator()) {
      auto Invoke = dyn_cast<InvokeInst>(Origin);
      assert(Invoke != nullptr && "Call can not be terminator!");
      // When the base is invoke, scan from normal BB.
      return (&*Invoke->getNormalDest()->begin());
    } else {
      // Normally, scan from the next node.
      return (Origin->getNextNode());
    }
  }

  void fillUses(SetVector<Value *> &Uses, Value *Val) {
    Uses.insert(Val);
    for (unsigned It = 0; It < Uses.size(); ++It) {
      Value *V = Uses[It];
      Uses.insert(V);
      for (auto Use : V->users()) {
        auto I = dyn_cast<Instruction>(Use);
        switch (I->getOpcode()) {
        default:
          break;
        case Instruction::BitCast:
        case Instruction::AddrSpaceCast:
        case Instruction::GetElementPtr:
        case Instruction::PHI:
        case Instruction::Select:
          Uses.insert(I);
          break;
        }
      }
    }
  }

  void initData() {
    for (auto &Arg : F->args()) {
      fillUses(UsesMaps[&Arg], &Arg);
    }

    for (auto &BB : *F) {
      bool IsSafepointBB = false;
      for (auto &I : BB) {
        if (isa<LoadInst>(&I) && containsGCPtrType(I.getType())) {
          fillUses(UsesMaps[&I], &I);
        }
        if (auto SI = dyn_cast<StoreInst>(&I)) {
          StoreSet.insert(SI);
        }
        if (isManagedAS1RefAccess(I)) {
          NativeAccessSet.insert(&I);
        }
        CallBase *CB = dyn_cast<CallBase>(&I);
        if (CB == nullptr) {
          continue;
        }
        if (isSafepointCall(CB)) {
          IsSafepointBB = true;
        }

        switch (CB->getIntrinsicID()) {
        default:
          break;
        case Intrinsic::cj_maybe_local_write_struct:
          // Preserve the local root registry update even on the GC idle path.
          continue;
        case Intrinsic::cj_gcwrite_ref:
        case Intrinsic::cj_gcwrite_struct:
        case Intrinsic::cj_gcread_ref:
        case Intrinsic::cj_gcread_struct:
        case Intrinsic::cj_array_copy_ref:
        case Intrinsic::cj_array_copy_struct:
          BarrierSet.insert(CB);
          continue;
        case Intrinsic::memcpy:
        case Intrinsic::memmove:
          MemSet.insert(CB);
          continue;
        }

        if (!containsGCPtrType(CB->getType()) &&
            !isMemoryContainsGCPtrType(CB->getType())) {
          continue;
        }
        fillUses(UsesMaps[CB], CB);
      }
      BBSafepointMaps[&BB] = IsSafepointBB;
    }
  }

  bool containsRefInArray(ArrayType *AT, uint64_t Start, uint64_t End,
                          uint64_t CurPos) {
    Type *ElementTy = AT->getElementType();
    uint64_t ElementSize = DL.getTypeAllocSize(ElementTy).getFixedValue();
    for (unsigned Idx = 0; Idx < AT->getNumElements(); ++Idx) {
      uint64_t Pos = CurPos + Idx * ElementSize;
      if (Pos + ElementSize <= Start)
        continue;
      if (Pos >= End)
        return false;

      if (isGCPointerType(ElementTy))
        return true;
      if (auto *ST = dyn_cast<StructType>(ElementTy)) {
        if (containsRefInStruct(ST, Start, End, Pos))
          return true;
      } else if (auto *NestedAT = dyn_cast<ArrayType>(ElementTy)) {
        if (containsRefInArray(NestedAT, Start, End, Pos))
          return true;
      }
    }
    return false;
  }

  bool containsRefInStruct(StructType *ST, uint64_t Start, uint64_t End,
                           uint64_t CurPos = 0) {
    const StructLayout *Layout = DL.getStructLayout(ST);
    for (uint32_t STNum = 0; STNum < ST->getNumElements(); STNum++) {
      uint64_t Pos = Layout->getElementOffset(STNum) + CurPos;
      Type *ET = ST->getElementType(STNum);
      uint64_t FieldSize = DL.getTypeAllocSize(ET).getFixedValue();
      if (Pos + FieldSize <= Start)
        continue;

      if (Pos >= End)
        return false;

      if (isGCPointerType(ET)) {
        return true;
      } else if (auto *EST = dyn_cast<StructType>(ET)) {
        if (containsRefInStruct(EST, Start, End, Pos))
          return true;
      } else if (auto *EAT = dyn_cast<ArrayType>(ET)) {
        if (containsRefInArray(EAT, Start, End, Pos))
          return true;
      }
    }
    return false;
  }

  // AggType describes the payload at Ptr. Offsets apply only when looking
  // through a GEP to the enclosing layout. An unproven range cannot license
  // removing a barrier.
  std::optional<bool> copyRangeContainsRef(Value *Ptr, CallBase *Site,
                                      uint64_t Bytes,
                                      bool CheckSourcePrefix = false) {
    auto Check = [&](Type *Ty, uint64_t Offset) -> std::optional<bool> {
      auto *ST = dyn_cast_or_null<StructType>(Ty);
      if (!ST || !ST->isSized())
        return std::nullopt;
      uint64_t Extent = DL.getTypeAllocSize(ST);
      if (Offset > Extent)
        return std::nullopt;
      if (Bytes > Extent - Offset) {
        // A reference in the known prefix of the source is still copied.
        if (CheckSourcePrefix && containsRefInStruct(ST, Offset, Extent))
          return true;
        return std::nullopt;
      }
      return containsRefInStruct(ST, Offset, Offset + Bytes);
    };

    // The layout of a managed object describes its payload, which starts behind
    // the object header.
    auto IsManagedObject = [](Value *V) {
      return isa<CallBase>(V) && isGCPointerType(V->getType());
    };

    // Do not strip zero-index GEPs along with the pointer casts.
    while (isa<BitCastOperator, AddrSpaceCastOperator>(Ptr))
      Ptr = cast<Operator>(Ptr)->getOperand(0);

    // Without AggType, a bare object points at its header, not at its payload.
    bool HasAggType = Site->getMetadata(LLVMContext::MD_cj_agg) != nullptr;
    if (HasAggType || !IsManagedObject(Ptr)) {
      auto Payload = Check(getCJPointeeType(Ptr, Site), 0);
      if (Payload.has_value() || HasAggType)
        return Payload;
    }

    // Use the GEP's explicit source layout even for a bare opaque argument.
    APInt Offset(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
    if (auto *GEP = dyn_cast<GEPOperator>(Ptr)) {
      if (GEP->accumulateConstantOffset(DL, Offset) && !Offset.isNegative()) {
        auto Range = Check(GEP->getSourceElementType(), Offset.getZExtValue());
        if (Range.has_value())
          return Range;
      }
    }

    Offset = 0;
    Value *Base = Ptr->stripAndAccumulateConstantOffsets(DL, Offset, true);
    if (Offset.isNegative())
      return std::nullopt;
    uint64_t PayloadOffset = Offset.getZExtValue();
    if (IsManagedObject(Base)) {
      if (PayloadOffset < ObjectHeadSize)
        return std::nullopt;
      PayloadOffset -= ObjectHeadSize;
    }
    return Check(getCJPointeeType(Base), PayloadOffset);
  }

  // Returns true when should be a barrier, false otherwise. Note that you need
  // to check whether the assignment instruction contains a ref.
  bool barriersCheckFail(Value *Op, Instruction *Cur) {
    SetVector<Value *> Origins;
    SetVector<Value *> Cache;
    // When the base is not gc pointer, do not need write barrier
    if (!isGCPointerOrGlobal(Op, Origins, Cache)) {
      return false;
    }

    if (isa<StoreInst>(Cur)) {
      // When base is global or gcpointer, always need write barrier.
      return true;
    }

    MemIntrinsic *MI = dyn_cast<MemIntrinsic>(Cur);
    assert(MI && "It should be a memory instruction.");
    auto *Size = dyn_cast<ConstantInt>(MI->getLength());
    if (!Size || Size->isZero())
      return false;
    uint64_t Bytes = Size->getZExtValue();
    if (copyRangeContainsRef(MI->getArgOperand(0), MI, Bytes) != true &&
        copyRangeContainsRef(MI->getArgOperand(1), MI, Bytes,
                             /*CheckSourcePrefix=*/true) != true)
      return false;

    bool NeedBarrier = false;
    for (auto Origin : Origins) {
      if (isa<AllocaInst>(Origin))
        continue;
      auto *CB = dyn_cast<CallBase>(Origin);
      if (!CB || !isNewMallocCall(CB))
        return true;

      Instruction *Begin = getNextNode(CB);
      BarrierNeed BN(Begin, Cur, LI, BBSafepointMaps);
      NeedBarrier |= BN.run();
    }

    return NeedBarrier;
  }

  bool isGCPointerOrGlobal(Value *Val, SetVector<Value *> &Origins,
                           SetVector<Value *> &Cache) {
    assert(Val != nullptr && "Illegal to ask for the type of nullptr");
    assert(Val->getType()->isPointerTy() && "should be a pointer type");

    bool Result = false;
    Val = Val->stripPointerCasts();
    if (Cache.contains(Val))
      return Result;

    Cache.insert(Val);
    if (auto GEP = dyn_cast<GetElementPtrInst>(Val)) {
      Result |= isGCPointerOrGlobal(GEP->getPointerOperand(), Origins, Cache);
    } else if (auto PI = dyn_cast<PHINode>(Val)) {
      for (Value *PIVal : PI->incoming_values()) {
        Result |= isGCPointerOrGlobal(PIVal, Origins, Cache);
      }
    } else if (auto SI = dyn_cast<SelectInst>(Val)) {
      Result |= isGCPointerOrGlobal(SI->getTrueValue(), Origins, Cache);
      Result |= isGCPointerOrGlobal(SI->getFalseValue(), Origins, Cache);
    } else {
      Result |= (isInt8AS1Pty(Val->getType()) || isa<GlobalVariable>(Val));
      Origins.insert(Val);
    }

    return Result;
  }
};

namespace {

using GlobalSlotKey = std::pair<const GlobalVariable *, int64_t>;

static bool resolveStaticSlot(const Value *Ptr, const DataLayout &DL,
                              GlobalSlotKey &OutKey) {
  if (!Ptr || !Ptr->getType()->isPointerTy() ||
      Ptr->getType()->getPointerAddressSpace() != 0)
    return false;
  APInt Offset(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
  const Value *Base =
      Ptr->stripAndAccumulateConstantOffsets(DL, Offset,
                                             /*AllowNonInbounds=*/false);
  auto *GV = dyn_cast<GlobalVariable>(Base);
  if (!GV || Offset.isNegative() || !Offset.isSignedIntN(64))
    return false;
  OutKey = {GV, Offset.getSExtValue()};
  return true;
}

static Value *stripBitCastsAndSameObjRelocs(Value *V) {
  for (unsigned Depth = 0; Depth < 16 && V; ++Depth) {
    if (auto *BC = dyn_cast<BitCastOperator>(V)) {
      V = BC->getOperand(0);
    } else if (auto *Reloc = dyn_cast<GCRelocateInst>(V)) {
      if (Reloc->getIntrinsicID() != Intrinsic::cj_gc_relocate ||
          Reloc->getBasePtr() != Reloc->getDerivedPtr())
        break;
      V = Reloc->getDerivedPtr();
    } else {
      break;
    }
  }
  return V;
}

static bool isValueKnownNonNull(Value *V) {
  V = stripBitCastsAndSameObjRelocs(V);
  if (auto *I = dyn_cast<Instruction>(V))
    if (I->getMetadata(LLVMContext::MD_nonnull))
      return true;
  if (auto *CB = dyn_cast<CallBase>(V)) {
    if (CB->hasRetAttr(Attribute::NonNull))
      return true;
    if (isFreshAllocCall(CB))
      return true;
  }
  return false;
}

static bool rangesDisjoint(int64_t AOff, uint64_t ASize, int64_t BOff,
                           uint64_t BSize) {
  if (AOff < 0 || BOff < 0)
    return false;
  uint64_t UA = static_cast<uint64_t>(AOff);
  uint64_t UB = static_cast<uint64_t>(BOff);
  if (UA > UINT64_MAX - ASize || UB > UINT64_MAX - BSize)
    return false;
  return UA + ASize <= UB || UB + BSize <= UA;
}

// Compute constant byte offset from a GlobalVariable through inbounds GEPs,
// bitcasts, and same-width addrspacecasts. Returns false if non-constant or
// not rooted at a GlobalVariable.
static bool resolveGlobalOffsetAnyAS(const Value *Ptr, const DataLayout &DL,
                                     const GlobalVariable *&OutGV,
                                     int64_t &OutOff) {
  if (!Ptr || !Ptr->getType()->isPointerTy())
    return false;
  unsigned BitWidth = DL.getIndexTypeSizeInBits(Ptr->getType());
  APInt TotalOff(BitWidth, 0);
  const Value *Cur = Ptr;
  for (unsigned Depth = 0; Depth < 32; ++Depth) {
    if (const auto *GV = dyn_cast<GlobalVariable>(Cur)) {
      if (TotalOff.isNegative() || !TotalOff.isSignedIntN(64))
        return false;
      OutGV = GV;
      OutOff = TotalOff.getSExtValue();
      return true;
    }
    if (const auto *GEP = dyn_cast<GEPOperator>(Cur)) {
      if (!GEP->isInBounds())
        return false;
      unsigned GEPBits = DL.getIndexTypeSizeInBits(GEP->getType());
      if (GEPBits != BitWidth)
        return false;
      APInt Step(BitWidth, 0);
      if (!GEP->accumulateConstantOffset(DL, Step))
        return false;
      TotalOff += Step;
      Cur = GEP->getPointerOperand();
      continue;
    }
    if (const auto *Op = dyn_cast<Operator>(Cur)) {
      if (Op->getOpcode() == Instruction::BitCast) {
        Cur = Op->getOperand(0);
        continue;
      }
      if (Op->getOpcode() == Instruction::AddrSpaceCast) {
        const Value *Src = Op->getOperand(0);
        if (!Src->getType()->isPointerTy() ||
            DL.getIndexTypeSizeInBits(Src->getType()) != BitWidth)
          return false;
        Cur = Src;
        continue;
      }
    }
    return false;
  }
  return false;
}

// Prove that a memory write to Dst (in AS0 or AS1) cannot alias GlobalSlotKey.
// Note: in Cangjie, inlined `struct mut` methods on global structs cast AS0 @g
// to AS1 via addrspacecast, so AS1 alone NEVER proves disjointness from AS0
// GlobalVariables. Only proven-disjoint bases (alloca, distinct GlobalVariable,
// fresh allocation, or disjoint constant byte range in the same GlobalVariable)
// return true; everything else fails closed (returns false).
static bool isPtrDisjointFromStaticSlot(const Value *Dst,
                                        const GlobalSlotKey &Key,
                                        const DataLayout &DL,
                                        std::optional<uint64_t> WriteSize = std::nullopt) {
  if (!Dst || !Dst->getType()->isPointerTy())
    return false;
  const Value *Base = getUnderlyingObject(Dst);
  if (isa<AllocaInst>(Base))
    return true;
  if (const auto *OtherGV = dyn_cast<GlobalVariable>(Base)) {
    if (OtherGV != Key.first)
      return true;
    if (WriteSize.has_value()) {
      const GlobalVariable *OffGV = nullptr;
      int64_t Off = 0;
      if (resolveGlobalOffsetAnyAS(Dst, DL, OffGV, Off) && OffGV == Key.first) {
        uint64_t RefSize = DL.getPointerSize(1);
        if (rangesDisjoint(Off, *WriteSize, Key.second, RefSize))
          return true;
      }
    }
    return false;
  }
  if (const auto *CB = dyn_cast<CallBase>(Base))
    if (isFreshAllocCall(CB))
      return true;
  return false;
}

// Fail-closed clobber check for an AS0 GlobalVariable reference slot.
// Synchronization, volatile, atomic, and potentially aliasing writes clobber.
static bool mayClobberStaticSlot(const Instruction &I, const GlobalSlotKey &Key,
                                 const DataLayout &DL) {
  if (isa<FenceInst>(I) || isa<AtomicRMWInst>(I) || isa<AtomicCmpXchgInst>(I))
    return true;
  if (const auto *LI = dyn_cast<LoadInst>(&I))
    return LI->isVolatile() || !LI->isUnordered();
  if (const auto *SI = dyn_cast<StoreInst>(&I)) {
    if (SI->isVolatile() || !SI->isUnordered())
      return true;
    uint64_t StoreSize =
        DL.getTypeStoreSize(SI->getValueOperand()->getType()).getFixedValue();
    return !isPtrDisjointFromStaticSlot(SI->getPointerOperand(), Key, DL,
                                        StoreSize);
  }
  const auto *CB = dyn_cast<CallBase>(&I);
  if (!CB)
    return I.mayWriteToMemory();
  if (CB->isInlineAsm())
    return true;

  Intrinsic::ID ID = CB->getIntrinsicID();
  if (ID != Intrinsic::not_intrinsic) {
    switch (ID) {
    case Intrinsic::cj_gcread_ref:
    case Intrinsic::cj_gcread_weakref:
    case Intrinsic::cj_gcread_static_ref:
    case Intrinsic::lifetime_start:
    case Intrinsic::lifetime_end:
    case Intrinsic::dbg_declare:
    case Intrinsic::dbg_value:
    case Intrinsic::dbg_label:
    case Intrinsic::assume:
    case Intrinsic::expect:
    case Intrinsic::expect_with_probability:
    case Intrinsic::invariant_start:
    case Intrinsic::invariant_end:
      return false;
    case Intrinsic::cj_gcwrite_ref: {
      // Arg 2 is FieldPtr; may point to an addrspacecast'd global struct field.
      return !isPtrDisjointFromStaticSlot(CB->getArgOperand(2), Key, DL,
                                          DL.getPointerSize(1));
    }
    case Intrinsic::cj_gcwrite_struct: {
      // Arg 1 is DstPtr, Arg 3 is Size.
      std::optional<uint64_t> Size;
      if (const auto *CI = dyn_cast<ConstantInt>(CB->getArgOperand(3)))
        Size = CI->getZExtValue();
      return !isPtrDisjointFromStaticSlot(CB->getArgOperand(1), Key, DL, Size);
    }
    case Intrinsic::cj_gcread_struct:
    case Intrinsic::cj_gcread_static_struct: {
      std::optional<uint64_t> Size;
      unsigned SizeIdx = (ID == Intrinsic::cj_gcread_struct) ? 3 : 2;
      if (CB->arg_size() > SizeIdx)
        if (const auto *CI = dyn_cast<ConstantInt>(CB->getArgOperand(SizeIdx)))
          Size = CI->getZExtValue();
      return !isPtrDisjointFromStaticSlot(CB->getArgOperand(0), Key, DL, Size);
    }
    case Intrinsic::cj_gcwrite_static_ref: {
      GlobalSlotKey WriteKey;
      if (!resolveStaticSlot(CB->getArgOperand(1), DL, WriteKey))
        return true;
      if (WriteKey.first != Key.first)
        return false;
      uint64_t RefSize = DL.getPointerSize(1);
      return !rangesDisjoint(WriteKey.second, RefSize, Key.second, RefSize);
    }
    case Intrinsic::cj_gcwrite_static_struct: {
      std::optional<uint64_t> Size;
      if (CB->arg_size() > 2)
        if (const auto *CI = dyn_cast<ConstantInt>(CB->getArgOperand(2)))
          Size = CI->getZExtValue();
      return !isPtrDisjointFromStaticSlot(CB->getArgOperand(0), Key, DL, Size);
    }
    case Intrinsic::memcpy:
    case Intrinsic::memmove:
    case Intrinsic::memset: {
      const auto *MI = cast<MemIntrinsic>(CB);
      if (MI->isVolatile())
        return true;
      std::optional<uint64_t> Size;
      if (const auto *CI = dyn_cast<ConstantInt>(MI->getLength()))
        Size = CI->getZExtValue();
      return !isPtrDisjointFromStaticSlot(CB->getArgOperand(0), Key, DL, Size);
    }
    case Intrinsic::cj_atomic_load:
    case Intrinsic::cj_atomic_store:
    case Intrinsic::cj_atomic_swap:
    case Intrinsic::cj_atomic_compare_swap:
      return true;
    default:
      return CB->getCalledFunction()->getName().starts_with("llvm.cj.") ||
             !CB->onlyReadsMemory();
    }
  }

  // A readonly mutator call can still stop for collection. Only a leaf
  // with no writes lets the current read cross the call.
  return !CB->hasFnAttr("gc-leaf-function") || CB->hasFnAttr("gc-safepoint") ||
         !CB->onlyReadsMemory();
}

static bool dominatesPhiEdge(const Instruction *DefI, BasicBlock *Pred,
                             BasicBlock *Succ, const DominatorTree &DT) {
  if (DefI->getParent() == Pred) {
    if (const auto *II = dyn_cast<InvokeInst>(DefI))
      return II->getNormalDest() == Succ;
    return true;
  }
  return DT.properlyDominates(DefI->getParent(), Pred);
}

struct StaticSlotState {
  enum KindTy : uint8_t { Top = 0, Val = 1, Merge = 2, Bottom = 3 };
  KindTy Kind = Top;
  bool NonNull = false;
  Value *ValPtr = nullptr;
  BasicBlock *MergeBB = nullptr;

  bool operator==(const StaticSlotState &O) const {
    if (Kind != O.Kind || NonNull != O.NonNull)
      return false;
    if (Kind == Val)
      return ValPtr == O.ValPtr;
    if (Kind == Merge)
      return MergeBB == O.MergeBB;
    return true;
  }
  bool operator!=(const StaticSlotState &O) const { return !(*this == O); }

  static StaticSlotState top() { return StaticSlotState{}; }
  static StaticSlotState bottom() {
    StaticSlotState S;
    S.Kind = Bottom;
    return S;
  }
  static StaticSlotState value(Value *V, bool NN) {
    StaticSlotState S;
    S.Kind = Val;
    S.NonNull = NN;
    S.ValPtr = V;
    return S;
  }
  static StaticSlotState merge(BasicBlock *BB, bool NN) {
    StaticSlotState S;
    S.Kind = Merge;
    S.NonNull = NN;
    S.MergeBB = BB;
    return S;
  }
};

static StaticSlotState meetStaticSlot(const StaticSlotState &A,
                                      const StaticSlotState &B,
                                      BasicBlock *AtBB) {
  if (A.Kind == StaticSlotState::Top)
    return B;
  if (B.Kind == StaticSlotState::Top)
    return A;
  if (A.Kind == StaticSlotState::Bottom || B.Kind == StaticSlotState::Bottom)
    return StaticSlotState::bottom();
  bool NN = A.NonNull && B.NonNull;
  if (A.Kind == StaticSlotState::Val && B.Kind == StaticSlotState::Val &&
      A.ValPtr == B.ValPtr)
    return StaticSlotState::value(A.ValPtr, NN);
  if (A.Kind == StaticSlotState::Merge && B.Kind == StaticSlotState::Merge &&
      A.MergeBB == B.MergeBB)
    return StaticSlotState::merge(A.MergeBB, NN);
  return StaticSlotState::merge(AtBB, NN);
}

static bool extractNullICmp(const ICmpInst *IC, Value *&PtrOp, bool &IsEq) {
  auto Pred = IC->getPredicate();
  if (Pred != ICmpInst::ICMP_EQ && Pred != ICmpInst::ICMP_NE)
    return false;
  Value *Op0 = IC->getOperand(0);
  Value *Op1 = IC->getOperand(1);
  if (isa<ConstantPointerNull>(Op1) && Op0->getType()->isPointerTy()) {
    PtrOp = Op0;
    IsEq = (Pred == ICmpInst::ICMP_EQ);
    return true;
  }
  if (isa<ConstantPointerNull>(Op0) && Op1->getType()->isPointerTy()) {
    PtrOp = Op1;
    IsEq = (Pred == ICmpInst::ICMP_EQ);
    return true;
  }
  return false;
}

// Optimistic SCCP-style forward dataflow for gcread.static.ref /
// gcwrite.static.ref on AS0 GlobalVariable slots. Handles dominating read/write
// forwarding, diamond/merge PHI forwarding (e.g. inlined lazy singletons), and
// null-check folding across non-clobbering paths while staying fail-closed
// across clobbering calls, writes (including addrspacecast'd AS1 global
// writes), atomics, volatiles, and fences.
static bool optimizeStaticRefReads(Function &F) {
  if (!EnableStaticRefCSE || F.isDeclaration() || F.empty())
    return false;

  const DataLayout &DL = F.getParent()->getDataLayout();

  // 1. Identify candidate GlobalSlotKeys with deterministic ordering.
  struct SlotCounts {
    unsigned Reads = 0;
    unsigned Writes = 0;
    unsigned DiscoveryIdx = 0;
  };
  DenseMap<GlobalSlotKey, SlotCounts> Counts;
  SmallVector<GlobalSlotKey, 16> DiscoveredKeys;
  auto TouchKey = [&](const GlobalSlotKey &Key) -> SlotCounts & {
    auto It = Counts.find(Key);
    if (It == Counts.end()) {
      SlotCounts SC;
      SC.DiscoveryIdx = DiscoveredKeys.size();
      DiscoveredKeys.push_back(Key);
      It = Counts.insert({Key, SC}).first;
    }
    return It->second;
  };
  for (BasicBlock &BB : F) {
    for (Instruction &I : BB) {
      auto *II = dyn_cast<IntrinsicInst>(&I);
      if (!II)
        continue;
      GlobalSlotKey Key;
      if (II->getIntrinsicID() == Intrinsic::cj_gcread_static_ref) {
        if (resolveStaticSlot(II->getArgOperand(0), DL, Key))
          TouchKey(Key).Reads++;
      } else if (II->getIntrinsicID() == Intrinsic::cj_gcwrite_static_ref) {
        if (resolveStaticSlot(II->getArgOperand(1), DL, Key))
          TouchKey(Key).Writes++;
      }
    }
  }

  struct CandidateSlot {
    unsigned Reads = 0;
    unsigned DiscoveryIdx = 0;
    GlobalSlotKey Key;
  };
  SmallVector<CandidateSlot, 8> Candidates;
  for (const GlobalSlotKey &Key : DiscoveredKeys) {
    const SlotCounts &SC = Counts[Key];
    if (SC.Reads >= 2 || (SC.Reads >= 1 && SC.Writes >= 1))
      Candidates.push_back({SC.Reads, SC.DiscoveryIdx, Key});
  }
  if (Candidates.empty())
    return false;

  constexpr unsigned MaxTrackedSlots = 16;
  llvm::sort(Candidates, [](const CandidateSlot &A, const CandidateSlot &B) {
    if (A.Reads != B.Reads)
      return A.Reads > B.Reads;
    StringRef NameA = A.Key.first->getName();
    StringRef NameB = B.Key.first->getName();
    if (NameA != NameB)
      return NameA < NameB;
    if (A.Key.second != B.Key.second)
      return A.Key.second < B.Key.second;
    return A.DiscoveryIdx < B.DiscoveryIdx;
  });
  if (Candidates.size() > MaxTrackedSlots)
    Candidates.resize(MaxTrackedSlots);

  SmallVector<GlobalSlotKey, 16> Slots;
  DenseMap<GlobalSlotKey, unsigned> SlotIndex;
  for (const CandidateSlot &C : Candidates) {
    SlotIndex[C.Key] = Slots.size();
    Slots.push_back(C.Key);
  }
  const unsigned NumSlots = Slots.size();

  // 2. Run optimistic executable-edge dataflow fixpoint in RPO priority.
  using StateVec = SmallVector<StaticSlotState, 4>;
  using EdgeKey = std::pair<BasicBlock *, BasicBlock *>;

  SmallPtrSet<BasicBlock *, 32> ExecutableBlocks;
  DenseSet<EdgeKey> ExecutableEdges;
  DenseMap<BasicBlock *, StateVec> InStates;
  DenseMap<EdgeKey, StateVec> OutEdgeStates;

  struct ForwardInfo {
    unsigned SlotIdx = 0;
    StaticSlotState State;
  };
  DenseMap<CallInst *, ForwardInfo> Forwarded;
  // Track blocks whose conditional branch consulted Forwarded[ReadCI] so that
  // if Forwarded[ReadCI] degrades (e.g. NonNull true->false or erased) even
  // when an intervening clobber keeps OutEdge == Bottom, those branch blocks
  // are forcibly re-evaluated.
  DenseMap<CallInst *, SmallVector<BasicBlock *, 2>> ReadBranchUsers;
  SmallPtrSet<BasicBlock *, 16> ForceRevisit;

  // Assign RPO order numbers so the worklist processes dominators before
  // merges.
  ReversePostOrderTraversal<Function *> RPOT(&F);
  DenseMap<BasicBlock *, unsigned> RPOOrder;
  unsigned Order = 0;
  for (BasicBlock *BB : RPOT)
    RPOOrder[BB] = Order++;

  SmallVector<BasicBlock *, 32> Worklist;
  SmallPtrSet<BasicBlock *, 32> InWorklist;
  auto Enqueue = [&](BasicBlock *BB) {
    if (InWorklist.insert(BB).second)
      Worklist.push_back(BB);
  };

  BasicBlock *Entry = &F.getEntryBlock();
  ExecutableBlocks.insert(Entry);
  Enqueue(Entry);

  const unsigned MaxSteps = F.size() * 16 + 256;
  unsigned Steps = 0;

  while (!Worklist.empty()) {
    if (++Steps > MaxSteps)
      return false;

    auto BestIt = Worklist.begin();
    unsigned BestOrd = RPOOrder.lookup(*BestIt);
    for (auto It = std::next(Worklist.begin()); It != Worklist.end(); ++It) {
      unsigned Ord = RPOOrder.lookup(*It);
      if (Ord < BestOrd) {
        BestOrd = Ord;
        BestIt = It;
      }
    }
    BasicBlock *BB = *BestIt;
    Worklist.erase(BestIt);
    InWorklist.erase(BB);

    // Compute InState[BB] as meet over all currently executable incoming edges.
    StateVec Cur(NumSlots, StaticSlotState::top());
    if (BB == Entry) {
      Cur.assign(NumSlots, StaticSlotState::bottom());
    } else {
      bool AnyExecPred = false;
      for (BasicBlock *Pred : predecessors(BB)) {
        EdgeKey E{Pred, BB};
        if (!ExecutableEdges.contains(E))
          continue;
        AnyExecPred = true;
        auto It = OutEdgeStates.find(E);
        if (It == OutEdgeStates.end())
          continue;
        for (unsigned S = 0; S < NumSlots; ++S)
          Cur[S] = meetStaticSlot(Cur[S], It->second[S], BB);
      }
      if (!AnyExecPred)
        continue;
      for (unsigned S = 0; S < NumSlots; ++S)
        if (Cur[S].Kind == StaticSlotState::Top)
          Cur[S] = StaticSlotState::bottom();
    }

    auto &PrevIn = InStates[BB];
    bool FirstVisit = PrevIn.empty();
    bool Forced = ForceRevisit.erase(BB);
    if (!FirstVisit && !Forced && PrevIn == Cur)
      continue;
    PrevIn = Cur;

    auto NotifyReadBranchUsers = [&](CallInst *ReadCI) {
      auto UIt = ReadBranchUsers.find(ReadCI);
      if (UIt == ReadBranchUsers.end())
        return;
      for (BasicBlock *DepBB : UIt->second) {
        if (ExecutableBlocks.contains(DepBB)) {
          ForceRevisit.insert(DepBB);
          Enqueue(DepBB);
        }
      }
    };

    // Transfer function over BB instructions.
    for (Instruction &I : *BB) {
      if (auto *II = dyn_cast<IntrinsicInst>(&I)) {
        Intrinsic::ID IID = II->getIntrinsicID();
        if (IID == Intrinsic::cj_gcread_static_ref) {
          GlobalSlotKey Key;
          if (resolveStaticSlot(II->getArgOperand(0), DL, Key)) {
            auto It = SlotIndex.find(Key);
            if (It != SlotIndex.end()) {
              unsigned S = It->second;
              auto OldFwdIt = Forwarded.find(II);
              bool HadOld = (OldFwdIt != Forwarded.end());
              StaticSlotState OldSt =
                  HadOld ? OldFwdIt->second.State : StaticSlotState::top();
              if (Cur[S].Kind == StaticSlotState::Val ||
                  Cur[S].Kind == StaticSlotState::Merge) {
                Forwarded[II] = {S, Cur[S]};
                if (!HadOld || OldSt != Cur[S])
                  NotifyReadBranchUsers(II);
              } else {
                if (HadOld) {
                  Forwarded.erase(II);
                  NotifyReadBranchUsers(II);
                }
                Cur[S] = StaticSlotState::value(II, isValueKnownNonNull(II));
              }
              continue;
            }
          }
          continue;
        }
        if (IID == Intrinsic::cj_gcwrite_static_ref) {
          GlobalSlotKey Key;
          bool Resolved = resolveStaticSlot(II->getArgOperand(1), DL, Key);
          uint64_t RefSize = DL.getPointerSize(1);
          for (unsigned S = 0; S < NumSlots; ++S) {
            if (Resolved && Key == Slots[S]) {
              Value *Written = II->getArgOperand(0);
              Cur[S] =
                  StaticSlotState::value(Written, isValueKnownNonNull(Written));
            } else if (!Resolved ||
                       (Key.first == Slots[S].first &&
                        !rangesDisjoint(Key.second, RefSize, Slots[S].second,
                                        RefSize))) {
              Cur[S] = StaticSlotState::bottom();
            }
          }
          continue;
        }
      }

      for (unsigned S = 0; S < NumSlots; ++S) {
        if (Cur[S].Kind == StaticSlotState::Bottom)
          continue;
        if (mayClobberStaticSlot(I, Slots[S], DL))
          Cur[S] = StaticSlotState::bottom();
      }
    }

    // Propagate along outgoing edges, folding provably constant null checks and
    // refining NonNull along guarded non-null edges.
    auto PropagateEdge = [&](BasicBlock *Succ, const StateVec &EdgeSt) {
      EdgeKey E{BB, Succ};
      bool EdgeAdded = ExecutableEdges.insert(E).second;
      bool BlockAdded = ExecutableBlocks.insert(Succ).second;
      auto &OldEdge = OutEdgeStates[E];
      if (EdgeAdded || BlockAdded || OldEdge != EdgeSt) {
        OldEdge = EdgeSt;
        Enqueue(Succ);
      }
    };

    Instruction *Term = BB->getTerminator();
    if (auto *BI = dyn_cast<UncondBrInst>(Term)) {
      PropagateEdge(BI->getSuccessor(), Cur);
      continue;
    }
    if (auto *BI = dyn_cast<CondBrInst>(Term)) {
      if (auto *ConstCond = dyn_cast<ConstantInt>(BI->getCondition())) {
        BasicBlock *Target =
            ConstCond->isZero() ? BI->getSuccessor(1) : BI->getSuccessor(0);
        PropagateEdge(Target, Cur);
        continue;
      }
      Value *PtrOp = nullptr;
      bool IsEq = false;
      auto *IC = dyn_cast<ICmpInst>(BI->getCondition());
      if (IC && extractNullICmp(IC, PtrOp, IsEq)) {
        Value *CanonPtr = stripBitCastsAndSameObjRelocs(PtrOp);
        std::optional<bool> KnownIsNull;
        SmallVector<unsigned, 2> RefineSlots;

        if (auto *ReadCI = dyn_cast<CallInst>(CanonPtr)) {
          auto *ReadII = dyn_cast<IntrinsicInst>(ReadCI);
          if (ReadII &&
              ReadII->getIntrinsicID() == Intrinsic::cj_gcread_static_ref) {
            auto &Users = ReadBranchUsers[ReadCI];
            if (!llvm::is_contained(Users, BB))
              Users.push_back(BB);
          }
          auto FIt = Forwarded.find(ReadCI);
          if (FIt != Forwarded.end()) {
            if (FIt->second.State.NonNull) {
              KnownIsNull = false;
            } else if (Cur[FIt->second.SlotIdx] == FIt->second.State) {
              RefineSlots.push_back(FIt->second.SlotIdx);
            }
          }
        }
        if (!KnownIsNull.has_value()) {
          for (unsigned S = 0; S < NumSlots; ++S) {
            if (Cur[S].Kind == StaticSlotState::Val &&
                stripBitCastsAndSameObjRelocs(Cur[S].ValPtr) == CanonPtr) {
              if (Cur[S].NonNull) {
                KnownIsNull = false;
                break;
              }
              RefineSlots.push_back(S);
            }
          }
        }

        if (KnownIsNull.has_value()) {
          bool CondVal = IsEq ? *KnownIsNull : !*KnownIsNull;
          BasicBlock *LiveSucc =
              CondVal ? BI->getSuccessor(0) : BI->getSuccessor(1);
          PropagateEdge(LiveSucc, Cur);
          continue;
        }

        BasicBlock *TrueSucc = BI->getSuccessor(0);
        BasicBlock *FalseSucc = BI->getSuccessor(1);
        if (TrueSucc == FalseSucc) {
          PropagateEdge(TrueSucc, Cur);
          continue;
        }
        StateVec NonNullState = Cur;
        for (unsigned S : RefineSlots)
          NonNullState[S].NonNull = true;
        // IsEq == true  => FalseSucc proves PtrOp != null.
        // IsEq == false => TrueSucc proves PtrOp != null.
        PropagateEdge(TrueSucc, IsEq ? Cur : NonNullState);
        PropagateEdge(FalseSucc, IsEq ? NonNullState : Cur);
        continue;
      }
    }

    for (BasicBlock *Succ : successors(Term))
      PropagateEdge(Succ, Cur);
  }

  // Collect forwarded reads in deterministic IR order.
  SmallVector<std::pair<CallInst *, ForwardInfo>, 16> LiveForwarded;
  for (BasicBlock &BB : F) {
    if (!ExecutableBlocks.contains(&BB))
      continue;
    for (Instruction &I : BB) {
      if (auto *CI = dyn_cast<CallInst>(&I)) {
        auto FIt = Forwarded.find(CI);
        if (FIt != Forwarded.end())
          LiveForwarded.push_back({CI, FIt->second});
      }
    }
  }
  if (LiveForwarded.empty())
    return false;

  bool Changed = false;
  bool CFGChanged = false;

  // Snapshot WeakTrackingVH for every Instruction* retained in LiveForwarded
  // and OutEdgeStates BEFORE CFG pruning (Steps 1-3): BasicBlock::removePredecessor
  // can simplify/delete PHINodes and EliminateUnreachableBlocks can erase dead
  // instructions. WeakTrackingVH follows RAUW and nulls out on deletion.
  DenseMap<const Value *, WeakTrackingVH> TrackedVals;
  auto TrackIfInst = [&](Value *V) {
    if (isa_and_nonnull<Instruction>(V))
      TrackedVals.try_emplace(V, WeakTrackingVH(V));
  };
  for (const auto &EntryFwd : LiveForwarded) {
    TrackIfInst(EntryFwd.first);
    if (EntryFwd.second.State.Kind == StaticSlotState::Val)
      TrackIfInst(EntryFwd.second.State.ValPtr);
  }
  for (const auto &EdgeEntry : OutEdgeStates) {
    for (const StaticSlotState &S : EdgeEntry.second) {
      if (S.Kind == StaticSlotState::Val)
        TrackIfInst(S.ValPtr);
    }
  }

  // 3. Step 1 & 2: Fold known-non-null ICmps and single-executable-edge
  // conditional branches in deterministic IR order BEFORE materializing PHIs so
  // the CFG matches the executable subgraph.
  for (const auto &EntryFwd : LiveForwarded) {
    if (!EntryFwd.second.State.NonNull)
      continue;
    CallInst *ReadCI = EntryFwd.first;
    for (User *U : llvm::make_early_inc_range(ReadCI->users())) {
      auto *IC = dyn_cast<ICmpInst>(U);
      if (!IC || !ExecutableBlocks.contains(IC->getParent()))
        continue;
      Value *PtrOp = nullptr;
      bool IsEq = false;
      if (!extractNullICmp(IC, PtrOp, IsEq))
        continue;
      if (stripBitCastsAndSameObjRelocs(PtrOp) != ReadCI)
        continue;
      IC->replaceAllUsesWith(ConstantInt::getBool(IC->getContext(), !IsEq));
      IC->eraseFromParent();
      Changed = true;
    }
  }

  for (BasicBlock &BB : F) {
    if (!ExecutableBlocks.contains(&BB))
      continue;
    auto *BI = dyn_cast<CondBrInst>(BB.getTerminator());
    if (!BI)
      continue;
    BasicBlock *T = BI->getSuccessor(0);
    BasicBlock *Fa = BI->getSuccessor(1);
    bool ExecT = ExecutableEdges.contains({&BB, T});
    bool ExecF = ExecutableEdges.contains({&BB, Fa});
    BasicBlock *LiveSucc = nullptr;
    BasicBlock *DeadSucc = nullptr;
    if (auto *CC = dyn_cast<ConstantInt>(BI->getCondition())) {
      LiveSucc = CC->isZero() ? Fa : T;
      DeadSucc = CC->isZero() ? T : Fa;
    } else if (ExecT && !ExecF) {
      LiveSucc = T;
      DeadSucc = Fa;
    } else if (ExecF && !ExecT) {
      LiveSucc = Fa;
      DeadSucc = T;
    } else {
      continue;
    }
    Value *OldCond = BI->getCondition();
    DeadSucc->removePredecessor(&BB);
    UncondBrInst::Create(LiveSucc, BI->getIterator());
    BI->eraseFromParent();
    if (auto *OldCondI = dyn_cast<Instruction>(OldCond))
      if (OldCondI->use_empty() && !OldCondI->mayHaveSideEffects())
        OldCondI->eraseFromParent();
    Changed = true;
    CFGChanged = true;
  }

  // 4. Step 3: Remove blocks made unreachable by folding dead init branches.
  if (CFGChanged)
    EliminateUnreachableBlocks(F);

  // Rebuild live block set and DominatorTree on the post-pruning CFG.
  SmallPtrSet<BasicBlock *, 32> SurvivingBlocks;
  for (BasicBlock &BB : F)
    SurvivingBlocks.insert(&BB);
  DominatorTree DT(F);

  auto ResolveTracked = [&](Value *RawV) -> Value * {
    if (!RawV)
      return nullptr;
    auto It = TrackedVals.find(RawV);
    if (It != TrackedVals.end())
      return It->second;
    return RawV;
  };

  // Partition surviving forwarded reads in deterministic IR order.
  SmallVector<std::pair<CallInst *, ForwardInfo>, 16> ValReads;
  SmallVector<std::pair<CallInst *, ForwardInfo>, 16> MergeReads;
  for (const auto &Item : LiveForwarded) {
    auto *LiveRead = dyn_cast_or_null<CallInst>(ResolveTracked(Item.first));
    if (!LiveRead || LiveRead != Item.first ||
        !SurvivingBlocks.contains(LiveRead->getParent()))
      continue;
    if (Item.second.State.Kind == StaticSlotState::Val)
      ValReads.push_back(Item);
    else if (Item.second.State.Kind == StaticSlotState::Merge)
      MergeReads.push_back(Item);
  }

  // Track replacements and defer erasing replaced reads until AFTER both Step
  // 4a and Step 4b complete so chained writes (gcread @G1 -> gcwrite @G2 ->
  // gcread @G2) never reference a freed Instruction*.
  DenseMap<Value *, Value *> ReplacedWith;
  SmallVector<CallInst *, 16> ReadsToErase;
  auto ResolveReplacement = [&](Value *RawV) -> Value * {
    Value *V = ResolveTracked(RawV);
    SmallPtrSet<Value *, 8> Seen;
    while (V) {
      auto It = ReplacedWith.find(V);
      if (It == ReplacedWith.end() || !Seen.insert(V).second)
        break;
      V = It->second;
    }
    return V;
  };

  // 5. Step 4a: Replace all Val-forwarded reads FIRST so existing merge PHIs
  // already reference the canonical incoming values before Merge lookup.
  for (const auto &Item : ValReads) {
    CallInst *ReadCI = Item.first;
    Value *Repl = ResolveReplacement(Item.second.State.ValPtr);
    if (!Repl || Repl == ReadCI || Repl->getType() != ReadCI->getType())
      continue;
    if (auto *ReplI = dyn_cast<Instruction>(Repl)) {
      if (!SurvivingBlocks.contains(ReplI->getParent()) ||
          !DT.dominates(ReplI, ReadCI))
        continue;
    }
    ReadCI->replaceAllUsesWith(Repl);
    ReplacedWith[ReadCI] = Repl;
    ReadsToErase.push_back(ReadCI);
    Changed = true;
  }

  // 6. Step 4b: Transactionally materialize Merge PHIs with full rollback on
  // any failure and strict incoming-edge dominance verification.
  SmallVector<DenseMap<BasicBlock *, Value *>, 4> Materialized(NumSlots);
  SmallVector<PHINode *, 8> NewlyCreatedPhis;

  for (const auto &Item : MergeReads) {
    CallInst *ReadCI = Item.first;
    unsigned SlotIdx = Item.second.SlotIdx;
    Type *ExpectedTy = ReadCI->getType();

    DenseMap<BasicBlock *, Value *> Pending;
    SmallVector<BasicBlock *, 8> PendingOrder;
    SmallVector<PHINode *, 8> PendingPhis;

    std::function<Value *(const StaticSlotState &, BasicBlock *, BasicBlock *)>
        materializeTxn = [&](const StaticSlotState &S, BasicBlock *EdgePred,
                             BasicBlock *EdgeSucc) -> Value * {
      if (S.Kind == StaticSlotState::Val) {
        Value *V = ResolveReplacement(S.ValPtr);
        if (!V || V->getType() != ExpectedTy)
          return nullptr;
        if (auto *VI = dyn_cast<Instruction>(V)) {
          if (!SurvivingBlocks.contains(VI->getParent()))
            return nullptr;
          if (EdgePred && !dominatesPhiEdge(VI, EdgePred, EdgeSucc, DT))
            return nullptr;
        }
        return V;
      }
      if (S.Kind != StaticSlotState::Merge)
        return nullptr;
      BasicBlock *MBB = S.MergeBB;
      if (!MBB || !SurvivingBlocks.contains(MBB))
        return nullptr;
      if (EdgePred && !DT.dominates(MBB, EdgePred))
        return nullptr;
      if (auto It = Materialized[SlotIdx].find(MBB);
          It != Materialized[SlotIdx].end())
        return It->second;
      if (auto It = Pending.find(MBB); It != Pending.end())
        return It->second;

      SmallVector<BasicBlock *, 4> Preds(predecessors(MBB));
      if (Preds.empty())
        return nullptr;

      PHINode *NewPhi = PHINode::Create(ExpectedTy, Preds.size(),
                                        "cj.static.phi", MBB->begin());
      Pending[MBB] = NewPhi;
      PendingOrder.push_back(MBB);
      PendingPhis.push_back(NewPhi);

      for (BasicBlock *Pred : Preds) {
        auto EIt = OutEdgeStates.find({Pred, MBB});
        if (EIt == OutEdgeStates.end())
          return nullptr;
        Value *InV = materializeTxn(EIt->second[SlotIdx], Pred, MBB);
        if (!InV)
          return nullptr;
        NewPhi->addIncoming(InV, Pred);
      }
      return NewPhi;
    };

    auto RollbackTxn = [&]() {
      for (PHINode *PN : PendingPhis)
        PN->replaceAllUsesWith(PoisonValue::get(ExpectedTy));
      for (PHINode *PN : PendingPhis)
        PN->eraseFromParent();
    };

    Value *Mat = materializeTxn(Item.second.State, nullptr, nullptr);
    bool Valid = Mat && Mat != ReadCI && Mat->getType() == ExpectedTy;
    if (Valid) {
      if (auto *MatI = dyn_cast<Instruction>(Mat)) {
        if (!SurvivingBlocks.contains(MatI->getParent()) ||
            !DT.dominates(MatI, ReadCI))
          Valid = false;
      }
    }
    if (!Valid) {
      RollbackTxn();
      continue;
    }

    // Simplify trivial PHIs and reuse identical existing PHIs within this
    // committed transaction.
    DenseMap<Value *, Value *> TxnRemap;
    auto ResolveTxn = [&](Value *V) -> Value * {
      SmallPtrSet<Value *, 8> Seen;
      while (V) {
        auto It = TxnRemap.find(V);
        if (It == TxnRemap.end() || !Seen.insert(V).second)
          break;
        V = It->second;
      }
      return V;
    };

    SmallPtrSet<PHINode *, 8> ErasedPending;
    for (PHINode *PN : reverse(PendingPhis)) {
      if (Value *Unique = PN->hasConstantValue()) {
        PN->replaceAllUsesWith(Unique);
        TxnRemap[PN] = Unique;
        ErasedPending.insert(PN);
        PN->eraseFromParent();
        continue;
      }
      BasicBlock *MBB = PN->getParent();
      for (PHINode &Existing : MBB->phis()) {
        if (&Existing == PN || Existing.getType() != ExpectedTy ||
            Existing.getNumIncomingValues() != PN->getNumIncomingValues())
          continue;
        bool Same = true;
        for (unsigned I = 0, E = PN->getNumIncomingValues(); I < E; ++I) {
          BasicBlock *P = PN->getIncomingBlock(I);
          if (Existing.getIncomingValueForBlock(P) != PN->getIncomingValue(I)) {
            Same = false;
            break;
          }
        }
        if (Same) {
          PN->replaceAllUsesWith(&Existing);
          TxnRemap[PN] = &Existing;
          ErasedPending.insert(PN);
          PN->eraseFromParent();
          break;
        }
      }
    }

    Mat = ResolveTxn(Mat);
    for (BasicBlock *MBB : PendingOrder)
      Materialized[SlotIdx][MBB] = ResolveTxn(Pending[MBB]);
    for (PHINode *PN : PendingPhis)
      if (!ErasedPending.contains(PN))
        NewlyCreatedPhis.push_back(PN);

    ReadCI->replaceAllUsesWith(Mat);
    ReplacedWith[ReadCI] = Mat;
    ReadsToErase.push_back(ReadCI);
    Changed = true;
  }

  // 7. Step 4c: Now that all Val and Merge rewrites are complete, erase all
  // replaced reads and any unused newly created PHIs.
  for (CallInst *ReadCI : ReadsToErase) {
    assert(ReadCI->use_empty() && "Replaced static read still has uses");
    ReadCI->eraseFromParent();
  }
  for (PHINode *PN : reverse(NewlyCreatedPhis)) {
    if (PN->getParent() && PN->use_empty())
      PN->eraseFromParent();
  }

  // Simplify trivial PHIs left over after dead-branch pruning.
  if (CFGChanged) {
    for (BasicBlock &BB : F) {
      for (PHINode &PN : llvm::make_early_inc_range(BB.phis())) {
        if (Value *Unique = PN.hasConstantValue()) {
          PN.replaceAllUsesWith(Unique);
          PN.eraseFromParent();
          Changed = true;
        }
      }
    }
  }

  return Changed;
}

// Heap read-barrier CSE for llvm.cj.gcread.ref.
//
// A gcread.ref R is replaced by an earlier gcread.ref D of the same
// (BaseObj, FieldPtr) pair only when D dominates R and *every* CFG path from D
// to R is free of:
//   1. anything that may reach a GC safepoint. Under ZGC-style colored
//      pointers, relocation and the good-color flip only happen at safepoints,
//      so a reference loaded through the barrier stays valid until the next
//      one. Every non-intrinsic call is a potential safepoint after
//      PlaceSafepoints (polls, allocations, runtime and user calls);
//   2. anything that may write the field slot: stores, gcwrite/memory
//      intrinsics, atomics, fences, and ordered or volatile loads.
// The check is fail-closed. Only reads of other slots, debug/lifetime/assume
// markers, non-writing generic LLVM intrinsics, and plain stores or
// gcwrite.ref to a provably disjoint constant offset from the same base are
// allowed in between.
// A read that is redundant with a read before a loop is also removed when the
// loop body is free of the above, which covers loop-invariant field reads
// without speculatively hoisting anything.
//
// The same walk also forwards stores: a gcwrite.ref(V, BaseObj, FieldPtr) that
// dominates a gcread.ref(BaseObj, FieldPtr) with every path between them free
// of the above makes the read return V. V is a reference the mutator already
// holds, i.e. it went through a load barrier, came from an allocation, or is
// null, so it is valid for the current GC phase; with no safepoint in between
// the phase cannot advance, and with no potential write in between the slot
// still holds V from this thread's point of view (a racing unordered write by
// another thread may be ignored, exactly as for plain LLVM store forwarding).
// Only gcwrite.ref with explicit Strong strength is used as a source: an
// Unknown-strength store resolves the referent strength at runtime and
// NoKeepAlive is weak, so a later strong read need not observe V.

// Fail-closed proof that [PtrA, PtrA + SizeA) and [PtrB, PtrB + SizeB) never
// overlap: both must reduce to the same SSA base with constant offsets.
static bool isProvablyDisjointHeapSlot(const Value *PtrA, uint64_t SizeA,
                                       const Value *PtrB, uint64_t SizeB,
                                       const DataLayout &DL) {
  if (!PtrA->getType()->isPointerTy() || !PtrB->getType()->isPointerTy())
    return false;
  APInt OffA(DL.getIndexTypeSizeInBits(PtrA->getType()), 0);
  APInt OffB(DL.getIndexTypeSizeInBits(PtrB->getType()), 0);
  const Value *BaseA = PtrA->stripAndAccumulateConstantOffsets(
      DL, OffA, /*AllowNonInbounds=*/true);
  const Value *BaseB = PtrB->stripAndAccumulateConstantOffsets(
      DL, OffB, /*AllowNonInbounds=*/true);
  if (BaseA != BaseB || OffA.getBitWidth() != OffB.getBitWidth() ||
      !OffA.isSignedIntN(64) || !OffB.isSignedIntN(64))
    return false;
  return rangesDisjoint(OffA.getSExtValue(), SizeA, OffB.getSExtValue(), SizeB);
}

// Fail-closed check mirroring CJBarrierLowering::hasProvenNonHeapDestination:
// any single native/stack/global/null/undef/inttoptr origin invalidates a
// managed-heap slot proof.
static bool hasNonHeapSlotOrigin(const Value *Slot) {
  SmallVector<const Value *, 8> Worklist{Slot};
  SmallPtrSet<const Value *, 16> Seen;
  while (!Worklist.empty()) {
    const Value *V = Worklist.pop_back_val();
    if (!Seen.insert(V).second)
      continue;
    if (Seen.size() > 64)
      return true;
    if (!V->getType()->isPointerTy() ||
        V->getType()->getPointerAddressSpace() != 1 || isa<AllocaInst>(V) ||
        isa<GlobalValue>(V) || isa<ConstantPointerNull>(V) ||
        isa<UndefValue>(V))
      return true;
    if (const auto *Phi = dyn_cast<PHINode>(V)) {
      for (const Value *Inc : Phi->incoming_values())
        Worklist.push_back(Inc);
    } else if (const auto *Sel = dyn_cast<SelectInst>(V)) {
      Worklist.push_back(Sel->getTrueValue());
      Worklist.push_back(Sel->getFalseValue());
    } else if (const auto *GEP = dyn_cast<GEPOperator>(V)) {
      Worklist.push_back(GEP->getPointerOperand());
    } else if (const auto *II = dyn_cast<IntrinsicInst>(V)) {
      if (II->getIntrinsicID() == Intrinsic::ptrmask)
        Worklist.push_back(II->getArgOperand(0));
    } else if (const auto *Op = dyn_cast<Operator>(V)) {
      switch (Op->getOpcode()) {
      case Instruction::Select:
        Worklist.push_back(Op->getOperand(1));
        Worklist.push_back(Op->getOperand(2));
        break;
      case Instruction::IntToPtr:
        return true;
      case Instruction::BitCast:
      case Instruction::AddrSpaceCast:
      case Instruction::Freeze:
        Worklist.push_back(Op->getOperand(0));
        break;
      default:
        break;
      }
    }
  }
  return false;
}

static std::pair<Value *, Value *> getManagedFieldAccess(Instruction &I) {
  using namespace cangjie;
  if (isManagedAS1RefAccess(I))
    return {getLoadStorePointerOperand(&I), nullptr};
  if (auto *II = dyn_cast<IntrinsicInst>(&I)) {
    switch (II->getIntrinsicID()) {
    case Intrinsic::cj_gcread_ref:
    case Intrinsic::cj_gcread_weakref:
      return {II->getArgOperand(GCReadRef::FieldPtr),
              II->getArgOperand(GCReadRef::BaseObj)};
    case Intrinsic::cj_gcwrite_ref:
      return {II->getArgOperand(GCWriteRef::FieldPtr),
              II->getArgOperand(GCWriteRef::BaseObj)};
    default:
      break;
    }
  }
  return {nullptr, nullptr};
}

// Post-PEA whole-module managed-heap provenance propagation.
//
// CJPartialEscapeAnalysis has already run before CJBarrierOpt, so any object
// promoted to the stack is already an AllocaInst + addrspacecast. Only
// allocations ground the proof. Even a proven heap slot can contain a
// reference to native storage, e.g. a string literal's backing data.
//
// For call-site-closed local functions (internal/private, non-vararg, every
// use is a direct CallBase callee with matching arity) and exact-definition
// return values, compute a fail-closed greatest fixed point followed by
// concrete-leaf grounding, then attach `!cj.heap.slot !{}` to proven
// managed-heap accesses so LLVM CJBarrierLowering elides emitReservedHeapSlot.
static bool propagateManagedHeapSlotMetadata(Module &M) {
  const DataLayout &DL = M.getDataLayout();
  DenseMap<const Function *, SmallVector<const CallBase *, 4>> DirectCalls;
  SmallPtrSet<const Argument *, 32> ProvenParams;
  SmallPtrSet<const Function *, 32> ProvenReturns;
  SmallVector<const Argument *, 32> CandidateParams;
  SmallVector<const Function *, 32> CandidateReturns;

  auto isRecordMutThisParam = [](const Function &F, unsigned ArgNo) {
    if (!F.hasFnAttribute("record_mut") &&
        !F.hasFnAttribute("thisParamHasBP") &&
        !F.hasFnAttribute("hasWithTIWrapper"))
      return false;
    unsigned ThisIdx = (F.arg_size() > 0 && F.hasParamAttribute(0, Attribute::StructRet))
                           ? 1u
                           : 0u;
    return ArgNo == ThisIdx;
  };

  for (const Function &F : M) {
    if (F.isDeclaration() || F.empty() || !F.hasCangjieGC())
      continue;

    if (F.hasExactDefinition() && F.getReturnType()->isPointerTy() &&
        F.getReturnType()->getPointerAddressSpace() == 1) {
      bool HasRet = false;
      for (const BasicBlock &BB : F)
        if (isa<ReturnInst>(BB.getTerminator())) {
          HasRet = true;
          break;
        }
      if (HasRet) {
        ProvenReturns.insert(&F);
        CandidateReturns.push_back(&F);
      }
    }

    if (!F.hasLocalLinkage() || F.isVarArg() || F.use_empty())
      continue;
    SmallVector<const CallBase *, 4> Calls;
    bool ClosedWorld = true;
    for (const Use &U : F.uses()) {
      const auto *CB = dyn_cast<CallBase>(U.getUser());
      if (!CB || !CB->isCallee(&U) || CB->getCalledFunction() != &F ||
          CB->arg_size() != F.arg_size()) {
        ClosedWorld = false;
        break;
      }
      Calls.push_back(CB);
    }
    if (!ClosedWorld || Calls.empty())
      continue;

    DirectCalls[&F] = std::move(Calls);
    for (const Argument &Arg : F.args()) {
      if (!Arg.getType()->isPointerTy() ||
          Arg.getType()->getPointerAddressSpace() != 1)
        continue;
      if (isRecordMutThisParam(F, Arg.getArgNo()))
        continue;
      ProvenParams.insert(&Arg);
      CandidateParams.push_back(&Arg);
    }
  }

  DenseMap<const Function *, std::unique_ptr<DominatorTree>> FuncDTs;
  auto getDT = [&](const Function *F) -> const DominatorTree & {
    auto &Entry = FuncDTs[F];
    if (!Entry)
      Entry = std::make_unique<DominatorTree>(*const_cast<Function *>(F));
    return *Entry;
  };

  // Resolve an AS0 stack load `load ptr addrspace(1), ptr %slot` inside an
  // unescaped AllocaInst (such as a local `Array<T>` struct holding `rawptr`
  // at offset 0) to its sole dominating stored value, if all other writes to
  // that AllocaInst are provably disjoint or entry-block zero-inits.
  auto resolveUnescapedAllocaHeapStore =
      [&](const LoadInst *LI) -> const Value * {
    if (!LI->isUnordered() || !LI->getType()->isPointerTy() ||
        LI->getType()->getPointerAddressSpace() != 1)
      return nullptr;
    const Value *Ptr = LI->getPointerOperand();
    if (!Ptr->getType()->isPointerTy() ||
        Ptr->getType()->getPointerAddressSpace() != 0)
      return nullptr;
    APInt LoadOffAP(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
    const Value *Base = Ptr->stripAndAccumulateConstantOffsets(
        DL, LoadOffAP, /*AllowNonInbounds=*/false);
    const auto *AI = dyn_cast<AllocaInst>(Base);
    if (!AI || !LoadOffAP.isSignedIntN(64) || LoadOffAP.isNegative())
      return nullptr;
    const int64_t LoadOff = LoadOffAP.getSExtValue();
    const uint64_t RefSize = DL.getTypeStoreSize(LI->getType()).getFixedValue();
    const Function *F = LI->getFunction();
    const BasicBlock *EntryBB = &F->getEntryBlock();

    SmallVector<std::pair<const Value *, int64_t>, 8> Work{{AI, 0}};
    SmallPtrSet<const Value *, 16> Visited;
    const StoreInst *SoleStore = nullptr;
    SmallVector<const MemSetInst *, 2> ZeroInits;
    while (!Work.empty()) {
      auto [Cur, CurOff] = Work.pop_back_val();
      if (!Visited.insert(Cur).second)
        continue;
      if (Visited.size() > 64)
        return nullptr;
      for (const Use &U : Cur->uses()) {
        const User *Usr = U.getUser();
        if (const auto *GEP = dyn_cast<GEPOperator>(Usr)) {
          APInt Step(DL.getIndexTypeSizeInBits(GEP->getType()), 0);
          if (!GEP->accumulateConstantOffset(DL, Step) ||
              !Step.isSignedIntN(64))
            return nullptr;
          int64_t NextOff = CurOff + Step.getSExtValue();
          if (NextOff < 0)
            return nullptr;
          Work.push_back({GEP, NextOff});
          continue;
        }
        if (const auto *BC = dyn_cast<BitCastOperator>(Usr)) {
          Work.push_back({BC, CurOff});
          continue;
        }
        if (isa<LoadInst>(Usr))
          continue;
        if (const auto *SI = dyn_cast<StoreInst>(Usr)) {
          if (SI->getPointerOperand() != Cur || !SI->isUnordered())
            return nullptr;
          uint64_t StoreSize =
              DL.getTypeStoreSize(SI->getValueOperand()->getType())
                  .getFixedValue();
          if (rangesDisjoint(CurOff, StoreSize, LoadOff, RefSize))
            continue;
          if (CurOff != LoadOff || StoreSize != RefSize ||
              !SI->getValueOperand()->getType()->isPointerTy() ||
              SI->getValueOperand()->getType()->getPointerAddressSpace() != 1)
            return nullptr;
          if (SoleStore && SoleStore != SI)
            return nullptr;
          SoleStore = SI;
          continue;
        }
        if (const auto *MSI = dyn_cast<MemSetInst>(Usr)) {
          if (MSI->getRawDest() != Cur || MSI->isVolatile())
            return nullptr;
          const auto *FillC = dyn_cast<ConstantInt>(MSI->getValue());
          if (!FillC || !FillC->isZero() || MSI->getParent() != EntryBB)
            return nullptr;
          ZeroInits.push_back(MSI);
          continue;
        }
        if (const auto *II = dyn_cast<IntrinsicInst>(Usr)) {
          switch (II->getIntrinsicID()) {
          case Intrinsic::lifetime_start:
          case Intrinsic::lifetime_end:
          case Intrinsic::dbg_declare:
          case Intrinsic::dbg_value:
          case Intrinsic::dbg_label:
            continue;
          default:
            return nullptr;
          }
        }
        return nullptr;
      }
    }
    if (!SoleStore)
      return nullptr;
    const DominatorTree &DT = getDT(F);
    if (!DT.dominates(SoleStore, LI))
      return nullptr;
    for (const MemSetInst *MSI : ZeroInits) {
      if (MSI->getParent() == SoleStore->getParent()) {
        if (!MSI->comesBefore(SoleStore))
          return nullptr;
      } else if (!DT.dominates(MSI, SoleStore)) {
        return nullptr;
      }
    }
    return SoleStore->getValueOperand();
  };

  // Evaluate whether Root is provably a managed-heap pointer under the current
  // ProvenParams / ProvenReturns assumptions. Records whether at least one
  // concrete (non-cyclic) heap leaf was witnessed, plus any assumed params or
  // returns referenced.
  auto checkHeapPtr =
      [&](const Value *Root,
          const SmallPtrSetImpl<const Argument *> &AllowedParams,
          const SmallPtrSetImpl<const Function *> &AllowedReturns,
          bool &SawConcreteLeaf,
          SmallVectorImpl<const Argument *> *UsedParams = nullptr,
          SmallVectorImpl<const Function *> *UsedReturns = nullptr) -> bool {
    SawConcreteLeaf = false;
    SmallVector<const Value *, 16> Worklist{Root};
    SmallPtrSet<const Value *, 32> Seen;
    while (!Worklist.empty()) {
      const Value *V = Worklist.pop_back_val();
      if (!V || !V->getType()->isPointerTy() ||
          V->getType()->getPointerAddressSpace() != 1)
        return false;
      if (!Seen.insert(V).second)
        continue;
      if (Seen.size() > 64)
        return false;

      if (isa<AllocaInst>(V) || isa<GlobalValue>(V) ||
          isa<ConstantPointerNull>(V) || isa<UndefValue>(V) ||
          isa<IntToPtrInst>(V) || isa<AddrSpaceCastInst>(V))
        return false;

      if (const auto *Arg = dyn_cast<Argument>(V)) {
        if (!AllowedParams.contains(Arg))
          return false;
        if (UsedParams)
          UsedParams->push_back(Arg);
        continue;
      }

      if (const auto *CB = dyn_cast<CallBase>(V)) {
        if (isFreshZgcHeapAllocCall(CB).has_value()) {
          SawConcreteLeaf = true;
          continue;
        }
        if (isa<IntrinsicInst>(CB))
          return false;
        const Function *Callee = CB->getCalledFunction();
        if (Callee && AllowedReturns.contains(Callee)) {
          if (UsedReturns)
            UsedReturns->push_back(Callee);
          continue;
        }
        return false;
      }

      if (const auto *LI = dyn_cast<LoadInst>(V)) {
        if (LI->getMetadata(LLVMContext::MD_untrusted_ref))
          return false;
        if (const Value *StoredVal = resolveUnescapedAllocaHeapStore(LI)) {
          Worklist.push_back(StoredVal);
          continue;
        }
        return false;
      }

      if (const auto *GEP = dyn_cast<GEPOperator>(V)) {
        // An arbitrary byte offset can leave the reservation. Freeze
        // cannot be followed either: it can turn poison into any address.
        if (!GEP->isInBounds() && !GEP->hasAllZeroIndices())
          return false;
        Worklist.push_back(GEP->getPointerOperand());
        continue;
      }

      if (const auto *Phi = dyn_cast<PHINode>(V)) {
        if (Phi->getNumIncomingValues() == 0)
          return false;
        for (const Value *Inc : Phi->incoming_values())
          Worklist.push_back(Inc);
        continue;
      }

      if (const auto *Sel = dyn_cast<SelectInst>(V)) {
        Worklist.push_back(Sel->getTrueValue());
        Worklist.push_back(Sel->getFalseValue());
        continue;
      }

      if (const auto *Op = dyn_cast<Operator>(V)) {
        if (Op->getOpcode() == Instruction::BitCast) {
          Worklist.push_back(Op->getOperand(0));
          continue;
        }
      }

      return false;
    }
    return true;
  };

  // Phase 1: Monotone greatest fixed point elimination.
  bool Converged = false;
  while (!Converged) {
    Converged = true;
    for (const Argument *Arg : CandidateParams) {
      if (!ProvenParams.contains(Arg))
        continue;
      const Function *F = Arg->getParent();
      unsigned ArgNo = Arg->getArgNo();
      bool AllOk = true;
      for (const CallBase *CB : DirectCalls[F]) {
        bool Concrete = false;
        if (!checkHeapPtr(CB->getArgOperand(ArgNo), ProvenParams, ProvenReturns,
                          Concrete)) {
          AllOk = false;
          break;
        }
      }
      if (!AllOk) {
        ProvenParams.erase(Arg);
        Converged = false;
      }
    }
    for (const Function *F : CandidateReturns) {
      if (!ProvenReturns.contains(F))
        continue;
      bool AllOk = true;
      for (const BasicBlock &BB : *F) {
        if (const auto *RI = dyn_cast<ReturnInst>(BB.getTerminator())) {
          bool Concrete = false;
          if (!checkHeapPtr(RI->getReturnValue(), ProvenParams, ProvenReturns,
                            Concrete)) {
            AllOk = false;
            break;
          }
        }
      }
      if (!AllOk) {
        ProvenReturns.erase(F);
        Converged = false;
      }
    }
  }

  // Phase 2: Concrete-leaf grounding (LFP) to prune vacuous dead cycles.
  SmallPtrSet<const Argument *, 32> GroundedParams;
  SmallPtrSet<const Function *, 32> GroundedReturns;
  bool GroundChanged = true;
  while (GroundChanged) {
    GroundChanged = false;
    for (const Argument *Arg : CandidateParams) {
      if (!ProvenParams.contains(Arg) || GroundedParams.contains(Arg))
        continue;
      const Function *F = Arg->getParent();
      unsigned ArgNo = Arg->getArgNo();
      for (const CallBase *CB : DirectCalls[F]) {
        bool Concrete = false;
        SmallVector<const Argument *, 4> UsedP;
        SmallVector<const Function *, 4> UsedR;
        if (checkHeapPtr(CB->getArgOperand(ArgNo), ProvenParams, ProvenReturns,
                         Concrete, &UsedP, &UsedR)) {
          bool GroundedHere = Concrete ||
                              llvm::any_of(UsedP, [&](const Argument *P) {
                                return GroundedParams.contains(P);
                              }) ||
                              llvm::any_of(UsedR, [&](const Function *R) {
                                return GroundedReturns.contains(R);
                              });
          if (GroundedHere) {
            GroundedParams.insert(Arg);
            GroundChanged = true;
            break;
          }
        }
      }
    }
    for (const Function *F : CandidateReturns) {
      if (!ProvenReturns.contains(F) || GroundedReturns.contains(F))
        continue;
      for (const BasicBlock &BB : *F) {
        if (const auto *RI = dyn_cast<ReturnInst>(BB.getTerminator())) {
          bool Concrete = false;
          SmallVector<const Argument *, 4> UsedP;
          SmallVector<const Function *, 4> UsedR;
          if (checkHeapPtr(RI->getReturnValue(), ProvenParams, ProvenReturns,
                           Concrete, &UsedP, &UsedR)) {
            bool GroundedHere = Concrete ||
                                llvm::any_of(UsedP, [&](const Argument *P) {
                                  return GroundedParams.contains(P);
                                }) ||
                                llvm::any_of(UsedR, [&](const Function *R) {
                                  return GroundedReturns.contains(R);
                                });
            if (GroundedHere) {
              GroundedReturns.insert(F);
              GroundChanged = true;
              break;
            }
          }
        }
      }
    }
  }

  // Phase 3: Attach `!cj.heap.slot !{}` to proven managed-heap accesses.
  bool Changed = false;
  MDNode *EmptyMD = MDNode::get(M.getContext(), {});
  auto isGroundedHeapPtr = [&](const Value *V) -> bool {
    bool Concrete = false;
    SmallVector<const Argument *, 4> UsedP;
    SmallVector<const Function *, 4> UsedR;
    if (!checkHeapPtr(V, GroundedParams, GroundedReturns, Concrete, &UsedP,
                      &UsedR))
      return false;
    return Concrete || !UsedP.empty() || !UsedR.empty();
  };

  for (Function &F : M) {
    if (F.isDeclaration() || F.empty() || !F.hasCangjieGC())
      continue;
    for (Instruction &I : instructions(F)) {
      auto [Slot, Owner] = getManagedFieldAccess(I);
      if (isa<GetElementPtrInst, BitCastInst>(I) && I.getMetadata("cj.heap.slot"))
        Slot = &I;
      if (!Slot)
        continue;
      // Revalidate frontend annotations too: inlining and PEA may have
      // exposed a non-heap base since the annotation was emitted.
      bool Tagged = I.getMetadata("cj.heap.slot") != nullptr;
      if (!Tagged && !EnableHeapParamProvenance)
        continue;
      bool Proven =
          isGroundedHeapPtr(Slot) && (!Owner || isGroundedHeapPtr(Owner));
      if (Proven != Tagged) {
        I.setMetadata("cj.heap.slot", Proven ? EmptyMD : nullptr);
        Changed = true;
      }
    }
  }
  return Changed;
}

static bool isNonMutatingHeapLeafRuntimeQuery(const CallBase *CB,
                                              const Value *FieldPtr) {
  const Function *Callee = CB->getCalledFunction();
  if (!Callee)
    return false;
  if (!CB->hasFnAttr("gc-leaf-function") ||
      Callee->hasFnAttribute("gc-safepoint"))
    return false;
  if (CB->doesNotAccessMemory() || CB->onlyReadsMemory())
    return true;
  StringRef Name = Callee->getName();
  if (Name == "CJ_MCC_GetMTable" || Name == "CJ_MCC_GetMethodOuterTI" ||
      Name == "CJ_MCC_IsSubType" || Name == "CJ_MCC_IsTupleTypeOf" ||
      Name == "CJ_MCC_IsInstanceOf" || Name == "CJ_MCC_GetObjClass" ||
      Name == "CJ_MCC_GetTypeForAny" ||
      Name == "CJ_MCC_GetOrCreateTypeInfo" ||
      Name == "CJ_MCC_GetCurrentCJThreadObject")
    return true;
  if (Name == "CJ_MCC_GetMTableAndOuterTI" && CB->arg_size() >= 4) {
    // Arg 3 is the AS0 `i8** outerTI` out-parameter. It cannot alias an AS1
    // managed heap slot when it points to an AS0 AllocaInst distinct from
    // FieldPtr's underlying object.
    const Value *OutArg = CB->getArgOperand(3);
    const Value *OutBase = getUnderlyingObject(OutArg);
    const Value *FieldBase = getUnderlyingObject(FieldPtr);
    if (isa<AllocaInst>(OutBase) && OutBase != FieldBase &&
        OutArg->getType()->isPointerTy() &&
        OutArg->getType()->getPointerAddressSpace() == 0)
      return true;
  }
  return false;
}

// Returns false only if I provably neither reaches a GC safepoint nor writes
// the RefSize bytes at FieldPtr.
static bool mayKillHeapRefRead(const Instruction &I, const Value *FieldPtr,
                               uint64_t RefSize, const DataLayout &DL,
                               bool FieldIsProvenHeap) {
  if (isa<FenceInst>(I) || isa<AtomicRMWInst>(I) || isa<AtomicCmpXchgInst>(I))
    return true;
  if (const auto *LI = dyn_cast<LoadInst>(&I))
    return !LI->isUnordered();
  if (const auto *SI = dyn_cast<StoreInst>(&I)) {
    if (!SI->isUnordered())
      return true;
    uint64_t StoreSize =
        DL.getTypeStoreSize(SI->getValueOperand()->getType()).getFixedValue();
    if (isProvablyDisjointHeapSlot(SI->getPointerOperand(), StoreSize,
                                   FieldPtr, RefSize, DL))
      return false;
    // A store to an AS0 stack AllocaInst or GlobalVariable cannot overwrite a
    // proven managed-heap slot (nor a distinct AllocaInst).
    const Value *StoreBase = getUnderlyingObject(SI->getPointerOperand());
    const Value *FieldBase = getUnderlyingObject(FieldPtr);
    if (isa<AllocaInst>(StoreBase) || isa<GlobalVariable>(StoreBase)) {
      if (FieldIsProvenHeap && StoreBase != FieldBase)
        return false;
      if (isa<AllocaInst>(StoreBase) && isa<AllocaInst>(FieldBase) &&
          StoreBase != FieldBase)
        return false;
    }
    return true;
  }
  const auto *CB = dyn_cast<CallBase>(&I);
  if (!CB)
    return I.mayWriteToMemory();
  if (CB->isInlineAsm())
    return true;
  const auto *II = dyn_cast<IntrinsicInst>(CB);
  if (!II)
    return !isNonMutatingHeapLeafRuntimeQuery(CB, FieldPtr);
  switch (II->getIntrinsicID()) {
  case Intrinsic::cj_gcread_ref:
  case Intrinsic::cj_gcread_static_ref:
  case Intrinsic::dbg_declare:
  case Intrinsic::dbg_value:
  case Intrinsic::dbg_label:
  case Intrinsic::lifetime_start:
  case Intrinsic::lifetime_end:
  case Intrinsic::assume:
  case Intrinsic::expect:
  case Intrinsic::expect_with_probability:
    return false;
  case Intrinsic::cj_gcwrite_ref:
    // Value, BaseObj, FieldPtr.
    return !isProvablyDisjointHeapSlot(CB->getArgOperand(2), RefSize, FieldPtr,
                                       RefSize, DL);
  default:
    break;
  }
  // Other Cangjie intrinsics may be lowered to runtime calls; keep them as
  // barriers to the optimization.
  if (II->getCalledFunction()->getName().starts_with("llvm.cj."))
    return true;
  return !(CB->doesNotAccessMemory() || CB->onlyReadsMemory());
}

// Checks every path from Dom (which must dominate Use) to Use, walking
// backwards from Use until the block of Dom is reached.
static bool isHeapRefReadAvailable(Instruction *Dom, Instruction *Use,
                                   const Value *FieldPtr, const DataLayout &DL) {
  uint64_t RefSize = DL.getTypeStoreSize(Use->getType()).getFixedValue();
  bool FieldIsProvenHeap =
      (Use->getMetadata("cj.heap.slot") != nullptr ||
       Dom->getMetadata("cj.heap.slot") != nullptr) &&
      !hasNonHeapSlotOrigin(FieldPtr);
  auto RangeIsClean = [&](BasicBlock::iterator It, BasicBlock::iterator End) {
    for (; It != End; ++It)
      if (mayKillHeapRefRead(*It, FieldPtr, RefSize, DL, FieldIsProvenHeap))
        return false;
    return true;
  };

  BasicBlock *DomBB = Dom->getParent();
  BasicBlock *UseBB = Use->getParent();
  // Dom dominates Use within one block, so Dom precedes Use and any path that
  // leaves the block re-executes Dom before reaching Use.
  if (DomBB == UseBB)
    return RangeIsClean(std::next(Dom->getIterator()), Use->getIterator());

  if (!RangeIsClean(UseBB->begin(), Use->getIterator()))
    return false;
  SmallVector<BasicBlock *, 16> Worklist(predecessors(UseBB));
  SmallPtrSet<BasicBlock *, 16> Visited;
  while (!Worklist.empty()) {
    BasicBlock *BB = Worklist.pop_back_val();
    if (!Visited.insert(BB).second)
      continue;
    if (Visited.size() > HeapRefReadCSEBlockBudget)
      return false;
    if (BB == DomBB) {
      if (!RangeIsClean(std::next(Dom->getIterator()), DomBB->end()))
        return false;
      continue;
    }
    if (!RangeIsClean(BB->begin(), BB->end()))
      return false;
    Worklist.append(pred_begin(BB), pred_end(BB));
  }
  return true;
}

// Returns true if W is a gcwrite.ref whose stored value may be forwarded to a
// later gcread.ref or managed AS1 load of the same slot. Only explicitly Strong
// writes qualify: Unknown strength (no operand or i32 0) is resolved by the
// runtime and may take the weak-referent path, and NoKeepAlive is weak.
static bool isForwardableHeapRefWrite(const Instruction *W) {
  using cangjie::GCWriteRef;
  if (const auto *CI = dyn_cast<CallInst>(W)) {
    if (CI->getIntrinsicID() != Intrinsic::cj_gcwrite_ref ||
        CI->arg_size() != 4)
      return false;
    const auto *S =
        dyn_cast<ConstantInt>(CI->getArgOperand(GCWriteRef::Strength));
    return S && S->getZExtValue() == GCWriteRef::Strong;
  }
  if (const auto *SI = dyn_cast<StoreInst>(W)) {
    return isManagedAS1RefStore(*SI) && SI->isUnordered() &&
           SI->getCJStoreStrength() == GCWriteRef::Strong &&
           !isa<GlobalVariable>(
               SI->getPointerOperand()->stripInBoundsOffsets());
  }
  return false;
}

static bool isCseableHeapRefRead(const Instruction *R) {
  if (const auto *CI = dyn_cast<CallInst>(R))
    return CI->getIntrinsicID() == Intrinsic::cj_gcread_ref &&
           CI->arg_size() == 2;
  if (const auto *LI = dyn_cast<LoadInst>(R))
    return isManagedAS1RefLoad(*LI) && LI->isUnordered() &&
           !isa<GlobalVariable>(
               LI->getPointerOperand()->stripInBoundsOffsets());
  return false;
}

static Value *getHeapRefSlotPtr(Instruction *I) {
  using cangjie::GCReadRef;
  using cangjie::GCWriteRef;
  if (auto *CI = dyn_cast<CallInst>(I)) {
    if (CI->getIntrinsicID() == Intrinsic::cj_gcwrite_ref)
      return CI->getArgOperand(GCWriteRef::FieldPtr);
    return CI->getArgOperand(GCReadRef::FieldPtr);
  }
  if (auto *LI = dyn_cast<LoadInst>(I))
    return LI->getPointerOperand();
  if (auto *SI = dyn_cast<StoreInst>(I))
    return SI->getPointerOperand();
  return nullptr;
}

static Value *getHeapRefStoredValue(Instruction *W) {
  using cangjie::GCWriteRef;
  if (auto *CI = dyn_cast<CallInst>(W))
    return CI->getArgOperand(GCWriteRef::Val);
  if (auto *SI = dyn_cast<StoreInst>(W))
    return SI->getValueOperand();
  return nullptr;
}

static bool optimizeHeapRefReads(Function &F) {
  using cangjie::GCReadRef;
  using cangjie::GCWriteRef;
  if (!EnableHeapRefReadCSE || F.isDeclaration() || F.empty())
    return false;

  bool HasRead = false;
  for (Instruction &I : instructions(F))
    if (isCseableHeapRefRead(&I)) {
      HasRead = true;
      break;
    }
  if (!HasRead)
    return false;

  const DataLayout &DL = F.getParent()->getDataLayout();
  DominatorTree DT(F);
  // Reads that are still live and forwardable writes, keyed by FieldPtr and
  // kept in RPO order. Keys are read at visit time so chains such as
  // gcread(gcread(o, f), g) are canonicalized once the inner read is removed.
  DenseMap<Value *, SmallVector<Instruction *, 4>> Avail;
  // Only the closest few dominating reads or writes are tried, bounding
  // compile time.
  constexpr unsigned MaxCandidates = 4;
  bool Changed = false;

  ReversePostOrderTraversal<Function *> RPOT(&F);
  for (BasicBlock *BB : RPOT) {
    for (Instruction &I : make_early_inc_range(*BB)) {
      if (EnableHeapRefStoreForward && isForwardableHeapRefWrite(&I)) {
        if (Value *Slot = getHeapRefSlotPtr(&I))
          Avail[Slot].push_back(&I);
        continue;
      }
      if (!isCseableHeapRefRead(&I))
        continue;
      Instruction *Read = &I;
      Value *FieldPtr = getHeapRefSlotPtr(Read);
      auto &Reads = Avail[FieldPtr];
      Value *Leader = nullptr;
      unsigned Tried = 0;
      const bool ReadUntrusted =
          Read->getMetadata(LLVMContext::MD_untrusted_ref) != nullptr;
      for (Instruction *Cand : llvm::reverse(Reads)) {
        if (Tried == MaxCandidates)
          break;
        bool IsWrite = isForwardableHeapRefWrite(Cand);
        // When both are intrinsic calls, keep BaseObj compatibility.
        if (auto *ReadCI = dyn_cast<CallInst>(Read)) {
          if (auto *CandCI = dyn_cast<CallInst>(Cand)) {
            Value *CandBase = IsWrite
                                  ? CandCI->getArgOperand(GCWriteRef::BaseObj)
                                  : CandCI->getArgOperand(GCReadRef::BaseObj);
            if (CandBase != ReadCI->getArgOperand(GCReadRef::BaseObj))
              continue;
            if (!IsWrite &&
                CandCI->getCalledFunction() != ReadCI->getCalledFunction())
              continue;
          }
        }
        if (!IsWrite &&
            (Cand->getMetadata(LLVMContext::MD_untrusted_ref) != nullptr) !=
                ReadUntrusted)
          continue;
        Value *Avl = IsWrite ? getHeapRefStoredValue(Cand) : Cand;
        if (!Avl || Avl->getType() != Read->getType() ||
            !DT.dominates(Cand, Read))
          continue;
        ++Tried;
        if (isHeapRefReadAvailable(Cand, Read, FieldPtr, DL)) {
          Leader = Avl;
          break;
        }
      }
      if (!Leader) {
        Reads.push_back(Read);
        continue;
      }
      Read->replaceAllUsesWith(Leader);
      Read->eraseFromParent();
      Changed = true;
    }
  }
  return Changed;
}

} // namespace

static bool optCJBarrierModule(Module &M,
                               function_ref<LoopInfo &(Function &)> GetLI) {
  bool Changed = false;

  for (Function &F : M) {
    if (F.isDeclaration()) {
      continue;
    }
    if (F.hasCangjieGC()) {
      auto &LI = GetLI(F);
      BarriersCheck BC(&F, &LI);
      Changed |= BC.run();
    }
  }

  Changed |= propagateManagedHeapSlotMetadata(M);

  for (Function &F : M) {
    if (F.isDeclaration()) {
      continue;
    }
    if (F.hasCangjieGC()) {
      Changed |= optimizeStaticRefReads(F);
      Changed |= optimizeHeapRefReads(F);
    }
  }
  return Changed;
}

PreservedAnalyses CJBarrierOpt::run(Module &M, ModuleAnalysisManager &AM) const {
  FunctionAnalysisManager &FAM =
      AM.getResult<FunctionAnalysisManagerModuleProxy>(M).getManager();
  auto GetLoopInfo = [&FAM](Function &F) -> LoopInfo & {
    return FAM.getResult<LoopAnalysis>(F);
  };
  if (optCJBarrierModule(M, GetLoopInfo)) {
    return PreservedAnalyses::none();
  }
  return PreservedAnalyses::all();
}

// The SDK's CJBarrierLowering independently follows read results (even
// through relocations) in hasHeapAllocationOrigin and analyzeSlotDomainLeaders,
// which can treat a reference loaded from a heap or static slot as guaranteed
// heap storage (or reuse the source slot's range decision). Even a proven heap
// or static slot can hold a reference to native storage (e.g. a string literal
// backing array).
//
// Shield every managed read result that feeds a downstream field access with
// @llvm.strip.invariant.group.p1 right after the read (post-statepoint,
// immediately before CodeGen):
//  - CJBarrierLowering stops at strip.invariant.group in
//    hasHeapAllocationOrigin, getSlotDomainKey, and stripRelocsAndCasts, so
//    dependent accesses always perform a runtime ZGC reservation check and
//    never inherit the source slot's heap proof or domain decision.
//  - Because strip.invariant.group is memory(none) (isSafeEpochIntrinsic) and
//    preserves same-object SSA identity, CJBarrierLowering still emits the
//    inline ZGC load/store fast paths, reuses one domain check across fields
//    of the same loaded object, hoists/versions loop range checks, shares
//    reservation bounds, and caches ThreadGCData / masks across the epoch,
//    while falling back to the runtime accessor on non-heap slots.
//  - CodeGenPrepare / SelectionDAG / FastISel / GlobalISel erase
//    strip.invariant.group to zero machine instructions on every architecture.
//  - Shielding the read producer (rather than a mixed PHI/Select consumer)
//    keeps GlobalValue / record_mut arms intact for classifyAS1SlotRoots and
//    buildReconstructedBaseObj.
static Value *getCheckedFieldSlot(Instruction &I) {
  if (Value *Slot = getManagedFieldAccess(I).first)
    return Slot;
  if (auto *II = dyn_cast<IntrinsicInst>(&I)) {
    switch (II->getIntrinsicID()) {
    case Intrinsic::cj_atomic_load:
      return II->getArgOperand(cangjie::AtomicLoad::Field);
    case Intrinsic::cj_atomic_store:
      return II->getArgOperand(cangjie::AtomicStore::Field);
    case Intrinsic::cj_atomic_swap:
      return II->getArgOperand(cangjie::AtomicSwap::Field);
    case Intrinsic::cj_atomic_compare_swap:
      return II->getArgOperand(cangjie::AtomicCompareSwap::Field);
    default:
      break;
    }
  }
  return nullptr;
}

static void collectCheckedReadProducers(
    Value *Slot, SmallSetVector<Instruction *, 16> &ReadsToShield) {
  SmallVector<Value *, 8> Worklist{Slot};
  SmallPtrSet<Value *, 16> Seen;
  while (!Worklist.empty()) {
    Value *V = Worklist.pop_back_val();
    if (!V || !Seen.insert(V).second)
      continue;
    if (auto *PN = dyn_cast<PHINode>(V)) {
      append_range(Worklist, PN->incoming_values());
    } else if (auto *Sel = dyn_cast<SelectInst>(V)) {
      Worklist.push_back(Sel->getTrueValue());
      Worklist.push_back(Sel->getFalseValue());
    } else if (auto *Reloc = dyn_cast<GCRelocateInst>(V)) {
      Worklist.push_back(Reloc->getDerivedPtr());
      if (Reloc->getBasePtr() != Reloc->getDerivedPtr())
        Worklist.push_back(Reloc->getBasePtr());
    } else if (auto *GEP = dyn_cast<GEPOperator>(V)) {
      Worklist.push_back(GEP->getPointerOperand());
    } else if (auto *LI = dyn_cast<LoadInst>(V)) {
      if (isManagedAS1RefLoad(*LI))
        ReadsToShield.insert(LI);
    } else if (auto *II = dyn_cast<IntrinsicInst>(V)) {
      auto ID = II->getIntrinsicID();
      if (ID == Intrinsic::cj_gcread_ref ||
          ID == Intrinsic::cj_gcread_weakref ||
          ID == Intrinsic::cj_gcread_static_ref) {
        ReadsToShield.insert(II);
      } else if (ID == Intrinsic::ptrmask) {
        Worklist.push_back(II->getArgOperand(0));
      }
    } else if (auto *Op = dyn_cast<Operator>(V)) {
      switch (Op->getOpcode()) {
      case Instruction::BitCast:
      case Instruction::AddrSpaceCast:
      case Instruction::Freeze:
        Worklist.push_back(Op->getOperand(0));
        break;
      case Instruction::Select:
        Worklist.push_back(Op->getOperand(1));
        Worklist.push_back(Op->getOperand(2));
        break;
      default:
        break;
      }
    }
  }
}

bool llvm::lowerCJCheckedFieldAccesses(Module &M) {
  const Triple &TT = M.getTargetTriple();
  if (!TT.isAArch64() && TT.getArch() != Triple::x86_64)
    return false;

  SmallSetVector<Instruction *, 16> ReadsToShield;
  for (Function &F : M) {
    if (F.isDeclaration() || !F.hasCangjieGC())
      continue;
    for (Instruction &I : instructions(F)) {
      if (Value *Slot = getCheckedFieldSlot(I))
        collectCheckedReadProducers(Slot, ReadsToShield);
    }
  }

  bool Changed = false;
  for (Instruction *R : ReadsToShield) {
    if (R->isTerminator() || !isGCPointerType(R->getType()))
      continue;
    if (R->hasOneUse()) {
      if (auto *II = dyn_cast<IntrinsicInst>(*R->user_begin());
          II && II->getIntrinsicID() == Intrinsic::strip_invariant_group)
        continue;
    }
    IRBuilder<> B(R->getParent(), std::next(R->getIterator()));
    B.SetCurrentDebugLocation(R->getDebugLoc());
    Function *StripFn = Intrinsic::getOrInsertDeclaration(
        &M, Intrinsic::strip_invariant_group, {R->getType()});
    CallInst *Shield = B.CreateCall(
        StripFn, {R},
        R->hasName() ? R->getName() + ".checked" : Twine("cj.checked"));
    R->replaceUsesWithIf(Shield,
                         [Shield](Use &U) { return U.getUser() != Shield; });
    Changed = true;
  }
  return Changed;
}
