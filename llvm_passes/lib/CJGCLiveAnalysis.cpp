//===- CJGCLiveAnalysis.cpp - GC Live Analysis For Cangjie ------*- C++ -*-===//
//
// Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
// See https://llvm.org/LICENSE.txt for license information.
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
//
//===----------------------------------------------------------------------===//
//
// Analyze and calculate live cangjie references based on cfg.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJGCLiveAnalysis.h"
#include "cjcj/CJSupport.h"

#include "llvm/ADT/DenseSet.h"
#include <optional>
#include "llvm/Analysis/CFG.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/Argument.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/BasicBlock.h"
#include "llvm/IR/CJIntrinsics.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/CallingConv.h"
#include "llvm/IR/Constant.h"
#include "llvm/IR/DataLayout.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/InstrTypes.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/IR/Metadata.h"
#include "llvm/IR/Operator.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/Support/Casting.h"
#include "llvm/Support/Debug.h"
#include "llvm/Support/ErrorHandling.h"
#include "llvm/Support/raw_ostream.h"
#include "cjcj/Transforms/Scalar/InsertCJTBAA.h"
#include <limits>

#define DEBUG_TYPE "gc-live-analysis"

using namespace llvm;
using namespace cangjie;

static Instruction *getNextNonDebugInstruction(Instruction *I) {
  for (I = I ? I->getNextNode() : nullptr; I && isa<DbgInfoIntrinsic>(I);
       I = I->getNextNode()) {}
  return I;
}

// Print the liveset found at the insert location
static cl::opt<bool> PrintLiveSet("cj-spp-print-liveset", cl::Hidden,
                                  cl::init(false));

// Output log information and terminate the program.
void checkFailed(const Twine &Message, Instruction *I) {
  dbgs() << "Statepoint-Check: " << Message << "\n";
  dbgs() << " " << *I << "\n";
  I->getParent()->getParent()->print(dbgs());
  dbgs() << '\n';
  report_fatal_error("Broken function found, compilation aborted!");
}

#define Check(C, ...)                                                          \
  do {                                                                         \
    if (!(C)) {                                                                \
      checkFailed(__VA_ARGS__);                                                \
      return;                                                                  \
    }                                                                          \
  } while (false)

// Opaque pointers retain the address space. The storage definition supplies
// the layout of the stack slot independently of the pointer representation.
static bool memoryContainsGCPtr(Value *V) {
  Type *Ty = getCJPointeeType(V);
  return Ty && !isGCPointerType(V->getType()) && containsGCPtrType(Ty);
}

namespace llvm {
static bool findAllocaInstsOfVector(Value *V, SetVector<Value *> &BaseSet,
                                     bool HasArg) {
  if (isa<Argument>(V) || isa<Constant>(V) || isa<LoadInst>(V) ||
      isa<InsertElementInst>(V) || isa<ShuffleVectorInst>(V))
    return false;

  if (auto *GEP = dyn_cast<GetElementPtrInst>(V))
    return findAllocaInsts(GEP->getPointerOperand(), BaseSet, HasArg);

  if (auto *Freeze = dyn_cast<FreezeInst>(V))
    return findAllocaInsts(Freeze->getOperand(0), BaseSet, HasArg);

  if (auto *BC = dyn_cast<BitCastInst>(V))
    return findAllocaInsts(BC->getOperand(0), BaseSet, HasArg);

  if (isa<CallInst>(V) || isa<InvokeInst>(V))
    return false;

  assert((isa<SelectInst>(V) || isa<PHINode>(V)) &&
         "unknown vector instruction - no base found for vector element");
  return false;
}

// Find all base defining values reachable from the initial.
// Return true if the terminator point is alloca, and if the struct contains
// ref of heap, save it to liveset, otherwise ignore it.
// Returns false if the base pointer is a gcptr.
bool findAllocaInsts(Value *V, SetVector<Value *> &BaseSet, bool HasArg) {
  assert(V->getType()->isPtrOrPtrVectorTy() &&
         "Illegal to ask for the base pointer of a non-pointer type");

  if (V->getType()->isVectorTy())
    return findAllocaInstsOfVector(V, BaseSet, HasArg);

  bool IsAlloca = false;
  bool IsGCPtr = false;
  SmallSetVector<Value *, 8> WorkList;
  WorkList.insert(V);

  // Caches all the phi and select point that have been found. This cache
  // ensures that the infinite loop of calling the phi does not occur.
  SetVector<Value *> Cache;

  while (!WorkList.empty()) {
    Value *Ptr = WorkList.pop_back_val();

    if (Cache.contains(Ptr)) {
      continue;
    }
    Cache.insert(Ptr);

    if (auto *PN = dyn_cast<PHINode>(Ptr)) {
      WorkList.insert(PN->incoming_values().begin(),
                      PN->incoming_values().end());
    } else if (auto *SI = dyn_cast<SelectInst>(Ptr)) {
      WorkList.insert(SI->getTrueValue());
      WorkList.insert(SI->getFalseValue());
    } else if (auto *GEP = dyn_cast<GetElementPtrInst>(Ptr)) {
      // Peel every GEP, inbounds or not: a non-inbounds GEP still derives from
      // its pointer operand, and stripInBoundsOffsets() would leave it in
      // place, hiding the alloca behind it.
      WorkList.insert(GEP->getPointerOperand());
    } else if (auto *CI = dyn_cast<CastInst>(Ptr)) {
      // An inttoptr operand is not a pointer and cannot reach an alloca, but
      // an inttoptr to addrspace(1) still produces a GC pointer.
      if (CI->getOperand(0)->getType()->isPointerTy())
        WorkList.insert(CI->getOperand(0));
      else if (isGCPointerType(CI->getType()))
        IsGCPtr = true;
    } else if (isa<AllocaInst>(Ptr)) {
      if (memoryContainsGCPtr(Ptr)) {
        BaseSet.insert(Ptr);
      }
      IsAlloca = true;
    } else {
      if (isa<Argument>(Ptr) && HasArg) {
        BaseSet.insert(Ptr);
      }
      // If one of the base pointers is gcptr, return false.
      if (!isa<Constant>(Ptr) && isGCPointerType(Ptr->getType())) {
        IsGCPtr = true;
      }
    }
  }
  return IsGCPtr ? false : IsAlloca;
}
} // end namespace llvm

static void collectCallStructs(Function &F, const SetVector<Value *> &Structs,
                               SmallPtrSetImpl<Value *> &CallStructs) {
  for (auto &I : instructions(F)) {
    auto *CB = dyn_cast<CallBase>(&I);
    if (!CB || isa<IntrinsicInst>(CB))
      continue;

    for (Value *Arg : CB->args()) {
      Value *Base = findMemoryBasePointer(Arg);
      if (Structs.count(Base))
        CallStructs.insert(Base);
    }
  }
}

namespace {
// A write covers a root only if its destination and extent are known and
// include all bytes of the pointer. A header at offset zero is not a root.
struct GCWrite {
  AllocaInst *AI;
  uint64_t Offset;
  uint64_t Size;

  bool covers(uint64_t Field, unsigned PtrSize) const {
    return Size >= PtrSize && Field >= Offset &&
           Field - Offset <= Size - PtrSize;
  }
};
} // end anonymous namespace

static uint64_t getConstantMemorySize(Value *Size) {
  auto *C = dyn_cast<ConstantInt>(Size);
  return C && C->getValue().getActiveBits() <= 64 ? C->getZExtValue() : 0;
}

static uint64_t getLifetimeStartSize(const CallBase *II) {
  // Since LLVM 22 lifetime markers take only the alloca pointer and always
  // cover the whole object, which the old encoding expressed as size -1.
  (void)II;
  return std::numeric_limits<uint64_t>::max();
}

