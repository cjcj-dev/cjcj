//===- CJExceptionTailOutline.cpp - outline cold throw tails ----*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// A cangjie throw site is a self contained cold sequence:
//   %obj = call @CJ_MCC_NewObject(...)
//   %updated = call @exception_ctor(%obj, [msg,] %ti)
//   call @CJ_MCC_ThrowException(%updated)
//   unreachable
// and every site carries its own copy of it. This pass rewrites the sequence to
// a call of one helper shared by every site that uses the same
// constructor signature, so the hot path keeps a single call and the sequence
// is emitted once.
//
// Sites that build the exception through a runtime factory
//   %obj = call @rt$Create...Exception_msg(msg)
//   call @CJ_MCC_ThrowException(%obj)
//   unreachable
// are outlined the same way, with one helper shared per factory signature.
//
// See CJExceptionTailOutline.h for why the pass runs after inlining.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJExceptionTailOutline.h"

#include "llvm/ADT/STLExtras.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/ADT/StringMap.h"
#include "llvm/ADT/StringRef.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "cjcj/Transforms/Scalar/CJFillMetadata.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/BasicBlock.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/GlobalAlias.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Operator.h"
#include "llvm/IR/ValueHandle.h"
#include "llvm/Support/Casting.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Transforms/Utils/Local.h"

#include <string>

using namespace llvm;

static Instruction *getNextNonDebugInstruction(Instruction *I) {
  for (I = I ? I->getNextNode() : nullptr; I && isa<DbgInfoIntrinsic>(I);
       I = I->getNextNode()) {}
  return I;
}

static Instruction *getPrevNonDebugInstruction(Instruction *I) {
  for (I = I ? I->getPrevNode() : nullptr; I && isa<DbgInfoIntrinsic>(I);
       I = I->getPrevNode()) {}
  return I;
}

namespace llvm {

cl::opt<bool>
    EnableCJExceptionTailExtract("enable-cangjie-exception-tail-extract",
                                 cl::init(true), cl::ReallyHidden);

} // namespace llvm

namespace {

// The `$` keeps these names out of reach of user code: a Cangjie identifier
// cannot contain it (only macro quotes produce DOLLAR_IDENTIFIER), and an `@C`
// export uses the identifier verbatim, so no user declared symbol can ever
// equal one of them.
const static StringRef ExceptionCtor0MangleStr = "__cj$exception_tail_helper0";
const static StringRef ExceptionCtorStringMangleStr =
    "__cj$exception_tail_helper_string";
const static StringRef ExceptionFactoryMangleStr =
    "__cj$exception_tail_helper_factory";
const static StringRef ExceptionCtorArgsMangleStr =
    "__cj$exception_tail_helper_args";
constexpr StringRef ExceptionFactoryAttr = "cj.exception.factory";
constexpr StringRef ExceptionTailAttr = "cj.exception.tail";

/// Rewrites the cold throw tails of one module to shared helpers.
class CJExceptionTailOutliner {
public:
  explicit CJExceptionTailOutliner(Module &M) : M(M), C(M.getContext()) {}

  bool extractExceptionTails(Function &F) {
    if (F.isDeclaration() || F.hasOptNone() || !F.hasCangjieGC() ||
        F.hasFnAttribute(ExceptionTailAttr))
      return false;

    SmallVector<CallInst *, 8> ThrowCalls;
    for (Instruction &I : instructions(F)) {
      auto *CI = dyn_cast<CallInst>(&I);
      if (!CI || CI->getCalledFunction() == nullptr)
        continue;
      if (CI->getCalledFunction()->getName() != "CJ_MCC_ThrowException")
        continue;
      if (!isa_and_nonnull<UnreachableInst>(getNextNonDebugInstruction(CI)))
        continue;
      ThrowCalls.push_back(CI);
    }

    bool Changed = false;
    for (CallInst *ThrowCI : ThrowCalls)
      Changed |= tryExtractExceptionTail(ThrowCI);
    return Changed;
  }

private:
  // Helpers recreate calls with the ordinary C ABI and drop call-site
  // attributes. Allow only parameter and return attributes safe to drop.
  static bool hasOrdinaryCallABI(const CallInst *CI) {
    const auto *Callee = dyn_cast<Function>(CI->getCalledOperand());
    if (!Callee || CI->getCallingConv() != CallingConv::C ||
        Callee->getCallingConv() != CallingConv::C ||
        CI->getFunctionType() != Callee->getFunctionType() ||
        Callee->getAddressSpace() != 0 || Callee->hasFnAttribute("record_mut") ||
        CI->getFunctionType()->isVarArg() || CI->hasOperandBundles() ||
        CI->isMustTailCall() || CI->isConvergent() ||
        CI->hasFnAttr(Attribute::NoDuplicate) ||
        CI->hasFnAttr(Attribute::ReturnsTwice) ||
        CI->hasFnAttr(Attribute::StrictFP) || CI->hasFnAttr(Attribute::NoMerge) ||
        CI->hasFnAttr("no_callee_saved_registers") ||
        CI->hasFnAttr("no_caller_saved_registers"))
      return false;
    auto IsDroppableAttr = [](Attribute Attr) {
      if (Attr.isStringAttribute())
        return false;
      switch (Attr.getKindAsEnum()) {
      case Attribute::NoUndef:
      case Attribute::NonNull:
      case Attribute::Alignment:
      case Attribute::Dereferenceable:
      case Attribute::DereferenceableOrNull:
      case Attribute::NoAlias:
      case Attribute::NoFree:
      case Attribute::Captures:
      case Attribute::Initializes:
      case Attribute::NoFPClass:
      case Attribute::Range:
      case Attribute::ReadNone:
      case Attribute::ReadOnly:
      case Attribute::WriteOnly:
      case Attribute::Returned:
      case Attribute::AllocAlign:
      case Attribute::AllocatedPointer:
        return true;
      default:
        return false;
      }
    };
    auto HasOnlyDroppableAttrs = [CI, &IsDroppableAttr](AttributeList Attrs) {
      if (!llvm::all_of(Attrs.getRetAttrs(), IsDroppableAttr))
        return false;
      for (unsigned I = 0, E = CI->arg_size(); I < E; ++I)
        if (!llvm::all_of(Attrs.getParamAttrs(I), IsDroppableAttr))
          return false;
      return true;
    };
    return HasOnlyDroppableAttrs(CI->getAttributes()) &&
           HasOnlyDroppableAttrs(Callee->getAttributes());
  }

