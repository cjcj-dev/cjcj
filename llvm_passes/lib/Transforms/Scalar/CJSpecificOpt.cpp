//===- CJSpecificOpt.cpp ----------------------------------------*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// This pass mainly implements the specified optimization of cangjie.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJSpecificOpt.h"
#include "cjcj/CJLayouts.h"

#include "llvm/ADT/SCCIterator.h"
#include "llvm/ADT/STLExtras.h"
#include "llvm/ADT/Statistic.h"
#include "llvm/ADT/StringExtras.h"
#include "llvm/TargetParser/Triple.h"
#include <array>
#include "llvm/Analysis/CFG.h"
#include "llvm/Analysis/CallGraph.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/CJIntrinsics.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DataLayout.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/GlobalAlias.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/IR/PatternMatch.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/InitializePasses.h"
#include "llvm/Pass.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Transforms/Scalar.h"
#include "cjcj/Transforms/Scalar/CJFillMetadata.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include "llvm/Transforms/Utils/CallPromotionUtils.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/ModuleUtils.h"

using namespace llvm;

// Owned here (LLVMScalarOpts) and consumed by LLVMPasses' pipeline builders;
// the lower library must define options that both layers read.
namespace llvm {
extern cl::opt<bool> CangjieLTOPreOpt;
}

extern cl::opt<bool> EnableConfigFlatten;
extern cl::opt<bool> EnableConfigBcf;
extern cl::opt<bool> EnableConfigObfString;
extern cl::opt<bool> EnableConfigObfConst;

#define DEBUG_TYPE "cj-specific-opt"

STATISTIC(NumLocalAliases, "Number of local ti/tt aliases created");
STATISTIC(NumUsesRewritten, "Number of constant uses redirected to aliases");
STATISTIC(NumTIGOTCells, "Number of lazy TypeInfo GOT cells created");
STATISTIC(NumTIGOTHitsCached,
          "Number of constant-key GetOrCreateTypeInfo calls cached via GOT");
STATISTIC(NumTIGOTCallsCSEd,
          "Number of duplicate constant-key GetOrCreateTypeInfo calls CSE'd");
STATISTIC(NumMetaCallsCSEd,
          "Number of intra-block duplicate metadata calls CSE'd");

static cl::opt<bool>
    DisableDeadAllocaElimination("disable-dead-alloca-elimination", cl::Hidden,
                                 cl::init(false));

static cl::opt<bool> EnableCJInlineUpdateVMT(
    "cj-inline-update-vmt", cl::Hidden, cl::init(true),
    cl::desc("Inline the ExtensionData::IsFuncTableUpdated fast path before "
             "CJ_MCC_UpdateVMT calls"));

static cl::opt<bool> EnableCJInlineIsSubType(
    "cj-inline-is-subtype", cl::Hidden, cl::init(true),
    cl::desc("Inline the non-null pointer equality fast path before "
             "CJ_MCC_IsSubType calls"));

static cl::opt<bool> EnableCJTIGOTCache(
    "cj-ti-got-cache", cl::Hidden, cl::init(true),
    cl::desc("Cache constant-key CJ_MCC_GetOrCreateTypeInfo calls in "
             "module-private lazy GOT pointer cells"));

static cl::opt<bool> EnableCJMetaCSE(
    "cj-meta-cse", cl::Hidden, cl::init(true),
    cl::desc("Eliminate duplicate constant-key GetOrCreateTypeInfo and "
             "intra-block GetMethodOuterTI/GetMTable metadata calls"));

static cl::opt<bool> EnableCJFoldSelfOuterTI(
    "cj-fold-self-outer-ti", cl::Hidden, cl::init(true),
    cl::desc("Fold direct CJ_MCC_GetMethodOuterTI(t, t, i) to t when t is "
             "guaranteed non-undef/non-poison"));

static cl::opt<bool> EnableCJFoldPow(
    "cj-fold-pow", cl::Hidden, cl::init(true),
    cl::desc("Fold bit-exact constant-exponent llvm.pow/powi calls before "
             "lowering to CJ_CORE_CPow"));

static cl::opt<bool> EnableCJInferGCLeaf(
    "cj-infer-gc-leaf", cl::Hidden, cl::init(true),
    cl::desc("Infer bounded Cangjie GC leaves bottom-up"));

static cl::opt<bool> EnableCJMarkInObjectGEP(
    "cj-mark-inobject-gep", cl::Hidden, cl::init(true),
    cl::desc("Preserve in-object GEP inbounds proofs from layout and "
             "TBAA on GC reference barriers before clearing TBAA"));

namespace llvm {
extern cl::opt<bool> CangjieJIT;
extern cl::opt<unsigned> CangjieStackCheckSize;
} // namespace llvm

// Any reachable cycle, natural or irreducible, has a DFS retreating edge.
// LoopInfo only models natural loops, so an irreducible cycle would look
// loop-free and the function would lose its safepoint polls.
static bool hasLoopInCangjieFunc(Function &F) {
  SmallVector<std::pair<const BasicBlock *, const BasicBlock *>, 8> Backedges;
  FindFunctionBackedges(F, Backedges);
  return !Backedges.empty();
}

static bool isInlineLeafIntrinsic(const CallBase &CB);

static bool markfastCall(Function &F) {
  // The runtime calls these through a bare function pointer
  // (TypeTemplate::ExecuteGenericFunc), without the native-to-managed stub that
  // publishes a managed frame. Neither a safepoint nor a return poll may run
  // here; cj_fast_call suppresses both in PlaceSafepoints and in CodeGen.
  if (F.hasFnAttribute("native-interface-fn")) {
    F.addFnAttr("cj_fast_call");
    return true;
  }
  // The function cannot be fastcall if it contains a loop.
  if (hasLoopInCangjieFunc(F)) {
    return false;
  }
  for (Instruction &I : instructions(F)) {
    const auto *CI = dyn_cast<CallBase>(&I);
    if (!CI)
      continue;

    Function *Callee = CI->getCalledFunction();
    if (!Callee) // Has indirect call
      return false;

    if (Callee->isCangjieIntrinsic() || Callee->hasFnAttribute("cj-runtime") ||
        Callee->hasFnAttribute("gc-leaf-function") ||
        isInlineLeafIntrinsic(*CI)) {
      continue;
    } else {
      return false;
    }
  }
  // mark cj_fast_call attribute
  F.addFnAttr(Attribute::get(F.getContext(), "cj_fast_call"));
  return true;
}

// Whether every scalar in Ty is a pointer, float, double or an integer of at
// most MaxIntBits. Wider integers and other float types can need library calls.
static bool hasOnlyInlineScalars(Type *Ty, unsigned MaxIntBits) {
  if (auto *IntTy = dyn_cast<IntegerType>(Ty))
    return IntTy->getBitWidth() <= MaxIntBits;
  if (auto *VecTy = dyn_cast<FixedVectorType>(Ty))
    return hasOnlyInlineScalars(VecTy->getElementType(), MaxIntBits);
  if (auto *ArrayTy = dyn_cast<ArrayType>(Ty))
    return hasOnlyInlineScalars(ArrayTy->getElementType(), MaxIntBits);
  if (auto *StructTy = dyn_cast<StructType>(Ty))
    return all_of(StructTy->elements(), [&](Type *Element) {
      return hasOnlyInlineScalars(Element, MaxIntBits);
    });
  return Ty->isPointerTy() || Ty->isFloatTy() || Ty->isDoubleTy() ||
         Ty->isVoidTy() || Ty->isLabelTy() || Ty->isMetadataTy();
}

static bool containsManagedRef(Type *Ty) {
  if (auto *PtrTy = dyn_cast<PointerType>(Ty))
    return PtrTy->getAddressSpace() == 1;
  return any_of(Ty->subtypes(), containsManagedRef);
}

// Operations that a 32-bit target can turn into a library call at 64 bits.
static bool needsNativeIntegerWidth(const Instruction &I) {
  if (auto *II = dyn_cast<IntrinsicInst>(&I)) {
    switch (II->getIntrinsicID()) {
    case Intrinsic::smul_with_overflow:
    case Intrinsic::umul_with_overflow:
    case Intrinsic::fshl:
    case Intrinsic::fshr:
    case Intrinsic::ctlz:
    case Intrinsic::cttz:
    case Intrinsic::ctpop:
      return true;
    default:
      return false;
    }
  }
  switch (I.getOpcode()) {
  case Instruction::Mul:
  case Instruction::UDiv:
  case Instruction::SDiv:
  case Instruction::URem:
  case Instruction::SRem:
  case Instruction::Shl:
  case Instruction::LShr:
  case Instruction::AShr:
  case Instruction::FPToUI:
  case Instruction::FPToSI:
  case Instruction::UIToFP:
  case Instruction::SIToFP:
    return true;
  default:
    return false;
  }
}

// Whether code generation cannot turn I into a library or runtime call.
static bool lowersInline(const Instruction &I, const DataLayout &DL) {
  constexpr uint64_t MaxInlineAccessSize = 16;
  if (I.getOpcode() == Instruction::FRem)
    return false;
  unsigned MaxIntBits = 64;
  if (needsNativeIntegerWidth(I))
    MaxIntBits = std::min(MaxIntBits, DL.getPointerSizeInBits());
  if (!hasOnlyInlineScalars(I.getType(), MaxIntBits) ||
      any_of(I.operand_values(), [&](const Value *Operand) {
        return !hasOnlyInlineScalars(Operand->getType(), MaxIntBits);
      }))
    return false;
  if (!isa<LoadInst, StoreInst>(I))
    return true;
  // Managed reference accesses become barrier calls after this pass.
  Type *AccessTy = getLoadStoreType(&I);
  return !isManagedAS1RefAccess(I) &&
         !(getLoadStoreAddressSpace(&I) == 1 && containsManagedRef(AccessTy)) &&
         DL.getTypeStoreSize(AccessTy).getFixedValue() <= MaxInlineAccessSize;
}

// Intrinsics that expand inline, without a call or a poll, for the operand
// types that lowersInline accepts.
static bool isInlineLeafIntrinsic(const CallBase &CB) {
  switch (CB.getIntrinsicID()) {
  case Intrinsic::lifetime_start:
  case Intrinsic::lifetime_end:
  case Intrinsic::assume:
  case Intrinsic::expect:
  case Intrinsic::experimental_noalias_scope_decl:
  case Intrinsic::sadd_with_overflow:
  case Intrinsic::uadd_with_overflow:
  case Intrinsic::ssub_with_overflow:
  case Intrinsic::usub_with_overflow:
  case Intrinsic::smul_with_overflow:
  case Intrinsic::umul_with_overflow:
  case Intrinsic::sadd_sat:
  case Intrinsic::uadd_sat:
  case Intrinsic::ssub_sat:
  case Intrinsic::usub_sat:
  case Intrinsic::smin:
  case Intrinsic::smax:
  case Intrinsic::umin:
  case Intrinsic::umax:
  case Intrinsic::abs:
  case Intrinsic::bswap:
  case Intrinsic::fshl:
  case Intrinsic::fshr:
  case Intrinsic::ctlz:
  case Intrinsic::cttz:
  case Intrinsic::ctpop:
    return true;
  default:
    return isa<DbgInfoIntrinsic>(CB);
  }
}

// Callers omit statepoints for the entire dynamic extent of a leaf. Reprove
// even annotated callees before using them as evidence: an external leaf's
// attribute alone gives no bound on its frame size or execution time.
struct LeafCost {
  unsigned Instructions = 0;
  unsigned Stack = 0;
};

static bool inferGCLeaf(Function &F, DenseMap<Function *, LeafCost> &Proven) {
  constexpr unsigned MaxLeafAllocaSize = 256;
  constexpr unsigned MaxLeafInstructions = 256;
  if (F.isDeclaration() || !F.hasCangjieGC() || !F.hasExactDefinition() ||
      F.hasOptNone() || F.isVarArg() || F.hasFnAttribute(Attribute::Naked) ||
      F.hasFnAttribute("cj-runtime") || F.hasFnAttribute("cj2c") ||
      F.hasFnAttribute("c2cj") || F.hasFnAttribute(Attribute::SanitizeAddress) ||
      F.hasFnAttribute(Attribute::SanitizeHWAddress) ||
      F.hasFnAttribute(Attribute::SanitizeThread) ||
      F.hasFnAttribute(Attribute::SanitizeMemory) || hasLoopInCangjieFunc(F))
    return false;

  const DataLayout &DL = F.getParent()->getDataLayout();
  // Limit propagation to small scalar calls on native 64-bit targets. Charge
  // each frame for saved registers and spills, plus static locals. Sibling
  // calls share stack, but their instruction budgets must be added separately.
  const Triple &TT = F.getParent()->getTargetTriple();
  bool Bounded = (TT.getArch() == Triple::x86_64 || TT.isAArch64()) &&
                 DL.getPointerSize() == 8 && F.arg_size() <= 6 &&
                 !F.hasFnAttribute(Attribute::StackAlignment);
  auto Scalar = [](Type *T) {
    return T->isPointerTy() || T->isFloatTy() || T->isDoubleTy() ||
           T->isVoidTy() || (T->isIntegerTy() && T->getIntegerBitWidth() <= 64);
  };
  Bounded &= Scalar(F.getReturnType()) && all_of(F.args(), [&](Argument &A) {
    return Scalar(A.getType()) && !A.hasByValAttr() && !A.hasInAllocaAttr();
  });
  unsigned Locals = 0, Count = 0, Work = 0, ChildStack = 0;
  for (Instruction &I : instructions(F)) {
    if (++Work > MaxLeafInstructions || I.isAtomic() || I.isVolatile() ||
        I.isEHPad() || isa<ResumeInst, IndirectBrInst>(I) ||
        !lowersInline(I, DL))
      return false;
    ++Count;
    Bounded &= Scalar(I.getType());
    if (auto *AI = dyn_cast<AllocaInst>(&I)) {
      std::optional<TypeSize> Size = AI->getAllocationSize(DL);
      if (!AI->isStaticAlloca() || !Size || Size->isScalable() ||
          AI->getAlign() > Align(16) || Size->getFixedValue() > MaxLeafAllocaSize)
        return false;
      Locals += alignTo(Size->getFixedValue(), 16);
      if (Locals > MaxLeafAllocaSize)
        return false;
    } else if (auto *CB = dyn_cast<CallBase>(&I)) {
      if (!isa<CallInst>(CB) || CB->hasOperandBundles())
        return false;
      if (isInlineLeafIntrinsic(*CB))
        continue;
      Function *Callee = CB->getCalledFunction();
      if (!Callee || CB->getFunctionType() != Callee->getFunctionType() ||
          CB->getCallingConv() != Callee->getCallingConv() ||
          CB->hasFnAttr(Attribute::ReturnsTwice))
        return false;
      auto It = Proven.find(Callee);
      if (It == Proven.end())
        return false;
      Work += It->second.Instructions;
      if (Work > MaxLeafInstructions)
        return false;
      ChildStack = std::max(ChildStack, It->second.Stack);
    }
  }
  unsigned Stack = Locals + 256 + 16 * Count + ChildStack;
  Bounded &= Stack <= std::min(2048u, CangjieStackCheckSize / 2);
  if (ChildStack && !Bounded)
    return false;
  if (Bounded)
    Proven.try_emplace(&F, LeafCost{Work, Stack});
  if (F.hasFnAttribute("gc-leaf-function"))
    return false;
  F.addFnAttr("cj_fast_call");
  F.addFnAttr("gc-leaf-function");
  return true;
}

