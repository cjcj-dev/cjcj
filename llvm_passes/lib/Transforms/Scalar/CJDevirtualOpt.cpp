//===- CJDevirtualOpt.cpp - -------------------------------------*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// This file provides interface to "CJ Devirtual Optimization" pass.
//
// This pass converts cj virtual call into direct call if possible.
//
//===----------------------------------------------------------------------===//
#include "cjcj/Transforms/Scalar/CJDevirtualOpt.h"

#include "llvm/Analysis/LoopInfo.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/IntrinsicInst.h"
#include "cjcj/Transforms/IPO/CJPartialEscapeAnalysis.h"
#include "cjcj/Transforms/Scalar/CJFillMetadata.h"
#include "llvm/Transforms/Utils/CallGraphUpdater.h"

using namespace llvm;

namespace {

struct IntroTypeLoad {
  LoadInst *LI;
  SmallVector<LoadInst *, 4> FuncTableLoads;
  IntroTypeLoad(LoadInst *LI, SmallVector<LoadInst *, 4> FuncTableLoads)
      : LI(LI), FuncTableLoads(FuncTableLoads) {}
};

struct IntroTypeCall {
  CallInst *CI;
  SmallVector<LoadInst *, 4> FuncTableLoads;
  IntroTypeCall(CallInst *CI, SmallVector<LoadInst *, 4> FuncTableLoads)
      : CI(CI), FuncTableLoads(FuncTableLoads) {}
};

struct DevirtualCallData {
  SmallVector<CallInst *, 8> IsSubTypes;
  SmallVector<IntroTypeCall, 4> GetMtableFuncs;
  SmallVector<IntroTypeLoad, 4> IntroTypeLoads;
  SmallVector<CallInst *, 4> VTableUpdates;
  // Unlowered llvm.cj.get.vtable.func calls (lowering is deferred at -O2).
  SmallVector<CallInst *, 4> VTableFuncs;
  SetVector<Function *> FuncPtrs;

  void getRelatedFuncTableLoad(Instruction *Inst,
                               SmallVector<LoadInst *, 4> &FTLIS) {
    SmallVector<Value *, 8> Worklist = {Inst};
    while (!Worklist.empty()) {
      auto *I = dyn_cast<Instruction>(Worklist.pop_back_val());
      assert(I != nullptr);
      switch (I->getOpcode()) {
      default:
        break;
      case Instruction::Call: {
        auto *CB = cast<CallBase>(I);
        if (!CB->getCalledFunction() ||
            CB->getCalledFunction()->getName() != "CJ_MCC_GetMTable")
          break;
        for (auto *UI : I->users())
          Worklist.push_back(UI);
        break;
      }
      case Instruction::Load: {
        if (I->hasMetadata(LLVMContext::MD_func_table)) {
          FTLIS.push_back(cast<LoadInst>(I));
          break;
        }
      }
        LLVM_FALLTHROUGH;
      case Instruction::GetElementPtr:
      case Instruction::BitCast: {
        for (auto *UI : I->users())
          Worklist.push_back(UI);
      } break;
      }
    }
    // Generally, each LI with IntroType must have a corresponding LI with
    // FuncTable, but in some optimization scenarios LI(FuncTable) may optimize.
    // Conservative treatment.
  }

  explicit DevirtualCallData(Function &F) {
    for (Instruction &I : instructions(F)) {
      // LI: virtual call.
      if (auto *LI = dyn_cast<LoadInst>(&I);
          LI && LI->hasMetadata(LLVMContext::MD_virtual_call)) {
        SmallVector<LoadInst *, 4> FTLIS;
        getRelatedFuncTableLoad(LI, FTLIS);
        if (FTLIS.empty())
          continue;
        IntroTypeLoads.push_back(IntroTypeLoad(LI, FTLIS));
        continue;
      }

      // CI: interface call.
      auto *CI = dyn_cast<CallInst>(&I);
      if (!CI || CI->getCalledFunction() == nullptr)
        continue;
      if (CI->getIntrinsicID() == Intrinsic::cj_get_vtable_func) {
        VTableFuncs.push_back(CI);
        continue;
      }
      StringRef Name = CI->getCalledFunction()->getName();
      if (Name == "CJ_MCC_UpdateVMT" && CI->arg_size() == 3 &&
          CI->getType()->isVoidTy() && CI->doesNotThrow() &&
          CI->hasFnAttr("gc-leaf-function") &&
          CI->hasFnAttr("cj-runtime") && !CI->hasOperandBundles() &&
          !CI->isConvergent() && !CI->isTailCall()) {
        VTableUpdates.push_back(CI);
        continue;
      }
      if (Name == "CJ_MCC_IsSubType") {
        IsSubTypes.push_back(CI);
        continue;
      }
      if (Name == "CJ_MCC_GetMTable") {
        SmallVector<LoadInst *, 4> FTLIS;
        getRelatedFuncTableLoad(CI, FTLIS);
        if (FTLIS.empty())
          continue;
        GetMtableFuncs.push_back(IntroTypeCall(CI, FTLIS));
      }
    }
  }
};

} // namespace

