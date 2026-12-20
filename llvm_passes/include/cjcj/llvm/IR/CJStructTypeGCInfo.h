//===- llvm/IR/CJStructTypeGCInfo.h - gc info utilities ----------*-C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// This file contains utility functions to generate gc info for llvm types
//
//===----------------------------------------------------------------------===//

#ifndef LLVM_IR_CJStructTypeGCInfo_H
#define LLVM_IR_CJStructTypeGCInfo_H

#include "llvm/IR/Constants.h"
#include "llvm/IR/Module.h"
#include <string>
#include <unordered_map>

namespace llvm {
class Argument;
class CallBase;
class LoadInst;
class StoreInst;

/// Return true if Ptr is statically proven to point exclusively into plain
/// non-heap, non-global storage (e.g. AllocaInst or AS0 local/value pointers).
bool isCJPlainStorage(const Value *Ptr);

/// Return true if Arg is the `this` receiver of a `record_mut` function whose
/// companion `$BP` owner pointer is passed in `Arg->getArgNo() + 1`.
bool isCJMutThisArg(const Argument *Arg);

/// Return true if LI is a simple managed-heap reference load (AS1 value loaded
/// from AS1 pointer) that requires ZGC read-barrier lowering rather than a
/// raw unbarriered/colored load.
bool isManagedAS1RefLoad(const LoadInst &LI);

/// Return true if SI is a simple managed-heap reference store (AS1 value stored
/// to AS1 pointer) that requires ZGC write-barrier lowering rather than a raw
/// plain/stack store.
bool isManagedAS1RefStore(const StoreInst &SI);

/// Return true if I is a managed AS1 reference load or store.
bool isManagedAS1RefAccess(const Instruction &I);

/// Return the pointee encoded in a typed pointer, if any.
inline Type *getCJTypedPointeeType(PointerType *PT) {
  return PT->isOpaque() ? nullptr : PT->getNonOpaquePointerElementType();
}

/// Extract the StructType carried directly as ConstantAsMetadata
/// (e.g. !{%T undef}) in !AggType / !RelatedType / !gc_type metadata.
StructType *getCJLayoutStructType(const MDNode *MD);

/// Build a single-operand MDNode carrying ST as ConstantAsMetadata(undef).
MDNode *createCJLayoutMetadata(StructType *ST);

/// Query function-level !cj.param.layouts metadata for parameter ArgNo.
/// Format: !{i32 paramIdx0, %StructTy0 undef, i32 paramIdx1, %StructTy1 undef, ...}
StructType *getCJParamLayout(const Function *F, unsigned ArgNo);

/// Set or update parameter ArgNo's layout in function-level !cj.param.layouts.
void setCJParamLayout(Function &F, unsigned ArgNo, StructType *ST);

/// Query call-site !cj.param.layouts metadata for argument ArgNo.
StructType *getCJCallParamLayout(const CallBase *CB, unsigned ArgNo);

/// Set or update argument ArgNo's layout in call-site !cj.param.layouts.
void setCJCallParamLayout(CallBase &CB, unsigned ArgNo, StructType *ST);

/// Remap function-level !cj.param.layouts from OldF onto NewF using
/// OldToNewArgNo (negative entries drop the corresponding parameter layout).
void remapCJParamLayouts(Function &NewF, const Function &OldF,
                         ArrayRef<int> OldToNewArgNo);

/// Remap call-site !cj.param.layouts from OldCB onto NewCB using OldToNewArgNo
/// (negative entries drop the corresponding argument layout; when
/// PreserveTrailingVarArgs is true, arguments at index >= OldToNewArgNo.size()
/// are shifted to NewFixedArgCount + (OldIdx - OldToNewArgNo.size())).
void remapCJCallParamLayouts(CallBase &NewCB, const CallBase &OldCB,
                             ArrayRef<int> OldToNewArgNo,
                             bool PreserveTrailingVarArgs = false,
                             unsigned NewFixedArgCount = 0);

/// Return the structural ExtensionDef layout without relying on getTypeByName.
StructType *getCJExtensionDefLayout(LLVMContext &C);

/// Return the type accessed through V, or nullptr when it is unknown.
/// Site's AggType describes the barrier payload beginning at V.
Type *getCJPointeeType(const Value *V, const Instruction *Site = nullptr);

struct BitMapInfo {
  bool HasRef = false;
  std::string BMStr;
};

struct TypeGCInfo {
  uint32_t ObjSize = 0;
  BitMapInfo BMInfo;
  Type *ElementType = nullptr;
};

struct CommonBitmap {
  explicit CommonBitmap(Module &M) : M(M), DL(M.getDataLayout()) {}
  Constant *insertBitMapU64(const std::string &BMStr, Type *CommonBMType);
  Constant *insertBitMapGV(const std::string &BMStr, Type *CommonBMType,
                           const std::string &BitMapName);
  Constant *getOrInsertBitMap(const std::string &BMStr, Type *CommonBMType,
                              const std::string &BitMapName);

  Module &M;
  const DataLayout &DL;
  std::unordered_map<std::string, Constant *> BitMapStr2Constant;
};

class CJStructTypeGCInfo : public CommonBitmap {
public:
  explicit CJStructTypeGCInfo(Module &Module) : CommonBitmap(Module) {
    PtrSize = DL.getPointerSize();
    assert(PtrSize ==
               DL.getABITypeAlignment(Type::getInt8PtrTy(M.getContext())) &&
           "PtrSize should be equal to PtrAlignment");
  }
  ~CJStructTypeGCInfo() = default;

  TypeGCInfo &getOrInsertTypeGCInfo(StructType *ST, bool IsArrayType = false);
  Constant *getOrInsertStructBarrierGCTib(const CallBase &Call,
                                         StringRef PassName);

private:
  bool isReferenceType(Type *T) {
    return (T->isPointerTy() && T->getPointerAddressSpace() == 1);
  }

  TypeGCInfo &insertArrayTypeGCInfo(StructType *ST);

  TypeGCInfo &insertNonArrayTypeGCInfo(StructType *ST);

  void getOrInsertArrayTypeGCInfo(ArrayType *AT, BitMapInfo &BMInfo,
                                  uint64_t &CurSize);

  void fillBMInfo(Type *Ty, BitMapInfo &BMInfo, uint64_t &CurSize);

  unsigned PtrSize;
  std::unordered_map<Type *, TypeGCInfo> Type2GCInfo;
};
} // end namespace llvm

#endif // LLVM_IR_CJStructTypeGCInfo_H