static std::optional<GCWrite> getGCWriteRange(Value *Ptr, uint64_t Size,
                                         const DataLayout &DL,
                                         bool AllowNonInbounds = false) {
  if (!Size || !Ptr->getType()->isPointerTy())
    return std::nullopt;
  APInt Offset(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
  auto *AI = dyn_cast<AllocaInst>(
      Ptr->stripAndAccumulateConstantOffsets(DL, Offset, AllowNonInbounds));
  if (!AI || Offset.isNegative() || Offset.getActiveBits() > 63)
    return std::nullopt;
  uint64_t Begin = Offset.getZExtValue();
  if (Size > std::numeric_limits<uint64_t>::max() - Begin)
    return std::nullopt;
  return GCWrite{AI, Begin, Size};
}

static bool coversAllGCFields(const GCWrite &Write,
                              const MapVector<uint64_t, bool> &Layout,
                              unsigned PtrSize) {
  return llvm::all_of(Layout, [&](const auto &Field) {
    return !Field.second || Write.covers(Field.first, PtrSize);
  });
}

static std::optional<GCWrite> getGCWrite(Instruction &I, const DataLayout &DL,
                                    bool RequireZero,
                                    bool AllowNonInbounds = true) {
  Value *Ptr;
  uint64_t Size;
  Type *StoreTy = nullptr;
  if (auto *SI = dyn_cast<StoreInst>(&I)) {
    Value *Val = SI->getValueOperand();
    auto *C = dyn_cast<Constant>(Val);
    if (RequireZero && (!C || !C->isNullValue()))
      return std::nullopt;
    Ptr = SI->getPointerOperand();
    StoreTy = Val->getType();
    TypeSize Bits = DL.getTypeSizeInBits(StoreTy);
    if (Bits.isScalable() || Bits.getFixedValue() % 8)
      return std::nullopt;
    Size = Bits.getFixedValue() / 8;
  } else if (auto *MI = dyn_cast<MemIntrinsic>(&I)) {
    if (RequireZero) {
      auto *MS = dyn_cast<MemSetInst>(MI);
      if (!MS || !isa<ConstantInt>(MS->getValue()) ||
          !cast<ConstantInt>(MS->getValue())->isZero())
        return std::nullopt;
    }
    Ptr = MI->getRawDest();
    Size = getConstantMemorySize(MI->getLength());
  } else {
    return std::nullopt;
  }

  auto Write = getGCWriteRange(Ptr, Size, DL, AllowNonInbounds);
  if (!Write)
    return std::nullopt;
  // An aggregate store need not write padding in its own layout.
  if (StoreTy && StoreTy->isAggregateType() &&
      (StoreTy != Write->AI->getAllocatedType() || Write->Offset != 0))
    return std::nullopt;
  return Write;
}

static bool isGCInitializingWrite(const Instruction &I, const DataLayout &DL) {
  if (auto *SI = dyn_cast<StoreInst>(&I)) {
    const Value *V = SI->getValueOperand();
    auto *C = dyn_cast<ConstantInt>(V);
    bool ZeroFill = C && C->isZero() && DL.typeSizeEqualsStoreSize(V->getType());
    return SI->isSimple() && !isa<UndefValue>(V) &&
           (isGCPointerType(V->getType()) || ZeroFill);
  }
  if (auto *MI = dyn_cast<MemSetInst>(&I)) {
    auto *Byte = dyn_cast<ConstantInt>(MI->getValue());
    auto *Len = dyn_cast<ConstantInt>(MI->getLength());
    return !MI->isVolatile() && Byte && Byte->isZero() && Len &&
           Len->getValue().getActiveBits() <= 64;
  }
  return false;
}

// An incoming argument cannot refer to this invocation's fresh stack object.
// Only trust a non-volatile memcpy of the whole object from that argument.
static bool isFullObjectArgumentCopy(const Instruction &I, const AllocaInst &AI,
                                     uint64_t ObjectSize) {
  auto *Copy = dyn_cast<MemCpyInst>(&I);
  if (!Copy || Copy->isVolatile() ||
      Copy->getRawDest()->stripPointerCasts() != &AI ||
      getConstantMemorySize(Copy->getLength()) != ObjectSize)
    return false;

  const Value *Src = Copy->getRawSource();
  while (auto *BC = dyn_cast<BitCastOperator>(Src))
    Src = BC->getOperand(0);
  return isa<Argument>(Src);
}

// The layout map enumerates structs and arrays recursively. GC vector lanes
// have no entries, so we cannot prove coverage for a layout containing them.
static bool hasKnownGCLayout(Type *Ty) {
  if (auto *ST = dyn_cast<StructType>(Ty))
    return llvm::all_of(ST->elements(), hasKnownGCLayout);
  if (auto *AT = dyn_cast<ArrayType>(Ty))
    return hasKnownGCLayout(AT->getElementType());
  return !Ty->isVectorTy() || !containsGCPtrType(Ty);
}

static bool isOutsideObject(const Value *Ptr, const AllocaInst &AI) {
  const Value *Base = getUnderlyingObject(Ptr);
  return Base != &AI && isa<GlobalVariable, AllocaInst>(Base);
}

static bool canSkipBeforeGCSlotOverwrite(const Instruction &I,
                                         const AllocaInst &AI) {
  if (auto *Copy = dyn_cast<MemTransferInst>(&I))
    return isOutsideObject(Copy->getRawSource(), AI);
  if (auto *Load = dyn_cast<LoadInst>(&I))
    return isOutsideObject(Load->getPointerOperand(), AI);
  if (isa<DbgInfoIntrinsic>(I))
    return true;
  if (auto *CB = dyn_cast<CallBase>(&I)) {
    // This intrinsic is a GC leaf and reads only its argument's memory.
    auto *II = dyn_cast<IntrinsicInst>(CB);
    return II && II->getIntrinsicID() == Intrinsic::cj_gcread_static_ref &&
           II->onlyAccessesArgMemory() && !II->mayWriteToMemory() &&
           isOutsideObject(II->getArgOperand(0), AI);
  }
  return !I.mayReadFromMemory();
}

static bool areGCSlotsOverwritten(MemSetInst &Init, AllocaInst &AI,
                                  const MapVector<uint64_t, bool> &Layout,
                                  const DataLayout &DL) {
  auto *ST = dyn_cast<StructType>(AI.getAllocatedType());
  if (!ST || AI.isArrayAllocation() || !hasKnownGCLayout(ST))
    return false;
  uint64_t ObjectSize = DL.getStructLayout(ST)->getSizeInBytes();
  if (getConstantMemorySize(Init.getLength()) != ObjectSize)
    return false;

  SmallVector<uint64_t, 8> Pending;
  for (const auto &Field : Layout)
    if (Field.second)
      Pending.push_back(Field.first);
  if (Pending.empty())
    return false;

  // Walk in program order within this lifetime and basic block. Each write
  // must cover the full width of a slot before a read or safepoint observes it.
  unsigned SlotSize = DL.getPointerSize(1);
  for (Instruction *I = Init.getNextNode(); I; I = I->getNextNode()) {
    if (isGCInitializingWrite(*I, DL)) {
      auto Write = getGCWrite(*I, DL, /*RequireZero=*/false);
      if (!Write || Write->AI != &AI)
        continue;
      llvm::erase_if(Pending, [&](uint64_t Field) {
        return Write->covers(Field, SlotSize);
      });
      if (Pending.empty())
        return true;
    } else if (isFullObjectArgumentCopy(*I, AI, ObjectSize)) {
      return true;
    } else if (!canSkipBeforeGCSlotOverwrite(*I, AI)) {
      return false;
    }
  }
  return false;
}

static void eliminateDeadMemset(Function &F, const AllocaAnalysisData &Data,
                                const SmallSet<Value *, 8> &InsertedMemset,
                                const SmallSet<Value *, 8> &StackPointeeObjects) {
  if (InsertedMemset.empty() || Data.Structs.empty())
    return;

  SmallPtrSet<Value *, 8> CallStructs;
  collectCallStructs(F, Data.Structs, CallStructs);
  const DataLayout &DL = F.getParent()->getDataLayout();
  SmallVector<MemSetInst *, 8> DeadMemsets;
  for (Value *V : InsertedMemset) {
    auto *MI = cast<MemSetInst>(V);
    auto *AI = dyn_cast<AllocaInst>(MI->getRawDest()->stripPointerCasts());
    // Stack pointees can be reported live through another stack object.
    if (!AI || StackPointeeObjects.count(AI) || CallStructs.count(AI))
      continue;
    auto Layout = Data.StructLayoutGCPtrMap.find(AI);
    if (Layout != Data.StructLayoutGCPtrMap.end() &&
        areGCSlotsOverwritten(*MI, *AI, Layout->second, DL))
      DeadMemsets.push_back(MI);
  }
  for (MemSetInst *MI : DeadMemsets) {
    LLVM_DEBUG(dbgs() << "Statepoint-print: Removing redundant memset in "
                      << F.getName() << ": " << *MI << '\n');
    MI->eraseFromParent();
  }
}

// Computes variables that are converted to type `i8 addrspace(1)*` but
// are actually pointers on the stack, and save it.
// If it contains gcptr, save it to ContainGCPtrsFakes.
void GCLiveAnalysis::computeFakeGCPtrs() {
  for (Instruction &I : instructions(F)) {
    Type *Ty = I.getType();
    if (!isGCPointerType(Ty)) {
      continue;
    }
    // BaseSet saves alloca inst that contain gcptr.
    SetVector<Value *> AllocaSet;
    if (findAllocaInsts(&I, AllocaSet)) {
      FakeGCPtrs.insert(&I);
      if (AllocaSet.size() > 0) {
        ContainGCPtrsFakes.insert(&I);
      }
    }
  }
}

#ifndef NDEBUG

/// Check that the items in 'Live' dominate 'TI'.  This is used as a basic
/// validation check for the liveness computation.
void GCLiveAnalysis::checkBasicSSA(SetVector<Value *> &Live, Instruction *TI,
                                   bool TermOkay) {
  for (Value *V : Live) {
    if (auto *I = dyn_cast<Instruction>(V)) {
      // The terminator can be a member of the LiveOut set.  LLVM's definition
      // of instruction dominance states that V does not dominate itself.  As
      // such, we need to special case this to allow it.
      if (TermOkay && TI == I)
        continue;
      assert(DT.dominates(I, TI) &&
             "basic SSA liveness expectation violated by gc-live analysis");
    }
  }
}

/// Check that all the liveness sets used during the computation of liveness
/// obey basic SSA properties.  This is useful for finding cases where we miss
/// a def.
void GCLiveAnalysis::checkBasicSSA(PtrLiveData &Data) {
  for (BasicBlock &BB : F) {
    checkBasicSSA(Data.LiveSet[&BB], BB.getTerminator());
    checkBasicSSA(Data.LiveOut[&BB], BB.getTerminator(), true);
    checkBasicSSA(Data.LiveIn[&BB], BB.getTerminator());
  }
}

#endif

// Conservatively identifies any definitions which might be live across the
// given parse point. For statepoint insertion we care about values that remain
// live *after* the current call finishes, not values used only as operands of
// the current call itself.
void GCLiveAnalysis::analyzeParsePointLiveness(CallBase *Call,
                                               SetVector<Value *> &LiveSet) {
  findLiveSetAtInst(Call, LiveSet);

#ifndef NDEBUG
  if (PrintLiveSet) {
    LLVM_DEBUG(dbgs() << "Safepoint For: "
                      << Call->getCalledOperand()->getName() << "\n");
    LLVM_DEBUG(dbgs() << "  Number live values: " << LiveSet.size() << "\n");
    LLVM_DEBUG(dbgs() << "  Live Variables:\n");
    for (Value *V : LiveSet)
      LLVM_DEBUG(dbgs() << "    " << V->getName() << " " << *V << "\n");
  }
#endif
}

// Track unsupported vectors and aggregates through the same dataflow (including
// PHI edges) as scalar roots. Diagnose them only if they actually reach a
// safepoint. Do not widen isHandledGCPointerType: relocation cannot handle
// these values.
static bool isGCAggregate(Type *Ty) {
  return Ty->isAggregateType() && containsGCPtrType(Ty);
}

static bool trackForGCLiveness(Type *Ty) {
  return isHandledGCPointerType(Ty) || containsGCVector(Ty) ||
         isGCAggregate(Ty);
}

// liveness computation via standard dataflow
// -------------------------------------------------------------------
// Compute the live-in set for the location rbegin starting from
// the live-out set of the basic block
void GCLiveAnalysis::computeLiveInValues(BasicBlock::reverse_iterator Begin,
                                         BasicBlock::reverse_iterator End,
                                         SetVector<Value *> &LiveTmp) {
  for (auto &I : make_range(Begin, End)) {
    // KILL/Def - Remove this definition from LiveIn for RegisterType
    LiveTmp.remove(&I);

    // Don't consider *uses* in PHI nodes, we handle their contribution to
    // predecessor blocks when we seed the LiveOut sets
    if (isa<PHINode>(I))
      continue;

    // USE - Add to the LiveIn set for this instruction
    for (Value *V : I.operands()) {
      if (isa<Constant>(V))
        continue;

      if (trackForGCLiveness(V->getType()) && !FakeGCPtrs.count(V)) {
        // The choice to exclude all things constant here is slightly subtle.
        // There are two independent reasons:
        // - We assume that things which are constant (from LLVM's definition)
        // do not move at runtime.  For example, the address of a global
        // variable is fixed, even though it's contents may not be.
        // - Second, we can't disallow arbitrary inttoptr constants even
        // if the language frontend does.  Optimization passes are free to
        // locally exploit facts without respect to global reachability.  This
        // can create sections of code which are dynamically unreachable and
        // contain just about anything.  (see constants.ll in tests)
        LiveTmp.insert(V);
      }
    }
  }
}

void GCLiveAnalysis::computeLiveOutSeed(BasicBlock *BB,
                                        SetVector<Value *> &LiveTmp) {
  for (BasicBlock *Succ : successors(BB)) {
    for (auto &I : *Succ) {
      PHINode *PN = dyn_cast<PHINode>(&I);
      if (!PN)
        break;

      Value *V = PN->getIncomingValueForBlock(BB);
      if (trackForGCLiveness(V->getType()) && !isa<Constant>(V) &&
          !FakeGCPtrs.count(V)) {
        LiveTmp.insert(V);
      }
    }
  }
}

void GCLiveAnalysis::computeKillSet(BasicBlock *BB,
                                    SetVector<Value *> &KillSet) {
  for (Instruction &I : *BB) {
    if (trackForGCLiveness(I.getType())) {
      KillSet.insert(&I);
    }
  }
}

/// Compute the live-in set for every basic block in the function
void GCLiveAnalysis::computeLiveness() {
  SmallSetVector<BasicBlock *, 32> Worklist;
  InstLiveSetCache.clear();

  // Seed the liveness for each individual block
  for (BasicBlock &BB : F) {
    Data.KillSet[&BB].clear();
    computeKillSet(&BB, Data.KillSet[&BB]);
    Data.LiveSet[&BB].clear();
    computeLiveInValues(BB.rbegin(), BB.rend(), Data.LiveSet[&BB]);

    Data.LiveOut[&BB] = SetVector<Value *>();
    computeLiveOutSeed(&BB, Data.LiveOut[&BB]);
    Data.LiveIn[&BB] = Data.LiveOut[&BB];
    Data.LiveIn[&BB].set_subtract(Data.KillSet[&BB]);
    Data.LiveIn[&BB].set_union(Data.LiveSet[&BB]);
    if (!Data.LiveIn[&BB].empty())
      Worklist.insert(pred_begin(&BB), pred_end(&BB));
  }

  // Propagate that liveness until stable
  while (!Worklist.empty()) {
    BasicBlock *BB = Worklist.pop_back_val();

    // Compute our new liveout set, then exit early if it hasn't changed
    // despite the contribution of our successor.
    SetVector<Value *> LiveOut = Data.LiveOut[BB];
    const auto OldLiveOutSize = LiveOut.size();
    for (BasicBlock *Succ : successors(BB)) {
      assert(Data.LiveIn.count(Succ));
      LiveOut.set_union(Data.LiveIn[Succ]);
    }
    // assert OutLiveOut is a subset of LiveOut
    if (OldLiveOutSize == LiveOut.size()) {
      // If the sets are the same size, then we didn't actually add anything
      // when unioning our successors LiveIn.  Thus, the LiveIn of this block
      // hasn't changed.
      continue;
    }
    Data.LiveOut[BB] = LiveOut;

    // Apply the effects of this basic block
    SetVector<Value *> LiveTmp = LiveOut;
    LiveTmp.set_subtract(Data.KillSet[BB]);
    LiveTmp.set_union(Data.LiveSet[BB]);

    assert(Data.LiveIn.count(BB));
    const SetVector<Value *> &OldLiveIn = Data.LiveIn[BB];
    // assert: OldLiveIn is a subset of LiveTmp
    if (OldLiveIn.size() != LiveTmp.size()) {
      Data.LiveIn[BB] = LiveTmp;
      Worklist.insert(pred_begin(BB), pred_end(BB));
    }
  }

#ifndef NDEBUG
  // Verify our output against SSA properties.  This helps catch any
  // missing kills during the above iteration.
  checkBasicSSA(Data);
#endif
}

/// Given results from the dataflow liveness computation, find the set of values
/// live immediately after the given instruction. The instruction result itself
/// is never considered live at that point.
void GCLiveAnalysis::findLiveSetAtInst(Instruction *Inst,
                                       SetVector<Value *> &Out) {
  BasicBlock *BB = Inst->getParent();

  // Note: The copy is intentional and required
  assert(Data.LiveOut.count(BB));
  SetVector<Value *> LiveOut = InstLiveSetCache.count(BB)
                                   ? InstLiveSetCache[BB].second
                                   : Data.LiveOut[BB];
  auto BI = InstLiveSetCache.count(BB)
                ? InstLiveSetCache[BB].first->getIterator().getReverse()
                : BB->rbegin();
  // Liveness for a parse point is defined at the program point immediately
  // after the call. This trims values that are consumed only by the current
  // call and are dead afterwards.
  computeLiveInValues(BI, Inst->getIterator().getReverse(), LiveOut);
  LiveOut.remove(Inst);
  // CJRewriteStatepoint splits these into scalar leaves first. One that is
  // still live would keep stale pointers, since gc.relocate has no aggregate
  // form.
  for (Value *V : LiveOut)
    if (isGCAggregate(V->getType()) && !containsGCVector(V->getType()))
      report_fatal_error("GC pointer aggregate live across safepoint in " +
                         F.getName());
  // For FFI/runtime calls (callee does not have cangjie GC), the callee has
  // no cangjie safepoint and cannot relocate GC pointer arguments itself.
  // The caller must record these pointers in gc-live so the runtime updates
  // the caller's frame slot when GC moves the object during the call.
  // For cangjie-to-cangjie calls (callee has gc "cangjie"), the callee has
  // its own safepoints that handle relocation of its incoming arguments.
  // The caller can safely trim these call args, which keeps GCRelocates
  // empty and enables STATEPOINT_TAIL_CALL for such calls.
  if (auto *Call = dyn_cast<CallBase>(Inst)) {
    Function *Callee = Call->getCalledFunction();
    bool CalleeHasCangjieGC =
        Callee && Callee->hasGC() && Callee->getGC() == "cangjie";
    if (!CalleeHasCangjieGC) {
      for (Value *Arg : Call->args()) {
        if (isa<Constant>(Arg))
          continue;
        if (isGCAggregate(Arg->getType()) &&
            !containsGCVector(Arg->getType())) {
          // Scalar GC pointer leaves were extracted by CJRewriteStatepoint
          // before liveness and are kept live below via NativeArgLeaves.
          if (!NativeArgLeaves)
            report_fatal_error(
                "GC pointer aggregate passed to a native call in " +
                F.getName());
          continue;
        }
        if (trackForGCLiveness(Arg->getType()) && !FakeGCPtrs.count(Arg))
          LiveOut.insert(Arg);
      }
      if (NativeArgLeaves) {
        if (auto It = NativeArgLeaves->find(Call);
            It != NativeArgLeaves->end()) {
          for (Value *Leaf : It->second) {
            if (isa<Constant>(Leaf))
              continue;
            if (trackForGCLiveness(Leaf->getType()) && !FakeGCPtrs.count(Leaf))
              LiveOut.insert(Leaf);
          }
        }
      }
    }
  }
  for (Value *V : LiveOut)
    if (containsGCVector(V->getType()))
      report_fatal_error("GC pointer vector live across safepoint in " +
                         F.getName() + ". Run cj-scalarize-gc-vectors before "
                                       "cj-rewrite-statepoint");
  Out.insert(LiveOut.begin(), LiveOut.end());
  InstLiveSetCache[BB] = {Inst, Out};
}

FieldInfo *StructLiveAnalysis::getFieldInfo(Value *Ptr, int Offset) {
  auto Key = std::make_pair(Ptr, Offset);
  if (FieldMap.count(Key))
    return FieldMap[Key];

  FieldInfo *FI = new FieldInfo(Ptr, Offset);
  AllFields.push_back(FI);
  FieldMap[Key] = FI;
  return FI;
}

FieldInfo *StructLiveAnalysis::getFieldInfoByValue(Value *Ptr) {
  APInt Offsets(DL.getIndexSizeInBits(0), 0);
  Value *PtrBase = Ptr->stripAndAccumulateConstantOffsets(DL, Offsets, false);
  // If it is a phi or select instruction, the offset is set to 0. Otherwise,
  // record the offset on the base.
  if (isa<PHINode>(PtrBase) || isa<SelectInst>(PtrBase) ||
      AllocaData.LargeStructs.contains(PtrBase)) {
    return getFieldInfo(PtrBase, -1);
  }
  return getFieldInfo(PtrBase, Offsets.getZExtValue());
}

FieldInfo *StructLiveAnalysis::getStackFieldInfo(Value *Ptr) {
  assert(isa<PointerType>(Ptr->getType()) && "Expected a pointer operand");
  if (isa<PHINode>(Ptr) || isa<SelectInst>(Ptr))
    return getFieldInfo(Ptr, -1);
  Value *Base = findMemoryBasePointer(Ptr);
  if (!isa<AllocaInst>(Base) && !isa<Argument>(Base))
    return nullptr;
  // A large struct is tracked as a single whole-object entry: a store to one
  // of its fields must not kill the pointees recorded for the other fields.
  if (AllocaData.LargeStructs.contains(Base))
    return getFieldInfo(Base, -1);
  APInt Offsets(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
  Value *PtrBase = Ptr->stripAndAccumulateConstantOffsets(DL, Offsets, false);
  if (PtrBase != Base || Offsets.isNegative() || Offsets.getActiveBits() > 31)
    return getFieldInfo(Base, -1);
  return getFieldInfo(Base, static_cast<int>(Offsets.getZExtValue()));
}

FieldInfo *StructLiveAnalysis::getBarrierFieldInfo(Value *Ptr) {
  if (!isa<PointerType>(Ptr->getType()))
    return nullptr;

  // A barrier field pointer is an address-space-1 pointer to a GC field.  It
  // can therefore look like a GC pointer itself, but it is really a stack
  // field address.  Strip the pointer casts and resolve the underlying stack
  // object instead of classifying the field pointer as a GC pointer.
  for (Value *Candidate : {Ptr->stripPointerCasts(), Ptr}) {
    FieldInfo *Field = getStackFieldInfo(Candidate);
    if (Field && memoryContainsGCPtr(Field->V))
      return Field;
  }
  return nullptr;
}

// Checks whether a range contains gcptr based on the struct type.
bool StructLiveAnalysis::containGCPtrByOffset(Value *Ptr, uint64_t Size) {
  APInt Offsets(DL.getIndexSizeInBits(0), 0);
  Value *Base = Ptr->stripAndAccumulateConstantOffsets(DL, Offsets, false);
  if (isa<AllocaInst>(Base) && Size > 0) {
    uint64_t Begin = Offsets.getZExtValue();
    uint64_t End = Begin + Size;
    auto It = AllocaData.StructLayoutGCPtrMap.find(Base);
    if (It == AllocaData.StructLayoutGCPtrMap.end())
      return false;
    for (auto &Pair : It->second) {
      if (Pair.first >= Begin && Pair.first < End) {
        if (Pair.second) {
          return true;
        }
      }
    }
  }
  return false;
}

// The base of phi is an alloca and contains gcptr.
bool StructLiveAnalysis::isBaseContainGCPtr(Value *V) {
  Value *Base = findMemoryBasePointer(V);
  if (memoryContainsGCPtr(Base)) {
    return true;
  }

  if ((isa<PHINode>(V) || isa<SelectInst>(V)) &&
      AllocaData.PhiToAllocasMap.count(V)) {
    if (!AllocaData.PhiToAllocasMap[V].empty()) {
      return true;
    }
  }
  return false;
}

#ifndef NDEBUG

/// Check that the items in 'Live' dominate 'TI'.  This is used as a basic
/// validation check for the liveness computation.
void StructLiveAnalysis::checkBasicSSA(SetVector<FieldInfo *> &Live,
                                       Instruction *TI, bool TermOkay) {
  for (FieldInfo *FI : Live) {
    if (auto *I = dyn_cast<Instruction>(FI->V)) {
      // The terminator can be a member of the LiveOut set.  LLVM's definition
      // of instruction dominance states that V does not dominate itself.  As
      // such, we need to special case this to allow it.
      if (TermOkay && TI == I)
        continue;
      assert(DT.dominates(I, TI) &&
             "basic SSA liveness expectation violated by struct-live analysis");
    }
  }
}

/// Check that all the liveness sets used during the computation of liveness
/// obey basic SSA properties.  This is useful for finding cases where we miss
/// a def.
void StructLiveAnalysis::checkBasicSSA(StructLiveData &Data) {
  for (BasicBlock &BB : F) {
    checkBasicSSA(Data.LiveSet[&BB], BB.getTerminator());
    checkBasicSSA(Data.LiveOut[&BB], BB.getTerminator(), true);
    checkBasicSSA(Data.LiveIn[&BB], BB.getTerminator());
  }
}

#endif

void StructLiveAnalysis::initializeAlloca(AllocaInst *AI) {
  IRBuilder<> IRB(AI);
  Instruction *PostI = AI->getNextNode();
  IRB.SetInsertPoint(PostI);
  Type *AllocaType = AI->getAllocatedType();
  if (auto *ST = dyn_cast<StructType>(AllocaType)) {
    Value *Int8Ptr = IRB.CreateBitCast(AI, PointerType::get(IRB.getContext(), 0));
    cast<Instruction>(Int8Ptr)->setDebugLoc(AI->getDebugLoc());
    uint64_t Size = DL.getStructLayout(ST)->getSizeInBytes();
    CallInst *CI =
        IRB.CreateMemSet(Int8Ptr, IRB.getInt8(0), Size, AI->getAlign());
    CI->setDebugLoc(AI->getDebugLoc());
    InsertedMemset.insert(CI);
  } else {
    assert(isGCPointerType(AllocaType) && "The alloca type is not supported.");
    StoreInst *SI = IRB.CreateStore(
        ConstantPointerNull::get(cast<PointerType>(AllocaType)), AI);
    SI->setDebugLoc(AI->getDebugLoc());
  }
}

void StructLiveAnalysis::insertInitializerAfterLifetime(Value *V,
                                                        CallInst *CI) {
  IRBuilder<> IRB(CI->getNextNode());
  AllocaInst *AI = cast<AllocaInst>(V);
  Type *AllocaType = AI->getAllocatedType();
  if (AllocaType->isStructTy()) {
    uint64_t Size = DL.getTypeAllocSize(AllocaType).getFixedValue();
    CallInst *Call = IRB.CreateMemSet(CI->getArgOperand(0), IRB.getInt8(0),
                                     Size, AI->getAlign(), false);
    Call->setDebugLoc(CI->getDebugLoc());
    InsertedMemset.insert(Call);
  } else if (AllocaType->isPointerTy()) {
    StoreInst *SI = IRB.CreateStore(
        ConstantPointerNull::get(cast<PointerType>(AllocaType)), AI);
    SI->setDebugLoc(CI->getDebugLoc());
  } else {
    checkFailed("AllocaInst Type error", AI);
  }
}

void StructLiveAnalysis::moveInitializerAfterLifetime(Value *V, Instruction *I,
                                                      CallInst *CI) {
  if (CallInst *MI = dyn_cast<CallInst>(I)) {
    MI->setArgOperand(0, CI->getArgOperand(0));
    MI->moveAfter(CI);
    MI->setDebugLoc(CI->getDebugLoc());
  } else if (StoreInst *SI = dyn_cast<StoreInst>(I)) {
    SI->eraseFromParent();
    insertInitializerAfterLifetime(V, CI);
  } else {
    checkFailed("Intruction Type error", I);
  }
}

// A branch-local initializer (e.g. for a PHI input) can be hoisted only
// if it precedes every access and cannot run twice in the same lifetime.
static StoreInst *findScalarInitializer(AllocaInst *Slot, CallInst *Start,
                                        DominatorTree &DT) {
  for (User *U : Slot->users()) {
    auto *SI = dyn_cast<StoreInst>(U);
    if (!SI || !SI->isSimple() ||
        !isa<ConstantPointerNull>(SI->getValueOperand()) ||
        SI->getValueOperand()->getType() != Slot->getAllocatedType() ||
        !DT.dominates(Start, SI))
      continue;
    for (Use &Access : Slot->uses()) {
      User *Other = Access.getUser();
      if (Other == SI || Other == Start || DT.dominates(SI, Access))
        continue;
      if (isa<BitCastInst>(Other) && onlyUsedByLifetimeMarkers(Other))
        continue;
      return nullptr;
    }
    if (SI->getParent() != Start->getParent()) {
      SmallPtrSet<BasicBlock *, 1> Restart{Start->getParent()};
      if (isPotentiallyReachable(SI->getNextNode(), SI, &Restart))
        return nullptr;
    }
    return SI;
  }
  return nullptr;
}

// Field liveness merges paths even when the store and load are guarded by
// the same condition. A scalar GC slot can therefore be scanned before its
// first store, both at entry and on each new lifetime.
void StructLiveAnalysis::insertMemsetForStackStructs() {
  SetVector<Value *> AllocaStructs;
  SetVector<Value *> AllocaGCPtrs;
  MapVector<Value *, SmallVector<CallInst *, 2>> LifetimeStarts;
  MapVector<Value *, SmallVector<CallInst *, 2>> Memsets;
  for (auto &I : instructions(F)) {
    if (CallInst *CI = dyn_cast<CallInst>(&I)) {
      if (CI->getIntrinsicID() == Intrinsic::lifetime_start) {
        Value *Base = CI->getArgOperand(0)->stripPointerCasts();
        auto *AI = dyn_cast<AllocaInst>(Base);
        if (AI && memoryContainsGCPtr(Base) &&
            getLifetimeStartSize(CI) >=
                DL.getTypeAllocSize(AI->getAllocatedType()).getFixedValue()) {
          LifetimeStarts[Base].push_back(CI);
        }
      } else if (CI->getIntrinsicID() == Intrinsic::memset) {
        // Only a whole-object zero can be reused at a lifetime start.
        auto Write = getGCWrite(I, DL, /*RequireZero=*/true);
        if (Write && !Write->Offset && !cast<MemSetInst>(CI)->isVolatile() &&
            memoryContainsGCPtr(Write->AI) &&
            Write->Size == DL.getTypeAllocSize(Write->AI->getAllocatedType()))
          Memsets[Write->AI].push_back(CI);
      }
      continue;
    }

    if (auto *AI = dyn_cast<AllocaInst>(&I)) {
      if (isGCPointerType(AI->getAllocatedType()) && !AI->isArrayAllocation())
        AllocaGCPtrs.insert(AI);
      else if (AllocaData.LargeStructs.contains(AI))
        AllocaStructs.insert(AI);
      continue;
    }

    if (isa<PHINode>(&I) || isa<SelectInst>(&I)) {
      if (!I.getType()->isPointerTy())
        continue;

      SetVector<Value *> Allocas;
      findAllocaInsts(&I, Allocas);
      for (auto V : Allocas) {
        AllocaInst *AI = cast<AllocaInst>(V);
        Type *Ty = AI->getAllocatedType();
        if (Ty->isStructTy()) {
          AllocaStructs.insert(AI);
        } else if (Ty->isPointerTy()) {
          assert(isGCPointerType(Ty) && "Unsupport Alloca pointer type!");
          AllocaGCPtrs.insert(AI);
        } else {
          checkFailed("Unsupport Alloca type!", AI);
        }
      }
    }
  }

  for (Value *V : StackPointeeObjects) {
    auto *AI = dyn_cast<AllocaInst>(V);
    if (!AI)
      continue;
    if (AI->getAllocatedType()->isStructTy())
      AllocaStructs.insert(AI);
    else if (AI->getAllocatedType()->isPointerTy() &&
             isGCPointerType(AI->getAllocatedType()))
      AllocaGCPtrs.insert(AI);
  }

  if (AllocaStructs.empty() && AllocaGCPtrs.empty())
    return;

  SmallPtrSet<Instruction *, 8> ConsumedInitializers;
  for (auto &P : LifetimeStarts) {
    Value *V = P.first;
    if (AllocaStructs.contains(V)) {
      for (CallInst *Lifetime : P.second) {
        CallInst *MI = nullptr;
        for (CallInst *Candidate : Memsets[V]) {
          if (ConsumedInitializers.contains(Candidate))
            continue;
          if (Candidate->getParent() == Lifetime->getParent() &&
              Candidate->comesBefore(Lifetime))
            continue;
          MI = Candidate;
          if (Candidate->getParent() == Lifetime->getParent())
            break;
        }
        // Do nothing if the lifetime region is already initialized.
        if (MI && MI->getParent() == Lifetime->getParent()) {
          ConsumedInitializers.insert(MI);
          continue;
        }
        if (MI && MI->getParent()->isEntryBlock()) {
          insertInitializerAfterLifetime(V, Lifetime);
          continue;
        }
        if (MI) {
          // Move the existing memset into this lifetime region.
          moveInitializerAfterLifetime(V, MI, Lifetime);
          ConsumedInitializers.insert(MI);
        } else {
          // Create a memset for alloca struct.
          insertInitializerAfterLifetime(V, Lifetime);
        }
      }
      continue;
    }
    if (AllocaGCPtrs.contains(V)) {
      for (CallInst *Lifetime : P.second) {
        // A later null store may clear a live value or follow a safepoint.
        auto *Next = getNextNonDebugInstruction(Lifetime);
        if (!Next)
          continue;
        auto Write = getGCWrite(*Next, DL,
                                /*RequireZero=*/true);
        if (Write && Write->AI == V && Write->covers(0, DL.getPointerSize(1)))
          continue;
        auto *AI = cast<AllocaInst>(V);
        StoreInst *Init = P.second.size() == 1
                              ? findScalarInitializer(AI, Lifetime, DT)
                              : nullptr;
        if (Init)
          moveInitializerAfterLifetime(V, Init, Lifetime);
        else
          insertInitializerAfterLifetime(V, Lifetime);
      }
    }
  }

  // Filter out the alloca that has been initialized in the entry.  An
  // initialization only counts if it precedes every safepoint in the entry
  // block: a store that appears after a call cannot keep the GC from
  // scanning uninitialized memory at that call. Stack checks have no roots.
  DenseMap<Value *, SmallDenseSet<uint64_t, 8>> Covered;
  const unsigned PtrSize = DL.getPointerSize(1);
  for (auto &I : F.getEntryBlock()) {
    if (auto *CB = dyn_cast<CallBase>(&I)) {
      Function *Callee = CB->getCalledFunction();
      if (isa<DbgInfoIntrinsic>(CB) || (Callee && Callee->isCangjieStackCheck()))
        continue;
      auto *II = dyn_cast<IntrinsicInst>(CB);
      bool IsInitOrMarker =
          II && (isa<MemIntrinsic>(II) ||
                 II->getIntrinsicID() == Intrinsic::lifetime_start ||
                 II->getIntrinsicID() == Intrinsic::lifetime_end);
      if (!IsInitOrMarker)
        break;
    }
    // A direct scalar assignment also fully initializes the slot.
    if (auto *SI = dyn_cast<StoreInst>(&I))
      if (isGCPointerType(SI->getValueOperand()->getType()))
        AllocaGCPtrs.remove(SI->getPointerOperand());
    auto Write = getGCWrite(I, DL, /*RequireZero=*/true);
    if (!Write)
      continue;
    AllocaInst *AI = Write->AI;
    if (AllocaGCPtrs.contains(AI) && Write->covers(0, PtrSize)) {
      AllocaGCPtrs.remove(AI);
    } else if (AllocaStructs.contains(AI)) {
      auto &Offsets = Covered[AI];
      for (const auto &Field : AllocaData.StructLayoutGCPtrMap[AI])
        if (Field.second && Write->covers(Field.first, PtrSize))
          Offsets.insert(Field.first);
      if (!Offsets.empty() && Offsets.size() == AllocaData.StructGCFieldNum[AI])
        AllocaStructs.remove(AI);
    }
  }

  for (auto V : AllocaStructs) {
    initializeAlloca(cast<AllocaInst>(V));
  }
  for (auto V : AllocaGCPtrs) {
    initializeAlloca(cast<AllocaInst>(V));
  }
}

/// Compute the struct-live for each instruction.
void StructLiveAnalysis::computeFieldLiveInValues(
    BasicBlock::reverse_iterator Begin, BasicBlock::reverse_iterator End,
    SetVector<FieldInfo *> &LiveTmp) {
  for (auto &I : make_range(Begin, End)) {
    SetVector<FieldInfo *> MemDefSet;
    SetVector<FieldInfo *> MemUseSet;
    StructLiveSetTy LiveAfter = LiveTmp;
    if (hasMemoryDefineOrUseValue(&I, MemDefSet, MemUseSet) != MemoryNone) {
      LiveTmp.set_subtract(MemDefSet);
      LiveTmp.set_union(MemUseSet);
    }
    SetVector<FieldInfo *> PublishUses;
    addConditionalPublishUses(&I, LiveAfter, PublishUses);
    if (!PublishUses.empty())
      LiveTmp.set_union(PublishUses);
  }
}

void StructLiveAnalysis::computeFieldLiveOutSeed(
    BasicBlock *BB, SetVector<FieldInfo *> &LiveOuts) {
  for (BasicBlock *Succ : successors(BB)) {
    for (auto &I : *Succ) {
      PHINode *PN = dyn_cast<PHINode>(&I);
      if (!PN)
        continue;

      for (unsigned i = 0; i < PN->getNumIncomingValues(); ++i) {
        Value *V = PN->getIncomingValue(i);
        if (!isStackContainGCPtr(V))
          continue;

        // Record incoming value if it is the phi value of the current BB.
        if (PN->getIncomingBlock(i) == BB) {
          addGCFieldsByMemory(V, LiveOuts);
        } else {
          // Otherwise, record all base values for the phi values of other BBs.
          SetVector<Value *> BaseSet;
          findAllocaInsts(V, BaseSet);
          for (auto Base : BaseSet) {
            addGCFields(Base, LiveOuts);
          }
        }
      }
    }
  }
}

void StructLiveAnalysis::computeFieldKillSet(BasicBlock *BB,
                                             SetVector<FieldInfo *> &KillSet) {
  for (Instruction &I : *BB) {
    SetVector<FieldInfo *> MemDefSet;
    SetVector<FieldInfo *> MemUseSet;

    MemoryAccessKind Status = hasMemoryDefineOrUseValue(&I, MemDefSet, MemUseSet);
    if (Status & DefineMemory) {
      KillSet.set_union(MemDefSet);
    }
  }
}

/// Compute the live-in set for every basic block in the function
void StructLiveAnalysis::computeLiveness() {
  InstLiveSetCache.clear();
  SmallSetVector<BasicBlock *, 32> Worklist;

  // Seed the liveness for each individual block
  for (BasicBlock &BB : F) {
    Data.KillSet[&BB].clear();
    computeFieldKillSet(&BB, Data.KillSet[&BB]);
    Data.LiveSet[&BB].clear();
    computeFieldLiveInValues(BB.rbegin(), BB.rend(), Data.LiveSet[&BB]);
    Data.LiveOut[&BB] = SetVector<FieldInfo *>();
    computeFieldLiveOutSeed(&BB, Data.LiveOut[&BB]);
    Data.LiveIn[&BB] = Data.LiveOut[&BB];
    Data.LiveIn[&BB].set_subtract(Data.KillSet[&BB]);
    Data.LiveIn[&BB].set_union(Data.LiveSet[&BB]);
    if (!Data.LiveIn[&BB].empty())
      Worklist.insert(pred_begin(&BB), pred_end(&BB));
  }

  // Propagate that liveness until stable
  while (!Worklist.empty()) {
    BasicBlock *BB = Worklist.pop_back_val();

    // Compute our new liveout set, then exit early if it hasn't changed
    // despite the contribution of our successor.
    SetVector<FieldInfo *> LiveOut = Data.LiveOut[BB];
    const auto OldLiveOutSize = LiveOut.size();
    for (BasicBlock *Succ : successors(BB)) {
      assert(Data.LiveIn.count(Succ));
      LiveOut.set_union(Data.LiveIn[Succ]);
    }
    // assert OutLiveOut is a subset of LiveOut
    if (OldLiveOutSize == LiveOut.size()) {
      // If the sets are the same size, then we didn't actually add anything
      // when unioning our successors LiveIn.  Thus, the LiveIn of this block
      // hasn't changed.
      continue;
    }
    Data.LiveOut[BB] = LiveOut;

    // Apply the effects of this basic block
    SetVector<FieldInfo *> LiveTmp = LiveOut;
    LiveTmp.set_subtract(Data.KillSet[BB]);
    LiveTmp.set_union(Data.LiveSet[BB]);

    assert(Data.LiveIn.count(BB));
    const SetVector<FieldInfo *> &OldLiveIn = Data.LiveIn[BB];
    // assert: OldLiveIn is a subset of LiveTmp
    if (OldLiveIn.size() != LiveTmp.size()) {
      Data.LiveIn[BB] = LiveTmp;
      Worklist.insert(pred_begin(BB), pred_end(BB));
    }
  }

#ifndef NDEBUG
  // Verify our output against SSA properties.  This helps catch any
  // missing kills during the above iteration.
  checkBasicSSA(Data);
#endif
}

/// Given results from the dataflow liveness computation, find the set of live
/// Values at a particular instruction.
void StructLiveAnalysis::findLiveSetAtInst(Instruction *Inst,
                                           StructLiveData &Data,
                                           StructLiveSetTy &Out) {
  BasicBlock *BB = Inst->getParent();

  // Note: The copy is intentional and required
  assert(Data.LiveOut.count(BB));
  StructLiveSetTy LiveOut = InstLiveSetCache.count(BB)
                                ? InstLiveSetCache[BB].second
                                : Data.LiveOut[BB];
  auto BI = InstLiveSetCache.count(BB)
                ? InstLiveSetCache[BB].first->getIterator().getReverse()
                : BB->rbegin();
  // We want to handle the statepoint itself oddly.  It's
  // call result is not live (normal), nor are it's arguments
  // (unless they're used again later).  This adjustment is
  // specifically what we need to relocate
  computeFieldLiveInValues(BI, ++Inst->getIterator().getReverse(), LiveOut);
  Out.insert(LiveOut.begin(), LiveOut.end());
  InstLiveSetCache[BB] = {Inst, Out};
}

void StructLiveAnalysis::analyzeParsePointLiveness(
    CallBase *Call, SetVector<FieldInfo *> &LiveSet) {
  findLiveSetAtInst(Call, Data, LiveSet);

#ifndef NDEBUG
  if (PrintLiveSet) {
    LLVM_DEBUG(dbgs() << "Safepoint For: "
                      << Call->getCalledOperand()->getName() << "\n");
    LLVM_DEBUG(dbgs() << "  Number struct-live values: " << LiveSet.size()
                      << "\n");
    LLVM_DEBUG(dbgs() << "  StructLive Variables:\n");
    for (FieldInfo *FI : LiveSet)
      LLVM_DEBUG(dbgs() << "    " << FI->V->getName() << " " << FI->Offset
                        << "\n");
  }
#endif
}

void StructLiveAnalysis::legalizeMemoryValueSet(StructLiveSetTy &LiveSet) {
  StructLiveSetTy LegalizedSet;
  for (FieldInfo *FI : LiveSet) {
    if (isa<PHINode>(FI->V) || isa<SelectInst>(FI->V))
      LegalizedSet.insert(FI);
  }

  for (FieldInfo *FI : LegalizedSet) {
    // Caches all the base pointers of phi and select.
    SetVector<Value *> AllocaSet;
    findAllocaInsts(FI->V, AllocaSet);
    LiveSet.remove(FI);
    for (auto AI : AllocaSet) {
      addGCFields(AI, LiveSet);
    }
  }

  // remove all pointers that are constants.
  LiveSet.remove_if([&](FieldInfo *LiveV) { return isa<Constant>(LiveV->V); });
}

// Identify V or the base of V is a stack pointer that contains gcptr.
bool StructLiveAnalysis::isStackContainGCPtr(Value *V, uint64_t Size) {
  PointerType *PT = dyn_cast<PointerType>(V->getType());
  if (!PT)
    return false;

  // Cache only the unknown-extent query. The same field address can also
  // be used by transfers with different explicit lengths.
  if (!Size) {
    auto It = StackContainGCPtrMap.find(V);
    if (It != StackContainGCPtrMap.end())
      return It->second;
  }

  bool Ret = false;
  if (isGCPointerType(PT)) {
    // Check whether the base of V is FakeGCptr and contains refs.
    if (isFakeContainGCPtrs(V)) {
      Ret = true;
    }
  } else if (!isa<Constant>(findMemoryBasePointer(V))) {
    APInt LayoutOffsets(DL.getIndexSizeInBits(0), 0);
    Value *LayoutBase =
        V->stripAndAccumulateConstantOffsets(DL, LayoutOffsets, false);
    if (!isa<AllocaInst>(LayoutBase))
      LayoutBase = findMemoryBasePointer(V);
    if (auto *LayoutAI = dyn_cast<AllocaInst>(LayoutBase)) {
      if (!isGCPointerType(LayoutAI->getAllocatedType()) &&
          !AllocaData.StructLayoutGCPtrMap.count(LayoutAI)) {
        if (!Size)
          StackContainGCPtrMap[V] = false;
        return false;
      }
    }

    Value *Def = V->stripPointerCasts();
    Type *DefPointee = getCJPointeeType(Def);
    if (DefPointee && !isGCPointerType(Def->getType()) &&
        containsGCPtrType(DefPointee)) {
      Ret = true;
    } else if (Size && DefPointee && DefPointee->isStructTy()) {
      Ret = containGCPtrByOffset(Def, Size);
    } else if (isBaseContainGCPtr(Def)) {
      Ret = true;
    }
  }

  if (!Size)
    StackContainGCPtrMap[V] = Ret;
  return Ret;
}

// V must be an alloca instruction. The gcptr in alloca is calculated and
// added to the set.
void StructLiveAnalysis::addGCFields(Value *V, SetVector<FieldInfo *> &Set,
                                     uint64_t Begin, uint64_t End) {
  AllocaInst *AI = dyn_cast<AllocaInst>(V);
  if (!AI)
    report_fatal_error("Only the alloca inst is supported in addGCFields!");

  if (AllocaData.LargeStructs.contains(V)) {
    Set.insert(getFieldInfo(V, -1));
    return;
  }

  Type *Ty = AI->getAllocatedType();
  if (isGCPointerType(Ty)) {
    Set.insert(getFieldInfo(V, 0));
    return;
  }
  assert(AllocaData.StructLayoutGCPtrMap.count(V) &&
         "StructLayoutGCPtrMap lacks V information.");

  // Others, record gc fields in struct based on StructLayoutGCPtrMap.
  bool AllGCField = End == 0;
  MapVector<uint64_t, bool> &OffsetMap = AllocaData.StructLayoutGCPtrMap[V];
  for (auto &Pair : OffsetMap) {
    // Add a range of ref fields to Set.
    if ((Pair.first >= Begin && Pair.first < End) || AllGCField) {
      if (Pair.second) {
        Set.insert(getFieldInfo(V, Pair.first));
      }
    }
  }
}

void StructLiveAnalysis::addGCFieldsByBase(Value *V,
                                           SetVector<FieldInfo *> &Set) {
  assert(isa<PointerType>(V->getType()) && "Base is not pointer type!");

  Value *Base = findMemoryBasePointer(V);
  if (isa<PHINode>(Base) || isa<SelectInst>(Base)) {
    Set.insert(getFieldInfoByValue(Base));
    return;
  }
  if (isa<AllocaInst>(Base)) {
    addGCFields(Base, Set);
    return;
  }

  Check(isa<Constant>(Base) || isa<LoadInst>(Base) || isa<Argument>(Base),
        "Unsupport stack base", cast<Instruction>(Base));
}

void StructLiveAnalysis::addGCFieldsByValue(Value *V,
                                            SetVector<FieldInfo *> &Set) {
  assert(isa<PointerType>(V->getType()) && "Base is not pointer type!");
  FieldInfo *Field = getFieldInfoByValue(V);
  Value *Base = Field->V;

  if (auto *AI = dyn_cast<AllocaInst>(Base)) {
    if (AI->getAllocatedType()->isStructTy()) {
      assert(AllocaData.StructLayoutGCPtrMap.count(Base) &&
             "StructLayoutGCPtrMap lacks AllocaInst information.");
      if (Field->Offset == -1 ||
          AllocaData.StructLayoutGCPtrMap[Base][Field->Offset]) {
        Set.insert(Field);
      }
    } else if (AI->getAllocatedType()->isPointerTy()) {
      Set.insert(Field);
    } else {
      assert(false && "Unsupported AllocaInst type");
    }
    return;
  }

  if (isa<PHINode>(Base) || isa<SelectInst>(Base)) {
    Set.insert(Field);
    return;
  }

  // The index of GEP is a variable. The offset cannot be calculated here.
  if (isa<GetElementPtrInst>(Base)) {
    addGCFieldsByBase(Base, Set);
    return;
  }

  Check(isa<Constant>(Base) || isa<Argument>(Base), "Unsupport stack value",
        cast<Instruction>(Base));
}

// Records a range of fields during memory instruction operations, if the size
// is 0, record all the gc fields in base.
void StructLiveAnalysis::addGCFieldsByMemory(Value *V,
                                             SetVector<FieldInfo *> &AllocaSet,
                                             uint64_t Size) {
  if (!isa<PointerType>(V->getType()))
    return;

  Value *Ptr = V->stripPointerCasts();
  if (!isStackContainGCPtr(Ptr, Size))
    return;

  if (auto Range = getGCWriteRange(V, Size, DL)) {
    // A read can use a field even when it starts within the pointer.
    uint64_t Prefix = DL.getPointerSize(1) - 1;
    uint64_t Begin = Range->Offset - std::min(Range->Offset, Prefix);
    addGCFields(Range->AI, AllocaSet, Begin, Range->Offset + Size);
    return;
  }

  // Otherwise, record the all gc fields of the base.
  addGCFieldsByBase(Ptr, AllocaSet);
}

void StructLiveAnalysis::addGCFieldDefsByMemory(
    Value *V, SetVector<FieldInfo *> &AllocaDefs, uint64_t Size) {
  // An unresolved destination or extent cannot prove any field is overwritten.
  if (auto Write = getGCWriteRange(V, Size, DL))
    addGCFieldDefs(Write->AI, Write->Offset, Write->Size, AllocaDefs);
}

void StructLiveAnalysis::addGCFieldDefs(
    AllocaInst *AI, uint64_t Begin, uint64_t Size,
    SetVector<FieldInfo *> &AllocaDefs) {
  const unsigned PtrSize = DL.getPointerSize(1);
  if (Size < PtrSize)
    return;

  if (isGCPointerType(AI->getAllocatedType())) {
    if (Begin == 0)
      AllocaDefs.insert(getFieldInfo(AI, 0));
    return;
  }

  auto It = AllocaData.StructLayoutGCPtrMap.find(AI);
  if (It == AllocaData.StructLayoutGCPtrMap.end())
    return;

  GCWrite Write{AI, Begin, Size};
  if (AllocaData.LargeStructs.contains(AI)) {
    if (coversAllGCFields(Write, It->second, PtrSize))
      AllocaDefs.insert(getFieldInfo(AI, -1));
    return;
  }

  for (const auto &Field : It->second)
    if (Field.second && Field.first <= std::numeric_limits<int>::max() &&
        Write.covers(Field.first, PtrSize))
      AllocaDefs.insert(getFieldInfo(AI, static_cast<int>(Field.first)));
}

void StructLiveAnalysis::getGCFieldInfosInRange(
    Value *Base, uint64_t Begin, uint64_t End,
    SmallVectorImpl<FieldInfo *> &Fields) {
  auto *AI = dyn_cast<AllocaInst>(Base);
  if (!AI)
    return;

  if (AI->getAllocatedType()->isPointerTy()) {
    if (Begin == 0 && End > 0)
      Fields.push_back(getFieldInfo(Base, 0));
    return;
  }

  auto LayoutIt = AllocaData.StructLayoutGCPtrMap.find(Base);
  if (LayoutIt == AllocaData.StructLayoutGCPtrMap.end())
    return;
  for (auto &Pair : LayoutIt->second) {
    if (!Pair.second || Pair.first < Begin || Pair.first >= End ||
        Pair.first > std::numeric_limits<int>::max())
      continue;
    Fields.push_back(getFieldInfo(Base, static_cast<int>(Pair.first)));
  }
}

void StructLiveAnalysis::collectStackObjectPointees(
    Value *V, SetVector<Value *> &Pointees) {
  if (!V->getType()->isPointerTy())
    return;

  SetVector<Value *> Allocas;
  if (!findAllocaInsts(V, Allocas))
    return;
  Pointees.insert(Allocas.begin(), Allocas.end());
}

void StructLiveAnalysis::collectStackFieldPointees(
    Instruction *I, Value *V, uint64_t Size, SetVector<Value *> &Pointees) {
  auto StateIt = StackPointeeBefore.find(I);
  if (StateIt == StackPointeeBefore.end())
    return;
  const StackPointeeState &State = StateIt->second;

  Value *Base = findMemoryBasePointer(V);
  SmallVector<FieldInfo *, 16> Fields;
  if (auto Range = getGCWriteRange(V, Size, DL)) {
    uint64_t Prefix = DL.getPointerSize(1) - 1;
    uint64_t Begin = Range->Offset - std::min(Range->Offset, Prefix);
    getGCFieldInfosInRange(Range->AI, Begin, Range->Offset + Size, Fields);
  }
  if (Fields.empty()) {
    SmallVector<Value *, 4> Bases;
    if (isa<AllocaInst>(Base))
      Bases.push_back(Base);
    else {
      SetVector<Value *> Allocas;
      findAllocaInsts(V, Allocas);
      Bases.append(Allocas.begin(), Allocas.end());
    }
    for (auto &Entry : State) {
      if (llvm::is_contained(Bases, Entry.first->V))
        Fields.push_back(Entry.first);
    }
  }

  for (FieldInfo *Field : Fields) {
    auto It = State.find(Field);
    if (It != State.end())
      Pointees.set_union(It->second);
  }
  // A variable-index store is recorded against the whole base object.  It may
  // overlap a fixed source range copied here, so include those pointees too.
  auto WholeIt = State.find(getFieldInfo(Base, -1));
  if (WholeIt != State.end())
    Pointees.set_union(WholeIt->second);
}

void StructLiveAnalysis::addStackPointees(StackPointeeState &State,
                                          FieldInfo *Field,
                                          const SetVector<Value *> &Pointees) {
  if (!Pointees.empty())
    State[Field].set_union(Pointees);
}

void StructLiveAnalysis::clearStackPointees(StackPointeeState &State,
                                            Value *Ptr, uint64_t Size) {
  if (State.empty())
    return;
  auto Write = getGCWriteRange(Ptr, Size, DL);
  const unsigned PtrSize = DL.getPointerSize(1);
  if (!Write || Write->Size < PtrSize)
    return;

  auto CoversWhole = [&] {
    if (isGCPointerType(Write->AI->getAllocatedType()))
      return Write->covers(0, PtrSize);
    auto It = AllocaData.StructLayoutGCPtrMap.find(Write->AI);
    return It != AllocaData.StructLayoutGCPtrMap.end() &&
           coversAllGCFields(*Write, It->second, PtrSize);
  };

  SmallVector<FieldInfo *, 16> ToErase;
  for (const auto &Entry : State) {
    FieldInfo *Field = Entry.first;
    if (Field->V != Write->AI)
      continue;
    if (Field->Offset == -1 ? CoversWhole()
                            : Write->covers(Field->Offset, PtrSize))
      ToErase.push_back(Field);
  }
  for (FieldInfo *Field : ToErase)
    State.erase(Field);
}

void StructLiveAnalysis::copyStackPointees(StackPointeeState &State, Value *Dst,
                                           Value *Src, uint64_t Size) {
  if (State.empty())
    return;

  auto DstRange = getGCWriteRange(Dst, Size, DL);
  auto SrcRange = getGCWriteRange(Src, Size, DL);
  if (!DstRange || !SrcRange) {
    // Keep the existing pointees and record the copy as a possible write to
    // any GC field of each destination alloca.  A phi/select may merge a
    // stack object with a heap pointer; findAllocaInsts then returns false
    // but still collects the stack side, which must not be dropped.
    auto GetBases = [&](Value *Ptr, SetVector<Value *> &Bases) {
      Value *Base = findMemoryBasePointer(Ptr);
      if (isa<AllocaInst>(Base))
        Bases.insert(Base);
      else if (Base->getType()->isPointerTy())
        (void)findAllocaInsts(Base, Bases);
    };
    SetVector<Value *> SrcBases;
    GetBases(Src, SrcBases);
    // Pointees stored through a phi/select pointer are keyed by that value.
    Value *SrcBase = findMemoryBasePointer(Src);
    if (isa<PHINode>(SrcBase) || isa<SelectInst>(SrcBase))
      SrcBases.insert(SrcBase);
    SetVector<Value *> Pointees;
    for (const auto &Entry : State)
      if (SrcBases.contains(Entry.first->V))
        Pointees.set_union(Entry.second);

    SetVector<Value *> DstBases;
    GetBases(Dst, DstBases);
    for (Value *Base : DstBases)
      addStackPointees(State, getFieldInfo(Base, -1), Pointees);
    return;
  }

  uint64_t DstBegin = DstRange->Offset;
  uint64_t SrcBegin = SrcRange->Offset;
  uint64_t Prefix = DL.getPointerSize(1) - 1;
  SmallVector<FieldInfo *, 8> DstFields;
  getGCFieldInfosInRange(DstRange->AI, DstBegin - std::min(DstBegin, Prefix),
                         DstBegin + Size, DstFields);

  SmallVector<std::pair<FieldInfo *, SetVector<Value *>>, 8> NewValues;
  auto WholeIt = State.find(getFieldInfo(SrcRange->AI, -1));
  for (FieldInfo *DstField : DstFields) {
    uint64_t DstOffset = DstField->Offset;
    SetVector<Value *> Pointees;
    if (DstOffset >= DstBegin || DstBegin - DstOffset <= SrcBegin) {
      uint64_t SrcOffset = DstOffset >= DstBegin
                               ? SrcBegin + (DstOffset - DstBegin)
                               : SrcBegin - (DstBegin - DstOffset);
      if (SrcOffset <= std::numeric_limits<int>::max()) {
        auto It =
            State.find(getFieldInfo(SrcRange->AI, static_cast<int>(SrcOffset)));
        if (It != State.end())
          Pointees = It->second;
      }
    }
    // An unknown-offset source write may overlap this fixed-range copy.
    if (WholeIt != State.end())
      Pointees.set_union(WholeIt->second);
    if (!Pointees.empty())
      NewValues.emplace_back(DstField, std::move(Pointees));
  }

  // Read all source entries before clearing any of the destination entries.
  clearStackPointees(State, Dst, Size);
  for (const auto &Entry : NewValues)
    addStackPointees(State, Entry.first, Entry.second);
}

bool StructLiveAnalysis::isFieldLive(FieldInfo *Field,
                                     const StructLiveSetTy &Live) {
  if (Live.contains(Field))
    return true;
  for (FieldInfo *LiveField : Live) {
    if (LiveField->V != Field->V)
      continue;
    if (LiveField->Offset == -1 || Field->Offset == -1)
      return true;
  }
  return false;
}

void StructLiveAnalysis::addConditionalPublishUses(
    Instruction *I, const StructLiveSetTy &LiveAfter,
    SetVector<FieldInfo *> &Uses) {
  auto AddForField = [&](Value *Ptr, Value *Published) {
    FieldInfo *Field = getBarrierFieldInfo(Ptr);
    if (!Field || !isFieldLive(Field, LiveAfter))
      return;
    if (Published->getType()->isPointerTy())
      addStoredPointeeFields(Published, Uses);
  };

  if (auto *SI = dyn_cast<StoreInst>(I)) {
    AddForField(SI->getPointerOperand(), SI->getValueOperand());
    return;
  }

  auto *CB = dyn_cast<CallBase>(I);
  if (!CB)
    return;
  auto *II = dyn_cast<IntrinsicInst>(CB);
  if (!II)
    return;

  switch (II->getIntrinsicID()) {
  default:
    return;
  case Intrinsic::cj_gcwrite_ref:
  case Intrinsic::cj_gcwrite_static_ref:
    AddForField(getPointerArg(II), getValueArg(II));
    return;
  case Intrinsic::memcpy:
  case Intrinsic::memmove: {
    uint64_t Size = getConstantMemorySize(II->getArgOperand(2));
    FieldInfo *Dst = getStackFieldInfo(II->getArgOperand(0));
    if (!Dst || !isFieldLive(Dst, LiveAfter))
      return;
    addSourcePointeeFields(I, II->getArgOperand(1), Size, Uses);
    return;
  }
  }
}

void StructLiveAnalysis::addPointeeFields(Instruction *I, FieldInfo *Field,
                                          SetVector<FieldInfo *> &Set) {
  auto StateIt = StackPointeeBefore.find(I);
  if (StateIt == StackPointeeBefore.end())
    return;
  const StackPointeeState &State = StateIt->second;

  auto Add = [&](FieldInfo *Key) {
    auto It = State.find(Key);
    if (It == State.end())
      return;
    for (Value *Pointee : It->second)
      addGCFields(Pointee, Set);
  };

  Add(Field);
  if (Field->Offset != -1)
    Add(getFieldInfo(Field->V, -1));

  // A store through a phi/select pointer records its pointees under the
  // phi/select key, while the safepoint live set is expanded to the concrete
  // alloca fields.  An exact lookup would miss those entries, so also union
  // the pointees of every phi/select that may refer to this stack object.
  for (auto &Entry : State) {
    Value *KeyV = Entry.first->V;
    if (!isa<PHINode>(KeyV) && !isa<SelectInst>(KeyV))
      continue;
    auto It = AllocaData.PhiToAllocasMap.find(KeyV);
    if (It == AllocaData.PhiToAllocasMap.end() || !It->second.count(Field->V))
      continue;
    for (Value *Pointee : Entry.second)
      addGCFields(Pointee, Set);
  }

  if (Field->Offset != -1)
    return;

  // A whole-object entry means every GC field of the object is live, so all
  // stack objects recorded in its fields are reachable without following the
  // runtime's stack-address boundary.
  for (auto &Entry : State) {
    if (Entry.first->V != Field->V)
      continue;
    for (Value *Pointee : Entry.second)
      addGCFields(Pointee, Set);
  }
}

void StructLiveAnalysis::addStoredPointeeFields(Value *V,
                                                SetVector<FieldInfo *> &Uses) {
  SetVector<Value *> Pointees;
  collectStackObjectPointees(V, Pointees);
  for (Value *Pointee : Pointees)
    addGCFields(Pointee, Uses);
}

void StructLiveAnalysis::addSourcePointeeFields(Instruction *I, Value *V,
                                                uint64_t Size,
                                                SetVector<FieldInfo *> &Uses) {
  if (!V->getType()->isPointerTy())
    return;
  SetVector<Value *> Pointees;
  collectStackFieldPointees(I, V, Size, Pointees);
  for (Value *Pointee : Pointees)
    addGCFields(Pointee, Uses);
}

void StructLiveAnalysis::applyStackPointeeTransfer(Instruction *I,
                                                   StackPointeeState &State) {
  if (auto *SI = dyn_cast<StoreInst>(I)) {
    Value *Ptr = SI->getPointerOperand();
    if (!isStackContainGCPtr(Ptr))
      return;

    if (auto Write = getGCWrite(*SI, DL, /*RequireZero=*/false,
                                /*AllowNonInbounds=*/false))
      clearStackPointees(State, Ptr, Write->Size);

    Value *Stored = SI->getValueOperand();
    if (Stored->getType()->isPointerTy()) {
      SetVector<Value *> Pointees;
      if (FieldInfo *Field = getStackFieldInfo(Ptr)) {
        collectStackObjectPointees(Stored, Pointees);
        addStackPointees(State, Field, Pointees);
      }
    }
    return;
  }

  // An atomic may store a stack address too. Keep the previous pointees: the
  // write can be conditional.
  if (isa<AtomicRMWInst, AtomicCmpXchgInst>(I)) {
    auto *RMW = dyn_cast<AtomicRMWInst>(I);
    Value *Ptr = RMW ? RMW->getPointerOperand()
                     : cast<AtomicCmpXchgInst>(I)->getPointerOperand();
    Value *New = RMW ? RMW->getValOperand()
                     : cast<AtomicCmpXchgInst>(I)->getNewValOperand();
    if (New->getType()->isPointerTy() && isStackContainGCPtr(Ptr))
      if (FieldInfo *Field = getStackFieldInfo(Ptr)) {
        SetVector<Value *> Pointees;
        collectStackObjectPointees(New, Pointees);
        addStackPointees(State, Field, Pointees);
      }
    return;
  }

  auto *CB = dyn_cast<CallBase>(I);
  if (!CB)
    return;

  auto *II = dyn_cast<IntrinsicInst>(CB);
  if (!II)
    return;

  switch (II->getIntrinsicID()) {
  default:
    return;
  case Intrinsic::cj_gcwrite_ref:
  case Intrinsic::cj_gcwrite_static_ref: {
    Value *Ptr = getPointerArg(II);
    FieldInfo *Field = getBarrierFieldInfo(Ptr);
    if (!Field)
      return;
    clearStackPointees(State, Ptr, DL.getPointerSize(1));
    SetVector<Value *> Pointees;
    collectStackObjectPointees(getValueArg(II), Pointees);
    addStackPointees(State, Field, Pointees);
    return;
  }
  case Intrinsic::memcpy:
  case Intrinsic::memmove: {
    auto *Len = dyn_cast<ConstantInt>(II->getArgOperand(2));
    if (Len && Len->isZero())
      return;
    uint64_t Size = getConstantMemorySize(II->getArgOperand(2));
    copyStackPointees(State, II->getArgOperand(0), II->getArgOperand(1), Size);
    return;
  }
  case Intrinsic::memset:
  case Intrinsic::cj_memset: {
    clearStackPointees(State, II->getArgOperand(0),
                       getConstantMemorySize(II->getArgOperand(2)));
    return;
  }
  case Intrinsic::lifetime_start: {
    Value *Base = II->getArgOperand(0)->stripPointerCasts();
    if (isa<AllocaInst>(Base))
      clearStackPointees(State, Base, getLifetimeStartSize(II));
    return;
  }
  }
}

bool StructLiveAnalysis::mergeStackPointeeState(StackPointeeState &Dst,
                                                const StackPointeeState &Src) {
  bool Changed = false;
  for (auto &Entry : Src) {
    SetVector<Value *> &Current = Dst[Entry.first];
    if (Current.set_union(Entry.second))
      Changed = true;
  }
  return Changed;
}

void StructLiveAnalysis::computeStackPointeeStates() {
  StackPointeeIn.clear();
  StackPointeeOut.clear();
  StackPointeeBefore.clear();

  SmallSetVector<BasicBlock *, 32> Worklist;
  for (BasicBlock &BB : F) {
    StackPointeeIn[&BB] = StackPointeeState();
    StackPointeeOut[&BB] = StackPointeeState();
    Worklist.insert(&BB);
  }

  while (!Worklist.empty()) {
    BasicBlock *BB = Worklist.pop_back_val();
    StackPointeeState State = StackPointeeIn[BB];
    for (Instruction &I : *BB)
      applyStackPointeeTransfer(&I, State);

    if (!mergeStackPointeeState(StackPointeeOut[BB], State))
      continue;
    for (BasicBlock *Succ : successors(BB)) {
      if (mergeStackPointeeState(StackPointeeIn[Succ], StackPointeeOut[BB]))
        Worklist.insert(Succ);
    }
  }

  for (BasicBlock &BB : F) {
    StackPointeeState State = StackPointeeIn[&BB];
    for (Instruction &I : BB) {
      if (isa<CallBase>(I))
        StackPointeeBefore[&I] = State;
      applyStackPointeeTransfer(&I, State);
    }
  }

  for (auto &Entry : StackPointeeOut) {
    for (auto &FieldEntry : Entry.second)
      StackPointeeObjects.insert(FieldEntry.second.begin(),
                                 FieldEntry.second.end());
  }
}

void StructLiveAnalysis::expandStackPointees(CallBase *Call,
                                             StructLiveSetTy &FieldInfos) {
  if (FieldInfos.empty())
    return;
  auto StateIt = StackPointeeBefore.find(Call);
  if (StateIt == StackPointeeBefore.end() || StateIt->second.empty())
    return;

  bool Changed = true;
  while (Changed) {
    Changed = false;
    SmallVector<FieldInfo *, 16> Current(FieldInfos.begin(), FieldInfos.end());
    for (FieldInfo *Field : Current) {
      SetVector<FieldInfo *> PointeeFields;
      addPointeeFields(Call, Field, PointeeFields);
      for (FieldInfo *PointeeField : PointeeFields) {
        if (FieldInfos.insert(PointeeField))
          Changed = true;
      }
    }
  }
}

void StructLiveAnalysis::visitMemoryLoad(LoadInst *LI,
                                         SetVector<FieldInfo *> &AllocaUses) {
  Value *Ptr = LI->getPointerOperand()->stripPointerCasts();
  Type *ValType = LI->getType();

  if (!ValType->isPointerTy()) {
    if (containsGCPtrType(ValType)) {
      TypeSize StoreSize = DL.getTypeStoreSize(ValType);
      uint64_t Size = StoreSize.isScalable() ? 0 : StoreSize.getFixedValue();
      addGCFieldsByMemory(LI->getPointerOperand(), AllocaUses, Size);
    }
    return;
  }
  if (!isStackContainGCPtr(Ptr))
    return;

  Value *Base = findMemoryBasePointer(Ptr);
  if ([[maybe_unused]] auto *BaseLI = dyn_cast<LoadInst>(Base)) {
    assert(isa<Constant>(findMemoryBasePointer(BaseLI->getPointerOperand())) &&
           "If load inst is nested, its source must be a global variable!");
    return;
  }

  addGCFieldsByValue(Ptr, AllocaUses);
}

void StructLiveAnalysis::visitMemoryStore(StoreInst *SI,
                                          SetVector<FieldInfo *> &AllocaDefs,
                                          SetVector<FieldInfo *> &AllocaUses) {
  Value *Ptr = SI->getPointerOperand();
  if (auto Write = getGCWrite(*SI, DL, /*RequireZero=*/false,
                              /*AllowNonInbounds=*/false))
    addGCFieldDefs(Write->AI, Write->Offset, Write->Size, AllocaDefs);

  if (SI->getValueOperand()->getType()->isPointerTy() &&
      isStackContainGCPtr(Ptr) && getStackFieldInfo(Ptr))
    addStoredPointeeFields(SI->getValueOperand(), AllocaUses);
}

// Returns true when the intrinsic is fully modelled here. Returning false
// lets visitMemoryCallBase treat it as an opaque call that may read any
// pointer argument.
bool StructLiveAnalysis::visitMemoryIntrinsic(
    IntrinsicInst *II, SetVector<FieldInfo *> &AllocaDefs,
    SetVector<FieldInfo *> &AllocaUses) {
  if (isa<DbgInfoIntrinsic>(II))
    return true;
  const unsigned PtrSize = DL.getPointerSize(1);
  switch (II->getIntrinsicID()) {
  default:
    // Fall through to general call handling.
    return false;
  // Pure metadata / non-memory intrinsics read no stack GC field.
  case Intrinsic::assume:
  case Intrinsic::experimental_noalias_scope_decl:
  case Intrinsic::invariant_start:
  case Intrinsic::invariant_end:
  case Intrinsic::expect:
  case Intrinsic::expect_with_probability:
  case Intrinsic::annotation:
  case Intrinsic::ptr_annotation:
  case Intrinsic::var_annotation:
    return true;
  // cj.gcread.ref(AS(1) *base, AS(1) *fieldPtr) and
  // cj.gcread.static.ref(AS(0) *fieldPtr) read one GC slot.
  case Intrinsic::cj_gcread_ref:
  case Intrinsic::cj_gcread_static_ref:
    addGCFieldsByMemory(getPointerArg(II), AllocaUses, PtrSize);
    return true;
  // cj.gcwrite.ref(value, AS(1) *base, AS(1) *fieldPtr, ...) and
  // cj.gcwrite.static.ref(value, AS(0) *fieldPtr) overwrite one GC slot.
  case Intrinsic::cj_gcwrite_ref:
  case Intrinsic::cj_gcwrite_static_ref: {
    addGCFieldDefsByMemory(getPointerArg(II), AllocaDefs, PtrSize);
    Value *Val = getValueArg(II);
    if (Val->getType()->isPointerTy())
      addStoredPointeeFields(Val, AllocaUses);
    return true;
  }
  // cj.gcwrite.static.struct(AS(0) *dstPtr, AS(0) *srcPtr, size)
  case Intrinsic::cj_gcwrite_static_struct: {
    uint64_t MemSize = getConstantMemorySize(getSize(II));
    addGCFieldsByMemory(getSource(II), AllocaUses, MemSize);
    return true;
  }
  // cj.gcwrite.struct(AS(1) *basePtr, AS(1) *dstPtr, anyAS *srcPtr, size)
  case Intrinsic::cj_gcwrite_struct:
  case Intrinsic::cj_maybe_local_write_struct: {
    uint64_t MemSize = getConstantMemorySize(getSize(II));
    addGCFieldsByMemory(getSource(II), AllocaUses, MemSize);
    return true;
  }
  // cj.gcread.static.struct(AS(0) *dstPtr, AS(0) *srcPtr, size)
  case Intrinsic::cj_gcread_static_struct: {
    uint64_t MemSize = getConstantMemorySize(getSize(II));
    addGCFieldDefsByMemory(getDest(II), AllocaDefs, MemSize);
    return true;
  }
  // cj.gcread.struct(AS(0) *dstPtr, AS(1) *basePtr, AS(1) *srcPtr, size)
  case Intrinsic::cj_gcread_struct: {
    uint64_t MemSize = getConstantMemorySize(getSize(II));
    addGCFieldDefsByMemory(getDest(II), AllocaDefs, MemSize);
    addGCFieldsByMemory(getSource(II), AllocaUses, MemSize);
    return true;
  }
  case Intrinsic::memcpy:
  case Intrinsic::memmove: {
    uint64_t MemSize = getConstantMemorySize(II->getArgOperand(2));
    addGCFieldDefsByMemory(II->getArgOperand(0), AllocaDefs, MemSize);
    addGCFieldsByMemory(II->getArgOperand(1), AllocaUses, MemSize);
    return true;
  }
  // cj.memset(anyptr dst, i8 val, i64 len, i1 volatile) behaves like memset.
  case Intrinsic::memset:
  case Intrinsic::cj_memset: {
    uint64_t MemSize = getConstantMemorySize(II->getArgOperand(2));
    addGCFieldDefsByMemory(II->getArgOperand(0), AllocaDefs, MemSize);
    return true;
  }
  case Intrinsic::cj_array_copy_ref:
  case Intrinsic::cj_array_copy_struct:
  case Intrinsic::cj_array_copy_generic: {
    uint64_t MemSize = getConstantMemorySize(getSize(II));
    addGCFieldDefsByMemory(getDest(II), AllocaDefs, MemSize);
    addGCFieldsByMemory(getSource(II), AllocaUses, MemSize);
    return true;
  }
  case Intrinsic::lifetime_start: {
    Value *Base = II->getArgOperand(0)->stripPointerCasts();
    if (isa<AllocaInst>(Base))
      addGCFieldDefsByMemory(Base, AllocaDefs, getLifetimeStartSize(II));
    return true;
  }
  case Intrinsic::lifetime_end:
    return true;
  }
}

void StructLiveAnalysis::visitMemoryCallBase(
    CallBase *CB, SetVector<FieldInfo *> &AllocaDefs,
    SetVector<FieldInfo *> &AllocaUses) {
  auto *II = dyn_cast<IntrinsicInst>(CB);
  if (II && visitMemoryIntrinsic(II, AllocaDefs, AllocaUses))
    return;

  // CallInst and InvokeInst
  // In the call instruction, the parameter are considered as use point.
  unsigned ArgNum = CB->arg_size();
  if (ArgNum == 0) {
    return;
  }

  for (unsigned ArgIdx = 0; ArgIdx < ArgNum; ++ArgIdx) {
    Function *Callee = CB->getCalledFunction();
    // If the SSA value is not used in the callee, no need to record it.
    // Unmodelled intrinsics are handled conservatively: their attributes
    // describe the lowered call, not every runtime access (e.g. atomic
    // read-modify-write or generic barrier copies), so record every pointer
    // argument as a use.
    if (!II && Callee &&
        (Callee->hasParamAttribute(ArgIdx, Attribute::ReadNone) ||
         Callee->hasParamAttribute(ArgIdx, Attribute::WriteOnly)))
      continue;

    unsigned Size = 0;
    Value *Arg = CB->getArgOperand(ArgIdx);
    Type *Ty = Arg->getType();
    if (Ty->isPointerTy()) {
      Type *Pointee = CB->getParamStructRetType(ArgIdx);
      if (!Pointee)
        Pointee = CB->getParamByValType(ArgIdx);
      if (!Pointee)
        Pointee = getCJTypedPointeeType(cast<PointerType>(Ty));
      if (Pointee && Pointee->isSized() && Pointee->isAggregateType())
        Size =
            static_cast<unsigned>(DL.getTypeAllocSize(Pointee).getFixedValue());
    }

    addGCFieldsByMemory(Arg, AllocaUses, Size);
  }
}

void StructLiveAnalysis::visitMemorySelect(SelectInst *SI,
                                           SetVector<FieldInfo *> &AllocaDefs,
                                           SetVector<FieldInfo *> &AllocaUses) {
  if (!SI->getType()->isPointerTy() || !isStackContainGCPtr(SI))
    return;

  AllocaDefs.insert(getFieldInfoByValue(SI));
  if (isStackContainGCPtr(SI->getTrueValue())) {
    addGCFieldsByValue(SI->getTrueValue(), AllocaUses);
  }
  if (isStackContainGCPtr(SI->getFalseValue())) {
    addGCFieldsByValue(SI->getFalseValue(), AllocaUses);
  }
}

// If it is an instruction that contains the memory parameter, then handles
// use and define values according to the instruction type.
MemoryAccessKind StructLiveAnalysis::hasMemoryDefineOrUseValue(
    Instruction *I, SetVector<FieldInfo *> &AllocaDefs,
    SetVector<FieldInfo *> &AllocaUses) {
  // For each memory instruction, identifies and processes use and define,
  // otherwise do nothing.
  switch (I->getOpcode()) {
  default:
    break;
  case Instruction::Load:
    visitMemoryLoad(cast<LoadInst>(I), AllocaUses);
    break;
  case Instruction::Store:
    visitMemoryStore(cast<StoreInst>(I), AllocaDefs, AllocaUses);
    break;
  case Instruction::AtomicRMW:
  case Instruction::AtomicCmpXchg: {
    // Both read the slot, so its old value must survive earlier safepoints.
    // The write is not a kill: it follows the read, and cmpxchg may skip it.
    auto *RMW = dyn_cast<AtomicRMWInst>(I);
    Value *Ptr = RMW ? RMW->getPointerOperand()
                     : cast<AtomicCmpXchgInst>(I)->getPointerOperand();
    Value *New = RMW ? RMW->getValOperand()
                     : cast<AtomicCmpXchgInst>(I)->getNewValOperand();
    addGCFieldsByMemory(Ptr, AllocaUses,
                        DL.getTypeStoreSize(New->getType()).getFixedValue());
    if (New->getType()->isPointerTy() && isStackContainGCPtr(Ptr) &&
        getStackFieldInfo(Ptr))
      addStoredPointeeFields(New, AllocaUses);
    break;
  }
  case Instruction::Call:
  case Instruction::Invoke:
    visitMemoryCallBase(cast<CallBase>(I), AllocaDefs, AllocaUses);
    break;
  case Instruction::Select:
    visitMemorySelect(cast<SelectInst>(I), AllocaDefs, AllocaUses);
    break;
  case Instruction::PHI:
    AllocaDefs.insert(getFieldInfoByValue(I));
    break;
  }

  int Status = 0;
  if (!AllocaDefs.empty())
    Status |= static_cast<int>(DefineMemory);
  if (!AllocaUses.empty())
    Status |= static_cast<int>(UseMemory);
  return static_cast<MemoryAccessKind>(Status);
}

void StructLiveAnalysis::combineStructGCField(StructLiveSetTy &FieldInfos,
                                              SetVector<Value *> &Structs,
                                              CallBase *) {
  StructLayoutGCPtrTy &StructDL = AllocaData.StructLayoutGCPtrMap;
  MapVector<Value *, unsigned> RecordGCFieldNum;
  for (FieldInfo *FI : FieldInfos) {
    Value *Base = FI->V;
    int Offset = FI->Offset;
    // If the offset is -1, record alloca SSA.
    if (Offset == -1) {
      Structs.insert(Base);
      continue;
    }
    assert(Offset >= 0 && "FieldInfos offset error.");
    if (StructDL.count(Base) && StructDL[Base][Offset]) {
      if (++RecordGCFieldNum[Base] == AllocaData.StructGCFieldNum[Base]) {
        Structs.insert(Base);
      }
    }
  }
}

void StructLiveAnalysis::insertGEPForField(CallBase *Call,
                                           StructLiveSetTy &FieldInfos,
                                           LiveSetTy &FieldSet) {
  if (FieldInfos.empty())
    return;

  SetVector<Value *> Structs;
  // If all fields of a struct are alive, record it instead of fields.
  combineStructGCField(FieldInfos, Structs, Call);

  IRBuilder<> Builder(Call);
  for (FieldInfo *FI : FieldInfos) {
    Value *Base = FI->V;
    int Offset = FI->Offset;
    assert(memoryContainsGCPtr(Base) &&
           "Unexpected values are recorded in struct-live.");
    auto *AI = dyn_cast<AllocaInst>(Base);
    if (!AI) {
      continue;
    }

    if (AI->getAllocatedType()->isPointerTy()) {
      FieldSet.insert(AI);
    } else if (AI->getAllocatedType()->isStructTy()) {
      assert(AllocaData.StructLayoutGCPtrMap.count(AI) &&
             "StructLayoutGCPtrMap lacks V information.");
      // Directly record struct instead of recording its field, which avoids
      // oprands expansion.
      if (Structs.contains(Base)) {
        FieldSet.insert(AI);
        continue;
      }

      assert(Offset >= 0 && "FieldInfos offset error.");
      assert(AllocaData.StructLayoutGCPtrMap[AI][Offset] &&
             "FieldInfos contains incorrect value.");

      Value *Int8Ptr = Builder.CreateBitCast(Base, PointerType::get(Builder.getContext(), 0));
      if (Int8Ptr != Base)
        cast<Instruction>(Int8Ptr)->setMetadata(
            "noreloc", MDNode::get(Builder.getContext(), {}));
      Value *GEP = Builder.CreateGEP(Builder.getInt8Ty(), Int8Ptr,
                                     Builder.getInt64(Offset), "field", true);
      FieldSet.insert(GEP);
    } else {
      checkFailed("Unexpected type in insertGEPForField", AI);
    }
  }
}

void LivenessData::findLiveReferences(
    MutableArrayRef<SafepointRecord> Records) {
  for (size_t i = 0; i < Records.size(); i++) {
    // The stack check function does not need to compute the GC pointer.
    Function *Callee = ToUpdate[i]->getCalledFunction();
    if (Callee && Callee->isCangjieStackCheck()) {
      Records[i].isCJStackCheck = true;
      break;
    }
  }

  computeGCFieldLiveness(Records);
  computeGCPtrLiveness(Records);
}

void LivenessData::recomputeLiveInValues(CallBase *Call, SafepointRecord &Info,
                                         PointerToBaseTy &PointerToBase) {
  LiveSetTy Updated;
  GCLA->findLiveSetAtInst(Call, Updated);

  // We may have base pointers which are now live that weren't before.  We
  // need to update the PointerToBase structure to reflect this.
  for (auto V : Updated)
    PointerToBase.insert({V, V});

  Info.LiveSet = Updated;

  for (auto V : Updated) {
    // Record SSA values remain gc-live roots, but have no alloca base to
    // contribute to struct-live. Pointer vectors keep their own base analysis.
    if (V->getType()->isStructTy())
      continue;

    // Records them whose base is alloca contained gcptr.
    SetVector<Value *> AllocaSet;
    findAllocaInsts(V, AllocaSet);
    if (!AllocaSet.empty()) {
      Info.FieldSet.insert(AllocaSet.begin(), AllocaSet.end());
    }
  }
}

/// Given an updated version of the dataflow liveness results, update the
/// liveset and base pointer maps for the call site CS.
void LivenessData::recomputeLiveInValues(
    MutableArrayRef<SafepointRecord> Records, PointerToBaseTy &PointerToBase) {
  GCLA->computeLiveness();
  for (size_t i = 0; i < Records.size(); i++) {
    // The stack check function does not need to compute the GC pointer.
    if (Records[i].isCJStackCheck)
      continue;

    SafepointRecord &info = Records[i];
    recomputeLiveInValues(ToUpdate[i], info, PointerToBase);
  }
  deleteGCLA();
}

// Sink the entry-block zero initializer of a struct alloca to the nearest
// common dominator of its other uses.
//
// The frontend zeroes every struct alloca in the entry block.  When the only
// other uses of the alloca sit on a cold path (for example the String that an
// sret call materialises for an exception message), struct liveness treats
// the call argument as a use and keeps the slot "struct-live" back to the
// entry, so the entry safepoint poll reports it and the hot path pays for the
// zeroing store.
//
// Moving the zero stores is safe when:
//  - the initializers are non-volatile zero stores or zero memsets in the
//    entry block and every other use of the alloca is outside the entry block,
//    so no use can observe the slot before the stores run;
//  - these writes define every GC field for struct liveness;
//  - every use is reached through bitcast/GEP only and the address is never
//    stored, merged by a phi/select or cast to another address space, so all
//    reads and writes of the slot are visible here;
//  - the target block dominates every use, is not an EH pad and is not part
//    of a cycle, so it runs at most once per call, before any use, exactly
//    like the entry block did.
// Struct liveness is computed after this rewrite.  On every path from the
// entry to a use the moved stores now define the slot first, so no safepoint
// before them can report it, and every safepoint after them sees zeroed or
// validly stored reference fields.
static void sinkEntryStructInitializers(Function &F, DominatorTree &DT,
                                        AllocaAnalysisData &AllocaData) {
  BasicBlock &Entry = F.getEntryBlock();
  const DataLayout &DL = F.getParent()->getDataLayout();
  const unsigned PtrSize = DL.getPointerSize(1);
  StructLiveAnalysis DefAnalysis(F, DT, AllocaData);
  for (Value *V : AllocaData.Structs) {
    auto *AI = dyn_cast<AllocaInst>(V);
    if (!AI || AI->isArrayAllocation() || AI->getParent() != &Entry ||
        AllocaData.LargeStructs.count(AI))
      continue;

    SmallVector<Instruction *, 4> Inits;
    SmallVector<Instruction *, 8> Uses;
    SmallVector<Value *, 8> WorkList{AI};
    SmallPtrSet<Value *, 8> Visited;
    bool Bail = false;
    while (!WorkList.empty() && !Bail) {
      Value *Ptr = WorkList.pop_back_val();
      if (!Visited.insert(Ptr).second)
        continue;
      for (User *U : Ptr->users()) {
        auto *I = dyn_cast<Instruction>(U);
        if (!I) {
          Bail = true;
          break;
        }
        if (isa<BitCastInst>(I) ||
            (isa<GetElementPtrInst>(I) &&
             cast<GetElementPtrInst>(I)->getPointerOperand() == Ptr)) {
          WorkList.push_back(I);
          continue;
        }
        if (auto *SI = dyn_cast<StoreInst>(I)) {
          if (SI->getValueOperand() == Ptr || !SI->isSimple()) {
            Bail = true;
            break;
          }
          auto *C = dyn_cast<Constant>(SI->getValueOperand());
          if (SI->getParent() == &Entry && C && C->isNullValue())
            Inits.push_back(SI);
          else
            Uses.push_back(SI);
          continue;
        }
        if (isa<LoadInst>(I)) {
          if (!cast<LoadInst>(I)->isSimple()) {
            Bail = true;
            break;
          }
          Uses.push_back(I);
          continue;
        }
        if (auto *CB = dyn_cast<CallBase>(I)) {
          if (isa<DbgInfoIntrinsic>(CB))
            continue;
          Intrinsic::ID IID = CB->getIntrinsicID();
          if (IID == Intrinsic::lifetime_start ||
              IID == Intrinsic::lifetime_end) {
            Bail = true;
            break;
          }
          if (isa<CallInst>(CB) && IID == Intrinsic::memset &&
              CB->getArgOperand(0) == Ptr && CB->getParent() == &Entry) {
            auto *Val = dyn_cast<ConstantInt>(CB->getArgOperand(1));
            auto *Vol = dyn_cast<ConstantInt>(CB->getArgOperand(3));
            if (Val && Val->isZero() && Vol && Vol->isZero() &&
                isa<ConstantInt>(CB->getArgOperand(2))) {
              Inits.push_back(CB);
              continue;
            }
          }
          Uses.push_back(CB);
          continue;
        }
        // PHI, select, addrspacecast, ptrtoint and anything else.
        Bail = true;
        break;
      }
    }
    if (Bail || Inits.empty() || Uses.empty())
      continue;

    // Count only definitions the liveness visitors actually emit. For memset
    // also require the write to include the entire pointer, not just its start.
    SmallDenseSet<int64_t, 8> CoveredGCOffsets;
    const auto &GCPtrMap = AllocaData.StructLayoutGCPtrMap[AI];
    for (Instruction *Init : Inits) {
      auto Write = getGCWrite(*Init, DL, /*RequireZero=*/true);
      if (!Write || Write->AI != AI) {
        Bail = true;
        break;
      }
      SetVector<FieldInfo *> Defs, UsesIgnored;
      DefAnalysis.hasMemoryDefineOrUseValue(Init, Defs, UsesIgnored);
      for (FieldInfo *Field : Defs) {
        uint64_t GCOff = Field->Offset;
        if (Field->V == AI && GCPtrMap.lookup(GCOff) &&
            Write->covers(GCOff, PtrSize))
          CoveredGCOffsets.insert(GCOff);
      }
    }
    if (Bail || CoveredGCOffsets.empty() ||
        CoveredGCOffsets.size() != AllocaData.StructGCFieldNum[AI])
      continue;

    BasicBlock *Target = nullptr;
    for (Instruction *Use : Uses) {
      BasicBlock *BB = Use->getParent();
      if (BB == &Entry || !DT.isReachableFromEntry(BB)) {
        Target = nullptr;
        break;
      }
      Target = Target ? DT.findNearestCommonDominator(Target, BB) : BB;
    }
    if (!Target || Target == &Entry || Target->isEHPad())
      continue;
    // The target must execute at most once per invocation; otherwise the moved
    // stores would overwrite a value written in a previous iteration.
    bool InCycle = false;
    for (BasicBlock *Succ : successors(Target)) {
      if (isPotentiallyReachable(Succ, Target, nullptr, &DT)) {
        InCycle = true;
        break;
      }
    }
    if (InCycle)
      continue;

    SmallPtrSet<Instruction *, 8> UseSet(Uses.begin(), Uses.end());
    Instruction *InsertPt = Target->getTerminator();
    for (Instruction &I : make_range(Target->getFirstInsertionPt(),
                                     Target->end())) {
      if (UseSet.count(&I)) {
        InsertPt = &I;
        break;
      }
    }
    for (Instruction *Init : Inits)
      Init->moveBefore(InsertPt->getIterator());
  }
}

void LivenessData::computeGCFieldLiveness(
    MutableArrayRef<SafepointRecord> Records) {
  // Only at O2: cjdb at O0 expects the frontend initializer in the entry.
  if (OptLevel == 2)
    sinkEntryStructInitializers(F, DT, AllocaData);

  StructLiveAnalysis StructLA(F, DT, AllocaData);

  StructLA.computeStackPointeeStates();

  // Initialize stack roots before computing the definitions that kill liveness.
  StructLA.insertMemsetForStackStructs();

  StructLA.computeLiveness();

  for (size_t i = 0; i < Records.size(); i++) {
    // The stack check function does not need to compute the GC pointer.
    if (Records[i].isCJStackCheck)
      continue;

    /// Records the [base+offset] format of the live gc fields.
    StructLiveSetTy FieldLives;
    StructLA.analyzeParsePointLiveness(ToUpdate[i], FieldLives);

    // If phi and select exist, delete them and record their alloca SSAs.
    StructLA.legalizeMemoryValueSet(FieldLives);

    // The runtime stops at a stack address held in a stack field.  Explicitly
    // report the fields of the stack object it points to.
    StructLA.expandStackPointees(ToUpdate[i], FieldLives);

    // Generate the SSA value of `gep a + x` for each struct field.
    StructLA.insertGEPForField(ToUpdate[i], FieldLives, Records[i].FieldSet);
  }

  // Eliminate dead cjmemset. Only works at O2, because cjdb needs it at O0.
  if (OptLevel == 2) {
    eliminateDeadMemset(F, AllocaData, StructLA.InsertedMemset,
                        StructLA.StackPointeeObjects);
  }
}

void LivenessData::computeGCPtrLiveness(
    MutableArrayRef<SafepointRecord> Records) {
  GCLA->computeLiveness();

  for (size_t i = 0; i < Records.size(); i++) {
    // The stack check function does not need to compute the GC pointer.
    if (Records[i].isCJStackCheck)
      continue;

    GCLA->analyzeParsePointLiveness(ToUpdate[i], Records[i].LiveSet);
  }
}