static bool inferGCLeaves(Module &M, unsigned OptLevel) {
  if (!EnableCJInferGCLeaf || CangjieJIT || CangjieLTOPreOpt || OptLevel < 2 ||
      EnableConfigFlatten || EnableConfigBcf || EnableConfigObfString ||
      EnableConfigObfConst)
    return false;
  CallGraph Graph(M);
  DenseMap<Function *, LeafCost> Proven;
  bool Changed = false;
  // SCC iteration is bottom-up. Reject both self edges and mutual recursion.
  for (auto It = scc_begin(&Graph); !It.isAtEnd(); ++It) {
    if (It.hasCycle())
      continue;
    if (auto *F = It->front()->getFunction())
      Changed |= inferGCLeaf(*F, Proven);
  }
  return Changed;
}

static bool deadAllocaElimination(Function &F) {
  bool Changed = false;
  if (DisableDeadAllocaElimination)
    return Changed;

  SetVector<Instruction *> WorkList;
  for (Instruction &I : F.getEntryBlock()) {
    auto AI = dyn_cast<AllocaInst>(&I);
    if (!AI || AI->getNumUses() > 1)
      continue;

    if (AI->use_empty()) {
      WorkList.insert(AI);
      continue;
    }

    User *Use = *AI->user_begin();
    auto *Cast = dyn_cast<BitCastInst>(Use);
    if (Cast) {
      if (Cast->use_empty()) {
        WorkList.insert(Cast);
        continue;
      }
      if (!Cast->hasOneUse())
        continue;
      Use = *Cast->user_begin();
    }

    // A byte view needs no intervening cast with opaque pointers.
    auto *II = dyn_cast<IntrinsicInst>(Use);
    if (II && II->getIntrinsicID() == Intrinsic::cj_memset &&
        PatternMatch::match(II->getArgOperand(3), PatternMatch::m_Zero())) {
      WorkList.insert(II);
      if (Cast)
        WorkList.insert(Cast);
      WorkList.insert(AI);
    }
  }

  if (WorkList.size()) {
    for (auto I : WorkList) {
      I->eraseFromParent();
    }
    Changed = true;
  }

  return Changed;
}

static void lowerCJMemset(CallInst *CI) {
  FunctionType *FT = CI->getFunctionType();
  Type *ParamTypes[] = {
      FT->getParamType(0), // dst
      FT->getParamType(2)  // len
  };
  Function *NewFn =
      Intrinsic::getOrInsertDeclaration(CI->getModule(), Intrinsic::memset, ParamTypes);
  CI->setCalledFunction(NewFn);
}

static Value *tryFoldCJPowConstant(Function &F, CallInst *CI) {
  if (!EnableCJFoldPow)
    return nullptr;
  Value *Base = CI->getArgOperand(0);
  Value *Expo = CI->getArgOperand(1);
  Type *Ty = CI->getType();
  IRBuilder<> B(CI);
  B.SetCurrentDebugLocation(CI->getDebugLoc());
  B.setFastMathFlags(CI->getFastMathFlags());

  if (CI->getIntrinsicID() == Intrinsic::powi) {
    auto *ExpCI = dyn_cast<ConstantInt>(Expo);
    if (!ExpCI)
      return nullptr;
    int64_t E = ExpCI->getSExtValue();
    // Exact parity with CJ_CORE_FastPowerFloatInt32 (math.c:50-84):
    // 0 -> 1.0, 1 -> x, -1 -> 1.0/x, 2 -> x*x on all IEEE-754 inputs.
    if (E == 0)
      return ConstantFP::get(Ty, 1.0);
    if (E == 1)
      return Base;
    if (E == -1)
      return B.CreateFDiv(ConstantFP::get(Ty, 1.0), Base, "powi.recip");
    if (E == 2)
      return B.CreateFMul(Base, Base, "powi.sq");
    return nullptr;
  }

  auto *ExpFP = dyn_cast<ConstantFP>(Expo);
  if (!ExpFP)
    return nullptr;
  const APFloat &Exp = ExpFP->getValueAPF();

  // Exact IEEE-754 + CJ_CORE_CPow/CJ_CORE_CPowf parity (math.c:86-100):
  // - pow(x, +-0.0) == 1.0 for all x (including NaN, +-Inf, +-0.0)
  // - pow(x, 1.0)   == x
  // - pow(x, -1.0)  == 1.0 / x
  // - pow(x, 2.0)   == x * x
  // - pow(x, 0.5)   == (x == -Inf) ? +Inf : fabs(sqrt(x))
  //   (handles -0.0 -> +0.0 via fabs and -Inf -> +Inf via select; finite x < 0
  //    and NaN both produce NaN from sqrt, matching CJ_CORE_CPow).
  // Do NOT fold 1.0/3.0 (0x3fd5555555555555) to cbrt(x): it differs by 1-2 ULP
  // on 45/64 SHA-256 primes and disagrees on negative finite inputs.
  if (Exp.isZero())
    return ConstantFP::get(Ty, 1.0);
  if (Exp.isExactlyValue(1.0))
    return Base;
  if (Exp.isExactlyValue(-1.0))
    return B.CreateFDiv(ConstantFP::get(Ty, 1.0), Base, "pow.recip");
  if (Exp.isExactlyValue(2.0))
    return B.CreateFMul(Base, Base, "pow.sq");
  if (Exp.isExactlyValue(0.5)) {
    Function *SqrtFn =
        Intrinsic::getOrInsertDeclaration(F.getParent(), Intrinsic::sqrt, Ty);
    CallInst *Sqrt = B.CreateCall(SqrtFn, {Base}, "pow.sqrt");
    Sqrt->copyFastMathFlags(CI);
    Value *Res = Sqrt;
    if (!CI->hasNoSignedZeros()) {
      Function *FAbsFn =
          Intrinsic::getOrInsertDeclaration(F.getParent(), Intrinsic::fabs, Ty);
      CallInst *Abs = B.CreateCall(FAbsFn, {Res}, "pow.abs");
      Abs->copyFastMathFlags(CI);
      Res = Abs;
    }
    if (!CI->hasNoInfs()) {
      Value *NegInf = ConstantFP::getInfinity(Ty, /*Negative=*/true);
      Value *PosInf = ConstantFP::getInfinity(Ty, /*Negative=*/false);
      Value *IsNegInf = B.CreateFCmpOEQ(Base, NegInf, "pow.isneginf");
      Res = B.CreateSelect(IsNegInf, PosInf, Res, "pow.sqrt.res");
    }
    return Res;
  }
  return nullptr;
}

static void lowerCJPow(Function &F, CallInst *CI) {
  // get pow funcType
  const auto *FT = CI->getCalledFunction()->getFunctionType();
  Type *ParamTypes[2] = {
      FT->getParamType(0), // base
      FT->getParamType(1)  // exponent
  };

  /**
   * only support 3 types
   * double pow(double, double)
   * float pow(float, float)
   * float pow(float, int32)
   */
  assert(((ParamTypes[0]->isDoubleTy() && ParamTypes[1]->isDoubleTy()) ||
          (ParamTypes[0]->isFloatTy() &&
           (ParamTypes[1]->isFloatTy() ||
            ParamTypes[1]->isIntegerTy(32)))) && // 32BitWidth
         "Unsupported Pow FuncParamType");

  if (Value *Folded = tryFoldCJPowConstant(F, CI)) {
    CI->replaceAllUsesWith(Folded);
    CI->eraseFromParent();
    return;
  }

  std::string CJPowFuncStr;
  bool DirectLibm = false;
  const Triple TT(F.getParent()->getTargetTriple());
  auto *ExpFP = dyn_cast<ConstantFP>(CI->getArgOperand(1));
  const bool CanBypassCPowGuard =
      EnableCJFoldPow && !CangjieJIT && ExpFP &&
      ExpFP->getValueAPF().isFinite() && TT.isOSLinux() &&
      TT.getEnvironment() == Triple::GNU &&
      (ExpFP->getValueAPF().isInteger() ||
       cannotBeOrderedLessThanZero(
           CI->getArgOperand(0), SimplifyQuery(F.getParent()->getDataLayout())));
  if (ParamTypes[1]->isDoubleTy()) {
    if (CanBypassCPowGuard) {
      CJPowFuncStr = "pow";
      DirectLibm = true;
    } else {
      CJPowFuncStr = "CJ_CORE_CPow";
    }
  } else if (ParamTypes[1]->isFloatTy()) {
    if (CanBypassCPowGuard) {
      CJPowFuncStr = "powf";
      DirectLibm = true;
    } else {
      CJPowFuncStr = "CJ_CORE_CPowf";
    }
  } else if (ParamTypes[1]->isIntegerTy(32)) { // 32BitWidth
    CJPowFuncStr = "CJ_CORE_FastPowerFloatInt32";
  } else {
    return;
  }

  // insert new CJ pow function
  auto *CJPowFT = FunctionType::get(ParamTypes[0], ParamTypes, false);
  if (DirectLibm) {
    if (Function *Existing = F.getParent()->getFunction(CJPowFuncStr)) {
      if (Existing->getFunctionType() != CJPowFT) {
        CJPowFuncStr =
            ParamTypes[1]->isDoubleTy() ? "CJ_CORE_CPow" : "CJ_CORE_CPowf";
        DirectLibm = false;
      }
    }
  }
  Function *CJPowFunc = cast<Function>(
      F.getParent()->getOrInsertFunction(CJPowFuncStr, CJPowFT).getCallee());
  CJPowFunc->addFnAttr(Attribute::get(F.getContext(), "gc-leaf-function"));
  if (DirectLibm) {
    CJPowFunc->addFnAttr(Attribute::NoUnwind);
    CJPowFunc->addFnAttr(Attribute::WillReturn);
  }
  CI->setCalledFunction(CJPowFunc);
}

static bool isNonHeapOrNullBarrierRoot(const Value *V) {
  return isa<ConstantPointerNull>(V) || isa<UndefValue>(V) ||
         isa<AllocaInst>(V) || isa<GlobalValue>(V) ||
         isa<AddrSpaceCastInst>(V) || isa<IntToPtrInst>(V);
}

// The TBAA label can predate IRMover. Check the GEP layout, owner and
// field offset directly. Clone shared GEPs only on the dereferencing path.
static bool markInObjectBarrierGEPs(Function &F) {
  if (CangjieJIT || CangjieLTOPreOpt || !EnableCJMarkInObjectGEP)
    return false;
  Module &M = *F.getParent();
  const DataLayout &DL = M.getDataLayout();
  constexpr uint64_t ObjectHeadSize = 8;
  constexpr uint64_t MaxZeroPageSafeOffset = 4096;
  if (DL.getPointerSize(1) != ObjectHeadSize)
    return false;

  SmallVector<Instruction *, 16> Barriers;
  for (Instruction &I : instructions(F)) {
    if (!I.getMetadata(LLVMContext::MD_tbaa))
      continue;
    if (auto *CI = dyn_cast<CallInst>(&I)) {
      unsigned ID = CI->getIntrinsicID();
      if (ID == Intrinsic::cj_gcread_ref ||
          ID == Intrinsic::cj_gcread_weakref ||
          ID == Intrinsic::cj_gcwrite_ref)
        Barriers.push_back(CI);
    }
  }
  if (Barriers.empty())
    return false;

  bool Changed = false;
  auto ensureInBoundsOperand = [&](GetElementPtrInst *GEP, Instruction *Access,
                                   unsigned OpIdx) {
    if (GEP->isInBounds())
      return;
    if (GEP->getParent() == Access->getParent() && GEP->hasOneUse()) {
      GEP->setIsInBounds(true);
    } else {
      auto *Clone = cast<GetElementPtrInst>(GEP->clone());
      Clone->setIsInBounds(true);
      Clone->setDebugLoc(GEP->getDebugLoc());
      Clone->insertBefore(Access->getIterator());
      Access->setOperand(OpIdx, Clone);
    }
    Changed = true;
  };

  for (Instruction *Access : Barriers) {
    MDNode *Tag = Access->getMetadata(LLVMContext::MD_tbaa);
    if (!Tag || Tag->getNumOperands() < 3)
      continue;
    auto *BaseTypeMD = dyn_cast_or_null<MDNode>(Tag->getOperand(0));
    auto *OffMD = mdconst::dyn_extract_or_null<ConstantInt>(Tag->getOperand(2));
    if (!BaseTypeMD || BaseTypeMD->getNumOperands() < 1 || !OffMD ||
        OffMD->isNegative())
      continue;
    uint64_t FieldOff = OffMD->getZExtValue();

    auto *CI = cast<CallInst>(Access);
    bool Write = CI->getIntrinsicID() == Intrinsic::cj_gcwrite_ref;
    unsigned SlotOpIdx = Write ? unsigned(cangjie::GCWriteRef::FieldPtr)
                               : unsigned(cangjie::GCReadRef::FieldPtr);
    Value *Owner = CI->getArgOperand(Write ? unsigned(cangjie::GCWriteRef::BaseObj)
                                           : unsigned(cangjie::GCReadRef::BaseObj));
    auto *GEP = dyn_cast<GetElementPtrInst>(CI->getArgOperand(SlotOpIdx));
    if (!GEP || GEP->getPointerAddressSpace() != 1 ||
        isNonHeapOrNullBarrierRoot(Owner))
      continue;
    if (getCJArrayElementType(GEP->getSourceElementType())) {
      if (!GEP->isInBounds())
        continue;
      auto *Outer = dyn_cast<GetElementPtrInst>(GEP->getPointerOperand());
      if (!Outer || Outer->isInBounds() ||
          Outer->getPointerAddressSpace() != 1)
        continue;
      Value *Base = Outer->getPointerOperand();
      if (Owner != Base)
        continue;
      APInt Off(DL.getIndexTypeSizeInBits(Outer->getType()), 0);
      if (!Outer->accumulateConstantOffset(DL, Off) ||
          Off.getZExtValue() != ObjectHeadSize)
        continue;
      if (Outer->getParent() == GEP->getParent() && Outer->hasOneUse() &&
          GEP->getParent() == Access->getParent()) {
        Outer->setIsInBounds(true);
      } else if (GEP->getParent() == Access->getParent() && GEP->hasOneUse()) {
        auto *OuterClone = cast<GetElementPtrInst>(Outer->clone());
        OuterClone->setIsInBounds(true);
        OuterClone->setDebugLoc(Outer->getDebugLoc());
        OuterClone->insertBefore(GEP->getIterator());
        GEP->setOperand(0, OuterClone);
      } else {
        auto *OuterClone = cast<GetElementPtrInst>(Outer->clone());
        OuterClone->setIsInBounds(true);
        OuterClone->setDebugLoc(Outer->getDebugLoc());
        OuterClone->insertBefore(Access->getIterator());
        auto *InnerClone = cast<GetElementPtrInst>(GEP->clone());
        InnerClone->setOperand(0, OuterClone);
        InnerClone->setDebugLoc(GEP->getDebugLoc());
        InnerClone->insertBefore(Access->getIterator());
        Access->setOperand(SlotOpIdx, InnerClone);
      }
      Changed = true;
    } else {
      if (GEP->isInBounds())
        continue;
      auto *ST = dyn_cast<StructType>(GEP->getSourceElementType());
      if (!ST)
        ST = dyn_cast_or_null<StructType>(
            getCJPointeeType(GEP->getPointerOperand(), Access));
      if (!ST || !ST->isSized())
        continue;
      uint64_t RecordBytes = DL.getTypeAllocSize(ST).getFixedValue();
      if (FieldOff > RecordBytes || RecordBytes - FieldOff < ObjectHeadSize)
        continue;
      Value *Base = GEP->getPointerOperand();
      if (Owner != Base)
        continue;
      APInt Off(DL.getIndexTypeSizeInBits(GEP->getType()), 0);
      if (!GEP->accumulateConstantOffset(DL, Off) || Off.isNegative() ||
          Off.uge(MaxZeroPageSafeOffset) ||
          Off.getZExtValue() != ObjectHeadSize + FieldOff)
        continue;
      ensureInBoundsOperand(GEP, Access, SlotOpIdx);
    }
  }
  return Changed;
}

