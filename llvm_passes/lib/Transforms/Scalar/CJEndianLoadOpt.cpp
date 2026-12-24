//===- CJEndianLoadOpt.cpp - Little-endian load optimization --------------===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJEndianLoadOpt.h"

#include "llvm/ADT/APInt.h"
#include "llvm/ADT/DenseSet.h"
#include "llvm/ADT/PostOrderIterator.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/ADT/StringSwitch.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/MemoryLocation.h"
#include "llvm/Analysis/TargetTransformInfo.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/CodeGen/CangjieRuntimeLayout.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DataLayout.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Operator.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Transforms/Utils/Local.h"

#include <algorithm>
#include <optional>

using namespace llvm;

static cl::opt<bool> EnableCJEndianLoadOpt(
    "cj-endian-load-opt", cl::Hidden, cl::init(true),
    cl::desc("Optimize std.binary endian reads and combine contiguous "
             "little-endian load trees"));

namespace {

enum class EndianReadKind : uint8_t {
  Int,
  Float,
  Bool,
};

struct StdBinaryReadSpec {
  unsigned Width = 0; // Bytes required (1, 2, 4, 8).
  bool ByteSwap = false;
  EndianReadKind Kind = EndianReadKind::Int;
};

static std::optional<StdBinaryReadSpec>
matchStdBinaryRead(StringRef Name, Type *RetTy) {
  auto Spec =
      StringSwitch<std::optional<StdBinaryReadSpec>>(Name)
          // std.binary::LittleEndianOrder::readLittleEndian(Array<UInt8>)
          .Case("_CNarXh16readLittleEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{1, false, EndianReadKind::Int})
          .Case("_CNarXa16readLittleEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{1, false, EndianReadKind::Int})
          .Case("_CNarXb16readLittleEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{1, false, EndianReadKind::Bool})
          .Case("_CNarXt16readLittleEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{2, false, EndianReadKind::Int})
          .Case("_CNarXs16readLittleEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{2, false, EndianReadKind::Int})
          .Case("_CNarXj16readLittleEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{4, false, EndianReadKind::Int})
          .Case("_CNarXi16readLittleEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{4, false, EndianReadKind::Int})
          .Case("_CNarXm16readLittleEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{8, false, EndianReadKind::Int})
          .Case("_CNarXl16readLittleEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{8, false, EndianReadKind::Int})
          .Case("_CNarXDh16readLittleEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{2, false, EndianReadKind::Float})
          .Case("_CNarXf16readLittleEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{4, false, EndianReadKind::Float})
          .Case("_CNarXd16readLittleEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{8, false, EndianReadKind::Float})
          // std.binary::BigEndianOrder::readBigEndian(Array<UInt8>)
          .Case("_CNarXh13readBigEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{1, false, EndianReadKind::Int})
          .Case("_CNarXa13readBigEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{1, false, EndianReadKind::Int})
          .Case("_CNarXb13readBigEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{1, false, EndianReadKind::Bool})
          .Case("_CNarXt13readBigEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{2, true, EndianReadKind::Int})
          .Case("_CNarXs13readBigEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{2, true, EndianReadKind::Int})
          .Case("_CNarXj13readBigEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{4, true, EndianReadKind::Int})
          .Case("_CNarXi13readBigEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{4, true, EndianReadKind::Int})
          .Case("_CNarXm13readBigEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{8, true, EndianReadKind::Int})
          .Case("_CNarXl13readBigEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{8, true, EndianReadKind::Int})
          .Case("_CNarXDh13readBigEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{2, true, EndianReadKind::Float})
          .Case("_CNarXf13readBigEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{4, true, EndianReadKind::Float})
          .Case("_CNarXd13readBigEndianHRNat5ArrayIhE",
                StdBinaryReadSpec{8, true, EndianReadKind::Float})
          .Default(std::nullopt);
  if (!Spec)
    return std::nullopt;

  switch (Spec->Kind) {
  case EndianReadKind::Int:
    if (!RetTy->isIntegerTy(Spec->Width * 8))
      return std::nullopt;
    break;
  case EndianReadKind::Bool:
    if (!RetTy->isIntegerTy(1))
      return std::nullopt;
    break;
  case EndianReadKind::Float:
    if ((Spec->Width == 2 && !RetTy->isHalfTy()) ||
        (Spec->Width == 4 && !RetTy->isFloatTy()) ||
        (Spec->Width == 8 && !RetTy->isDoubleTy()))
      return std::nullopt;
    break;
  }
  return Spec;
}

static bool hasArrayViewFieldsAt(Type *Ty, uint64_t Offset,
                                 const DataLayout &DL) {
  if (!Ty || !Ty->isSized() || DL.getTypeAllocSize(Ty).isScalable())
    return false;
  while (true) {
    if (auto *AT = dyn_cast<ArrayType>(Ty)) {
      Type *ElemTy = AT->getElementType();
      TypeSize ElemSize = DL.getTypeAllocSize(ElemTy);
      if (ElemSize.isScalable() || ElemSize.getFixedValue() == 0)
        return false;
      uint64_t Stride = ElemSize.getFixedValue();
      if (Offset / Stride >= AT->getNumElements())
        return false;
      Offset %= Stride;
      Ty = ElemTy;
      continue;
    }
    auto *ST = dyn_cast<StructType>(Ty);
    if (!ST)
      return false;
    const StructLayout *SL = DL.getStructLayout(ST);
    if (Offset == 0 && ST->getNumElements() == 3) {
      auto *F0 = dyn_cast<PointerType>(ST->getElementType(0));
      if (F0 && F0->getAddressSpace() == 1 && SL->getElementOffset(0) == 0 &&
          ST->getElementType(1)->isIntegerTy(64) &&
          SL->getElementOffset(1) == 8 &&
          ST->getElementType(2)->isIntegerTy(64) &&
          SL->getElementOffset(2) == 16)
        return true;
    }
    if (Offset >= SL->getSizeInBytes())
      return false;
    unsigned Idx = SL->getElementContainingOffset(Offset);
    Offset -= SL->getElementOffset(Idx);
    Ty = ST->getElementType(Idx);
  }
}

// These ABI attributes also disqualify the caller's Array storage, even
// when the argument otherwise has a valid byval or native Array layout.
static constexpr Attribute::AttrKind UnsupportedArrayABIAttrs[] = {
    Attribute::SwiftError, Attribute::SwiftSelf, Attribute::SwiftAsync,
    Attribute::Nest, Attribute::StackAlignment};

// AS0 alone does not rule out a global or a pointer obtained from the heap.
// Like isCJPlainStorage, prove every incoming path, but also track the view
// offset and recognize the native Array value-parameter ABI.
static bool isSafeArrayViewStorage(Value *Buf, const DataLayout &DL) {
  using State = std::pair<Value *, APInt>;
  SmallVector<State, 8> Worklist;
  SmallDenseSet<State, 16> Seen;
  unsigned Budget = 64;
  auto Enqueue = [&](Value *V, const APInt &Offset) {
    // Bound edges too, including repeated inputs of a large PHI.
    if (!Budget)
      return false;
    --Budget;
    if (Seen.insert({V, Offset}).second)
      Worklist.emplace_back(V, Offset);
    return true;
  };

  Enqueue(Buf, APInt(DL.getIndexSizeInBits(0), 0));
  bool SawStorage = false;
  while (!Worklist.empty()) {
    auto [V, Offset] = Worklist.pop_back_val();
    auto *PT = dyn_cast<PointerType>(V->getType());
    if (!PT || PT->getAddressSpace() != 0)
      return false;

    if (auto *Phi = dyn_cast<PHINode>(V)) {
      if (!Phi->getNumIncomingValues())
        return false;
      for (Value *Incoming : Phi->incoming_values())
        if (!Enqueue(Incoming, Offset))
          return false;
      continue;
    }
    if (auto *Sel = dyn_cast<SelectInst>(V)) {
      if (!Enqueue(Sel->getTrueValue(), Offset) ||
          !Enqueue(Sel->getFalseValue(), Offset))
        return false;
      continue;
    }
    if (auto *GEP = dyn_cast<GEPOperator>(V)) {
      if (!GEP->accumulateConstantOffset(DL, Offset) ||
          !Enqueue(GEP->getPointerOperand(), Offset))
        return false;
      continue;
    }

    Type *StorageTy = nullptr;
    if (auto *AI = dyn_cast<AllocaInst>(V)) {
      if (AI->isArrayAllocation() || AI->isUsedWithInAlloca())
        return false;
      StorageTy = AI->getAllocatedType();
    } else if (auto *Arg = dyn_cast<Argument>(V)) {
      for (auto Kind : UnsupportedArrayABIAttrs)
        if (Arg->hasAttribute(Kind))
          return false;
      if (Arg->hasByValAttr()) {
        StorageTy = Arg->getParamByValType();
      } else {
        // CodeGen marks a native Array value parameter readonly and records
        // both its full view size and its typed layout in !cj.param.layouts.
        Function *F = Arg->getParent();
        if (!F->hasCangjieGC() || Arg->hasStructRetAttr() ||
            !Arg->hasAttribute(Attribute::ReadOnly) ||
            Arg->getDereferenceableBytes() < 24 || !Offset.isZero())
          return false;
        StorageTy = getCJParamLayout(F, Arg->getArgNo());
      }
    } else {
      return false;
    }
    if (Offset.isNegative() || !Offset.isIntN(64) ||
        !hasArrayViewFieldsAt(StorageTy, Offset.getZExtValue(), DL))
      return false;
    SawStorage = true;
  }
  return SawStorage;
}

// std.binary uses the C calling convention with an Array view followed by
// outerTI and thisTI. CangjieGC is reserved for runtime calls.
static bool hasStdBinaryReadABI(const CallBase &CB, const Function &Callee,
                                const DataLayout &DL) {
  const FunctionType *FTy = Callee.getFunctionType();
  if (CB.isNoBuiltin() || FTy->isVarArg() || FTy->getNumParams() != 3 ||
      CB.getCallingConv() != Callee.getCallingConv() ||
      Callee.getCallingConv() != CallingConv::C)
    return false;
  for (unsigned I = 0; I != FTy->getNumParams(); ++I) {
    auto *PT = dyn_cast<PointerType>(FTy->getParamType(I));
    // paramHasAttr checks both the call site and the direct callee.
    if (!PT || PT->getAddressSpace() != 0 ||
        CB.paramHasAttr(I, Attribute::StructRet) ||
        CB.paramHasAttr(I, Attribute::InAlloca) ||
        CB.paramHasAttr(I, Attribute::Preallocated) ||
        CB.paramHasAttr(I, Attribute::ByVal) ||
        CB.paramHasAttr(I, Attribute::ByRef) ||
        CB.paramHasAttr(I, Attribute::InReg))
      return false;
    for (auto Kind : UnsupportedArrayABIAttrs)
      if (CB.paramHasAttr(I, Kind))
        return false;
  }
  for (Type *Layout : {getCJParamLayout(&Callee, 0),
                       getCJCallParamLayout(&CB, 0)})
    if (Layout && !hasArrayViewFieldsAt(Layout, 0, DL))
      return false;
  return true;
}

static Value *emitFastEndianRead(IRBuilder<> &B, Value *Buf,
                                 const StdBinaryReadSpec &Spec, Type *RetTy,
                                 const DataLayout &DL) {
  LLVMContext &Ctx = B.getContext();
  Align FieldAlign = commonAlignment(Buf->getPointerAlignment(DL), 8);

  // Cangjie std.core.Array<UInt8> layout on 64-bit targets:
  //   offset 0:  rawptr (ptr addrspace(1))
  //   offset 8:  start  (i64)
  //   offset 16: len    (i64)
  // RawArray<UInt8> payload starts at ArrayHeaderSize (16 bytes).
  Value *RawPtr = B.CreateAlignedLoad(PointerType::get(Ctx, 1), Buf, FieldAlign,
                                      "endian.raw");
  Value *StartPtr = B.CreateInBoundsGEP(B.getInt8Ty(), Buf, B.getInt64(8),
                                        "endian.start.ptr");
  Value *Start =
      B.CreateAlignedLoad(B.getInt64Ty(), StartPtr, FieldAlign, "endian.start");

  Value *DataPtr = B.CreateGEP(
      B.getInt8Ty(), RawPtr, B.getInt64(CangjieRuntimeLayout::ArrayHeaderSize),
      "endian.data");
  Value *ElemPtr = B.CreateGEP(B.getInt8Ty(), DataPtr, Start, "endian.elem");

  IntegerType *LoadTy = IntegerType::get(Ctx, Spec.Width * 8);
  Value *Val =
      B.CreateAlignedLoad(LoadTy, ElemPtr, Align(1), "endian.load");
  if (Spec.ByteSwap)
    Val = B.CreateUnaryIntrinsic(Intrinsic::bswap, Val, nullptr,
                                 "endian.bswap");

  switch (Spec.Kind) {
  case EndianReadKind::Int:
    return Val;
  case EndianReadKind::Bool:
    return B.CreateICmpNE(Val, ConstantInt::get(LoadTy, 0), "endian.bool");
  case EndianReadKind::Float:
    return B.CreateBitCast(Val, RetTy, "endian.fp");
  }
  llvm_unreachable("unhandled EndianReadKind");
}

static bool isFastWideLoadSupported(LLVMContext &Ctx, unsigned BitWidth,
                                    unsigned AddrSpace, Align Alignment,
                                    const DataLayout &DL,
                                    const TargetTransformInfo &TTI) {
  if (BitWidth <= 8)
    return true;
  if (BitWidth != 16 && BitWidth != 32 && BitWidth != 64)
    return false;
  if (BitWidth > DL.getLargestLegalIntTypeSizeInBits())
    return false;
  // Sub-word types like i16 are promoted to i32 in registers on AArch64/RISC-V
  // even though unaligned 16-bit loads (ldrh/lhu) are native; require register
  // type legality for word-and-wider loads (e.g. avoid i64 on 32-bit targets).
  if (BitWidth >= 32 && !TTI.isTypeLegal(IntegerType::get(Ctx, BitWidth)))
    return false;
  unsigned Fast = 0;
  return TTI.allowsMisalignedMemoryAccesses(Ctx, BitWidth, AddrSpace, Alignment,
                                            &Fast) &&
         Fast;
}

static bool inlineStdBinaryEndianReads(Function &F, const DataLayout &DL,
                                       const TargetTransformInfo &TTI) {
  if (DL.isBigEndian() || F.hasOptSize() || F.hasMinSize())
    return false;

  Module &M = *F.getParent();
  const Triple TT(M.getTargetTriple());
  if (DL.getPointerSize(0) != 8 || TT.isArch32Bit() || TT.isWasm())
    return false;

  LLVMContext &Ctx = F.getContext();
  SmallVector<std::pair<CallBase *, StdBinaryReadSpec>, 8> Candidates;
  ReversePostOrderTraversal<Function *> RPOT(&F);
  for (BasicBlock *BB : RPOT) {
    for (Instruction &I : *BB) {
      auto *CB = dyn_cast<CallBase>(&I);
      if (!CB || (!isa<CallInst>(CB) && !isa<InvokeInst>(CB)))
        continue;
      if (CB->isMustTailCall() || CB->isConvergent() ||
          CB->hasFnAttr(Attribute::Cold) || CB->hasOperandBundles())
        continue;
      Function *Callee = CB->getCalledFunction();
      if (!Callee || !Callee->isDeclaration())
        continue;
      auto Spec = matchStdBinaryRead(Callee->getName(), CB->getType());
      if (!Spec)
        continue;
      if (!hasStdBinaryReadABI(*CB, *Callee, DL))
        continue;
      Value *Buf = CB->getArgOperand(0);
      if (!isSafeArrayViewStorage(Buf, DL))
        continue;
      if (Spec->Width > 1 &&
          !isFastWideLoadSupported(Ctx, Spec->Width * 8, /*AddrSpace=*/1,
                                   Align(1), DL, TTI))
        continue;
      Candidates.emplace_back(CB, *Spec);
    }
  }

  if (Candidates.empty())
    return false;

  MDNode *HotWeights = MDBuilder(Ctx).createBranchWeights(1000, 1);

  for (auto &[CB, Spec] : Candidates) {
    Value *Buf = CB->getArgOperand(0);
    Type *RetTy = CB->getType();
    DebugLoc DL_Loc = CB->getDebugLoc();
    Align FieldAlign = commonAlignment(Buf->getPointerAlignment(DL), 8);

    if (auto *CI = dyn_cast<CallInst>(CB)) {
      BasicBlock *HeadBB = CI->getParent();
      BasicBlock *ContBB = HeadBB->splitBasicBlock(CI, "endian.cont");
      Instruction *OldBr = HeadBB->getTerminator();

      BasicBlock *FastBB =
          BasicBlock::Create(Ctx, "endian.fast", &F, ContBB);
      BasicBlock *SlowBB =
          BasicBlock::Create(Ctx, "endian.slow", &F, ContBB);

      IRBuilder<> HeadB(OldBr);
      HeadB.SetCurrentDebugLocation(DL_Loc);
      Value *LenPtr = HeadB.CreateInBoundsGEP(HeadB.getInt8Ty(), Buf,
                                              HeadB.getInt64(16),
                                              "endian.len.ptr");
      Value *Len = HeadB.CreateAlignedLoad(HeadB.getInt64Ty(), LenPtr,
                                           FieldAlign, "endian.len");
      Value *Ok = HeadB.CreateICmpSGE(Len, HeadB.getInt64(Spec.Width),
                                      "endian.inbounds");
      HeadB.CreateCondBr(Ok, FastBB, SlowBB, HotWeights);
      OldBr->eraseFromParent();

      IRBuilder<> FastB(FastBB);
      FastB.SetCurrentDebugLocation(DL_Loc);
      Value *FastVal = emitFastEndianRead(FastB, Buf, Spec, RetTy, DL);
      FastB.CreateBr(ContBB);

      IRBuilder<> SlowB(SlowBB);
      SlowB.SetCurrentDebugLocation(DL_Loc);
      Instruction *SlowBr = SlowB.CreateBr(ContBB);
      CI->moveBefore(SlowBr->getIterator());
      CI->addFnAttr(Attribute::Cold);

      if (!CI->use_empty()) {
        IRBuilder<> ContB(&ContBB->front());
        ContB.SetCurrentDebugLocation(DL_Loc);
        PHINode *Phi = ContB.CreatePHI(RetTy, 2, "endian.val");
        CI->replaceAllUsesWith(Phi);
        Phi->addIncoming(FastVal, FastBB);
        Phi->addIncoming(CI, SlowBB);
      }
      continue;
    }

    auto *II = cast<InvokeInst>(CB);
    BasicBlock *HeadBB = II->getParent();
    BasicBlock *OrigNormalDest = II->getNormalDest();
    BasicBlock *SlowBB = HeadBB->splitBasicBlock(II, "endian.slow");
    Instruction *OldBr = HeadBB->getTerminator();

    BasicBlock *FastBB =
        BasicBlock::Create(Ctx, "endian.fast", &F, SlowBB);
    BasicBlock *ContBB =
        BasicBlock::Create(Ctx, "endian.cont", &F, OrigNormalDest);

    IRBuilder<> HeadB(OldBr);
    HeadB.SetCurrentDebugLocation(DL_Loc);
    Value *LenPtr = HeadB.CreateInBoundsGEP(HeadB.getInt8Ty(), Buf,
                                            HeadB.getInt64(16),
                                            "endian.len.ptr");
    Value *Len = HeadB.CreateAlignedLoad(HeadB.getInt64Ty(), LenPtr, FieldAlign,
                                         "endian.len");
    Value *Ok = HeadB.CreateICmpSGE(Len, HeadB.getInt64(Spec.Width),
                                    "endian.inbounds");
    HeadB.CreateCondBr(Ok, FastBB, SlowBB, HotWeights);
    OldBr->eraseFromParent();

    IRBuilder<> FastB(FastBB);
    FastB.SetCurrentDebugLocation(DL_Loc);
    Value *FastVal = emitFastEndianRead(FastB, Buf, Spec, RetTy, DL);
    FastB.CreateBr(ContBB);

    II->setNormalDest(ContBB);
    II->addFnAttr(Attribute::Cold);

    IRBuilder<> ContB(ContBB);
    ContB.SetCurrentDebugLocation(DL_Loc);
    if (!II->use_empty()) {
      PHINode *Phi = ContB.CreatePHI(RetTy, 2, "endian.val");
      II->replaceAllUsesWith(Phi);
      Phi->addIncoming(FastVal, FastBB);
      Phi->addIncoming(II, SlowBB);
    }
    ContB.CreateBr(OrigNormalDest);
    OrigNormalDest->replacePhiUsesWith(SlowBB, ContBB);
  }

  return true;
}

struct ByteOrigin {
  LoadInst *Load = nullptr;
  APInt Offset;
  unsigned InnerByteOffset = 0;
};

struct LoadTreeInfo {
  BasicBlock *BB = nullptr;
  Value *BasePtr = nullptr;
  unsigned AddrSpace = 0;
  unsigned ResultBits = 0;
  SmallVector<ByteOrigin, 8> Bytes;
  SmallVector<LoadInst *, 8> LeafLoads;
  SmallPtrSet<LoadInst *, 8> SeenLoads;
};

static bool collectLittleEndianBytes(Value *V, uint64_t OuterShiftBits,
                                     uint64_t MaxInnerBits, unsigned Depth,
                                     bool IsRoot, const DataLayout &DL,
                                     LoadTreeInfo &Info) {
  if (Depth > 16)
    return false;

  auto *Inst = dyn_cast<Instruction>(V);
  if (!Inst || Inst->getParent() != Info.BB)
    return false;
  if (!IsRoot && !Inst->hasOneUse())
    return false;

  if (auto *BO = dyn_cast<BinaryOperator>(Inst)) {
    unsigned Opcode = BO->getOpcode();
    if (Opcode == Instruction::Or || Opcode == Instruction::Add) {
      return collectLittleEndianBytes(BO->getOperand(0), OuterShiftBits,
                                      MaxInnerBits, Depth + 1, /*IsRoot=*/false,
                                      DL, Info) &&
             collectLittleEndianBytes(BO->getOperand(1), OuterShiftBits,
                                      MaxInnerBits, Depth + 1, /*IsRoot=*/false,
                                      DL, Info);
    }
    if (Opcode == Instruction::Shl) {
      auto *CI = dyn_cast<ConstantInt>(BO->getOperand(1));
      if (!CI)
        return false;
      const APInt &ShAmt = CI->getValue();
      if (ShAmt.uge(MaxInnerBits))
        return false;
      uint64_t Shift = ShAmt.getZExtValue();
      if (Shift % 8 != 0 || OuterShiftBits + Shift >= Info.ResultBits)
        return false;
      return collectLittleEndianBytes(BO->getOperand(0), OuterShiftBits + Shift,
                                      MaxInnerBits - Shift, Depth + 1,
                                      /*IsRoot=*/false, DL, Info);
    }
    return false;
  }

  if (auto *ZI = dyn_cast<ZExtInst>(Inst)) {
    auto *SrcTy = dyn_cast<IntegerType>(ZI->getSrcTy());
    if (!SrcTy || !DL.typeSizeEqualsStoreSize(SrcTy))
      return false;
    uint64_t SrcBits = SrcTy->getBitWidth();
    if (SrcBits % 8 != 0)
      return false;
    return collectLittleEndianBytes(ZI->getOperand(0), OuterShiftBits,
                                    std::min(MaxInnerBits, SrcBits), Depth + 1,
                                    /*IsRoot=*/false, DL, Info);
  }

  if (auto *LI = dyn_cast<LoadInst>(Inst)) {
    if (!LI->isSimple())
      return false;
    auto *LoadTy = dyn_cast<IntegerType>(LI->getType());
    if (!LoadTy || !DL.typeSizeEqualsStoreSize(LoadTy))
      return false;
    uint64_t LoadBits = LoadTy->getBitWidth();
    if (LoadBits != 8 && LoadBits != 16 && LoadBits != 32)
      return false;
    if (LoadBits > MaxInnerBits || OuterShiftBits + LoadBits > Info.ResultBits)
      return false;
    if (!Info.SeenLoads.insert(LI).second)
      return false;

    Value *Ptr = LI->getPointerOperand();
    unsigned AS = LI->getPointerAddressSpace();
    APInt Offset(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
    Value *Base = Ptr->stripAndAccumulateConstantOffsets(
        DL, Offset, /*AllowNonInbounds=*/true);
    if (!Info.BasePtr) {
      Info.BasePtr = Base;
      Info.AddrSpace = AS;
    } else if (Info.BasePtr != Base || Info.AddrSpace != AS) {
      return false;
    }

    unsigned StartByte = static_cast<unsigned>(OuterShiftBits / 8);
    unsigned LoadBytes = static_cast<unsigned>(LoadBits / 8);
    for (unsigned k = 0; k < LoadBytes; ++k) {
      unsigned Pos = StartByte + k;
      if (Pos >= Info.Bytes.size() || Info.Bytes[Pos].Load != nullptr)
        return false;
      Info.Bytes[Pos] = {LI, Offset + k, k};
    }
    Info.LeafLoads.push_back(LI);
    return true;
  }

  return false;
}

static bool combineLittleEndianLoads(Function &F, const DataLayout &DL,
                                     const TargetTransformInfo &TTI,
                                     AliasAnalysis &AA) {
  // Combining contiguous byte loads without a byte swap is valid only on
  // little-endian targets.
  if (DL.isBigEndian())
    return false;

  constexpr unsigned MaxScanInsts = 64;
  bool Changed = false;
  LLVMContext &Ctx = F.getContext();

  ReversePostOrderTraversal<Function *> RPOT(&F);
  for (BasicBlock *BB : RPOT) {
    SmallVector<BinaryOperator *, 16> Roots;
    for (Instruction &I : *BB) {
      auto *BO = dyn_cast<BinaryOperator>(&I);
      if (!BO)
        continue;
      if (BO->getOpcode() != Instruction::Or &&
          BO->getOpcode() != Instruction::Add)
        continue;
      auto *IntTy = dyn_cast<IntegerType>(BO->getType());
      if (!IntTy)
        continue;
      unsigned Bits = IntTy->getBitWidth();
      if (Bits != 16 && Bits != 32 && Bits != 64)
        continue;
      Roots.push_back(BO);
    }

    SmallPtrSet<Instruction *, 32> Erased;
    // Walk bottom-up within the block so outer OR/ADD roots are combined before
    // any inner sub-trees.
    for (auto It = Roots.rbegin(), End = Roots.rend(); It != End; ++It) {
      BinaryOperator *Root = *It;
      if (Erased.contains(Root))
        continue;

      unsigned ResultBits = Root->getType()->getIntegerBitWidth();
      unsigned WidthBytes = ResultBits / 8;

      LoadTreeInfo Info;
      Info.BB = BB;
      Info.ResultBits = ResultBits;
      Info.Bytes.resize(WidthBytes);

      if (!collectLittleEndianBytes(Root, /*OuterShiftBits=*/0,
                                    /*MaxInnerBits=*/ResultBits, /*Depth=*/0,
                                    /*IsRoot=*/true, DL, Info))
        continue;

      if (Info.LeafLoads.size() < 2)
        continue;

      // Determine the combined width: bytes 0..CombinedBytes-1 must all be
      // populated and bytes CombinedBytes..WidthBytes-1 must be empty (zero).
      unsigned CombinedBytes = 0;
      for (unsigned i = 0; i < WidthBytes; ++i) {
        if (Info.Bytes[i].Load)
          CombinedBytes = i + 1;
      }
      if (CombinedBytes != 2 && CombinedBytes != 4 && CombinedBytes != 8)
        continue;

      bool Complete = true;
      for (unsigned i = 0; i < CombinedBytes; ++i) {
        if (!Info.Bytes[i].Load) {
          Complete = false;
          break;
        }
      }
      if (!Complete)
        continue;

      // Byte 0 must start at offset 0 of its source load, and every subsequent
      // byte i must be at exact offset BaseOff + i (little-endian order).
      if (Info.Bytes[0].InnerByteOffset != 0)
        continue;
      const APInt &BaseOff = Info.Bytes[0].Offset;
      bool Contiguous = true;
      for (unsigned i = 1; i < CombinedBytes; ++i) {
        if (Info.Bytes[i].Offset.slt(BaseOff) ||
            (Info.Bytes[i].Offset - BaseOff) != i) {
          Contiguous = false;
          break;
        }
      }
      if (!Contiguous)
        continue;

      LoadInst *FirstByteLoad = Info.Bytes[0].Load;
      IntegerType *WideTy = IntegerType::get(Ctx, CombinedBytes * 8);
      if (!isFastWideLoadSupported(Ctx, CombinedBytes * 8, Info.AddrSpace,
                                   FirstByteLoad->getAlign(), DL, TTI))
        continue;

      // Find the earliest and latest leaf load in program order within BB.
      LoadInst *Earliest = Info.LeafLoads[0];
      LoadInst *Latest = Info.LeafLoads[0];
      for (LoadInst *LI : Info.LeafLoads) {
        if (LI->comesBefore(Earliest))
          Earliest = LI;
        if (Latest->comesBefore(LI))
          Latest = LI;
      }

      // Check for any potentially aliasing write between Earliest and Latest.
      // Omit TBAA tags on the query location so narrow element tags cannot hide
      // an aliasing store to any byte of the combined range.
      MemoryLocation CheckLoc(FirstByteLoad->getPointerOperand(),
                              LocationSize::precise(CombinedBytes));
      bool Clobbered = false;
      unsigned Scanned = 0;
      for (Instruction &Inst :
           make_range(Earliest->getIterator(), Latest->getIterator())) {
        if (!isGuaranteedToTransferExecutionToSuccessor(&Inst) ||
            (Inst.mayWriteToMemory() &&
             isModSet(AA.getModRefInfo(&Inst, CheckLoc)))) {
          Clobbered = true;
          break;
        }
        if (++Scanned > MaxScanInsts) {
          Clobbered = true;
          break;
        }
      }
      if (Clobbered)
        continue;

      AAMDNodes AATags = Info.LeafLoads[0]->getAAMetadata();
      for (size_t i = 1; i < Info.LeafLoads.size(); ++i)
        AATags = AATags.concat(Info.LeafLoads[i]->getAAMetadata());

      // Insert right before Latest. Because FirstByteLoad == Latest or
      // FirstByteLoad precedes Latest in BB, its pointer operand dominates
      // Latest. All leaf loads have executed with no intervening aliasing
      // write, so loading here preserves exact trap/memory ordering.
      IRBuilder<> Builder(Latest);
      Builder.SetCurrentDebugLocation(Root->getDebugLoc());
      LoadInst *NewLoad = Builder.CreateAlignedLoad(
          WideTy, FirstByteLoad->getPointerOperand(),
          FirstByteLoad->getAlign(), "le.wide");
      if (AATags)
        NewLoad->setAAMetadata(AATags);

      Value *Replacement = NewLoad;
      if (WideTy != Root->getType())
        Replacement = Builder.CreateZExt(NewLoad, Root->getType(), "le.zext");

      Root->replaceAllUsesWith(Replacement);

      // Erase the dead tree bottom-up.
      SmallVector<Instruction *, 16> Worklist;
      Worklist.push_back(Root);
      while (!Worklist.empty()) {
        Instruction *Dead = Worklist.pop_back_val();
        if (Erased.contains(Dead) || !Dead->use_empty() ||
            !isInstructionTriviallyDead(Dead))
          continue;
        for (Use &U : Dead->operands()) {
          if (auto *OpI = dyn_cast<Instruction>(U.get()))
            if (OpI->getParent() == BB && !Erased.contains(OpI))
              Worklist.push_back(OpI);
        }
        Erased.insert(Dead);
        Dead->eraseFromParent();
      }
      Changed = true;
    }
  }

  return Changed;
}

} // namespace

PreservedAnalyses CJEndianLoadOpt::run(Function &F,
                                       FunctionAnalysisManager &AM) const {
  if (!EnableCJEndianLoadOpt || F.isDeclaration())
    return PreservedAnalyses::all();

  const DataLayout &DL = F.getDataLayout();
  const auto &TTI = AM.getResult<TargetIRAnalysis>(F);
  auto &AA = AM.getResult<AAManager>(F);

  // BasicAA can consult the dominator tree for separate_storage assumes.
  // Finish all AA queries before splitting blocks invalidates that tree.
  bool ChangedLoads = combineLittleEndianLoads(F, DL, TTI, AA);
  bool ChangedCFG = inlineStdBinaryEndianReads(F, DL, TTI);

  if (ChangedCFG)
    return PreservedAnalyses::none();
  if (ChangedLoads) {
    PreservedAnalyses PA;
    PA.preserveSet<CFGAnalyses>();
    return PA;
  }
  return PreservedAnalyses::all();
}