  // Extract a consistent !cj.param.layouts StructType for parameter I from the
  // call site and callee. Returns false only if both carry conflicting layouts.
  static bool collectParamLayout(const CallInst *CI, unsigned ParamIdx,
                                 StructType *&Out) {
    Out = nullptr;
    StructType *CallLayout = getCJCallParamLayout(CI, ParamIdx);
    StructType *CalleeLayout = nullptr;
    if (const auto *Callee = dyn_cast<Function>(CI->getCalledOperand()))
      CalleeLayout = getCJParamLayout(Callee, ParamIdx);
    if (CallLayout && CalleeLayout && CallLayout != CalleeLayout)
      return false;
    Out = CallLayout ? CallLayout : CalleeLayout;
    return true;
  }

  static bool isCjStringLayout(const Type *Ty) {
    auto *ST = dyn_cast_or_null<StructType>(Ty);
    return ST && ST->getNumElements() == 3 &&
           ST->getElementType(0)->isPointerTy() &&
           ST->getElementType(0)->getPointerAddressSpace() == 1 &&
           ST->getElementType(1)->isIntegerTy(32) &&
           ST->getElementType(2)->isIntegerTy(32);
  }

  bool isTypeInfoPointer(Value *V) const {
    auto *PtrTy = dyn_cast<PointerType>(V->getType());
    if (!PtrTy || PtrTy->getAddressSpace() != 0)
      return false;
    StructType *TI = getTypeInfoLayout(C);
    Type *Known = getCJPointeeType(V);
    if (!Known || Known == TI)
      return true;
    if (auto *ST = dyn_cast<StructType>(Known))
      return ST->getNumElements() >= 15;
    return false;
  }

  bool isStringPointer(Value *V) const {
    auto *PtrTy = dyn_cast<PointerType>(V->getType());
    if (!PtrTy || PtrTy->getAddressSpace() != 0)
      return false;
    Type *Known = getCJPointeeType(V);
    return !Known || isCjStringLayout(Known);
  }

  static bool hasTransferableNativeRoots(const Value *V) {
    // Moving the tail across a managed frame is safe only if the forwarding
    // chain has a native root and every reached root is transferable.
    constexpr unsigned MaxNodes = 64;
    SmallPtrSet<const Value *, 16> Visited;
    SmallVector<const Value *, 16> Worklist{V};
    bool FoundRoot = false;
    while (!Worklist.empty()) {
      const Value *Root = Worklist.pop_back_val();
      if (!Visited.insert(Root).second)
        continue;
      auto *PT = dyn_cast<PointerType>(Root->getType());
      if (Visited.size() > MaxNodes || !PT || PT->getAddressSpace() != 0)
        return false;

      if (auto *GEP = dyn_cast<GEPOperator>(Root)) {
        Worklist.push_back(GEP->getPointerOperand());
      } else if (auto *Cast = dyn_cast<BitCastOperator>(Root)) {
        Worklist.push_back(Cast->getOperand(0));
      } else if (auto *Cast = dyn_cast<AddrSpaceCastOperator>(Root)) {
        Worklist.push_back(Cast->getPointerOperand());
      } else if (auto *Phi = dyn_cast<PHINode>(Root)) {
        if (Phi->getNumIncomingValues() > MaxNodes)
          return false;
        append_range(Worklist, Phi->incoming_values());
      } else if (auto *Select = dyn_cast<SelectInst>(Root)) {
        Worklist.push_back(Select->getTrueValue());
        Worklist.push_back(Select->getFalseValue());
      } else if (auto *Freeze = dyn_cast<FreezeInst>(Root)) {
        Worklist.push_back(Freeze->getOperand(0));
      } else if (auto *Alias = dyn_cast<GlobalAlias>(Root)) {
        if (Alias->isInterposable())
          return false;
        Worklist.push_back(Alias->getAliasee());
      } else if (auto *CB = dyn_cast<CallBase>(Root)) {
        if (const Value *Arg = getArgumentAliasingToReturnedPointer(CB, false))
          Worklist.push_back(Arg);
        else if (CB->getIntrinsicID() != Intrinsic::not_intrinsic)
          return false;
        else
          FoundRoot = true;
      } else if (auto *Arg = dyn_cast<Argument>(Root)) {
        if (Arg->hasStructRetAttr() || Arg->hasByValAttr())
          return false;
        FoundRoot = true;
      } else if (isa<AllocaInst, LoadInst, GlobalVariable, Function,
                     ConstantPointerNull, UndefValue>(Root)) {
        FoundRoot = true;
      } else {
        return false;
      }
    }
    return FoundRoot;
  }