static void replaceIsSubType(CallBase *CI, bool Result) {
  CI->replaceAllUsesWith(
      ConstantInt::getBool(Type::getInt1Ty(CI->getContext()), Result));
  CI->eraseFromParent();
}

static bool isWellFormedTypeInfo(GlobalVariable *GV) {
  if (!GV || !GV->hasInitializer())
    return false;
  auto *Data = dyn_cast<ConstantStruct>(GV->getInitializer());
  if (!Data || Data->getNumOperands() < CIT_MAX)
    return false;
  auto *Kind = dyn_cast<ConstantInt>(Data->getOperand(CIT_TYPE));
  if (!Kind)
    return false;
  int64_t Value = Kind->getSExtValue();
  return Value >= TK_CLASS && Value < TK_MAX;
}

static bool hasTypeInfoList(GlobalVariable *GV, unsigned OperandIndex,
                            unsigned Count) {
  if (!isWellFormedTypeInfo(GV))
    return false;
  auto *Data = cast<ConstantStruct>(GV->getInitializer());
  if (OperandIndex >= Data->getNumOperands())
    return false;
  auto *ListGV = dyn_cast<GlobalVariable>(
      Data->getOperand(OperandIndex)->stripPointerCasts());
  if (!ListGV || !ListGV->hasInitializer())
    return false;
  auto *List = dyn_cast<Constant>(ListGV->getInitializer());
  if (!List || List->getNumOperands() < Count)
    return false;
  for (unsigned I = 0; I < Count; ++I)
    if (!dyn_cast<GlobalVariable>(List->getOperand(I)->stripPointerCasts()))
      return false;
  return true;
}

static bool isWellFormedExtensionDef(GlobalVariable *GV) {
  if (!GV || !GV->hasInitializer())
    return false;
  auto *Data = dyn_cast<ConstantStruct>(GV->getInitializer());
  if (!Data || Data->getNumOperands() < ET_FUNC_TABLE + 1)
    return false;
  for (unsigned I = ET_TYPE_PARAM_COUNT; I <= ET_FUNC_TABLE_SIZE; ++I)
    if (!isa<ConstantInt>(Data->getOperand(I)))
      return false;
  return true;
}

static bool getOriginTypeName(GlobalVariable *GV, std::string &Result) {
  if (!isWellFormedTypeInfo(GV))
    return false;
  if (!GV->hasAttribute("CFileKlass")) {
    std::string Name = GV->getName().str();
    size_t Pos = Name.rfind(".ti");
    if (Pos == std::string::npos)
      return false;
    Result = Name.substr(0, Pos);
    return true;
  }
  auto *Data = cast<ConstantStruct>(GV->getInitializer());
  Constant *GenericFrom = Data->getOperand(CIT_GENERIC_FROM);
  GlobalVariable *TT = nullptr;
  if (!GenericFrom->isNullValue())
    TT = dyn_cast<GlobalVariable>(GenericFrom->stripPointerCasts());
  if (!GenericFrom->isNullValue() && !TT)
    return false;
  if (TT && TT->hasInitializer()) {
    std::string Name = TT->getName().str();
    size_t Pos = Name.rfind(".tt");
    if (Pos == std::string::npos)
      return false;
    Result = Name.substr(0, Pos) + "<T>";
    return true;
  } else {
    std::string Name = GV->getName().str();
    size_t Pos = Name.rfind(".ti");
    if (Pos == std::string::npos)
      return false;
    Result = Name.substr(0, Pos);
    return true;
  }
}

