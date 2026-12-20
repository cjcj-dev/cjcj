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

#include "llvm/Transforms/Scalar/CJBarrierSplit.h"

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
#include "llvm/Transforms/Scalar/InsertCJTBAA.h"
#include <cstdint>

using namespace llvm;
using namespace cangjie;

namespace llvm {
extern cl::opt<bool> CJPipeline;
}

namespace {
class SplitBarrier {
public:
  struct SplitPosion {
    // the split begin position relative to read/write start.
    uint64_t SplitBeginPos;
    // the split end position relative to read/write start.
    uint64_t SplitEndPos;
    // the split size.
    uint64_t SplitSize;
    // the split reference position relative to read/write start.
    SmallVector<uint64_t, 8> SplitRefPos;

    SplitPosion(uint64_t BaseBeginPos, uint64_t BaseEndPos,
                SmallVector<uint64_t, 8> &AllRefPos) {
      SplitBeginPos = 0;
      SplitEndPos = BaseEndPos - BaseBeginPos;
      SplitSize = BaseEndPos - BaseBeginPos;
      for (auto RefPos : AllRefPos) {
        SplitRefPos.push_back(RefPos - BaseBeginPos);
      }
    }
  };
  explicit SplitBarrier(CallInst *CI)
      : M(CI->getModule()), C(CI->getContext()), IRB(CI),
        DL(CI->getModule()->getDataLayout()), Barrier(cast<IntrinsicInst>(CI)) {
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

  std::pair<uint64_t, uint64_t>
  findReferencePositions(Value *Ptr, SmallVector<uint64_t, 8> &AllRefPos) {
    APInt Offset(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
    Value *Base = Ptr->stripAndAccumulateConstantOffsets(DL, Offset, true);
    if (isGCPointerType(Base->getType()))
      report_fatal_error("The dst of read struct is gc pointer!");

    // AggType describes the copied payload at Ptr. Offsets accumulated from
    // Base apply only when traversing the enclosing allocation's layout.
    uint64_t BeginPos = 0;
    auto *ST = dyn_cast_or_null<StructType>(getCJPointeeType(Ptr, Barrier));
    if (!ST || !ST->isSized() || DL.getTypeAllocSize(ST) != Size) {
      if (Barrier->getMetadata(LLVMContext::MD_cj_agg))
        return {0, 0};
      ST = dyn_cast_or_null<StructType>(getCJPointeeType(Base));
      if (!ST || !ST->isSized())
        return {0, 0};
      uint64_t LayoutSize = DL.getTypeAllocSize(ST).getFixedValue();
      BeginPos = Offset.getZExtValue();
      if (BeginPos > LayoutSize || Size > LayoutSize - BeginPos)
        return {0, 0};
    }
    uint64_t EndPos = BeginPos + Size;
    findReferencePositionInStruct(ST, BeginPos, EndPos, 0, AllRefPos);
    return {BeginPos, EndPos};
  }

  bool doSplit() {
    if (Size == 8) {
      IsRead ? createReadRefByOffset(0) : createWriteRefByOffset(0);
      return true;
    }

    SmallVector<uint64_t, 8> AllRefPos;
    auto [BeginPos, EndPos] = findReferencePositions(
        IsRead ? Dst : Src, AllRefPos);
    if (EndPos == 0)
      return false;

    SplitPosion Posions(BeginPos, EndPos, AllRefPos);
    switch (AllRefPos.size()) {
    case 0:
      report_fatal_error("The read struct does not contain a reference!");
      return false;
    case 1:
      splitForOneRef(Posions, 0);
      return true;
    case 2:
      splitForTwoRef(Posions, 0, 1);
      return true;
    case 3:
      splitForThreeRef(Posions, 0, 1, 2);
      return true;
    default:
      // Currently, only the refereces less than 3 is processed.
      return false;
    }
  }

  void splitForOneRef(SplitPosion &Pos, uint64_t RefIdx) {
    if (Pos.SplitSize == 8) {
      IsRead ? createReadRefByOffset(Pos.SplitBeginPos) :
               createWriteRefByOffset(Pos.SplitBeginPos);
      return;
    }
    // RefPos: the read/write reference position relative to base
    uint64_t RefPos = Pos.SplitRefPos[RefIdx];
    if (RefPos == Pos.SplitBeginPos) {
      // Reference is at the front of struct
      IsRead ? createReadRefByOffset(RefPos) : createWriteRefByOffset(RefPos);
      createMemoryByOffset(RefPos + 8, Pos.SplitEndPos); // 8: pointer size
    } else if (RefPos + 8 == Pos.SplitEndPos) {
      // Reference is at the end of struct
      createMemoryByOffset(Pos.SplitBeginPos, RefPos);
      IsRead ? createReadRefByOffset(RefPos) : createWriteRefByOffset(RefPos);
    } else {
      // Reference is at the middle of struct
      createMemoryByOffset(Pos.SplitBeginPos, RefPos);
      IsRead ? createReadRefByOffset(RefPos) : createWriteRefByOffset(RefPos);
      createMemoryByOffset(RefPos + 8, Pos.SplitEndPos); // 8: pointer size
    }
  }

  void splitForTwoRef(SplitPosion &Pos, uint64_t RefIdx1, uint64_t RefIdx2) {
    // RefPos1 location must be before RefPos2
    uint64_t RefPos1 = Pos.SplitRefPos[RefIdx1];
    uint64_t RefPos2 = Pos.SplitRefPos[RefIdx2];
    if (RefPos1 == Pos.SplitBeginPos) {
      // Ref1 is at the front of struct
      IsRead ? createReadRefByOffset(RefPos1) : createWriteRefByOffset(RefPos1);
      Pos.SplitSize = Pos.SplitSize - 8;
      Pos.SplitBeginPos = RefPos1 + 8;
      splitForOneRef(Pos, RefIdx2);
    } else if (RefPos2 + 8 == Pos.SplitEndPos) {
      // Ref2 is at the end of struct
      Pos.SplitSize = Pos.SplitSize - 8;
      Pos.SplitEndPos = RefPos2;
      splitForOneRef(Pos, RefIdx1);
      IsRead ? createReadRefByOffset(RefPos2) : createWriteRefByOffset(RefPos2);
    } else {
      // Ref1 and Ref2 is at the middle of struct
      createMemoryByOffset(Pos.SplitBeginPos, RefPos1);
      IsRead ? createReadRefByOffset(RefPos1) : createWriteRefByOffset(RefPos1);
      Pos.SplitSize = Pos.SplitSize - 8 - (RefPos1 - Pos.SplitBeginPos);
      Pos.SplitBeginPos = RefPos1 + 8;
      splitForOneRef(Pos, RefIdx2);
    }
  }

  // ref1, ref2 and ref3 must be in order.
  void splitForThreeRef(SplitPosion &Pos, uint64_t RefIdx1, uint64_t RefIdx2,
                        uint64_t RefIdx3) {
    uint64_t RefPos1 = Pos.SplitRefPos[RefIdx1];
    uint64_t RefPos3 = Pos.SplitRefPos[RefIdx3];
    if (RefPos1 == Pos.SplitBeginPos) {
      // Ref1 is at the front of struct
      IsRead ? createReadRefByOffset(RefPos1) : createWriteRefByOffset(RefPos1);
      Pos.SplitSize = Pos.SplitSize - 8;
      Pos.SplitBeginPos = RefPos1 + 8;
      splitForTwoRef(Pos, RefIdx2, RefIdx3);
    } else if (RefPos3 + 8 == Pos.SplitEndPos) {
      // Ref3 is at the end of struct
      Pos.SplitSize = Pos.SplitSize - 8;
      Pos.SplitEndPos = RefPos3;
      splitForTwoRef(Pos, RefIdx1, RefIdx2);
      IsRead ? createReadRefByOffset(RefPos3) : createWriteRefByOffset(RefPos3);
    } else {
      // Ref1, Ref2 and Ref3 is at the middle of struct
      createMemoryByOffset(Pos.SplitBeginPos, RefPos1);
      IsRead ? createReadRefByOffset(RefPos1) : createWriteRefByOffset(RefPos1);
      Pos.SplitSize = Pos.SplitSize - 8 - (RefPos1 - Pos.SplitBeginPos);
      Pos.SplitBeginPos = RefPos1 + 8;
      splitForTwoRef(Pos, RefIdx2, RefIdx3);
    }
  }

  void findReferencePositionInStruct(StructType *ST, uint64_t BeginPos,
                                     uint64_t EndPos, uint64_t CurPos,
                                     SmallVector<uint64_t, 8> &AllRefPos) {
    for (uint64_t i = 0; i < ST->getNumElements(); i++) {
      uint64_t Offset = DL.getStructLayout(ST)->getElementOffset(i) + CurPos;
      Type *EleTy = ST->getElementType(i);
      uint64_t EleSize = DL.getTypeAllocSize(EleTy).getFixedValue();
      if (Offset + EleSize <= BeginPos)
        continue;
      if (Offset >= EndPos)
        return;
      if (isGCPointerType(EleTy)) {
        if (Offset >= BeginPos)
          AllRefPos.push_back(Offset);
      } else if (auto *EST = dyn_cast<StructType>(EleTy)) {
        findReferencePositionInStruct(EST, BeginPos, EndPos, Offset, AllRefPos);
      } else if (auto *EAT = dyn_cast<ArrayType>(EleTy)) {
        findReferencePositionInArray(EAT, BeginPos, EndPos, Offset, AllRefPos);
      }
    }
  }

  void findReferencePositionInArray(ArrayType *AT, uint64_t BeginPos,
                                    uint64_t EndPos, uint64_t CurPos,
                                    SmallVector<uint64_t, 8> &AllRefPos) {
    uint64_t EleNum = AT->getNumElements();
    Type *EleType = AT->getArrayElementType();
    uint64_t EleSize = DL.getTypeAllocSize(EleType).getFixedValue();
    for (uint64_t Idx = 0; Idx < EleNum; Idx++) {
      uint64_t Offset = CurPos + Idx * EleSize;
      if (Offset + EleSize <= BeginPos)
        continue;
      if (Offset >= EndPos)
        return;
      if (isGCPointerType(EleType)) {
        if (Offset >= BeginPos)
          AllRefPos.push_back(Offset);
      } else if (auto *ArrayStruct = dyn_cast<StructType>(EleType)) {
        findReferencePositionInStruct(ArrayStruct, BeginPos, EndPos,
                                      Offset, AllRefPos);
      } else if (auto *NestedArray = dyn_cast<ArrayType>(EleType)) {
        findReferencePositionInArray(NestedArray, BeginPos, EndPos, Offset,
                                     AllRefPos);
      }
    }
  }

  void createMemoryByOffset(uint64_t BeginPos, uint64_t EndPos) {
    if (EndPos <= BeginPos)
      report_fatal_error("The offset of read barrier splitting is error!");

    uint64_t MemcpySize = EndPos - BeginPos;
    Value *DstPtr = Dst;
    Value *SrcPtr = Src;
    if (BeginPos > 0) {
      SmallVector<Value *> Idxs;
      Idxs.push_back(ConstantInt::get(IRB.getInt32Ty(), BeginPos));
      DstPtr = IRB.CreateGEP(IRB.getInt8Ty(), Dst, {Idxs}, "", true);
      SrcPtr = IRB.CreateGEP(IRB.getInt8Ty(), Src, {Idxs}, "", true);
    }
    CallInst *CI =
        IRB.CreateMemCpy(DstPtr, Align(8), SrcPtr, Align(8), MemcpySize);
    // The optional TBAA builder still requires typed pointer views.
    if (!DstPtr->getType()->isPointerTy())
      prepareCJTBAA(DL, CI, CI->getArgOperand(0), nullptr, true);
    CI->setDebugLoc(Barrier->getDebugLoc());
  }

  std::pair<Value*, Value*> maybeCreateGEPByOffset(uint64_t Off) {
    Value *DstPtr = Dst;
    Value *SrcPtr = Src;
    if (Off > 0) {
      SmallVector<Value *> Idxs;
      Idxs.push_back(ConstantInt::get(IRB.getInt32Ty(), Off));
      DstPtr = IRB.CreateGEP(IRB.getInt8Ty(), Dst, {Idxs}, "", true);
      SrcPtr = IRB.CreateGEP(IRB.getInt8Ty(), Src, {Idxs}, "", true);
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
    Type *Int8AS1Ty = PointerType::get(Type::getInt8Ty(M->getContext()), 1);
    Instruction *ReadRef = nullptr;
    Value *SrcCast = nullptr;
    if (BaseObj) {
      SrcCast = IRB.CreateBitCast(SrcPtr, Int8AS1Ty->getPointerTo(1));
      if (keepsIntrinsicBaseObj(BaseObj, SrcPtr)) {
        Function *Callee =
            Intrinsic::getOrInsertDeclaration(M, Intrinsic::cj_gcread_ref);
        ReadRef = IRB.CreateCall(Callee, {BaseObj, SrcCast});
      } else {
        ReadRef = IRB.CreateLoad(Int8AS1Ty, SrcCast);
      }
      propagateHeapSlot(ReadRef);
    } else {
      SrcCast = IRB.CreateBitCast(SrcPtr, Int8AS1Ty->getPointerTo(0));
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
    Value *DstCast = IRB.CreateBitCast(DstPtr, Int8AS1Ty->getPointerTo(0));
    StoreInst *SI = IRB.CreateStore(ReadRef, DstCast);
    SI->setDebugLoc(Barrier->getDebugLoc());
    // Since we know the type of Dst, this doesn't fail.
    if (!DstPtr->getType()->isPointerTy())
      prepareCJTBAA(DL, SI, DstCast, Int8AS1Ty);
  }

  void createWriteRefByOffset(uint64_t RefPos) {
    auto [DstPtr, SrcPtr] = maybeCreateGEPByOffset(RefPos);
    // Create load
    Type *Int8AS1Ty = PointerType::get(Type::getInt8Ty(M->getContext()), 1);
    Value *SrcCast = IRB.CreateBitCast(SrcPtr, Int8AS1Ty->getPointerTo());
    LoadInst *LI = IRB.CreateLoad(Int8AS1Ty, SrcCast);
    LI->setDebugLoc(Barrier->getDebugLoc());
    // Since we know the type of Src, this doesn't fail.
    if (!SrcPtr->getType()->isPointerTy())
      prepareCJTBAA(DL, LI, SrcCast, Int8AS1Ty);

    // Create native AS1 store (or residual gcwrite.ref / gcwrite.static.ref)
    Value *DstCast = nullptr;
    Instruction *WriteRef = nullptr;
    if (BaseObj) {
      DstCast = IRB.CreateBitCast(DstPtr, Int8AS1Ty->getPointerTo(1));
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
      DstCast = IRB.CreateBitCast(DstPtr, Int8AS1Ty->getPointerTo());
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
  // SplitBarrier assumes 8-byte managed references (the literal 8s below).
  // With 4-byte references (wasm32) it would drop the bytes after each
  // reference, so 32-bit modules keep the struct barriers, which
  // CJBarrierLowering turns into the CJ_MCC_*StructField/StaticStruct calls.
  if (M.getDataLayout().getPointerSize(1) != 8 ||
      (CJPipeline && Triple(M.getTargetTriple()).isARM()))
    return false;
  auto C = &(M.getContext());
  int LongSize = M.getDataLayout().getPointerSizeInBits();
  auto IntptrTy = Type::getIntNTy(*C, LongSize);

  SmallVector<Function *> AggBarrierIntrinsics = {
      Intrinsic::getOrInsertDeclaration(&M, Intrinsic::cj_gcread_struct, {IntptrTy}),
      Intrinsic::getOrInsertDeclaration(&M, Intrinsic::cj_gcwrite_struct,
                                {PointerType::getUnqual(Type::getInt8Ty(M.getContext())), IntptrTy}),
      Intrinsic::getOrInsertDeclaration(&M, Intrinsic::cj_gcread_static_struct,
                                {IntptrTy}),
      Intrinsic::getOrInsertDeclaration(&M, Intrinsic::cj_gcwrite_static_struct,
                                {IntptrTy})};
  bool Changed = false;
  for (auto *F : AggBarrierIntrinsics)
    Changed |= simplySplit(F);
  return Changed;
}

PreservedAnalyses CJBarrierSplit::run(Module &M,
                                    ModuleAnalysisManager &) const {
  return splitModuleBarrier(M) ? PreservedAnalyses::none()
                               : PreservedAnalyses::all();
}