// IR after inline:
// \code
// %x = bitcast %record* %r to i8*
// %y = addrspacecast i8* %x to i8 addrspace(1)*
// call @memcpy.p0i8.p0i8.i64(i8* %x, i8* %src, i64 16, i1 false)
// call @memcpy.p0i8.p1i8.i64(i8* %z, i8 addrspace(1)* %y, i64 16, i1 false)
// \
// transforms into:
// \code
// %x = bitcast %record* %r to i8*
// %y = addrspacecast i8* %x to i8 addrspace(1)*
// call @memcpy.p0i8.p0i8.i64(i8* %x, i8* %src, i64 16, i1 false)
// call @memcpy.p0i8.p0i8.i64(i8* %z, i8* %x, i64 16, i1 false)
// \
// Remove the `addrspacecast inst`, if addrspacecast is not used elsewhere
// which is helpful for computeLiveInValues.
// The addrspacecast may also be used for memset and memmove.
static bool replaceInvalidAddrpaceCast(Function &F) {
  bool Changed = false;
  SmallVector<Instruction *, 8> WorkList;
  // The optimization pipeline has consumed TBAA. Clear it before rewriting
  // memory operands and inserting GC statepoints.
  for (auto &I : instructions(F)) {
    if (I.getMetadata(LLVMContext::MD_tbaa)) {
      I.setMetadata(LLVMContext::MD_tbaa, nullptr);
      Changed = true;
    }
    if (I.getMetadata(LLVMContext::MD_tbaa_struct)) {
      I.setMetadata(LLVMContext::MD_tbaa_struct, nullptr);
      Changed = true;
    }
    auto *ACI = dyn_cast<AddrSpaceCastInst>(&I);
    if (!ACI) {
      continue;
    }
    auto *PT = dyn_cast<PointerType>(ACI->getPointerOperand()->getType());
    if (!PT || PT->getAddressSpace() != 0 ||
        false) {
      continue;
    }
    WorkList.push_back(ACI);
  }

  for (Instruction *I : WorkList) {
    auto *ACI = cast<AddrSpaceCastInst>(I);
    for (auto UI = ACI->use_begin(), UE = ACI->use_end(); UI != UE;) {
      Use &U = *UI++;
      auto *MI = dyn_cast<MemIntrinsic>(U.getUser());
      if (!MI || !MI->isArgOperand(&U))
        continue;

      auto ID = MI->getIntrinsicID();
      bool IsTransfer = ID == Intrinsic::memcpy || ID == Intrinsic::memmove;
      if ((!IsTransfer && ID != Intrinsic::memset) ||
          MI->getArgOperandNo(&U) > (IsTransfer ? 1u : 0u))
        continue;

      // Updating one use at a time also handles a transfer whose source and
      // destination are both ACI. Keep the call's attributes and metadata.
      U.set(ACI->getPointerOperand());
      SmallVector<Type *, 3> Overloads{MI->getRawDest()->getType()};
      if (IsTransfer)
        Overloads.push_back(cast<MemTransferInst>(MI)->getRawSource()->getType());
      Overloads.push_back(MI->getLength()->getType());
      MI->setCalledFunction(Intrinsic::getOrInsertDeclaration(MI->getModule(), ID,
                                                      Overloads));
      Changed = true;
    }

    if (ACI->user_empty()) {
      ACI->eraseFromParent();
      Changed = true;
    }
  }

  return Changed;
}

static bool insertStackCheck(Function &F) {
  if (CangjieJIT || F.hasFnAttribute("gc-leaf-function"))
    return false;

  uint64_t ApproximateSize = 0;
  bool HasCJCall = false;
  const DataLayout &DL = F.getParent()->getDataLayout();
  for (auto &I : F.getEntryBlock()) {
    if (auto *AI = dyn_cast<AllocaInst>(&I)) {
      // The stack ptr type must be 8-byte aligned.
      if (AI->getAlign().value() % 8) {
        AI->setAlignment(Align(8));
      }
      // 8-byte aligned size.
      ApproximateSize +=
          (DL.getTypeSizeInBits(AI->getAllocatedType()) / 8 + 7) & ~7;
    }
  }
  for (auto &I : instructions(F)) {
    auto *CB = dyn_cast<CallBase>(&I);
    if (!CB || isa<IntrinsicInst>(CB))
      continue;
    if (!CB->hasFnAttr("cj-runtime")) {
      HasCJCall = true;
      break;
    }
  }
  // These functions still need the slot alignment above: they have statepoints.
  if (F.hasFnAttribute("cj-no-stack-grow") ||
      F.hasFnAttribute("native-interface-fn"))
    return false;
  if (!HasCJCall && ApproximateSize < CangjieStackCheckSize)
    return false;

  Instruction *InsertBefore = &F.getEntryBlock().front();
  const char *StackCheckStr = "CJ_MCC_StackCheck";
  Module *M = InsertBefore->getModule();
  Function *Func = M->getFunction(StackCheckStr);
  if (Func == nullptr) {
    FunctionType *FuncType =
        FunctionType::get(Type::getVoidTy(M->getContext()), false);
    Func = cast<Function>(
        M->getOrInsertFunction(StackCheckStr, FuncType).getCallee());
    Func->addFnAttr("cj-stack-check");
    Func->setUnnamedAddr(GlobalValue::UnnamedAddr::Local);
  }
  auto *CI = CallInst::Create(Func->getFunctionType(), Func, "",
                              InsertBefore->getIterator());
  CI->setCallingConv(CallingConv::CangjieGC);
  return true;
}

static bool lowerCJIntrinsics(Function &F) {
  bool Changed = false;
  for (auto I = inst_begin(F); I != inst_end(F);) {
    Instruction *Inst = &*I++;
    // Vector loop versioning freezes the minimum of several bounds. A
    // freeze outside umin can return any integer for poison, hiding the
    // constant upper bound from SCEV during safepoint placement. Freezing
    // the variable input instead chooses a valid, bounded result even then.
    if (auto *Freeze = dyn_cast<FreezeInst>(Inst)) {
      auto *Min = dyn_cast<IntrinsicInst>(Freeze->getOperand(0));
      if (Min && Min->getIntrinsicID() == Intrinsic::umin && Min->hasOneUse() &&
          Min->getParent() == Freeze->getParent() &&
          isa<ConstantInt>(Min->getArgOperand(1)) &&
          !Min->hasMetadataOtherThanDebugLoc() && !Min->hasOperandBundles()) {
        IRBuilder<> B(Min);
        Min->setArgOperand(0, B.CreateFreeze(Min->getArgOperand(0)));
        Freeze->replaceAllUsesWith(Min);
        Freeze->eraseFromParent();
        Changed = true;
      }
      continue;
    }
    IntrinsicInst *CI = dyn_cast<IntrinsicInst>(Inst);
    if (!CI || CI->getCalledFunction() == nullptr)
      continue;

    switch (CI->getIntrinsicID()) {
    default:
      break;
    case Intrinsic::cj_memset:
      lowerCJMemset(CI);
      Changed = true;
      break;
    case Intrinsic::pow:
    case Intrinsic::powi:
      lowerCJPow(F, CI);
      Changed = true;
      break;
    }
  }
  return Changed;
}

// These are reserved runtime entry points, not arbitrary readnone functions.
// Do not reinterpret a differently typed declaration, call ABI, or bundle.
// Ordinary tail is only a hint (and is inferred by the normal O2 pipeline).
// Never transfer it to the fused call: the new callee writes a caller alloca.
// musttail and notail retain their separate contracts and are not matched.
static bool isPlainMetadataCall(CallInst &CI, StringRef Name,
                                FunctionType *FT) {
  Function *Callee = CI.getCalledFunction();
  if (!Callee || Callee->getName() != Name || !Callee->isDeclaration() ||
      Callee->getFunctionType() != FT || CI.getFunctionType() != FT ||
      Callee->getCallingConv() != CallingConv::C ||
      CI.getCallingConv() != CallingConv::C ||
      (CI.getTailCallKind() != CallInst::TCK_None &&
       CI.getTailCallKind() != CallInst::TCK_Tail) ||
      CI.hasOperandBundles() ||
      !Callee->hasFnAttribute("cj-runtime") ||
      !Callee->hasFnAttribute("gc-leaf-function"))
    return false;

  auto OrdinaryAttrs = [](AttributeList AL) {
    for (unsigned Index : AL.indexes()) {
      // Only noundef/nonnull are accepted on operands/results. In particular,
      // never silently change an ABI parameter (byval, inreg, ...).
      for (Attribute A : AL.getAttributes(Index)) {
        if (Index != AttributeList::FunctionIndex) {
          if (!A.hasAttribute(Attribute::NoUndef) &&
              !A.hasAttribute(Attribute::NonNull) &&
              !A.hasAttribute(Attribute::Alignment) &&
              !A.hasAttribute(Attribute::Dereferenceable) &&
              !A.hasAttribute(Attribute::DereferenceableOrNull) &&
              !A.hasAttribute(Attribute::ReadOnly) &&
              !A.hasAttribute(Attribute::NoFree) &&
              !A.hasAttribute(Attribute::Captures))
            return false;
          continue;
        }
        if (A.isStringAttribute()) {
          if (A.getKindAsString() != "cj-runtime" &&
              A.getKindAsString() != "gc-leaf-function")
            return false;
          continue;
        }
        switch (A.getKindAsEnum()) {
        case Attribute::Memory:
          // The lookups may be declared read-only or readnone, nothing else.
          if (!A.getMemoryEffects().onlyReadsMemory())
            return false;
          break;
        case Attribute::NoUnwind:
        case Attribute::WillReturn:
        case Attribute::Speculatable:
        case Attribute::NoFree:
        case Attribute::NoSync:
        case Attribute::MustProgress:
          break;
        default:
          return false;
        }
      }
    }
    return true;
  };
  return OrdinaryAttrs(CI.getAttributes()) &&
         OrdinaryAttrs(Callee->getAttributes());
}

// Recognize the actual pointer-sized function-table loads emitted by
// CJRuntimeLowering. Metadata by itself is NOT a license to move a load.
static bool isMTableSlotLoad(LoadInst &LI, CallInst &MTable,
                             ConstantInt &MethodIndex) {
  Type *PtrTy = MTable.getType();
  if (!LI.isSimple() || LI.getType() != PtrTy)
    return false;
  Value *Address = LI.getPointerOperand();
  if (auto *GEP = dyn_cast<GetElementPtrInst>(Address)) {
    if (GEP->getSourceElementType() != PtrTy || GEP->getNumIndices() != 1)
      return false;
    auto *Index = dyn_cast<ConstantInt>(GEP->idx_begin()->get());
    if (!Index || Index->getType() != MethodIndex.getType() ||
        Index->getValue() != MethodIndex.getValue())
      return false;
    Address = GEP->getPointerOperand();
  } else if (!MethodIndex.isZero())
    return false;
  return Address == &MTable;
}

// Runtime loaderGetMethodOuterTI (type_info_manager.cj:1573-1577) immediately
// returns ti when ti == itf without dereferencing ti or inspecting index.
// Fold direct CJ_MCC_GetMethodOuterTI(t, t, i) -> t when both operands are the
// exact same guaranteed non-undef/non-poison SSA value and the call targets the
// non-interposable runtime symbol with no operand bundles or extra effects.
static bool foldSelfMethodOuterTI(Function &F) {
  if (!EnableCJFoldSelfOuterTI)
    return false;
  LLVMContext &C = F.getContext();
  Type *PtrTy = PointerType::get(C, 0);
  auto *OTy =
      FunctionType::get(PtrTy, {PtrTy, PtrTy, Type::getInt64Ty(C)}, false);
  bool Changed = false;
  for (BasicBlock &BB : F) {
    for (auto It = BB.begin(); It != BB.end();) {
      auto *CI = dyn_cast<CallInst>(&*It++);
      if (!CI || CI->isConvergent() ||
          !isPlainMetadataCall(*CI, "CJ_MCC_GetMethodOuterTI", OTy))
        continue;
      Function *Callee = CI->getCalledFunction();
      if (!Callee || Callee->isInterposable())
        continue;
      Value *Arg0 = CI->getArgOperand(0);
      Value *Arg1 = CI->getArgOperand(1);
      if (Arg0 != Arg1 || !isGuaranteedNotToBeUndefOrPoison(Arg0))
        continue;
      CI->replaceAllUsesWith(Arg0);
      CI->eraseFromParent();
      Changed = true;
    }
  }
  return Changed;
}