// Find the extension-def. Return global value, if the Any extension def
// the Interface. Otherwise, return nullptr.
static GlobalVariable *getExtensionDef(GlobalVariable *Any,
                                       GlobalVariable *Interface) {
  if (!Any->hasInitializer() || !Interface->hasInitializer())
    return nullptr;

  std::string TypeStr1;
  std::string TypeStr2;
  if (!getOriginTypeName(Any, TypeStr1) ||
      !getOriginTypeName(Interface, TypeStr2))
    return nullptr;
  bool Ambiguous =
      TypeStr1.find("_ed_") != std::string::npos ||
      TypeStr2.find("_ed_") != std::string::npos ||
      (TypeStr1.size() >= 3 &&
       TypeStr1.compare(TypeStr1.size() - 3, 3, "_ed") == 0) ||
      (TypeStr2.size() >= 3 && TypeStr2.compare(0, 3, "ed_") == 0);
  std::string ExtensionDefName =
      TypeStr1 + (Ambiguous ? "|ed|" : "_ed_") + TypeStr2;
  Module *M = Any->getParent();
  return M->getGlobalVariable(ExtensionDefName, true);
}

// Find the extension def through which Klass0 implements Klass1, if it can be
// identified at compile time. The def is looked up by origin type names, which
// drop the type arguments of generic instances (both I<Int64> and I<String> map
// to "I<T>"), so the def found by name only describes Klass1 if it stores a
// concrete interface TypeInfo that is exactly Klass1. A generic interface is
// computed at runtime by an interface function and a where condition decides
// at runtime whether the def applies at all; neither can be resolved here.
static GlobalVariable *getExactExtensionDef(GlobalVariable *Klass0,
                                            GlobalVariable *Klass1) {
  GlobalVariable *EDGV = getExtensionDef(Klass0, Klass1);
  if (EDGV == nullptr || !isWellFormedExtensionDef(EDGV))
    return nullptr;
  auto *Data = cast<ConstantStruct>(EDGV->getInitializer());
  if (!Data->getOperand(ET_WHERE_COND_FN)->isNullValue())
    return nullptr;
  ExtensionDefData ED(EDGV);
  if (!ED.IsInterfaceTypeInfo || ED.InterfaceTypeInfo != Klass1)
    return nullptr;
  return EDGV;
}

// Result of the subtype inference that is done at compile time. `Unknown` means
// that the relation can not be decided from the type info metadata that is
// visible in this module, e.g. when a type info is declared in another module.
// `Unknown` must never be folded, otherwise the runtime subtype check would be
// replaced by a wrong answer, while `NotSubType` is a definitive answer.
enum class SubTypeResult { SubType, NotSubType, Unknown };

