//===- CJWasmLowerAddrSpace.cpp - Lower managed pointers for Wasm ---------===//
//
// Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
// See https://llvm.org/LICENSE.txt for license information.
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
//
//===----------------------------------------------------------------------===//
//
// Cangjie marks managed pointers with addrspace(1). The WebAssembly backend
// reserves that number for Wasm globals and locals (WASM_ADDRESS_SPACE_VAR):
// it rejects any other addrspace(1) memory access and cannot select or emit an
// addrspacecast between 0 and 1. Managed pointers are ordinary linear memory
// addresses there, with the size, alignment and ABI of `ptr`.
//
// CJWasmRoots is the last user of the distinction, so this pass rewrites
// `ptr addrspace(1)` to `ptr` in every type, constant, signature and
// instruction, and drops the casts that become no-ops.
//
// Real Wasm variables keep their address space: globals and allocas that are
// themselves in addrspace(1), addresses computed from them, and llvm.wasm.*
// intrinsics. externref (10) and funcref (20) are never touched.
//
// The llvm.cj.* barriers that the code generator lowers have managed pointers
// in their fixed signature. Their calls keep it, see adaptFixedCall.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJWasmRoots.h"
#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/MapVector.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/StringSet.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DebugInfoMetadata.h"
#include "llvm/IR/DebugProgramInstruction.h"
#include "llvm/IR/GetElementPtrTypeIterator.h"
#include "llvm/IR/GlobalAlias.h"
#include "llvm/IR/GlobalIFunc.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InlineAsm.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Operator.h"
#include "llvm/Support/ErrorHandling.h"
#include "llvm/TargetParser/Triple.h"

using namespace llvm;

namespace {
constexpr unsigned ManagedAS = 1;

bool isWasmIntrinsic(const Value *V) {
  auto *F = dyn_cast_or_null<Function>(V);
  return F && F->getName().starts_with("llvm.wasm.");
}

// Pointer-returning GC read/atomic barriers lowered directly to their runtime
// calls with plain (addrspace 0) pointer signatures on Wasm. Keeping these in
// addrspace(1) with ptrtoint/inttoptr bridges causes CodeGenPrepare at -O2 to
// sink cross-block GEPs through the integer cast and materialize an
// addrspacecast[1 -> 0], which the WebAssembly backend cannot select.
StringRef getLoweredReadBarrierName(Intrinsic::ID ID) {
  switch (ID) {
  case Intrinsic::cj_gcread_ref:
    return "CJ_MCC_ReadRefField";
  case Intrinsic::cj_gcread_weakref:
    return "CJ_MCC_ReadWeakRef";
  case Intrinsic::cj_gcread_static_ref:
    return "CJ_MCC_ReadStaticRef";
  case Intrinsic::cj_atomic_load:
    return "CJ_MCC_AtomicReadReference";
  case Intrinsic::cj_atomic_swap:
    return "CJ_MCC_AtomicSwapReference";
  default:
    return "";
  }
}

// The runtime functions that CJBarrierLowering calls in place of a barrier
// intrinsic. It reuses an existing declaration and requires the managed
// signature of the intrinsic. Keep in sync with CJBarrierLowering.cpp.
bool isBarrierRuntimeFunc(StringRef Name) {
  static const StringSet<> Names = {
      "CJ_MCC_WriteRefField",
      "CJ_MCC_WriteRefField_Strong",
      "CJ_MCC_WriteRefField_Weak",
      "CJ_MCC_WriteStructField",
      "CJ_MCC_WriteStaticRef",
      "CJ_MCC_WriteStaticStruct",
      "CJ_MCC_ReadStructField",
      "CJ_MCC_ReadStaticStruct",
      "CJ_MCC_CopyStructField",
      "CJ_MCC_ArrayCopyRef",
      "CJ_MCC_ArrayCopyStruct",
      "CJ_MCC_ArrayCopyGeneric",
      "CJ_MCC_AtomicWriteReference",
      "CJ_MCC_AtomicCompareAndSwapReference",
      "CJ_MCC_AssignGeneric",
      "CJ_MCC_AssignLocalGeneric",
      "CJ_MCC_WriteGeneric",
      "CJ_MCC_ReadGeneric",
      "CJ_MCC_WriteGenericPayload",
      "CJ_MCC_ReadGenericPayload",
      "CJ_MCC_MaybeLocalWriteStruct",
      // Slow paths of the inline barriers.
      "CJ_MCC_LoadBarrierOnOopFieldPreloaded",
      "CJ_MCC_LoadBarrierOnWeakOopFieldPreloaded",
      "CJ_MCC_StoreBarrierOnHeapField",
      "CJ_MCC_StoreBarrierOnHeapFieldNoKeepAlive",
  };
  return Names.contains(Name);
}

class AddrSpaceLowering {
public:
  explicit AddrSpaceLowering(Module &M) : M(M), Ctx(M.getContext()) {}
  void run();

private:
  Module &M;
  LLVMContext &Ctx;
  DenseMap<Type *, Type *> TypeMap;
  DenseMap<Constant *, Constant *> ConstantMap;
  MapVector<GlobalValue *, GlobalValue *> GlobalMap;
  // Intrinsics such as llvm.cj.gcwrite.ref whose signature requires managed
  // pointers, and the runtime functions the code generator turns them into.
  SmallPtrSet<Value *, 8> FixedCallees;
  bool HasWasmVars = false;

