//===- CJBarrierSplit.cpp ---------------------------------------*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// This pass optimizes the barriers, including splitting the struct barrier.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJBarrierSplit.h"

#include "llvm/ADT/APInt.h"
#include "llvm/ADT/SetVector.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/CJIntrinsics.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/InitializePasses.h"
#include "llvm/Pass.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Transforms/Scalar.h"
#include "cjcj/Transforms/Scalar/InsertCJTBAA.h"
#include <cstdint>

using namespace llvm;
using namespace cangjie;

namespace llvm {
}

namespace {
class SplitBarrier {
public:
  static constexpr unsigned MaxRefs = 8;

  explicit SplitBarrier(CallInst *CI)
      : M(CI->getModule()), C(CI->getContext()), IRB(CI),
        DL(CI->getModule()->getDataLayout()), RefSize(DL.getPointerSize(1)),
        Barrier(cast<IntrinsicInst>(CI)) {
    auto ID = CI->getIntrinsicID();
    if (ID == Intrinsic::cj_gcread_struct ||
        ID == Intrinsic::cj_gcwrite_struct) {
      Src = getSource(CI);
      BaseObj = getBaseObj(CI);
      Dst = getDest(CI);
      Size = cast<ConstantInt>(getSize(CI))->getZExtValue();
    } else if (ID == Intrinsic::cj_gcread_static_struct ||
               ID == Intrinsic::cj_gcwrite_static_struct) {
      Src = getSource(CI);
      Dst = getDest(CI);
      Size = cast<ConstantInt>(getSize(CI))->getZExtValue();
    } else {
      report_fatal_error("Unsupport barrier type!");
    }
    if (Size == 0) {
      report_fatal_error("The size of read barrier is 0!");
    }
    IsRead = Barrier->isCJStructGCRead();
  }

  ~SplitBarrier() = default;