static SubTypeResult isSubType(GlobalVariable *Klass0, GlobalVariable *Klass1) {
  if (Klass0 == nullptr)
    return SubTypeResult::NotSubType;

  if (Klass0 == Klass1)
    return SubTypeResult::SubType;

  // The type info is declared in another module, its kind, fields, type args
  // and super class are not available here.
  if (!isWellFormedTypeInfo(Klass0) || !isWellFormedTypeInfo(Klass1))
    return SubTypeResult::Unknown;

  TypeInfo K0(Klass0);
  TypeInfo K1(Klass1);

  // An interface involved in a nested comparison (function parameter/return
  // type, tuple field, ...) can not be decided here: it depends on the
  // extension data of the source type, which is only consulted by
  // `tryInferSubType` for the subtype check itself. Returning `Unknown` keeps
  // the runtime check instead of aborting or folding a wrong answer.
  if (K0.isInterface() || K1.isInterface())
    return SubTypeResult::Unknown;

  switch (K0.Kind) {
  case TK_NOTHING:
    return SubTypeResult::SubType;
  case TK_TUPLE: {
    if (!K1.isTuple())
      return SubTypeResult::NotSubType;

    auto *K0FieldNumValue =
        dyn_cast<ConstantInt>(K0.Data->getOperand(CIT_FIELD_NUM));
    auto *K1FieldNumValue =
        dyn_cast<ConstantInt>(K1.Data->getOperand(CIT_FIELD_NUM));
    if (!K0FieldNumValue || !K1FieldNumValue)
      return SubTypeResult::Unknown;
    unsigned K0FieldNum = K0.getFieldNum();
    unsigned K1FieldNum = K1.getFieldNum();
    if (K0FieldNum != K1FieldNum)
      return SubTypeResult::NotSubType;
    if (!hasTypeInfoList(Klass0, CIT_FIELD, K0FieldNum) ||
        !hasTypeInfoList(Klass1, CIT_FIELD, K1FieldNum))
      return SubTypeResult::Unknown;

    for (unsigned i = 0; i < K0FieldNum; ++i) {
      SubTypeResult Result = isSubType(K0.getField(i), K1.getField(i));
      if (Result != SubTypeResult::SubType)
        return Result;
    }
    return SubTypeResult::SubType;
  }
  case TK_FUNC: {
    return SubTypeResult::Unknown;
  }
  case TK_CFUNC: {
    if (K1.Kind != TK_CFUNC)
      return SubTypeResult::NotSubType;

    auto *K0TypeArgNum =
        dyn_cast<ConstantInt>(K0.Data->getOperand(CIT_TYPE_ARG_NUM));
    auto *K1TypeArgNum =
        dyn_cast<ConstantInt>(K1.Data->getOperand(CIT_TYPE_ARG_NUM));
    if (!K0TypeArgNum || !K1TypeArgNum)
      return SubTypeResult::Unknown;
    unsigned TypeArgNum = K0.getTypeArgNum();
    if (TypeArgNum != K1.getTypeArgNum())
      return SubTypeResult::NotSubType;

    if (TypeArgNum == 0)
      return SubTypeResult::Unknown;
    if (!hasTypeInfoList(Klass0, CIT_TYPE_ARG, TypeArgNum) ||
        !hasTypeInfoList(Klass1, CIT_TYPE_ARG, TypeArgNum))
      return SubTypeResult::Unknown;

    // Note: the first of TypeArgs is the return type.
    constexpr unsigned ReturnTypeIdx = 0;
    SubTypeResult Result =
        isSubType(K0.getTypeArg(ReturnTypeIdx), K1.getTypeArg(ReturnTypeIdx));
    if (Result != SubTypeResult::SubType)
      return Result;

    // Note: the parameter type of a function is contra-variant.
    for (unsigned i = ReturnTypeIdx + 1; i < TypeArgNum; ++i) {
      Result = isSubType(K1.getTypeArg(i), K0.getTypeArg(i));
      if (Result != SubTypeResult::SubType)
        return Result;
    }
    return SubTypeResult::SubType;
  }
  case TK_RAWARRAY:
    // The array type has no subtype relationship.
    return SubTypeResult::NotSubType;
  case TK_CLASS:
  case TK_TEMP_ENUM: {
    if (!K1.isClass())
      return SubTypeResult::NotSubType;

    GlobalVariable *SuperKlass = K0.getSuperOrComponent();
    while (SuperKlass != nullptr) {
      if (SuperKlass == Klass1)
        return SubTypeResult::SubType;

      if (!SuperKlass->hasInitializer())
        return SubTypeResult::Unknown;

      auto *SuperData = dyn_cast<ConstantStruct>(SuperKlass->getInitializer());
      if (!SuperData || SuperData->getNumOperands() <= CIT_SUPER)
        return SubTypeResult::Unknown;
      Constant *SuperRef = SuperData->getOperand(CIT_SUPER);
      if (!SuperRef->isNullValue() &&
          !isa<GlobalVariable>(SuperRef->stripPointerCasts()))
        return SubTypeResult::Unknown;

      TypeInfo Super(SuperKlass);
      SuperKlass = Super.getSuperOrComponent();
    }
    return SubTypeResult::NotSubType;
  }
  default:
    if (K0.isInterface() || K1.isInterface())
      return SubTypeResult::Unknown;

    return SubTypeResult::Unknown;
  }
  return SubTypeResult::NotSubType;
}

