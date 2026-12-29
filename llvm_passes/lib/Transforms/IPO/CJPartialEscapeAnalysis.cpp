//===- CJPartialEscapeAnalysis.cpp - escape analysis for Cangjie ----------===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// This file implements escape analysis, and trans non-escape object from heap
// to stack if possible.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/IPO/CJPartialEscapeAnalysis.h"
#include "cjcj/CJSupport.h"

#include <limits>
#include <optional>
#include "queue"
#include "llvm/Analysis/Loads.h"
#include "llvm/ADT/BitVector.h"
#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/DenseSet.h"
#include "llvm/ADT/STLExtras.h"
#include "llvm/ADT/SmallBitVector.h"
#include "llvm/ADT/SmallSet.h"
#include "llvm/ADT/Statistic.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Analysis/CGSCCPassManager.h"
#include "llvm/Analysis/CallGraph.h"
#include "llvm/Analysis/CallGraphSCCPass.h"
#include "llvm/Analysis/DomTreeUpdater.h"
#include "llvm/Analysis/LazyCallGraph.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/Analysis/TargetTransformInfo.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/CJIntrinsics.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/EHPersonalities.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/InstVisitor.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/Operator.h"
#include "llvm/IR/ProfDataUtils.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/Transforms/Scalar.h"
#include "cjcj/Transforms/Scalar/CJFillMetadata.h"
#include "llvm/Transforms/Utils/CallGraphUpdater.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/Local.h"
#include "llvm/Transforms/Utils/PromoteMemToReg.h"

#include <algorithm>

#define DEBUG_TYPE "escape-analysis"
using namespace llvm;

constexpr int alignEight = 8;

// Maximum depth of the cumulative-offset path carried by spreadMemEscape.
// Deeper propagations are collapsed to the escape-all offset (-1), which
// bounds the number of distinct (node, Offsets) states
constexpr unsigned MaxSpreadDepth = 16;

// Maximum meaningful field offset for a MemPtr. Offsets are collapsed to
// the unique escape-all value -1, keeping the number of distinct
// (node, offset) propagation states bounded.
constexpr int MaxSpreadOffset = 4096;

// Effective offset bound: once per-object sizes are computed, use the tighter
// of the object-size-aware upper bound (max object size among this analysis'
// GCNews; offsets beyond it cannot be legitimate field offsets) and the static
// MaxSpreadOffset fallback. Before that (during initialize) MaxObjSize is
// still being accumulated, so keep the bound stable at MaxSpreadOffset.
static unsigned getSpreadOffsetBound(const CJEscapeAnalysis &EA) {
  if (!EA.MaxObjSizeComputed)
    return MaxSpreadOffset;
  if (EA.MaxObjSize != 0 &&
      EA.MaxObjSize < static_cast<unsigned>(MaxSpreadOffset))
    return EA.MaxObjSize;
  return MaxSpreadOffset;
}
enum InitializeState : unsigned { NotInitialize, Initializing, Initialized };
static cl::opt<unsigned> CJMaxStackObject("cj-max-stack-obj", cl::Hidden,
                                          cl::init(1024));
static cl::opt<unsigned> CJPEAMaxBlocks(
    "cj-pea-max-blocks", cl::Hidden, cl::init(4096),
    cl::desc("Maximum blocks per function for CJ partial escape analysis"));
static cl::opt<unsigned> CJPEAMaxLivenessFacts(
    "cj-pea-max-liveness-facts", cl::Hidden, cl::init(1U << 18),
    cl::desc("Maximum local and incoming CJ PEA definitions per function"));
STATISTIC(NumPEALivenessBailouts, "Functions exceeding the CJ PEA liveness budget");