// Intra-block CSE for identical CJ_MCC_GetMethodOuterTI and CJ_MCC_GetMTable
// calls with no intervening synchronizing instruction or arbitrary call that
// could load/unload dynamic extensions.
static bool cseIntraBlockMetadataCalls(Function &F) {
  if (!EnableCJMetaCSE || CangjieLTOPreOpt)
    return false;
  LLVMContext &C = F.getContext();
  Type *PtrTy = PointerType::get(C, 0);
  auto *MTy = FunctionType::get(PtrTy, {PtrTy, PtrTy}, false);
  auto *OTy =
      FunctionType::get(PtrTy, {PtrTy, PtrTy, Type::getInt64Ty(C)}, false);
  auto *GTy =
      FunctionType::get(PtrTy, {PtrTy, Type::getInt32Ty(C), PtrTy}, false);

  auto IsBenignMetadataOrLeafCall = [&](CallInst &CI) -> bool {
    if (isa<DbgInfoIntrinsic>(&CI) || isInlineLeafIntrinsic(CI))
      return true;
    if (isPlainMetadataCall(CI, "CJ_MCC_GetOrCreateTypeInfo", GTy))
      return true;
    Function *Callee = CI.getCalledFunction();
    if (!Callee || !Callee->isDeclaration() ||
        !Callee->hasFnAttribute("cj-runtime") ||
        !Callee->hasFnAttribute("gc-leaf-function"))
      return false;
    StringRef Name = Callee->getName();
    return Name == "CJ_MCC_IsSubType" || Name == "CJ_MCC_UpdateVMT" ||
           Name == "CJ_MCC_GetMTableAndOuterTI";
  };

  bool Changed = false;
  for (BasicBlock &BB : F) {
    SmallDenseMap<std::tuple<Value *, Value *, Value *>, CallInst *, 8>
        SeenOuterTI;
    SmallDenseMap<std::pair<Value *, Value *>, CallInst *, 8> SeenMTable;

    for (auto It = BB.begin(); It != BB.end();) {
      Instruction &I = *It++;
      if (I.isAtomic() || I.isVolatile() || isa<FenceInst>(&I)) {
        SeenOuterTI.clear();
        SeenMTable.clear();
        continue;
      }
      auto *CB = dyn_cast<CallBase>(&I);
      if (!CB)
        continue;
      auto *CI = dyn_cast<CallInst>(CB);
      if (!CI) {
        SeenOuterTI.clear();
        SeenMTable.clear();
        continue;
      }
      if (!CI->isConvergent() &&
          isPlainMetadataCall(*CI, "CJ_MCC_GetMethodOuterTI", OTy)) {
        Function *Callee = CI->getCalledFunction();
        if (Callee && !Callee->isInterposable()) {
          Value *A0 = CI->getArgOperand(0);
          Value *A1 = CI->getArgOperand(1);
          Value *A2 = CI->getArgOperand(2);
          if (!isa<UndefValue>(A0) && !isa<UndefValue>(A1) &&
              !isa<UndefValue>(A2)) {
            auto Key = std::make_tuple(A0, A1, A2);
            auto [EntryIt, Inserted] = SeenOuterTI.try_emplace(Key, CI);
            if (!Inserted) {
              CallInst *Prev = EntryIt->second;
              IRBuilder<> FB(Prev);
              FB.SetCurrentDebugLocation(Prev->getDebugLoc());
              for (unsigned Op = 0; Op != 3; ++Op) {
                Value *Arg = Prev->getArgOperand(Op);
                if (!isGuaranteedNotToBeUndefOrPoison(Arg))
                  Prev->setArgOperand(Op, FB.CreateFreeze(Arg, "meta.arg"));
              }
              CI->replaceAllUsesWith(Prev);
              CI->eraseFromParent();
              ++NumMetaCallsCSEd;
              Changed = true;
            }
          }
          continue;
        }
      }
      if (!CI->isConvergent() &&
          isPlainMetadataCall(*CI, "CJ_MCC_GetMTable", MTy)) {
        Function *Callee = CI->getCalledFunction();
        if (Callee && !Callee->isInterposable()) {
          Value *A0 = CI->getArgOperand(0);
          Value *A1 = CI->getArgOperand(1);
          if (!isa<UndefValue>(A0) && !isa<UndefValue>(A1)) {
            auto Key = std::make_pair(A0, A1);
            auto [EntryIt, Inserted] = SeenMTable.try_emplace(Key, CI);
            if (!Inserted) {
              CallInst *Prev = EntryIt->second;
              IRBuilder<> FB(Prev);
              FB.SetCurrentDebugLocation(Prev->getDebugLoc());
              for (unsigned Op = 0; Op != 2; ++Op) {
                Value *Arg = Prev->getArgOperand(Op);
                if (!isGuaranteedNotToBeUndefOrPoison(Arg))
                  Prev->setArgOperand(Op, FB.CreateFreeze(Arg, "meta.arg"));
              }
              CI->replaceAllUsesWith(Prev);
              CI->eraseFromParent();
              ++NumMetaCallsCSEd;
              Changed = true;
            }
          }
          continue;
        }
      }
      if (!IsBenignMetadataOrLeafCall(*CI)) {
        SeenOuterTI.clear();
        SeenMTable.clear();
      }
    }
  }
  return Changed;
}

static bool fuseResidualMTableOuterTIPairs(Function &F) {
  // New-PM default pipelines omit this pass during Cangjie prelink. Keep the
  // same boundary for explicit and legacy invocations of the existing pass.
  if (CangjieLTOPreOpt)
    return false;
  Module &M = *F.getParent();
  auto &C = F.getContext();
  Type *PtrTy = PointerType::get(C, 0);
  auto *MTy = FunctionType::get(PtrTy, {PtrTy, PtrTy}, false);
  auto *OTy = FunctionType::get(PtrTy, {PtrTy, PtrTy, Type::getInt64Ty(C)},
                                false);
  auto *FTy = FunctionType::get(
      PtrTy, {PtrTy, PtrTy, Type::getInt64Ty(C), PtrTy}, false);
  // This pass runs after devirtualization/optimization and before statepoints
  // in both optimizer PMs and the LTO backend. Do not retrofit already-rewritten
  // input, or invent an out-slot ABI for a nonzero alloca address space.
  if (M.getDataLayout().getAllocaAddrSpace() != 0)
    return false;
  for (Instruction &I : instructions(F))
    if (auto *II = dyn_cast<IntrinsicInst>(&I))
      if (II->getIntrinsicID() == Intrinsic::experimental_gc_statepoint ||
          II->getIntrinsicID() == Intrinsic::experimental_gc_relocate)
        return false;

  // Never reuse a declaration whose attributes claim the out-slot is unwritten.
  Function *Fused = nullptr;
  if (GlobalValue *GV = M.getNamedValue("CJ_MCC_GetMTableAndOuterTI")) {
    Fused = dyn_cast<Function>(GV);
    if (!Fused || !Fused->isDeclaration() ||
        Fused->getFunctionType() != FTy ||
        Fused->getCallingConv() != CallingConv::C ||
        !Fused->hasFnAttribute("cj-runtime") ||
        !Fused->hasFnAttribute("gc-leaf-function"))
      return false;
    for (Attribute A : Fused->getAttributes().getFnAttrs()) {
      // RuntimeLowering transfers the fused intrinsic's implicit nounwind.
      // This is the existing runtime's unwind contract, not a memory effect:
      // it does not license treating the new out-slot as unwritten.
      if (A.hasAttribute(Attribute::NoUnwind))
        continue;
      if (!A.isStringAttribute() ||
          (A.getKindAsString() != "cj-runtime" &&
           A.getKindAsString() != "gc-leaf-function"))
        return false;
    }
    if (Fused->getAttributes().hasRetAttrs())
      return false;
    for (unsigned I = 0; I != 4; ++I)
      if (Fused->getAttributes().hasParamAttrs(I))
        return false;
  }

  bool Changed = false;
  for (BasicBlock &BB : F) {
    for (auto It = BB.begin(); It != BB.end();) {
      auto *Outer = dyn_cast<CallInst>(&*It++);
      if (!Outer || !isPlainMetadataCall(*Outer, "CJ_MCC_GetMethodOuterTI", OTy))
        continue;
      auto *Index = dyn_cast<ConstantInt>(Outer->getArgOperand(2));
      if (!Index || Index->isNegative())
        continue;
      CallInst *Table = nullptr;
      SmallVector<LoadInst *, 4> Loads;
      for (Instruction *I = Outer->getPrevNode(); I; I = I->getPrevNode()) {
        if (isa<DbgInfoIntrinsic>(I))
          continue;
        if (auto *CI = dyn_cast<CallInst>(I)) {
          if (isPlainMetadataCall(*CI, "CJ_MCC_GetMTable", MTy))
            Table = CI;
          break;
        }
        if (auto *LI = dyn_cast<LoadInst>(I)) {
          Loads.push_back(LI);
          continue;
        }
        if (I->mayReadOrWriteMemory() || I->mayHaveSideEffects() ||
            !isSafeToSpeculativelyExecute(I))
          break;
      }
      if (!Table || Table->getArgOperand(0) != Outer->getArgOperand(0) ||
          Table->getArgOperand(1) != Outer->getArgOperand(1) ||
          llvm::any_of(Loads, [&](LoadInst *LI) {
            return !isMTableSlotLoad(*LI, *Table, *Index);
          }))
        continue;
      // Do not match explicit undef/poison. Unannotated frontend loads/args
      // can still contain undef bits in LLVM's model: freeze each common input
      // once below, refining the two legacy uses to the same choice. A defined
      // runtime execution requires live, initialized TypeInfo objects (both
      // entry points dereference them), so poison inputs are already UB. This
      // does not freeze a result or assume two different SSA values are equal.
      if (isa<UndefValue>(Table->getArgOperand(0)) ||
          isa<UndefValue>(Table->getArgOperand(1)))
        continue;

      if (!Fused)
        Fused = M.declareCJRuntimeFunc("CJ_MCC_GetMTableAndOuterTI", FTy, true,
                                      false);
      IRBuilder<> Entry(&*F.getEntryBlock().getFirstInsertionPt());
      AllocaInst *Slot = Entry.CreateAlloca(PtrTy, nullptr, "mtable.outer.ti");
      IRBuilder<> B(Table);
      auto WellDefined = [&](Value *V) {
        return isGuaranteedNotToBeUndefOrPoison(V)
                   ? V
                   : B.CreateFreeze(V, "mtable.input");
      };
      auto *Pair = B.CreateCall(Fused, {WellDefined(Table->getArgOperand(0)),
                                       WellDefined(Table->getArgOperand(1)),
                                       Index, Slot});
      Pair->setDebugLoc(Table->getDebugLoc());
      // No attributes are copied: the fused function writes Slot and may take
      // the original initialization fallback. The two legacy declarations'
      // readnone/speculatable attributes do not describe it.
      Table->replaceAllUsesWith(Pair);
      IRBuilder<> OB(Outer);
      auto *OuterTI = OB.CreateLoad(PtrTy, Slot, "mtable.outer");
      OuterTI->setDebugLoc(Outer->getDebugLoc());
      Outer->replaceAllUsesWith(OuterTI);
      Outer->eraseFromParent();
      Table->eraseFromParent();
      Changed = true;
    }
  }
  return Changed;
}

static bool hasStatepointOrRelocate(Function &F) {
  for (Instruction &I : instructions(F)) {
    if (auto *CB = dyn_cast<CallBase>(&I)) {
      if (CB->getIntrinsicID() == Intrinsic::experimental_gc_statepoint ||
          CB->getIntrinsicID() == Intrinsic::experimental_gc_relocate)
        return true;
    }
  }
  return false;
}

static uint64_t getExtensionDefFlagOffset(Module &M, bool &Valid) {
  Valid = false;
  LLVMContext &C = M.getContext();
  const DataLayout &DL = M.getDataLayout();
  StructType *ExtTy = getCJExtensionDefLayout(C);
  if (!ExtTy->isSized() || ExtTy->getNumElements() <= ET_FLAG ||
      !ExtTy->getElementType(ET_FLAG)->isIntegerTy(8))
    return 0;
  Valid = true;
  return DL.getStructLayout(ExtTy)->getElementOffset(ET_FLAG);
}