  Value *getTransferableArgument(Value *V) const {
    auto *PT = dyn_cast<PointerType>(V->getType());
    if (!PT)
      return V->getType()->isIntegerTy() || V->getType()->isFloatingPointTy()
                 ? V
                 : nullptr;

    if (PT->getAddressSpace() == 0)
      return hasTransferableNativeRoots(V) ? V : nullptr;
    if (PT->getAddressSpace() != 1)
      return nullptr;

    // A bitcast of a canonical object reference is still a base. A GEP or
    // addrspacecast can produce a derived address even with type i8 addrspace(1)*.
    while (auto *Cast = dyn_cast<BitCastOperator>(V))
      V = Cast->getOperand(0);
    if (V->getType() != PointerType::get(Type::getInt8Ty(C), 1))
      return nullptr;
    if (auto *Arg = dyn_cast<Argument>(V)) {
      Function *Parent = Arg->getParent();
      unsigned ThisIndex = Parent->hasParamAttribute(0, Attribute::StructRet)
                               ? 1
                               : 0;
      if (Arg->hasStructRetAttr() || Arg->hasByValAttr() ||
          (Parent->hasFnAttribute("record_mut") && Arg->getArgNo() == ThisIndex))
        return nullptr;
      return V;
    }
    // Ordinary Cangjie calls return object bases. Pointer intrinsics such as
    // ptrmask can instead carry the provenance of an interior operand.
    if (auto *CB = dyn_cast<CallBase>(V))
      return CB->getIntrinsicID() == Intrinsic::not_intrinsic ? V : nullptr;
    return isa<LoadInst, ConstantPointerNull>(V) ? V : nullptr;
  }

  enum class ExceptionTailHelperKind {
    Ctor0,
    CtorString,
    Factory,
  };

  StringRef getExceptionTailHelperName(ExceptionTailHelperKind Kind) const {
    switch (Kind) {
    case ExceptionTailHelperKind::Ctor0:
      return ExceptionCtor0MangleStr;
    case ExceptionTailHelperKind::CtorString:
      return ExceptionCtorStringMangleStr;
    case ExceptionTailHelperKind::Factory:
      return ExceptionFactoryMangleStr;
    }
    llvm_unreachable("unknown exception tail helper kind");
  }

  struct HelperEntry {
    Function *Helper;
    FunctionType *IndirectCallTy;
    Constant *Personality;
    SmallVector<StructType *, 4> ParamLayouts;
  };

  std::pair<Function *, bool>
  getOrCreateHelper(StringRef Name, FunctionType *HelperTy,
                    FunctionType *IndirectCallTy, Function &Caller,
                    ArrayRef<StructType *> ParamLayouts = {}) {
    Constant *Personality = Caller.hasPersonalityFn()
                                ? Caller.getPersonalityFn()
                                : M.getFunction("__cj_personality_v0$");
    auto &Entries = Helpers[Name];
    for (const HelperEntry &Entry : Entries)
      if (Entry.Helper->getFunctionType() == HelperTy &&
          Entry.IndirectCallTy == IndirectCallTy &&
          Entry.Personality == Personality &&
          ArrayRef<StructType *>(Entry.ParamLayouts) == ParamLayouts)
        return {Entry.Helper, false};

    // The indirect signature is part of the key even if opaque pointers or
    // GC argument coercion give two helpers the same interface.
    Function &Func = *Function::Create(HelperTy, GlobalValue::InternalLinkage,
                                       Name, &M);
    Func.addFnAttr(Attribute::NoReturn);
    Func.addFnAttr(Attribute::NoInline);
    Func.addFnAttr(Attribute::Cold);
    Func.addFnAttr(Attribute::OptimizeForSize);
    Func.addFnAttr(Attribute::MinSize);
    Func.addFnAttr(ExceptionTailAttr);
    Func.setGC("cangjie");
    // Win64 stack walking requires unwind data for this new managed frame,
    // including when all direct calls are known not to unwind in LLVM IR.
    if (Triple(M.getTargetTriple()).isOSWindows())
      Func.setUWTableKind(UWTableKind::Default);
    if (Personality)
      Func.setPersonalityFn(Personality);
    for (unsigned I = 0, E = ParamLayouts.size(); I < E; ++I)
      if (ParamLayouts[I])
        setCJParamLayout(Func, I, ParamLayouts[I]);
    SmallVector<StructType *, 4> StoredLayouts(ParamLayouts.begin(),
                                               ParamLayouts.end());
    Entries.push_back(
        {&Func, IndirectCallTy, Personality, std::move(StoredLayouts)});
    return {&Func, true};
  }