  bool findReferencePositions(Value *Ptr, SmallVectorImpl<uint64_t> &Refs) {
    APInt Offset(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
    Value *Base = Ptr->stripAndAccumulateConstantOffsets(DL, Offset, true);
    if (isGCPointerType(Base->getType()))
      report_fatal_error("The dst of read struct is gc pointer!");

    // AggType describes the copied payload at Ptr. Offsets accumulated from
    // Base apply only when traversing the enclosing allocation's layout.
    uint64_t BeginPos = 0;
    auto *ST = dyn_cast_or_null<StructType>(getCJPointeeType(Ptr, Barrier));
    if (!ST || !ST->isSized() || DL.getTypeAllocSize(ST).isScalable() ||
        DL.getTypeAllocSize(ST) != Size) {
      if (Barrier->getMetadata(LLVMContext::MD_cj_agg))
        return false;
      ST = dyn_cast_or_null<StructType>(getCJPointeeType(Base));
      if (!ST || !ST->isSized() || DL.getTypeAllocSize(ST).isScalable())
        return false;
      uint64_t LayoutSize = DL.getTypeAllocSize(ST).getFixedValue();
      BeginPos = Offset.getZExtValue();
      if (BeginPos > LayoutSize || Size > LayoutSize - BeginPos)
        return false;
    }
    return collectRefs(ST, 0, BeginPos, BeginPos + Size, Refs);
  }

  // Walk in layout order, stopping at the first unsupported field. Collect
  // only whole, naturally aligned slots relative to the copied range.
  bool collectRefs(Type *Ty, uint64_t Pos, uint64_t Begin, uint64_t End,
                   SmallVectorImpl<uint64_t> &Refs) {
    if (Pos >= End || Pos + DL.getTypeAllocSize(Ty).getFixedValue() <= Begin)
      return true;
    if (Ty->isVectorTy())
      return !isGCPointerType(Ty->getScalarType());
    if (isGCPointerType(Ty)) {
      if (Refs.size() == MaxRefs || Pos < Begin || End - Pos < RefSize ||
          (Pos - Begin) % DL.getPointerABIAlignment(1).value() != 0)
        return false;
      Refs.push_back(Pos - Begin);
    } else if (auto *ST = dyn_cast<StructType>(Ty)) {
      const StructLayout *Layout = DL.getStructLayout(ST);
      for (unsigned I = 0; I < ST->getNumElements(); ++I) {
        uint64_t Offset = Pos + Layout->getElementOffset(I);
        if (Offset >= End)
          break;
        if (!collectRefs(ST->getElementType(I), Offset, Begin, End, Refs))
          return false;
      }
    } else if (auto *AT = dyn_cast<ArrayType>(Ty)) {
      Type *Elem = AT->getElementType();
      uint64_t Stride = DL.getTypeAllocSize(Elem).getFixedValue();
      if (!Stride || (!Elem->isAggregateType() &&
                      !isGCPointerType(Elem->getScalarType())))
        return true;
      uint64_t First = Begin > Pos ? (Begin - Pos) / Stride : 0;
      for (uint64_t I = First; I < AT->getNumElements(); ++I) {
        uint64_t Offset = Pos + I * Stride;
        if (Offset >= End)
          break;
        if (!collectRefs(Elem, Offset, Begin, End, Refs))
          return false;
      }
    }
    return true;
  }

  bool doSplit() {
    if (Size == RefSize) {
      IsRead ? createReadRefByOffset(0) : createWriteRefByOffset(0);
      return true;
    }

    // Validate the complete plan before emitting any part of the copy.
    SmallVector<uint64_t, MaxRefs> Refs;
    if (!findReferencePositions(IsRead ? Dst : Src, Refs) || Refs.empty())
      return false;

    uint64_t Cursor = 0;
    for (uint64_t Ref : Refs) {
      if (Cursor < Ref)
        createMemoryByOffset(Cursor, Ref);
      IsRead ? createReadRefByOffset(Ref) : createWriteRefByOffset(Ref);
      Cursor = Ref + RefSize;
    }
    if (Cursor < Size)
      createMemoryByOffset(Cursor, Size);
    return true;
  }

  void createMemoryByOffset(uint64_t BeginPos, uint64_t EndPos) {
    auto [DstPtr, SrcPtr] = maybeCreateGEPByOffset(BeginPos);
    Align Alignment = commonAlignment(DL.getPointerABIAlignment(1), BeginPos);
    CallInst *CI =
        IRB.CreateMemCpy(DstPtr, Alignment, SrcPtr, Alignment, EndPos - BeginPos);
    // The optional TBAA builder still requires typed pointer views.
    if (!DstPtr->getType()->isPointerTy())
      prepareCJTBAA(DL, CI, CI->getArgOperand(0), nullptr, true);
    CI->setDebugLoc(Barrier->getDebugLoc());
  }

  std::pair<Value *, Value *> maybeCreateGEPByOffset(uint64_t Off) {
    Value *DstPtr = Dst;
    Value *SrcPtr = Src;
    if (Off > 0) {
      DstPtr = IRB.CreateInBoundsGEP(IRB.getInt8Ty(), Dst, IRB.getInt64(Off));
      SrcPtr = IRB.CreateInBoundsGEP(IRB.getInt8Ty(), Src, IRB.getInt64(Off));
    }
    return {DstPtr, SrcPtr};
  }

  // !cj.heap.slot on gcread.struct/gcwrite.struct states that the whole
  // record storage is a managed-heap field; every split ref slot lies inside
  // that storage, so the domain proof carries over unchanged. Only the
  // BaseObj (gcread.ref/gcwrite.ref) forms consume it (CJBarrierLowering
  // isHeapFieldSlot); static-ref forms have no owner and are left untagged.
  void propagateHeapSlot(Instruction *Ref) {
    if (MDNode *MD = Barrier->getMetadata("cj.heap.slot"))
      Ref->setMetadata("cj.heap.slot", MD);
  }

  void propagateUntrustedRef(Instruction *Ref) {
    if (MDNode *MD = Barrier->getMetadata(LLVMContext::MD_untrusted_ref))
      Ref->setMetadata(LLVMContext::MD_untrusted_ref, MD);
  }

  // Only record_mut ($BP companion owner) and explicit global-struct sentinel
  // bases require keeping the baseObj-carrying barrier intrinsic. Ordinary
  // managed heap accesses lower directly from native AS1 load/store.
  // Walk Slot and Base recursively (fail-closed) through GEPs, casts, freezes,
  // PHIs, and selects so non-zero RefPos GEPs and merged bases never drop $BP
  // or inttoptr(1).
  bool keepsIntrinsicBaseObj(Value *Base, Value *Slot) const {
    if (!Base)
      return false;

    auto HasSensitiveSlotRoot = [](const Value *Root) -> bool {
      SmallVector<const Value *, 8> Worklist{Root};
      SmallPtrSet<const Value *, 16> Visited;
      while (!Worklist.empty()) {
        const Value *V = Worklist.pop_back_val();
        if (!V || !Visited.insert(V).second)
          continue;
        if (Visited.size() > 64)
          return true;
        if (auto *PN = dyn_cast<PHINode>(V)) {
          for (const Value *Inc : PN->incoming_values())
            Worklist.push_back(Inc);
          continue;
        }
        if (auto *Sel = dyn_cast<SelectInst>(V)) {
          Worklist.push_back(Sel->getTrueValue());
          Worklist.push_back(Sel->getFalseValue());
          continue;
        }
        if (auto *Op = dyn_cast<Operator>(V)) {
          switch (Op->getOpcode()) {
          case Instruction::GetElementPtr:
          case Instruction::BitCast:
          case Instruction::AddrSpaceCast:
          case Instruction::Freeze:
            Worklist.push_back(Op->getOperand(0));
            continue;
          case Instruction::Select:
            Worklist.push_back(Op->getOperand(1));
            Worklist.push_back(Op->getOperand(2));
            continue;
          default:
            break;
          }
        }
        if (auto *Alias = dyn_cast<GlobalAlias>(V)) {
          if (!Alias->isInterposable()) {
            Worklist.push_back(Alias->getAliasee());
            continue;
          }
        }
        if (auto *Arg = dyn_cast<Argument>(V); Arg && isCJMutThisArg(Arg))
          return true;
        if (auto *GV = dyn_cast<GlobalVariable>(V);
            GV && GV->getAddressSpace() == 0)
          return true;
      }
      return false;
    };
    if (Slot && HasSensitiveSlotRoot(Slot))
      return true;

    SmallVector<const Value *, 8> BaseWorklist{Base};
    SmallPtrSet<const Value *, 16> BaseVisited;
    while (!BaseWorklist.empty()) {
      const Value *V = BaseWorklist.pop_back_val();
      if (!V || !BaseVisited.insert(V).second)
        continue;
      if (BaseVisited.size() > 64)
        return true;
      if (auto *PN = dyn_cast<PHINode>(V)) {
        if (PN->getNumIncomingValues() == 0)
          return true;
        for (const Value *Inc : PN->incoming_values())
          BaseWorklist.push_back(Inc);
        continue;
      }
      if (auto *Sel = dyn_cast<SelectInst>(V)) {
        BaseWorklist.push_back(Sel->getTrueValue());
        BaseWorklist.push_back(Sel->getFalseValue());
        continue;
      }
      if (auto *Op = dyn_cast<Operator>(V)) {
        switch (Op->getOpcode()) {
        case Instruction::IntToPtr:
          return true;
        case Instruction::GetElementPtr:
        case Instruction::BitCast:
        case Instruction::AddrSpaceCast:
        case Instruction::Freeze:
          BaseWorklist.push_back(Op->getOperand(0));
          continue;
        case Instruction::Select:
          BaseWorklist.push_back(Op->getOperand(1));
          BaseWorklist.push_back(Op->getOperand(2));
          continue;
        default:
          break;
        }
      }
      if (auto *Alias = dyn_cast<GlobalAlias>(V)) {
        if (!Alias->isInterposable()) {
          BaseWorklist.push_back(Alias->getAliasee());
          continue;
        }
      }
      if (auto *Arg = dyn_cast<Argument>(V)) {
        const Function *F = Arg->getParent();
        unsigned ThisIndex =
            F->hasParamAttribute(0, Attribute::StructRet) ? 1 : 0;
        if (F->hasFnAttribute("record_mut") && Arg->getArgNo() == ThisIndex + 1)
          return true;
        continue;
      }
      if (isa<GlobalVariable>(V))
        return true;
    }
    return false;
  }

  // InsertCJTBAA describes a struct read using its destination's layout.
  // On an opaque pointer, retain the existing access tag of an exact field
  // when that layout describes the entire copy. A tag for a containing
  // alloca or for a partially covered field cannot be used this way.
  MDNode *getReadFieldTag(uint64_t Offset, Type *Ty) const {
    MDNode *Fields = Barrier->getMetadata(LLVMContext::MD_tbaa_struct);
    auto *AI = dyn_cast<AllocaInst>(Dst->stripPointerCasts());
    if (!Fields || !AI || AI->isArrayAllocation() ||
        !AI->getAllocatedType()->isStructTy() ||
        !AI->getAllocatedType()->isSized() ||
        (Barrier->getMetadata(LLVMContext::MD_cj_agg) &&
         getCJPointeeType(Dst, Barrier) != AI->getAllocatedType()) ||
        DL.getTypeAllocSize(AI->getAllocatedType()) != Size)
      return nullptr;
    for (unsigned I = 0; I + 2 < Fields->getNumOperands(); I += 3) {
      auto *Off = mdconst::dyn_extract<ConstantInt>(Fields->getOperand(I));
      auto *Len = mdconst::dyn_extract<ConstantInt>(Fields->getOperand(I + 1));
      if (Off && Len && Off->equalsInt(Offset) &&
          Len->equalsInt(DL.getTypeStoreSize(Ty).getFixedValue()))
        return dyn_cast_or_null<MDNode>(Fields->getOperand(I + 2));
    }
    return nullptr;
  }

  void createReadRefByOffset(uint64_t RefPos) {
    auto [DstPtr, SrcPtr] = maybeCreateGEPByOffset(RefPos);
    Type *Int8AS1Ty = PointerType::get(M->getContext(), 1);
    Instruction *ReadRef = nullptr;
    Value *SrcCast = nullptr;
    if (BaseObj) {
      SrcCast = IRB.CreateBitCast(SrcPtr, Int8AS1Ty);
      if (keepsIntrinsicBaseObj(BaseObj, SrcPtr)) {
        Function *Callee =
            Intrinsic::getOrInsertDeclaration(M, Intrinsic::cj_gcread_ref);
        ReadRef = IRB.CreateCall(Callee, {BaseObj, SrcCast});
      } else {
        ReadRef = IRB.CreateLoad(Int8AS1Ty, SrcCast);
      }
      propagateHeapSlot(ReadRef);
    } else {
      SrcCast = IRB.CreateBitCast(SrcPtr, IRB.getPtrTy());
      Function *Callee =
          Intrinsic::getOrInsertDeclaration(M, Intrinsic::cj_gcread_static_ref);
      ReadRef = IRB.CreateCall(Callee, {SrcCast});
    }

    propagateUntrustedRef(ReadRef);
    if (SrcPtr->getType()->isPointerTy())
      ReadRef->setMetadata(LLVMContext::MD_tbaa,
                           getReadFieldTag(RefPos, Int8AS1Ty));
    else
      updateTBAA(DL, ReadRef);

    ReadRef->setDebugLoc(Barrier->getDebugLoc());
    Value *DstCast = IRB.CreateBitCast(DstPtr, IRB.getPtrTy());
    StoreInst *SI = IRB.CreateStore(ReadRef, DstCast);
    SI->setDebugLoc(Barrier->getDebugLoc());
    // Since we know the type of Dst, this doesn't fail.
    if (!DstPtr->getType()->isPointerTy())
      prepareCJTBAA(DL, SI, DstCast, Int8AS1Ty);
  }

  void createWriteRefByOffset(uint64_t RefPos) {
    auto [DstPtr, SrcPtr] = maybeCreateGEPByOffset(RefPos);
    // Create load
    Type *Int8AS1Ty = PointerType::get(M->getContext(), 1);
    Value *SrcCast = IRB.CreateBitCast(SrcPtr, IRB.getPtrTy());
    LoadInst *LI = IRB.CreateLoad(Int8AS1Ty, SrcCast);
    LI->setDebugLoc(Barrier->getDebugLoc());
    // Since we know the type of Src, this doesn't fail.
    if (!SrcPtr->getType()->isPointerTy())
      prepareCJTBAA(DL, LI, SrcCast, Int8AS1Ty);

    // Create native AS1 store (or residual gcwrite.ref / gcwrite.static.ref)
    Value *DstCast = nullptr;
    Instruction *WriteRef = nullptr;
    if (BaseObj) {
      DstCast = IRB.CreateBitCast(DstPtr, Int8AS1Ty);
      // Value-record slots are statically strong, even when BaseObj is an
      // interior record address. ZGC zBarrierSet.inline.hpp:232-242 selects
      // known strength before the store; only unknown oop accesses inspect
      // the holder's Reference type.
      if (keepsIntrinsicBaseObj(BaseObj, DstPtr)) {
        Function *Callee =
            Intrinsic::getOrInsertDeclaration(M, Intrinsic::cj_gcwrite_ref);
        WriteRef = IRB.CreateCall(
            Callee, {LI, BaseObj, DstCast, IRB.getInt32(GCWriteRef::Strong)});
      } else {
        StoreInst *WriteStore = IRB.CreateStore(LI, DstCast);
        WriteStore->setCJStoreStrength(GCWriteRef::Strong);
        WriteRef = WriteStore;
      }
      propagateHeapSlot(WriteRef);
    } else {
      DstCast = IRB.CreateBitCast(DstPtr, IRB.getPtrTy());
      Function *Callee =
          Intrinsic::getOrInsertDeclaration(M, Intrinsic::cj_gcwrite_static_ref);
      WriteRef = IRB.CreateCall(Callee, {LI, DstCast});
    }
    WriteRef->setDebugLoc(Barrier->getDebugLoc());
    if (!DstPtr->getType()->isPointerTy())
      updateTBAA(DL, WriteRef);
  }

private:
  Module *M;
  LLVMContext &C;
  IRBuilder<> IRB;
  const DataLayout &DL;
  const uint64_t RefSize;
  IntrinsicInst *Barrier = nullptr;
  bool IsRead = false;
  Value *Src = nullptr;
  Value *Dst = nullptr;
  Value *BaseObj = nullptr;
  uint64_t Size = 0;
};

} // namespace

static bool needToSplit(Instruction *I) {
  auto *II = dyn_cast<IntrinsicInst>(I);
  if (!II)
    return false;
  Intrinsic::ID ID = II->getIntrinsicID();
  if (ID == Intrinsic::cj_gcread_struct ||
      ID == Intrinsic::cj_gcread_static_struct ||
      ID == Intrinsic::cj_gcwrite_struct ||
      ID == Intrinsic::cj_gcwrite_static_struct) {
    if (isa<ConstantInt>(getSize(II))) {
      return true;
    }
  }
  return false;
}

static bool simplySplit(Function *F) {
  bool Changed = false;
  SetVector<CallInst *> ToSplits;
  for (auto *I : F->users()) {
    auto *CI = dyn_cast<CallInst>(I);
    if (!CI)
      continue;
    if (needToSplit(CI))
      ToSplits.insert(CI);
  }
  for (auto *I : ToSplits) {
    SplitBarrier SB(I);
    if (SB.doSplit()) {
      I->eraseFromParent();
      Changed = true;
    }
  }

  return Changed;
}

static bool splitModuleBarrier(Module &M) {
  // Keep the runtime struct barrier on 32-bit targets, including wasm32.
  const DataLayout &DL = M.getDataLayout();
  if (DL.getPointerSize(1) != 8 || DL.getPointerSize() != 8 ||
      Triple(M.getTargetTriple()).isArch32Bit())
    return false;
  auto C = &(M.getContext());
  auto *IntptrTy = DL.getIntPtrType(*C);

  // Only existing declarations can have calls to split.
  auto SplitIfPresent = [&](Intrinsic::ID ID, ArrayRef<Type *> Types) {
    Function *F = Intrinsic::getDeclarationIfExists(&M, ID, Types);
    return F && simplySplit(F);
  };
  bool Changed = SplitIfPresent(Intrinsic::cj_gcread_struct, {IntptrTy});
  Changed |= SplitIfPresent(Intrinsic::cj_gcwrite_struct,
                            {PointerType::getUnqual(*C), IntptrTy});
  Changed |= SplitIfPresent(Intrinsic::cj_gcread_static_struct, {IntptrTy});
  Changed |= SplitIfPresent(Intrinsic::cj_gcwrite_static_struct, {IntptrTy});
  return Changed;
}

PreservedAnalyses CJBarrierSplit::run(Module &M,
                                    ModuleAnalysisManager &) const {
  return splitModuleBarrier(M) ? PreservedAnalyses::none()
                               : PreservedAnalyses::all();
}