// Return Yes if K0 is a subtype of K1, No if it is not, and Unknown if the
// relation can not be decided from the metadata visible here.
static SubTypeResult isFunctionSubType(TypeInfo &K0, TypeInfo &K1) {
  // The function type information is stored in the `SuperClass`
  // of the closure instance. Therefore, having SuperClass and
  // SuperClass->IsFunc are prerequisites for the instance to be
  // of the function type.
  auto Super = K0.getSuperOrComponent();
  if (!Super)
    return SubTypeResult::NotSubType;

  // The super class can be declared in another module, then its content is
  // unknown here.
  if (!isWellFormedTypeInfo(Super))
    return SubTypeResult::Unknown;

  TypeInfo SuperTI(Super);
  if (!SuperTI.isFunction())
    return SubTypeResult::NotSubType;

  // Now, `SuperTI` and `K1` both are Closure type.
  // Get function type from Closure type, i.e., typeArgs[0]:
  auto *K0SuperArgs =
      dyn_cast<ConstantInt>(SuperTI.Data->getOperand(CIT_TYPE_ARG_NUM));
  auto *K0Args = dyn_cast<ConstantInt>(K0.Data->getOperand(CIT_TYPE_ARG_NUM));
  auto *K1Args = dyn_cast<ConstantInt>(K1.Data->getOperand(CIT_TYPE_ARG_NUM));
  if (!K0SuperArgs || !K0Args || !K1Args || K0SuperArgs->getZExtValue() == 0 ||
      K0Args->getZExtValue() == 0 || K1Args->getZExtValue() == 0 ||
      !hasTypeInfoList(Super, CIT_TYPE_ARG, 1) ||
      !hasTypeInfoList(K0.GV, CIT_TYPE_ARG, 1) ||
      !hasTypeInfoList(K1.GV, CIT_TYPE_ARG, 1))
    return SubTypeResult::Unknown;
  GlobalVariable *K0FuncTI = SuperTI.getTypeArg(0);
  GlobalVariable *K1FuncTI = K1.getTypeArg(0);
  K0.resetTypeInfo(K0FuncTI);
  K1.resetTypeInfo(K1FuncTI);
  // In addition, it is necessary to have the same number of TypeArgNum.
  unsigned TypeArgNum = K0.getTypeArgNum();
  if (TypeArgNum != K1.getTypeArgNum())
    return SubTypeResult::NotSubType;

  return isSubType(K0.GV, K1.GV);
}

static bool tryInferSubType(DevirtualCallData &CallData) {
  bool Changed = false;
  if (CallData.IsSubTypes.empty())
    return Changed;

  for (auto CI : CallData.IsSubTypes) {
    GlobalVariable *Klass0 = findTypeInfoGV(CI->getArgOperand(0));
    GlobalVariable *Klass1 = findTypeInfoGV(CI->getArgOperand(1));

    if (Klass0 == nullptr || Klass1 == nullptr)
      continue;

    if (Klass0 == Klass1) {
      replaceIsSubType(CI, true);
      Changed = true;
      continue;
    }

    if (!isWellFormedTypeInfo(Klass0) || !isWellFormedTypeInfo(Klass1))
      continue;

    TypeInfo K0(Klass0);
    TypeInfo K1(Klass1);
    SubTypeResult Result = SubTypeResult::SubType;
    if (K0.isInterface() || K1.isInterface()) {
      // If it finds the extension def of Klass0 for Klass1, the subtype is
      // true. Otherwise, the subtype is unknown.
      if (getExactExtensionDef(Klass0, Klass1) == nullptr)
        continue;
      if (K1.hasTypeTempate()) {
        unsigned Count = K1.getTypeArgNum();
        if (!K0.hasTypeTempate() || !Count || K0.getTypeArgNum() != Count ||
            !hasTypeInfoList(Klass0, CIT_TYPE_ARG, Count) ||
            !hasTypeInfoList(Klass1, CIT_TYPE_ARG, Count))
          continue;
        bool SameArgs = true;
        for (unsigned I = 0; I < Count; ++I)
          SameArgs &= K0.getTypeArg(I) == K1.getTypeArg(I);
        if (!SameArgs)
          continue;
      }
    } else if (K1.isFunction()) {
      Result = isFunctionSubType(K0, K1);
    } else {
      Result = isSubType(Klass0, Klass1);
    }

    // A relation that could not be decided from the metadata must keep the
    // runtime subtype check, otherwise -O2 would replace it with a wrong
    // answer.
    if (Result == SubTypeResult::Unknown)
      continue;

    replaceIsSubType(CI, Result == SubTypeResult::SubType);
    Changed = true;
  }
  return Changed;
}

// For virtual call:
//  %func_ptr = load i8*, i8** %9, !FuncTable
// For interface call:
//  %func_ptr = call i8** @CJ_MCC_GetMTable(i8* %TI1, i8* %TI2, i64 i)
// And then:
//  %func = bitcast i8* %func_ptr to %func_type
//  %ret = call %func_type @func(...)
// ====>
// %ret = call %func_type @specific_callee(...)
static void replaceIVCall(Instruction *I, Function *TableFunc) {
  IRBuilder<> IRB(I);
  auto *BI = IRB.CreateBitCast(TableFunc, I->getType());
  SmallVector<Instruction *, 4> DeadInsts = {I};
  for (auto *U : I->users()) {
    if (auto *II = dyn_cast<IntrinsicInst>(U);
        II && II->getIntrinsicID() == Intrinsic::cj_vfe_info) {
      II->replaceAllUsesWith(BI);
      DeadInsts.push_back(II);
    }
  }
  I->replaceAllUsesWith(BI);
  assert(I->use_empty() && "CJ_MCC_GetMTable user is not empty");
  for (auto *II : DeadInsts)
    II->eraseFromParent();
}