// Inline ExtensionData::IsFuncTableUpdated() (ExtensionData.h:57-61,
// CompilerCalls.cpp:2419-2424) after devirtualization and loop hoisting:
//   if ((__atomic_load_n(&extensionData->flag, __ATOMIC_ACQUIRE) & 0x6) != 0x6)
//     CJ_MCC_UpdateVMT(ti, itf, extensionData);
// The acquire load pairs with ExtensionData::SetFuncTableUpdated()'s release
// store so the subsequent funcTable load observes the published table.
static bool inlineUpdateVMTFastPath(Function &F) {
  if (!EnableCJInlineUpdateVMT)
    return false;
  Module &M = *F.getParent();
  const DataLayout &DL = M.getDataLayout();
  const Triple TT(M.getTargetTriple());
  if (DL.getPointerSize() != 8 || TT.isArch32Bit() || TT.isWasm())
    return false;

  bool FlagOffsetValid = false;
  uint64_t FlagOffset = getExtensionDefFlagOffset(M, FlagOffsetValid);
  if (!FlagOffsetValid)
    return false;

  LLVMContext &C = F.getContext();
  Type *Int8PtrTy = PointerType::get(C, 0);
  SmallVector<CallInst *, 8> Candidates;
  for (Instruction &I : instructions(F)) {
    auto *CI = dyn_cast<CallInst>(&I);
    if (!CI || CI->isMustTailCall() || CI->isConvergent())
      continue;
    Function *Callee = CI->getCalledFunction();
    if (!Callee || Callee->getName() != "CJ_MCC_UpdateVMT" ||
        !Callee->isDeclaration() || !Callee->hasFnAttribute("cj-runtime") ||
        !Callee->hasFnAttribute("gc-leaf-function"))
      continue;
    if (CI->arg_size() != 3 || !CI->getType()->isVoidTy())
      continue;
    Value *ExtData = CI->getArgOperand(2);
    if (ExtData->getType() != Int8PtrTy || isa<UndefValue>(ExtData) ||
        isa<ConstantPointerNull>(ExtData))
      continue;
    Candidates.push_back(CI);
  }
  if (Candidates.empty())
    return false;

  constexpr uint8_t UpdatedFlagMask = 0x06; // bits 1&2 == 11: updated already
  for (CallInst *CI : Candidates) {
    IRBuilder<> B(CI);
    B.SetCurrentDebugLocation(CI->getDebugLoc());
    Value *ExtData = CI->getArgOperand(2);
    Value *FlagPtr = B.CreateInBoundsGEP(B.getInt8Ty(), ExtData,
                                         B.getInt64(FlagOffset), "vmt.flag.ptr");
    LoadInst *Flag = B.CreateLoad(B.getInt8Ty(), FlagPtr, "vmt.flag");
    Flag->setAtomic(AtomicOrdering::Acquire);
    Flag->setAlignment(Align(1));
    Value *Bits =
        B.CreateAnd(Flag, B.getInt8(UpdatedFlagMask), "vmt.flag.bits");
    Value *NeedUpdate = B.CreateICmpNE(Bits, B.getInt8(UpdatedFlagMask),
                                       "vmt.need.update");
    Instruction *SlowTerm = SplitBlockAndInsertIfThen(
        NeedUpdate, CI, /*Unreachable=*/false,
        MDBuilder(C).createBranchWeights(1, 1000));
    SlowTerm->getParent()->setName("vmt.slow");
    CI->getParent()->setName("vmt.cont");
    CI->moveBefore(SlowTerm->getIterator());
    CI->addFnAttr(Attribute::Cold);
  }
  return true;
}

// Inline the exact-pointer-match fast path of CJ_MCC_IsSubType
// (CompilerCalls.cpp:2000-2007) after devirtualization:
//   if (ti == superTI && superTI != nullptr) return true;
//   return CJ_MCC_IsSubType(ti, superTI);
// Never short-circuit ti != superTI to false: distinct TypeInfo pointers across
// DSOs can still share a UUID (generateLocalAliasForTIMetadata), and Nothing is
// a subtype of every type.
static bool inlineIsSubTypeFastPath(Function &F) {
  if (!EnableCJInlineIsSubType)
    return false;
  Module &M = *F.getParent();
  const Triple TT(M.getTargetTriple());
  if (TT.isWasm())
    return false;

  LLVMContext &C = F.getContext();
  const DataLayout &DL = M.getDataLayout();
  Type *Int8PtrTy = PointerType::get(C, 0);
  SmallVector<CallInst *, 8> Candidates;
  for (Instruction &I : instructions(F)) {
    auto *CI = dyn_cast<CallInst>(&I);
    if (!CI || CI->isMustTailCall() || CI->isConvergent() || CI->use_empty())
      continue;
    Function *Callee = CI->getCalledFunction();
    if (!Callee || Callee->getName() != "CJ_MCC_IsSubType" ||
        !Callee->isDeclaration() || !Callee->hasFnAttribute("cj-runtime") ||
        !Callee->hasFnAttribute("gc-leaf-function"))
      continue;
    if (CI->arg_size() != 2 || !CI->getType()->isIntegerTy(1))
      continue;
    Value *TI = CI->getArgOperand(0);
    Value *SuperTI = CI->getArgOperand(1);
    if (TI->getType() != Int8PtrTy || SuperTI->getType() != Int8PtrTy ||
        isa<UndefValue>(TI) || isa<UndefValue>(SuperTI) ||
        isa<ConstantPointerNull>(TI) || isa<ConstantPointerNull>(SuperTI))
      continue;
    Candidates.push_back(CI);
  }
  if (Candidates.empty())
    return false;

  for (CallInst *CI : Candidates) {
    Value *TI = CI->getArgOperand(0);
    Value *SuperTI = CI->getArgOperand(1);
    const bool SameOperand = (TI == SuperTI);
    // Only treat SuperTI as non-null when it cannot be undef or poison:
    // freeze(poison) may evaluate to null even if isKnownNonZero(SuperTI) holds
    // (e.g., nonnull without noundef, load !nonnull, or gep inbounds).
    const bool SuperNonNull =
        isGuaranteedNotToBeUndefOrPoison(SuperTI) && isKnownNonZero(SuperTI, DL);
    if (SameOperand && SuperNonNull) {
      CI->replaceAllUsesWith(ConstantInt::getTrue(C));
      CI->eraseFromParent();
      continue;
    }

    IRBuilder<> B(CI);
    B.SetCurrentDebugLocation(CI->getDebugLoc());
    if (SameOperand) {
      if (!isGuaranteedNotToBeUndefOrPoison(TI)) {
        TI = B.CreateFreeze(TI, "subtype.ti");
        CI->setArgOperand(0, TI);
        CI->setArgOperand(1, TI);
        CI->removeParamAttr(0, Attribute::NonNull);
        CI->removeParamAttr(1, Attribute::NonNull);
      }
      SuperTI = TI;
    } else {
      if (!isGuaranteedNotToBeUndefOrPoison(TI)) {
        TI = B.CreateFreeze(TI, "subtype.ti");
        CI->setArgOperand(0, TI);
        CI->removeParamAttr(0, Attribute::NonNull);
      }
      if (!isGuaranteedNotToBeUndefOrPoison(SuperTI)) {
        SuperTI = B.CreateFreeze(SuperTI, "subtype.super");
        CI->setArgOperand(1, SuperTI);
        CI->removeParamAttr(1, Attribute::NonNull);
      }
    }

    Value *NeedSlow = nullptr;
    if (SameOperand) {
      NeedSlow = B.CreateICmpEQ(
          SuperTI, ConstantPointerNull::get(cast<PointerType>(SuperTI->getType())),
          "subtype.super.null");
    } else {
      NeedSlow = B.CreateICmpNE(TI, SuperTI, "subtype.ne");
      if (!SuperNonNull) {
        Value *SuperNull = B.CreateICmpEQ(
            SuperTI,
            ConstantPointerNull::get(cast<PointerType>(SuperTI->getType())),
            "subtype.super.null");
        NeedSlow = B.CreateOr(NeedSlow, SuperNull, "subtype.need.slow");
      }
    }

    BasicBlock *OrigBB = CI->getParent();
    auto *BI = dyn_cast_or_null<CondBrInst>(CI->getNextNode());
    if (CI->hasOneUse() && !CI->isUsedByMetadata() && BI &&
        BI->getCondition() == CI &&
        BI->getSuccessor(0) != BI->getSuccessor(1)) {
      BasicBlock *TrueBB = BI->getSuccessor(0);
      BasicBlock *FalseBB = BI->getSuccessor(1);
      BasicBlock *SlowBB =
          BasicBlock::Create(C, "subtype.slow", &F, OrigBB->getNextNode());
      CI->moveBefore(*SlowBB, SlowBB->end());
      BI->moveBefore(*SlowBB, SlowBB->end());
      B.SetInsertPoint(OrigBB);
      CondBrInst *FastBr = B.CreateCondBr(NeedSlow, SlowBB, TrueBB);
      FastBr->setMetadata(LLVMContext::MD_prof,
                          MDBuilder(C).createBranchWeights(1, 8));
      for (PHINode &PN : TrueBB->phis())
        PN.addIncoming(PN.getIncomingValueForBlock(OrigBB), SlowBB);
      FalseBB->replacePhiUsesWith(OrigBB, SlowBB);
      continue;
    }

    Instruction *SlowTerm = SplitBlockAndInsertIfThen(
        NeedSlow, CI, /*Unreachable=*/false,
        MDBuilder(C).createBranchWeights(1, 8));
    BasicBlock *SlowBB = SlowTerm->getParent();
    BasicBlock *ContBB = CI->getParent();
    SlowBB->setName("subtype.slow");
    ContBB->setName("subtype.cont");
    CI->moveBefore(SlowTerm->getIterator());

    PHINode *Res =
        PHINode::Create(B.getInt1Ty(), 2, "subtype.res", ContBB->begin());
    Res->setDebugLoc(CI->getDebugLoc());
    CI->replaceAllUsesWith(Res);
    Res->addIncoming(ConstantInt::getTrue(C), OrigBB);
    Res->addIncoming(CI, SlowBB);
  }
  return true;
}

namespace {
constexpr uint32_t MaxTIGOTArgs = 4;

struct TIGOTKey {
  const GlobalValue *TT = nullptr;
  uint32_t NumArgs = 0;
  std::array<const GlobalValue *, MaxTIGOTArgs> Args = {
      nullptr, nullptr, nullptr, nullptr};

  bool operator==(const TIGOTKey &Other) const {
    return TT == Other.TT && NumArgs == Other.NumArgs && Args == Other.Args;
  }
};

struct TIGOTKeyInfo {
  static TIGOTKey getEmptyKey() {
    TIGOTKey K;
    K.NumArgs = ~0u;
    return K;
  }
  static TIGOTKey getTombstoneKey() {
    TIGOTKey K;
    K.NumArgs = ~0u - 1u;
    return K;
  }
  static unsigned getHashValue(const TIGOTKey &K) {
    return static_cast<unsigned>(
        hash_combine(K.TT, K.NumArgs, K.Args[0], K.Args[1], K.Args[2],
                     K.Args[3]));
  }
  static bool isEqual(const TIGOTKey &LHS, const TIGOTKey &RHS) {
    return LHS == RHS;
  }
};

using TIGOTCellMap = DenseMap<TIGOTKey, GlobalVariable *, TIGOTKeyInfo>;
} // namespace

static const GlobalValue *canonicalizeTIGlobal(const Value *V) {
  if (!V)
    return nullptr;
  V = V->stripPointerCasts();
  if (auto *GA = dyn_cast<GlobalAlias>(V)) {
    if (const GlobalObject *Obj = GA->getAliaseeObject())
      V = Obj;
  }
  if (isa<GlobalVariable, GlobalAlias>(V))
    return cast<GlobalValue>(V);
  return nullptr;
}

// Extract a link-time constant pointer argument (GlobalVariable/GlobalAlias or
// null) occupying the 8-byte slot at RelOff within constant C.
static std::optional<const GlobalValue *>
extractConstArgPtrAtOffset(const Constant *C, uint64_t RelOff,
                           const DataLayout &DL) {
  constexpr uint64_t PtrSize = 8;
  if (!C || isa<UndefValue, PoisonValue>(C))
    return std::nullopt;
  Type *Ty = C->getType();
  if (!Ty->isSized())
    return std::nullopt;
  uint64_t Size = DL.getTypeStoreSize(Ty).getFixedValue();
  if (RelOff + PtrSize > Size)
    return std::nullopt;

  if (isa<ConstantAggregateZero>(C))
    return nullptr;
  if (RelOff == 0 && Size == PtrSize) {
    if (isa<ConstantPointerNull>(C))
      return nullptr;
    if (auto *CI = dyn_cast<ConstantInt>(C)) {
      if (CI->isZero())
        return nullptr;
      return std::nullopt;
    }
    if (Ty->isPointerTy()) {
      if (const GlobalValue *GV = canonicalizeTIGlobal(C))
        return GV;
      return std::nullopt;
    }
  }
  if (auto *CA = dyn_cast<ConstantArray>(C)) {
    Type *ElemTy = CA->getType()->getElementType();
    uint64_t ElemStride = DL.getTypeAllocSize(ElemTy).getFixedValue();
    if (ElemStride == 0)
      return std::nullopt;
    uint64_t Idx = RelOff / ElemStride;
    if (Idx >= CA->getNumOperands())
      return std::nullopt;
    return extractConstArgPtrAtOffset(CA->getOperand(Idx),
                                      RelOff - Idx * ElemStride, DL);
  }
  if (auto *CS = dyn_cast<ConstantStruct>(C)) {
    const StructLayout *SL = DL.getStructLayout(CS->getType());
    unsigned Idx = SL->getElementContainingOffset(RelOff);
    uint64_t ElemOff = SL->getElementOffset(Idx);
    return extractConstArgPtrAtOffset(CS->getOperand(Idx), RelOff - ElemOff,
                                      DL);
  }
  if (auto *CDS = dyn_cast<ConstantDataSequential>(C)) {
    if (CDS->isNullValue())
      return nullptr;
    return std::nullopt;
  }
  return std::nullopt;
}

static uint64_t hashTIGOTKeyDeterministic(const TIGOTKey &Key) {
  auto MixStr = [](uint64_t H, StringRef S) {
    for (unsigned char Ch : S) {
      H ^= Ch;
      H *= 1099511628211ULL;
    }
    H ^= 0xffULL;
    H *= 1099511628211ULL;
    return H;
  };
  uint64_t H = 14695981039346656037ULL;
  H = MixStr(H, Key.TT ? Key.TT->getName() : StringRef("<null>"));
  H ^= Key.NumArgs;
  H *= 1099511628211ULL;
  for (uint32_t I = 0; I != Key.NumArgs; ++I) {
    H = MixStr(H, Key.Args[I] ? Key.Args[I]->getName() : StringRef("<null>"));
  }
  return H;
}

static GlobalVariable *getOrCreateTIGOTCell(Module &M, const TIGOTKey &Key,
                                            TIGOTCellMap &Cells) {
  auto It = Cells.find(Key);
  if (It != Cells.end())
    return It->second;
  Type *PtrTy = PointerType::get(M.getContext(), 0);
  std::string BaseName =
      "__cj_tigot_" + utohexstr(hashTIGOTKeyDeterministic(Key), /*Lower=*/true);
  auto *Cell = new GlobalVariable(M, PtrTy, /*isConstant=*/false,
                                  GlobalValue::InternalLinkage,
                                  ConstantPointerNull::get(PtrTy), BaseName);
  Cell->setAlignment(Align(8));
  Cell->setUnnamedAddr(GlobalValue::UnnamedAddr::Global);
  Cells.try_emplace(Key, Cell);
  ++NumTIGOTCells;
  return Cell;
}