  Function *getOrInsertNewObjectFunc() {
    auto *RefTy = PointerType::get(Type::getInt8Ty(C), 1);
    auto *NewObjTy = FunctionType::get(
        RefTy, {PointerType::get(Type::getInt8Ty(C), 0), Type::getInt32Ty(C)}, false);
    Function *NewObjFunc = M.getFunction("CJ_MCC_NewObject");
    if (NewObjFunc == nullptr)
      NewObjFunc =
          M.declareCJRuntimeFunc("CJ_MCC_NewObject", NewObjTy, false, true);
    return NewObjFunc;
  }

  Function *getOrInsertThrowExceptionFunc() {
    auto *RefTy = PointerType::get(Type::getInt8Ty(C), 1);
    auto *ThrowTy = FunctionType::get(Type::getVoidTy(C), {RefTy}, false);
    Function *ThrowFunc = M.getFunction("CJ_MCC_ThrowException");
    if (ThrowFunc == nullptr)
      ThrowFunc = M.declareCJRuntimeFunc("CJ_MCC_ThrowException", ThrowTy,
                                         false, false);
    return ThrowFunc;
  }

  void buildExceptionTailHelperBody(Function &Func,
                                    ExceptionTailHelperKind Kind,
                                    PointerType *TypeInfoTy, Type *MsgTy,
                                    Type *CtorRetTy, bool AllocationNoAlias,
                                    StructType *MsgLayout) {
    auto *RefTy = PointerType::get(Type::getInt8Ty(C), 1);
    Function *NewObjFunc = getOrInsertNewObjectFunc();
    Function *ThrowFunc = getOrInsertThrowExceptionFunc();

    auto ArgIt = Func.arg_begin();
    Argument *AllocTypeInfo = &*ArgIt++;
    AllocTypeInfo->setName("alloc_ti");
    Argument *AllocSize = &*ArgIt++;
    AllocSize->setName("alloc_size");
    Argument *Ctor = &*ArgIt++;
    Ctor->setName("ctor");
    Argument *TypeInfo = &*ArgIt++;
    TypeInfo->setName("ctor_ti");
    Argument *Msg = nullptr;
    if (Kind == ExceptionTailHelperKind::CtorString) {
      Msg = &*ArgIt++;
      Msg->setName("msg");
    }

    BasicBlock *Entry = BasicBlock::Create(C, "entry", &Func);
    IRBuilder<> IRB(Entry);
    // Allocation and construction have independent inputs. In particular the
    // constructor may ignore a null/poison TypeInfo, and its TypeInfo need not
    // describe this allocation. Preserve the actual allocation size too; do
    // not introduce a load or recompute it from constructor metadata.
    auto *Obj =
        IRB.CreateCall(NewObjFunc, {AllocTypeInfo, AllocSize}, "obj");
    if (AllocationNoAlias)
      Obj->addRetAttr(Attribute::NoAlias);
    CallInst *Initialized;
    if (Kind == ExceptionTailHelperKind::Ctor0) {
      auto *CtorTy =
          FunctionType::get(CtorRetTy, {RefTy, TypeInfoTy}, false);
      Initialized = IRB.CreateCall(CtorTy, Ctor, {Obj, TypeInfo});
    } else {
      auto *CtorTy = FunctionType::get(CtorRetTy,
                                      {RefTy, MsgTy, TypeInfoTy}, false);
      Initialized = IRB.CreateCall(CtorTy, Ctor, {Obj, Msg, TypeInfo});
      if (MsgLayout)
        setCJCallParamLayout(*Initialized, 1, MsgLayout);
    }
    // Registration may relocate the receiver. The managed constructor's
    // returned reference, not its input allocation, is the throw operand.
    Value *Thrown = CtorRetTy->isVoidTy() ? Obj : Initialized;
    IRB.CreateCall(ThrowFunc, {Thrown});
    IRB.CreateUnreachable();
  }