  Type *remapType(Type *T);
  FunctionType *remapType(FunctionType *T) {
    return cast<FunctionType>(remapType(static_cast<Type *>(T)));
  }
  AttributeList remapAttributes(AttributeList AL);

  bool isWasmVar(Value *V) const;
  Constant *remapConstant(Constant *C);
  Constant *rebuildConstant(Constant *C);
  Constant *remapConstantAs(Constant *C);
  Metadata *remapMetadata(Metadata *MD);

  void recordCopiedLayout(CallBase &CB);
  void replaceGlobals();
  void replaceFunctions();
  void replaceFunction(Function &F, FunctionType *FTy);
  void remapGlobalOperands();
  void remapDebugRecords(Instruction &I);
  void adaptFixedCall(CallBase &CB);
  bool remapInstruction(Instruction &I);
  void remapBody(Function &F);
  void eraseReplaced();
};

Type *AddrSpaceLowering::remapType(Type *T) {
  if (auto It = TypeMap.find(T); It != TypeMap.end())
    return It->second;

  Type *New = T;
  if (auto *PT = dyn_cast<PointerType>(T)) {
    if (PT->getAddressSpace() == ManagedAS)
      New = PointerType::get(Ctx, 0);
  } else if (auto *AT = dyn_cast<ArrayType>(T)) {
    New = ArrayType::get(remapType(AT->getElementType()), AT->getNumElements());
  } else if (auto *VT = dyn_cast<VectorType>(T)) {
    New = VectorType::get(remapType(VT->getElementType()),
                          VT->getElementCount());
  } else if (auto *FT = dyn_cast<FunctionType>(T)) {
    SmallVector<Type *, 8> Params;
    for (Type *P : FT->params())
      Params.push_back(remapType(P));
    New = FunctionType::get(remapType(FT->getReturnType()), Params,
                            FT->isVarArg());
  } else if (auto *ST = dyn_cast<StructType>(T); ST && !ST->isOpaque()) {
    SmallVector<Type *, 8> Fields;
    for (Type *E : ST->elements())
      Fields.push_back(remapType(E));
    // Identified structs are not uniqued, so only build one when needed. With
    // opaque pointers a struct cannot contain itself.
    if (ArrayRef<Type *>(Fields) != ST->elements()) {
      if (ST->isLiteral())
        New = StructType::get(Ctx, Fields, ST->isPacked());
      else
        New = StructType::create(Ctx, Fields, ST->getName(), ST->isPacked());
    }
  }
  TypeMap[T] = New;
  return New;
}

AttributeList AddrSpaceLowering::remapAttributes(AttributeList AL) {
  for (unsigned Index : AL.indexes()) {
    for (unsigned K = Attribute::FirstTypeAttr; K <= Attribute::LastTypeAttr;
         ++K) {
      auto Kind = static_cast<Attribute::AttrKind>(K);
      Attribute A = AL.getAttributeAtIndex(Index, Kind);
      Type *T = A.isValid() ? A.getValueAsType() : nullptr;
      if (T && remapType(T) != T)
        AL = AL.replaceAttributeTypeAtIndex(Ctx, Index, Kind, remapType(T));
    }
  }
  return AL;
}

// Whether V addresses a Wasm global or local, which stays in addrspace(1).
bool AddrSpaceLowering::isWasmVar(Value *V) const {
  if (!HasWasmVars)
    return false;
  SmallPtrSet<Value *, 8> Seen;
  while (auto *GEP = dyn_cast<GEPOperator>(V)) {
    if (!Seen.insert(V).second)
      return false;
    V = GEP->getPointerOperand();
  }
  return (isa<GlobalValue>(V) || isa<AllocaInst>(V)) &&
         V->getType()->getPointerAddressSpace() == ManagedAS;
}

// The result has the remapped type of C, except that the address of a Wasm
// variable stays in addrspace(1).
Constant *AddrSpaceLowering::remapConstant(Constant *C) {
  if (auto *GV = dyn_cast<GlobalValue>(C)) {
    auto It = GlobalMap.find(GV);
    return It == GlobalMap.end() ? GV : It->second;
  }
  if (isa<ConstantData>(C)) {
    Type *T = remapType(C->getType());
    if (T == C->getType())
      return C;
    if (isa<PoisonValue>(C))
      return PoisonValue::get(T);
    if (isa<UndefValue>(C))
      return UndefValue::get(T);
    assert(C->isNullValue() && "unexpected managed constant");
    return Constant::getNullValue(T);
  }
  // Block addresses are keyed by their block, which moves with its function.
  if (isa<BlockAddress>(C))
    return C;
  if (auto It = ConstantMap.find(C); It != ConstantMap.end())
    return It->second;
  Constant *New = rebuildConstant(C);
  ConstantMap[C] = New;
  return New;
}

// Remap a constant whose user requires the remapped type.
Constant *AddrSpaceLowering::remapConstantAs(Constant *C) {
  Constant *New = remapConstant(C);
  Type *T = remapType(C->getType());
  return New->getType() == T ? New : ConstantExpr::getAddrSpaceCast(New, T);
}

Constant *AddrSpaceLowering::rebuildConstant(Constant *C) {
  if (auto *E = dyn_cast<DSOLocalEquivalent>(C))
    return DSOLocalEquivalent::get(
        cast<GlobalValue>(remapConstant(E->getGlobalValue())));
  if (auto *N = dyn_cast<NoCFIValue>(C))
    return NoCFIValue::get(
        cast<GlobalValue>(remapConstant(N->getGlobalValue())));

  Type *T = remapType(C->getType());
  auto *CE = dyn_cast<ConstantExpr>(C);
  // These expressions accept a pointer in any address space.
  const bool AnyAS =
      CE && (CE->getOpcode() == Instruction::GetElementPtr || CE->isCast());
  bool Changed = T != C->getType();
  SmallVector<Constant *, 8> Ops;
  for (Use &U : C->operands()) {
    auto *Op = cast<Constant>(U.get());
    Ops.push_back(AnyAS ? remapConstant(Op) : remapConstantAs(Op));
    Changed |= Ops.back() != Op;
  }

  if (auto *GEP = dyn_cast<GEPOperator>(C)) {
    Type *Source = remapType(GEP->getSourceElementType());
    if (!Changed && Source == GEP->getSourceElementType())
      return C;
    return ConstantExpr::getGetElementPtr(
        Source, Ops[0], ArrayRef<Constant *>(Ops).drop_front(),
        GEP->getNoWrapFlags(), GEP->getInRange());
  }
  if (!Changed)
    return C;
  if (CE) {
    // ConstantExpr::getAddrSpaceCast asserts on equal address spaces.
    if ((CE->getOpcode() == Instruction::AddrSpaceCast ||
         CE->getOpcode() == Instruction::BitCast) &&
        Ops[0]->getType() == T)
      return Ops[0];
    return CE->getWithOperands(Ops, T);
  }
  if (isa<ConstantArray>(C))
    return ConstantArray::get(cast<ArrayType>(T), Ops);
  if (isa<ConstantStruct>(C))
    return ConstantStruct::get(cast<StructType>(T), Ops);
  if (isa<ConstantVector>(C))
    return ConstantVector::get(Ops);
  if (isa<ConstantPtrAuth>(C))
    return ConstantPtrAuth::get(Ops[0], cast<ConstantInt>(Ops[1]),
                                cast<ConstantInt>(Ops[2]), Ops[3], Ops[4]);
  llvm_unreachable("unhandled constant kind");
}

// Remap constants that debug locations and metadata arguments refer to. Local
// values are tracked by identity and need nothing here.
Metadata *AddrSpaceLowering::remapMetadata(Metadata *MD) {
  if (auto *C = dyn_cast_or_null<ConstantAsMetadata>(MD))
    return ConstantAsMetadata::get(remapConstant(C->getValue()));
  if (auto *List = dyn_cast_or_null<DIArgList>(MD)) {
    SmallVector<ValueAsMetadata *, 4> Args;
    for (ValueAsMetadata *A : List->getArgs())
      Args.push_back(cast<ValueAsMetadata>(remapMetadata(A)));
    return DIArgList::get(Ctx, Args);
  }
  return MD;
}

// The code generator builds the reference bitmap of a struct barrier from its
// AggType or, without one, from the type of the copied alloca or global. The
// latter is about to lose its managed fields, so make it explicit.
void AddrSpaceLowering::recordCopiedLayout(CallBase &CB) {
  switch (CB.getIntrinsicID()) {
  case Intrinsic::cj_gcwrite_struct:
  case Intrinsic::cj_gcread_struct:
  case Intrinsic::cj_gcwrite_static_struct:
  case Intrinsic::cj_gcread_static_struct:
  case Intrinsic::cj_maybe_local_write_struct:
    break;
  default:
    return;
  }
  if (CB.getMetadata(LLVMContext::MD_cj_agg))
    return;
  auto *Size = dyn_cast<ConstantInt>(CB.getArgOperand(CB.arg_size() - 1));
  if (!Size)
    return;
  StructType *Layout = nullptr;
  for (Value *Arg : CB.args()) {
    if (!Arg->getType()->isPointerTy() ||
        Arg->getType()->getPointerAddressSpace() == ManagedAS)
      continue;
    Value *Base = Arg->stripPointerCasts();
    Type *T = nullptr;
    if (auto *AI = dyn_cast<AllocaInst>(Base))
      T = AI->isArrayAllocation() ? nullptr : AI->getAllocatedType();
    else if (auto *GV = dyn_cast<GlobalVariable>(Base))
      T = GV->getValueType();
    auto *ST = dyn_cast_or_null<StructType>(T);
    if (!ST || !ST->hasName() || !ST->isSized() || (Layout && Layout != ST) ||
        Size->getValue() !=
            M.getDataLayout().getTypeAllocSize(ST).getKnownMinValue())
      return;
    Layout = ST;
  }
  if (Layout)
    CB.setMetadata(LLVMContext::MD_cj_agg, createCJLayoutMetadata(Layout));
}

void AddrSpaceLowering::replaceGlobals() {
  SmallVector<GlobalVariable *, 16> Vars;
  for (GlobalVariable &GV : M.globals())
    if (GV.getAddressSpace() == 0 &&
        remapType(GV.getValueType()) != GV.getValueType())
      Vars.push_back(&GV);
  for (GlobalVariable *Old : Vars) {
    auto *New = new GlobalVariable(
        M, remapType(Old->getValueType()), Old->isConstant(), Old->getLinkage(),
        nullptr, "", Old, Old->getThreadLocalMode(), Old->getAddressSpace(),
        Old->isExternallyInitialized());
    New->copyAttributesFrom(Old);
    New->setComdat(Old->getComdat());
    New->copyMetadata(Old, 0);
    New->takeName(Old);
    GlobalMap[Old] = New;
  }

  SmallVector<GlobalAlias *, 4> Aliases;
  for (GlobalAlias &GA : M.aliases())
    if (GA.getAddressSpace() == 0 &&
        remapType(GA.getValueType()) != GA.getValueType())
      Aliases.push_back(&GA);
  for (GlobalAlias *Old : Aliases) {
    auto *New =
        GlobalAlias::create(remapType(Old->getValueType()),
                            Old->getAddressSpace(), Old->getLinkage(), "", &M);
    New->copyAttributesFrom(Old);
    New->takeName(Old);
    GlobalMap[Old] = New;
  }

  SmallVector<GlobalIFunc *, 4> IFuncs;
  for (GlobalIFunc &GI : M.ifuncs())
    if (GI.getAddressSpace() == 0 &&
        remapType(GI.getValueType()) != GI.getValueType())
      IFuncs.push_back(&GI);
  for (GlobalIFunc *Old : IFuncs) {
    auto *New = GlobalIFunc::create(remapType(Old->getValueType()),
                                    Old->getAddressSpace(), Old->getLinkage(),
                                    "", nullptr, &M);
    New->copyAttributesFrom(Old);
    New->copyMetadata(Old, 0);
    New->takeName(Old);
    GlobalMap[Old] = New;
  }
}

void AddrSpaceLowering::replaceFunctions() {
  SmallVector<Function *, 64> NonIntrinsics;
  SmallVector<Function *, 32> Intrinsics;
  for (Function &F : M) {
    if (isWasmIntrinsic(&F))
      continue;
    if (F.getIntrinsicID())
      Intrinsics.push_back(&F);
    else
      NonIntrinsics.push_back(&F);
  }
  // Remap non-intrinsic declarations first so existing CJ_MCC_Read* runtime
  // declarations are already lowered to addrspace(0) when read barrier
  // intrinsics resolve to them below.
  for (Function *F : NonIntrinsics) {
    FunctionType *FTy = remapType(F->getFunctionType());
    if (FTy == F->getFunctionType()) {
      F->setAttributes(remapAttributes(F->getAttributes()));
      continue;
    }
    if (F->isDeclaration() && isBarrierRuntimeFunc(F->getName())) {
      FixedCallees.insert(F);
      continue;
    }
    replaceFunction(*F, FTy);
  }
  for (Function *F : Intrinsics) {
    Intrinsic::ID ID = F->getIntrinsicID();
    FunctionType *FTy = remapType(F->getFunctionType());
    if (StringRef RTName = getLoweredReadBarrierName(ID); !RTName.empty()) {
      if (F->use_empty())
        continue;
      Function *RT =
          cast<Function>(M.getOrInsertFunction(RTName, FTy).getCallee());
      GlobalMap[F] = RT;
      continue;
    }
    if (FTy == F->getFunctionType())
      continue;
    SmallVector<Type *, 4> OverloadTys;
    if (!Intrinsic::isSignatureValid(ID, FTy, OverloadTys)) {
      FixedCallees.insert(F);
      continue;
    }
    Function *New = Intrinsic::getOrInsertDeclaration(
        &M, ID, FTy->getReturnType(), FTy->params());
    New->setCallingConv(F->getCallingConv());
    GlobalMap[F] = New;
  }
}

void AddrSpaceLowering::replaceFunction(Function &Old, FunctionType *FTy) {
  Function *New =
      Function::Create(FTy, Old.getLinkage(), Old.getAddressSpace());
  M.getFunctionList().insert(Old.getIterator(), New);
  New->copyAttributesFrom(&Old);
  New->setComdat(Old.getComdat());
  New->setAttributes(remapAttributes(Old.getAttributes()));
  // Argument debug locations survive only if both functions already have the
  // same subprogram when the arguments are replaced.
  New->copyMetadata(&Old, 0);
  New->takeName(&Old);
  New->splice(New->begin(), &Old);
  for (auto [OldArg, NewArg] : zip_equal(Old.args(), New->args())) {
    NewArg.takeName(&OldArg);
    // Agree on the type first: RAUW then also updates value handles and
    // metadata.
    OldArg.mutateType(NewArg.getType());
    OldArg.replaceAllUsesWith(&NewArg);
  }
  GlobalMap[&Old] = New;
}

void AddrSpaceLowering::remapGlobalOperands() {
  for (GlobalVariable &GV : M.globals()) {
    if (GlobalMap.count(&GV) || !GV.hasInitializer())
      continue;
    // A Wasm variable keeps its value type, so its initializer must too.
    if (remapType(GV.getValueType()) == GV.getValueType())
      GV.setInitializer(remapConstantAs(GV.getInitializer()));
  }
  for (GlobalAlias &GA : M.aliases())
    if (!GlobalMap.count(&GA) && GA.getAliasee() && GA.getAddressSpace() == 0)
      GA.setAliasee(remapConstantAs(GA.getAliasee()));
  for (GlobalIFunc &GI : M.ifuncs())
    if (!GlobalMap.count(&GI) && GI.getResolver() && GI.getAddressSpace() == 0)
      GI.setResolver(remapConstantAs(GI.getResolver()));
  for (auto &[Old, New] : GlobalMap) {
    if (auto *GV = dyn_cast<GlobalVariable>(Old)) {
      if (GV->hasInitializer())
        cast<GlobalVariable>(New)->setInitializer(
            remapConstantAs(GV->getInitializer()));
    } else if (auto *GA = dyn_cast<GlobalAlias>(Old)) {
      cast<GlobalAlias>(New)->setAliasee(remapConstantAs(GA->getAliasee()));
    } else if (auto *GI = dyn_cast<GlobalIFunc>(Old)) {
      cast<GlobalIFunc>(New)->setResolver(remapConstantAs(GI->getResolver()));
    }
  }
  for (Function &F : M) {
    if (GlobalMap.count(&F))
      continue;
    if (F.hasPersonalityFn())
      F.setPersonalityFn(remapConstantAs(F.getPersonalityFn()));
    if (F.hasPrefixData())
      F.setPrefixData(remapConstantAs(F.getPrefixData()));
    if (F.hasPrologueData())
      F.setPrologueData(remapConstantAs(F.getPrologueData()));
  }
}

void AddrSpaceLowering::remapDebugRecords(Instruction &I) {
  for (DbgRecord &DR : I.getDbgRecordRange()) {
    auto *DVR = dyn_cast<DbgVariableRecord>(&DR);
    if (!DVR)
      continue;
    Metadata *Location = DVR->getRawLocation();
    if (Metadata *New = remapMetadata(Location); New != Location)
      DVR->setRawLocation(New);
    if (DVR->isDbgAssign())
      if (auto *C = dyn_cast_or_null<Constant>(DVR->getAddress()))
        if (Constant *New = remapConstant(C); New != C)
          DVR->setAddress(New);
  }
}

// Keep the signature of CB and convert its managed operands and result through
// integers: unlike addrspacecast, that is a no-op the Wasm backend can select.
void AddrSpaceLowering::adaptFixedCall(CallBase &CB) {
  // For a stack source the code generator would cast it to a managed pointer
  // itself. Select the overload that takes one instead.
  Intrinsic::ID ID = CB.getIntrinsicID();
  if (ID == Intrinsic::cj_gcwrite_struct ||
      ID == Intrinsic::cj_maybe_local_write_struct)
    CB.setCalledFunction(Intrinsic::getOrInsertDeclaration(
        &M, ID,
        {PointerType::get(Ctx, ManagedAS), CB.getArgOperand(3)->getType()}));

  const DataLayout &DL = M.getDataLayout();
  auto Convert = [&](IRBuilder<> &B, Value *V, Type *T) {
    return B.CreateIntToPtr(B.CreatePtrToInt(V, DL.getIntPtrType(T)), T);
  };
  IRBuilder<> B(&CB);
  for (Use &U : CB.data_ops()) {
    if (auto *C = dyn_cast<Constant>(U.get()))
      U.set(remapConstantAs(C));
    // Only fixed parameters have a type to preserve, not bundle operands.
    if (!CB.isArgOperand(&U))
      continue;
    unsigned ArgNo = CB.getArgOperandNo(&U);
    if (ArgNo >= CB.getFunctionType()->getNumParams())
      continue;
    Type *T = CB.getFunctionType()->getParamType(ArgNo);
    if (remapType(T) == T)
      continue;
    if (!T->isPointerTy())
      report_fatal_error("cj-wasm-lower-addrspace: unsupported parameter of " +
                         CB.getCalledFunction()->getName());
    U.set(Convert(B, U.get(), T));
  }

  Type *T = CB.getType();
  Type *NewT = remapType(T);
  if (NewT == T || CB.use_empty())
    return;
  auto InsertPt = CB.getInsertionPointAfterDef();
  if (!T->isPointerTy() || !InsertPt)
    report_fatal_error("cj-wasm-lower-addrspace: unsupported result of " +
                       CB.getCalledFunction()->getName());
  B.SetInsertPoint((*InsertPt)->getParent(), *InsertPt);
  auto *Int = cast<Instruction>(B.CreatePtrToInt(&CB, DL.getIntPtrType(T)));
  Value *Result = B.CreateIntToPtr(Int, NewT);
  // The other users expect the lowered type.
  CB.mutateType(NewT);
  CB.replaceUsesWithIf(Result, [&](Use &U) { return U.getUser() != Int; });
  CB.mutateType(T);
}

// Returns true for an addrspacecast that no longer changes the type.
bool AddrSpaceLowering::remapInstruction(Instruction &I) {
  remapDebugRecords(I);

  auto *CB = dyn_cast<CallBase>(&I);
  if (CB && FixedCallees.contains(CB->getCalledOperand())) {
    adaptFixedCall(*CB);
    return false;
  }
  if (auto *II = dyn_cast<IntrinsicInst>(&I);
      II && !getLoweredReadBarrierName(II->getIntrinsicID()).empty()) {
    if (II->isTailCall())
      II->setTailCall(false);
  }
  const bool WasmCall = CB && isWasmIntrinsic(CB->getCalledOperand());
  for (Use &U : I.operands()) {
    if (auto *MV = dyn_cast<MetadataAsValue>(U.get())) {
      Metadata *New = remapMetadata(MV->getMetadata());
      if (New != MV->getMetadata())
        U.set(MetadataAsValue::get(Ctx, New));
      continue;
    }
    auto *C = dyn_cast<Constant>(U.get());
    if (!C)
      continue;
    const bool AnyAS = getLoadStorePointerOperand(&I) == C ||
                       isa<GetElementPtrInst>(I) || isa<CastInst>(I);
    Constant *New = AnyAS || WasmCall ? remapConstant(C) : remapConstantAs(C);
    if (New != C && !(WasmCall && New->getType() != C->getType()))
      U.set(New);
  }
  if (WasmCall)
    return false;

  if (auto *AI = dyn_cast<AllocaInst>(&I)) {
    AI->setAllocatedType(remapType(AI->getAllocatedType()));
  } else if (auto *GEP = dyn_cast<GetElementPtrInst>(&I)) {
    GEP->setSourceElementType(remapType(GEP->getSourceElementType()));
    GEP->setResultElementType(remapType(GEP->getResultElementType()));
    // WebAssemblyFastISel::computeAddress() folds unscaled (stride == 1)
    // variable GEP indices directly into memory operands without verifying
    // that the index register width matches the pointer index width (i32 on
    // wasm32), emitting invalid bytecode (e.g. i32.load8_u with an i64 address
    // operand). Canonicalize non-struct scalar GEP indices to the linear-memory
    // pointer index type per LLVM LangRef GEP semantics.
    unsigned AS = GEP->getPointerAddressSpace();
    if (AS == 0 || AS == ManagedAS) {
      Type *IdxTy = M.getDataLayout().getIndexType(Ctx, 0);
      unsigned IdxBits = IdxTy->getIntegerBitWidth();
      IRBuilder<> B(GEP);
      gep_type_iterator GTI = gep_type_begin(GEP);
      for (Use &IdxUse : GEP->indices()) {
        bool IsStruct = GTI.isStruct();
        ++GTI;
        if (IsStruct)
          continue;
        Value *Idx = IdxUse.get();
        if (auto *ITy = dyn_cast<IntegerType>(Idx->getType());
            ITy && ITy->getBitWidth() != IdxBits) {
          if (auto *CI = dyn_cast<ConstantInt>(Idx)) {
            IdxUse.set(
                ConstantInt::get(IdxTy, CI->getValue().sextOrTrunc(IdxBits)));
          } else {
            IdxUse.set(B.CreateIntCast(Idx, IdxTy, /*isSigned=*/true));
          }
        }
      }
    }
  } else if (CB) {
    FunctionType *FTy = remapType(CB->getFunctionType());
    if (FTy != CB->getFunctionType()) {
      if (auto *IA = dyn_cast<InlineAsm>(CB->getCalledOperand()))
        CB->setCalledOperand(InlineAsm::get(
            FTy, IA->getAsmString(), IA->getConstraintString(),
            IA->hasSideEffects(), IA->isAlignStack(), IA->getDialect(),
            IA->canThrow()));
      CB->mutateFunctionType(FTy);
    }
    CB->setAttributes(remapAttributes(CB->getAttributes()));
  }

  if (isWasmVar(&I))
    return false;
  Type *T = remapType(I.getType());
  if (T != I.getType())
    I.mutateType(T);
  auto *ASC = dyn_cast<AddrSpaceCastInst>(&I);
  if (!ASC)
    return false;
  // The operand may be an instruction that has not been visited yet.
  Value *Src = ASC->getPointerOperand();
  return !isWasmVar(Src) && remapType(Src->getType()) == T;
}

void AddrSpaceLowering::remapBody(Function &F) {
  SmallVector<Instruction *, 16> CollapsedCasts;
  for (Instruction &I : make_early_inc_range(instructions(F)))
    if (remapInstruction(I))
      CollapsedCasts.push_back(&I);
  for (Instruction *Cast : CollapsedCasts) {
    Value *Src = Cast->getOperand(0);
    // Unreachable code may contain a cast of itself.
    if (Src == Cast)
      Src = PoisonValue::get(Cast->getType());
    Cast->replaceAllUsesWith(Src);
    Cast->eraseFromParent();
  }
}

void AddrSpaceLowering::eraseReplaced() {
  // What still refers to a replaced global is metadata, dead constants and
  // the operands of the replaced globals themselves. Doing this last keeps the
  // keys of ConstantMap alive while it is in use.
  for (auto &[Old, New] : GlobalMap)
    Old->replaceAllUsesWith(New);
  for (auto &[Old, New] : GlobalMap)
    Old->eraseFromParent();
}

void AddrSpaceLowering::run() {
  auto InWasmAS = [](const auto &V) {
    return V.getType()->getPointerAddressSpace() == ManagedAS;
  };
  HasWasmVars = any_of(M.global_values(), InWasmAS);
  for (Function &F : M)
    for (Instruction &I : instructions(F))
      if (auto *AI = dyn_cast<AllocaInst>(&I))
        HasWasmVars |= InWasmAS(*AI);
      else if (auto *CB = dyn_cast<CallBase>(&I))
        recordCopiedLayout(*CB);

  replaceGlobals();
  replaceFunctions();
  remapGlobalOperands();
  for (Function &F : M)
    if (!GlobalMap.count(&F))
      remapBody(F);
  eraseReplaced();
}
} // namespace

PreservedAnalyses CJWasmLowerAddrSpacePass::run(Module &M,
                                                ModuleAnalysisManager &) {
  if (!Triple(M.getTargetTriple()).isWasm())
    return PreservedAnalyses::all();
  AddrSpaceLowering(M).run();
  return PreservedAnalyses::none();
}