static bool devirtual(DevirtualCallData &CallData) {
  bool Changed = false;
  auto DevirtualImpl = [](GlobalVariable *Klass0, GlobalVariable *Klass1,
                          Instruction *I, uint64_t FuncIndex) {
    if (Klass0 == nullptr || Klass1 == nullptr)
      return false;
    // The function table of a def that does not exactly describe Klass1 (a
    // generic interface, another instance of the interface or a where
    // condition) may hold the implementation of another interface.
    GlobalVariable *ED = getExactExtensionDef(Klass0, Klass1);
    if (ED == nullptr)
      return false;
    ExtensionDefData Data(ED);
    if (FuncIndex >= Data.FuncTableSize)
      return false;
    Function *TableFunc = Data.getFuncByIndex(FuncIndex);
    if (!TableFunc)
      return false;
    replaceIVCall(I, TableFunc);
    return true;
  };
  auto ResolveFTLI =
      [&DevirtualImpl](
          ArrayRef<LoadInst *> FTLIS, GlobalVariable *Klass0,
          SmallVector<LoadInst *, 4> &UnresolvedLoad,
          const std::function<GlobalVariable *(LoadInst *)> &GetKlass1)
      -> bool {
    bool Changed = false;
    for (auto *FTLI : FTLIS) {
      MDNode *MDFT = FTLI->getMetadata(LLVMContext::MD_func_table);
      assert(MDFT != nullptr && "metadata IntroType must have value");
      uint64_t FuncIndex =
          mdconst::extract<ConstantInt>(MDFT->getOperand(0))->getZExtValue();
      bool Resolved = DevirtualImpl(Klass0, GetKlass1(FTLI), FTLI, FuncIndex);
      if (!Resolved) {
        UnresolvedLoad.push_back(FTLI);
      } else {
        Changed = true;
      }
    }
    return Changed;
  };
  // Virtual call still in intrinsic form: Klass0 is the receiver TypeInfo
  // (arg 0), Klass1 comes from !IntroType and the FuncTable index is arg 2.
  for (CallInst *CI : CallData.VTableFuncs) {
    auto *FuncIdx = dyn_cast<ConstantInt>(CI->getArgOperand(2));
    MDNode *MDTI = CI->getMetadata(LLVMContext::MD_intro_type);
    if (!FuncIdx || !MDTI || MDTI->getNumOperands() == 0)
      continue;
    auto *IntroName = dyn_cast<MDString>(MDTI->getOperand(0));
    if (!IntroName)
      continue;
    GlobalVariable *Klass0 = findTypeInfoGV(CI->getArgOperand(0));
    GlobalVariable *Klass1 = CI->getModule()->getGlobalVariable(
        (IntroName->getString() + ".ti").str(), true);
    Changed |= DevirtualImpl(Klass0, Klass1, CI, FuncIdx->getZExtValue());
  }
  if (CallData.GetMtableFuncs.empty() && CallData.IntroTypeLoads.empty())
    return Changed;

  SmallVector<IntroTypeCall, 8> UnresolvedMtableFuncs;
  SmallVector<IntroTypeLoad, 8> UnresolvedIntroTypeLoads;
  for (auto ITC : CallData.GetMtableFuncs) {
    UnresolvedMtableFuncs.push_back(ITC);
  }
  for (auto ITL : CallData.IntroTypeLoads) {
    UnresolvedIntroTypeLoads.push_back(ITL);
  }
  bool OnceResolved = true;
  uint32_t MTableIndex = 0;
  uint32_t LoadIndex = 0;
  while (OnceResolved) {
    OnceResolved = false;
    uint32_t ResolvedMSize = UnresolvedMtableFuncs.size();
    uint32_t ResolvedLSize = UnresolvedIntroTypeLoads.size();
    for (; MTableIndex < ResolvedMSize; MTableIndex++) {
      auto &ITC = UnresolvedMtableFuncs[MTableIndex];
      CallInst *CI = ITC.CI;
      GlobalVariable *Klass0 = findTypeInfoGV(CI->getArgOperand(0));
      GlobalVariable *Klass1 = findTypeInfoGV(CI->getArgOperand(1));
      SmallVector<LoadInst *, 4> UnresolvedLoad;
      OnceResolved |= ResolveFTLI(
          ITC.FuncTableLoads, Klass0, UnresolvedLoad,
          [&Klass1](LoadInst *) -> GlobalVariable * { return Klass1; });
      if (!UnresolvedLoad.empty())
        UnresolvedMtableFuncs.push_back(IntroTypeCall(CI, UnresolvedLoad));
    }
    for (; LoadIndex < ResolvedLSize; LoadIndex++) {
      auto &ITL = UnresolvedIntroTypeLoads[LoadIndex];
      auto *TILI = ITL.LI;
      auto &FTLIS = ITL.FuncTableLoads;
      // If the load pointer is phi or select, no processing is performed
      // currently and can be optimized later.
      if (!isa<GEPOperator>(TILI->getPointerOperand()->stripPointerCasts()))
        continue;
      Value *TI =
          cast<GEPOperator>(TILI->getPointerOperand()->stripPointerCasts())
              ->getPointerOperand();
      // Klass0 is get from TILI (the first load).
      GlobalVariable *Klass0 = findTypeInfoGV(TI);
      SmallVector<LoadInst *, 4> UnresolvedLoad;
      OnceResolved |= ResolveFTLI(
          FTLIS, Klass0, UnresolvedLoad,
          [](LoadInst *FTLI) -> GlobalVariable * {
            MDNode *MDTI = FTLI->getMetadata(LLVMContext::MD_intro_type);
            if (MDTI == nullptr)
              return nullptr;
            assert(MDTI != nullptr && "");
            const Twine &GVName =
                dyn_cast<MDString>(MDTI->getOperand(0))->getString() +
                Twine(".ti");
            // Klass1 is get from FTLI (the last load).
            // This is necessary because TI may be instantiated from TT.
            GlobalVariable *Klass1 =
                FTLI->getModule()->getGlobalVariable(GVName.str(), true);
            return Klass1;
          });
      if (!UnresolvedLoad.empty()) {
        UnresolvedIntroTypeLoads.push_back(IntroTypeLoad(TILI, UnresolvedLoad));
      }
    }
    Changed |= OnceResolved;
  }
  return Changed;
}

