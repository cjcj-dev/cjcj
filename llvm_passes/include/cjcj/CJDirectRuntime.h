// Late selection of native Cangjie runtime entry points.
#ifndef CJCJ_CJDIRECTRUNTIME_H
#define CJCJ_CJDIRECTRUNTIME_H

#include "llvm/ADT/STLExtras.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Module.h"
#include "llvm/TargetParser/Triple.h"

namespace cjcj {
namespace direct_runtime {
using namespace llvm;

// Signature of the lowered compiler call, result first. p = address (raw
// or managed), l = i64, i = i32, s = unsigned i32 size, b = Bool, v = void.
// The runtime takes addresses and sizes as UInt64. Even the void operations
// return a scalar (ignored), never a Cangjie Unit with a hidden sret.
struct Entry {
  StringLiteral Legacy;
  StringLiteral Native;
  StringLiteral Signature;
  StringLiteral Intrinsic = "";
};

constexpr Entry Queries[] = {
    {"CJ_MCC_GetMTable", "_CN9rt_loader15loaderGetMTableHmm", "ppp"},
    {"CJ_MCC_GetMTableAndOuterTI", "_CN9rt_loader25loaderGetMTableAndOuterTIHmmmm", "ppplp"},
    {"CJ_MCC_GetMethodOuterTI", "_CN9rt_loader22loaderGetMethodOuterTIHmmm", "pppl"},
    {"CJ_MCC_UpdateVMT", "_CN9rt_loader15loaderUpdateVMTHmmm", "vppp"},
    {"CJ_MCC_IsSubType", "_CN9rt_loader15loaderIsSubTypeHmm", "bpp"},
    {"CJ_MCC_IsTupleTypeOf", "_CN9rt_loader19loaderIsTupleTypeOfHmmm", "bppp"},
    {"CJ_MCC_GetOrCreateTypeInfo", "_CN9rt_loader25loaderGetOrCreateTypeInfoHmjm", "ppip"},
    {"CJ_MCC_GetCurrentCJThreadObject", "_CN8rt_sched36schedLiveMccGetCurrentCJThreadObjectHv", "p"},
};

// These have no inline fast path, strength selection or GCTib expansion in
// CJBarrierLowering. The opt plugin can also select them for external llc.
// Payload sizes are still i32 here and are widened by llc on the legacy path.
constexpr Entry Generics[] = {
    {"CJ_MCC_ReadGeneric", "_CN12rt_zgc_cycle15zMccReadGenericHmmmm", "vppps", "llvm.cj.gcread.generic"},
    {"CJ_MCC_WriteGeneric", "_CN12rt_zgc_cycle16zMccWriteGenericHmmmm", "vppps", "llvm.cj.gcwrite.generic"},
    {"CJ_MCC_AssignGeneric", "_CN12rt_zgc_cycle17zMccAssignGenericHmmm", "vppp", "llvm.cj.assign.generic"},
    {"CJ_MCC_AssignLocalGeneric", "_CN12rt_zgc_cycle22zMccAssignLocalGenericHmmm", "vppp", "llvm.cj.assign.local.generic"},
    {"CJ_MCC_ReadGenericPayload", "_CN12rt_zgc_cycle22zMccReadGenericPayloadHmmm", "vppl", "llvm.cj.gcread.generic.payload"},
    {"CJ_MCC_WriteGenericPayload", "_CN12rt_zgc_cycle23zMccWriteGenericPayloadHmmm", "vppl", "llvm.cj.gcwrite.generic.payload"},
};

constexpr Entry Barriers[] = {
    {"CJ_MCC_ReadRefField", "_CN12rt_zgc_cycle16zMccReadRefFieldHmm", "ppp"},
    {"CJ_MCC_ReadWeakRef", "_CN12rt_zgc_cycle15zMccReadWeakRefHmm", "ppp"},
    {"CJ_MCC_ReadStaticRef", "_CN12rt_zgc_cycle17zMccReadStaticRefHm", "pp"},
    {"CJ_MCC_WriteRefField", "_CN12rt_zgc_cycle17zMccWriteRefFieldHmmm", "vppp"},
    {"CJ_MCC_WriteRefField_Strong", "_CN12rt_zgc_cycle23zMccWriteRefFieldStrongHmmm", "vppp"},
    {"CJ_MCC_WriteRefField_Weak", "_CN12rt_zgc_cycle21zMccWriteRefFieldWeakHmmm", "vppp"},
    {"CJ_MCC_WriteStaticRef", "_CN12rt_zgc_cycle18zMccWriteStaticRefHmm", "vpp"},
    {"CJ_MCC_LoadBarrierOnOopFieldPreloaded", "_CN12rt_zgc_cycle34zMccLoadBarrierOnOopFieldPreloadedHmm", "ppp"},
    {"CJ_MCC_LoadBarrierOnWeakOopFieldPreloaded", "_CN12rt_zgc_cycle38zMccLoadBarrierOnWeakOopFieldPreloadedHmm", "ppp"},
    {"CJ_MCC_StoreBarrierOnHeapField", "_CN12rt_zgc_cycle27zMccStoreBarrierOnHeapFieldHm", "vp"},
    {"CJ_MCC_StoreBarrierOnHeapFieldNoKeepAlive", "_CN12rt_zgc_cycle38zMccStoreBarrierOnHeapFieldNoKeepAliveHm", "vp"},
    {"CJ_MCC_ReadStructField", "_CN12rt_zgc_cycle19zMccReadStructFieldHmmmmm", "vppplp"},
    {"CJ_MCC_WriteStructField", "_CN12rt_zgc_cycle20zMccWriteStructFieldHmmmmmm", "vpplplp"},
    {"CJ_MCC_ReadStaticStruct", "_CN12rt_zgc_cycle20zMccReadStaticStructHmmmmm", "vplplp"},
    {"CJ_MCC_WriteStaticStruct", "_CN12rt_zgc_cycle21zMccWriteStaticStructHmmmmm", "vplplp"},
    {"CJ_MCC_ArrayCopyRef", "_CN12rt_zgc_cycle16zMccArrayCopyRefHmmmmmm", "vpplppl"},
    {"CJ_MCC_ArrayCopyStruct", "_CN12rt_zgc_cycle19zMccArrayCopyStructHmmmmmm", "vpplppl"},
    {"CJ_MCC_ArrayCopyGeneric", "_CN12rt_zgc_cycle20zMccArrayCopyGenericHmmmmmm", "vpplppl"},
    {"CJ_MCC_AtomicReadReference", "_CN12rt_zgc_cycle23zMccAtomicReadReferenceHmmi", "pppi"},
    {"CJ_MCC_AtomicWriteReference", "_CN12rt_zgc_cycle24zMccAtomicWriteReferenceHmmmi", "vpppi"},
    {"CJ_MCC_AtomicSwapReference", "_CN12rt_zgc_cycle23zMccAtomicSwapReferenceHmmmi", "ppppi"},
    {"CJ_MCC_AtomicCompareAndSwapReference", "_CN12rt_zgc_cycle30zMccAtomicCompareSwapReferenceHmmmmii", "bppppii"},
    {"CJ_MCC_MaybeLocalWriteRef", "_CN12rt_zgc_cycle22zMccMaybeLocalWriteRefHmmm", "vppp"},
    {"CJ_MCC_DemodeWriteRef", "_CN12rt_zgc_cycle18zMccDemodeWriteRefHmmm", "vppp"},
    {"CJ_MCC_MaybeLocalWriteStruct", "_CN12rt_zgc_cycle25zMccMaybeLocalWriteStructHmmmmmm", "vpplplp"},
    {"CJ_MCC_MaybeLocalWriteGeneric", "_CN12rt_zgc_cycle26zMccMaybeLocalWriteGenericHmmmj", "vpppi"},
};

inline bool isNativeEntry(StringRef Name) {
  auto Matches = [Name](const Entry &E) { return E.Native == Name; };
  return any_of(Queries, Matches) || any_of(Generics, Matches) ||
         any_of(Barriers, Matches);
}

inline bool enabled(const Module &M) {
  const Triple &TT = M.getTargetTriple();
  auto *Flag = mdconst::dyn_extract_or_null<ConstantInt>(
      M.getModuleFlag("CJ.CangjieRuntimeABI"));
  return Flag && Flag->isOne() && (TT.isOSBinFormatELF() || TT.isOSBinFormatMachO()) &&
         (TT.getArch() == Triple::x86_64 || TT.isAArch64()) &&
         M.getDataLayout().getPointerSizeInBits(0) == 64 &&
         M.getDataLayout().getPointerSizeInBits(1) == 64;
}

inline bool matches(Type *Ty, char Code) {
  switch (Code) {
  case 'p': return Ty->isPointerTy() && Ty->getPointerAddressSpace() <= 1;
  case 's':
  case 'i': return Ty->isIntegerTy(32);
  case 'l': return Ty->isIntegerTy(64);
  case 'b': return Ty->isIntegerTy(1);
  case 'v': return Ty->isVoidTy();
  default: llvm_unreachable("unknown runtime type");
  }
}

// Only run after CJRewriteStatepoint. A ptrtoint before relocation could
// otherwise keep a stale address across a moving collection. Do not transfer
// pointer attributes or memory effects to integer arguments: the loader can
// publish cache entries and write through the outer TypeInfo out-parameter.
inline bool lower(Module &M, ArrayRef<Entry> Entries, bool FromIntrinsic = false) {
  bool Changed = false;
  LLVMContext &C = M.getContext();
  for (const auto &E : Entries) {
    Function *Old = M.getFunction(FromIntrinsic ? E.Intrinsic : E.Legacy);
    if (!Old || Old->use_empty() || !Old->isDeclaration() || Old->isVarArg() ||
        Old->getCallingConv() != CallingConv::C || Old->hasFnAttribute("cj2c") ||
        Old->arg_size() + 1 != E.Signature.size() ||
        !matches(Old->getReturnType(), E.Signature.front()))
      continue;
    SmallVector<Type *, 6> Params;
    for (Argument &A : Old->args()) {
      char Code = E.Signature[1 + A.getArgNo()];
      if (FromIntrinsic && Code == 'l')
        Code = 's';
      if (!matches(A.getType(), Code))
        break;
      Params.push_back(Code == 'i' ? Type::getInt32Ty(C) : Type::getInt64Ty(C));
    }
    if (Params.size() != Old->arg_size())
      continue;
    Type *Ret = Old->getReturnType();
    auto *FT = FunctionType::get(Ret->isIntegerTy() ? Ret : Type::getInt64Ty(C), Params, false);
    Function *Direct = M.getFunction(E.Native);
    if (M.getNamedValue(E.Native) &&
        (!Direct || Direct->getFunctionType() != FT || !Direct->isDeclaration() ||
         Direct->getCallingConv() != CallingConv::C || !Direct->hasCangjieGC() ||
         !Direct->hasFnAttribute("gc-leaf-function") || Direct->hasFnAttribute("cj2c")))
      continue;
    SmallVector<CallBase *, 8> Calls;
    for (Use &U : Old->uses())
      if (auto *CI = dyn_cast<CallBase>(U.getUser()); CI && CI->isCallee(&U))
        Calls.push_back(CI);
    for (CallBase *CI : Calls) {
      // Compiler-generated type initializers can lack a GC personality.
      if (CI->getFunctionType() != Old->getFunctionType() ||
          (!CI->getFunction()->hasCangjieGC() && !Old->hasFnAttribute("cj-runtime")) ||
          CI->isMustTailCall() || CI->getCallingConv() != CallingConv::C ||
          CI->hasFnAttr("cj2c"))
        continue;
      if (!Direct) {
        Direct = Function::Create(FT, GlobalValue::ExternalLinkage, E.Native, M);
        Direct->setGC("cangjie");
        Direct->addFnAttr("gc-leaf-function");
      }
      IRBuilder<> B(CI);
      SmallVector<Value *, 6> Args;
      for (Value *V : CI->args()) {
        Type *Ty = Params[Args.size()];
        Args.push_back(V->getType()->isPointerTy() ? B.CreatePtrToInt(V, Ty)
                                                  : B.CreateZExtOrBitCast(V, Ty));
      }
      SmallVector<OperandBundleDef, 1> Bundles;
      CI->getOperandBundlesAsDefs(Bundles);
      CallBase *Call;
      if (auto *II = dyn_cast<InvokeInst>(CI)) {
        Call = B.CreateInvoke(Direct, II->getNormalDest(), II->getUnwindDest(),
                              Args, Bundles);
      } else {
        Call = B.CreateCall(Direct, Args, Bundles);
      }
      if (CI->hasFnAttr(Attribute::Cold))
        Call->addFnAttr(Attribute::Cold);
      if (CI->doesNotThrow())
        Call->setDoesNotThrow();
      Value *Replacement = Call;
      if (Ret->isPointerTy()) {
        if (auto *II = dyn_cast<InvokeInst>(Call)) {
          // The result is defined on the normal edge, including for PHI uses.
          BasicBlock *Dest = II->getNormalDest();
          BasicBlock *Edge =
              BasicBlock::Create(C, "direct.result", II->getFunction(), Dest);
          IRBuilder<> ResultBuilder(Edge);
          Replacement = ResultBuilder.CreateIntToPtr(II, Ret);
          ResultBuilder.CreateBr(Dest);
          Dest->replacePhiUsesWith(II->getParent(), Edge);
          II->setNormalDest(Edge);
        } else {
          IRBuilder<> ResultBuilder(Call->getParent(),
                                    std::next(Call->getIterator()));
          Replacement = ResultBuilder.CreateIntToPtr(Call, Ret);
        }
      }
      if (!Ret->isVoidTy())
        CI->replaceAllUsesWith(Replacement);
      CI->eraseFromParent();
      Changed = true;
    }
    if (Old->use_empty())
      Old->eraseFromParent();
  }
  return Changed;
}
} // namespace direct_runtime
} // namespace cjcj

#endif