  Function *getOrInsertExceptionTailFunc(ExceptionTailHelperKind Kind,
                                         PointerType *TypeInfoTy, Type *MsgTy,
                                         Type *CtorRetTy, bool AllocationNoAlias,
                                         StructType *MsgLayout,
                                         Function &Caller) {
    auto *RefTy = PointerType::get(Type::getInt8Ty(C), 1);
    SmallVector<Type *, 3> CtorArgTys{RefTy};
    if (Kind == ExceptionTailHelperKind::CtorString)
      CtorArgTys.push_back(MsgTy);
    CtorArgTys.push_back(TypeInfoTy);
    auto *CtorTy = FunctionType::get(CtorRetTy, CtorArgTys, false);
    // Helper ABI (the _ref variants use ref-returning constructor pointers):
    //   helper0(i8* allocTI, i32 size, void (ref, TypeInfo*)*, TypeInfo*)
    //   helper_string(i8* allocTI, i32 size,
    //                 void (ref, String*, TypeInfo*)*, TypeInfo*, String*)
    SmallVector<Type *, 5> HelperArgTys{PointerType::get(Type::getInt8Ty(C), 0),
                                       Type::getInt32Ty(C),
                                       PointerType::getUnqual(CtorTy), TypeInfoTy};
    SmallVector<StructType *, 5> HelperLayouts(4, nullptr);
    if (Kind == ExceptionTailHelperKind::CtorString) {
      HelperArgTys.push_back(MsgTy);
      HelperLayouts.push_back(MsgLayout);
    }
    auto *FT = FunctionType::get(Type::getVoidTy(C), HelperArgTys, false);

    // Void and ref-returning constructors have different indirect-call ABIs.
    // Keep separate helpers so module traversal order cannot suppress either.
    std::string Name = getExceptionTailHelperName(Kind).str();
    if (!CtorRetTy->isVoidTy())
      Name += "_ref";
    if (AllocationNoAlias)
      Name += "_alloc_noalias";
    auto Entry = getOrCreateHelper(Name, FT, CtorTy, Caller, HelperLayouts);
    if (Entry.second)
      buildExceptionTailHelperBody(*Entry.first, Kind, TypeInfoTy, MsgTy, CtorRetTy,
                                   AllocationNoAlias, MsgLayout);
    return Entry.first;
  }

  /// Body of the factory helper: everything the factory needs to run, then the
  /// throw of whatever object it handed back.
  void buildFactoryTailHelperBody(Function &Func, FunctionType *FactoryTy,
                                  ArrayRef<StructType *> ParamLayouts) {
    auto *RefTy = PointerType::get(Type::getInt8Ty(C), 1);
    Function *ThrowFunc = getOrInsertThrowExceptionFunc();
    BasicBlock *Entry = BasicBlock::Create(C, "entry", &Func);
    IRBuilder<> IRB(Entry);

    // The helper ABI is the factory's own argument list followed by the factory
    // it has to call, so every site whose factory takes the same arguments can
    // share one helper no matter which exception it throws.
    SmallVector<Value *, 4> Args;
    auto ArgIt = Func.arg_begin();
    for (Type *ArgTy : FactoryTy->params())
      Args.push_back(IRB.CreateBitCast(&*ArgIt++, ArgTy));
    Argument *Factory = &*ArgIt;
    Factory->setName("factory");

    CallInst *ObjCall = IRB.CreateCall(FactoryTy, Factory, Args, "obj");
    for (unsigned I = 0, E = FactoryTy->getNumParams(); I < E; ++I)
      if (I < ParamLayouts.size() && ParamLayouts[I])
        setCJCallParamLayout(*ObjCall, I, ParamLayouts[I]);
    Value *Obj = ObjCall;
    if (Obj->getType() != RefTy)
      Obj = IRB.CreateBitCast(Obj, RefTy);
    IRB.CreateCall(ThrowFunc, {Obj});
    IRB.CreateUnreachable();
  }

  Function *getOrInsertFactoryTailFunc(FunctionType *FactoryTy,
                                       ArrayRef<StructType *> FactoryLayouts,
                                       Function &Caller) {
    SmallVector<Type *, 4> HelperArgTys(FactoryTy->param_begin(),
                                        FactoryTy->param_end());
    for (Type *&Ty : HelperArgTys)
      if (Ty->isPointerTy() && Ty->getPointerAddressSpace() == 1)
        Ty = PointerType::get(Type::getInt8Ty(C), 1);
    HelperArgTys.push_back(PointerType::getUnqual(FactoryTy));
    SmallVector<StructType *, 5> HelperLayouts(FactoryLayouts.begin(),
                                               FactoryLayouts.end());
    HelperLayouts.push_back(nullptr); // factory pointer itself
    auto *FT = FunctionType::get(Type::getVoidTy(C), HelperArgTys, false);

    StringRef Name =
        getExceptionTailHelperName(ExceptionTailHelperKind::Factory);
    auto Entry = getOrCreateHelper(Name, FT, FactoryTy, Caller, HelperLayouts);
    if (Entry.second)
      buildFactoryTailHelperBody(*Entry.first, FactoryTy, HelperLayouts);
    return Entry.first;
  }