PreservedAnalyses CJDevirtualOpt::run(LazyCallGraph::SCC &C,
                                      CGSCCAnalysisManager &AM,
                                      LazyCallGraph &CG,
                                      CGSCCUpdateResult &UR) const {
  FunctionAnalysisManager &FAM =
      AM.getResult<FunctionAnalysisManagerCGSCCProxy>(C, CG).getManager();
  auto LookupLoopInfo = [&FAM](Function &F) -> LoopInfo & {
    return FAM.getResult<LoopAnalysis>(F);
  };
  bool Changed = false;
  CallGraphUpdater CGUpdater;
  CGUpdater.initialize(CG, C, AM, UR);
  for (LazyCallGraph::Node &N : C) {
    Function &F = N.getFunction();
    DevirtualCallData CallData(F);

    // UpdateVMT lazily initializes the extension's function table. Once
    // published, the same lookup is a no-op. Keep the first update on the
    // original entry path, before the invariant table loads it enables.
    for (CallInst *Update : CallData.VTableUpdates) {
      BasicBlock *Header = Update->getParent();
      Loop *L = LookupLoopInfo(F).getLoopFor(Header);
      if (L && Header == L->getHeader() && L->getLoopPreheader() &&
          &*Header->getFirstNonPHIOrDbg() == Update &&
          L->hasLoopInvariantOperands(Update)) {
        Update->moveBefore(
            L->getLoopPreheader()->getTerminator()->getIterator());
        Changed = true;
      }
    }

    Changed |= tryInferSubType(CallData);
    if (devirtual(CallData)) {
      Changed = true;
      for (auto Func : CallData.FuncPtrs) {
        if (!Func->hasEscapeAnalysis() && !Func->isDeclaration()) {
          Changed |= escapeAnalysisFuncImpl(Func, LookupLoopInfo);
        }
      }
      CGUpdater.reanalyzeFunction(F);
    }
  }
  if (Changed) {
    return PreservedAnalyses::none();
  }
  return PreservedAnalyses::all();
}
