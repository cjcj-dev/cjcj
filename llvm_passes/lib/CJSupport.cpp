#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/CJIntrinsics.h"
#include "llvm/Transforms/Scalar/CJFillMetadata.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/Module.h"
#include "llvm/ADT/StringSwitch.h"
#include "llvm/Support/CommandLine.h"
using namespace llvm;

StructType *llvm::getTypeInfoLayout(LLVMContext &C) {
  if (auto *ST = StructType::getTypeByName(C, "TypeInfo"))
    if (!ST->isOpaque()) return ST;
  Type *P = PointerType::get(C, 0);
  Type *I8 = Type::getInt8Ty(C), *I16 = Type::getInt16Ty(C), *I32 = Type::getInt32Ty(C);
  return StructType::get(C, {P,I8,I8,I16,I32,P,I32,I8,I8,I16,P,P,P,P,P,P,P,P});
}
StructType *llvm::getTypeLayoutType(GlobalVariable *GV) {
  return getCJLayoutStructType(GV->getMetadata("RelatedType"));
}
std::string llvm::getPrimitiveTypeName(Type *Ty) {
  if (auto *PT = dyn_cast<PointerType>(Ty)) return PT->getAddressSpace() == 1 ? "array_ref" : "array_cptr";
  if (Ty->isIntegerTy()) switch (Ty->getIntegerBitWidth()) { case 1:return "array_bool"; case 8:return "array_int8"; case 16:return "array_int16"; case 32:return "array_int32"; case 64:return "array_int64"; default:break; }
  if (Ty->is16bitFPTy()) return "array_float16";
  if (Ty->isFloatTy()) return "array_float32";
  if (Ty->isDoubleTy()) return "array_float64";
  if (Ty->isStructTy()) return Ty->getStructName().str();
  return "";
}
bool llvm::isPrimitiveTypeInfo(GlobalVariable *GV) { if (!GV) return false; static constexpr const char *Names[] = {"Unit.ti","Nothing.ti","Bool.ti","Rune.ti","Int8.ti","UInt8.ti","Int16.ti","UInt16.ti","Int32.ti","UInt32.ti","Int64.ti","UInt64.ti","Float16.ti","Float32.ti","Float64.ti","IntNative.ti","UIntNative.ti","CString.ti"}; for (const char *N : Names) if (GV->getName() == N) return true; return false; }
unsigned llvm::getValueTypeSize(GlobalVariable *GV) {
  if (!GV) return 0;
  return StringSwitch<unsigned>(GV->getName())
      .Cases("Unit.ti", "Nothing.ti", 0)
      .Cases("Bool.ti", "Int8.ti", "UInt8.ti", 1)
      .Cases("Int16.ti", "UInt16.ti", 2)
      .Cases("Rune.ti", "Int32.ti", "UInt32.ti", 4)
      .Cases("Int64.ti", "UInt64.ti", "Float64.ti", "IntNative.ti", "UIntNative.ti", "CString.ti", 8)
      .Case("Float16.ti", 2).Case("Float32.ti", 4).Default(0);
}
std::pair<bool, TypeKind> llvm::getKnownTypeKind(GlobalVariable *GV) {
  if (!GV) return {false, TK_MAX};
  TypeKind K = StringSwitch<TypeKind>(GV->getName())
      .Case("std.core:Object.ti", TK_CLASS).Case("std.core:String.ti", TK_STRUCT)
      .Case("std.core:Thread.ti", TK_CLASS).Case("std.core:Any.ti", TK_INTERFACE)
      .Case("std.core:Duration.ti", TK_STRUCT).Case("std.core:Hashable.ti", TK_INTERFACE)
      .Case("std.core:Ordering.ti", TK_ENUM).Case("std.core:Resource.ti", TK_INTERFACE)
      .Case("std.core:ToString.ti", TK_INTERFACE).Case("std.core:Exception.ti", TK_CLASS)
      .Default(TK_MAX);
  return {K != TK_MAX, K};
}
bool llvm::hasRunCangjieOpt(Module &M) { if (auto *V = mdconst::extract_or_null<ConstantInt>(M.getModuleFlag("Cangjie_OPT"))) return V->getZExtValue(); return false; }