  /// Helper for constructors whose argument list is not the canonical
  /// `(ref, [String*,] TypeInfo*)` one, e.g. `(ref)` or `(ref, String*)`:
  ///   helper_argsN(i8* allocTI, i32 size, CtorTy* ctor, <ctor args 1..N>)
  /// The constructor's own trailing parameter types are forwarded unchanged,
  /// so the helper is shared by every site with the same constructor type.
  Function *getOrInsertCtorArgsTailFunc(FunctionType *CtorTy,
                                        bool AllocationNoAlias,
                                        ArrayRef<StructType *> TrailingLayouts,
                                        Function &Caller) {
    SmallVector<Type *, 6> HelperArgTys{PointerType::get(Type::getInt8Ty(C), 0),
                                       Type::getInt32Ty(C),
                                       PointerType::getUnqual(CtorTy)};
    HelperArgTys.append(std::next(CtorTy->param_begin()), CtorTy->param_end());
    SmallVector<StructType *, 6> HelperLayouts(3, nullptr);
    HelperLayouts.append(TrailingLayouts.begin(), TrailingLayouts.end());
    auto *FT = FunctionType::get(Type::getVoidTy(C), HelperArgTys, false);

    std::string Name = (Twine(ExceptionCtorArgsMangleStr) +
                        Twine(CtorTy->getNumParams() - 1))
                           .str();
    if (!CtorTy->getReturnType()->isVoidTy())
      Name += "_ref";
    if (AllocationNoAlias)
      Name += "_alloc_noalias";
    auto Entry = getOrCreateHelper(Name, FT, CtorTy, Caller, HelperLayouts);
    if (!Entry.second)
      return Entry.first;

    Function &Func = *Entry.first;
    Function *NewObjFunc = getOrInsertNewObjectFunc();
    Function *ThrowFunc = getOrInsertThrowExceptionFunc();
    auto ArgIt = Func.arg_begin();
    Argument *AllocTypeInfo = &*ArgIt++;
    AllocTypeInfo->setName("alloc_ti");
    Argument *AllocSize = &*ArgIt++;
    AllocSize->setName("alloc_size");
    Argument *Ctor = &*ArgIt++;
    Ctor->setName("ctor");

    BasicBlock *EntryBB = BasicBlock::Create(C, "entry", &Func);
    IRBuilder<> IRB(EntryBB);
    auto *Obj = IRB.CreateCall(NewObjFunc, {AllocTypeInfo, AllocSize}, "obj");
    if (AllocationNoAlias)
      Obj->addRetAttr(Attribute::NoAlias);
    SmallVector<Value *, 4> CtorArgs{Obj};
    for (; ArgIt != Func.arg_end(); ++ArgIt)
      CtorArgs.push_back(&*ArgIt);
    CallInst *Initialized = IRB.CreateCall(CtorTy, Ctor, CtorArgs);
    for (unsigned I = 0, E = TrailingLayouts.size(); I < E; ++I)
      if (TrailingLayouts[I])
        setCJCallParamLayout(*Initialized, I + 1, TrailingLayouts[I]);
    // As in the canonical helpers: a ref-returning constructor hands back the
    // (possibly relocated) receiver, which is what must be thrown.
    Value *Thrown =
        CtorTy->getReturnType()->isVoidTy() ? (Value *)Obj : Initialized;
    IRB.CreateCall(ThrowFunc, {Thrown});
    IRB.CreateUnreachable();
    return &Func;
  }

  /// `rt$Create...Exception_msg` builds the exception object and returns it so
  /// that the caller can throw it. The pair is a cold tail of the same kind as
  /// the NewObject/ctor one, but the allocation lives inside the factory, so
  /// the helper only has to call the factory and throw its result.
  bool tryExtractFactoryTail(CallInst *ThrowCI, CallInst *FactoryCall) {
    // The object must feed the throw and nothing else, otherwise erasing the
    // call would drop the value another instruction still needs.
    if (FactoryCall->getNumUses() != 1 || !hasOrdinaryCallABI(FactoryCall))
      return false;
    // The helper moves the factory call next to the throw, so the tail has to
    // be one self contained cold block.
    if (FactoryCall->getParent() != ThrowCI->getParent() ||
        getNextNonDebugInstruction(FactoryCall) != ThrowCI)
      return false;
    if (ThrowCI->getArgOperand(0) != FactoryCall)
      return false;
    SmallVector<Value *, 4> HelperArgs;
    SmallVector<StructType *, 4> FactoryLayouts;
    for (unsigned I = 0, E = FactoryCall->arg_size(); I < E; ++I) {
      Value *Transferable =
          getTransferableArgument(FactoryCall->getArgOperand(I));
      if (!Transferable)
        return false;
      StructType *Layout = nullptr;
      if (!collectParamLayout(FactoryCall, I, Layout))
        return false;
      HelperArgs.push_back(Transferable);
      FactoryLayouts.push_back(Layout);
    }
    HelperArgs.push_back(FactoryCall->getCalledOperand());

    Function *Helper = getOrInsertFactoryTailFunc(
        FactoryCall->getFunctionType(), FactoryLayouts,
        *ThrowCI->getFunction());

    IRBuilder<> IRB(ThrowCI);
    auto *HelperCall = IRB.CreateCall(Helper, HelperArgs);
    for (unsigned I = 0, E = FactoryLayouts.size(); I < E; ++I)
      if (FactoryLayouts[I])
        setCJCallParamLayout(*HelperCall, I, FactoryLayouts[I]);
    HelperCall->setDebugLoc(ThrowCI->getDebugLoc());
    HelperCall->setDoesNotReturn();

    ThrowCI->eraseFromParent();
    FactoryCall->eraseFromParent();
    return true;
  }