// Cache constant-key CJ_MCC_GetOrCreateTypeInfo(TT, n, ArgsPtr) calls in
// module-private lazy GOT cells (acquire load fast path, cold release-store
// slow path) and CSE dominating duplicates with identical constant keys.
// Soundness:
//  - Canonical TypeInfos for constant GlobalValue templates + constant
//    GlobalValue/null arguments are immutable for the lifetime of the module
//    holding the internal GOT cell.
//  - Skip native-interface-fn callbacks so recursive timBuildNewTypeInfo
//    layout queries never publish an unfinished TypeInfo shell.
//  - Benign first-call concurrent double-init writes the identical canonical
//    pointer; acquire/release ordering publishes the initialized TypeInfo.
static bool cacheConstantTypeInfoCalls(Function &F, TIGOTCellMap &Cells) {
  if (!EnableCJTIGOTCache && !EnableCJMetaCSE)
    return false;
  if (F.hasFnAttribute("native-interface-fn"))
    return false;

  Module &M = *F.getParent();
  const DataLayout &DL = M.getDataLayout();
  const Triple TT(M.getTargetTriple());
  if (DL.getPointerSize() != 8 || DL.getAllocaAddrSpace() != 0 ||
      TT.isArch32Bit() || TT.isWasm())
    return false;

  LLVMContext &C = F.getContext();
  Type *PtrTy = PointerType::get(C, 0);
  auto *GTy =
      FunctionType::get(PtrTy, {PtrTy, Type::getInt32Ty(C), PtrTy}, false);

  struct WriteRecord {
    int64_t Offset = 0;
    uint64_t Size = 0;
    Instruction *Inst = nullptr;
    bool UnknownRange = false;
  };

  struct TIQueryKey {
    const Value *TT = nullptr;
    uint32_t NumArgs = 0;
    std::array<const Value *, MaxTIGOTArgs> Args = {
        nullptr, nullptr, nullptr, nullptr};

    bool operator==(const TIQueryKey &Other) const {
      return TT == Other.TT && NumArgs == Other.NumArgs && Args == Other.Args;
    }
  };

  struct TIQueryKeyInfo {
    static TIQueryKey getEmptyKey() {
      TIQueryKey K;
      K.NumArgs = ~0u;
      return K;
    }
    static TIQueryKey getTombstoneKey() {
      TIQueryKey K;
      K.NumArgs = ~0u - 1u;
      return K;
    }
    static unsigned getHashValue(const TIQueryKey &K) {
      return static_cast<unsigned>(
          hash_combine(K.TT, K.NumArgs, K.Args[0], K.Args[1], K.Args[2],
                       K.Args[3]));
    }
    static bool isEqual(const TIQueryKey &LHS, const TIQueryKey &RHS) {
      return LHS == RHS;
    }
  };

  struct Candidate {
    CallInst *CI = nullptr;
    TIQueryKey QueryKey;
    TIGOTKey GOTKey;
    bool IsAllConstant = false;
    SmallVector<StoreInst *, 4> SinkableStores;
    bool CanSinkStores = false;
    unsigned DFSNumIn = 0;
    unsigned InstOrder = 0;
  };

  std::optional<DominatorTree> DT;
  auto getDT = [&]() -> DominatorTree & {
    if (!DT) {
      DT.emplace(F);
      DT->updateDFSNumbers();
    }
    return *DT;
  };

  auto NormalizeSlotValue = [&](const Value *V, bool &IsConst,
                                const GlobalValue *&ConstGV) -> const Value * {
    IsConst = false;
    ConstGV = nullptr;
    if (!V || isa<UndefValue, PoisonValue>(V))
      return nullptr;
    V = V->stripPointerCasts();
    if (isa<ConstantPointerNull>(V)) {
      IsConst = true;
      ConstGV = nullptr;
      return ConstantPointerNull::get(cast<PointerType>(PtrTy));
    }
    if (auto *CI = dyn_cast<ConstantInt>(V)) {
      if (CI->getBitWidth() == 64 && CI->isZero()) {
        IsConst = true;
        ConstGV = nullptr;
        return ConstantPointerNull::get(cast<PointerType>(PtrTy));
      }
      return nullptr;
    }
    if (const GlobalValue *GV = canonicalizeTIGlobal(V)) {
      IsConst = true;
      ConstGV = GV;
      return GV;
    }
    if (V->getType()->isPointerTy())
      return V;
    return nullptr;
  };

  auto ExtractFromWrite = [&](const WriteRecord &W, int64_t SlotOff,
                              bool &IsConst,
                              const GlobalValue *&ConstGV) -> const Value * {
    constexpr uint64_t PtrSize = 8;
    IsConst = false;
    ConstGV = nullptr;
    if (W.UnknownRange || SlotOff < W.Offset ||
        uint64_t(SlotOff - W.Offset) + PtrSize > W.Size)
      return nullptr;
    uint64_t RelOff = static_cast<uint64_t>(SlotOff - W.Offset);
    if (auto *SI = dyn_cast<StoreInst>(W.Inst)) {
      Value *Val = SI->getValueOperand();
      if (RelOff == 0 && W.Size == PtrSize)
        return NormalizeSlotValue(Val, IsConst, ConstGV);
      if (auto *ValC = dyn_cast<Constant>(Val)) {
        auto Elem = extractConstArgPtrAtOffset(ValC, RelOff, DL);
        if (!Elem)
          return nullptr;
        IsConst = true;
        ConstGV = *Elem;
        return *Elem ? static_cast<const Value *>(*Elem)
                     : ConstantPointerNull::get(cast<PointerType>(PtrTy));
      }
      return nullptr;
    }
    if (auto *MCI = dyn_cast<MemCpyInst>(W.Inst)) {
      int64_t SrcBaseOff = 0;
      Value *SrcBase =
          GetPointerBaseWithConstantOffset(MCI->getRawSource(), SrcBaseOff, DL);
      auto *SrcGV = dyn_cast_or_null<GlobalVariable>(SrcBase);
      if (!SrcGV || !SrcGV->isConstant() || !SrcGV->hasDefinitiveInitializer() ||
          SrcBaseOff < 0)
        return nullptr;
      auto Elem = extractConstArgPtrAtOffset(
          SrcGV->getInitializer(), static_cast<uint64_t>(SrcBaseOff) + RelOff,
          DL);
      if (!Elem)
        return nullptr;
      IsConst = true;
      ConstGV = *Elem;
      return *Elem ? static_cast<const Value *>(*Elem)
                   : ConstantPointerNull::get(cast<PointerType>(PtrTy));
    }
    return nullptr;
  };

  auto WriteOverlapsSlot = [](const WriteRecord &W, int64_t SlotOff) -> bool {
    constexpr uint64_t PtrSize = 8;
    if (W.UnknownRange)
      return true;
    int64_t SlotEnd = SlotOff + static_cast<int64_t>(PtrSize);
    if (SlotEnd <= W.Offset)
      return false;
    uint64_t WEnd =
        (W.Size > static_cast<uint64_t>(INT64_MAX - W.Offset))
            ? static_cast<uint64_t>(INT64_MAX)
            : static_cast<uint64_t>(W.Offset) + W.Size;
    return static_cast<uint64_t>(SlotOff) < WEnd;
  };

  SmallVector<Candidate, 8> Candidates;
  for (BasicBlock &BB : F) {
    unsigned InstOrder = 0;
    for (Instruction &I : BB) {
      ++InstOrder;
      auto *CI = dyn_cast<CallInst>(&I);
      if (!CI || CI->isConvergent() || CI->use_empty() ||
          !isPlainMetadataCall(*CI, "CJ_MCC_GetOrCreateTypeInfo", GTy))
        continue;
      Function *Callee = CI->getCalledFunction();
      if (!Callee || Callee->isInterposable())
        continue;

      Value *RawTT = CI->getArgOperand(0);
      if (isa<UndefValue, PoisonValue>(RawTT))
        continue;
      const GlobalValue *TTGV = canonicalizeTIGlobal(RawTT);
      const Value *NormTT = TTGV ? static_cast<const Value *>(TTGV)
                                 : RawTT->stripPointerCasts();

      auto *NumArgsCI = dyn_cast<ConstantInt>(CI->getArgOperand(1));
      if (!NumArgsCI || NumArgsCI->isNegative())
        continue;
      uint64_t N64 = NumArgsCI->getZExtValue();
      if (N64 < 1 || N64 > MaxTIGOTArgs)
        continue;
      uint32_t N = static_cast<uint32_t>(N64);

      Value *ArgsPtr = CI->getArgOperand(2);
      int64_t BaseOff = 0;
      Value *Base = GetPointerBaseWithConstantOffset(ArgsPtr, BaseOff, DL);
      if (!Base || BaseOff < 0)
        continue;

      TIQueryKey QKey;
      QKey.TT = NormTT;
      QKey.NumArgs = N;
      TIGOTKey GKey;
      GKey.TT = TTGV;
      GKey.NumArgs = N;
      bool AllConst = (TTGV != nullptr);

      // Case 1: ArgsPtr points directly into a constant GlobalVariable.
      if (auto *ArgsGV = dyn_cast<GlobalVariable>(Base)) {
        if (!ArgsGV->isConstant() || !ArgsGV->hasDefinitiveInitializer())
          continue;
        bool Valid = true;
        for (uint32_t K = 0; K != N; ++K) {
          auto Elem = extractConstArgPtrAtOffset(
              ArgsGV->getInitializer(),
              static_cast<uint64_t>(BaseOff) + uint64_t(K) * 8, DL);
          if (!Elem) {
            Valid = false;
            break;
          }
          GKey.Args[K] = *Elem;
          QKey.Args[K] = *Elem ? static_cast<const Value *>(*Elem)
                               : ConstantPointerNull::get(
                                     cast<PointerType>(PtrTy));
        }
        if (Valid) {
          Candidate Cand;
          Cand.CI = CI;
          Cand.QueryKey = QKey;
          Cand.GOTKey = GKey;
          Cand.IsAllConstant = AllConst;
          Cand.InstOrder = InstOrder;
          Candidates.push_back(std::move(Cand));
        }
        continue;
      }

      // Case 2: ArgsPtr points into a non-escaping static local alloca.
      auto *AI = dyn_cast<AllocaInst>(Base);
      if (!AI || !AI->isStaticAlloca())
        continue;
      std::optional<TypeSize> AllocSz = AI->getAllocationSize(DL);
      if (!AllocSz || AllocSz->isScalable() ||
          static_cast<uint64_t>(BaseOff) + uint64_t(N) * 8 >
              AllocSz->getFixedValue())
        continue;

      // Prove AI never escapes and collect the complete set of writes and
      // lifetime markers touching AI.
      SmallVector<std::pair<Value *, int64_t>, 8> Work;
      SmallPtrSet<Value *, 8> Visited;
      SmallDenseMap<Instruction *, WriteRecord, 8> Writes;
      SmallVector<IntrinsicInst *, 4> Lifetimes;
      bool EscapesOrUnknown = false;
      bool HasOtherReader = false;
      unsigned GetOrCreateUsers = 0;

      Work.emplace_back(AI, 0);
      Visited.insert(AI);
      while (!Work.empty() && !EscapesOrUnknown) {
        auto [Ptr, Off] = Work.pop_back_val();
        for (User *U : Ptr->users()) {
          auto *UI = dyn_cast<Instruction>(U);
          if (!UI) {
            EscapesOrUnknown = true;
            break;
          }
          if (isa<BitCastInst>(UI)) {
            if (Visited.insert(UI).second)
              Work.emplace_back(UI, Off);
            continue;
          }
          if (auto *GEP = dyn_cast<GetElementPtrInst>(UI)) {
            if (GEP->getPointerOperand() != Ptr) {
              EscapesOrUnknown = true;
              break;
            }
            APInt GOff(DL.getIndexTypeSizeInBits(GEP->getType()), 0);
            if (!GEP->accumulateConstantOffset(DL, GOff)) {
              EscapesOrUnknown = true;
              break;
            }
            int64_t NewOff = Off + GOff.getSExtValue();
            if (NewOff < 0) {
              EscapesOrUnknown = true;
              break;
            }
            if (Visited.insert(GEP).second)
              Work.emplace_back(GEP, NewOff);
            continue;
          }
          if (auto *SI = dyn_cast<StoreInst>(UI)) {
            if (!SI->isSimple() || SI->getValueOperand() == Ptr ||
                SI->getPointerOperand() != Ptr) {
              EscapesOrUnknown = true;
              break;
            }
            TypeSize StoreSz = DL.getTypeStoreSize(SI->getValueOperand()->getType());
            if (StoreSz.isScalable()) {
              EscapesOrUnknown = true;
              break;
            }
            Writes[SI] = WriteRecord{Off, StoreSz.getFixedValue(), SI, false};
            continue;
          }
          if (auto *LI = dyn_cast<LoadInst>(UI)) {
            if (LI->getPointerOperand() != Ptr) {
              EscapesOrUnknown = true;
              break;
            }
            HasOtherReader = true;
            continue;
          }
          if (auto *MI = dyn_cast<MemIntrinsic>(UI)) {
            if (MI->isVolatile()) {
              EscapesOrUnknown = true;
              break;
            }
            if (MI->getRawDest() == Ptr) {
              if (auto *LenCI = dyn_cast<ConstantInt>(MI->getLength());
                  LenCI && !LenCI->isNegative()) {
                Writes[MI] = WriteRecord{Off, LenCI->getZExtValue(), MI, false};
              } else {
                Writes[MI] = WriteRecord{Off, 0, MI, true};
              }
            }
            if (auto *MTI = dyn_cast<MemTransferInst>(MI);
                MTI && MTI->getRawSource() == Ptr) {
              HasOtherReader = true;
            }
            continue;
          }
          if (auto *II = dyn_cast<IntrinsicInst>(UI)) {
            if (II->isLifetimeStartOrEnd()) {
              Lifetimes.push_back(II);
              continue;
            }
            if (isa<DbgInfoIntrinsic>(II))
              continue;
            EscapesOrUnknown = true;
            break;
          }
          if (auto *Call = dyn_cast<CallInst>(UI)) {
            if (isPlainMetadataCall(*Call, "CJ_MCC_GetOrCreateTypeInfo", GTy) &&
                Call->getArgOperand(0) != Ptr &&
                Call->getArgOperand(2) == Ptr) {
              ++GetOrCreateUsers;
              continue;
            }
            EscapesOrUnknown = true;
            break;
          }
          EscapesOrUnknown = true;
          break;
        }
      }
      if (EscapesOrUnknown || Writes.empty())
        continue;

      SmallPtrSet<Instruction *, 4> LifetimeSet(Lifetimes.begin(),
                                                Lifetimes.end());
      std::array<bool, MaxTIGOTArgs> Found = {false, false, false, false};
      unsigned Remaining = N;
      bool Failed = false;

      // Step 1: exact backward scan inside CI's basic block.
      for (Instruction *Cur = CI->getPrevNode();
           Cur && Remaining > 0 && !Failed; Cur = Cur->getPrevNode()) {
        if (LifetimeSet.contains(Cur)) {
          Failed = true;
          break;
        }
        auto WIt = Writes.find(Cur);
        if (WIt == Writes.end())
          continue;
        const WriteRecord &W = WIt->second;
        for (uint32_t K = 0; K != N; ++K) {
          if (Found[K])
            continue;
          int64_t SlotOff = BaseOff + static_cast<int64_t>(K) * 8;
          if (!WriteOverlapsSlot(W, SlotOff))
            continue;
          bool SlotConst = false;
          const GlobalValue *SlotGV = nullptr;
          const Value *SlotVal = ExtractFromWrite(W, SlotOff, SlotConst, SlotGV);
          if (!SlotVal) {
            Failed = true;
            break;
          }
          QKey.Args[K] = SlotVal;
          GKey.Args[K] = SlotGV;
          AllConst &= SlotConst;
          Found[K] = true;
          --Remaining;
        }
      }
      if (Failed)
        continue;

      // Step 2: cross-block fallback when a slot was initialized in a
      // dominating block with no other overlapping writes anywhere in F.
      if (Remaining > 0) {
        DominatorTree &DomT = getDT();
        for (uint32_t K = 0; K != N && !Failed; ++K) {
          if (Found[K])
            continue;
          int64_t SlotOff = BaseOff + static_cast<int64_t>(K) * 8;
          const WriteRecord *UniqueW = nullptr;
          for (const auto &Entry : Writes) {
            if (!WriteOverlapsSlot(Entry.second, SlotOff))
              continue;
            if (UniqueW) {
              Failed = true;
              break;
            }
            UniqueW = &Entry.second;
          }
          if (Failed || !UniqueW || !DomT.dominates(UniqueW->Inst, CI)) {
            Failed = true;
            break;
          }
          for (IntrinsicInst *L : Lifetimes) {
            if (L->getIntrinsicID() == Intrinsic::lifetime_start) {
              if (L->getParent() != UniqueW->Inst->getParent() ||
                  !L->comesBefore(UniqueW->Inst) ||
                  isPotentiallyReachable(UniqueW->Inst, L, nullptr, &DomT)) {
                Failed = true;
                break;
              }
            } else {
              if (isPotentiallyReachable(L, CI, nullptr, &DomT)) {
                Failed = true;
                break;
              }
            }
          }
          if (Failed)
            break;
          bool SlotConst = false;
          const GlobalValue *SlotGV = nullptr;
          const Value *SlotVal =
              ExtractFromWrite(*UniqueW, SlotOff, SlotConst, SlotGV);
          if (!SlotVal) {
            Failed = true;
            break;
          }
          QKey.Args[K] = SlotVal;
          GKey.Args[K] = SlotGV;
          AllConst &= SlotConst;
          Found[K] = true;
          --Remaining;
        }
      }
      if (Failed || Remaining > 0)
        continue;

      Candidate Cand;
      Cand.CI = CI;
      Cand.QueryKey = QKey;
      Cand.GOTKey = GKey;
      Cand.IsAllConstant = AllConst;
      Cand.InstOrder = InstOrder;

      // If AI is read solely by this single CI and every write to AI is a
      // StoreInst in CI's basic block preceding CI, those stores can be sunk
      // into the cold slow block (or dropped if CI is CSE'd away).
      if (!HasOtherReader && GetOrCreateUsers == 1) {
        bool AllLocalStoresBeforeCI = true;
        for (const auto &Entry : Writes) {
          auto *SI = dyn_cast<StoreInst>(Entry.first);
          if (!SI || SI->getParent() != &BB || !SI->comesBefore(CI)) {
            AllLocalStoresBeforeCI = false;
            break;
          }
        }
        if (AllLocalStoresBeforeCI) {
          for (Instruction &Scan : BB) {
            if (&Scan == CI)
              break;
            if (auto *SI = dyn_cast<StoreInst>(&Scan))
              if (Writes.contains(SI))
                Cand.SinkableStores.push_back(SI);
          }
          Cand.CanSinkStores = !Cand.SinkableStores.empty();
        }
      }
      Candidates.push_back(std::move(Cand));
    }
  }

  if (Candidates.empty())
    return false;

  // Order candidates deterministically in dominator-tree pre-order so any
  // dominating duplicate is visited before every dominated call.
  DominatorTree &DomT = getDT();
  SmallVector<Candidate, 8> Reachable;
  Reachable.reserve(Candidates.size());
  for (Candidate &Cand : Candidates) {
    DomTreeNode *Node = DomT.getNode(Cand.CI->getParent());
    if (!Node)
      continue;
    Cand.DFSNumIn = Node->getDFSNumIn();
    Reachable.push_back(std::move(Cand));
  }
  if (Reachable.empty())
    return false;

  llvm::sort(Reachable, [](const Candidate &A, const Candidate &B) {
    if (A.DFSNumIn != B.DFSNumIn)
      return A.DFSNumIn < B.DFSNumIn;
    return A.InstOrder < B.InstOrder;
  });

  // On x86_64 GNU/Linux ELF, ElfUnloadQuiescence::RetainsNativeImages pins
  // images so canonical TypeInfos stay live across the entire function. On
  // other targets, restrict dynamic-arg CSE to same-block spans without
  // intervening arbitrary calls or synchronizing instructions.
  const bool RetainsImages =
      (TT.getArch() == Triple::x86_64 && TT.isOSLinux() &&
       TT.getEnvironment() == Triple::GNU && TT.isOSBinFormatELF());

  auto HasInterveningBarrierInBB = [&](CallInst *Prev, CallInst *Cur) -> bool {
    if (Prev->getParent() != Cur->getParent())
      return true;
    for (Instruction *I = Prev->getNextNode(); I && I != Cur;
         I = I->getNextNode()) {
      if (I->isAtomic() || I->isVolatile() || isa<FenceInst>(I))
        return true;
      auto *CB = dyn_cast<CallBase>(I);
      if (!CB)
        continue;
      auto *C = dyn_cast<CallInst>(CB);
      if (!C)
        return true;
      if (isa<DbgInfoIntrinsic>(C) || isInlineLeafIntrinsic(*C) ||
          isPlainMetadataCall(*C, "CJ_MCC_GetOrCreateTypeInfo", GTy))
        continue;
      Function *Callee = C->getCalledFunction();
      if (Callee && Callee->isDeclaration() &&
          Callee->hasFnAttribute("cj-runtime") &&
          Callee->hasFnAttribute("gc-leaf-function")) {
        StringRef Name = Callee->getName();
        if (Name == "CJ_MCC_GetMethodOuterTI" || Name == "CJ_MCC_GetMTable" ||
            Name == "CJ_MCC_GetMTableAndOuterTI" ||
            Name == "CJ_MCC_IsSubType" || Name == "CJ_MCC_UpdateVMT")
          continue;
      }
      return true;
    }
    return false;
  };

  bool Changed = false;
  SmallVector<Candidate, 8> Kept;
  if (EnableCJMetaCSE && Reachable.size() > 1) {
    DenseMap<TIQueryKey, SmallVector<CallInst *, 2>, TIQueryKeyInfo> DomByKey;
    DenseMap<const Value *, const Value *> Replaced;
    for (Candidate &Cand : Reachable) {
      if (const Value *R = Replaced.lookup(Cand.QueryKey.TT))
        Cand.QueryKey.TT = R;
      for (uint32_t K = 0; K != Cand.QueryKey.NumArgs; ++K)
        if (const Value *R = Replaced.lookup(Cand.QueryKey.Args[K]))
          Cand.QueryKey.Args[K] = R;

      CallInst *DomHit = nullptr;
      auto It = DomByKey.find(Cand.QueryKey);
      if (It != DomByKey.end()) {
        for (CallInst *Prev : It->second) {
          if (!DomT.dominates(Prev, Cand.CI))
            continue;
          if (Cand.IsAllConstant || RetainsImages ||
              !HasInterveningBarrierInBB(Prev, Cand.CI)) {
            DomHit = Prev;
            break;
          }
        }
      }
      if (DomHit) {
        Replaced[Cand.CI] = DomHit;
        Cand.CI->replaceAllUsesWith(DomHit);
        Cand.CI->eraseFromParent();
        if (Cand.CanSinkStores) {
          for (StoreInst *SI : Cand.SinkableStores)
            SI->eraseFromParent();
        }
        ++NumTIGOTCallsCSEd;
        Changed = true;
        continue;
      }
      DomByKey[Cand.QueryKey].push_back(Cand.CI);
      Kept.push_back(std::move(Cand));
    }
  } else {
    Kept = std::move(Reachable);
  }

  if (!EnableCJTIGOTCache)
    return Changed;

  for (Candidate &Cand : Kept) {
    if (!Cand.IsAllConstant)
      continue;
    CallInst *CI = Cand.CI;
    GlobalVariable *Cell = getOrCreateTIGOTCell(M, Cand.GOTKey, Cells);
    BasicBlock *OrigBB = CI->getParent();

    IRBuilder<> B(CI);
    B.SetCurrentDebugLocation(CI->getDebugLoc());
    LoadInst *Cached = B.CreateLoad(PtrTy, Cell, "ti.got.cached");
    Cached->setAtomic(AtomicOrdering::Acquire);
    Cached->setAlignment(Align(8));
    Value *Miss = B.CreateICmpEQ(
        Cached, ConstantPointerNull::get(cast<PointerType>(PtrTy)),
        "ti.got.miss");

    Instruction *SlowTerm = SplitBlockAndInsertIfThen(
        Miss, CI, /*Unreachable=*/false,
        MDBuilder(C).createBranchWeights(1, 1000));
    BasicBlock *SlowBB = SlowTerm->getParent();
    BasicBlock *ContBB = CI->getParent();
    SlowBB->setName("ti.got.slow");
    ContBB->setName("ti.got.cont");

    CI->moveBefore(SlowTerm->getIterator());
    CI->addFnAttr(Attribute::Cold);
    CI->setTailCallKind(CallInst::TCK_None);

    if (Cand.CanSinkStores) {
      for (StoreInst *SI : Cand.SinkableStores) {
        if (SI->getParent() != OrigBB)
          continue;
        Value *PtrOp = SI->getPointerOperand();
        if (auto *AddrInst = dyn_cast<Instruction>(PtrOp)) {
          if ((isa<GetElementPtrInst, BitCastInst>(AddrInst)) &&
              AddrInst->getParent() == OrigBB && AddrInst->hasOneUse())
            AddrInst->moveBefore(CI->getIterator());
        }
        SI->moveBefore(CI->getIterator());
      }
    }

    IRBuilder<> SB(SlowTerm);
    SB.SetCurrentDebugLocation(CI->getDebugLoc());
    StoreInst *Pub = SB.CreateStore(CI, Cell);
    Pub->setAtomic(AtomicOrdering::Release);
    Pub->setAlignment(Align(8));

    PHINode *Res =
        PHINode::Create(PtrTy, 2, "ti.got.res", ContBB->begin());
    Res->setDebugLoc(CI->getDebugLoc());
    CI->replaceAllUsesWith(Res);
    // Restore CI as the stored value in Pub after RAUW redirected it.
    Pub->setOperand(0, CI);
    Res->addIncoming(Cached, OrigBB);
    Res->addIncoming(CI, SlowBB);

    ++NumTIGOTHitsCached;
    Changed = true;
  }
  return Changed;
}