bool llvm::isHandledGCPointerType(Type *T) { return isGCPointerType(T) || (T->isStructTy() && containsGCPtrType(T)); }
bool llvm::isMemoryContainsGCPtrType(Type *T) {
  // Opaque pointers carry no pointee type. Aggregate layouts are recovered
  // from site metadata by CJGCLiveAnalysis before this query is needed.
  return false;
}
Value *llvm::findMemoryBasePointer(Value *V) {
  Value *Cur = V;
  for (;;) {
    if (auto *GEP = dyn_cast<GetElementPtrInst>(Cur)) { Cur = GEP->getPointerOperand(); continue; }
    if (auto *CE = dyn_cast<ConstantExpr>(Cur)) { Cur = CE->getOperand(0); continue; }
    if (auto *Cast = dyn_cast<CastInst>(Cur)) {
      if (Cast->getOperand(0)->getType()->isPointerTy()) { Cur = Cast->getOperand(0); continue; }
    }
    if (auto *Freeze = dyn_cast<FreezeInst>(Cur)) { Cur = Freeze->getOperand(0); continue; }
    if (auto *II = dyn_cast<IntrinsicInst>(Cur)) {
      if (II->getIntrinsicID() == Intrinsic::ptrmask) { Cur = II->getArgOperand(0); continue; }
    }
    return Cur;
  }
}
bool llvm::isCJWriteBarrierIntrinsic(Intrinsic::ID ID) { return ID==Intrinsic::cj_gcwrite_ref||ID==Intrinsic::cj_gcwrite_struct||ID==Intrinsic::cj_gcwrite_static_ref||ID==Intrinsic::cj_gcwrite_static_struct||ID==Intrinsic::cj_array_copy_ref||ID==Intrinsic::cj_array_copy_struct; }
bool llvm::isCJReadBarrierIntrinsic(Intrinsic::ID ID) { return ID==Intrinsic::cj_gcread_ref||ID==Intrinsic::cj_gcread_struct||ID==Intrinsic::cj_gcread_static_ref||ID==Intrinsic::cj_gcread_static_struct; }
bool llvm::isCJMemcpyIntrinsic(Intrinsic::ID ID) { return ID==Intrinsic::memcpy||ID==Intrinsic::memset||ID==Intrinsic::memmove||ID==Intrinsic::cj_memset; }
bool llvm::isCJAtomicIntrinsic(Intrinsic::ID ID) { return ID==Intrinsic::cj_atomic_store||ID==Intrinsic::cj_atomic_load||ID==Intrinsic::cj_atomic_swap||ID==Intrinsic::cj_atomic_compare_swap; }
bool llvm::isSafepointCall(CallBase *CB) { return !CB->getCalledFunction() || !CB->getCalledFunction()->hasFnAttribute("gc-leaf-function"); }
bool llvm::isInt8AS1Pty(Type *T) { auto *P=dyn_cast<PointerType>(T); return P&&P->getAddressSpace()==1; }
bool llvm::isInt8AS0Pty(Value *V) { auto *P=dyn_cast<PointerType>(V->getType()); return P&&P->getAddressSpace()==0; }
Type *llvm::getUniqueActualType(Value *V) {
  Type *Common = nullptr;
  for (Value *U : V->users()) {
    auto *BC = dyn_cast<BitCastInst>(U);
    auto *PT = BC ? dyn_cast<PointerType>(BC->getDestTy()) : nullptr;
    Type *Pointee = PT ? getCJTypedPointeeType(PT) : nullptr;
    if (!Pointee) continue;
    if (!Common) Common = Pointee;
    else if (Common != Pointee) return nullptr;
  }
  return Common;
}
StructType *llvm::getLastStructTypeContain(Value *V) {
  if (auto *AI = dyn_cast<AllocaInst>(V->stripPointerCasts()))
    return dyn_cast<StructType>(AI->getAllocatedType());
  return nullptr;
}
void llvm::getAllStructTypes(Value *V, SmallSet<StructType *,8> &STs) {
  SmallVector<Value *, 8> Work{V};
  SmallPtrSet<Value *, 8> Seen;
  while (!Work.empty()) {
    Value *Cur = Work.pop_back_val();
    if (!Seen.insert(Cur).second) continue;
    if (auto *GEP = dyn_cast<GEPOperator>(Cur)) {
      if (auto *ST = dyn_cast<StructType>(GEP->getSourceElementType())) STs.insert(ST);
      Work.push_back(GEP->getPointerOperand());
    } else if (auto *BC = dyn_cast<BitCastInst>(Cur)) Work.push_back(BC->getOperand(0));
  }
}

namespace llvm {
cl::opt<bool> CJPipeline("cj-pipeline", cl::Hidden, cl::init(false));
cl::opt<bool> DisableGCSupport("disable-gc-support", cl::Hidden, cl::init(false));
cl::opt<bool> EnableBarrierOnly("enable-barrier-only", cl::Hidden, cl::init(false));
cl::opt<bool> CangjieLTOPreOpt("cangjie-lto-pre-opt", cl::Hidden, cl::init(false));
cl::opt<bool> CJLTOOpt("cj-lto-opt", cl::Hidden, cl::init(false));
cl::opt<bool> CangjieJIT("cangjie-jit", cl::Hidden, cl::init(false));
}
PreservedAnalyses llvm::CJFillMetadata::run(Module &, ModuleAnalysisManager &) const {
  return PreservedAnalyses::all();
}