  /// A runtime factory marked with "cj.exception.factory" allocates and
  /// initialises an exception in one call and hands the object back to the
  /// caller. Anything thrown straight after such a call is the cold tail of
  /// the caller.
  static bool isExceptionFactoryCall(const CallInst *CI) {
    const Function *Callee = CI->getCalledFunction();
    return Callee != nullptr && Callee->hasFnAttribute(ExceptionFactoryAttr);
  }

  bool tryExtractExceptionTail(CallInst *ThrowCI) {
    // Match the canonical cold throw tail:
    //   %obj = call @CJ_MCC_NewObject(...)
    //   call @exception_ctor(%obj, [msg,] %ti)
    //   call @CJ_MCC_ThrowException(%obj)
    //   unreachable
    //
    // Replacing the tail with a helper call keeps the hot path small and lets
    // the backend see one shared cold sequence instead of N duplicated blocks.
    auto *RefTy = PointerType::get(Type::getInt8Ty(C), 1);
    auto *ThrowTy = FunctionType::get(Type::getVoidTy(C), {RefTy}, false);
    if (!hasOrdinaryCallABI(ThrowCI) ||
        ThrowCI->getFunctionType() != ThrowTy)
      return false;
    // The factory shape has no NewObject/ctor pair to share, the throw of the
    // object it returns is the whole tail.
    if (auto *FactoryCall = dyn_cast<CallInst>(ThrowCI->getArgOperand(0)))
      if (isExceptionFactoryCall(FactoryCall))
        return tryExtractFactoryTail(ThrowCI, FactoryCall);

    // Resolve the constructor first: a managed class constructor returns the
    // possibly updated receiver. Legacy void tails throw the allocation itself.
    // Both forms must remain adjacent and entirely owned by this tail.
    auto *CtorCall = dyn_cast_or_null<CallInst>(
        getPrevNonDebugInstruction(ThrowCI));
    if (!CtorCall || !hasOrdinaryCallABI(CtorCall) ||
        CtorCall->arg_empty())
      return false;
    bool ReturnsRef = CtorCall->getType() == RefTy;
    if (!ReturnsRef && !CtorCall->getType()->isVoidTy())
      return false;
    auto *NewObjCall = dyn_cast<CallInst>(CtorCall->getArgOperand(0));
    if (!NewObjCall || !NewObjCall->getCalledFunction() ||
        NewObjCall->getCalledFunction()->getName() != "CJ_MCC_NewObject" ||
        NewObjCall->getFunctionType() !=
            FunctionType::get(RefTy,
                              {PointerType::get(Type::getInt8Ty(C), 0), Type::getInt32Ty(C)},
                              false) ||
        !hasOrdinaryCallABI(NewObjCall))
      return false;
    if (ReturnsRef) {
      if (ThrowCI->getArgOperand(0) != CtorCall || !CtorCall->hasOneUse() ||
          !NewObjCall->hasOneUse())
        return false;
    } else if (ThrowCI->getArgOperand(0)->stripPointerCasts() != NewObjCall ||
               NewObjCall->getNumUses() != 2) {
      return false;
    }

    // Allocation and construction can read memory, throw or synchronize. Moving
    // either past another instruction is not justified by being in one block.
    // Only outline an adjacent sequence; debug records have no runtime effect.
    if (NewObjCall->getParent() != CtorCall->getParent() ||
        CtorCall->getParent() != ThrowCI->getParent() ||
        getNextNonDebugInstruction(NewObjCall) != CtorCall ||
        getNextNonDebugInstruction(CtorCall) != ThrowCI)
      return false;

    if (CtorCall->getFunctionType()->getParamType(0) != RefTy)
      return false;
    unsigned Arity = CtorCall->arg_size();
    bool AllocationNoAlias =
        NewObjCall->getAttributes().hasRetAttr(Attribute::NoAlias);
    SmallVector<Value *, 5> HelperArgs;
    HelperArgs.push_back(NewObjCall->getArgOperand(0));
    HelperArgs.push_back(NewObjCall->getArgOperand(1));
    HelperArgs.push_back(CtorCall->getCalledOperand());
    Function *Helper = nullptr;

    // Canonical `(ref, [String*,] TypeInfo*)` constructors keep their helpers.
    Value *TypeInfo = nullptr;
    Value *Msg = nullptr;
    if (Arity == 2 || Arity == 3) {
      TypeInfo = CtorCall->getArgOperand(Arity - 1);
      Msg = Arity == 3 ? CtorCall->getArgOperand(1) : nullptr;
      StructType *LastLayout = nullptr;
      if (!collectParamLayout(CtorCall, Arity - 1, LastLayout) || LastLayout ||
          !isTypeInfoPointer(TypeInfo) || (Msg && !isStringPointer(Msg)))
        TypeInfo = Msg = nullptr;
    }
    if (TypeInfo) {
      HelperArgs.push_back(TypeInfo);
      if (Msg)
        HelperArgs.push_back(Msg);
    } else if (Arity == 1 ||
               (Arity == 2 && isStringPointer(CtorCall->getArgOperand(1)))) {
      // `(ref)` and `(ref, String*)` constructors, e.g. `Exception()` or
      // `IndexOutOfBoundsException(msg)`: forward the constructor's own
      // trailing arguments unchanged.
      for (unsigned I = 1; I < Arity; ++I)
        HelperArgs.push_back(CtorCall->getArgOperand(I));
    } else {
      return false;
    }
    if (!llvm::all_of(HelperArgs, [this](Value *Arg) {
          return getTransferableArgument(Arg) != nullptr;
        }))
      return false;

    if (TypeInfo) {
      StructType *MsgLayout = nullptr;
      if (Msg && !collectParamLayout(CtorCall, 1, MsgLayout))
        return false;
      // Refuse if an unexpected layout sits on receiver or TypeInfo.
      StructType *UnusedLayout = nullptr;
      if (!collectParamLayout(CtorCall, 0, UnusedLayout) || UnusedLayout ||
          !collectParamLayout(CtorCall, Arity - 1, UnusedLayout) ||
          UnusedLayout)
        return false;
      Helper = getOrInsertExceptionTailFunc(
          Msg ? ExceptionTailHelperKind::CtorString
              : ExceptionTailHelperKind::Ctor0,
          cast<PointerType>(TypeInfo->getType()),
          Msg ? Msg->getType() : nullptr, CtorCall->getType(),
          AllocationNoAlias, MsgLayout, *ThrowCI->getFunction());
      IRBuilder<> IRB(ThrowCI);
      auto *HelperCall = IRB.CreateCall(Helper, HelperArgs);
      if (Msg && MsgLayout)
        setCJCallParamLayout(*HelperCall, 4, MsgLayout);
      HelperCall->setDebugLoc(ThrowCI->getDebugLoc());
      HelperCall->setDoesNotReturn();
    } else {
      StructType *RecvLayout = nullptr;
      if (!collectParamLayout(CtorCall, 0, RecvLayout) || RecvLayout)
        return false;
      SmallVector<StructType *, 3> TrailingLayouts;
      for (unsigned I = 1; I < Arity; ++I) {
        StructType *Layout = nullptr;
        if (!collectParamLayout(CtorCall, I, Layout))
          return false;
        TrailingLayouts.push_back(Layout);
      }
      Helper = getOrInsertCtorArgsTailFunc(CtorCall->getFunctionType(),
                                           AllocationNoAlias, TrailingLayouts,
                                           *ThrowCI->getFunction());
      IRBuilder<> IRB(ThrowCI);
      auto *HelperCall = IRB.CreateCall(Helper, HelperArgs);
      for (unsigned I = 0, E = TrailingLayouts.size(); I < E; ++I)
        if (TrailingLayouts[I])
          setCJCallParamLayout(*HelperCall, I + 3, TrailingLayouts[I]);
      HelperCall->setDebugLoc(ThrowCI->getDebugLoc());
      HelperCall->setDoesNotReturn();
    }

    Instruction *ThrownArgInst =
        dyn_cast<Instruction>(ThrowCI->getArgOperand(0));
    // Track the roots weakly: the same instruction can feed several arguments,
    // and deleting one root may recursively delete another. Raw pointers would
    // dangle in both cases. The roots are only candidates, so the cleanup below
    // must use the permissive variant that skips still-live entries.
    SmallVector<WeakTrackingVH, 4> DeadInstRoots;
    for (Value *Arg : NewObjCall->args()) {
      if (auto *Inst = dyn_cast<Instruction>(Arg))
        DeadInstRoots.push_back(Inst);
    }
    if (ThrownArgInst == CtorCall)
      ThrownArgInst = nullptr;
    ThrowCI->eraseFromParent();
    CtorCall->eraseFromParent();
    // Delete a now-dead throw-side cast chain before checking whether the
    // allocation itself can be dropped as well. This must stay ahead of the
    // use_empty() test below, otherwise the cast keeps NewObjCall alive.
    if (ThrownArgInst != nullptr && ThrownArgInst != NewObjCall)
      RecursivelyDeleteTriviallyDeadInstructions(ThrownArgInst);
    if (NewObjCall->use_empty())
      NewObjCall->eraseFromParent();
    RecursivelyDeleteTriviallyDeadInstructionsPermissive(DeadInstRoots);
    return true;
  }

  Module &M;
  LLVMContext &C;
  StringMap<SmallVector<HelperEntry, 2>> Helpers;
};
} // namespace

PreservedAnalyses CJExceptionTailOutline::run(Module &M,
                                              ModuleAnalysisManager &AM) const {
  if (!EnableCJExceptionTailExtract)
    return PreservedAnalyses::all();

  CJExceptionTailOutliner Outliner(M);
  bool Changed = false;
  for (Function &F : M) {
    // These runtime paths must throw without adding a frame after a failed
    // stack check. Keep the legacy overflow entry safe in linked bitcode.
    if (F.getName() == "rt$ThrowImplicitException" ||
        F.getName() == "rt$ThrowStackOverflowError")
      continue;
    Changed |= Outliner.extractExceptionTails(F);
  }

  if (!Changed)
    return PreservedAnalyses::all();

  PreservedAnalyses PA;
  PA.preserve<TargetLibraryAnalysis>();
  return PA;
}