static bool runOnFunction(Function &F, unsigned OptLevel, bool OptForSize,
                          TIGOTCellMap &TIGOTCells) {
  if (F.isDeclaration() || F.empty() || !F.hasCangjieGC() || F.hasOptNone())
    return false;

  // Examine CJ memsets before lowering erases their intrinsic identity.
  bool Changed = !CangjieJIT && deadAllocaElimination(F);
  Changed |= lowerCJIntrinsics(F);
  if (CangjieJIT)
    return Changed;

  Changed |= foldSelfMethodOuterTI(F);
  Changed |= cseIntraBlockMetadataCalls(F);
  Changed |= fuseResidualMTableOuterTIPairs(F);
  Changed |= markfastCall(F);
  Changed |= markInObjectBarrierGEPs(F);
  Changed |= replaceInvalidAddrpaceCast(F);

  if (!CangjieLTOPreOpt && OptLevel >= 2 && !OptForSize && !F.hasOptSize() &&
      !F.hasMinSize() && !hasStatepointOrRelocate(F)) {
    Changed |= cacheConstantTypeInfoCalls(F, TIGOTCells);
    Changed |= inlineUpdateVMTFastPath(F);
    Changed |= inlineIsSubTypeFastPath(F);
  }
  return Changed;
}

// Cangjie CodeGen emits every public type's TypeInfo global ("*.ti") and
// TypeTemplate global ("*.tt") with ExternalLinkage and default visibility,
// because other packages may reference them by name (cross-package generic
// instantiation, reflection). In a shared-library link, lld therefore treats
// these symbols as preemptible, and every pointer to them inside a constant
// initializer (.cjmetadata type-info fields arrays, super-type fields,
// extension records, ...) becomes an ABS64 dynamic relocation; code taking
// their address (cjc passes ti to runtime calls like GCNew as a bitcast
// ConstantExpr) goes through the GOT.
//
// Most of those references are *intra-module*: a library's own metadata
// pointing at its own ti. For those, preemption is pure overhead: the
// runtime never interposes ti symbols and compares type identity by UUID,
// not by pointer. This function rewrites such intra-module constant
// references to go through an internal alias of the same global:
//
//   @pkg:Foo.ti     = global %TypeInfo { ..., %TypeInfo* @pkg:Bar.ti, ... }
//   @alias_pkg:Foo.ti = internal alias %TypeInfo, %TypeInfo* @pkg:Foo.ti
//
// A reference to a non-preemptible (internal) alias is resolved by lld into
// R_*_RELATIVE (RELR-packable) instead of a 24-byte ABS64/GLOB_DAT entry,
// and code references bind locally (direct adrp+add / lea instead of a GOT
// load). The original "*.ti" global keeps ExternalLinkage and stays
// exported; only intra-module references stop participating in preemption.
//
// On ELF, --cj-local-alias=false limits this processing to StaticGenericTI
// array operands via generateAliasForStaticGI.
static cl::opt<bool>
    EnableCJLocalAlias("cj-local-alias", cl::init(true), cl::Hidden,
                       cl::desc("Rewrite intra-module ti/tt references via "
                                "local aliases. When disabled on ELF, fall "
                                "back to the legacy StaticGenericTI-only "
                                "aliasing."));