namespace llvm {
cl::opt<bool> CJDisablePEA("cj-disable-partial-ea",
                                  cl::Hidden, cl::init(false));

GlobalVariable *getNewKlass(CallBase *I) {
  if (I->arg_empty())
    return nullptr;
  GlobalVariable *Klass =
      dyn_cast<GlobalVariable>(I->getArgOperand(0)->stripPointerCasts());
  if (Klass && (Klass->getMetadata("RelatedType") != 0)) {
    return Klass;
  }
  return nullptr;
}

static bool isWasmModule(const Module &M) {
  return Triple(M.getTargetTriple()).isWasm();
}

static bool isWasm32Module(const Module &M) {
  return Triple(M.getTargetTriple()).getArch() == Triple::wasm32;
}

static uint32_t getObjectHeadSize(const Module &M) {
  // On wasm32 the four-byte TypeInfo pointer is followed by a header word.
  if (isWasm32Module(M))
    return 8;
  if (isWasmModule(M))
    return M.getDataLayout().getPointerSize(0);
  return ObjectHeadSize;
}

// The stack object itself is at least 8-byte aligned, so the payload (and the
// array length) right after the header is only guaranteed to be aligned to the
// header size.
static Align getPayloadAlign(const Module &M) {
  return commonAlignment(Align(alignEight), getObjectHeadSize(M));
}

// A reference slot inside the payload is pointer sized and pointer aligned
// relative to the payload start: 4 on ARM32 and wasm32, 8 on 64-bit targets.
static Align getRefSlotAlign(const Module &M) {
  return commonAlignment(getPayloadAlign(M),
                         M.getDataLayout().getPointerSize(0));
}

static uint32_t getArrayHeadSize(const Module &M) {
  if (!isWasmModule(M))
    return ArrayHeadSize;
  return getObjectHeadSize(M) + sizeof(uint64_t);
}

// A native stack object is the natural {TypeInfo*, Layout} struct (see
// getObjAllocaType), while the code addresses the payload at the native
// header size (+8) and expects AllocaSize bytes. On ARM32 a layout whose
// members are at most 4-byte aligned puts the natural payload at +4 and the
// struct is 4 bytes short, so such an object cannot stand in for the heap
// object: keep it on the heap. 64-bit pointers and 8-byte aligned layouts
// always fit. Wasm uses its own padded layout.
static bool nativeStackLayoutFits(const Module &M, Type *LayoutType,
                                  uint64_t AllocaSize) {
  if (isWasmModule(M))
    return true;
  LLVMContext &C = M.getContext();
  StructType *Natural =
      StructType::get(C, {PointerType::get(C, 0), LayoutType});
  const StructLayout *SL = M.getDataLayout().getStructLayout(Natural);
  return SL->getElementOffset(1) >= ObjectHeadSize &&
         SL->getSizeInBytes() >= AllocaSize;
}

// Return true if every byte cleared by createAllocaInst's payload memset is
// overwritten by simple stores in NewObj's block before any instruction that
// may read memory, call, or leak the object. Such an object never observes
// the contents of a previous loop iteration, so its zeroing can stay hoisted
// to the loop preheader even when a callee may have modified its fields: no
// safepoint and no read can see a payload byte that was not rewritten in the
// current iteration.
static bool isPayloadFullyReinitialized(CallBase *NewObj, uint32_t AllocaSize) {
  Function *Callee = NewObj->getCalledFunction();
  if (!Callee || Callee->getName() != "CJ_MCC_NewObject")
    return false;
  Module &M = *NewObj->getModule();
  const DataLayout &DL = M.getDataLayout();
  const uint64_t Head = getObjectHeadSize(M);
  if (AllocaSize <= Head)
    return false;
  // A nocapture borrower can still access padding through a byte pointer.
  BitVector Pending(AllocaSize - Head, true);
  auto IsDerivedFromObj = [NewObj](const Value *V) {
    if (!V->getType()->isPtrOrPtrVectorTy())
      return false;
    SmallVector<const Value *, 4> Objs;
    getUnderlyingObjects(V, Objs, nullptr, 0);
    return llvm::any_of(Objs, [NewObj](const Value *O) {
      return O == NewObj ||
             (!isa<Constant>(O) && !isa<Argument>(O) && !isa<CallBase>(O) &&
              !isa<LoadInst>(O) && !isa<AllocaInst>(O));
    });
  };
  for (Instruction *I = NewObj->getNextNode(); I; I = I->getNextNode()) {
    if (isa<DbgInfoIntrinsic>(I))
      continue;
    if (auto *SI = dyn_cast<StoreInst>(I)) {
      if (!SI->isSimple() || IsDerivedFromObj(SI->getValueOperand()))
        return false;
      Value *Ptr = SI->getPointerOperand();
      APInt Off(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
      const Value *Base = Ptr->stripAndAccumulateConstantOffsets(
          DL, Off, /*AllowNonInbounds=*/true);
      if (Base != NewObj) {
        // A store through an unknown pointer cannot read the object.
        if (IsDerivedFromObj(Ptr))
          return false;
        continue;
      }
      Type *Ty = SI->getValueOperand()->getType();
      // Aggregate stores need not initialize their internal padding.
      if (Ty->isAggregateType() || isa<ScalableVectorType>(Ty) ||
          !DL.typeSizeEqualsStoreSize(Ty))
        return false;
      uint64_t Size = DL.getTypeStoreSize(Ty).getFixedValue();
      if (Off.isNegative() || Off.ugt(AllocaSize) || Off.getZExtValue() < Head ||
          Size > AllocaSize - Off.getZExtValue())
        return false;
      uint64_t Begin = Off.getZExtValue() - Head;
      Pending.reset(Begin, Begin + Size);
      if (Pending.none())
        return true;
      continue;
    }
    if (I->isTerminator() || I->mayReadOrWriteMemory() ||
        I->mayHaveSideEffects() || isa<CallBase>(I) || isa<PHINode>(I))
      return false;
  }
  return false;
}

void setEscapeMeta(Instruction *I) {
  assert(isa<AllocaInst>(I) && "Only add meta for alloca inst.");
  I->setMetadata("ea_val", MDNode::get(I->getContext(), {}));
}

// Loop depth at which the pointer produced by I lives. A loop-header PHI holds
// a value from the previous iteration, so it outlives the iteration that is
// executing and belongs to the enclosing depth. An allocation inside the loop
// that reaches it needs distinct storage per iteration and must not share the
// single alloca hoisted to the loop preheader.
static unsigned getPointerLoopDepth(const Instruction *I, const LoopInfo &LI) {
  const BasicBlock *BB = I->getParent();
  unsigned Depth = LI.getLoopDepth(BB);
  if (Depth != 0 && isa<PHINode>(I) && LI.isLoopHeader(BB))
    --Depth;
  return Depth;
}

Type *getAllocaType(GlobalVariable *Klass, bool &HasRef, uint32_t &AS,
                    Instruction *Val) {
  Module *M = Klass->getParent();
  LLVMContext &C = M->getContext();
  StructType *ST = getTypeLayoutType(Klass);
  if (!ST || !ST->isSized())
    return nullptr;
  const DataLayout &DL = M->getDataLayout();
  uint32_t ObjSize =
      static_cast<unsigned>(DL.getTypeAllocSize(ST).getFixedValue());
  // Struct Body is null
  const uint32_t ObjHead = getObjectHeadSize(*M);
  if (ObjSize == 0) {
    AS = ObjHead;
    HasRef = false;
    if (!nativeStackLayoutFits(*M, ST, AS)) {
      return nullptr; // natural stack layout shorter than the native header
    }
    return ST;
  }
  // none-array type
  StructType *ArrayBaseType = dyn_cast<StructType>(ST->getElementType(0));
  if (!ArrayBaseType || ArrayBaseType->getName() != "ArrayBase") {
    ObjSize += ObjHead;
    ObjSize = (ObjSize + 7) & (~(7)); // 8 bytes alignment
    AS = ObjSize;
    if (AS > CJMaxStackObject) {
      return nullptr; // obj size too large
    }
    HasRef = containsGCPtrType(ST);
    if (!nativeStackLayoutFits(*M, ST, AS)) {
      return nullptr; // natural payload before the native header end
    }
    return ST;
  }
  Value *Size = Val->getOperand(1);
  uint64_t ArraySize = 0;
  if (auto ConstantSize = dyn_cast<ConstantInt>(Size)) {
    ArraySize = ConstantSize->getZExtValue();
  } else {
    return nullptr; // unknown array size
  }

  Type *ElementType =
      dyn_cast<ArrayType>(ST->getElementType(1))->getElementType();
  unsigned ElementSize =
      static_cast<unsigned>(DL.getTypeAllocSize(ElementType).getFixedValue());
  // ElemSize may be 0, when that is RawArray<Unit>.ti and Unit.type is {}.
  if (ElementSize && ArraySize >= CJMaxStackObject / ElementSize)
    return nullptr; // array size too large
  AS = ArraySize * ElementSize + getArrayHeadSize(*M);

  if (ArraySize != 0) {
    HasRef = containsGCPtrType(ElementType);
  }
  SmallVector<Type *, 4> ElementTypes;
  ElementTypes.push_back(ArrayBaseType);
  ElementTypes.push_back(ArrayType::get(ElementType, ArraySize));
  StructType *ArrayLayout = StructType::get(C, ElementTypes);
  if (!nativeStackLayoutFits(*M, ArrayLayout, AS)) {
    return nullptr; // natural payload before the native header end
  }
  return ArrayLayout;
}

// NEW func which can rewrite.
bool isRewriteableCangjieMallocFunc(Function *F) {
  auto FuncName = F->getName();
  if (FuncName.starts_with("CJ_MCC_NewObject") ||
      FuncName.starts_with("CJ_MCC_NewArray") ||
      FuncName.starts_with("CJ_MCC_NewObjArray")) {
    return true;
  }
  return false;
}

static bool isFinalizableAllocation(GlobalVariable *Klass) {
  if (Klass->hasAttribute("HasFinalizer"))
    return true;
  if (!Klass->hasInitializer())
    return false;
  Constant *Flags = Klass->getInitializer()->getAggregateElement(CIT_FLAG);
  return cast<ConstantInt>(Flags)->getZExtValue() & TF_HAS_FINALIZER;
}

class NonEscapeRewriter : public InstVisitor<NonEscapeRewriter> {
  friend class InstVisitor<NonEscapeRewriter>;

public:
  NonEscapeRewriter(CallGraphUpdater *CGUpdater, Module *M,
                    CJEscapeAnalysis::PhiRewriteMap &RewritePhiIncoming)
      : CGUpdater(CGUpdater), M(M), RewritePhiIncoming(RewritePhiIncoming) {
    CJMemset = Intrinsic::getOrInsertDeclaration(
        M, Intrinsic::cj_memset,
        {PointerType::get(M->getContext(), 0)});
  }

  void rewrite(Instruction *Old, BasicBlock *NewInstInsertBB,
               bool RefreshHeader = false) {
    OldInst = Old;
    Visited.clear();
    createNewAllocaInst(NewInstInsertBB, RefreshHeader);
    rewriteNewInst();
  }

  bool handleStructAS1Cast(AllocaInst *Old) {
    NewInst = Old;
    rewriteNewInst();
    return true;
  }

  void setStructAS1Flag() {
    StructAS1Replace = true;
  }

private:
  void eraseInstr(Instruction *I) {
    Visited.remove(I);
    I->eraseFromParent();
  }
  void enqueueUsers(Instruction &I) {
    for (Use &U : I.uses()) {
      if (Visited.insert(U.getUser())) {
        Queue.push_back(dyn_cast<Instruction>(U.getUser()));
      }
    }
  }

  void rewriteNewInst() {
    enqueueUsers(*NewInst);
    LLVM_DEBUG(dbgs() << "begin rewrite Inst:" << *NewInst << "\n");
    while (!Queue.empty()) {
      Instruction *I = Queue.pop_back_val();
      visit(I);
    }
  }

  void visitInstruction([[maybe_unused]] Instruction &I) {
    LLVM_DEBUG(dbgs() << "rewrite path:" << I << "\n");
  }

  void visitPHINode(PHINode &PN) {
    if (RewritePhiIncoming[&PN].insert(NewInst)) {
      Visited.remove(&PN);
    }
    if (RewritePhiIncoming[&PN].size() == PN.getNumIncomingValues()) {
      enqueueUsers(PN);
    } else {
      removeInvariantLoad(&PN);
    }
  }

  void visitSelectInst(SelectInst &SI) {
    RewriteSIIncoming[&SI].insert(NewInst);
    // 2: select inst incoming size.
    if (RewriteSIIncoming[&SI].size() == 2) {
      enqueueUsers(SI);
    } else {
      removeInvariantLoad(&SI);
    }
  }

  void visitAddrSpaceCastInst(AddrSpaceCastInst &ASC) { enqueueUsers(ASC); }

  void visitBitCastInst(BitCastInst &BC) { enqueueUsers(BC); }

  void visitGetElementPtrInst(GetElementPtrInst &GEPI) { enqueueUsers(GEPI); }

  void visitLoadInst(LoadInst &LI) {
    removeInvariantLoad(&LI);
    if (!isGCPointerType(LI.getOperand(0)->getType())) {
      return;
    }
    IRBuilder<> Builder(&LI);
    Value *AS1ToAS0 =
        Builder.CreateAddrSpaceCast(LI.getOperand(0), Builder.getPtrTy());
    Instruction *Load = new LoadInst(LI.getType(), AS1ToAS0, "", false,
                                     LI.getAlign(), LI.getIterator());
    LI.replaceAllUsesWith(Load);
    Load->setDebugLoc(LI.getDebugLoc());
    eraseInstr(&LI);
  }

  // Specifically for typeinfo load, since store typeinfo and new object are no
  // longer "atomic", it is possible for load to occur before store.
  void removeInvariantLoad(Instruction *I) {
    if (!(isa<PHINode>(I) || isa<LoadInst>(I) || isa<SelectInst>(I)))
      return;
    const unsigned FinalKind = I->getContext().getMDKindID("cj.final");
    if (isa<LoadInst>(I)) {
      I->setMetadata(LLVMContext::MD_invariant_load, nullptr);
      I->setMetadata(FinalKind, nullptr);
      return;
    }
    SmallVector<User *, 4> Worklist = {I->user_begin(), I->user_end()};
    SetVector<User *> Visited;
    while (!Worklist.empty()) {
      User *U = Worklist.pop_back_val();
      if (!Visited.insert(U))
        continue;
      Instruction *UI = cast<Instruction>(U);
      switch (UI->getOpcode()) {
      default:
        break;
      case Instruction::AddrSpaceCast:
      case Instruction::BitCast:
      case Instruction::PHI:
      case Instruction::Select:
      case Instruction::IntToPtr:
      case Instruction::PtrToInt:
      case Instruction::GetElementPtr:
        Worklist.append(U->user_begin(), U->user_end());
        break;
      case Instruction::Load:
        if (UI->hasMetadata(LLVMContext::MD_invariant_load))
          UI->setMetadata(LLVMContext::MD_invariant_load, nullptr);
        if (UI->getMetadata(FinalKind))
          UI->setMetadata(FinalKind, nullptr);
        break;
      }
    }
  }

  // Alignment that may be promised for a struct/array copy operand. On 64-bit
  // native targets the 8-byte header makes 8 the existing contract. On wasm32
  // the payload starts at byte 8 and the array elements at byte 16. Derive
  // alignment from the constant offset to the stack object, or else
  // from what is known about the pointer (byte-sized fields may be at any
  // offset).
  Align getAccessAlign(Value *Ptr, Instruction &CxtI) {
    const DataLayout &DL = M->getDataLayout();
    if (!isWasmModule(*M)) {
      return Align(alignEight);
    }
    APInt Off(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
    const Value *Base = Ptr->stripAndAccumulateConstantOffsets(
        DL, Off, /*AllowNonInbounds=*/true);
    if (const auto *AI = dyn_cast<AllocaInst>(Base)) {
      return commonAlignment(AI->getAlign(),
                             static_cast<uint64_t>(Off.getSExtValue()));
    }
    return getKnownAlignment(Ptr, DL, &CxtI);
  }

  bool canReplaceBarrierCall(CallInst &CI, unsigned Arg) {
    Value *Val = findMemoryBasePointer(CI.getArgOperand(Arg));
    if (PHINode *PN = dyn_cast<PHINode>(Val)) {
      return RewritePhiIncoming.count(PN) &&
             (RewritePhiIncoming[PN].size() == PN->getNumIncomingValues());
    } else if (SelectInst *SI = dyn_cast<SelectInst>(Val)) {
      // 2: select inst incoming size
      return RewriteSIIncoming.count(SI) && (RewriteSIIncoming[SI].size() == 2);
    }
    return Val == NewInst;
  }

  bool isArrayCopyAllAlloca(CallInst &CI) {
    if (RewriteArrayCopy[&CI].insert(NewInst)) {
      Visited.remove(&CI);
    }
    // 2: all the ptr operand of array copy is not escape
    if (RewriteArrayCopy[&CI].size() == 2) {
      return false;
    }
    return true;
  }

  void visitCallInst(CallInst &CI) {
    if (CI.isTailCall())
      CI.setTailCall(false);

    if (const Function *F = CI.getCalledFunction()) {
      Instruction *NewInst = nullptr;
      Value *AS1ToAS0 = nullptr;
      IRBuilder<> Builder(&CI);
      switch (F->getIntrinsicID()) {
      default:
        return;
      case Intrinsic::cj_gcwrite_ref:
        if (!canReplaceBarrierCall(CI, 1)) {
          return;
        }
        // 2: value operands number
        AS1ToAS0 = Builder.CreateAddrSpaceCast(CI.getArgOperand(2),
                                               Builder.getPtrTy());
        NewInst = new StoreInst(CI.getArgOperand(0), AS1ToAS0, false,
                                getRefSlotAlign(*M), CI.getIterator());
        break;
      case Intrinsic::cj_gcread_ref:
        if (!canReplaceBarrierCall(CI, 0)) {
          return;
        }
        // 2: value operands number
        AS1ToAS0 = Builder.CreateAddrSpaceCast(CI.getArgOperand(1),
                                               Builder.getPtrTy());
        NewInst = new LoadInst(CI.getType(), AS1ToAS0, "", false,
                               getRefSlotAlign(*M), CI.getIterator());
        break;
      case Intrinsic::cj_gcwrite_struct:
        if (!canReplaceBarrierCall(CI, 0)) {
          return;
        }
        // 1: pointer operands number
        // 2: value operands number
        // 3: size info
        NewInst = Builder.CreateMemCpy(
            CI.getArgOperand(1), getAccessAlign(CI.getArgOperand(1), CI),
            CI.getArgOperand(2), getAccessAlign(CI.getArgOperand(2), CI),
            CI.getArgOperand(3));
        break;
      case Intrinsic::cj_gcread_struct:
        if (!canReplaceBarrierCall(CI, 1)) {
          return;
        }
        // 0: pointer operands number
        // 2: value operands number
        // 3: size info
        NewInst = Builder.CreateMemCpy(
            CI.getArgOperand(0), getAccessAlign(CI.getArgOperand(0), CI),
            CI.getArgOperand(2), getAccessAlign(CI.getArgOperand(2), CI),
            CI.getArgOperand(3));
        break;
      case Intrinsic::cj_array_copy_ref:
      case Intrinsic::cj_array_copy_struct:
        Type *BaseType = findMemoryBasePointer(CI.getArgOperand(0))->getType();
        if (isArrayCopyAllAlloca(CI) ||
            (StructAS1Replace && isGCPointerType(BaseType)) ||
            !canReplaceBarrierCall(CI, 0)) {
          return;
        }
        NewInst = Builder.CreateMemMove(
            CI.getArgOperand(1), getAccessAlign(CI.getArgOperand(1), CI),
            CI.getArgOperand(3), getAccessAlign(CI.getArgOperand(3), CI),
            CI.getArgOperand(4));
        break;
      }
      CI.replaceAllUsesWith(NewInst);
      NewInst->setDebugLoc(CI.getDebugLoc());
      eraseInstr(&CI);
    }
  }

  // The stack copy must use the heap object layout: the payload starts at the
  // object header size and the object occupies AllocaSize, a multiple of the
  // 8-byte object granule. Native targets keep the natural {TypeInfo*, Layout}
  // struct; getAllocaType keeps an object on the heap when that struct puts
  // the payload before the 8-byte native header end or is smaller than
  // AllocaSize (ARM32 layouts without 8-byte aligned members). On Wasm,
  // pack and tail-pad layouts that would otherwise violate the heap layout.
  Type *getObjAllocaType(Type *LayoutType) {
    LLVMContext &C = M->getContext();
    const DataLayout &DL = M->getDataLayout();
    Type *HeaderType = PointerType::get(C, 0);
    SmallVector<Type *, 3> Elems{HeaderType};
    if (isWasm32Module(*M))
      Elems.push_back(Type::getInt32Ty(C));
    unsigned LayoutIndex = Elems.size();
    Elems.push_back(LayoutType);
    StructType *Natural = StructType::get(C, Elems);
    if (!isWasmModule(*M)) {
      return Natural;
    }
    const uint64_t Head = getObjectHeadSize(*M);
    const uint64_t Size =
        alignTo(Head + DL.getTypeAllocSize(LayoutType).getFixedValue(), 8);
    const StructLayout *SL = DL.getStructLayout(Natural);
    if (SL->getElementOffset(LayoutIndex) == Head &&
        SL->getSizeInBytes() == Size) {
      return Natural;
    }
    const uint64_t Unpadded =
        Head + DL.getTypeAllocSize(LayoutType).getFixedValue();
    if (Size != Unpadded) {
      Elems.push_back(ArrayType::get(Type::getInt8Ty(C), Size - Unpadded));
    }
    return StructType::get(C, Elems, /*isPacked=*/true);
  }

  void createAllocaInst(IRBuilder<> &IRB, bool IsArray, CallBase *I) {
    BasicBlock *EntryBB = &I->getParent()->getParent()->getEntryBlock();
    auto InsertPos = EntryBB->getFirstInsertionPt();
    InsertPos.setHeadBit(false); // Keep the alloca after leading debug records.
    const DebugLoc &CurDbg = OldInst->getDebugLoc();
    const DataLayout &DL = M->getDataLayout();
    Align ObjAlign = std::max(Align(8), DL.getPrefTypeAlign(AllocaType));
    const Function *F = I->getFunction();
    if (F && (F->hasFnAttribute("no-realign-stack") || F->hasCangjieGC()))
      if (MaybeAlign StackAlign = DL.getStackAlignment())
        ObjAlign = std::max(ObjAlign, *StackAlign);
    NewInst = new AllocaInst(getObjAllocaType(AllocaType), 0, nullptr,
                             ObjAlign, "", InsertPos);
    uint32_t MemSetSize = AllocaSize - getObjectHeadSize(*M);
    if (IsArray) {
      SmallVector<Value *, 2> GEPIndices;
      GEPIndices.push_back(IRB.getInt32(0));
      GEPIndices.push_back(IRB.getInt32(isWasm32Module(*M) ? 2 : 1));
      auto *SizeP = IRB.CreateInBoundsGEP(NewInst->getAllocatedType(), NewInst,
                                         GEPIndices);
      SmallVector<Value *, 2> GEPSizeIndices;
      GEPSizeIndices.push_back(IRB.getInt32(0));
      GEPSizeIndices.push_back(IRB.getInt32(0));
      GEPSizeIndices.push_back(IRB.getInt32(0));
      Type *SizePType = GetElementPtrInst::getIndexedType(
          NewInst->getAllocatedType(), GEPIndices);
      auto *SizeP64 = IRB.CreateInBoundsGEP(SizePType, SizeP, GEPSizeIndices);
      // The length follows the 8-byte wasm32 object header.
      IRB.CreateAlignedStore(I->getOperand(1), SizeP64,
                             getPayloadAlign(*M)); // store array size
      MemSetSize = AllocaSize - getArrayHeadSize(*M);
    }
    NewInst->setDebugLoc(CurDbg);
    setEscapeMeta(NewInst);
    Type *PI8Ty = PointerType::get(I->getContext(), 0);
    Value *PI = IRB.CreateBitCast(NewInst, PI8Ty);
    IRB.CreateStore(I->getOperand(0), PI);
    if (isWasm32Module(*M))
      IRB.CreateStore(IRB.getInt32(0),
                      IRB.CreateStructGEP(NewInst->getAllocatedType(), NewInst,
                                          1));
    if (MemSetSize == 0) {
      return;
    }
    // The cleared payload starts after the (array) header; address it in
    // bytes so that the offset does not depend on the pointer width.
    Value *ObjBytes = IRB.CreateBitCast(NewInst, PI8Ty);
    auto Values = IRB.CreateConstInBoundsGEP1_32(IRB.getInt8Ty(), ObjBytes,
                                                 AllocaSize - MemSetSize);
    CallInst *CI = IRB.CreateMemSet(
        Values, IRB.getInt8(0), IRB.getInt64(MemSetSize), MaybeAlign(0), false);
    if (UseCJMemset) {
      CI->setCalledFunction(CJMemset);
    }
    addLoopIterationMemsetForHoistedArray(I, CI);
  }

  void addLoopIterationMemsetForHoistedArray(CallBase *I, CallInst *MemsetCI) {
    IRBuilder<> IRB(I);
    if (I && I->getCalledFunction()) {
      Function *F = I->getCalledFunction();
      auto FuncName = F->getName();
      if (FuncName.starts_with("CJ_MCC_NewArray")) {
        CallInst *NewMemset = cast<CallInst>(MemsetCI->clone());
        NewMemset->insertBefore(I->getIterator());
      }
    }
  }

  void replaceOldInst(IRBuilder<> &IRB, CallBase *I) {
    // replace old inst
    // collect origin used point, replace them with addrspace 0
    // maybe change record type.
    Type *PI8AS1Ty = PointerType::get(I->getContext(), 1);
    Value *BI = IRB.CreateAddrSpaceCast(NewInst, PI8AS1Ty);
    OldInst->replaceAllUsesWith(BI);
    if (auto II = dyn_cast<InvokeInst>(OldInst)) {
      IRBuilder<> BrIRB(OldInst);
      BrIRB.CreateBr(II->getNormalDest());
      BasicBlock *UnwindBB = II->getUnwindDest();
      UnwindBB->removePredecessor(OldInst->getParent());
    }
    if (OldInst->use_empty()) {
      eraseInstr(OldInst);
    }
  }

  void createNewAllocaInst(BasicBlock *NewInstInsertBB, bool RefreshHeader) {
    CallBase *I = dyn_cast<CallBase>(OldInst);
    Function *Callee = I->getCalledFunction();
    bool IsArray = Callee->getName() != "CJ_MCC_NewObject";
    GlobalVariable *Klass = getNewKlass(I);
    AllocaType = getAllocaType(Klass, UseCJMemset, AllocaSize, I);
    assert(AllocaType && "Escape analysis must mark heap allocations as escaped");
    Instruction *InsertInst = OldInst;
    if (NewInstInsertBB) {
      InsertInst = &*NewInstInsertBB->getTerminator();
    }
    IRBuilder<> IRB(InsertInst);
    // do replace so update CallGraph
    createAllocaInst(IRB, IsArray, I);
    // Payload coverage proves nothing about writes to the object header.
    // Keep the preheader initialization for GC and restore it on each reuse.
    if (RefreshHeader) {
      IRBuilder<> AtAlloc(I);
      auto *Ptr = AtAlloc.CreateBitCast(NewInst, AtAlloc.getPtrTy());
      AtAlloc.CreateStore(I->getOperand(0), Ptr);
      if (isWasm32Module(*M))
        AtAlloc.CreateStore(AtAlloc.getInt32(0), AtAlloc.CreateStructGEP(
            NewInst->getAllocatedType(), NewInst, 1));
    }
    replaceOldInst(IRB, I);
  }

  Type *AllocaType;
  Instruction *OldInst;
  AllocaInst *NewInst;
  bool UseCJMemset = false;
  uint32_t AllocaSize = 0;
  CallGraphUpdater *CGUpdater;
  Module *M;
  Function *CJMemset;
  SmallVector<Instruction *, 8> Queue;
  SmallSetVector<User *, 8> Visited;
  bool StructAS1Replace = false;
  CJEscapeAnalysis::PhiRewriteMap &RewritePhiIncoming;
  DenseMap<SelectInst *, SmallSetVector<Instruction *, 8>> RewriteSIIncoming;
  DenseMap<CallInst *, SmallSetVector<Instruction *, 8>> RewriteArrayCopy;
};
} // end namespace llvm

namespace {
enum EscapeType : unsigned {
  EscapeOrigin = 0x1 << 0,
  InfoEscapedParam = 0x1 << 1,
  InfoEscapedDirect = 0x1 << 2,
  EscapeParam = 0x1 << 3,
  EscapeGlobal = 0x1 << 4,
  EscapeRet = 0x1 << 5,
  EscapeLoop = 0x1 << 6
};

enum LocationType : unsigned { NewLoc = 0x1, ParamLoc = 0x2, TempLoc = 0x3 };

// each as1 ptr has a location, which contains escape state
struct ObjectLocation {
  LocationType LocType;
  Value *Val;
  Function *Parent;
  unsigned LoopDepth;
  int EscapeDepth = INT32_MAX;
  SetVector<ObjectLocation *> EdgesSet;
  SmallDenseMap<ObjectLocation *, int> EdgesMap;
  bool Escaped = false;
  bool HasSelfReference = false;
  bool Visited = false;
  uint32_t AllocaSize = 0;
  Type *AllocaType = nullptr;
  Value *EscapedInst = nullptr;
  unsigned EscapeState = 0;
  // escape param locs
  SetVector<ObjectLocation *> EscapeLoc;
  SetVector<ObjectLocation *> ZeroPathEscapeLoc;
  // info may escape param locs
  SetVector<ObjectLocation *> InfoEscapeLoc;
  ObjectLocation() = default;
  virtual ~ObjectLocation() = default;
  ObjectLocation(Value *V, Function *F, unsigned LoopDepth)
      : ObjectLocation(TempLoc, V, F, LoopDepth) {}

public:
  // compute escape info between this and Src locations.
  // for Path Value
  // 0 : info copy -1: Src load from this 1: this load from Src
  // for Return value
  // 0 : nothing changed 1: Src's state changed -1: this's State Changed
  virtual int EscapeEdge(ObjectLocation &Src, int Path) {
    assert(this->Escaped);
    if (Src.Escaped) {
      return 0;
    }
    return Src.setInfoEscaped(Path);
  }

  // Keep a temporary's loop lifetime separate from a heap escape. A merge
  // can also have inputs allocated outside the loop, which already have
  // distinct storage for the lifetime of the function.
  void markLoopEscape() {
    if (isTemp())
      EscapeState |= EscapeLoop;
    else
      Escaped = true;
  }

  void insertEdge(ObjectLocation *Loc, int Path) {
    if (Loc == this) {
      // An opaque reader can obtain this pointer from one of its own fields.
      if (Path < 0) {
        HasSelfReference = true;
        if (EscapeDepth == 0)
          Escaped = true;
      }
      return;
    }

    // A second edge can shorten an existing positive path to a copy.
    if (Path <= 0 && LoopDepth > Loc->LoopDepth)
      markLoopEscape();

    if (EdgesSet.contains(Loc)) {
      assert(EdgesMap.count(Loc) && "The EdgesMap and EdgesSet do not match.");
      if (EdgesMap[Loc] > Path) {
        EdgesMap[Loc] = Path;
      }
    } else {
      EdgesSet.insert(Loc);
      EdgesMap[Loc] = Path;
    }
  }

  void removeEdge(ObjectLocation *Loc) {
    if (Loc == this) {
      return;
    }
    if (EdgesSet.contains(Loc)) {
      EdgesSet.remove(Loc);
      EdgesMap.erase(Loc);
    }
  }

  void clearEdges() {
    EdgesSet.clear();
    EdgesMap.clear();
  }

  bool isInfoEscaped() const {
    return (EscapeState & InfoEscapedDirect) != 0 ||
           (EscapeState & InfoEscapedParam) != 0;
  }

  // Info escaped location has an EscapeDepth, 0 means value load from this
  // location's value has been escaped. EscapedDepth is 0 when value load from
  // the value's EscapeDepth is 1.
  int setInfoEscaped(int i) {
    if (i == 0 && HasSelfReference)
      i = -1;
    if (i < 0) {
      if (!Escaped) {
        Escaped = true;
        return 1;
      }
      return 0;
    }
    if (EscapeDepth < i || (EscapeDepth == i &&
                            (EscapeState & InfoEscapedDirect))) {
      return 0;
    }
    EscapeState |= InfoEscapedDirect;
    InfoEscapeLoc.clear();
    EscapeDepth = i;
    return 1;
  }

  virtual bool isParam() { return false; }

  virtual bool isNew() const { return false; }

  bool isTemp() { return !isParam() && !isNew(); }

  bool isEscaped() const {
    return Escaped || (EscapeState & (EscapeParam | EscapeGlobal)) != 0;
  }

  bool isEscapeParam() const { return EscapeParam & EscapeState; }

  // Escaped to the heap or a global. Unlike isEscaped(), this excludes the
  // relative EscapeParam state of a location that only reaches another
  // parameter or the return value, which callers resolve from the summary.
  bool isGlobalEscaped() const {
    return Escaped || (EscapeState & EscapeGlobal) != 0;
  }

  bool setEscapeParam(const ObjectLocation &Loc) {
    EscapeState |= EscapeParam;
    unsigned OldSize = EscapeLoc.size();
    for (ObjectLocation *Param : Loc.EscapeLoc) {
      EscapeLoc.insert(Param);
    }
    return OldSize != EscapeLoc.size();
  }

  bool setInfoEscapeParam(SetVector<ObjectLocation *> &LocVec,
                          int InfoEscapeDepth) {
    if (InfoEscapeDepth == 0 && HasSelfReference)
      InfoEscapeDepth = -1;
    if (InfoEscapeDepth < 0) {
      if (!Escaped) {
        if (isParam() && LocVec.size() == 1 && LocVec[0]->Val == Val) {
          return false;
        }
        Escaped = true;
        InfoEscapeLoc.clear();
        for (auto Param : LocVec) {
          InfoEscapeLoc.insert(Param);
        }
        return true;
      } else if (InfoEscapeLoc.size() != 0) {
        for (auto Param : LocVec) {
          InfoEscapeLoc.insert(Param);
        }
      }
      return false;
    }
    if (EscapeDepth < InfoEscapeDepth) {
      return 0;
    }
    EscapeState |= InfoEscapedParam;
    if (EscapeDepth > InfoEscapeDepth) {
      EscapeState &= ~InfoEscapedDirect;
      EscapeDepth = InfoEscapeDepth;
      InfoEscapeLoc.clear();
      for (auto Param : LocVec) {
        InfoEscapeLoc.insert(Param);
      }
      return true;
    }
    unsigned OldSize = InfoEscapeLoc.size();
    for (auto Param : LocVec) {
      InfoEscapeLoc.insert(Param);
    }
    return OldSize != InfoEscapeLoc.size();
  }

  void passEdges(bool ShouldClear) {
    struct EdgeInfo {
      ObjectLocation *Loc;
      int Path;
      int PathFromThis;
      int PathMax;
      int PathMin;
    };
    const size_t EdgeCount = EdgesSet.size();
    SmallVector<EdgeInfo, 8> EdgeInfos;
    EdgeInfos.reserve(EdgeCount);
    for (unsigned i = 0; i < EdgeCount; i++) {
      ObjectLocation *IL = EdgesSet[i];
      assert(EdgesMap.count(IL) && "The EdgesMap and EdgesSet do not match.");
      int ILPath = EdgesMap[IL];
      // The header PHI may already be gone. Forward the temporary's own
      // escape (depth -1) even when it has no finite field escape depth.
      // Keep loop-only escapes local to loop allocations across copy edges.
      if (ShouldClear && Escaped)
        IL->setInfoEscaped(ILPath - 1);
      else if ((EscapeState & EscapeLoop) && IL->LoopDepth != 0) {
        if (ILPath <= 0)
          IL->markLoopEscape();
        else
          IL->setInfoEscaped(ILPath - 1);
      }
      if (EscapeDepth != INT32_MAX)
        IL->setInfoEscaped(EscapeDepth + ILPath);
      int ILPathFromThis = IL->EdgesMap[this];
      int ILPathMax = std::max(ILPath, -ILPathFromThis);
      int ILPathMin = std::min(ILPath, -ILPathFromThis);
      EdgeInfos.push_back({IL, ILPath, ILPathFromThis, ILPathMax, ILPathMin});
    }

    for (unsigned i = 0; i < EdgeCount; i++) {
      EdgeInfo &ILInfo = EdgeInfos[i];
      ObjectLocation *IL = ILInfo.Loc;
      for (unsigned j = i + 1; j < EdgeCount; j++) {
        EdgeInfo &JLInfo = EdgeInfos[j];
        ObjectLocation *JL = JLInfo.Loc;
        int I2J = JLInfo.PathMin - ILInfo.PathMax;
        int J2I = ILInfo.PathMin - JLInfo.PathMax;
        IL->insertEdge(JL, I2J);
        JL->insertEdge(IL, J2I);
      }
      if (ShouldClear)
        IL->removeEdge(this);
    }
    if (ShouldClear)
      clearEdges();
  }

protected:
  ObjectLocation(LocationType LT, Value *V, Function *F, unsigned LoopDepth = 0)
      : LocType(LT), Val(V), Parent(F), LoopDepth(LoopDepth) {}
};

struct NewLocation : ObjectLocation {
public:
  bool HasRefs = false;
  BasicBlock *NewInstInsertBB = nullptr;

  NewLocation(Value *V, Function *F, unsigned LoopDepth, BasicBlock *PreHeader)
      : ObjectLocation(NewLoc, V, F, LoopDepth) {
    CallBase *I = dyn_cast<CallBase>(V);
    GlobalVariable *Klass = getNewKlass(I);
    if (Klass == nullptr || isFinalizableAllocation(Klass)) {
      Escaped = true;
      return;
    }
    AllocaType = getAllocaType(Klass, HasRefs, AllocaSize, I);
    // References stored into a heap allocation must escape as well.
    Escaped = !AllocaType;
    if (!Escaped)
      NewInstInsertBB = PreHeader;
  }

  // Recompute field escape relationships for objects promoted on an earlier
  // CGSCC visit using the same edge semantics as heap allocations.
  NewLocation(AllocaInst *AI, unsigned LoopDepth)
      : ObjectLocation(NewLoc, AI, AI->getFunction(), LoopDepth) {}

  bool isNew() const override { return true; }

  int EscapeEdge(ObjectLocation &Src, int Path) override {
    // A parameter that only flows to another parameter or the return value is
    // still allocatable by its caller. If an escaped allocation holds it, the
    // escape must still reach the parameter summary; otherwise the caller may
    // stack-allocate an object that this function stores into the heap.
    if (isEscaped() && Src.isEscaped() &&
        (!Src.isParam() || Src.isGlobalEscaped())) {
      return 0;
    }
    if (isEscaped()) {
      return Src.setInfoEscapeParam(InfoEscapeLoc, Path - 1);
    }
    if (Src.isEscaped()) {
      return -setInfoEscapeParam(Src.InfoEscapeLoc, -1 - Path);
    }
    if (Src.isParam()) {
      SetVector<ObjectLocation *> TmpLocs;
      TmpLocs.insert(&Src);
      int IsRet = (Src.Val == nullptr) ? 1 : 0;
      // if a new obj is path 0 to args, it not escape. if path 0 to
      // ret value, it escaped.
      if (setInfoEscapeParam(TmpLocs, -Path - IsRet))
        return -1;
    }
    if (EscapeDepth != INT32_MAX) {
      if (Src.EscapeDepth > EscapeDepth + Path) {
        return Src.setInfoEscapeParam(InfoEscapeLoc, EscapeDepth + Path);
      }
    }
    if (Src.EscapeDepth != INT32_MAX) {
      return -setInfoEscapeParam(Src.InfoEscapeLoc, Src.EscapeDepth - Path);
    }
    return 0;
  }

  static bool classof(const ObjectLocation *Location) {
    return Location->isNew();
  }
};

struct ParamLocation : ObjectLocation {
  ParamLocation(Value *V, Function *F) : ObjectLocation(ParamLoc, V, F, 0) {
    EscapeLoc.insert(this);
  }

  int EscapeEdge(ObjectLocation &Src, int Path) override {
    if (Src.isNew()) {
      return -Src.EscapeEdge(*this, -Path);
    }

    if (Path == 0) {
      if (Parent == Src.Parent) {
        ZeroPathEscapeLoc.insert(&Src);
      }
      return 0;
    }
    if (Path > 0) {
      return -setEscapeParam(Src);
    }
    return Src.setEscapeParam(*this);
  }

  bool isParam() override { return true; }
};

Value *getObjectVal(Instruction &I) {
  auto CI = dyn_cast<CallBase>(&I);
  if (CI && CI->getCalledFunction()) {
    if (isRewriteableCangjieMallocFunc(CI->getCalledFunction()))
      return &I;
  }
  return nullptr;
}

// A loop header PHI may keep an object alive across the next allocation.
// Trace pointer operands within the loop: this excludes the initial value
// and loop-invariant objects without relying on the other incoming edges.
static void visitLoopCarriedAllocs(PHINode &PN, LoopInfo &LI,
                                   function_ref<void(Instruction *)> Visit) {
  Loop *L = LI.getLoopFor(PN.getParent());
  if (!L || L->getHeader() != PN.getParent() || !PN.getType()->isPointerTy())
    return;

  SmallVector<Value *> Worklist{&PN};
  SmallDenseSet<Instruction *> Visited;
  while (!Worklist.empty()) {
    auto *I = dyn_cast<Instruction>(Worklist.pop_back_val());
    if (!I || !L->contains(I) || !Visited.insert(I).second)
      continue;
    if (getObjectVal(*I)) {
      Visit(I);
      continue;
    }
    // Prefer a locally forwarded reference. Otherwise conservatively follow
    // the address (for example, a reference field pointing back to its owner).
    if (auto *Load = dyn_cast<LoadInst>(I)) {
      auto From = Load->getIterator();
      if (Value *V = FindAvailableLoadedValue(Load, Load->getParent(), From)) {
        Worklist.push_back(V);
        continue;
      }
    }
    for (Value *Op : I->operands())
      if (Op->getType()->isPointerTy())
        Worklist.push_back(Op);
  }
}

#ifndef NDEBUG
void doPrintFuncObjects(SmallVectorImpl<ObjectLocation *> &AllLocations) {
  for (unsigned i = 0; i < AllLocations.size(); i++) {
    if (AllLocations[i]->Val) {
      LLVM_DEBUG(dbgs() << AllLocations[i]->Parent->getName() << " : "
                        << *AllLocations[i]->Val << "\n");
    } else {
      LLVM_DEBUG(dbgs() << AllLocations[i]->Parent->getName() << " :retval.\n");
    }
  }
}
#endif

// simple version. escape global, param's object are all escaped. We don't
// consider param and object passed by function calls.
// 0. escape from return inst
// 1. escape when store into/load from escaped object.
// 2. object size bigger than threshold.
// 3. escape as function's params.

// Values whose contents cannot be safely analyzed as a GC reference.
static bool isUndefOrPoison(Value *V) {
  return isa<UndefValue>(V) || isa<PoisonValue>(V);
}

static bool mayAccessGCReferences(Value *V) {
  auto *PT = dyn_cast<PointerType>(V->getType());
  if (!PT)
    return false;
  if (isGCPointerType(PT))
    return true;
  Value *Base = findMemoryBasePointer(V);
  if (isGCPointerType(Base->getType()))
    return true;
  if (Type *AccessType = getCJPointeeType(V))
    if (containsGCPtrType(AccessType))
      return true;
  Type *BaseType = getCJPointeeType(Base);
  return !BaseType || containsGCPtrType(BaseType);
}

// An equality test against null only observes that the pointer is non-null.
// Neither a heap allocation nor its promoted alloca is ever null, so the
// result is unchanged by promotion and the object is not published. Other
// comparisons can observe pointer identity, which a single alloca reused
// across loop iterations does not preserve, so they must escape.
static bool isNullEqualityCheck(const ICmpInst &I) {
  return I.isEquality() && (isa<ConstantPointerNull>(I.getOperand(0)) ||
                            isa<ConstantPointerNull>(I.getOperand(1)));
}

// A pointer outside the GC address space that still points into a managed
// object, for example after an addrspacecast out of addrspace(1). The store
// and return handlers only follow managed values, so storing or returning
// such a pointer would otherwise capture the object unnoticed.
static bool isUnmanagedAddressOfManagedObject(Value *V) {
  if (!V->getType()->isPointerTy() || isGCPointerType(V->getType()))
    return false;
  Value *Base = findMemoryBasePointer(V);
  return Base != V && isGCPointerType(Base->getType());
}

class EADepthImpl : public InstVisitor<EADepthImpl> {
  // Befriend the base class so it can delegate to private visit methods.
  friend class InstVisitor<EADepthImpl>;

  // 27: 0x7ffffff
  static constexpr int MaxSupportArgSize = 27;

public:
  EADepthImpl(CallGraphUpdater *CGUpdater, Module *M,
      function_ref<LoopInfo &(Function &)> LookLoop)
      : CGUpdater(CGUpdater), M(M), LookupLoopInfo(LookLoop) {}

  void insertSCCFunctions(Function *Func) {
    SCCFunctions.insert(Func);
  }

  void skipSCCFunction(Function *Func) { SkippedFunctions.insert(Func); }

  ArrayRef<Function *> functions() const { return SCCFunctions.getArrayRef(); }

  void initialize() {
    ArgsObjectNum = 0;
    MayReplaceObjectNum = 0;

    // init object locations
    for (Function *Func : SCCFunctions) {
      for (unsigned i = 0; i < Func->arg_size(); i++) {
        auto arg = Func->getArg(i);
        if (arg->getType()->isPointerTy()) {
          enqueueUsers(arg);
          ObjectLocation *Loc = new ParamLocation(arg, Func);
          AllLocations.push_back(Loc);
          ValueToLocMap[arg] = Loc;
        }
      }
      if (auto PT = dyn_cast<PointerType>(Func->getReturnType())) {
        // multi return.
        if (PT->getAddressSpace() == 1) {
          ObjectLocation *Loc = new ParamLocation(nullptr, Func);
          AllLocations.push_back(Loc);
          ValueToLocMap[Func] = Loc;
        }
      }
    }
    ArgsObjectNum = AllLocations.size();
    for (Function *Func : SCCFunctions) {
      LoopInfo &LI = LookupLoopInfo(*Func);
      for (BasicBlock &BB : *Func) {
        for (Instruction &I : BB) {
          collectStructCastToAS1Inst(I);
          Value *ObjectVal = getObjectVal(I);
          if (!ObjectVal) {
            if (auto PT = dyn_cast<PointerType>(I.getType())) {
              if (PT->getAddressSpace() == 1) {
                Queue.push_back(&I);
              }
            }
            continue;
          }
          unsigned LoopDepth = LI.getLoopDepth(&BB);
          BasicBlock *PreHeader = nullptr;
          if (LoopDepth > 0) {
            PreHeader =
                LI.getLoopFor(&BB)->getOutermostLoop()->getLoopPreheader();
          }
          ObjectLocation *Loc =
              new NewLocation(ObjectVal, Func, LoopDepth, PreHeader);
          AllLocations.push_back(Loc);
          ValueToLocMap[ObjectVal] = Loc;
          enqueueUsers(ObjectVal);
        }
      }
    }
    MayReplaceObjectNum = AllLocations.size() - ArgsObjectNum;

    for (Function *Func : SCCFunctions) {
      LoopInfo &LI = LookupLoopInfo(*Func);
      for (BasicBlock &BB : *Func) {
        for (Instruction &I : BB) {
          auto *AI = dyn_cast<AllocaInst>(&I);
          if (!AI || !AI->getMetadata("ea_val"))
            continue;
          auto *Loc = new NewLocation(AI, LI.getLoopDepth(&BB));
          AllLocations.push_back(Loc);
          ValueToLocMap[AI] = Loc;
          enqueueUsers(AI);
        }
      }
    }
    ObjectLocationsEnd = AllLocations.size();

#ifndef NDEBUG
    doPrintFuncObjects(AllLocations);
#endif
  }

  void collectStructCastToAS1Inst(Instruction &I) {
    if (isa<AddrSpaceCastInst>(&I)) {
      Value *Base = findMemoryBasePointer(&I);
      if (AllocaInst *AI = dyn_cast<AllocaInst>(Base)) {
        StructCastToAS1.push_back(AI);
      }
    }
  }

  void calculateEscapeInfo(uint32_t &EscapeInfo, ObjectLocation *CurLoc,
                           ObjectLocation *L) const {
    if (L == CurLoc || CurLoc->Parent != L->Parent) {
      return;
    }
    if (!L->Val) {
      // 30: the second-highest bit present the arg escape to return value
      EscapeInfo |= 1 << 30;
      return;
    }
    Argument *Arg = dyn_cast<Argument>(L->Val);
    if (Arg == nullptr) {
      // 30: the second-highest bit present the arg escape to return value
      EscapeInfo |= 1 << 30;
    } else {
      EscapeInfo |= 1 << Arg->getArgNo();
    }
  }

  void recordParamEscapeInfos() const {
    for (unsigned Index = 0; Index < ArgsObjectNum; Index++) {
      auto CurLoc = AllLocations[Index];
      uint32_t HighEscapeInfo = 0;
      uint32_t LowEscapeInfo = 0;
      if (CurLoc->EscapeDepth != INT32_MAX) {
        HighEscapeInfo |= 1 << 29; // 29: InfoEscaped Info
        uint32_t RecordEscapeDepth =
            CurLoc->EscapeDepth > 3 ? 3 : CurLoc->EscapeDepth;
        HighEscapeInfo |= RecordEscapeDepth << 27; // 27, 28 : escaped depth
      }
      if (CurLoc->Escaped) {
        HighEscapeInfo |= 1 << 31; // 31: highest bit present global escape
      } else {
        if (CurLoc->EscapeLoc.size() > 1) {
          for (auto L : CurLoc->EscapeLoc) {
            calculateEscapeInfo(HighEscapeInfo, CurLoc, L);
          }
        }
        for (auto L : CurLoc->ZeroPathEscapeLoc) {
          calculateEscapeInfo(LowEscapeInfo, CurLoc, L);
        }
      }
      uint64_t EscapeInfo = HighEscapeInfo;
      // 32: HighEscapeInfo
      EscapeInfo = (EscapeInfo << 32) | LowEscapeInfo;
      if (EscapeInfo != 0) {
        if (CurLoc->Val == nullptr) {
          // return val
          CurLoc->Parent->setEscapeInfo(EscapeInfo);
          LLVM_DEBUG(dbgs() << CurLoc->Parent->getName() << " : "
                            << Twine::utohexstr(EscapeInfo) << "\n");
        } else {
          Argument *CurArg = dyn_cast<Argument>(CurLoc->Val);
          CurArg->setEscapeInfo(EscapeInfo);
          LLVM_DEBUG(dbgs() << CurArg->getParent()->getName() << " : "
                            << CurArg->getName() << ", ArgEscapeInfo: "
                            << Twine::utohexstr(EscapeInfo) << "\n");
        }
      }
    }
  }

  bool finishAll(CJEscapeAnalysis::PhiRewriteMap &RewritePhiIncoming) {
    recordParamEscapeInfos();
    bool Changed = false;
    NonEscapeRewriter Rewriter(CGUpdater, M, RewritePhiIncoming);
    // Decide where each object is initialized before any rewrite inserts
    // stores or memsets next to another allocation.
    struct RewritePlan {
      Instruction *Alloc;
      BasicBlock *InitBB;
      bool RefreshHeader;
    };
    SmallVector<RewritePlan, 8> ToRewrite;
    for (unsigned i = ArgsObjectNum; i < MayReplaceObjectNum + ArgsObjectNum;
         i++) {
      if (!AllLocations[i]->isEscaped()) {
        NewLocation *New = dyn_cast<NewLocation>(AllLocations[i]);
        // Keep initialization at the allocation when its fields are exposed
        // to a call that could leave modified contents for the next iteration,
        // unless every payload byte is overwritten before it can be observed.
        BasicBlock *InitBB = New->NewInstInsertBB;
        if (InitBB && New->isInfoEscaped() &&
            !isPayloadFullyReinitialized(cast<CallBase>(New->Val),
                                         New->AllocaSize))
          InitBB = nullptr;
        ToRewrite.push_back({cast<Instruction>(New->Val), InitBB,
                             InitBB && New->isInfoEscaped()});
      }
    }
    for (auto &R : ToRewrite) {
      Rewriter.rewrite(R.Alloc, R.InitBB, R.RefreshHeader);
      Changed = true;
    }

    Rewriter.setStructAS1Flag();
    for (unsigned i = 0; i < StructCastToAS1.size(); i++) {
      Changed |= Rewriter.handleStructAS1Cast(StructCastToAS1[i]);
    }

    for (unsigned i = 0; i < AllLocations.size(); i++) {
      delete AllLocations[i];
    }
    AllLocations.clear();
    StructCastToAS1.clear();
    if (HeapLoc != nullptr) {
      delete HeapLoc;
      HeapLoc = nullptr;
    }
    for (Function *F : SCCFunctions) {
      F->setEscapeAnalysis();
    }
    return Changed;
  }

  bool run(CJEscapeAnalysis::PhiRewriteMap &RewritePhiIncoming) {
    if (AllLocations.size() == 0 && StructCastToAS1.size() == 0 &&
        Queue.empty()) {
      return false;
    }
    HeapLoc = new ObjectLocation(nullptr, nullptr, 0);
    HeapLoc->Escaped = true;

    // visit all relative instruction and append their relationship by edges.
    // now the origin escape loc is definite.
    while (!Queue.empty()) {
      visit(Queue.pop_back_val());
    }

    LLVM_DEBUG(dbgs() << "locations's escape info before walk edges.\n");
    for (unsigned i = 0; i < AllLocations.size(); i++) {
      if (AllLocations[i]->isEscaped())
        LLVM_DEBUG(dbgs() << *AllLocations[i]->Val << " : escape state "
                          << AllLocations[i]->EscapeState << "\n");
    }

    walkEdges();

    for (unsigned i = ArgsObjectNum; i < MayReplaceObjectNum + ArgsObjectNum;
         i++) {
      if (!AllLocations[i]->isEscaped()) {
        LLVM_DEBUG(dbgs() << " not escape: " << *AllLocations[i]->Val << "\n");
      } else {
        LLVM_DEBUG(dbgs() << " escape to heap: "
                          << *AllLocations[i]->Val << "\n");
        if (AllLocations[i]->EscapedInst != nullptr) {
          LLVM_DEBUG(dbgs() << "escape instruction:"
                            << *AllLocations[i]->EscapedInst << "\n");
        }
      }
    }

    return finishAll(RewritePhiIncoming);
  }

  bool isGCReadIntrinsic(Value *Base) {
    if (IntrinsicInst *II = dyn_cast<IntrinsicInst>(Base)) {
      switch (II->getIntrinsicID()) {
        case Intrinsic::cj_gcread_ref:
        case Intrinsic::cj_gcread_static_ref:
          return true;
        default:
          return false;
      }
    }
    return false;
  }

  ObjectLocation *getOrCreateLocation(Value *V) {
    if (!dyn_cast<Argument>(V) && !dyn_cast<Instruction>(V)) {
      if (isa<GlobalVariable, ConstantExpr>(V) && V->getType()->isPointerTy()) {
        Value *Base = findMemoryBasePointer(V);
        Type *PointeeType = getCJPointeeType(Base);
        if (!PointeeType || containsGCPtrType(PointeeType)) {
          return HeapLoc;
        }
      }
      return nullptr;
    }
    auto Loc = ValueToLocMap[V];
    if (!Loc) {
      Value *Base = findMemoryBasePointer(V);
      Loc = ValueToLocMap[Base];
      if (Loc) {
        ValueToLocMap[V] = Loc;
        return Loc;
      }
      unsigned LoopDepth = 0;

      if (LoadInst *Load = dyn_cast<LoadInst>(Base)) {
        ObjectLocation* SrcLoc = getOrCreateLocation(Load->getPointerOperand());
        // If SrcLoc is nullptr, load value escaped.
        if (SrcLoc != nullptr) {
          LoopDepth = SrcLoc->LoopDepth;
        }
      } else if (Instruction *I = dyn_cast<Instruction>(Base)) {
        LoopInfo &LI = LookupLoopInfo(*I->getParent()->getParent());
        LoopDepth = getPointerLoopDepth(I, LI);
      }
      auto *Arg = dyn_cast<Argument>(V);
      Function *Parent =
          Arg ? Arg->getParent() : cast<Instruction>(V)->getFunction();
      ObjectLocation *NewLoc = new ObjectLocation(Base, Parent, LoopDepth);
      AllLocations.push_back(NewLoc);
      ValueToLocMap[Base] = NewLoc;
      ValueToLocMap[V] = NewLoc;
      Loc = NewLoc;
      // Only pointer parameters have a ParamLocation. References in any other
      // parameter come from the caller, so they may already be on the heap.
      if (isa<Argument>(Base))
        markEscaped(NewLoc, &Parent->getEntryBlock().front());
      // we will do enqueueUsers in visitLoadInst later.
      if (isa<LoadInst>(Base) || isa<PHINode>(Base) ||
          isa<ExtractValueInst>(Base) || isGCReadIntrinsic(Base)) {
        if (Visited.insert(cast<Instruction>(Base)).second) {
          Queue.push_back(cast<Instruction>(Base));
       }
      } else if (isa<Argument>(Base) || isa<Instruction>(Base)) {
        enqueueUsers(Base);
      }
    }
    return Loc;
  }

  void escapeHeap(ObjectLocation &Loc, int Path = -1) const {
    if (Loc.Val == nullptr) {
      return;
    }
    HeapLoc->insertEdge(&Loc, Path);
    Loc.insertEdge(HeapLoc, -Path);
  }

  // Mark a location as escaped to the heap at the given instruction. Shared by
  // the load / store / gcwrite / extractvalue handlers.
  void markEscaped(ObjectLocation *Loc, Instruction *I) {
    Loc->Escaped = true;
    Loc->EscapedInst = I;
    Loc->EscapeState |= EscapeOrigin | EscapeGlobal;
    escapeHeap(*Loc);
  }

  void handleSCCFunctionCall(CallBase &I, Function *CalledFunction) {
    for (unsigned Index = 0; Index < CalledFunction->arg_size(); Index++) {
      auto CallArg = I.getOperand(Index);
      if (CallArg->getType()->isPointerTy()) {
        auto VLoc = getOrCreateLocation(CallArg);
        if (VLoc == nullptr) {
          continue;
        }
        auto PLoc = getOrCreateLocation(CalledFunction->getArg(Index));
        VLoc->insertEdge(PLoc, 0);
        PLoc->insertEdge(VLoc, 0);
      }
    }
    if (auto PT = dyn_cast<PointerType>(I.getType())) {
      if (PT->getAddressSpace() == 1) {
        ObjectLocation *Ret = ValueToLocMap[CalledFunction];
        ObjectLocation *Loc = getOrCreateLocation(&I);
        Ret->insertEdge(Loc, 0);
        Loc->insertEdge(Ret, 0);
      }
    }
  }

  void handleEscapeInfo(ObjectLocation *VLoc, CallBase &I,
                        uint64_t EscapeInfo) {
    uint32_t HighEscapeInfo = EscapeInfo >> 32;
    uint32_t LowEscapeInfo = EscapeInfo;
    if (HighEscapeInfo & 0x20000000) {
      // 27 28 : escape depth
      VLoc->setInfoEscaped((HighEscapeInfo & 0x18000000) >> 27);
    }
    if (HighEscapeInfo & 0x80000000) {
      VLoc->Escaped = true;
      VLoc->EscapedInst = &I;
      escapeHeap(*VLoc);
      return;
    }
    // escape to Return Val
    if (HighEscapeInfo & 0x40000000) {
      auto PLoc = getOrCreateLocation(&I);
      if (PLoc != nullptr) {
        PLoc->insertEdge(VLoc, -1);
        VLoc->insertEdge(PLoc, 1);
      }
    }
    HighEscapeInfo &= 0x7ffffff;
    unsigned CurArg = 0;
    while (HighEscapeInfo != 0) {
      if (HighEscapeInfo & 0x1) {
        auto PLoc = getOrCreateLocation(I.getOperand(CurArg));
        if (PLoc != nullptr) {
          PLoc->insertEdge(VLoc, -1);
          VLoc->insertEdge(PLoc, 1);
        }
      }
      HighEscapeInfo = HighEscapeInfo >> 1;
      CurArg++;
    }
    CurArg = 0;
    if (LowEscapeInfo & 0x40000000) {
      auto PLoc = getOrCreateLocation(&I);
      PLoc->insertEdge(VLoc, 0);
      VLoc->insertEdge(PLoc, 0);
    }
    LowEscapeInfo &= 0x1fffffff;
    while (LowEscapeInfo != 0) {
      if (LowEscapeInfo & 0x1) {
        auto PLoc = getOrCreateLocation(I.getOperand(CurArg));
        if (PLoc != nullptr) { // recursive call
          PLoc->insertEdge(VLoc, 0);
          VLoc->insertEdge(PLoc, 0);
        }
      }
      LowEscapeInfo = LowEscapeInfo >> 1;
      CurArg++;
    }
  }

  void handleNormalCall(CallBase &I, Function *CalledFunction) {
    for (unsigned Index = 0; Index < CalledFunction->arg_size(); Index++) {
      auto CallArg = I.getOperand(Index);
      if (!CallArg->getType()->isPointerTy()) {
        continue;
      }
      auto VLoc = getOrCreateLocation(CallArg);
      if (VLoc == nullptr) {
        continue;
      }
      auto Argument = CalledFunction->getArg(Index);
      uint64_t EscapeInfo = Argument->getEscapeInfo();
      handleEscapeInfo(VLoc, I, EscapeInfo);
    }
    if (CalledFunction->getEscapeInfo() != 0) {
      auto VLoc = getOrCreateLocation(&I);
      handleEscapeInfo(VLoc, I, CalledFunction->getEscapeInfo());
    }
  }

  static bool canBorrowManagedArgument(CallBase &I, unsigned ArgNo) {
    // Struct liveness skips writeonly nocapture parameters. A writable field
    // can hold a root installed by the callee before it reaches a safepoint.
    return isGCPointerType(I.getArgOperand(ArgNo)->getType()) &&
           I.doesNotCapture(ArgNo) &&
           !I.paramHasAttr(ArgNo, Attribute::Returned) &&
           !I.paramHasAttr(ArgNo, Attribute::WriteOnly);
  }

  void handleCallArgs(CallBase &I) {
    Function *CalledFunction = I.getCalledFunction();
    if (!CalledFunction || CalledFunction->isVarArg() ||
        CalledFunction->isDeclaration() ||
        // A previous visit may have left a summary on a function that now
        // contains a GC vector. Treat calls to skipped members as opaque.
        SkippedFunctions.contains(CalledFunction) ||
        !CalledFunction->hasEscapeAnalysis() ||
        CalledFunction->arg_size() > MaxSupportArgSize) {
      // Tail calls can run after the caller's frame is gone. Keep the usual
      // escape rules for them, including calls reached through loaded aliases.
      bool UseNoCapture = CalledFunction && CalledFunction->isDeclaration() &&
                          !CalledFunction->isVarArg() &&
                          !CalledFunction->isIntrinsic() && !I.isTailCall() &&
                          !I.getMetadata("IsClosureCall") &&
                          llvm::any_of(I.args(), [&](const Use &Arg) {
                            return canBorrowManagedArgument(
                                I, I.getArgOperandNo(&Arg));
                          });
      escapeAllOperand(&I, UseNoCapture ? &I : nullptr);
      return;
    }
    if (SCCFunctions.count(CalledFunction)) {
      handleSCCFunctionCall(I, CalledFunction);
    } else {
      handleNormalCall(I, CalledFunction);
    }
  }

  void handleLoad(Value *P, Instruction *I) {
    ObjectLocation *SrcLoc = getOrCreateLocation(P);
    ObjectLocation *Loc = getOrCreateLocation(I);
    if (SrcLoc) {
      if (SrcLoc->isParam()) {
        Loc->EscapedInst = I;
        Loc->EscapeLoc.insert(SrcLoc);
        Loc->EscapeState |= EscapeOrigin | EscapeParam;
      }
      Loc->insertEdge(SrcLoc, 1);
      SrcLoc->insertEdge(Loc, -1);
    } else {
      markEscaped(Loc, I);
    }
    enqueueUsers(I);
  }

  void visitLoadInst(LoadInst &I) {
    if (!containsGCPtrType(I.getType())) {
      return;
    }

    auto Src = I.getPointerOperand();
    if (isa<StructType>(I.getType())) {
      handleMemcpyOrWriteAgg(&I, Src);
      return;
    }

    handleLoad(Src, &I);
  }

  void visitStoreInst(StoreInst &I) {
    Value *V = I.getValueOperand();
    if (!containsGCPtrType(V->getType())) {
      escapeUnmanagedAddress(V, I);
      return;
    }
    if (isa<ConstantPointerNull>(V)) {
      return;
    }
    Value *P = I.getPointerOperand();
    if (isUndefOrPoison(V)) {
      if (ObjectLocation *Loc = getOrCreateLocation(P))
        markEscaped(Loc, &I);
      return;
    }
    if (isa<StructType>(V->getType())) {
      handleMemcpyOrWriteAgg(P, V);
      return;
    }
    auto Loc = getOrCreateLocation(P);
    auto SrcLoc = getOrCreateLocation(V);
    if (!Loc || !SrcLoc) {
      return;
    }
    if (SrcLoc->LoopDepth > Loc->LoopDepth) {
      SrcLoc->Escaped = true;
      SrcLoc->EscapedInst = &I;
      SrcLoc->EscapeState = EscapeLoop;
      escapeHeap(*SrcLoc);
    }
    Loc->insertEdge(SrcLoc, -1);
    SrcLoc->insertEdge(Loc, 1);
  }

  void visitGetElementPtrInst(GetElementPtrInst &GEP) { enqueueUsers(&GEP); }

  void visitBitCastInst(BitCastInst &BC) { enqueueUsers(&BC); }

  void visitAddrSpaceCastInst(AddrSpaceCastInst &AI) { enqueueUsers(&AI); }

  void visitInvokeInst(InvokeInst &II) {
    handleCallArgs(II);
  }

  void visitCallInst(CallInst &I) {
    if (I.getCalledFunction()) {
      if (handleCangjieSL(&I)) {
        return;
      }
    }
    if (const Function *F = I.getCalledFunction()) {
      switch (F->getIntrinsicID()) {
      default:
        break;
      case Intrinsic::memcpy:
      case Intrinsic::memmove:
        visitMemCpyOrMove(I);
        return;
      case Intrinsic::memset:
      case Intrinsic::cj_memset: // Initializes previously promoted objects.
      case Intrinsic::lifetime_start:
      case Intrinsic::lifetime_end:
        return;
      }
    }
    handleCallArgs(I);
  }

  void escapeUnmanagedAddress(Value *V, Instruction &I) {
    if (!isUnmanagedAddressOfManagedObject(V))
      return;
    if (ObjectLocation *Loc = getOrCreateLocation(V))
      markEscaped(Loc, &I);
  }

  void visitMemCpyOrMove(Instruction &I) {
    Value *P = I.getOperand(0);
    Value *V = I.getOperand(1);
    handleMemcpyOrWriteAgg(P, V);
  }

  void visitReturnInst(ReturnInst &I) {
    if (I.getNumOperands() == 0) {
      return;
    }
    Value *Ret = I.getOperand(0);
    if (!isGCPointerType(Ret->getType())) {
      escapeUnmanagedAddress(Ret, I);
      return;
    }
    auto Loc = getOrCreateLocation(Ret);
    if (Loc) {
      Loc->EscapedInst = &I;
      Loc->EscapeLoc.insert(Loc);
      Loc->EscapeState |= EscapeOrigin | EscapeRet | EscapeParam;
      auto RetLoc = ValueToLocMap[I.getParent()->getParent()];
      if (RetLoc != nullptr) {
        Loc->insertEdge(RetLoc, 0);
        RetLoc->insertEdge(Loc, 0);
      }
    }
  }

  void updateLoc(ObjectLocation *Loc, Value *Op) {
    if (auto OpLoc = getOrCreateLocation(Op)) {
      Loc->insertEdge(OpLoc, 0);
      OpLoc->insertEdge(Loc, 0);
    }
  }

  void visitPHINode(PHINode &PI) {
    auto Loc = getOrCreateLocation(&PI);
    for (unsigned Idx = 0; Idx < PI.getNumIncomingValues(); Idx++) {
      updateLoc(Loc, PI.getIncomingValue(Idx));
    }
    // A preheader input gives the PHI a lifetime spanning iterations.
    // This alone does not publish the preheader object to the heap.
    LoopInfo &LI = LookupLoopInfo(*PI.getFunction());
    visitLoopCarriedAllocs(PI, LI, [this, &PI](Instruction *I) {
      auto *Source = getOrCreateLocation(I);
      Source->Escaped = true;
      Source->EscapedInst = &PI;
      Source->EscapeState |= EscapeLoop;
      escapeHeap(*Source);
    });
    if (Loop *L = LI.getLoopFor(PI.getParent());
        L && L->getHeader() == PI.getParent()) {
      for (unsigned Idx = 0; Idx < PI.getNumIncomingValues(); Idx++) {
        if (L->contains(PI.getIncomingBlock(Idx)))
          continue;
        ObjectLocation *In = getOrCreateLocation(PI.getIncomingValue(Idx));
        if (In && In->LoopDepth < L->getLoopDepth())
          Loc->markLoopEscape();
      }
    }
    enqueueUsers(&PI);
  }

  void visitSelectInst(SelectInst &SI) {
    auto Loc = getOrCreateLocation(&SI);
    updateLoc(Loc, SI.getTrueValue());
    updateLoc(Loc, SI.getFalseValue());
  }

  void visitExtractValueInst(ExtractValueInst &EVT) {
    if (!containsGCPtrType(EVT.getType())) {
      return;
    }
    Value *Src = EVT.getAggregateOperand();
    if (isa<StructType>(EVT.getType())) {
      handleMemcpyOrWriteAgg(&EVT, Src);
      return;
    }
    ObjectLocation *SrcLoc = getOrCreateLocation(Src);
    ObjectLocation *Loc = getOrCreateLocation(&EVT);
    if (SrcLoc) {
      if (SrcLoc->isParam()) {
        Loc->EscapedInst = &EVT;
        Loc->EscapeLoc.insert(SrcLoc);
        Loc->EscapeState |= EscapeOrigin | EscapeParam;
      }
      Loc->insertEdge(SrcLoc, 1);
      SrcLoc->insertEdge(Loc, -1);
    } else {
      markEscaped(Loc, &EVT);
    }
    enqueueUsers(&EVT);
  }

  void visitICmpInst(ICmpInst &I) {
    if (isNullEqualityCheck(I))
      return;
    escapeAllOperand(&I);
  }

  void visitInstruction(Instruction &I) { escapeAllOperand(&I); }

private:
  CallGraphUpdater *CGUpdater;

  Module *M;

  function_ref<LoopInfo &(Function &)> LookupLoopInfo;

  SmallVector<ObjectLocation *, 8> AllLocations;

  unsigned ArgsObjectNum = 0;

  unsigned MayReplaceObjectNum = 0;

  // Parameters, heap allocations and promoted allocas participate in edge
  // propagation. Only the heap allocation range is eligible for rewriting.
  unsigned ObjectLocationsEnd = 0;

  SmallVector<Instruction *, 8> Queue;

  SmallPtrSet<User *, 8> Visited;

  SmallSetVector<Function *, 8> SCCFunctions;
  SmallPtrSet<Function *, 4> SkippedFunctions;

  ObjectLocation *HeapLoc = nullptr;

  SmallVector<AllocaInst *, 8> StructCastToAS1;

  DenseMap<Value *, ObjectLocation *> ValueToLocMap;
  void enqueueUsers(Value *V) {
    Value *Base = findMemoryBasePointer(V);
    if (Base->getValueID() == llvm::Value::ConstantPointerNullVal) {
      return;
    }
    if (Base != V)
      ValueToLocMap[V] = ValueToLocMap[Base];

    for (Use &U : V->uses())
      if (Visited.insert(U.getUser()).second) {
        Queue.push_back(dyn_cast<Instruction>(U.getUser()));
      }
  }

  void escapeAllOperand(Instruction *I, CallBase *NoCaptureCall = nullptr) {
    unsigned IsClosureCall = 0;
    if (auto CI = dyn_cast<CallInst>(I)) {
      if (CI->getMetadata("IsClosureCall") &&
          !SkippedFunctions.contains(CI->getCalledFunction())) {
        IsClosureCall = 1;
      }
    }

    if (mayAccessGCReferences(I)) {
      if (auto Loc = getOrCreateLocation(I)) {
        markEscaped(Loc, I);
      }
    }
    if (IsClosureCall) {
        auto V = I->getOperand(0);
        if (auto Loc = getOrCreateLocation(V)) {
          Loc->setInfoEscaped(0);
        }
    }
    for (unsigned i = IsClosureCall; i < I->getNumOperands() - IsClosureCall;
         i++) {
      auto V = I->getOperand(i);
      // Other arguments can still capture the object, including through a
      // native pointer alias of a managed argument.
      if (!mayAccessGCReferences(V) &&
          !(NoCaptureCall && V->getType()->isPointerTy()))
        continue;
      if (auto Loc = getOrCreateLocation(V)) {
        if (NoCaptureCall && i < NoCaptureCall->arg_size() &&
            canBorrowManagedArgument(*NoCaptureCall, i)) {
          // The argument itself stays local. The callee can read or overwrite
          // any reachable reference, and even a readonly callee can return a
          // reference loaded from the argument.
          if (!NoCaptureCall->doesNotAccessMemory())
            Loc->setInfoEscaped(0);
          continue;
        }
        markEscaped(Loc, I);
      }
    }
  }

  void handleMemcpyOrWriteAgg(Value *P, Value *V) {
    auto VLoc = getOrCreateLocation(V);
    auto PLoc = getOrCreateLocation(P);
    if (!VLoc || !PLoc) {
      return;
    }

    if (VLoc->LoopDepth > PLoc->LoopDepth) {
      VLoc->setInfoEscaped(0);
    }
    PLoc->insertEdge(VLoc, 0);
    VLoc->insertEdge(PLoc, 0);
  }

  void handleGCWrite(IntrinsicInst *II) {
    Value *V = II->getOperand(0);
    Type *T = V->getType();
    if (!T->isPointerTy() || T->getPointerAddressSpace() != 1 ||
        isa<ConstantPointerNull>(V)) {
      return;
    }

    Value *P = II->getOperand(2); // 2: direct store pointer
    if (isUndefOrPoison(V)) {
      if (ObjectLocation *Loc = getOrCreateLocation(P))
        markEscaped(Loc, II);
      return;
    }
    auto VLoc = getOrCreateLocation(V);
    auto PLoc = getOrCreateLocation(P);
    if (VLoc == nullptr)
      return;
    if (PLoc == nullptr) {
      markEscaped(VLoc, II);
      return;
    }
    if (VLoc->LoopDepth > PLoc->LoopDepth) {
      VLoc->Escaped = true;
      VLoc->EscapedInst = II;
      VLoc->EscapeState = EscapeLoop;
      escapeHeap(*VLoc);
    }
    PLoc->insertEdge(VLoc, -1);
    VLoc->insertEdge(PLoc, 1);
  }

  void handleGCWriteStatic(IntrinsicInst *II) {
    Value *V = II->getOperand(0);
    Type *T = V->getType();
    if (!T->isPointerTy() || T->getPointerAddressSpace() != 1 ||
        isa<ConstantPointerNull>(V)) {
      return;
    }

    if (isUndefOrPoison(V)) {
      if (ObjectLocation *Loc = getOrCreateLocation(II->getOperand(1)))
        markEscaped(Loc, II);
      return;
    }
    auto Loc = getOrCreateLocation(V);
    if (!Loc)
      return;
    markEscaped(Loc, II);
  }

  void handleGCRead(IntrinsicInst *II, bool IsStatic) {
    Value *P = II->getArgOperand(IsStatic ? 0 : 1);
    handleLoad(P, II);
  }

  void handleGCWriteAgg(Instruction *I, bool IsStatic) {
    Value *P = I->getOperand(IsStatic ? 0 : 1);
    Value *V = I->getOperand(IsStatic ? 1 : 2);
    handleMemcpyOrWriteAgg(P, V);
  }

  void handleGCReadAgg(Instruction *I, bool IsStatic) {
    Value *P = I->getOperand(0);
    Value *V = I->getOperand(IsStatic ? 1 : 2);
    handleMemcpyOrWriteAgg(P, V);
  }

  void handleArrayCopyto(Instruction *I) {
    Value *P = I->getOperand(0);
    Value *V = I->getOperand(2);
    handleMemcpyOrWriteAgg(P, V);
  }

  bool handleCangjieSL(Instruction *I) {
    IntrinsicInst *II = dyn_cast<IntrinsicInst>(I);
    if (II) {
      switch (II->getIntrinsicID()) {
      case Intrinsic::cj_gcwrite_ref:
        handleGCWrite(II);
        return true;
      case Intrinsic::cj_gcwrite_static_ref:
        handleGCWriteStatic(II);
        return true;
      case Intrinsic::cj_gcwrite_struct:
        handleGCWriteAgg(II, false);
        return true;
      case Intrinsic::cj_gcwrite_static_struct:
      case Intrinsic::cj_assign_generic:
      case Intrinsic::cj_assign_local_generic:
      case Intrinsic::cj_copy_struct_field:
        handleGCWriteAgg(II, true);
        return true;
      case Intrinsic::cj_array_copy_ref:
      case Intrinsic::cj_array_copy_struct:
        handleArrayCopyto(I);
        return true;
      case Intrinsic::cj_gcread_ref:
        handleGCRead(II, false);
        return true;
      case Intrinsic::cj_gcread_static_ref:
        handleGCRead(II, true);
        return true;
      case Intrinsic::cj_gcread_struct:
        handleGCReadAgg(II, false);
        return true;
      case Intrinsic::cj_gcread_static_struct:
        handleGCReadAgg(II, true);
        return true;
      default:
        break;
      }
    }
    return false;
  }

  void walkEdge(ObjectLocation &Loc) const {
    if (Loc.Visited) {
      return;
    }

    SmallVector<ObjectLocation *, 8> VisitLoc;
    VisitLoc.push_back(&Loc);
    Loc.Visited = true;
    while (!VisitLoc.empty()) {
      auto CurLoc = VisitLoc.pop_back_val();
      bool PushCur = false;
      for (auto *EdgeLoc : CurLoc->EdgesSet) {
        int EdgeState = CurLoc->EscapeEdge(*EdgeLoc, CurLoc->EdgesMap[EdgeLoc]);
        if (EdgeState == 1) {
          VisitLoc.push_back(EdgeLoc);
          EdgeLoc->Visited = true;
        }
        if (EdgeState == -1 && PushCur == false) {
          VisitLoc.push_back(CurLoc);
          PushCur = true;
        }
      }
    }
  }

  void walkEdges() {
    deleteTempLocs();

    SmallVector<ObjectLocation *, 8> EscapedLoc;
    for (unsigned i = 0; i < ObjectLocationsEnd; i++) {
      EscapedLoc.push_back(AllLocations[i]);
    }
    if (HeapLoc != nullptr) {
      EscapedLoc.push_back(HeapLoc);
    }
    while (!EscapedLoc.empty()) {
      auto CurLoc = EscapedLoc.pop_back_val();
      walkEdge(*CurLoc);
    }
  }

  void deleteTempLocs() {
    if (SCCFunctions.size() != 1) {
      for (unsigned Index = 0; Index < ArgsObjectNum; Index++) {
        AllLocations[Index]->passEdges(false);
      }
    }
    // These locations may have interdependent relationships. To minimize
    // compilation time as much as possible, nodes with fewer reachable edges
    // need to be processed first
    llvm::sort(AllLocations.begin() + ObjectLocationsEnd,
               AllLocations.end(), [](ObjectLocation *L, ObjectLocation *R) {
                 return L->EdgesSet.size() < R->EdgesSet.size();
               });
    for (unsigned Index = ObjectLocationsEnd; Index < AllLocations.size();
         Index++) {
      ObjectLocation *CurLoc = AllLocations[Index];
      CurLoc->passEdges(true);
      AllLocations[Index] = nullptr;
      delete CurLoc;
    }
  }
};
}
class GCPtr;
static void memPtrspreadEscape(BasicBlock *BB, unsigned ES,
                               MapVector<GCPtr *, unsigned> &SuccBBInfo,
                               GCPtr *P, SmallVectorImpl<int> &Offset,
                               bool Direct);

static void countRefOffsets(StructType *ST, SmallVectorImpl<uint64_t> &Offsets,
                            uint64_t BaseOff, const DataLayout &DL,
                            unsigned Left, unsigned Right);

static void countArrayOffsets(ArrayType *AT, SmallVectorImpl<uint64_t> &Offsets,
                              uint64_t BaseOff, const DataLayout &DL,
                              unsigned Left, unsigned Right) {
  uint64_t Size = AT->getNumElements();
  Type *ElementType = AT->getElementType();
  uint64_t ElementSize = DL.getTypeAllocSize(ElementType).getFixedValue();
  if (!ElementSize || Right <= BaseOff)
    return;
  // A zero count denotes a dynamically sized payload.
  uint64_t Limit = 1 + (Right - BaseOff - 1) / ElementSize;
  Size = Size ? std::min(Size, Limit) : Limit;
  if (isa<PointerType>(ElementType)) {
    for (uint64_t Idx = 0; Idx < Size; Idx++) {
      uint64_t Off = BaseOff + Idx * ElementSize;
      if (Off >= Left && Off < Right) {
        Offsets.push_back(Off);
      }
    }
  } else if (StructType *ArrayStruct = dyn_cast<StructType>(ElementType)) {
    uint64_t DerivedOffset = DL.getStructLayout(ArrayStruct)->getSizeInBytes();
    for (uint64_t Idx = 0; Idx < Size; Idx++) {
      countRefOffsets(ArrayStruct, Offsets, BaseOff + Idx * DerivedOffset, DL,
                      Left, Right);
    }
  } else if (ArrayType *AET = dyn_cast<ArrayType>(ElementType)) {
    for (uint64_t Idx = 0; Idx < Size; Idx++) {
      countArrayOffsets(AET, Offsets, BaseOff + Idx * ElementSize, DL, Left,
                        Right);
    }
  }
}

static void countRefOffsets(StructType *ST, SmallVectorImpl<uint64_t> &Offsets,
                            uint64_t BaseOff, const DataLayout &DL,
                            unsigned Left, unsigned Right) {
  for (uint32_t Idx = 0; Idx < ST->getNumElements(); Idx++) {
    uint64_t Off = DL.getStructLayout(ST)->getElementOffset(Idx) + BaseOff;
    Type *ET = ST->getElementType(Idx);
    if (Off > Right) {
      return;
    }
    if (PointerType *EPT = dyn_cast<PointerType>(ET)) {
      if (isGCPointerType(EPT) && Off >= Left) {
        Offsets.push_back(Off);
      }
    } else if (StructType *EST = dyn_cast<StructType>(ET)) {
      countRefOffsets(EST, Offsets, Off, DL, Left, Right);
    } else if (ArrayType *AT = dyn_cast<ArrayType>(ET)) {
      countArrayOffsets(AT, Offsets, Off, DL, Left, Right);
    }
  }
}

class GCPtr {
public:
  explicit GCPtr(Value *Val, unsigned Depth, CJEscapeAnalysis &EAImpl)
      : P(Val), IsLoad(isa<LoadInst>(Val) || isa<ExtractValueInst>(Val)),
        IsPhiOrSelect(isa<PHINode>(Val) || isa<SelectInst>(Val)),
        LoopDepth(Depth), EA(EAImpl), Id(EAImpl.getNextId()) {
    if (IntrinsicInst *II = dyn_cast<IntrinsicInst>(Val))
      IsLoad |= II->getIntrinsicID() == Intrinsic::cj_gcread_ref;
  }

  virtual ~GCPtr() = default;

  virtual bool equal(GCPtr *V) { return V->isPtr() && (P == V->P); }

  // Size in bytes of the object this pointer refers to, lazily derived from
  // the defining instruction (GCNew / load / phi / select); 0 = unknown.
  virtual unsigned getObjSize();

  static GCPtr *get(Value *Val, CJEscapeAnalysis &EAImpl) {
    if (EAImpl.AllPtrLocInfo.count(Val)) {
      return EAImpl.AllPtrLocInfo[Val];
    }
    return nullptr;
  }

  static GCPtr *create(Value *Val, CJEscapeAnalysis &EAImpl,
                       LoopInfo *LI = nullptr) {
    if (Val->getValueID() == llvm::Value::ConstantPointerNullVal) {
      return nullptr;
    }
    int Off;
    Val = EAImpl.getBaseValue(Val, Off);
    if (EAImpl.AllPtrLocInfo.count(Val)) {
      return EAImpl.AllPtrLocInfo[Val];
    }
    unsigned LD = 0;
    if (LoadInst *Load = dyn_cast<LoadInst>(Val)) {
      GCPtr *Src = GCPtr::create(Load->getPointerOperand(), EAImpl, LI);
      // if Src is nullptr, Load inst escaped.
      if (Src != nullptr) {
        LD = Src->LoopDepth;
      }
    } else if (Instruction *I = dyn_cast<Instruction>(Val)) {
      if (LI != nullptr) {
        LD = getPointerLoopDepth(I, *LI);
      }
    }
    GCPtr *New = new GCPtr(Val, LD, EAImpl);
    if (EAImpl.isEscapedValue(Val)) {
      Function *CurFunc = EAImpl.ProcessedFunc;
      EAImpl.setEscaped(New, &CurFunc->getEntryBlock());
    }
    EAImpl.AllPtrLocInfo[Val] = New;
    return New;
  }

  virtual bool isPtr() { return true; }

  void setInfoEscaped() { InfoEscapeInfo = true; }

  bool isInitializing() { return InitializeFlag == Initializing; }

  void setInitializing() { InitializeFlag = Initializing; }

  bool isInitialized() { return InitializeFlag == Initialized; }

  void setInitialized() { InitializeFlag = Initialized; }

  bool isLoad() { return IsLoad; }

  bool isPhiOrSelect() { return IsPhiOrSelect; }

  virtual bool isDerivedPtr() { return IsLoad || IsPhiOrSelect; }

  unsigned getDirectSpread() { return DirectSpread; }

  bool canSpread(GCPtr *V, unsigned ES) {
    return V->isDerivedPtr() && ES > V->getDirectSpread();
  }

  bool isInfoEscaped() { return InfoEscapeInfo; }

  virtual void spreadInfoEscape(BasicBlock *BB, unsigned ES,
                                MapVector<GCPtr *, unsigned> &SuccBBInfo,
                                bool Direct = true) {
    if (isDerivedPtr() && Direct && DirectSpread < InfoEscaped) {
      DirectSpread = InfoEscaped;
    } else if (SuccBBInfo.count(this) && SuccBBInfo[this] >= InfoEscaped) {
      return;
    }
    if (SuccBBInfo[this] < InfoEscaped) {
      SuccBBInfo[this] = InfoEscaped;
    }
    for (unsigned It = 0; It < MPs.size(); ++It) {
      if (!SuccBBInfo.count(MPs[It]) || SuccBBInfo[MPs[It]] < ES) {
        SuccBBInfo[MPs[It]] = ES;
        MPs[It]->spreadEscape(BB, ES, SuccBBInfo, true);
      }
    }
    if (Direct) {
      for (auto &KV : BaseValue) {
        GCPtr *V = KV.first;
        V->spreadInfoEscape(BB, ES, SuccBBInfo, true);
      }
    }
    if (Alias.size() != 0) {
      for (auto &KV : Alias) {
        GCPtr *V = KV.first;
        V->spreadInfoEscape(BB, ES, SuccBBInfo, false);
      }
    }
    for (GCPtr *V : InfoEscapedVec) {
      V->spreadInfoEscape(BB, ES, SuccBBInfo, Direct);
    }
  }

  virtual void spreadMemEscape(BasicBlock *BB, unsigned ES,
                               MapVector<GCPtr *, unsigned> &SuccBBInfo,
                               SmallVectorImpl<int> &Offsets,
                               bool Direct = true) {
    if (!EA.tryMarkSpreadVisited(this, ES, Direct, Offsets)) {
      return;
    }
    int CurOffset = Offsets.pop_back_val();
    if (CurOffset >= 0) {
      Offsets.push_back(CurOffset);
      memPtrspreadEscape(BB, ES, SuccBBInfo, this, Offsets, Direct);
      return;
    }
    if (isPhiOrSelect()) {
      if (Offsets.size() > 0) {
        for (unsigned I = 0; I < MPs.size(); ++I)
          MPs[I]->spreadMemEscape(BB, ES, SuccBBInfo, Offsets, Direct);
        for (GCPtr *V : InfoEscapedVec) {
          for (unsigned I = 0; I < V->MPs.size(); ++I)
            V->MPs[I]->spreadMemEscape(BB, ES, SuccBBInfo, Offsets, Direct);
        }
      } else {
        for (unsigned I = 0; I < MPs.size(); ++I)
          MPs[I]->spreadEscape(BB, ES, SuccBBInfo, true);
        for (GCPtr *V : InfoEscapedVec) {
          for (unsigned I = 0; I < V->MPs.size(); ++I)
            V->MPs[I]->spreadEscape(BB, ES, SuccBBInfo, Direct);
        }
      }
      Offsets.push_back(CurOffset);
      if (Direct) {
        for (auto &KV : BaseValue) {
          GCPtr *V = KV.first;
          V->spreadMemEscape(BB, ES, SuccBBInfo, Offsets, Direct);
        }
      }
      for (auto &KV : Alias) {
        GCPtr *V = KV.first;
        V->spreadMemEscape(BB, ES, SuccBBInfo, Offsets, Direct);
      }
      return;
    }
    if (Offsets.size() > 0) {
      for (unsigned I = 0; I < MPs.size(); ++I)
        MPs[I]->spreadMemEscape(BB, ES, SuccBBInfo, Offsets, Direct);
      if (Direct) {
        for (auto &KV : BaseValue) {
          GCPtr *V = KV.first;
          for (unsigned I = 0; I < V->MPs.size(); ++I)
            V->MPs[I]->spreadMemEscape(BB, ES, SuccBBInfo, Offsets,
                                       Direct);
        }
      }
      for (auto &KV : Alias) {
        GCPtr *V = KV.first;
        for (unsigned I = 0; I < V->MPs.size(); ++I)
          V->MPs[I]->spreadMemEscape(BB, ES, SuccBBInfo, Offsets, Direct);
      }
      for (GCPtr *V : InfoEscapedVec) {
        for (unsigned I = 0; I < V->MPs.size(); ++I)
          V->MPs[I]->spreadMemEscape(BB, ES, SuccBBInfo, Offsets, Direct);
      }
      Offsets.push_back(CurOffset);
    } else {
      for (unsigned I = 0; I < MPs.size(); ++I)
        MPs[I]->spreadEscape(BB, ES, SuccBBInfo, true);
      if (Direct) {
        for (auto &KV : BaseValue) {
          GCPtr *V = KV.first;
          for (unsigned I = 0; I < V->MPs.size(); ++I)
            V->MPs[I]->spreadEscape(BB, ES, SuccBBInfo, true);
        }
      }
      for (auto &KV : Alias) {
        GCPtr *V = KV.first;
        for (unsigned I = 0; I < V->MPs.size(); ++I)
          V->MPs[I]->spreadEscape(BB, ES, SuccBBInfo, Direct);
      }
      for (GCPtr *V : InfoEscapedVec) {
        for (unsigned I = 0; I < V->MPs.size(); ++I)
          V->MPs[I]->spreadEscape(BB, ES, SuccBBInfo, Direct);
      }
      Offsets.push_back(CurOffset);
    }
  }

  virtual void spreadEscape(BasicBlock *BB, unsigned ES,
                            MapVector<GCPtr *, unsigned> &SuccBBInfo,
                            bool Direct) {
    if (isDerivedPtr() && Direct && DirectSpread < ES) {
      DirectSpread = ES;
    }

    for (unsigned It = 0; It < MPs.size(); ++It) {
      if (!SuccBBInfo.count(MPs[It]) || SuccBBInfo[MPs[It]] < ES) {
        SuccBBInfo[MPs[It]] = ES;
        MPs[It]->spreadEscape(BB, ES, SuccBBInfo, true);
      }
    }
    // is direct escape
    if (isDerivedPtr() && Direct) {
      for (auto &KV : BaseValue) {
        GCPtr *V = KV.first;
        if (!SuccBBInfo.count(V) || SuccBBInfo[V] < ES ||
            canSpread(V, ES)) {
          SuccBBInfo[V] = ES;
          V->spreadEscape(BB, ES, SuccBBInfo, true);
        }
      }
    }
    if (Alias.size() != 0) {
      for (auto &KV : Alias) {
        GCPtr *V = KV.first;
        if (!SuccBBInfo.count(V) || SuccBBInfo[V] < ES) {
          SuccBBInfo[V] = ES;
          V->spreadEscape(BB, ES, SuccBBInfo, false);
        }
      }
    }
    for (GCPtr *V : InfoEscapedVec) {
      V->spreadInfoEscape(BB, ES, SuccBBInfo, Direct);
    }
  }

  void insertMem(GCPtr *MP) { MPs.push_back(MP); }

  // Base Value Ptr
  Value *P;
  bool IsLoad;
  bool IsPhiOrSelect;
  unsigned DirectSpread = NotEscape;
  bool InfoEscapeInfo = false;
  int MemOff = 0;
  InitializeState InitializeFlag = NotInitialize;
  unsigned LoopDepth;
  CJEscapeAnalysis &EA;
  // Stable unique id (assigned in IR-visit order)
  unsigned Id;
  // Size in bytes of the object this pointer refers to (0 = unknown). An offset
  // larger than the object itself cannot be a legitimate field offset, so it
  // will collapse to the escape-all value.
  unsigned ObjSize = 0;
  // for load
  MapVector<GCPtr *, SmallSet<uint64_t, 2>> BaseValue;
  // Ptr's memPtr info
  SmallVector<GCPtr *, 8> MPs;
  // pass to other instruction, such as
  // %3 = phi [%1, %bb1], [%2, %bb2]
  // which %1， %2's obj Alias stored %3.
  // Value is the offset of %1's base and %3
  MapVector<GCPtr *, SmallSet<int, 2>> Alias;
  SmallSetVector<GCPtr *, 8> InfoEscapedVec;
};

// The object size is computed iteratively by EscapeAnalysisImpl::
// computeAllObjSizes() before propagation.
unsigned GCPtr::getObjSize() { return ObjSize; }

class MemPtr final : public GCPtr {
public:
  explicit MemPtr(Value *Val, uint32_t Off, unsigned Depth,
                  CJEscapeAnalysis &EAImpl, GCPtr *P)
      : GCPtr(Val, Depth, EAImpl) {
    Offset = Off;
    Base = P;
  }

  ~MemPtr() override = default;

  static MemPtr *create(Value *Val, int Off, CJEscapeAnalysis &EAImpl,
                        LoopInfo *LI = nullptr, bool needInsert = true) {
    // Normalize extreme offsets to the unique escape-all value (-1):
    // negative offsets and offsets beyond the effective bound are not
    // meaningful for individual fields.
    if (Off < 0) {
      Off = -1;
    }
    int RawOff = Off;
    GCPtr *P = GCPtr::create(Val, EAImpl, LI);
    if (P == nullptr)
      return nullptr;
    if (Off > 0) {
      unsigned ObjSize = P->getObjSize();
      unsigned Bound = ObjSize ? ObjSize : getSpreadOffsetBound(EAImpl);
      if (Off > static_cast<int>(Bound))
        Off = -1;
    }
    // If the raw offset exceeds the current bound but a MemPtr was already
    // created at that exact offset (e.g., during initialize under the looser
    // pre-sizing bound), reuse it. Collapsing to -1 here would orphan the
    // existing MemPtr and its DefineValues from the offset-precise channel.
    if (Off == -1 && RawOff > 0) {
      auto RawIt = EAImpl.AllMemLocInfo.find(std::make_pair(Val, RawOff));
      if (RawIt != EAImpl.AllMemLocInfo.end()) {
        MemPtr *M = RawIt->second;
        if (needInsert && !M->InsertedIntoMPs) {
          P->insertMem(M);
          M->InsertedIntoMPs = true;
        }
        return M;
      }
    }
    auto CacheIt = EAImpl.AllMemLocInfo.find(std::make_pair(Val, Off));
    if (CacheIt != EAImpl.AllMemLocInfo.end()) {
      MemPtr *M = CacheIt->second;
      // A MemPtr may first be created by an alias/weak path with
      // needInsert=false; backfill MPs when a later direct/strong path needs
      // the slot to be visible to base-escape enumeration.
      if (needInsert && !M->InsertedIntoMPs) {
        P->insertMem(M);
        M->InsertedIntoMPs = true;
      }
      return M;
    }
    MemPtr *New = new MemPtr(Val, Off, P->LoopDepth, EAImpl, P);
    EAImpl.AllMemLocInfo[std::make_pair(Val, Off)] = New;
    if (needInsert) {
      P->insertMem(New);
      New->InsertedIntoMPs = true;
    }
    return New;
  }

  bool equal(GCPtr *V) override {
    if (V->isPtr()) {
      return false;
    }
    MemPtr *M = reinterpret_cast<MemPtr *>(V);
    return (M->P == P) && (M->Offset == Offset);
  }

  bool isPtr() override { return false; }

  // A memory location lives inside its base object, so it shares its size.
  unsigned getObjSize() override { return Base->getObjSize(); }

  void insertDefine(BasicBlock *BB, GCPtr *Val) {
    DefineValues[BB].push_back(Val);
  }

  // Propagate escape through the Base->BaseValue edges (strong propagation,
  // only meaningful when Direct). Shared by the three MemPtr spread methods.
  void spreadBaseValues(BasicBlock *BB, unsigned ES,
                        MapVector<GCPtr *, unsigned> &SuccBBInfo,
                        SmallVectorImpl<int> &Offsets, bool Direct) {
    if (!Direct)
      return;
    for (auto &KV : Base->BaseValue) {
      GCPtr *V = KV.first;
      for (auto BaseValueOffset : Base->BaseValue[V]) {
        Offsets.push_back(BaseValueOffset + Offset);
        V->spreadMemEscape(BB, ES, SuccBBInfo, Offsets);
        Offsets.pop_back();
      }
    }
  }

  // Propagate escape through the Base->Alias edges (weak propagation).
  // Shared by the three MemPtr spread methods.
  void spreadAliases(BasicBlock *BB, unsigned ES,
                     MapVector<GCPtr *, unsigned> &SuccBBInfo,
                     SmallVectorImpl<int> &Offsets) {
    if (Base->Alias.size() == 0)
      return;
    for (auto &KV : Base->Alias) {
      GCPtr *V = KV.first;
      for (auto AliasOffset : Base->Alias[V]) {
        if (Offset < AliasOffset)
          continue;
        if (AliasOffset != -1)
          Offsets.push_back(Offset - AliasOffset);
        else
          Offsets.push_back(AliasOffset); // == -1, escape-all offset
        V->spreadMemEscape(BB, ES, SuccBBInfo, Offsets, false);
        Offsets.pop_back();
      }
    }
  }

  void spreadInfoEscape(BasicBlock *BB, unsigned ES,
                        MapVector<GCPtr *, unsigned> &SuccBBInfo,
                        bool Direct = true) override {
    if (isDerivedPtr() && Direct && DirectSpread < InfoEscaped) {
      DirectSpread = InfoEscaped;
    } else if (SuccBBInfo.count(this) && SuccBBInfo[this] >= InfoEscaped) {
      return;
    }
    if (SuccBBInfo[this] < InfoEscaped) {
      SuccBBInfo[this] = InfoEscaped;
    }
    for (auto &DefineMap : DefineValues) {
      for (GCPtr *Define : DefineMap.second) {
        if (!SuccBBInfo.count(Define) || SuccBBInfo[Define] < InfoEscaped) {
          Define->spreadInfoEscape(BB, Escaped, SuccBBInfo, Direct);
        }
      }
    }
    SmallVector<int, 8> Offsets;
    Offsets.push_back(-1); // -1 Escaped All
    Offsets.push_back(Offset);
    Base->spreadMemEscape(BB, ES, SuccBBInfo, Offsets, Direct);
    Offsets.pop_back();
    if (Offset < 0) {
      return;
    }
    spreadBaseValues(BB, ES, SuccBBInfo, Offsets, Direct);
    spreadAliases(BB, ES, SuccBBInfo, Offsets);
  }

  void spreadMemEscape(
      BasicBlock *BB, unsigned ES, MapVector<GCPtr *, unsigned> &SuccBBInfo,
      SmallVectorImpl<int> &Offsets, bool Direct) override {
    if (!EA.tryMarkSpreadVisited(this, ES, Direct, Offsets)) {
      return;
    }
    int CurOffset = Offsets.back();
    for (auto &DefineMap : DefineValues) {
      for (GCPtr *Define : DefineMap.second) {
        if ((Offsets.size() == 1) && Define->isPtr()) {
          MemPtr *MPtr = MemPtr::create(Define->P, CurOffset, EA);
          if ((MPtr != nullptr) &&
              (!SuccBBInfo.count(MPtr) || SuccBBInfo[MPtr] < ES)) {
            SuccBBInfo[MPtr] = ES;
            MPtr->spreadEscape(BB, ES, SuccBBInfo, true);
          }
          continue;
        }
        Define->spreadMemEscape(BB, ES, SuccBBInfo, Offsets);
      }
    }
    // Depth-limit the cumulative offset path: beyond MaxSpreadDepth, collapse
    // to the escape-all offset (-1) so the number of distinct (node, Offsets)
    // states stays bounded.
    int LimitedOffset = (Offsets.size() < MaxSpreadDepth)? Offset : -1;
    Offsets.push_back(LimitedOffset);
    Base->spreadMemEscape(BB, ES, SuccBBInfo, Offsets, Direct);
    Offsets.pop_back();
    if (Offset < 0) {
      return;
    }
    spreadBaseValues(BB, ES, SuccBBInfo, Offsets, Direct);
    spreadAliases(BB, ES, SuccBBInfo, Offsets);
  }

  void spreadEscape(BasicBlock *BB, unsigned ES,
                    MapVector<GCPtr *, unsigned> &SuccBBInfo,
                    bool Direct) override {
    if (isDerivedPtr() && Direct && DirectSpread < ES) {
      DirectSpread = ES;
    }
    for (auto &DefineMap : DefineValues) {
      for (GCPtr *Define : DefineMap.second) {
        if (!SuccBBInfo.count(Define) || SuccBBInfo[Define] < ES ||
            canSpread(Define, ES)) {
          SuccBBInfo[Define] = ES;
          Define->spreadEscape(BB, ES, SuccBBInfo, true);
        }
      }
    }
    if (Offset < 0 || Base->InfoEscapedVec.size() != 0) {
      Base->spreadInfoEscape(BB, Escaped, SuccBBInfo, Direct);
      return;
    }
    SmallVector<int, 8> Offsets;
    spreadBaseValues(BB, ES, SuccBBInfo, Offsets, Direct);

    spreadAliases(BB, ES, SuccBBInfo, Offsets);
  }

  bool isDerivedPtr() override { return Base->isDerivedPtr(); }
  GCPtr *Base;
  int Offset;
  bool InsertedIntoMPs = false;
  MapVector<BasicBlock *, SmallVector<GCPtr *>> DefineValues;
};

static void memPtrspreadEscape(
    BasicBlock *BB, unsigned ES, MapVector<GCPtr *, unsigned> &SuccBBInfo,
    GCPtr *P, SmallVectorImpl<int> &Offsets, bool Direct) {
  int CurOffset = Offsets.back();
  MemPtr *MPtr = MemPtr::create(P->P, CurOffset, P->EA, nullptr, Direct);
  if (MPtr == nullptr) {
    return;
  }
  if (Offsets.size() == 1) {
    if (!SuccBBInfo.count(MPtr) || SuccBBInfo[MPtr] < ES) {
      SuccBBInfo[MPtr] = ES;
      MPtr->spreadEscape(BB, ES, SuccBBInfo, Direct);
    }
  } else {
    Offsets.pop_back();
    MPtr->spreadMemEscape(BB, ES, SuccBBInfo, Offsets, Direct);
    Offsets.push_back(CurOffset);
  }
}

// Return true if a concrete Back above the per-object bound should be kept in
// the visited key instead of being collapsed to -1. This is needed when the
// current state can materialize a MemPtr whose raw offset was already created
// (e.g., during initialize under the looser pre-sizing bound). Collapsing such
// a Back would make two different raw backs share the same memo key and skip
// the second one.
//
// GCPtr::spreadMemEscape materializes MemPtr(P->P, Back) through
// memPtrspreadEscape. MemPtr::spreadMemEscape does not create (P->P, Back),
// but its define branch (Offsets.size() == 1) and the recursive spread through
// pointer Defines can materialize MemPtr(Define->P, Back). Check both so
// MemPtr-layer memoization does not collapse distinct raw targets that are
// already registered.
static bool shouldKeepConcreteBack(CJEscapeAnalysis &EA, GCPtr *P, int Back) {
  if (P->isPtr())
    return EA.AllMemLocInfo.count(std::make_pair(P->P, Back));

  MemPtr *M = static_cast<MemPtr *>(P);
  for (auto &DefineMap : M->DefineValues)
    for (GCPtr *Define : DefineMap.second)
      if (Define->isPtr() &&
          EA.AllMemLocInfo.count(std::make_pair(Define->P, Back)))
        return true;
  return false;
}

void CJEscapeAnalysis::setInfoEscaped(GCPtr *GP, BasicBlock *BB) {
  if (!GP) {
    return;
  }
  GP->setInfoEscaped();
  if (!EscapeBBInfo[BB].count(GP)) {
    EscapeBBInfo[BB][GP] = NotEscape;
  }
}

bool CJEscapeAnalysis::tryMarkSpreadVisited(GCPtr *P, unsigned ES, bool Direct,
                                            SmallVectorImpl<int> &Offsets) {
  int Back = Offsets.empty() ? 0 : Offsets.back();
  if (Back < 0) {
    Back = -1; // normalize escape-all offsets
  } else if (Back > 0) {
    // Per-object bound: an offset beyond the current node's own object size
    // is not a legitimate field offset. Falls back to the global bound when
    // the object size is unknown.
    unsigned ObjSize = P->getObjSize();
    unsigned Bound = ObjSize ? ObjSize : getSpreadOffsetBound(*this);
    if (Back > static_cast<int>(Bound) &&
        !shouldKeepConcreteBack(*this, P, Back))
      Back = -1;
  }
  unsigned DepthBucket = Offsets.size() > MaxSpreadDepth ? MaxSpreadDepth
                                                         : Offsets.size();
  // Pack the state into a compact integer key:
  //   Id (32 bits) | Reserved (11 bits) | Direct (1 bit) | ES (2 bits)
  //   | Back+1 (13 bits) | DepthBucket (5 bits).
  // Id occupies the high 32 bits. The Reserved field spans the 22nd through
  // 32nd bits (0-based bit 21..31) and must remain zero for future expansion.
  // Id is the stable unique id assigned at GCPtr construction; Back+1 keeps
  // the escape-all (-1) offset addressable.
  uint64_t BaseKey = ((uint64_t)P->Id << 32) | // Id: bits 32..63
                     ((uint64_t)(ES & 0x3) << 18) |
                     ((uint64_t)(Back + 1) << 5) |
                     (DepthBucket & 0x1F);
  uint64_t TrueKey = BaseKey | (1ULL << 20); // Direct bit: bit 20

  // Direct==true is strictly stronger than Direct==false for the same state:
  // it performs all Direct==false propagation plus the BaseValue/needInsert
  // work. Therefore a Direct==false visit is redundant once a Direct==true
  // visit of the same state has happened, while a Direct==true visit is never
  // covered by an earlier Direct==false visit.
  if (Direct) {
    return SpreadVisited.insert(TrueKey).second;
  }
  if (SpreadVisited.count(TrueKey))
    return false;
  return SpreadVisited.insert(BaseKey).second;
}

Value *CJEscapeAnalysis::getBaseValue(Value *CV, int &Offset) {
  Offset = 0;
  bool InfoEscapeInfo = false;
  Value *V = CV;
  while (true) {
    if (auto *CI = dyn_cast<CastInst>(V)) {
      if (!CI->getType()->isPointerTy()) { // ptr2int
        V = CI->getOperand(0);
        continue;
      }
      // UncolorIfGCPtr (IRBuilder.cj / llvm::uncolorIfGCPtr) may emit either
      //   inttoptr(and(ptrtoint(P), AddressMask))  or  llvm.ptrmask(P, AddressMask)
      // still in addrspace(1).  That value is the same managed object as P, not a
      // new base.  Without look-through, PEA attaches the gcwrite escape edge to
      // the peel result instead of P (NewObject), so P is stack-promoted while a
      // coloured stack address is stored into a heap RawArray (startupcolour
      // sigSlot; same family as tzinit EXIT peel).  Mirror 759e055b in
      // CJRewriteStatepoint::findBaseDefiningValue.
      if (auto *ITP = dyn_cast<IntToPtrInst>(CI)) {
        if (isGCPointerType(ITP->getType())) {
          if (auto *BO = dyn_cast<BinaryOperator>(ITP->getOperand(0))) {
            if (BO->getOpcode() == Instruction::And) {
              Value *Op0 = BO->getOperand(0);
              Value *Op1 = BO->getOperand(1);
              ConstantInt *Mask = dyn_cast<ConstantInt>(Op1);
              Value *IntOp = Op0;
              if (!Mask) {
                Mask = dyn_cast<ConstantInt>(Op0);
                IntOp = Op1;
              }
              // AddressMask = (1<<48)-1, or any low-bits-only mask of the same form.
              if (Mask && (Mask->getValue().isMask() ||
                           Mask->getZExtValue() == 0x0000FFFFFFFFFFFFULL)) {
                Value *Src = nullptr;
                if (auto *PTI = dyn_cast<PtrToIntInst>(IntOp))
                  Src = PTI->getPointerOperand();
                else if (auto *PTI =
                             dyn_cast<PtrToIntInst>(IntOp->stripPointerCasts()))
                  Src = PTI->getPointerOperand();
                if (Src && Src->getType()->isPointerTy() &&
                    isGCPointerType(Src->getType())) {
                  V = Src;
                  continue;
                }
              }
            }
          }
        }
      }
      V = CI->stripPointerCasts();
      // If we find a cast instruction here, it means we've found a cast which
      // is not simply a pointer cast (i.e. an inttoptr).
      if (isa<IntToPtrInst>(V)) {
        V = CI->getOperand(0);
      }
    } else if (auto *II = dyn_cast<IntrinsicInst>(V)) {
      if (II->getIntrinsicID() != Intrinsic::ptrmask ||
          !isGCPointerType(II->getType()))
        break;
      V = II->getArgOperand(0);
    } else if (auto *GEP = dyn_cast<GEPOperator>(V)) {
      const DataLayout &DL = ProcessedFunc->getParent()->getDataLayout();
      APInt GEPOffset(DL.getIndexSizeInBits(GEP->getPointerAddressSpace()), 0);
      if (GEP->accumulateConstantOffset(DL, GEPOffset) &&
          GEPOffset.getLimitedValue() <=
              static_cast<uint64_t>(std::numeric_limits<int>::max() - Offset)) {
        Offset += static_cast<int>(GEPOffset.getZExtValue());
      } else {
        InfoEscapeInfo = true;
      }
      V = GEP->getPointerOperand();
    } else if (auto *CE = dyn_cast<ConstantExpr>(V)) {
      if (CE->getOpcode() == Instruction::IntToPtr)
        break;
      V = CE->getOperand(0);
    } else {
      break;
    }
  }
  if (InfoEscapeInfo) {
    Offset = -1;
  }
  return V;
}

bool CJEscapeAnalysis::isEscapedValue(Value *V) {
  int Offset = 0;
  Value *Base = getBaseValue(V, Offset);
  if (isa<Argument>(Base)) {
    return true;
  }
  if (isa<GlobalVariable>(Base) || isa<ConstantExpr>(Base)) {
    Type *PointeeType = getCJPointeeType(Base);
    return !PointeeType || containsGCPtrType(PointeeType);
  }
  return false;
}

// An escaping object may stay virtual up to a single conditional publication.
// Check *all* uses independently of the escape graph. In particular an escape
// fact for a block says nothing about observations on a later join or backedge.
class ColdMaterialization {
  CallInst &Object;
  const DataLayout &DL;
  StructType *Layout;
  CallBase *Sink = nullptr;
  SmallVector<GetElementPtrInst *, 8> Addresses;
  struct Access {
    Instruction *Inst;
    unsigned Field;
    bool Write;
  };
  SmallVector<Access, 16> Accesses;

  bool collectField(GetElementPtrInst &Addr) {
    APInt Offset(DL.getIndexSizeInBits(1), 0);
    if (!Addr.getType()->isPointerTy() ||
        !Addr.accumulateConstantOffset(DL, Offset))
      return false;
    uint64_t Byte =
        Offset.getZExtValue() - getObjectHeadSize(*Object.getModule());
    const StructLayout *SL = DL.getStructLayout(Layout);
    if (Byte >= SL->getSizeInBytes())
      return false;
    unsigned Field = SL->getElementContainingOffset(Byte);
    if (SL->getElementOffset(Field) != Byte)
      return false;
    Type *Ty = Layout->getElementType(Field);
    bool Ref = Ty->isPointerTy() && Ty->getPointerAddressSpace() == 1;
    if (!Ref && !Ty->isIntegerTy() && !Ty->isFloatingPointTy())
      return false;

    for (Use &U : Addr.uses()) {
      auto *I = cast<Instruction>(U.getUser());
      bool Write = false;
      if (auto *L = dyn_cast<LoadInst>(I)) {
        if (!L->isSimple() || L->getType() != Ty)
          return false;
      } else if (auto *S = dyn_cast<StoreInst>(I)) {
        if (!S->isSimple() ||
            U.getOperandNo() != StoreInst::getPointerOperandIndex() ||
            S->getValueOperand()->getType() != Ty)
          return false;
        Write = true;
      } else if (auto *II = dyn_cast<IntrinsicInst>(I)) {
        if (!Ref || II->hasOperandBundles())
          return false;
        if (II->getIntrinsicID() == Intrinsic::cj_gcwrite_ref) {
          if (II->arg_size() != 4 || U.getOperandNo() != 2 ||
              II->getArgOperand(1) != &Object)
            return false;
          auto *Strength = dyn_cast<ConstantInt>(II->getArgOperand(3));
          if (!Strength || !Strength->equalsInt(cangjie::GCWriteRef::Strong))
            return false;
          Write = true;
        } else if (II->getIntrinsicID() != Intrinsic::cj_gcread_ref ||
                   U.getOperandNo() != 1 || II->getArgOperand(0) != &Object)
          return false;
      } else {
        return false;
      }
      Accesses.push_back({I, Field, Write});
    }
    Addresses.push_back(&Addr);
    return true;
  }

  bool collectUses() {
    for (Use &U : Object.uses()) {
      if (auto *GEP = dyn_cast<GetElementPtrInst>(U.getUser())) {
        if (U.getOperandNo() != 0 || !collectField(*GEP))
          return false;
        continue;
      }
      auto *CB = dyn_cast<CallBase>(U.getUser());
      if (!CB || !CB->isArgOperand(&U) || CB->hasOperandBundles() ||
          isa<CallBrInst>(CB) || CB->isInlineAsm())
        return false;
      auto ID = CB->getIntrinsicID();
      if (ID == Intrinsic::cj_gcwrite_ref || ID == Intrinsic::cj_gcread_ref) {
        // Paired base of an access checked by collectField. Reject self
        // stores, unrelated destinations and opaque interior pointers.
        unsigned Base = ID == Intrinsic::cj_gcwrite_ref ? 1 : 0;
        auto *GEP = dyn_cast<GetElementPtrInst>(CB->getArgOperand(Base + 1));
        if (U.getOperandNo() != Base || !GEP ||
            GEP->getPointerOperand() != &Object)
          return false;
        continue;
      }
      if (ID != Intrinsic::not_intrinsic && ID != Intrinsic::cj_throw_exception &&
          !(ID == Intrinsic::cj_gcwrite_static_ref && U.getOperandNo() == 0))
        return false;
      if (Sink && Sink->getParent() != CB->getParent())
        return false;
      if (!Sink || (CB != Sink && CB->comesBefore(Sink)))
        Sink = CB;
    }
    return Sink != nullptr;
  }

  bool conditionalSink() const {
    BasicBlock *Cold = Sink->getParent();
    if (Cold == Object.getParent() || Cold->isEHPad())
      return false;
    BasicBlock *Pred = Cold->getSinglePredecessor();
    if (!Pred)
      return false;
    auto *Branch = dyn_cast<CondBrInst>(Pred->getTerminator());
    if (!Branch || Branch->getSuccessor(0) == Branch->getSuccessor(1))
      return false;
    uint64_t True, False;
    if (extractBranchWeights(*Branch, True, False))
      return Branch->getSuccessor(0) == Cold ? True < False : False < True;
    // Unprofiled error paths commonly have no branch metadata.
    return Sink->hasFnAttr(Attribute::Cold) || Sink->doesNotReturn() ||
           Sink->getIntrinsicID() == Intrinsic::cj_throw_exception ||
           isa<UnreachableInst>(Cold->getTerminator()) || !Accesses.empty();
  }

  bool lastUseOnPath(unsigned &Remaining) const {
    BasicBlock *Cold = Sink->getParent();
    SmallPtrSet<BasicBlock *, 16> Observed;
    Observed.insert(Cold);
    for (const Access &A : Accesses) {
      if (A.Inst->getParent() == Cold && !A.Inst->comesBefore(Sink))
        return false;
      Observed.insert(A.Inst->getParent());
    }
    // Follow normal and unwind successors. Another execution of the original
    // allocation starts a new identity. Until then no access or publication
    // may be reachable, even through an irreducible cycle.
    SmallPtrSet<BasicBlock *, 16> Seen;
    Seen.insert(Object.getParent());
    SmallVector<BasicBlock *, 16> Work(successors(Cold));
    while (!Work.empty()) {
      BasicBlock *BB = Work.pop_back_val();
      if (!Seen.insert(BB).second)
        continue;
      if (!Remaining || Observed.contains(BB))
        return false;
      --Remaining;
      append_range(Work, successors(BB));
    }
    return true;
  }

  void rewrite(DominatorTree &DT) {
    Function *F = Object.getFunction();
    IRBuilder<> Entry(&*F->getEntryBlock().getFirstInsertionPt());
    IRBuilder<> Init(&Object);
    SmallVector<AllocaInst *, 8> Slots(Layout->getNumElements(), nullptr);
    SmallBitVector Written(Slots.size());
    for (const Access &A : Accesses) {
      Type *Ty = Layout->getElementType(A.Field);
      auto *&Slot = Slots[A.Field];
      if (!Slot) {
        Slot = Entry.CreateAlloca(Ty, nullptr, "pea.field");
        Init.CreateStore(Constant::getNullValue(Ty), Slot);
      }
      IRBuilder<> B(A.Inst);
      if (A.Write) {
        Written.set(A.Field);
        B.CreateStore(A.Inst->getOperand(0), Slot);
      } else {
        A.Inst->replaceAllUsesWith(B.CreateLoad(Ty, Slot));
      }
      A.Inst->eraseFromParent();
    }
    for (auto *Addr : Addresses)
      Addr->eraseFromParent();

    // Move the original call (including its ABI and debug location) once.
    // Keep AS1 values live across this safepoint and replay strong barriers
    // on the new heap destination. Unwritten fields are already zeroed.
    Object.moveBefore(Sink->getIterator());
    IRBuilder<> B(Sink);
    for (int I : Written.set_bits()) {
      Type *Ty = Layout->getElementType(I);
      Value *V = B.CreateLoad(Ty, Slots[I]);
      uint64_t Offset = getObjectHeadSize(*F->getParent()) +
                        DL.getStructLayout(Layout)->getElementOffset(I);
      Value *Addr = B.CreateConstGEP1_64(B.getInt8Ty(), &Object, Offset);
      if (Ty->isPointerTy()) {
        auto *Write = Intrinsic::getOrInsertDeclaration(
            F->getParent(), Intrinsic::cj_gcwrite_ref);
        B.CreateCall(Write, {V, &Object, Addr,
                             B.getInt32(cangjie::GCWriteRef::Strong)});
      } else {
        B.CreateAlignedStore(
            V, Addr, commonAlignment(getPayloadAlign(*F->getParent()), Offset));
      }
    }
    llvm::erase(Slots, nullptr);
    // No unregistered stack roots reach statepoint rewriting.
    PromoteMemToReg(Slots, DT);
  }

public:
  explicit ColdMaterialization(CallInst &CI)
      : Object(CI), DL(CI.getModule()->getDataLayout()),
        Layout(getTypeLayoutType(getNewKlass(&CI))) {}

  bool run(std::optional<DominatorTree> &DT, unsigned &Remaining) {
    Function *F = Object.getFunction();
    if (Object.getCalledFunction()->getName() != "CJ_MCC_NewObject" ||
        Object.arg_size() != 2 || !F->hasGC() || F->getGC() != "cangjie" ||
        !Object.getType()->isPointerTy() ||
        Object.getType()->getPointerAddressSpace() != 1 ||
        Object.hasOperandBundles() || Object.isMustTailCall() ||
        Object.isConvergent() || Object.getParent()->isEHPad() ||
        isWasmModule(*Object.getModule()) || !Layout ||
        Layout->getNumElements() > 32)
      return false;
    if (F->hasPersonalityFn() &&
        isFuncletEHPersonality(classifyEHPersonality(F->getPersonalityFn())))
      return false;
    auto *Size = dyn_cast<ConstantInt>(Object.getArgOperand(1));
    if (!Size || Size->getLimitedValue() < getObjectHeadSize(*F->getParent()) +
                                              DL.getTypeAllocSize(Layout) ||
        !collectUses() || !conditionalSink() || !lastUseOnPath(Remaining))
      return false;
    if (!DT)
      DT.emplace(*F);
    if (!DT->isReachableFromEntry(Sink->getParent()) ||
        !DT->dominates(&Object, Sink))
      return false;
    rewrite(*DT);
    return true;
  }
};

class EscapeAnalysisImpl : public InstVisitor<EscapeAnalysisImpl>,
                           public CJEscapeAnalysis {
  friend class InstVisitor<EscapeAnalysisImpl>;

  // Most locations have just one definition. Key by the complete location
  // to avoid allocating a separate offset table for every reaching base.
  using Location = std::pair<Value *, int>;
  using DefMap = DenseMap<Location, SmallSetVector<GCPtr *, 2>>;
  using DefBBMap = DenseMap<BasicBlock *, DefMap>;

  static ArrayRef<GCPtr *> lookupDefs(const DefBBMap &Map, BasicBlock *BB,
                                      Location Loc) {
    auto Block = Map.find(BB);
    if (Block == Map.end())
      return {};
    auto It = Block->second.find(Loc);
    if (It == Block->second.end())
      return {};
    return It->second.getArrayRef();
  }

public:
  EscapeAnalysisImpl(CallGraphUpdater &CGUpdater, Function &F, LoopInfo &Loops)
      : CGUpdater(CGUpdater), M(F.getParent()), LI(&Loops) {
    ProcessedFunc = &F;
  }

#ifndef NDEBUG
  void dumpBBInfo(BasicBlock &BB, bool BeforeRun) {
    LLVM_DEBUG(dbgs() << "  bb." << BB.getName() << "\n");
    if (EscapeBBInfo.count(&BB)) {
      LLVM_DEBUG(dbgs() << "    bb value escape state:\n");
      for (auto EscapeInfo : EscapeBBInfo[&BB]) {
        LLVM_DEBUG(dbgs() << "    " << *(EscapeInfo.first->P) << " : ");
        switch (EscapeInfo.second) {
        case NotEscape:
          LLVM_DEBUG(dbgs() << "NotEscape\n");
          break;
        case Escaped:
          LLVM_DEBUG(dbgs() << "Escaped");
          if (!EscapeInfo.first->isPtr()) {
            LLVM_DEBUG(dbgs() << " offset: "
                              << ((MemPtr *)EscapeInfo.first)->Offset);
          }
          LLVM_DEBUG(dbgs() << "\n");
          break;
        default:
          LLVM_DEBUG(dbgs() << "info escape state.\n");
          break;
        }
      }
    }
    if (StoreRelations.count(&BB) && BeforeRun) {
      LLVM_DEBUG(dbgs() << "    store relations:\n");
      for (auto StoreRelation : StoreRelations[&BB]) {
        LLVM_DEBUG(dbgs() << "      " << *StoreRelation.first
                          << " be stored:\n");
        for (auto Stored : StoreRelation.second) {
          LLVM_DEBUG(dbgs() << "        " << *Stored << "\n");
        }
      }
    }
    const auto &Map = BeforeRun ? Def : In;
    auto Block = Map.find(&BB);
    if (Block == Map.end())
      return;
    LLVM_DEBUG(dbgs() << (BeforeRun ? "    defs:\n" : "    ins:\n"));
    for (const auto &Entry : Block->second) {
      LLVM_DEBUG(dbgs() << "      " << *Entry.first.first
                        << " offset :" << Entry.first.second << "\n");
      for (auto *Value : Entry.second)
        LLVM_DEBUG(dbgs() << "        " << *Value->P << "\n");
    }
  }

  void dumpAnalysisInfo(bool BeforeRun) {
    if (BeforeRun) {
      LLVM_DEBUG(dbgs() << "PartialEscapeAnalysis : after initialized.\n");
    } else {
      LLVM_DEBUG(dbgs() << "PartialEscapeAnalysis : after run.\n");
    }

    LLVM_DEBUG(dbgs() << ProcessedFunc->getName() << "\n");
    for (BasicBlock &BB : *ProcessedFunc)
      dumpBBInfo(BB, BeforeRun);
  }
#endif

  void initialize() {
    for (Instruction &I : instructions(*ProcessedFunc))
      visit(I);
#ifndef NDEBUG
    dumpAnalysisInfo(true);
#endif
  }

  void processLoadNew(GCPtr *LoadPtr) {
    Value *V = LoadPtr->P;
    BasicBlock *VBB = dyn_cast<Instruction>(V)->getParent();
    SmallSetVector<GCPtr *, 8> Visited;
    SmallVector<MemPtr *, 8> BaseMemValues;
    SmallVector<GCPtr *, 8> BaseLoadValues;
    if (LoadPtr->isInitializing() || LoadPtr->isInitialized()) {
      return;
    }
    LoadPtr->setInitializing();
    for (auto &BaseV : LoadPtr->BaseValue) {
      GCPtr *LoadBase = BaseV.first;
      Visited.insert(LoadBase);
      if (!LoadBase->isPtr()) {
        BaseMemValues.push_back((MemPtr *)LoadBase);
      } else if (LoadBase->isLoad()) {
        BaseLoadValues.push_back(LoadBase);
      } else {
        continue;
      }
    }
    for (unsigned Index = 0; Index < BaseMemValues.size(); Index++) {
      MemPtr *MemBasePtr = BaseMemValues[Index];
      auto Reaching = lookupDefs(In, VBB, {MemBasePtr->P, MemBasePtr->Offset});
      if (Reaching.empty()) {
        LoadPtr->BaseValue[MemBasePtr].insert(0);
      } else {
        LoadPtr->BaseValue.erase(MemBasePtr);
      }
      auto findMemBasePtr = [&](ArrayRef<GCPtr *> Values) {
        for (GCPtr *MemVal : Values) {
          if (LoadPtr->BaseValue.count(MemVal) || !Visited.insert(MemVal)) {
            continue;
          }
          if (!MemVal->isPtr()) {
            BaseMemValues.push_back((MemPtr *)MemVal);
          } else if (MemVal->isLoad()) {
            BaseLoadValues.push_back(MemVal);
            LoadPtr->BaseValue[MemVal].insert(0);
          } else {
            LoadPtr->BaseValue[MemVal].insert(0);
          }
        }
      };
      findMemBasePtr(Reaching);
      findMemBasePtr(lookupDefs(In, VBB, {MemBasePtr->P, -1}));
    }
    for (unsigned Index = 0; Index < BaseLoadValues.size(); Index++) {
      GCPtr *LoadBasePtr = BaseLoadValues[Index];
      processLoadNew(LoadBasePtr);
      // LoadBasePtr State??
      // when initialized.
      if (LoadBasePtr->isInitialized()) {
        for (auto &PtrPtr : LoadBasePtr->BaseValue) {
          if (PtrPtr.first->isPtr() && PtrPtr.first->isLoad()) {
            continue;
          }
          for (auto BaseOffset : PtrPtr.second) {
            LoadPtr->BaseValue[PtrPtr.first].insert(BaseOffset);
          }
          if (PtrPtr.first->isPtr()) {
            for (auto BaseOffset : PtrPtr.second) {
              PtrPtr.first->Alias[LoadPtr].insert(BaseOffset);
            }
          } else {
            ((MemPtr *)PtrPtr.first)->DefineValues[
                ((Instruction *)LoadPtr->P)->getParent()].push_back(LoadPtr);
          }
        }
      } else {
        LLVM_DEBUG(dbgs() << "error cycle occurs" << *LoadBasePtr->P << "\n");
      }
    }
    for (auto &Ptr : LoadPtr->BaseValue) {
      if (Ptr.first->isPtr()) {
        for (auto BaseOffset : Ptr.second) {
          Ptr.first->Alias[LoadPtr].insert(BaseOffset);
        }
      } else {
        ((MemPtr *)Ptr.first)->DefineValues[
            ((Instruction *)LoadPtr->P)->getParent()].push_back(LoadPtr);
      }
    }
    LoadPtr->setInitialized();
  }

  void spreadFuncEscape(Function *Func, bool &Changed) {
    for (auto &BB : *Func) {
      auto &SuccBBInfo = EscapeBBInfo[&BB];
      for (auto *Pred : predecessors(&BB)) {
        if (!EscapeBBInfo.count(Pred)) {
          continue;
        }
        // SpreadEscape can update SuccBBInfo, which is the same MapVector as
        // EscapeBBInfo[Pred] for a self-loop BB; snapshot the predecessor state
        // before iterating to avoid mutating a container while iterating it.
        SmallVector<std::pair<GCPtr *, unsigned>> PredSnapshot;
        for (auto &PredInfo : EscapeBBInfo[Pred])
          PredSnapshot.push_back(PredInfo);
        for (auto BBInfo : PredSnapshot) {
          if (BBInfo.second == Escaped &&
              (!SuccBBInfo.count(BBInfo.first) ||
               SuccBBInfo[BBInfo.first] < Escaped)) {
            Changed = true;
            SuccBBInfo[BBInfo.first] = Escaped;
            // Any object stored into an Escaped memory location is to be
            // treated as Escaped.
            BBInfo.first->spreadEscape(&BB, Escaped, SuccBBInfo, true);
          } else if (BBInfo.second == InfoEscaped &&
                     (!SuccBBInfo.count(BBInfo.first) ||
                      SuccBBInfo[BBInfo.first] < InfoEscaped)) {
            Changed = true;
            BBInfo.first->spreadInfoEscape(&BB, Escaped, SuccBBInfo);
          }
        }
      }
    }
  }

  void processFunc(Function *Func) {
    // Start a fresh spreadMemEscape deduplication set for this function.
    resetSpreadVisited();
    bool Changed = true;
    for (auto &BB : *Func) {
      auto &BBInfo = EscapeBBInfo[&BB];
      SmallVector<GCPtr *, 8> EscapedValues;
      SmallVector<GCPtr *, 8> InfoEscapedValues;
      for (auto EscapeInfo : BBInfo) {
        if (EscapeInfo.second == Escaped) {
          EscapedValues.push_back(EscapeInfo.first);
        } else if (EscapeInfo.first->isInfoEscaped()) {
          InfoEscapedValues.push_back(EscapeInfo.first);
        }
      }
      for (unsigned Index = 0; Index < EscapedValues.size(); Index++) {
        EscapedValues[Index]->spreadEscape(&BB, Escaped, BBInfo, true);
      }
      for (unsigned Index = 0; Index < InfoEscapedValues.size(); Index++) {
        InfoEscapedValues[Index]->spreadInfoEscape(&BB, Escaped, BBInfo);
      }
    }
    while (Changed) {
      Changed = false;
      spreadFuncEscape(Func, Changed);
    }
  }

  // Out is the union of local definitions and incoming values that survive
  // the block. Propagating just the new facts avoids storing a separate Out.
  bool propagateDefinition(BasicBlock *BB, Location Loc, GCPtr *Val,
                           unsigned &RemainingFacts) {
    SmallVector<BasicBlock *, 16> Worklist{BB};
    while (!Worklist.empty()) {
      BasicBlock *From = Worklist.pop_back_val();
      for (BasicBlock *Succ : successors(From)) {
        if (!In[Succ][Loc].insert(Val))
          continue;
        if (!RemainingFacts)
          return false;
        --RemainingFacts;
        // A local store kills the incoming value on exit only. Loads before
        // the store still need it, including on a self-edge.
        if (lookupDefs(Def, Succ, Loc).empty())
          Worklist.push_back(Succ);
      }
    }
    return true;
  }

  bool handleLiveness(Function *F, unsigned &RemainingFacts) {
    for (BasicBlock &BB : *F) {
      auto Block = Def.find(&BB);
      if (Block == Def.end())
        continue;
      for (const auto &Entry : Block->second) {
        if (Entry.second.size() > RemainingFacts)
          return false;
        RemainingFacts -= Entry.second.size();
        for (GCPtr *Val : Entry.second)
          if (!propagateDefinition(&BB, Entry.first, Val, RemainingFacts))
            return false;
      }
    }
    return true;
  }

  // Aggregate the object size of G from its defining instruction without
  // recursing: GCNew calls carry their Klass size, loads/phis/selects read the
  // (already computed) size of their source/operands via GCPtr::get.
  unsigned deriveObjSize(GCPtr *G) {
    Value *V = G->P;
    if (auto *CI = dyn_cast<CallBase>(V)) {
      if (GlobalVariable *Klass = getNewKlass(CI)) {
        bool HasRefs = false;
        uint32_t AS = 0;
        if (getAllocaType(Klass, HasRefs, AS, CI))
          return AS;
      }
      return 0;
    }
    if (auto *LI = dyn_cast<LoadInst>(V)) {
      if (GCPtr *Src = GCPtr::get(LI->getPointerOperand(), *this))
        return Src->ObjSize;
      return 0;
    }
    unsigned Max = 0;
    if (auto *PN = dyn_cast<PHINode>(V)) {
      for (unsigned I = 0; I < PN->getNumIncomingValues(); ++I)
        if (GCPtr *Inv = GCPtr::get(PN->getIncomingValue(I), *this))
          Max = std::max(Max, Inv->ObjSize);
      return Max;
    }
    if (auto *SI = dyn_cast<SelectInst>(V)) {
      for (Value *Op : {SI->getTrueValue(), SI->getFalseValue()})
        if (GCPtr *OpPtr = GCPtr::get(Op, *this))
          Max = std::max(Max, OpPtr->ObjSize);
      return Max;
    }
    return 0;
  }

  void computeAllObjSizes() {
    constexpr unsigned UseVectorSize = 4;
    DenseMap<GCPtr *, SmallVector<GCPtr *, UseVectorSize>> Uses;
    SmallVector<GCPtr *> Worklist;
    for (auto &KV : AllPtrLocInfo) {
      GCPtr *G = KV.second;
      Value *V = G->P;
      if (auto *CI = dyn_cast<CallBase>(V)) {
        // Seed: a GCNew carries its Klass size.
        if (GlobalVariable *Klass = getNewKlass(CI)) {
          bool HasRefs = false;
          uint32_t AS = 0;
          if (getAllocaType(Klass, HasRefs, AS, CI)) {
            G->ObjSize = AS;
            Worklist.push_back(G);
          }
        }
      }
      // Build the reverse use index: def -> users.
      if (auto *LI = dyn_cast<LoadInst>(V)) {
        if (GCPtr *Src = GCPtr::get(LI->getPointerOperand(), *this))
          Uses[Src].push_back(G);
      } else if (auto *PN = dyn_cast<PHINode>(V)) {
        for (unsigned I = 0; I < PN->getNumIncomingValues(); ++I)
          if (GCPtr *Inc = GCPtr::get(PN->getIncomingValue(I), *this))
            Uses[Inc].push_back(G);
      } else if (auto *SI = dyn_cast<SelectInst>(V)) {
        for (Value *Op : {SI->getTrueValue(), SI->getFalseValue()})
          if (GCPtr *OpPtr = GCPtr::get(Op, *this))
            Uses[OpPtr].push_back(G);
      }
    }
    // Forward propagation: when a def's size grows, recompute its users.
    while (!Worklist.empty()) {
      GCPtr *G = Worklist.pop_back_val();
      for (GCPtr *Use : Uses[G]) {
        unsigned S = deriveObjSize(Use);
        if (S > Use->ObjSize) {
          Use->ObjSize = S;
          Worklist.push_back(Use);
        }
      }
    }
    MaxObjSizeComputed = true;
  }

  bool run(PhiRewriteMap &RewritePhiIncoming) {
    bool Changed = false;
    if (GCNew.empty()) {
      cleanupAnalysisState();
      return Changed;
    }
    // Never resolve loads or rewrite from incomplete reaching definitions.
    unsigned RemainingFacts = CJPEAMaxLivenessFacts;
    if (!handleLiveness(ProcessedFunc, RemainingFacts)) {
      ++NumPEALivenessBailouts;
      LLVM_DEBUG(dbgs() << "PEA: liveness budget exceeded in "
                        << ProcessedFunc->getName() << "\n");
      cleanupAnalysisState();
      return false;
    }
    Def.clear();
    for (auto LoadPtr : LoadValues) {
      processLoadNew(LoadPtr);
    }
#ifdef NDEBUG
    // Assertion builds still need In for dumpAnalysisInfo below.
    In.clear();
#endif
    // Compute per-object sizes before propagation so MemPtr offset saturation
    // uses each object's own bound. MemPtrs created during initialize /
    // processLoadNew come from direct IR accesses and are intentionally left
    // as-is; only MemPtrs created during propagation need to obey the
    // per-object bound to keep translation-derived offsets bounded.
    computeAllObjSizes();
    processFunc(ProcessedFunc);
#ifndef NDEBUG
    dumpAnalysisInfo(false);
#endif
    for (BasicBlock &BB : *ProcessedFunc)
      walkBBs(&BB);
    if (OneWayNotEscaped.size() != 0) {
      LLVM_DEBUG(dbgs() << "Partial analysis object:\n");
    }
#ifndef NDEBUG
    for (auto Partial : OneWayNotEscaped) {
      LLVM_DEBUG(dbgs() << "  " << *Partial << "\n");
    }
#endif
    NonEscapeRewriter Rewriter(&CGUpdater, M, RewritePhiIncoming);
    SmallVector<CallInst *, 8> Escaping;
    for (auto &Partial : GCNew) {
      if (!OnceEscapedValue.count(Partial.first)) {
        LLVM_DEBUG(dbgs() << "not escaped obj:");
        LLVM_DEBUG(dbgs() << "  " << *Partial.first << "\n");
        Rewriter.rewrite(Partial.first, Partial.second);
        Changed = true;
      } else if (auto *CI = dyn_cast<CallInst>(Partial.first)) {
        Escaping.push_back(CI);
      }
    }
    // Stack promotion can remove invoke edges. Build dominance only after
    // those edits. Cold materialization itself leaves the CFG intact.
    std::optional<DominatorTree> DT;
    for (CallInst *CI : Escaping)
      Changed |= ColdMaterialization(*CI).run(DT, RemainingFacts);

    cleanupAnalysisState();
    return Changed;
  }

  void cleanupAnalysisState() {
    for (auto PInfo : AllPtrLocInfo) {
      delete PInfo.second;
    }
    AllPtrLocInfo.clear();
    for (auto MemInfo : AllMemLocInfo) {
      delete MemInfo.second;
    }
    AllMemLocInfo.clear();
  }

  void walkBBs(BasicBlock *CurBB) {
    for (auto BBInfo : EscapeBBInfo[CurBB]) {
      if (BBInfo.second == Escaped && BBInfo.first->isPtr()) {
        OnceEscapedValue.insert(BBInfo.first->P);
      }
    }
  }

  void bindInfoEscape(GCPtr *P, GCPtr *V, BasicBlock *BB) {
    assert((P && V) && "CJEscapeAnalysis::bindInfoEscape GCPtr should not be nullptr!");
    P->InfoEscapedVec.insert(V);
    V->InfoEscapedVec.insert(P);
    unsigned PES = isEscapedValue(P->P) ? Escaped : NotEscape;
    unsigned VES = isEscapedValue(V->P) ? Escaped : NotEscape;
    if (!EscapeBBInfo[BB].count(P) || EscapeBBInfo[BB][P] < PES) {
      EscapeBBInfo[BB][P] = PES;
    }
    if (!EscapeBBInfo[BB].count(V) || EscapeBBInfo[BB][V] < VES) {
      EscapeBBInfo[BB][V] = VES;
    }
  }

  // Shared handling for "write GC reference V into pointer location P": record
  // the escape relationship (via MemPtr) and the Def entry. Used by both
  // cj_gcwrite_ref (handleGCWrite) and plain store (visitStoreInst).
  void handleWrite(Value *P, Value *V, BasicBlock *BB) {
    if (P->getValueID() == llvm::Value::ConstantPointerNullVal ||
        V->getValueID() == llvm::Value::ConstantPointerNullVal)
      return;
    GCPtr *GP = GCPtr::create(P, *this, LI);
    GCPtr *GV = GCPtr::create(V, *this, LI);
    if (!GP || !GV)
      return;
    if (isEscapedValue(P) || GP->LoopDepth < GV->LoopDepth) {
      if (isa<Instruction>(V)) {
        setEscaped(GV, BB);
      }
    }
    int Offset = 0;
    Value *BaseP = getBaseValue(P, Offset);
    MemPtr *MP = MemPtr::create(BaseP, Offset, *this, LI);
    MP->insertDefine(BB, GV);

    if (isEscapedValue(V)) {
      setEscaped(MP, BB);
    }

    StoreRelations[BB][P].insert(V);
    auto &Values = Def[BB][{BaseP, Offset}];
    if (Offset >= 0)
      Values.clear();
    Values.insert(GV);
  }

  void handleGCWrite(IntrinsicInst *II) {
    Value *V = II->getOperand(0);
    Type *T = V->getType();
    if (!T->isPointerTy() || T->getPointerAddressSpace() != 1 ||
        isa<ConstantPointerNull>(V)) {
      return;
    }
    Value *P = II->getOperand(2);
    if (isUndefOrPoison(V)) {
      if (GCPtr *Loc = GCPtr::create(P, *this, LI))
        setEscaped(Loc, II->getParent());
      return;
    }
    handleWrite(P, V, II->getParent());
  }

  void handleGCRead(IntrinsicInst *II, bool IsStatic) {
    Value *P = II->getArgOperand(IsStatic ? 0 : 1);
    handleLoad(P, II);
  }

  void handleGCWriteStatic(IntrinsicInst *II) {
    Value *V = II->getOperand(0);
    Type *T = V->getType();
    if (!T->isPointerTy() || T->getPointerAddressSpace() != 1 ||
        isa<ConstantPointerNull>(V)) {
      return;
    }
    if (isUndefOrPoison(V)) {
      if (GCPtr *Loc = GCPtr::create(II->getOperand(1), *this, LI))
        setEscaped(Loc, II->getParent());
      return;
    }
    if (GCPtr *Loc = GCPtr::create(V, *this, LI))
      setEscaped(Loc, II->getParent());
    StoreRelations[II->getParent()][II->getOperand(1)].insert(V);
  }

  void handleGCWriteAgg(Instruction *I, bool IsStatic) {
    Value *P = I->getOperand(IsStatic ? 0 : 1);
    Value *V = I->getOperand(IsStatic ? 1 : 2);
    ConstantInt *CSI = dyn_cast<ConstantInt>(I->getOperand(IsStatic ? 2 : 3));
    handleMemcpyOrWriteAgg(I, P, V, CSI);
  }

  void handleGCReadAgg(Instruction *I, bool IsStatic) {
    Value *P = I->getOperand(0);
    Value *V = I->getOperand(IsStatic ? 1 : 2);
    ConstantInt *CSI = dyn_cast<ConstantInt>(I->getOperand(IsStatic ? 2 : 3));
    handleMemcpyOrWriteAgg(I, P, V, CSI);
  }

  void handleArrayCopyto(Instruction *I) {
    Value *P = I->getOperand(1);
    Value *V = I->getOperand(3);
    ConstantInt *CSI = dyn_cast<ConstantInt>(I->getOperand(4));
    handleMemcpyOrWriteAgg(I, P, V, CSI);
  }

  void handleMemcpyOrWriteAgg(Instruction *I, Value *P, Value *V,
                              ConstantInt *CSI) {
    int POffset = 0;
    int Off;
    GCPtr *GP = GCPtr::create(getBaseValue(P, POffset), *this, LI);
    GCPtr *GV = GCPtr::create(getBaseValue(V, Off), *this, LI);
    if (GP == nullptr || GV == nullptr)
      return;
    uint64_t Size = 0;
    const DataLayout &DL = M->getDataLayout();
    StructType *ST = nullptr;
    if (isa<LoadInst>(I)) {
      ST = dyn_cast<StructType>(P->getType());
      Size = DL.getStructLayout(ST)->getSizeInBytes();
    }
    if (isa<StoreInst>(I)) {
      ST = dyn_cast<StructType>(V->getType());
      Size = DL.getStructLayout(ST)->getSizeInBytes();
    }
    if ((!Size && CSI == nullptr) || GP->isInfoEscaped() ||
        GV->isInfoEscaped() || POffset < 0 || Off < 0) {
      bindInfoEscape(GP, GV, I->getParent());
      return;
    } else if (Size == 0) {
      Size = CSI->getLimitedValue();
    }
    if (Size == 0)
      return;

    SmallVector<uint64_t, 8> RefOffsets;
    Value *BaseV = getBaseValue(V, Off);
    uint64_t BeginOff = 0;
    Type *CopyType = ST;
    if (!CopyType) {
      BeginOff = Off;
      {
        CopyType = getCJPointeeType(BaseV);
        // A managed allocation's layout describes its payload, which can
        // start past the base address. An explicit GEP describes the copy
        // origin and lets us use offsets relative to that origin instead.
        if (isa<CallBase>(BaseV) && isGCPointerType(BaseV->getType()))
          CopyType = nullptr;
        // An opaque sret supplies no layout. Prefer the selected GEP view.
        if (!isa_and_nonnull<StructType>(CopyType) || !CopyType->isSized()) {
          Value *Access = V;
          while (isa<BitCastOperator, AddrSpaceCastOperator>(Access))
            Access = cast<Operator>(Access)->getOperand(0);
          if (auto *GEP = dyn_cast<GEPOperator>(Access)) {
            Type *ResultType = GEP->getResultElementType();
            if (ResultType->isStructTy()) {
              CopyType = ResultType;
              BeginOff = 0;
            }
          }
        }
        if (isa_and_nonnull<StructType>(CopyType) &&
            (!CopyType->isSized() || Size > UINT32_MAX ||
             BeginOff + Size > DL.getTypeAllocSize(CopyType).getFixedValue()))
          CopyType = nullptr;
      }
    }
    if (!CopyType || Size > UINT32_MAX - BeginOff) {
      // The copy can transfer references at offsets we cannot enumerate.
      setInfoEscaped(GP, I->getParent());
      setInfoEscaped(GV, I->getParent());
      return;
    }
    if (auto *CopyST = dyn_cast<StructType>(CopyType)) {
      if (!containsGCPtrType(CopyST)) {
        return;
      }
      uint64_t Left = static_cast<uint64_t>(BeginOff);
      uint64_t Right = Left + Size;
      const auto &Offsets = getStructRefOffsets(CopyST, Right, DL);
      auto It = std::lower_bound(Offsets.begin(), Offsets.end(), Left);
      for (; It != Offsets.end() && *It < Right; ++It) {
        RefOffsets.push_back(*It);
      }
    } else {
      // 64: large size threshold
      if (Size > 64) {
        setInfoEscaped(GP, I->getParent());
        setInfoEscaped(GV, I->getParent());
        return;
      }
      // Reference slots are pointer sized (4 bytes on wasm32).
      for (uint64_t PtrOff = BeginOff; PtrOff < BeginOff + Size;
           PtrOff += DL.getPointerSize(0)) {
        RefOffsets.push_back(PtrOff);
      }
    }
    Value *Base = getBaseValue(P, POffset);

    if (isEscapedValue(P) || GP->LoopDepth < GV->LoopDepth) {
      for (auto Offset : RefOffsets) {
        // Info Escaped
        EscapeBBInfo[I->getParent()][MemPtr::create(
            BaseV, Offset - BeginOff + Off, *this, LI)] = Escaped;
      }
      return;
    } else if (isEscapedValue(V)) {
      for (auto Offset : RefOffsets) {
        uint64_t PVOffset = POffset + Offset - BeginOff;
        EscapeBBInfo[I->getParent()]
                    [MemPtr::create(Base, PVOffset, *this, LI)] = Escaped;
      }
      return;
    }
    SmallDenseMap<std::pair<Value *, uint64_t>, GCPtr *, 8> SrcMPCache;
    for (auto Offset : RefOffsets) {
      uint64_t PVOffset = POffset + Offset - BeginOff;
      uint64_t VPOffset = Off + Offset - BeginOff;
      auto CacheKey = std::make_pair(BaseV, VPOffset);
      GCPtr *SrcMP = nullptr;
      auto CacheIt = SrcMPCache.find(CacheKey);
      if (CacheIt != SrcMPCache.end()) {
        SrcMP = CacheIt->second;
      } else {
        SrcMP = findSrcMP(BaseV, VPOffset, I->getParent());
        SrcMPCache.insert({CacheKey, SrcMP});
      }
      // The definition of Base is itself, skip it.
      if (SrcMP->P == Base && VPOffset == PVOffset)
        continue;
      MemPtr *MP = MemPtr::create(Base, PVOffset, *this, LI);
      MP->insertDefine(I->getParent(), SrcMP);
      auto &Values = Def[I->getParent()][{Base, static_cast<int>(PVOffset)}];
      Values.clear();
      Values.insert(SrcMP);
    }
  }

  const SmallVector<uint64_t, 8> &
  getStructRefOffsets(StructType *ST, uint64_t RangeEnd,
                      const DataLayout &DL) {
    auto &BySize = StructRefOffsetsCache[ST];
    auto It = BySize.find(RangeEnd);
    if (It != BySize.end()) {
      return It->second;
    }
    SmallVector<uint64_t, 8> Offsets;
    if (RangeEnd != 0) {
      countRefOffsets(ST, Offsets, 0, DL, 0, RangeEnd);
      std::sort(Offsets.begin(), Offsets.end());
      Offsets.erase(std::unique(Offsets.begin(), Offsets.end()),
                    Offsets.end());
    }
    auto Inserted = BySize.insert({RangeEnd, std::move(Offsets)});
    return Inserted.first->second;
  }

  GCPtr *findSrcMP(Value *BaseV, uint64_t VPOffset, BasicBlock *CurBB) {
    auto FindInMap = [&](Value *Base, uint64_t Offset) -> GCPtr * {
      auto Values = lookupDefs(Def, CurBB, {Base, static_cast<int>(Offset)});
      return Values.empty() ? nullptr : Values.front();
    };

    GCPtr *Temp = FindInMap(BaseV, VPOffset);
    if (!Temp)
      return MemPtr::create(BaseV, VPOffset, *this, LI);
    GCPtr *CurP = nullptr;
    SmallDenseSet<GCPtr *> Visited;
    do {
      CurP = Temp;
      if (CurP->isPtr())
        return CurP;
      // Stop at a repeated node instead of walking a cyclic definition chain
      // forever.
      if (!Visited.insert(CurP).second)
        return CurP;
      MemPtr *MP = reinterpret_cast<MemPtr *>(CurP);
      VPOffset = MP->Offset;
      BaseV = MP->P;
    } while ((Temp = FindInMap(BaseV, VPOffset)));
    return CurP;
  }

  bool handleCangjieSL(Instruction *I) {
    IntrinsicInst *II = dyn_cast<IntrinsicInst>(I);
    if (II) {
      switch (II->getIntrinsicID()) {
      case Intrinsic::cj_gcwrite_ref:
        handleGCWrite(II);
        return true;
      case Intrinsic::cj_gcwrite_static_ref:
        handleGCWriteStatic(II);
        return true;
      case Intrinsic::cj_gcwrite_struct:
        handleGCWriteAgg(II, false);
        return true;
      case Intrinsic::cj_gcwrite_static_struct:
        handleGCWriteAgg(II, true);
        return true;
      case Intrinsic::cj_array_copy_ref:
      case Intrinsic::cj_array_copy_struct:
        handleArrayCopyto(I);
        return true;
      case Intrinsic::cj_gcread_ref:
        handleGCRead(II, false);
        return true;
      case Intrinsic::cj_gcread_static_ref:
        handleGCRead(II, true);
        return true;
      case Intrinsic::cj_gcread_struct:
        handleGCReadAgg(II, false);
        return true;
      case Intrinsic::cj_gcread_static_struct:
        handleGCReadAgg(II, true);
        return true;
      default:
        break;
      }
    }
    return false;
  }

  void handleCallArgs(CallBase &I) {
    escapeAllOperand(&I);
    return;
  }

  void insertGCNew(Instruction *I) {
    BasicBlock *CurBB = I->getParent();
    Loop *L = LI->getLoopFor(CurBB);
    BasicBlock *PreHeader = nullptr;
    if (L) {
      PreHeader = L->getOutermostLoop()->getLoopPreheader();
    }
    GCNew.insert(std::make_pair(I, PreHeader));
  }

  void escapeAllOperand(Instruction *I) {
    int Offset = 0;
    if (isGCPointerType(I->getType())) {
      if (GCPtr *PI = GCPtr::create(I, *this, LI)) {
        setEscaped(PI, I->getParent());
      }
    }

    for (unsigned Idx = 0; Idx < I->getNumOperands(); Idx++) {
      auto V = I->getOperand(Idx);
      if (!mayAccessGCReferences(V))
        continue;
      GCPtr *Base = GCPtr::create(getBaseValue(V, Offset), *this, LI);
      if (Base != nullptr) {
        setEscaped(Base, I->getParent());
      }
    }
  }

  void escapeUnmanagedAddress(Value *V, BasicBlock *BB) {
    if (!isUnmanagedAddressOfManagedObject(V))
      return;
    int Offset = 0;
    if (GCPtr *P = GCPtr::create(getBaseValue(V, Offset), *this, LI))
      setEscaped(P, BB);
  }

  // If both GP1 and GP2 are not in a loop, should not call this functon.
  bool isInSameLoop(GCPtr *GP1, GCPtr *GP2) {
    assert(GP1->LoopDepth + GP2->LoopDepth > 0);
    if (GP1->LoopDepth != GP2->LoopDepth)
      return false;
    if (auto *I1 = dyn_cast<Instruction>(GP1->P)) {
      if (auto *I2 = dyn_cast<Instruction>(GP2->P)) {
        return LI->getLoopFor(I1->getParent()) ==
               LI->getLoopFor(I2->getParent());
      }
    }
    return false;
  }

  void visitPHINode(PHINode &PN) {
    if (!PN.getType()->isPointerTy()) {
      return;
    }
    visitLoopCarriedAllocs(PN, *LI, [this, &PN](Instruction *I) {
      setEscaped(GCPtr::create(I, *this, LI), PN.getParent());
    });
    GCPtr *P = GCPtr::create(&PN, *this, LI);
    unsigned LD = P->LoopDepth;
    bool NeedEscapeInnerLoop = false;
    for (unsigned Idx = 0; Idx < PN.getNumIncomingValues(); Idx++) {
      Value *PhiIn = PN.getIncomingValue(Idx);
      if (isEscapedValue(PhiIn)) {
        setEscaped(P, PN.getParent());
      }
      int Offset = 0;
      Value *BasePhiIn = getBaseValue(PhiIn, Offset);
      GCPtr *PhiInPtr = GCPtr::create(BasePhiIn, *this, LI);
      if (PhiInPtr == nullptr) {
        continue;
      }
      P->BaseValue[PhiInPtr].insert(Offset);
      PhiInPtr->Alias[P].insert(Offset);
      if (P->LoopDepth == 0 && PhiInPtr->LoopDepth == 0)
        continue;
      if (!isInSameLoop(P, PhiInPtr)) {
        if (LD > PhiInPtr->LoopDepth)
          LD = PhiInPtr->LoopDepth;
        NeedEscapeInnerLoop = true;
      }
    }
    if (NeedEscapeInnerLoop) {
      P->LoopDepth = LD;
      SmallSet<Value *, 8> VisitedInsts;
      SmallVector<Value *, 8> Phis;
      auto Enqueue = [&](Value *V) {
        int Offset = 0;
        Value *Base = getBaseValue(V, Offset);
        if (VisitedInsts.insert(Base).second)
          Phis.push_back(Base);
      };
      Enqueue(&PN);
      while (!Phis.empty()) {
        Value *BasePhiIn = Phis.pop_back_val();
        if (auto *CurPN = dyn_cast<PHINode>(BasePhiIn)) {
          for (Value *Incoming : CurPN->incoming_values())
            Enqueue(Incoming);
          continue;
        }
        if (auto *CurSI = dyn_cast<SelectInst>(BasePhiIn)) {
          Enqueue(CurSI->getTrueValue());
          Enqueue(CurSI->getFalseValue());
          continue;
        }
        // A null or outer-loop leaf says nothing about the other inputs.
        GCPtr *PhiInPtr = GCPtr::create(BasePhiIn, *this, LI);
        if (!PhiInPtr)
          continue;
        if (LD < PhiInPtr->LoopDepth ||
            (LD != 0 && isInSameLoop(P, PhiInPtr))) {
          assert(P->LoopDepth <= PhiInPtr->LoopDepth);
          setEscaped(PhiInPtr, PN.getParent());
        }
      }
    }
  }

  void visitSelectInst(SelectInst &SI) {
    if (!SI.getType()->isPointerTy()) {
      return;
    }

    assert(SI.getType()->isPointerTy() && "selectInst.");
    GCPtr *P = GCPtr::create(&SI, *this, LI);
    if (isEscapedValue(SI.getTrueValue()) ||
        isEscapedValue(SI.getFalseValue())) {
      setEscaped(P, SI.getParent());
    }
    int Offset = 0;
    Value *BaseTrue = getBaseValue(SI.getTrueValue(), Offset);
    GCPtr *TruePtr = GCPtr::create(BaseTrue, *this, LI);
    if (TruePtr != nullptr) {
      P->BaseValue[TruePtr].insert(Offset);
      TruePtr->Alias[P].insert(Offset);
    }
    Value *BaseFalse = getBaseValue(SI.getFalseValue(), Offset);
    GCPtr *FalsePtr = GCPtr::create(BaseFalse, *this, LI);
    if (FalsePtr != nullptr) {
      P->BaseValue[FalsePtr].insert(Offset);
      FalsePtr->Alias[P].insert(Offset);
    }
  }

  void processLoadBase(GCPtr *DefValue, GCPtr *LoadPtr, BasicBlock *CurBB) {
    LoadPtr->BaseValue[DefValue].insert(0);
    if (DefValue->isPtr()) {
      DefValue->Alias[LoadPtr].insert(0);
      return;
    }
    MemPtr *MP = reinterpret_cast<MemPtr *>(DefValue);
    MP->insertDefine(CurBB, LoadPtr);
  }

  void handleLoad(Value *P, Instruction *V) {
    GCPtr *LoadPtr = GCPtr::create(V, *this, LI);
    LoadValues.insert(LoadPtr);
    BasicBlock *CurBB = V->getParent();
    if (isEscapedValue(P)) {
      setEscaped(LoadPtr, CurBB);
      return;
    }
    int SrcOffset = 0;
    Value *BaseSrc = getBaseValue(P, SrcOffset);
    if (auto EVT = dyn_cast<ExtractValueInst>(V)) {
      const DataLayout &DL = M->getDataLayout();
      APInt Offset(DL.getIndexSizeInBits(0), 0);
      if (EVT->getAggregateOperand()->getType()->isAggregateType() &&
          EVT->getNumIndices() == 1)
        SrcOffset = EVT->getIndices()[0];
    }
    auto Any = lookupDefs(Def, CurBB, {BaseSrc, -1});
    if (!Any.empty())
      processLoadBase(Any.front(), LoadPtr, CurBB);
    auto Values = lookupDefs(Def, CurBB, {BaseSrc, SrcOffset});
    if (SrcOffset < 0 || Values.empty()) {
      MemPtr *MP = MemPtr::create(BaseSrc, SrcOffset, *this, LI);
      if (MP) {
        LoadPtr->BaseValue[MP].insert(0);
        MP->insertDefine(CurBB, LoadPtr);
      }
      return;
    }
    processLoadBase(Values.front(), LoadPtr, CurBB);
  }

  void visitLoadInst(LoadInst &I) {
    if (!containsGCPtrType(I.getType())) {
      return;
    }

    if (isa<StructType>(I.getType())) {
      Value *V = I.getPointerOperand();
      handleMemcpyOrWriteAgg(&I, &I, V, nullptr);
      return;
    }
    auto Src = I.getPointerOperand();
    handleLoad(Src, &I);
  }

  void visitStoreInst(StoreInst &SI) {
    Value *V = SI.getValueOperand();
    if (!containsGCPtrType(V->getType())) {
      escapeUnmanagedAddress(V, SI.getParent());
      return;
    }
    if (isa<ConstantPointerNull>(V)) {
      return;
    }
    if (isUndefOrPoison(V)) {
      if (GCPtr *Loc = GCPtr::create(SI.getPointerOperand(), *this, LI))
        setEscaped(Loc, SI.getParent());
      return;
    }
    if (isa<StructType>(V->getType())) {
      Value *P = SI.getPointerOperand();
      handleMemcpyOrWriteAgg(&SI, P, V, nullptr);
      return;
    }

    Value *P = SI.getPointerOperand();
    handleWrite(P, V, SI.getParent());
  }

  void visitMemCpyOrMove(Instruction &I) {
    Value *P = I.getOperand(0);
    Value *V = I.getOperand(1);
    ConstantInt *CSI = dyn_cast<ConstantInt>(I.getOperand(2));
    handleMemcpyOrWriteAgg(&I, P, V, CSI);
  }

  bool tryStackAllocate(CallBase *CB) {
    Function *Callee = CB->getCalledFunction();
    if (!Callee || !isRewriteableCangjieMallocFunc(Callee))
      return false;
    GlobalVariable *Klass = getNewKlass(CB);
    if (Klass == nullptr || isFinalizableAllocation(Klass)) {
      setEscaped(GCPtr::create(CB, *this, LI), CB->getParent());
      return true;
    }
    bool HasRefs = false;
    uint32_t AllocaSize = 0;
    if (getAllocaType(Klass, HasRefs, AllocaSize, CB)) {
      MaxObjSize = std::max(MaxObjSize, AllocaSize);
      insertGCNew(CB);
    } else {
      setEscaped(GCPtr::create(CB, *this, LI), CB->getParent());
    }
    return true;
  }

  void visitInvokeInst(InvokeInst &II) {
    if (tryStackAllocate(&II)) {
      return;
    }
    handleCallArgs(II);
  }

  void visitCallInst(CallInst &CI) {
    if (CI.getCalledFunction()) {
      if (handleCangjieSL(&CI)) {
        return;
      }
      if (tryStackAllocate(&CI)) {
        return;
      }
    }
    if (const Function *F = CI.getCalledFunction()) {
      switch (F->getIntrinsicID()) {
      default:
        break;
      case Intrinsic::memcpy:
      case Intrinsic::memmove:
        visitMemCpyOrMove(CI);
        return;
      case Intrinsic::memset:
      case Intrinsic::cj_memset:
      case Intrinsic::lifetime_start:
      case Intrinsic::lifetime_end:
        return;
      }
    }
    handleCallArgs(CI);
  }

  // Unlike most unhandled instructions, an identity comparison must escape:
  // promotion replaces every dynamic instance of a loop allocation with one
  // hoisted alloca, so objects from different iterations would compare equal.
  void visitICmpInst(ICmpInst &I) {
    if (isNullEqualityCheck(I))
      return;
    escapeAllOperand(&I);
  }

  // if not has any new. skip this func
  void visitReturnInst(ReturnInst &I) {
    if (I.getNumOperands() == 0) {
      return;
    }
    Value *Ret = I.getOperand(0);
    if (containsGCPtrType(Ret->getType())) {
      GCPtr *RetPtr = GCPtr::create(Ret, *this, LI);
      if (RetPtr != nullptr) {
        setEscaped(RetPtr, I.getParent());
      }
    } else {
      escapeUnmanagedAddress(Ret, I.getParent());
    }
  }

  void visitExtractValueInst(ExtractValueInst &EVT) {
    if (!containsGCPtrType(EVT.getType())) {
      return;
    }
    Value *V = EVT.getAggregateOperand();
    if (isa<StructType>(EVT.getType())) {
      handleMemcpyOrWriteAgg(&EVT, &EVT, V, nullptr);
      return;
    }
    handleLoad(V, &EVT);
  }

  // GEPs and pointer casts derive an address within the same object.
  // getBaseValue folds them into their base, so every consumer of the derived
  // pointer is checked against that base and the cast itself is not a use. A
  // vector GEP, however, yields addresses that the operand-based handlers
  // below cannot follow, so it escapes.
  void visitGetElementPtrInst(GetElementPtrInst &GEP) {
    if (GEP.getType()->isVectorTy())
      escapeAllOperand(&GEP);
  }
  void visitBitCastInst(BitCastInst &) {}
  void visitAddrSpaceCastInst(AddrSpaceCastInst &) {}

  // An integer-to-pointer cast is not a use of any object by itself. When
  // getBaseValue maps it back to a tracked pointer (see visitPtrToIntInst),
  // consumers of the result are checked against that pointer.
  void visitIntToPtrInst(IntToPtrInst &) {}

  // Converting an object address to an integer exposes it to integer
  // arithmetic, comparisons and stores that this analysis does not track. In
  // particular, an integer compare of addresses from different iterations
  // would wrongly become equal once a loop allocation is hoisted to a single
  // alloca. Only the forms that getBaseValue maps straight back to the same
  // object stay transparent.
  void visitPtrToIntInst(PtrToIntInst &I) {
    if (isRecoveredAsSameObject(I))
      return;
    escapeAllOperand(&I);
  }

  // Control flow that cannot consume a managed pointer.
  void visitCondBrInst(CondBrInst &) {}
  void visitUncondBrInst(UncondBrInst &) {}
  void visitSwitchInst(SwitchInst &) {}
  void visitIndirectBrInst(IndirectBrInst &) {}
  void visitUnreachableInst(UnreachableInst &) {}

  // Fail closed: any instruction without a dedicated handler above (for
  // example atomicrmw, cmpxchg, freeze, insertvalue, insertelement, va_arg or
  // callbr) escapes every managed pointer it consumes, and its own result if
  // that is a managed pointer, as EADepthImpl does.
  void visitInstruction(Instruction &I) { escapeAllOperand(&I); }

private:
  static bool isGCIntToPtr(const User *U) {
    return isa<IntToPtrInst>(U) && isGCPointerType(U->getType());
  }

  // True if every use of the integer address feeds back into a managed
  // pointer to the same object, either directly through inttoptr or through
  // the uncolour peel inttoptr(and(ptrtoint P, AddressMask)). getBaseValue
  // resolves both forms to P.
  static bool isRecoveredAsSameObject(PtrToIntInst &I) {
    if (I.use_empty())
      return false;
    for (User *U : I.users()) {
      if (isGCIntToPtr(U))
        continue;
      auto *BO = dyn_cast<BinaryOperator>(U);
      if (!BO || BO->getOpcode() != Instruction::And || BO->use_empty())
        return false;
      auto *Mask = dyn_cast<ConstantInt>(BO->getOperand(1));
      if (!Mask)
        Mask = dyn_cast<ConstantInt>(BO->getOperand(0));
      if (!Mask || !(Mask->getValue().isMask() ||
                     Mask->getZExtValue() == 0x0000FFFFFFFFFFFFULL))
        return false;
      if (!all_of(BO->users(), isGCIntToPtr))
        return false;
    }
    return true;
  }

  CallGraphUpdater &CGUpdater;

  Module *M;

  LoopInfo *LI;

  DenseMap<Value *, Value *> PtrToBaseMap;

  DenseMap<BasicBlock *, DenseMap<Value *, SmallSetVector<Value *, 8>>>
      StoreRelations;

  DenseMap<BasicBlock *, DenseMap<Value *, SmallSetVector<Value *, 8>>>
      CopyRelations;

  DenseMap<BasicBlock *, SmallSetVector<LoadInst *, 8>> LoadRelations;
  DenseMap<BasicBlock *, DenseMap<GCPtr *, SmallSetVector<GCPtr *, 8>>>
      AliasRelations;

  SmallSetVector<std::pair<Instruction *, BasicBlock*>, 8> GCNew;
  SmallVector<BasicBlock *, 8> BBs;
  SmallSetVector<BasicBlock *, 8> VisitedBBs;
  SmallSetVector<PHINode *, 8> VisitedPhis;
  DenseMap<Value *, unsigned> VisitedEscaped;
  SmallSetVector<Value *, 8> VisitedNew;
  SmallSetVector<Value *, 8> OneWayNotEscaped;
  DenseMap<Value *, SmallVector<SmallVector<BasicBlock *, 8>, 8>>
      PartialEscapeds;
  SmallSetVector<Value *, 8> OnceEscapedValue;
  // load alias find cycle. not process yet
  SmallSetVector<Value *, 8> LoadCycle;
  DenseMap<Value *, SmallSetVector<GCPtr *, 8>> LoadBaseValue;
  DenseMap<Value *, unsigned> LoadState;
  SmallSetVector<GCPtr *, 8> LoadValues;
  using StructRefOffsetsBySize =
      DenseMap<uint64_t, SmallVector<uint64_t, 8>>;
  DenseMap<StructType *, StructRefOffsetsBySize> StructRefOffsetsCache;

  DefBBMap Def;
  DefBBMap In;
};

static bool skipLargeFunction(Function *F) {
  if (F->size() > CJPEAMaxBlocks)
    return true;

  uint32_t AllocaCount = 0;
  for (const Instruction &I : F->getEntryBlock()) {
    if (isa<AllocaInst>(I)) {
      AllocaCount++;
    } else {
      continue; // alloc inst may be not continuous
    }
  }
  if (AllocaCount > MaxAllocaObj) {
    LLVM_DEBUG(dbgs() << "large alloca count:" << AllocaCount << "\n");
    return true;
  }
  return false;
}

// Both analyses track one reference per value and per memory offset, so they
// miss every lane but the first of a GC pointer vector. Leave such functions
// unanalysed. Their callers then treat all call operands as escaping.
static bool usesGCVector(const Function &F) {
  if (containsGCVector(F.getReturnType()) ||
      llvm::any_of(F.args(), [](const Argument &A) {
        return containsGCVector(A.getType());
      }))
    return true;
  return llvm::any_of(instructions(F), [](const Instruction &I) {
    if (auto *AI = dyn_cast<AllocaInst>(&I))
      return containsGCVector(AI->getAllocatedType());
    return containsGCVector(I.getType()) ||
           llvm::any_of(I.operands(), [](const Use &U) {
             return containsGCVector(U->getType());
           });
  });
}

static bool escapeAnalysisImpl(LazyCallGraph::SCC &C, LazyCallGraph &CG,
                               CGSCCAnalysisManager &AM,
                               CGSCCUpdateResult &UR) {
  FunctionAnalysisManager &FAM =
      AM.getResult<FunctionAnalysisManagerCGSCCProxy>(C, CG).getManager();
  auto LookLoop = [&](Function &F) -> LoopInfo & {
    return FAM.getResult<LoopAnalysis>(F);
  };
  CallGraphUpdater CGUpdater;
  CGUpdater.initialize(CG, C, AM, UR);
  Module &M = *C.begin()->getFunction().getParent();
  EADepthImpl EA(&CGUpdater, &M, LookLoop);
  for (LazyCallGraph::Node &N : C) {
    Function *F = &N.getFunction();
    if (F->isDeclaration() || usesGCVector(*F))
      EA.skipSCCFunction(F);
    else
      EA.insertSCCFunctions(F);
  }
  if (EA.functions().empty())
    return false;

  // Both phases can rewrite incoming values of the same PHI.
  CJEscapeAnalysis::PhiRewriteMap RewritePhiIncoming;
  EA.initialize();
  bool Changed = EA.run(RewritePhiIncoming);
  if (Changed) {
    SimplifyCFGOptions Options;
    Options.ConvertSwitchRangeToICmp = true;
    for (Function *F : EA.functions()) {
      FAM.invalidate(*F, PreservedAnalyses::none());
      auto &TTI = FAM.getResult<TargetIRAnalysis>(*F);
      bool Simplified = false;
      // simplifyCFG may erase or merge the block it is given.
      for (auto BI = F->begin(); BI != F->end();) {
        BasicBlock *BB = &*BI++;
        Simplified |= simplifyCFG(BB, TTI, nullptr, Options);
      }
      if (Simplified)
        FAM.invalidate(*F, PreservedAnalyses::none());
    }
  }
  if (CJDisablePEA)
    return Changed;

  // Unlike depth analysis, PEA escapes ordinary call operands. Its pointer
  // graph, reaching definitions and liveness budget are local to a function.
  for (Function *F : EA.functions()) {
    if (skipLargeFunction(F))
      continue;
    EscapeAnalysisImpl PEA(CGUpdater, *F, LookLoop(*F));
    PEA.initialize();
    Changed |= PEA.run(RewritePhiIncoming);
  }
  // Rewriting can leave unreachable blocks that invalidate loop analysis.
  if (Changed)
    for (Function *F : EA.functions())
      removeUnreachableBlocks(*F);
  return Changed;
}

PreservedAnalyses CJPartialEscapeAnalysisPass::run(LazyCallGraph::SCC &C,
    CGSCCAnalysisManager &AM, LazyCallGraph &CG, CGSCCUpdateResult &UR) const {
  // Also cover explicit pipelines and PassBuilders without a TargetMachine.
  const Module &M = *C.begin()->getFunction().getParent();
  if (Triple(M.getTargetTriple()).isARM())
    return PreservedAnalyses::all();
  bool Changed = escapeAnalysisImpl(C, CG, AM, UR);
  if (Changed) {
    return PreservedAnalyses::none();
  }
  return PreservedAnalyses::all();
}

namespace llvm {
bool escapeAnalysisFuncImpl(Function *F,
                            function_ref<LoopInfo &(Function &)> LookLoop) {
  if (usesGCVector(*F))
    return false;
  EADepthImpl EA(nullptr, F->getParent(), LookLoop);
  EA.insertSCCFunctions(F);
  EA.initialize();
  CJEscapeAnalysis::PhiRewriteMap RewritePhiIncoming;
  return EA.run(RewritePhiIncoming);
}
}