// Cangjie type metadata globals identified by their semantic metadata
// attributes rather than symbol suffixes.
static bool isTIMetadataGlobal(const GlobalVariable &gv) {
  return gv.isCJTypeInfo() || gv.isCJTypeTemplate() ||
         gv.isCJStaticGenericTI() || gv.isCJReflectGeneticTI();
}

// Process StaticGenericTI array operands on Mach-O and on ELF when
// module-wide aliasing is disabled.
static bool generateAliasForStaticGI(Module &M) {
  const bool IsELF = Triple(M.getTargetTriple()).isOSBinFormatELF();
  bool Changed = false;
  for (GlobalVariable &GV : M.globals()) {

    if (GV.isCJStaticGenericTI()) {
      assert(GV.hasInitializer() && "StaticGenericTI has no Initializer!");

      Constant *C = GV.getInitializer();

      SmallVector<Constant *, 16> NewOperands;
      for (unsigned Idx = 0; Idx < C->getNumOperands(); Idx++) {
        auto *TI = dyn_cast<GlobalVariable>(C->getOperand(Idx));
        if (!TI) {
          NewOperands.push_back(cast<Constant>(C->getOperand(Idx)));
          continue;
        }

        // Keep COMDAT references on the prevailing symbol. On ELF, protected
        // visibility allows the table's relative offsets to resolve locally.
        if (TI->hasComdat()) {
          if (IsELF && !TI->hasLocalLinkage() && TI->hasDefaultVisibility() &&
              !TI->isDeclarationForLinker() && TI->hasInitializer()) {
            TI->setVisibility(GlobalValue::ProtectedVisibility);
            Changed = true;
          }
          NewOperands.push_back(TI);
          continue;
        }

        // Keep FullLTO static-library definitions before checking whether the
        // aliasee is emitted.
        if (TI->hasAvailableExternallyLinkage() && TI->hasInitializer())
          TI->setLinkage(GlobalValue::InternalLinkage);

        // This includes extern_weak declarations and non-prevailing ThinLTO
        // definitions removed by ElimAvailExtern.
        if (TI->hasExternalLinkage() || TI->isDeclarationForLinker() ||
            !TI->hasInitializer()) {
          NewOperands.push_back(TI);
          continue;
        }

        std::string AliasName = "alias_" + TI->getName().str();
        auto *Alias = GlobalAlias::create(
            TI->getValueType(), TI->getType()->getPointerAddressSpace(),
            GlobalValue::PrivateLinkage, AliasName, TI, &M);

        NewOperands.push_back(Alias);
        Changed = true;
      }

      ArrayType *ArrayTy = cast<ArrayType>(C->getType());
      Constant *NewInit = ConstantArray::get(ArrayTy, NewOperands);
      GV.setInitializer(NewInit);
    }
  }
  return Changed;
}

static bool generateLocalAliasForTIMetadata(Module &M) {
  bool changed = false;
  for (GlobalVariable &gv : M.globals()) {
    if (!isTIMetadataGlobal(gv))
      continue;
    // FullLTO: a ti whose prevailing definition lives in a static library is
    // marked available_externally here. ElimAvailExtern keeps the body (it
    // is referenced by the StaticGenericTI array), but the symbol would not
    // be emitted; upgrade to internal so the local definition is kept and
    // binds locally. No alias is needed once the symbol itself is internal.
    // When this function is gated off (--cj-local-alias=false), the legacy
    // generateAliasForStaticGI path performs the same upgrade for the
    // StaticGenericTI array operands.
    if (gv.hasAvailableExternallyLinkage() && gv.hasInitializer()) {
      gv.setLinkage(GlobalValue::InternalLinkage);
      changed = true;
      continue;
    }
    if (gv.isDeclarationForLinker() || !gv.hasInitializer() ||
        !gv.hasDefaultVisibility() ||
        !(gv.hasExternalLinkage() || gv.hasWeakODRLinkage() ||
          gv.hasLinkOnceODRLinkage()))
      continue;

    // ELF resolves a protected reference locally while keeping the symbol
    // exported. The linker can then bind the metadata table's relative offsets
    // to the prevailing definition even if it discards a duplicate group.
    if (gv.hasComdat()) {
      gv.setVisibility(GlobalValue::ProtectedVisibility);
      changed = true;
      continue;
    }
    if (gv.isDSOLocal())
      continue;

    // A local alias can keep a non-COMDAT ODR definition alive even when
    // another DSO exports it. Cangjie type identity is UUID-based.
    // Every remaining user is rewritten below (the alias is bit-identical
    // to its aliasee), except GlobalAlias users: the new alias would
    // otherwise be repointed to itself, and an old alias from a previous
    // run would form an alias chain. If only aliases are left (e.g. a
    // second run of this pass), there is nothing to do.
    if (llvm::none_of(gv.users(),
                      [](const User *u) { return !isa<GlobalAlias>(u); }))
      continue;

    auto *alias = GlobalAlias::create(gv.getValueType(), gv.getAddressSpace(),
                                      GlobalValue::InternalLinkage,
                                      "alias_" + gv.getName(), &gv, &M);
    ++NumLocalAliases;

    // Note that gv.users() sees a nested constant reference through its
    // outermost ConstantExpr/aggregate; replaceUsesWithIf lets RAUW rebuild
    // those constants (via Constant::handleOperandChange), so nesting depth
    // is not a concern.
    unsigned rewritten = 0;
    gv.replaceUsesWithIf(alias, [&rewritten](Use &u) {
      if (isa<GlobalAlias>(u.getUser()))
        return false;
      ++rewritten;
      return true;
    });
    NumUsesRewritten += rewritten;
    changed = true;
  }
  return changed;
}

// A closure used as a key extractor can be as small as a single primitive
// field load. Guard the actual function pointer, so callers can still pass
// arbitrary closures with the same signature. Do this before placing polls:
// the direct arm no longer provides a call safepoint.
static bool promoteLoopGetters(Module &M) {
  DenseMap<FunctionType *, Function *> Getters;
  for (Function &F : M) {
    if (!F.hasLocalLinkage() || !F.hasCangjieGC() || F.size() != 1 ||
        F.arg_size() != 3 || F.isVarArg() || F.hasOptNone() ||
        F.isConvergent() || F.hasFnAttribute(Attribute::NoInline) ||
        !(F.getReturnType()->isIntegerTy() ||
          F.getReturnType()->isFloatingPointTy()) ||
        F.getEntryBlock().size() != 3)
      continue;
    // Unary managed closure ABI: environment, object, outer type info.
    if (!F.getArg(0)->getType()->isPointerTy() ||
        F.getArg(0)->getType()->getPointerAddressSpace() != 1 ||
        !F.getArg(2)->getType()->isPointerTy() ||
        F.getArg(2)->getType()->getPointerAddressSpace() != 0)
      continue;
    auto *GEP = dyn_cast<GetElementPtrInst>(&F.getEntryBlock().front());
    auto *Ret = dyn_cast<ReturnInst>(F.getEntryBlock().getTerminator());
    auto *Load = Ret ? dyn_cast<LoadInst>(Ret->getReturnValue()) : nullptr;
    if (!GEP || GEP->getPointerAddressSpace() != 1 ||
        GEP->getPointerOperand() != F.getArg(1) ||
        !GEP->hasAllConstantIndices() || !Load || !Load->isSimple() ||
        Load->getPointerOperand() != GEP || !F.hasAddressTaken())
      continue;
    // Without a profile, skip signatures with competing getters.
    auto Entry = Getters.try_emplace(F.getFunctionType(), &F);
    if (!Entry.second)
      Entry.first->second = nullptr;
  }
  if (Getters.empty())
    return false;

  SmallVector<std::pair<CallInst *, Function *>, 8> Calls;
  for (Function &F : M) {
    if (F.isDeclaration() || !F.hasCangjieGC() || F.hasOptNone())
      continue;
    std::optional<DominatorTree> DT;
    std::optional<LoopInfo> LI;
    for (Instruction &I : instructions(F)) {
      auto *Call = dyn_cast<CallInst>(&I);
      if (!Call || !Call->isIndirectCall() || Call->isMustTailCall() ||
          Call->isConvergent() || Call->cannotDuplicate() ||
          Call->hasOperandBundles() || Call->isNoInline())
        continue;
      Function *Getter = Getters.lookup(Call->getFunctionType());
      auto *Load = dyn_cast<LoadInst>(Call->getCalledOperand());
      if (!Getter || !Load || !Load->isSimple() ||
          Load->getType() != Getter->getType() ||
          Call->getCallingConv() != Getter->getCallingConv() ||
          !isLegalToPromote(*Call, Getter))
        continue;
      auto *Field = dyn_cast<GetElementPtrInst>(Load->getPointerOperand());
      if (!Field || Field->getPointerOperand() != Call->getArgOperand(0) ||
          !Field->hasAllConstantIndices())
        continue;
      if (!LI) {
        DT.emplace(F);
        LI.emplace(*DT);
      }
      if (LI->getLoopFor(Call->getParent()))
        Calls.emplace_back(Call, Getter);
    }
  }
  for (auto &Site : Calls) {
    InlineFunctionInfo IFI;
    auto *Weights = MDBuilder(M.getContext()).createBranchWeights(10, 1);
    CallBase &Direct =
        promoteCallWithIfThenElse(*Site.first, Site.second, Weights);
    InlineFunction(Direct, IFI);
  }
  return !Calls.empty();
}

static bool processCangjieIR(Module &M, unsigned OptLevel, bool OptForSize) {
  bool Changed = false;

  // Lower @llvm.cj.vfe.info intrinsic calls to their first argument (identity).
  // This intrinsic is used to carry VFE metadata through optimization passes
  // and must be removed before codegen.
  if (Function *VFEInfoFn = M.getFunction("llvm.cj.vfe.info")) {
    SmallVector<CallInst *, 16> ToRemove;
    for (User *U : VFEInfoFn->users()) {
      if (auto *CI = dyn_cast<CallInst>(U))
        ToRemove.push_back(CI);
    }
    for (auto *CI : ToRemove) {
      CI->replaceAllUsesWith(CI->getArgOperand(0));
      CI->eraseFromParent();
    }
    if (!ToRemove.empty())
      Changed = true;
  }

  llvm::Triple T(M.getTargetTriple());
  if (T.isOSBinFormatELF() && EnableCJLocalAlias) {
    Changed |= generateLocalAliasForTIMetadata(M);
  } else if (!T.isOSWindows() && !T.isWasm()) {
    // wasm32 links statically with no symbol interposition, so TypeInfo
    // references already bind locally; WasmObjectWriter also cannot emit a
    // private alias to a data symbol. (FullLTO is not supported on wasm.)
    // Limit aliasing to StaticGenericTI array operands on these targets and
    // when --cj-local-alias=false on ELF.
    Changed |= generateAliasForStaticGI(M);
  }

  if (!CangjieJIT && OptLevel >= 2)
    Changed |= promoteLoopGetters(M);
  TIGOTCellMap TIGOTCells;
  for (Function &F : M) {
    Changed |= runOnFunction(F, OptLevel, OptForSize, TIGOTCells);
  }
  // Complete all call-producing rewrites before proving leaves. Inserting a
  // stack check earlier would hide every managed call chain from the proof.
  Changed |= inferGCLeaves(M, OptLevel);
  if (!CangjieJIT)
    for (Function &F : M)
      if (!F.isDeclaration() && F.hasCangjieGC() && !F.hasOptNone())
        Changed |= insertStackCheck(F);
  return Changed;
}

PreservedAnalyses CJSpecificOpt::run(Module &M, ModuleAnalysisManager &) const {
  if (processCangjieIR(M, OptLevel, OptForSize)) {
    return PreservedAnalyses::none();
  }
  return PreservedAnalyses::all();
}

// The legacy pass manager entry points were part of the in-tree LLVM build.
// The out-of-tree plugin exposes the new pass manager implementation below.
#if 0
namespace {
class CJMemsetLoweringLegacyPass : public ModulePass {
public:
  static char ID;

  CJMemsetLoweringLegacyPass() : ModulePass(ID) {
    initializeCJMemsetLoweringLegacyPassPass(*PassRegistry::getPassRegistry());
  }

  bool runOnModule(Module &M) override {
    // cj.memset is overloaded on its destination pointer. Visit the users
    // of its declarations so already-lowered modules incur no IR body scan.
    // Legalization is also required for direct llc input with optnone.
    bool Changed = false;
    for (Function &F : M) {
      if (F.getIntrinsicID() != Intrinsic::cj_memset)
        continue;
      for (Use &U : make_early_inc_range(F.uses())) {
        auto *CI = dyn_cast<IntrinsicInst>(U.getUser());
        if (!CI || !CI->isCallee(&U))
          continue;
        lowerCJMemset(CI);
        Changed = true;
      }
    }
    return Changed;
  }
};

class CangjieSpecificOptLegacyPass : public ModulePass {
public:
  static char ID;
  unsigned OptLevel;
  bool OptForSize;

  explicit CangjieSpecificOptLegacyPass(unsigned OptLevel = 0,
                                        bool OptForSize = false)
      : ModulePass(ID), OptLevel(OptLevel), OptForSize(OptForSize) {
    initializeCangjieSpecificOptLegacyPassPass(
        *PassRegistry::getPassRegistry());
  }
  ~CangjieSpecificOptLegacyPass() = default;

  bool runOnModule(Module &M) override {
    return processCangjieIR(M, OptLevel, OptForSize);
  }
};
} // namespace

char CangjieSpecificOptLegacyPass::ID = 0;

ModulePass *llvm::createCangjieSpecificOptLegacyPass(unsigned OptLevel,
                                                     bool OptForSize) {
  return new CangjieSpecificOptLegacyPass(OptLevel, OptForSize);
}

INITIALIZE_PASS(CangjieSpecificOptLegacyPass, "cj-specific-opt",
                "Cangjie Specific Optimize", false, false)

char CJMemsetLoweringLegacyPass::ID = 0;

ModulePass *llvm::createCJMemsetLoweringLegacyPass() {
  return new CJMemsetLoweringLegacyPass();
}

INITIALIZE_PASS(CJMemsetLoweringLegacyPass, "cj-memset-lowering",
                "Cangjie memset lowering", false, false)
#endif
