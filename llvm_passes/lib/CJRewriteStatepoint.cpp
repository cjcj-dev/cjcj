//===- CJRewriteStatepoint.cpp - Make Cangjie GC relocations explicit -----===//
//
// Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
// See https://llvm.org/LICENSE.txt for license information.
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
//
//===----------------------------------------------------------------------===//
//
// Rewrite call/invoke instructions so as to make potential relocations
// performed by the cangjie garbage collector explicit in the IR.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJRewriteStatepoint.h"
#include "cjcj/CJSupport.h"

#include "llvm/ADT/ArrayRef.h"
#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/DenseSet.h"
#include "llvm/ADT/MapVector.h"
#include "llvm/ADT/STLExtras.h"
#include "llvm/ADT/SetVector.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/ADT/StringRef.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/ADT/iterator_range.h"
#include "llvm/Analysis/DomTreeUpdater.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/Analysis/TargetTransformInfo.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/Argument.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/AttributeMask.h"
#include "llvm/IR/BasicBlock.h"
#include "llvm/IR/CallingConv.h"
#include "llvm/IR/Constant.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DataLayout.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/InstrTypes.h"
#include "llvm/IR/Instruction.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/IR/Metadata.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/IR/Statepoint.h"
#include "llvm/IR/Type.h"
#include "llvm/IR/User.h"
#include "llvm/IR/Value.h"
#include "llvm/IR/ValueHandle.h"
#include "llvm/InitializePasses.h"
#include "llvm/Pass.h"
#include "llvm/Support/Casting.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Support/Compiler.h"
#include "llvm/Support/Debug.h"
#include "llvm/Support/ErrorHandling.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/Transforms/Scalar.h"
#include "cjcj/Transforms/Scalar/CJGCLiveAnalysis.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include "llvm/Transforms/Utils/Local.h"
#include "llvm/Transforms/Utils/PromoteMemToReg.h"
#include <cassert>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <string>
#include <utility>
#include <vector>

#define DEBUG_TYPE "cj-rewrite-statepoint"

using namespace llvm;

// Print out the base pointers for debugging
static cl::opt<bool> PrintBasePointers("cj-spp-print-base-pointers", cl::Hidden,
                                       cl::init(false));

static cl::opt<bool>
    DisableCJRewrite("disable-cj-rewrite-statepoint", cl::init(false),
                     cl::desc("Do not run CJRewriteStatepoint"));
// Cost threshold measuring when it is profitable to rematerialize value instead
// of relocating it
static cl::opt<unsigned>
    RematerializationThreshold("cj-spp-rematerialization-threshold", cl::Hidden,
                               cl::init(6));

static cl::opt<bool> RematDerivedAtUses("remat-derived-at-uses", cl::Hidden,
                                        cl::init(true));

static cl::opt<bool> RejectUnregisteredSRetArgument(
    "cj-spp-reject-unregistered-sret-arg", cl::Hidden, cl::init(false),
    cl::desc("Reject Cangjie calls whose reference-bearing sret argument is "
             "not a registered root"));

static cl::opt<unsigned> StructContainGCFieldThreshold(
    "large-struct-size-threshold", cl::Hidden, cl::init(1024),
    cl::desc("In the struct live analysis, if the gcfield of the struct "
             "exceeds this value, the struct SSA is used for analysis."));

/// The IR fed into CJRewriteStatepoint may have had attributes and metadata
/// implying dereferenceability that are no longer valid/correct after
/// CJRewriteStatepoint has run. This is because semantically, after
/// CJRewriteStatepoint runs, all calls to gc.statepoint "free" the entire
/// heap. stripNonValidData (conservatively) restores correctness by erasing
/// all attributes in the module that externally imply dereferenceability.
/// Similar reasoning also applies to the noalias attributes and metadata.
/// gc.statepoint can touch the entire heap including noalias objects.
/// Apart from attributes and metadata, we also remove instructions that imply
/// constant physical memory: llvm.invariant.start.
static void stripNonValidData(Module &M);

static bool shouldRewriteStatepointsIn(Function &F);

static bool rewriteCJThrowException(Module &M);

static bool deleteUnusedBlackHole(Module &M);

PreservedAnalyses CJRewriteStatepoint::run(Module &M,
                                           ModuleAnalysisManager &AM) {
  if (DisableCJRewrite) {
    return PreservedAnalyses::all();
  }
  // WebAssembly has no machine stack walk and no statepoint lowering: roots on
  // wasm come from the shadow root stack instead (CJ wasm runtime), so no
  // statepoints/polls are placed for wasm modules.
  if (Triple(M.getTargetTriple()).isWasm())
    return PreservedAnalyses::all();
  Metadata *MD = M.getModuleFlag("HasRewrittenStatepoint");
  if (MD != nullptr)
    report_fatal_error("Module has done CJRewriteStatepoint before!");

  bool Changed = false;
  auto &FAM = AM.getResult<FunctionAnalysisManagerModuleProxy>(M).getManager();
  for (Function &F : M) {
    // Nothing to do for declarations.
    if (F.isDeclaration() || F.empty())
      continue;

    // Policy choice says not to rewrite - the most common reason is that we're
    // compiling code without a GCStrategy.
    if (!shouldRewriteStatepointsIn(F))
      continue;

    auto &DT = FAM.getResult<DominatorTreeAnalysis>(F);
    auto &TTI = FAM.getResult<TargetIRAnalysis>(F);
    auto &TLI = FAM.getResult<TargetLibraryAnalysis>(F);
    Changed |= runOnFunction(F, DT, TTI, TLI);
  }

  M.addModuleFlag(Module::Warning, "HasRewrittenStatepoint", true);

  Changed |= rewriteCJThrowException(M);
  Changed |= deleteUnusedBlackHole(M);

  if (!Changed)
    return PreservedAnalyses::all();

  // stripNonValidData asserts that shouldRewriteStatepointsIn
  // returns true for at least one function in the module.  Since at least
  // one function changed, we know that the precondition is satisfied.
  stripNonValidData(M);

  PreservedAnalyses PA;
  PA.preserve<TargetIRAnalysis>();
  PA.preserve<TargetLibraryAnalysis>();
  return PA;
}

namespace {

class CJRewriteStatepointLegacyPass : public ModulePass {
  CJRewriteStatepoint Impl;

public:
  static char ID; // Pass identification, replacement for typeid
  unsigned OptLevel;

  explicit CJRewriteStatepointLegacyPass(unsigned OptLevel = 0)
      : ModulePass(ID), Impl(OptLevel), OptLevel(OptLevel) {
  }

  bool runOnModule(Module &M) override {
    if (DisableCJRewrite)
      return false;
    // See CJRewriteStatepoint::run.
    if (Triple(M.getTargetTriple()).isWasm())
      return false;
    Metadata *MD = M.getModuleFlag("HasRewrittenStatepoint");
    if (MD != nullptr)
      report_fatal_error("Module has done CJRewriteStatepoint before!");

    bool Changed = false;
    for (Function &F : M) {
      // Nothing to do for declarations.
      if (F.isDeclaration() || F.empty())
        continue;

      // Policy choice says not to rewrite - the most common reason is that
      // we're compiling code without a GCStrategy.
      if (!shouldRewriteStatepointsIn(F))
        continue;

      TargetTransformInfo &TTI =
          getAnalysis<TargetTransformInfoWrapperPass>().getTTI(F);
      const TargetLibraryInfo &TLI =
          getAnalysis<TargetLibraryInfoWrapperPass>().getTLI(F);
      auto &DT = getAnalysis<DominatorTreeWrapperPass>(F).getDomTree();

      Changed |= Impl.runOnFunction(F, DT, TTI, TLI);
    }

    M.addModuleFlag(Module::Warning, "HasRewrittenStatepoint", true);

    if (!Changed)
      return false;

    // stripNonValidData asserts that shouldRewriteStatepointsIn
    // returns true for at least one function in the module.  Since at least
    // one function changed, we know that the precondition is satisfied.
    stripNonValidData(M);
    return true;
  }

  void getAnalysisUsage(AnalysisUsage &AU) const override {
    // We add and rewrite a bunch of instructions, but don't really do much
    // else.  We could in theory preserve a lot more analyses here.
    AU.addRequired<DominatorTreeWrapperPass>();
    AU.addRequired<TargetTransformInfoWrapperPass>();
    AU.addRequired<TargetLibraryInfoWrapperPass>();
  }
};

} // end anonymous namespace

namespace {

// The type of the internal cache used inside the findBasePointers family
// of functions.  From the callers perspective, this is an opaque type and
// should not be inspected.
//
// In the actual implementation this caches two relations:
// - The base relation itself (i.e. this pointer is based on that one)
// - The base defining value relation (i.e. before base_phi insertion)
// Generally, after the execution of a full findBasePointer call, only the
// base relation will remain.  Internally, we add a mixture of the two
// types, then update all the second type to the first type
using DefiningValueMapTy = MapVector<Value *, Value *>;
using IsKnownBaseMapTy = MapVector<Value *, bool>;

struct RematerizlizationCandidateRecord {
  // Chain from derived pointer to base.
  SmallVector<Instruction *, 3> ChainToBase;
  // Original base.
  Value *RootOfChain;
  // Cost of chain.
  InstructionCost Cost;
};

using RematCandTy = MapVector<Value *, RematerizlizationCandidateRecord>;
} // end anonymous namespace

char CJRewriteStatepointLegacyPass::ID = 0;

static bool isAddrspaceCastToGCPointer(Value *V, Value *Def) {
  if (!isGCPointerType(V->getType())) {
    return false;
  }
  PointerType *ValTy = cast<PointerType>(V->getType());
  PointerType *DefTy = cast<PointerType>(Def->getType());
  if (ValTy->getAddressSpace() == DefTy->getAddressSpace()) {
    return false;
  }

  assert(DefTy->getAddressSpace() == 0 && ValTy->getAddressSpace() == 1 &&
         "unsupported addrspacecast type");
  return true;
}

// Return the name of the value suffixed with the provided value, or if the
// value didn't have a name, the default value specified.
static std::string suffixed_name_or(Value *V, StringRef Suffix,
                                    StringRef DefaultName) {
  return V->hasName() ? (V->getName() + Suffix).str() : DefaultName.str();
}

/// Returns true if V is a known base.
static bool isKnownBase(Value *V, const IsKnownBaseMapTy &KnownBases);

/// Caches the IsKnownBase flag for a value and asserts that it wasn't present
/// in the cache before.
static void setKnownBase(Value *V, bool IsKnownBase,
                         IsKnownBaseMapTy &KnownBases);

static Value *findBaseDefiningValue(Value *I, DefiningValueMapTy &Cache,
                                    IsKnownBaseMapTy &KnownBases);

/// Return a base defining value for the 'Index' element of the given vector
/// instruction 'I'.  If Index is null, returns a BDV for the entire vector
/// 'I'.  As an optimization, this method will try to determine when the
/// element is known to already be a base pointer.  If this can be established,
/// the second value in the returned pair will be true.  Note that either a
/// vector or a pointer typed value can be returned.  For the former, the
/// vector returned is a BDV (and possibly a base) of the entire vector 'I'.
/// If the later, the return pointer is a BDV (or possibly a base) for the
/// particular element in 'I'.
static Value *findBaseDefiningValueOfVector(Value *I, DefiningValueMapTy &Cache,
                                            IsKnownBaseMapTy &KnownBases) {
  // Each case parallels findBaseDefiningValue below, see that code for
  // detailed motivation.

  auto Cached = Cache.find(I);
  if (Cached != Cache.end())
    return Cached->second;

  if (isa<Argument>(I)) {
    // An incoming argument to the function is a base pointer
    Cache[I] = I;
    setKnownBase(I, /* IsKnownBase */ true, KnownBases);
    return I;
  }

  if (isa<Constant>(I)) {
    // Base of constant vector consists only of constant null pointers.
    // For reasoning see similar case inside 'findBaseDefiningValue' function.
    auto *CAZ = ConstantAggregateZero::get(I->getType());
    Cache[I] = CAZ;
    setKnownBase(CAZ, /* IsKnownBase */ true, KnownBases);
    return CAZ;
  }

  if (isa<LoadInst>(I)) {
    Cache[I] = I;
    setKnownBase(I, /* IsKnownBase */ true, KnownBases);
    return I;
  }

  if (isa<InsertElementInst>(I)) {
    // We don't know whether this vector contains entirely base pointers or
    // not.  To be conservatively correct, we treat it as a BDV and will
    // duplicate code as needed to construct a parallel vector of bases.
    Cache[I] = I;
    setKnownBase(I, /* IsKnownBase */ false, KnownBases);
    return I;
  }

  if (isa<ShuffleVectorInst>(I)) {
    // We don't know whether this vector contains entirely base pointers or
    // not.  To be conservatively correct, we treat it as a BDV and will
    // duplicate code as needed to construct a parallel vector of bases.
    // TODO: There a number of local optimizations which could be applied here
    // for particular sufflevector patterns.
    Cache[I] = I;
    setKnownBase(I, /* IsKnownBase */ false, KnownBases);
    return I;
  }

  // The behavior of getelementptr instructions is the same for vector and
  // non-vector data types.
  if (auto *GEP = dyn_cast<GetElementPtrInst>(I)) {
    auto *BDV =
        findBaseDefiningValue(GEP->getPointerOperand(), Cache, KnownBases);
    Cache[GEP] = BDV;
    return BDV;
  }

  // The behavior of freeze instructions is the same for vector and
  // non-vector data types.
  if (auto *Freeze = dyn_cast<FreezeInst>(I)) {
    auto *BDV = findBaseDefiningValue(Freeze->getOperand(0), Cache, KnownBases);
    Cache[Freeze] = BDV;
    return BDV;
  }

  // If the pointer comes through a bitcast of a vector of pointers to
  // a vector of another type of pointer, then look through the bitcast
  if (auto *BC = dyn_cast<BitCastInst>(I)) {
    auto *BDV = findBaseDefiningValue(BC->getOperand(0), Cache, KnownBases);
    Cache[BC] = BDV;
    return BDV;
  }

  // We assume that functions in the source language only return base
  // pointers.  This should probably be generalized via attributes to support
  // both source language and internal functions.
  if (isa<CallInst>(I) || isa<InvokeInst>(I)) {
    Cache[I] = I;
    setKnownBase(I, /* IsKnownBase */ true, KnownBases);
    return I;
  }

  // A PHI or Select is a base defining value.  The outer findBasePointer
  // algorithm is responsible for constructing a base value for this BDV.
  assert((isa<SelectInst>(I) || isa<PHINode>(I)) &&
         "unknown vector instruction - no base found for vector element");
  Cache[I] = I;
  setKnownBase(I, /* IsKnownBase */ false, KnownBases);
  return I;
}

/// Helper function for findBasePointer - Will return a value which either a)
/// defines the base pointer for the input, b) blocks the simple search
/// (i.e. a PHI or Select of two derived pointers), or c) involves a change
/// from pointer to vector type or back.
static Value *findBaseDefiningValue(Value *I, DefiningValueMapTy &Cache,
                                    IsKnownBaseMapTy &KnownBases) {
  assert((I->getType()->isPtrOrPtrVectorTy() || I->getType()->isStructTy()) &&
         "Illegal to ask for the base pointer of a non-pointer type");

  auto Cached = Cache.find(I);
  if (Cached != Cache.end())
    return Cached->second;

  if (I->getType()->isStructTy()) {
    Cache[I] = I;
    setKnownBase(I, /* IsKnownBase */ true, KnownBases);
    return I;
  }

  if (I->getType()->isVectorTy())
    return findBaseDefiningValueOfVector(I, Cache, KnownBases);

  if (auto *Arg = dyn_cast<Argument>(I)) {
    // Dead argument elimination can drop the companion base while leaving
    // record_mut on the function. Only use a surviving managed pointer pair.
    if (isCJMutThisArg(Arg)) {
      Value *ArgBase = Arg->getParent()->getArg(Arg->getArgNo() + 1);
      Cache[I] = ArgBase;
      setKnownBase(ArgBase, /* IsKnownBase */ true, KnownBases);
      return ArgBase;
    }

    // An incoming argument to the function is a base pointer
    // We should have never reached here if this argument isn't an gc value
    Cache[I] = I;
    setKnownBase(I, /* IsKnownBase */ true, KnownBases);
    return I;
  }

  if (isa<Constant>(I)) {
    // We assume that objects with a constant base (e.g. a global) can't move
    // and don't need to be reported to the collector because they are always
    // live. Besides global references, all kinds of constants (e.g. undef,
    // constant expressions, null pointers) can be introduced by the inliner or
    // the optimizer, especially on dynamically dead paths.
    // Here we treat all of them as having single null base. By doing this we
    // trying to avoid problems reporting various conflicts in a form of
    // "phi (const1, const2)" or "phi (const, regular gc ptr)".
    // See constant.ll file for relevant test cases.

    auto *CPN = ConstantPointerNull::get(cast<PointerType>(I->getType()));
    Cache[I] = CPN;
    setKnownBase(CPN, /* IsKnownBase */ true, KnownBases);
    return CPN;
  }

  // inttoptrs in an integral address space are currently ill-defined.  We
  // treat them as defining base pointers here for consistency with the
  // constant rule above and because we don't really have a better semantic
  // to give them.  Note that the optimizer is always free to insert undefined
  // behavior on dynamically dead paths as well.
  //
  // Exception: UncolorIfGCPtr (cjcj IRBuilder.cj:1373 /
  // CJBarrierLowering::uncolorIfGCPtr) emits
  //   inttoptr(and(ptrtoint(P), AddressMask))
  // still in addrspace(1).  That value is a derived interior of P, not a new
  // managed object.  Treating it as a known base makes the compressed
  // stackmap register it as a full object root (interiorsrc2: r14 = RawArray+8
  // length pointer).  Look through the colour-strip chain so stackmap gets
  // the real base and records (base, derived).
  if (auto *ITP = dyn_cast<IntToPtrInst>(I)) {
    if (isGCPointerType(ITP->getType())) {
      if (auto *BO = dyn_cast<BinaryOperator>(ITP->getOperand(0))) {
        if (BO->getOpcode() == Instruction::And) {
          Value *Op0 = BO->getOperand(0);
          Value *Op1 = BO->getOperand(1);
          ConstantInt *Mask = dyn_cast<ConstantInt>(Op1);
          Value *IntOp = Op0;
          if (!Mask) {
            Mask = dyn_cast<ConstantInt>(Op0);
            IntOp = Op1;
          }
          // AddressMask = (1<<48)-1, or any low-bits-only mask of the same form.
          if (Mask && (Mask->getValue().isMask() ||
                       Mask->getZExtValue() == 0x0000FFFFFFFFFFFFULL)) {
            Value *Src = nullptr;
            if (auto *PTI = dyn_cast<PtrToIntInst>(IntOp))
              Src = PTI->getPointerOperand();
            else if (auto *PTI =
                         dyn_cast<PtrToIntInst>(IntOp->stripPointerCasts()))
              Src = PTI->getPointerOperand();
            if (Src && Src->getType()->isPointerTy() &&
                isGCPointerType(Src->getType())) {
              auto *BDV = findBaseDefiningValue(Src, Cache, KnownBases);
              Cache[I] = BDV;
              return BDV;
            }
          }
        }
      }
    }
    Cache[I] = I;
    setKnownBase(I, /* IsKnownBase */ true, KnownBases);
    return I;
  }

  if (CastInst *CI = dyn_cast<CastInst>(I)) {
    Value *Def = CI->stripPointerCasts();
    // If stripping pointer casts changes the address space there is an
    // addrspacecast in between. Set it to null value temporarily and
    // after all the are findbaseptr are finished, we'll delete it.
    if (isAddrspaceCastToGCPointer(CI, Def)) {
      auto *CPN = ConstantPointerNull::get(cast<PointerType>(I->getType()));
      Cache[I] = CPN;
      setKnownBase(CPN, /* IsKnownBase */ true, KnownBases);
      return CPN;
    }

    // If we find a cast instruction here, it means we've found a cast which is
    // not simply a pointer cast (i.e. an inttoptr).  We don't know how to
    // handle int->ptr conversion.
    // assert(!isa<CastInst>(Def) && "Not support inttoptr")
    if (isa<CastInst>(Def)) {
#ifndef NDEBUG
      auto *IntToPtrI = dyn_cast<IntToPtrInst>(Def);
      assert(!isGCPointerType(IntToPtrI->getOperand(0)->getType()) &&
             "IntToPtr is now allowed to be used to convert int to gc-pointer");
      assert(!isMemoryContainsGCPtrType(IntToPtrI->getOperand(0)->getType()) &&
             "IntToPtr is now allowed to be used to convert int to memory type "
             "which contains gc-pointer");
#endif
    }
    auto *BDV = findBaseDefiningValue(Def, Cache, KnownBases);
    Cache[CI] = BDV;
    return BDV;
  }

  if (isa<LoadInst>(I)) {
    // The value loaded is an gc base itself
    Cache[I] = I;
    setKnownBase(I, /* IsKnownBase */ true, KnownBases);
    return I;
  }

  if (GetElementPtrInst *GEP = dyn_cast<GetElementPtrInst>(I)) {
    // The base of this GEP is the base
    auto *BDV =
        findBaseDefiningValue(GEP->getPointerOperand(), Cache, KnownBases);
    Cache[GEP] = BDV;
    return BDV;
  }

  if (auto *Freeze = dyn_cast<FreezeInst>(I)) {
    auto *BDV = findBaseDefiningValue(Freeze->getOperand(0), Cache, KnownBases);
    Cache[Freeze] = BDV;
    return BDV;
  }

  if (IntrinsicInst *II = dyn_cast<IntrinsicInst>(I)) {
    switch (II->getIntrinsicID()) {
    default:
      // fall through to general call handling
      break;
    case Intrinsic::cj_gc_statepoint:
      llvm_unreachable("statepoints don't produce pointers");
    case Intrinsic::cj_gc_relocate:
      // Rerunning safepoint insertion after safepoints are already
      // inserted is not supported.  It could probably be made to work,
      // but why are you doing this?  There's no good reason.
      llvm_unreachable("repeat safepoint insertion is not supported");
    case Intrinsic::gcroot:
      // Currently, this mechanism hasn't been extended to work with gcroot.
      // There's no reason it couldn't be, but I haven't thought about the
      // implications much.
      llvm_unreachable(
          "interaction with the gcroot mechanism is not supported");
    case Intrinsic::ptrmask:
    case Intrinsic::experimental_gc_get_pointer_base:
      auto *BDV = findBaseDefiningValue(II->getOperand(0), Cache, KnownBases);
      Cache[II] = BDV;
      return BDV;
    }
  }
  // We assume that functions in the source language only return base
  // pointers.  This should probably be generalized via attributes to support
  // both source language and internal functions.
  if (isa<CallInst>(I) || isa<InvokeInst>(I)) {
    Cache[I] = I;
    setKnownBase(I, /* IsKnownBase */ true, KnownBases);
    return I;
  }

  // TODO: I have absolutely no idea how to implement this part yet.  It's not
  // necessarily hard, I just haven't really looked at it yet.
  assert(!isa<LandingPadInst>(I) && "Landing Pad is unimplemented");

  if (isa<AtomicCmpXchgInst>(I)) {
    // A CAS is effectively a atomic store and load combined under a
    // predicate.  From the perspective of base pointers, we just treat it
    // like a load.
    Cache[I] = I;
    setKnownBase(I, /* IsKnownBase */ true, KnownBases);
    return I;
  }

  assert(!isa<AtomicRMWInst>(I) && "Xchg handled above, all others are "
                                   "binary ops which don't apply to pointers");

  // The aggregate ops.  Aggregates can either be in the heap or on the
  // stack, but in either case, this is simply a field load.  As a result,
  // this is a defining definition of the base just like a load is.
  if (isa<ExtractValueInst>(I)) {
    Cache[I] = I;
    setKnownBase(I, /* IsKnownBase */ true, KnownBases);
    return I;
  }

  // Alloca pointer is found here to indicate incorrect live values in the
  // computeLiveInValues.
  assert(!isa<AllocaInst>(I) && "illegal alloca pointer come from gcptr!");

  // We should never see an insert vector since that would require we be
  // tracing back a struct value not a pointer value.
  assert(!isa<InsertValueInst>(I) &&
         "Base pointer for a struct is meaningless");

  // This value might have been generated by findBasePointer() called when
  // substituting gc.get.pointer.base() intrinsic.
  bool IsKnownBase =
      isa<Instruction>(I) && cast<Instruction>(I)->getMetadata("is_base_value");
  setKnownBase(I, /* IsKnownBase */ IsKnownBase, KnownBases);
  Cache[I] = I;

  // An extractelement produces a base result exactly when it's input does.
  // We may need to insert a parallel instruction to extract the appropriate
  // element out of the base vector corresponding to the input. Given this,
  // it's analogous to the phi and select case even though it's not a merge.
  if (isa<ExtractElementInst>(I))
    // Note: There a lot of obvious peephole cases here.  This are deliberately
    // handled after the main base pointer inference algorithm to make writing
    // test cases to exercise that code easier.
    return I;

  // The last two cases here don't return a base pointer.  Instead, they
  // return a value which dynamically selects from among several base
  // derived pointers (each with it's own base potentially).  It's the job of
  // the caller to resolve these.
  assert((isa<SelectInst>(I) || isa<PHINode>(I)) &&
         "missing instruction case in findBaseDefiningValue");
  return I;
}

/// Returns the base defining value for this value.
static Value *findBaseDefiningValueCached(Value *I, DefiningValueMapTy &Cache,
                                          IsKnownBaseMapTy &KnownBases) {
  if (Cache.find(I) == Cache.end()) {
    auto *BDV = findBaseDefiningValue(I, Cache, KnownBases);
    Cache[I] = BDV;
    LLVM_DEBUG(dbgs() << "fBDV-cached: " << I->getName() << " -> "
                      << Cache[I]->getName()
                      << ", is known base = " << KnownBases[I] << "\n");
  }
  assert(Cache[I] != nullptr);
  assert(KnownBases.find(Cache[I]) != KnownBases.end() &&
         "Cached value must be present in known bases map");
  return Cache[I];
}

/// Return a base pointer for this value if known.  Otherwise, return it's
/// base defining value.
static Value *findBaseOrBDV(Value *I, DefiningValueMapTy &Cache,
                            IsKnownBaseMapTy &KnownBases) {
  Value *Def = findBaseDefiningValueCached(I, Cache, KnownBases);
  auto Found = Cache.find(Def);
  if (Found != Cache.end()) {
    // Either a base-of relation, or a self reference.  Caller must check.
    return Found->second;
  }
  // Only a BDV available
  return Def;
}

#ifndef NDEBUG
/// This value is a base pointer that is not generated by RS4GC, i.e. it already
/// exists in the code.
static bool isOriginalBaseResult(Value *V) {
  // no recursion possible
  return !isa<PHINode>(V) && !isa<SelectInst>(V) &&
         !isa<ExtractElementInst>(V) && !isa<InsertElementInst>(V) &&
         !isa<ShuffleVectorInst>(V);
}
#endif

static bool isKnownBase(Value *V, const IsKnownBaseMapTy &KnownBases) {
  auto It = KnownBases.find(V);
  assert(It != KnownBases.end() && "Value not present in the map");
  return It->second;
}

static void setKnownBase(Value *V, bool IsKnownBase,
                         IsKnownBaseMapTy &KnownBases) {
#ifndef NDEBUG
  auto It = KnownBases.find(V);
  if (It != KnownBases.end())
    assert(It->second == IsKnownBase && "Changing already present value");
#endif
  KnownBases[V] = IsKnownBase;
}

// Returns true if First and Second values are both scalar or both vector.
static bool areBothVectorOrScalar(Value *First, Value *Second) {
  return isa<VectorType>(First->getType()) ==
         isa<VectorType>(Second->getType());
}

namespace {

/// Models the state of a single base defining value in the findBasePointer
/// algorithm for determining where a new instruction is needed to propagate
/// the base of this BDV.
class BDVState {
public:
  enum StatusTy {
    // Starting state of lattice
    Unknown,
    // Some specific base value -- does *not* mean that instruction
    // propagates the base of the object
    // ex: gep %arg, 16 -> %arg is the base value
    Base,
    // Need to insert a node to represent a merge.
    Conflict
  };

  BDVState() { llvm_unreachable("missing state in map"); }

  explicit BDVState(Value *OriginalValue) : OriginalValue(OriginalValue) {}
  explicit BDVState(Value *OriginalValue, StatusTy Status,
                    Value *BaseValue = nullptr)
      : OriginalValue(OriginalValue), Status(Status), BaseValue(BaseValue) {
    assert(Status != Base || BaseValue);
  }

  StatusTy getStatus() const { return Status; }
  Value *getOriginalValue() const { return OriginalValue; }
  Value *getBaseValue() const { return BaseValue; }

  bool isBase() const { return getStatus() == Base; }
  bool isUnknown() const { return getStatus() == Unknown; }
  bool isConflict() const { return getStatus() == Conflict; }

  // Values of type BDVState form a lattice, and this function implements the
  // meet
  // operation.
  void meet(const BDVState &Other) {
    auto markConflict = [&]() {
      Status = BDVState::Conflict;
      BaseValue = nullptr;
    };
    // Conflict is a final state.
    if (isConflict())
      return;
    // if we are not known - just take other state.
    if (isUnknown()) {
      Status = Other.getStatus();
      BaseValue = Other.getBaseValue();
      return;
    }
    // We are base.
    assert(isBase() && "Unknown state");
    // If other is unknown - just keep our state.
    if (Other.isUnknown())
      return;
    // If other is conflict - it is a final state.
    if (Other.isConflict())
      return markConflict();
    // Other is base as well.
    assert(Other.isBase() && "Unknown state");
    // If bases are different - Conflict.
    if (getBaseValue() != Other.getBaseValue())
      return markConflict();
    // We are identical, do nothing.
  }

  bool operator==(const BDVState &Other) const {
    return OriginalValue == Other.OriginalValue &&
           BaseValue == Other.BaseValue && Status == Other.Status;
  }

  bool operator!=(const BDVState &other) const { return !(*this == other); }

  LLVM_DUMP_METHOD
  void dump() const {
    print(dbgs());
    dbgs() << '\n';
  }

  void print(raw_ostream &OS) const {
    switch (getStatus()) {
    case Unknown:
      OS << "U";
      break;
    case Base:
      OS << "B";
      break;
    case Conflict:
      OS << "C";
      break;
    }
    OS << " (base " << getBaseValue() << " - "
       << (getBaseValue() ? getBaseValue()->getName() : "nullptr") << ")"
       << " for  " << OriginalValue->getName() << ":";
  }

private:
  AssertingVH<Value> OriginalValue; // instruction this state corresponds to
  StatusTy Status = Unknown;
  AssertingVH<Value> BaseValue = nullptr; // Non-null only if Status == Base.
};

} // end anonymous namespace

#ifndef NDEBUG
static raw_ostream &operator<<(raw_ostream &OS, const BDVState &State) {
  State.print(OS);
  return OS;
}
#endif

namespace {
/// For a given value or instruction, figure out what base ptr its derived from.
/// For gc objects, this is simply itself.  On success, returns a value which is
/// the base pointer.  (This is reliable and can be used for relocation.)  On
/// failure, returns nullptr.
Value *findBasePointer(Value *I, DefiningValueMapTy &Cache,
                       IsKnownBaseMapTy &KnownBases) {
  Value *Def = findBaseOrBDV(I, Cache, KnownBases);

  if (isKnownBase(Def, KnownBases) && areBothVectorOrScalar(Def, I))
    return Def;

    // Here's the rough algorithm:
    // - For every SSA value, construct a mapping to either an actual base
    //   pointer or a PHI which obscures the base pointer.
    // - Construct a mapping from PHI to unknown TOP state.  Use an
    //   optimistic algorithm to propagate base pointer information.  Lattice
    //   looks like:
    //   UNKNOWN
    //   b1 b2 b3 b4
    //   CONFLICT
    //   When algorithm terminates, all PHIs will either have a single concrete
    //   base or be in a conflict state.
    // - For every conflict, insert a dummy PHI node without arguments.  Add
    //   these to the base[Instruction] = BasePtr mapping.  For every
    //   non-conflict, add the actual base.
    //  - For every conflict, add arguments for the base[a] of each input
    //   arguments.
    //
    // Note: A simpler form of this would be to add the conflict form of all
    // PHIs without running the optimistic algorithm.  This would be
    // analogous to pessimistic data flow and would likely lead to an
    // overall worse solution.

#ifndef NDEBUG
  auto isExpectedBDVType = [](Value *BDV) {
    return isa<PHINode>(BDV) || isa<SelectInst>(BDV) ||
           isa<ExtractElementInst>(BDV) || isa<InsertElementInst>(BDV) ||
           isa<ShuffleVectorInst>(BDV);
  };
#endif

  // Once populated, will contain a mapping from each potentially non-base BDV
  // to a lattice value (described above) which corresponds to that BDV.
  // We use the order of insertion (DFS over the def/use graph) to provide a
  // stable deterministic ordering for visiting DenseMaps (which are unordered)
  // below.  This is important for deterministic compilation.
  MapVector<Value *, BDVState> States;

#ifndef NDEBUG
  auto VerifyStates = [&]() {
    for (auto &Entry : States) {
      assert(Entry.first == Entry.second.getOriginalValue());
    }
  };
#endif

  auto visitBDVOperands = [](Value *BDV, std::function<void(Value *)> F) {
    if (PHINode *PN = dyn_cast<PHINode>(BDV)) {
      for (Value *InVal : PN->incoming_values())
        F(InVal);
    } else if (SelectInst *SI = dyn_cast<SelectInst>(BDV)) {
      F(SI->getTrueValue());
      F(SI->getFalseValue());
    } else if (auto *EE = dyn_cast<ExtractElementInst>(BDV)) {
      F(EE->getVectorOperand());
    } else if (auto *IE = dyn_cast<InsertElementInst>(BDV)) {
      F(IE->getOperand(0));
      F(IE->getOperand(1));
    } else if (auto *SV = dyn_cast<ShuffleVectorInst>(BDV)) {
      // For a canonical broadcast, ignore the undef argument
      // (without this, we insert a parallel base shuffle for every broadcast)
      F(SV->getOperand(0));
      if (!SV->isZeroEltSplat())
        F(SV->getOperand(1));
    } else {
      llvm_unreachable("unexpected BDV type");
    }
  };

  // Recursively fill in all base defining values reachable from the initial
  // one for which we don't already know a definite base value for
  /* scope */ {
    SmallVector<Value *, 16> Worklist;
    Worklist.push_back(Def);
    States.insert({Def, BDVState(Def)});
    while (!Worklist.empty()) {
      Value *Current = Worklist.pop_back_val();
      assert(!isOriginalBaseResult(Current) && "why did it get added?");

      auto visitIncomingValue = [&](Value *InVal) {
        Value *Base = findBaseOrBDV(InVal, Cache, KnownBases);
        if (isKnownBase(Base, KnownBases) && areBothVectorOrScalar(Base, InVal))
          // Known bases won't need new instructions introduced and can be
          // ignored safely. However, this can only be done when InVal and Base
          // are both scalar or both vector. Otherwise, we need to find a
          // correct BDV for InVal, by creating an entry in the lattice
          // (States).
          return;
        assert(isExpectedBDVType(Base) &&
               "the only non-base values "
               "we see should be base defining values");
        if (States.insert(std::make_pair(Base, BDVState(Base))).second)
          Worklist.push_back(Base);
      };

      visitBDVOperands(Current, visitIncomingValue);
    }
  }

#ifndef NDEBUG
  VerifyStates();
  LLVM_DEBUG(dbgs() << "States after initialization:\n");
  for (const auto &Pair : States) {
    LLVM_DEBUG(dbgs() << " " << Pair.second << " for " << *Pair.first << "\n");
  }
#endif

  // Iterate forward through the value graph pruning any node from the state
  // list where all of the inputs are base pointers.  The purpose of this is to
  // reuse existing values when the derived pointer we were asked to materialize
  // a base pointer for happens to be a base pointer itself.  (Or a sub-graph
  // feeding it does.)
  SmallVector<Value *> ToRemove;
  do {
    ToRemove.clear();
    for (auto Pair : States) {
      Value *BDV = Pair.first;
      auto canPruneInput = [&](Value *V) {
        // If the input of the BDV is the BDV itself we can prune it. This is
        // only possible if the BDV is a PHI node.
        if (V->stripPointerCasts() == BDV)
          return true;
        Value *VBDV = findBaseOrBDV(V, Cache, KnownBases);
        if (V->stripPointerCasts() != VBDV)
          return false;
        // The assumption is that anything not in the state list is
        // propagates a base pointer.
        return States.count(VBDV) == 0;
      };

      bool CanPrune = true;
      visitBDVOperands(
          BDV, [&](Value *Op) { CanPrune = CanPrune && canPruneInput(Op); });
      if (CanPrune)
        ToRemove.push_back(BDV);
    }
    for (Value *V : ToRemove) {
      States.erase(V);
      // Cache the fact V is it's own base for later usage.
      Cache[V] = V;
    }
  } while (!ToRemove.empty());

  // Did we manage to prove that Def itself must be a base pointer?
  if (!States.count(Def))
    return Def;

  // Return a phi state for a base defining value.  We'll generate a new
  // base state for known bases and expect to find a cached state otherwise.
  auto GetStateForBDV = [&](Value *BaseValue, [[maybe_unused]] Value *Input) {
    auto I = States.find(BaseValue);
    if (I != States.end())
      return I->second;
    assert(areBothVectorOrScalar(BaseValue, Input));
    return BDVState(BaseValue, BDVState::Base, BaseValue);
  };

  // Build reverse dependencies once. A lattice change can only affect a BDV
  // which consumes the changed value; revisiting unrelated entries makes large
  // cyclic value webs quadratic.
  MapVector<Value *, SmallVector<Value *, 4>> Users;
  for (auto &Pair : States) {
    Value *BDV = Pair.first;
    visitBDVOperands(BDV, [&](Value *Op) {
      Value *OperandBDV = findBaseOrBDV(Op, Cache, KnownBases);
      if (States.count(OperandBDV))
        Users[OperandBDV].push_back(BDV);
    });
  }

  SmallVector<Value *, 32> Worklist;
  SmallPtrSet<Value *, 32> Pending;
  for (auto &Pair : States) {
    Worklist.push_back(Pair.first);
    Pending.insert(Pair.first);
  }
  [[maybe_unused]] const size_t OldSize = States.size();
  for (size_t I = 0; I < Worklist.size(); ++I) {
    Value *BDV = Worklist[I];
    Pending.erase(BDV);
    auto StateIt = States.find(BDV);
    assert(StateIt != States.end() && "BDV missing from state map");
    assert((!isKnownBase(BDV, KnownBases) ||
            !areBothVectorOrScalar(BDV, StateIt->second.getBaseValue())) &&
           "why did it get added?");

    BDVState NewState(BDV);
    visitBDVOperands(BDV, [&](Value *Op) {
      Value *OperandBDV = findBaseOrBDV(Op, Cache, KnownBases);
      auto OpState = GetStateForBDV(OperandBDV, Op);
      NewState.meet(OpState);
    });

    if (StateIt->second == NewState)
      continue;
    StateIt->second = NewState;
    for (Value *User : Users[BDV]) {
      if (Pending.insert(User).second)
        Worklist.push_back(User);
    }
  }

#ifndef NDEBUG
  assert(OldSize == States.size() &&
         "fixed point shouldn't be adding any new nodes to state");
  VerifyStates();
  LLVM_DEBUG(dbgs() << "States after meet iteration:\n");
  for (const auto &Pair : States) {
    LLVM_DEBUG(dbgs() << " " << Pair.second << " for " << *Pair.first << "\n");
  }
#endif

  // Handle all instructions that have a vector BDV, but the instruction itself
  // is of scalar type.
  for (auto Pair : States) {
    Instruction *I = cast<Instruction>(Pair.first);
    BDVState State = Pair.second;
    auto *BaseValue = State.getBaseValue();
    // Only values that do not have known bases or those that have differing
    // type (scalar versus vector) from a possible known base should be in the
    // lattice.
    assert(
        (!isKnownBase(I, KnownBases) || !areBothVectorOrScalar(I, BaseValue)) &&
        "why did it get added?");
    assert(!State.isUnknown() && "Optimistic algorithm didn't complete!");

    if (!State.isBase() || !isa<VectorType>(BaseValue->getType()))
      continue;
    // extractelement instructions are a bit special in that we may need to
    // insert an extract even when we know an exact base for the instruction.
    // The problem is that we need to convert from a vector base to a scalar
    // base for the particular indice we're interested in.
    if (isa<ExtractElementInst>(I)) {
      auto *EE = cast<ExtractElementInst>(I);
      // TODO: In many cases, the new instruction is just EE itself.  We should
      // exploit this, but can't do it here since it would break the invariant
      // about the BDV not being known to be a base.
      auto *BaseInst = ExtractElementInst::Create(State.getBaseValue(),
                                                  EE->getIndexOperand(),
                                                  "base_ee", EE->getIterator());
      BaseInst->setMetadata("is_base_value", MDNode::get(I->getContext(), {}));
      States[I] = BDVState(I, BDVState::Base, BaseInst);
      setKnownBase(BaseInst, /* IsKnownBase */ true, KnownBases);
    } else if (!isa<VectorType>(I->getType())) {
      // We need to handle cases that have a vector base but the instruction is
      // a scalar type (these could be phis or selects or any instruction that
      // are of scalar type, but the base can be a vector type).  We
      // conservatively set this as conflict.  Setting the base value for these
      // conflicts is handled in the next loop which traverses States.
      States[I] = BDVState(I, BDVState::Conflict);
    }
  }

#ifndef NDEBUG
  VerifyStates();
#endif

  // Insert Phis for all conflicts
  // TODO: adjust naming patterns to avoid this order of iteration dependency
  for (auto Pair : States) {
    Instruction *I = cast<Instruction>(Pair.first);
    BDVState State = Pair.second;
    // Only values that do not have known bases or those that have differing
    // type (scalar versus vector) from a possible known base should be in the
    // lattice.
    assert((!isKnownBase(I, KnownBases) ||
            !areBothVectorOrScalar(I, State.getBaseValue())) &&
           "why did it get added?");
    assert(!State.isUnknown() && "Optimistic algorithm didn't complete!");

    // Since we're joining a vector and scalar base, they can never be the
    // same.  As a result, we should always see insert element having reached
    // the conflict state.
    assert(!isa<InsertElementInst>(I) || State.isConflict());

    if (!State.isConflict())
      continue;

    auto getMangledName = [](Instruction *I) -> std::string {
      if (isa<PHINode>(I)) {
        return suffixed_name_or(I, ".base", "base_phi");
      } else if (isa<SelectInst>(I)) {
        return suffixed_name_or(I, ".base", "base_select");
      } else if (isa<ExtractElementInst>(I)) {
        return suffixed_name_or(I, ".base", "base_ee");
      } else if (isa<InsertElementInst>(I)) {
        return suffixed_name_or(I, ".base", "base_ie");
      } else {
        return suffixed_name_or(I, ".base", "base_sv");
      }
    };

    Instruction *BaseInst = I->clone();
    // Base PHIs must precede any debug records at the join.
    BaseInst->insertBefore(isa<PHINode>(I) ? I->getParent()->begin()
                                           : I->getIterator());
    BaseInst->setName(getMangledName(I));
    // Add metadata marking this as a base value
    BaseInst->setMetadata("is_base_value", MDNode::get(I->getContext(), {}));
    States[I] = BDVState(I, BDVState::Conflict, BaseInst);
    setKnownBase(BaseInst, /* IsKnownBase */ true, KnownBases);
  }

#ifndef NDEBUG
  VerifyStates();
#endif

  // Returns a instruction which produces the base pointer for a given
  // instruction.  The instruction is assumed to be an input to one of the BDVs
  // seen in the inference algorithm above.  As such, we must either already
  // know it's base defining value is a base, or have inserted a new
  // instruction to propagate the base of it's BDV and have entered that newly
  // introduced instruction into the state table.  In either case, we are
  // assured to be able to determine an instruction which produces it's base
  // pointer.
  auto getBaseForInput = [&](Value *Input, Instruction *InsertPt) {
    Value *BDV = findBaseOrBDV(Input, Cache, KnownBases);
    Value *Base = nullptr;
    if (!States.count(BDV)) {
      assert(areBothVectorOrScalar(BDV, Input));
      Base = BDV;
    } else {
      // Either conflict or base.
      assert(States.count(BDV));
      Base = States[BDV].getBaseValue();
    }
    assert(Base && "Can't be null");
    // The cast is needed since base traversal may strip away bitcasts
    if (Base->getType() != Input->getType() && InsertPt)
      Base = new BitCastInst(Base, Input->getType(), "cast",
                             InsertPt->getIterator());
    return Base;
  };

  // Fixup all the inputs of the new PHIs.  Visit order needs to be
  // deterministic and predictable because we're naming newly created
  // instructions.
  for (auto Pair : States) {
    Instruction *BDV = cast<Instruction>(Pair.first);
    BDVState State = Pair.second;

    // Only values that do not have known bases or those that have differing
    // type (scalar versus vector) from a possible known base should be in the
    // lattice.
    assert((!isKnownBase(BDV, KnownBases) ||
            !areBothVectorOrScalar(BDV, State.getBaseValue())) &&
           "why did it get added?");
    assert(!State.isUnknown() && "Optimistic algorithm didn't complete!");
    if (!State.isConflict())
      continue;

    if (PHINode *BasePHI = dyn_cast<PHINode>(State.getBaseValue())) {
      PHINode *PN = cast<PHINode>(BDV);
      const unsigned NumPHIValues = PN->getNumIncomingValues();

      // The IR verifier requires phi nodes with multiple entries from the
      // same basic block to have the same incoming value for each of those
      // entries.  Since we're inserting bitcasts in the loop, make sure we
      // do so at least once per incoming block.
      DenseMap<BasicBlock *, Value *> BlockToValue;
      for (unsigned i = 0; i < NumPHIValues; i++) {
        Value *InVal = PN->getIncomingValue(i);
        BasicBlock *InBB = PN->getIncomingBlock(i);
        if (!BlockToValue.count(InBB))
          BlockToValue[InBB] = getBaseForInput(InVal, InBB->getTerminator());
        else {
#ifndef NDEBUG
          Value *OldBase = BlockToValue[InBB];
          Value *Base = getBaseForInput(InVal, nullptr);

          // We can't use `stripPointerCasts` instead of this function because
          // `stripPointerCasts` doesn't handle vectors of pointers.
          auto StripBitCasts = [](Value *V) -> Value * {
            while (auto *BC = dyn_cast<BitCastInst>(V))
              V = BC->getOperand(0);
            return V;
          };
          // In essence this assert states: the only way two values
          // incoming from the same basic block may be different is by
          // being different bitcasts of the same value.  A cleanup
          // that remains TODO is changing findBaseOrBDV to return an
          // llvm::Value of the correct type (and still remain pure).
          // This will remove the need to add bitcasts.
          assert(StripBitCasts(Base) == StripBitCasts(OldBase) &&
                 "findBaseOrBDV should be pure!");
#endif
        }
        Value *Base = BlockToValue[InBB];
        BasePHI->setIncomingValue(i, Base);
      }
    } else if (SelectInst *BaseSI =
                   dyn_cast<SelectInst>(State.getBaseValue())) {
      SelectInst *SI = cast<SelectInst>(BDV);

      // Find the instruction which produces the base for each input.
      // We may need to insert a bitcast.
      BaseSI->setTrueValue(getBaseForInput(SI->getTrueValue(), BaseSI));
      BaseSI->setFalseValue(getBaseForInput(SI->getFalseValue(), BaseSI));
    } else if (auto *BaseEE =
                   dyn_cast<ExtractElementInst>(State.getBaseValue())) {
      Value *InVal = cast<ExtractElementInst>(BDV)->getVectorOperand();
      // Find the instruction which produces the base for each input.  We may
      // need to insert a bitcast.
      BaseEE->setOperand(0, getBaseForInput(InVal, BaseEE));
    } else if (auto *BaseIE =
                   dyn_cast<InsertElementInst>(State.getBaseValue())) {
      auto *BdvIE = cast<InsertElementInst>(BDV);
      auto UpdateOperand = [&](int OperandIdx) {
        Value *InVal = BdvIE->getOperand(OperandIdx);
        Value *Base = getBaseForInput(InVal, BaseIE);
        BaseIE->setOperand(OperandIdx, Base);
      };
      UpdateOperand(0); // vector operand
      UpdateOperand(1); // scalar operand
    } else {
      auto *BaseSV = cast<ShuffleVectorInst>(State.getBaseValue());
      auto *BdvSV = cast<ShuffleVectorInst>(BDV);
      auto UpdateOperand = [&](int OperandIdx) {
        Value *InVal = BdvSV->getOperand(OperandIdx);
        Value *Base = getBaseForInput(InVal, BaseSV);
        BaseSV->setOperand(OperandIdx, Base);
      };
      UpdateOperand(0); // vector operand
      if (!BdvSV->isZeroEltSplat())
        UpdateOperand(1); // vector operand
      else {
        // Never read, so just use undef
        Value *InVal = BdvSV->getOperand(1);
        BaseSV->setOperand(1, UndefValue::get(InVal->getType()));
      }
    }
  }

#ifndef NDEBUG
  VerifyStates();
#endif

  // Cache all of our results so we can cheaply reuse them
  // NOTE: This is actually two caches: one of the base defining value
  // relation and one of the base pointer relation!  FIXME
  for (auto Pair : States) {
    auto *BDV = Pair.first;
    Value *Base = Pair.second.getBaseValue();
    assert(BDV && Base);
    // Only values that do not have known bases or those that have differing
    // type (scalar versus vector) from a possible known base should be in the
    // lattice.
    assert(
        (!isKnownBase(BDV, KnownBases) || !areBothVectorOrScalar(BDV, Base)) &&
        "why did it get added?");

    LLVM_DEBUG(
        dbgs() << "Updating base value cache"
               << " for: " << BDV->getName() << " from: "
               << (Cache.count(BDV) ? Cache[BDV]->getName().str() : "none")
               << " to: " << Base->getName() << "\n");

    Cache[BDV] = Base;
  }
  assert(Cache.count(Def));
  return Cache[Def];
}
} // end anonymous namespace

// For a set of live pointers (base and/or derived), identify the base
// pointer of the object which they are derived from.  This routine will
// mutate the IR graph as needed to make the 'base' pointer live at the
// definition site of 'derived'.  This ensures that any use of 'derived' can
// also use 'base'.  This may involve the insertion of a number of
// additional PHI nodes.
//
// preconditions: live is a set of pointer type Values
//
// side effects: may insert PHI nodes into the existing CFG, will preserve
// CFG, will not remove or mutate any existing nodes
//
// post condition: PointerToBase contains one (derived, base) pair for every
// pointer in live.  Note that derived can be equal to base if the original
// pointer was a base pointer.
static void findBasePointers(const LiveSetTy &live,
                             PointerToBaseTy &PointerToBase,
                             [[maybe_unused]] DominatorTree *DT,
                             DefiningValueMapTy &DVCache,
                             IsKnownBaseMapTy &KnownBases) {
  for (Value *ptr : live) {
    Value *base = findBasePointer(ptr, DVCache, KnownBases);
    assert(base && "failed to find base pointer");
    PointerToBase[ptr] = base;
    assert((!isa<Instruction>(base) || !isa<Instruction>(ptr) ||
            DT->dominates(cast<Instruction>(base)->getParent(),
                          cast<Instruction>(ptr)->getParent())) &&
           "The base we found better dominate the derived pointer");
  }
}

/// Find the required based pointers (and adjust the live set) for the given
/// parse point.
static void findBasePointers(DominatorTree &DT, DefiningValueMapTy &DVCache,
                             SafepointRecord &result,
                             PointerToBaseTy &PointerToBase,
                             IsKnownBaseMapTy &KnownBases) {
  LiveSetTy PotentiallyDerivedPointers = result.LiveSet;
  findBasePointers(PotentiallyDerivedPointers, PointerToBase, &DT, DVCache,
                   KnownBases);
}

// When inserting gc.relocate and gc.result calls, we need to ensure there are
// no uses of the original value / return value between the gc.statepoint and
// the gc.relocate / gc.result call.  One case which can arise is a phi node
// starting one of the successor blocks.  We also need to be able to insert the
// gc.relocates only on the path which goes through the statepoint.  We might
// need to split an edge to make this possible.
static BasicBlock *normalizeForInvokeSafepoint(BasicBlock *BB,
                                               BasicBlock *InvokeParent,
                                               DominatorTree &DT) {
  BasicBlock *Ret = BB;
  if (!BB->getUniquePredecessor())
    Ret = SplitBlockPredecessors(BB, InvokeParent, "", &DT);

  // Now that 'Ret' has unique predecessor we can safely remove all phi nodes
  // from it
  FoldSingleEntryPHINodes(Ret);
  assert(!isa<PHINode>(Ret->begin()) &&
         "All PHI nodes should have been removed!");

  // At this point, we can safely insert a gc.relocate or gc.result as the first
  // instruction in Ret if needed.
  return Ret;
}

// List of all function attributes which must be stripped when lowering from
// abstract machine model to physical machine model.  Essentially, these are
// all the effects a safepoint might have which we ignored in the abstract
// machine model for purposes of optimization.  We have to strip these on
// both function declarations and call sites.
static constexpr Attribute::AttrKind FnAttrsToStrip[] = {
    Attribute::Memory, Attribute::NoSync, Attribute::NoFree};

// Create new attribute set containing only attributes which can be transferred
// from original call to the safepoint.
static AttributeList legalizeCallAttributes(CallBase *Call,
                                            AttributeList StatepointAL) {
  AttributeList OrigAL = Call->getAttributes();
  if (OrigAL.isEmpty())
    return StatepointAL;

  // Remove the readonly, readnone, and statepoint function attributes.
  LLVMContext &Ctx = Call->getContext();
  AttrBuilder FnAttrs(Ctx, OrigAL.getFnAttrs());
  for (auto Attr : FnAttrsToStrip)
    FnAttrs.removeAttribute(Attr);

  for (Attribute A : OrigAL.getFnAttrs()) {
    if (isStatepointDirectiveAttr(A))
      FnAttrs.removeAttribute(A);
  }

  StatepointAL = StatepointAL.addFnAttributes(Ctx, FnAttrs);

  // Attach the argument attributes from the original call at the corresponding
  // arguments in the statepoint. Note that any argument attributes that are
  // invalid after lowering are stripped in stripNonValidDataFromBody.
  for (unsigned I : llvm::seq<unsigned>(0, Call->arg_size())) {
    // `returned` describes an argument/result relationship on the original
    // callee.  A statepoint returns a token, so carrying it onto the lowered
    // intrinsic makes LLVM 23 reject the module when the argument type does
    // not match that token.  The relationship is not meaningful after the
    // call is split into statepoint + gc.result.
    StatepointAL = StatepointAL.removeParamAttribute(
        Ctx, GCStatepointInst::CallArgsBeginPos + I, Attribute::Returned);
    AttributeSet AS = OrigAL.getParamAttrs(I);
    if (AS.hasAttribute(Attribute::ByVal) || AS.hasAttribute(Attribute::StructRet) ||
        AS.hasAttribute(Attribute::SExt) || AS.hasAttribute(Attribute::ZExt) ||
        AS.hasAttribute(Attribute::NoUndef) || AS.hasAttribute(Attribute::Captures)) {
      AttrBuilder ArgAttrs(Ctx, AS);
      ArgAttrs.removeAttribute(Attribute::Returned);
      StatepointAL = StatepointAL.addParamAttributes(
          Ctx, GCStatepointInst::CallArgsBeginPos + I, ArgAttrs);
    }
  }

  // Return attributes are later attached to the gc.result intrinsic.
  return StatepointAL;
}

/// Helper function to place all gc relocates necessary for the given
/// statepoint.
/// Inputs:
///   liveVariables - list of variables to be relocated.
///   basePtrs - base pointers.
///   statepointToken - statepoint instruction to which relocates should be
///   bound.
///   Builder - Llvm IR builder to be used to construct new calls.
static void CreateGCRelocates(ArrayRef<Value *> LiveVariables,
                              ArrayRef<Value *> BasePtrs,
                              Instruction *StatepointToken,
                              IRBuilder<> &Builder) {
  if (LiveVariables.empty())
    return;

  // Most live pointers are their own base. Build the reverse index only
  // when a derived pointer actually needs it, preserving gc-live order.
  DenseMap<Value *, unsigned> LiveIndex;
  auto BaseIndex = [&](unsigned I) {
    if (BasePtrs[I] == LiveVariables[I])
      return I;
    if (LiveIndex.empty()) {
      LiveIndex.reserve(LiveVariables.size());
      for (unsigned J = 0; J < LiveVariables.size(); ++J)
        LiveIndex.try_emplace(LiveVariables[J], J);
    }
    auto It = LiveIndex.find(BasePtrs[I]);
    if (It == LiveIndex.end())
      report_fatal_error("Base missing from gc-live");
    return It->second;
  };
  Module *M = StatepointToken->getModule();

  // All gc_relocate are generated as i8 addrspace(1)* (or a vector type whose
  // element type is i8 addrspace(1)*). We originally generated unique
  // declarations for each pointer type, but this proved problematic because
  // the intrinsic mangling code is incomplete and fragile.  Since we're moving
  // towards a single unified pointer type anyways, we can just cast everything
  // to an i8* of the right address space.  A bitcast is added later to convert
  // gc_relocate to the actual value's type.
  auto getGCRelocateDecl = [&](Type *Ty) {
    assert(isHandledGCPointerType(Ty));
    auto AS = Ty->getScalarType()->getPointerAddressSpace();
    Type *NewTy = PointerType::get(M->getContext(), AS);
    if (auto *VT = dyn_cast<VectorType>(Ty))
      NewTy = FixedVectorType::get(NewTy,
                                   cast<FixedVectorType>(VT)->getNumElements());
    return Intrinsic::getOrInsertDeclaration(M, Intrinsic::cj_gc_relocate, {NewTy});
  };

  // Lazily populated map from input types to the canonicalized form mentioned
  // in the comment above.  This should probably be cached somewhere more
  // broadly.
  DenseMap<Type *, Function *> TypeToDeclMap;

  for (unsigned i = 0; i < LiveVariables.size(); i++) {
    // Generate the gc.relocate call and save the result
    Value *BaseIdx = Builder.getInt32(BaseIndex(i));
    Value *LiveIdx = Builder.getInt32(i);

    Type *Ty = LiveVariables[i]->getType();
    // How to find the real slot need to be relocated
    if (Ty->isStructTy())
      continue;

    if (!TypeToDeclMap.count(Ty))
      TypeToDeclMap[Ty] = getGCRelocateDecl(Ty);
    Function *GCRelocateDecl = TypeToDeclMap[Ty];

    // only specify a debug name if we can give a useful one
    CallInst *Reloc =
        Builder.CreateCall(GCRelocateDecl, {StatepointToken, BaseIdx, LiveIdx},
                           suffixed_name_or(LiveVariables[i], ".reloc", ""));
    // Trick CodeGen into thinking there are lots of free registers at this
    // fake call.
    Reloc->setCallingConv(CallingConv::Cold);
  }
}

namespace {

/// This struct is used to defer RAUWs and `eraseFromParent` s.  Using this
/// avoids having to worry about keeping around dangling pointers to Values.
class DeferredReplacement {
  AssertingVH<Instruction> Old;
  AssertingVH<Instruction> New;

  DeferredReplacement() = default;

public:
  static DeferredReplacement createRAUW(Instruction *Old, Instruction *New) {
    assert(Old != New && Old && New &&
           "Cannot RAUW equal values or to / from null!");

    DeferredReplacement D;
    D.Old = Old;
    D.New = New;
    return D;
  }

  static DeferredReplacement createDelete(Instruction *ToErase) {
    DeferredReplacement D;
    D.Old = ToErase;
    return D;
  }

  /// Does the task represented by this instance.
  void doReplacement() {
    Instruction *OldI = Old;
    Instruction *NewI = New;

    assert(OldI != NewI && "Disallowed at construction?!");

    Old = nullptr;
    New = nullptr;

    if (NewI)
      OldI->replaceAllUsesWith(NewI);

    OldI->eraseFromParent();
  }
};

} // end anonymous namespace

static void setStatepointDebugLocation(IRBuilder<> &Builder, CallBase *CI) {
  auto IsSafepoint = [&CI]() {
    if (Function *Callee = CI->getCalledFunction()) {
      if (Callee->hasFnAttribute("gc-safepoint")) {
        return true;
      }
    }
    return false;
  };
  // The debuginfo of safepoint and its relocation is not required.
  // Currently, the debuginfo of the safepoint is empty.
  if (IsSafepoint()) {
    Builder.SetCurrentDebugLocation(CI->getDebugLoc());
  } else {
    Instruction *NextI = CI->getNextNode();
    // If the next instruction of the callsite is intrinsic dbg_declare,
    // we skip it and use the next debuginfo.
    if (auto II = dyn_cast<IntrinsicInst>(NextI)) {
      unsigned IID = II->getIntrinsicID();
      if (IID == Intrinsic::dbg_declare || IID == Intrinsic::dbg_value ||
          IID == Intrinsic::dbg_value || IID == Intrinsic::dbg_label) {
        NextI = NextI->getNextNode();
      }
    }
    Builder.SetCurrentDebugLocation(NextI->getDebugLoc());
  }
}

static void
makeStatepointExplicitImpl(CallBase *Call, /* to replace */
                           const SmallVectorImpl<Value *> &BasePtrs,
                           const SmallVectorImpl<Value *> &LiveVariables,
                           SafepointRecord &Result,
                           std::vector<DeferredReplacement> &Replacements) {
  if (isa<CallBrInst>(Call))
    return;
  assert(BasePtrs.size() == LiveVariables.size());

  // Then go ahead and use the builder do actually do the inserts.  We insert
  // immediately before the previous instruction under the assumption that all
  // arguments will be available here.  We can't insert afterwards since we may
  // be replacing a terminator.
  IRBuilder<> Builder(Call);

  ArrayRef<Value *> GCArgs(LiveVariables);
  uint64_t StatepointID = getCJStatepointID(Call);
  uint32_t NumPatchBytes = 0;
  uint32_t Flags = uint32_t(StatepointFlags::None);

  SmallVector<Value *, 8> CallArgs(Call->args());
  ArrayRef<Value *> FieldArgs(Result.FieldSet.getArrayRef());
  FunctionCallee CallTarget(Call->getFunctionType(), Call->getCalledOperand());

  // Create the statepoint given all the arguments
  GCStatepointInst *Token = nullptr;
  if (auto *CI = dyn_cast<CallInst>(Call)) {
    CallInst *SPCall = Builder.CreateCJGCStatepointCall(
        StatepointID, NumPatchBytes, CallTarget, Flags, CallArgs, GCArgs,
        FieldArgs, "token");

    // Lowering a statepoint as a tail call drops the caller's return sequence.
    // This includes musttail: the statepoint has other operands than the caller,
    // and the frame must stay on the stack for its stack map.
    SPCall->setTailCallKind(CI->isNoTailCall() ? CallInst::TCK_NoTail
                                               : CallInst::TCK_None);
    SPCall->setCallingConv(CI->getCallingConv());

    // set up function attrs directly on statepoint and return attrs later for
    // gc_result intrinsic.
    SPCall->setAttributes(legalizeCallAttributes(CI, SPCall->getAttributes()));

    SPCall->addParamAttr(
        GCStatepointInst::CalledFunctionPos,
        Attribute::get(Builder.getContext(), Attribute::ElementType,
                       Call->getFunctionType()));

    Token = cast<GCStatepointInst>(SPCall);

    // Put the following gc_result and gc_relocate calls immediately after the
    // the old call (which we're about to delete)
    assert(CI->getNextNode() && "Not a terminator, must have next!");
    Builder.SetInsertPoint(CI->getNextNode());
    setStatepointDebugLocation(Builder, CI);
  } else {
    auto *II = cast<InvokeInst>(Call);

    // Insert the new invoke into the old block.  We'll remove the old one in a
    // moment at which point this will become the new terminator for the
    // original block.
    // Build the invoke on llvm.cj.gc.statepoint, matching the call path:
    // same argument layout and the same "gc-live" and "struct-live" bundles.
    // The generic gc.statepoint invoke dropped struct-live, so GC refs held in
    // stack structs were not reported at invoke safepoints.
    Function *SPFn = Intrinsic::getOrInsertDeclaration(
        II->getModule(), Intrinsic::cj_gc_statepoint);
    SmallVector<Value *, 8> SPArgs;
    SPArgs.push_back(Builder.getInt64(StatepointID));
    SPArgs.push_back(Builder.getInt32(NumPatchBytes));
    SPArgs.push_back(CallTarget.getCallee());
    SPArgs.push_back(Builder.getInt32(CallArgs.size()));
    SPArgs.push_back(Builder.getInt32(Flags));
    SPArgs.append(CallArgs.begin(), CallArgs.end());
    SmallVector<OperandBundleDef, 2> SPBundles;
    if (!GCArgs.empty())
      SPBundles.emplace_back("gc-live", GCArgs);
    if (!FieldArgs.empty())
      SPBundles.emplace_back("struct-live", FieldArgs);
    InvokeInst *SPInvoke =
        Builder.CreateInvoke(SPFn, II->getNormalDest(), II->getUnwindDest(),
                             SPArgs, SPBundles, "token");

    SPInvoke->setCallingConv(II->getCallingConv());

    // set up function attrs directly on statepoint and return attrs later for
    // gc_result intrinsic.
    SPInvoke->setAttributes(
        legalizeCallAttributes(II, SPInvoke->getAttributes()));

    SPInvoke->addParamAttr(
        GCStatepointInst::CalledFunctionPos,
        Attribute::get(Builder.getContext(), Attribute::ElementType,
                       Call->getFunctionType()));

    Token = cast<GCStatepointInst>(SPInvoke);

    // Generate gc relocates in exceptional path
    BasicBlock *UnwindBlock = II->getUnwindDest();
    assert((BasePtrs.empty() || (!isa<PHINode>(UnwindBlock->begin()) &&
                                 UnwindBlock->getUniquePredecessor())) &&
           "can't safely insert in this block!");

    Builder.SetInsertPoint(&*UnwindBlock->getFirstInsertionPt());
    Builder.SetCurrentDebugLocation(II->getDebugLoc());

    // Attach exceptional gc relocates to the landingpad.
    Instruction *ExceptionalToken = UnwindBlock->getLandingPadInst();
    Result.UnwindToken = ExceptionalToken;

    CreateGCRelocates(LiveVariables, BasePtrs, ExceptionalToken, Builder);

    // Generate gc relocates and returns for normal block
    BasicBlock *NormalDest = II->getNormalDest();
    assert((BasePtrs.empty() || (!isa<PHINode>(NormalDest->begin()) &&
                                 NormalDest->getUniquePredecessor())) &&
           "can't safely insert in this block!");

    Builder.SetInsertPoint(&*NormalDest->getFirstInsertionPt());

    // gc relocates will be generated later as if it were regular call
    // statepoint
  }
  assert(Token && "Should be set in one of the above branches!");

  Token->setName("token");
  if (!Call->getType()->isVoidTy() && !Call->use_empty()) {
    StringRef Name = Call->hasName() ? Call->getName() : "";
    CallInst *GCResult = Builder.CreateCJGCResult(Token, Call->getType(), Name);
    GCResult->setAttributes(
        AttributeList::get(GCResult->getContext(), AttributeList::ReturnIndex,
                           Call->getAttributes().getRetAttrs()));

    // We cannot RAUW or delete CS.getInstruction() because it could be in the
    // live set of some other safepoint, in which case that safepoint's
    // SafepointRecord will hold a raw pointer to this
    // llvm::Instruction.  Instead, we defer the replacement and deletion to
    // after the live sets have been made explicit in the IR, and we no longer
    // have raw pointers to worry about.
    Replacements.emplace_back(DeferredReplacement::createRAUW(Call, GCResult));
  } else {
    Replacements.emplace_back(DeferredReplacement::createDelete(Call));
  }

  Result.StatepointToken = Token;

  // Second, create a gc.relocate for every live variable
  CreateGCRelocates(LiveVariables, BasePtrs, Token, Builder);
}

// Replace an existing gc.statepoint with a new one and a set of gc.relocates
// which make the relocations happening at this safepoint explicit.
//
// WARNING: Does not do any fixup to adjust users of the original live
// values.  That's the callers responsibility.
static void
makeStatepointExplicit(CallBase *Call,
                       SafepointRecord &Result,
                       std::vector<DeferredReplacement> &Replacements,
                       const PointerToBaseTy &PointerToBase) {
  const auto &LiveSet = Result.LiveSet;

  // Convert to vector for efficient cross referencing.
  SmallVector<Value *, 64> BaseVec, LiveVec;
  LiveVec.reserve(LiveSet.size());
  BaseVec.reserve(LiveSet.size());
  for (Value *L : LiveSet) {
    LiveVec.push_back(L);
    assert(PointerToBase.count(L));
    Value *Base = PointerToBase.find(L)->second;
    BaseVec.push_back(Base);
  }
  assert(LiveVec.size() == BaseVec.size());

  // Do the actual rewriting and delete the old statepoint
  makeStatepointExplicitImpl(Call, BaseVec, LiveVec, Result, Replacements);
}

// Helper function for the relocationViaAlloca.
//
// It receives iterator to the statepoint gc relocates and emits a store to the
// assigned location (via allocaMap) for the each one of them.  It adds the
// visited values into the visitedLiveValues set, which we will later use them
// for validation checking.
static void
insertRelocationStores(iterator_range<Value::user_iterator> GCRelocs,
                       DenseMap<Value *, AllocaInst *> &AllocaMap,
                       [[maybe_unused]] DenseSet<Value *> &VisitedLiveValues) {
  auto insertStore = [&](Value *OriginalValue, Instruction *Relocate) {
    assert(AllocaMap.count(OriginalValue));
    Value *Alloca = AllocaMap[OriginalValue];

    // Emit store into the related alloca
    // All gc_relocates are i8 addrspace(1)* typed, and it must be bitcasted to
    // the correct type according to alloca.
    assert(Relocate->getNextNode() &&
           "Should always have one since it's not a terminator");
    IRBuilder<> Builder(Relocate->getNextNode());
    Value *CastedRelocatedValue = Builder.CreateBitCast(
        Relocate, cast<AllocaInst>(Alloca)->getAllocatedType(),
        suffixed_name_or(Relocate, ".casted", ""));

    auto RelocIt = cast<Instruction>(CastedRelocatedValue)->getIterator();
    new StoreInst(CastedRelocatedValue, Alloca, std::next(RelocIt));

#ifndef NDEBUG
    VisitedLiveValues.insert(OriginalValue);
#endif
  };

  for (User *U : GCRelocs) {
    if (auto Relocate = dyn_cast<GCRelocateInst>(U)) {
      insertStore(Relocate->getDerivedPtr(), Relocate);
    }
  }
}

// Helper function for the "relocationViaAlloca". Similar to the
// "insertRelocationStores" but works for rematerialized values.
static void insertRematerializationStores(
    const RematerializedValueMapTy &RematerializedValues,
    DenseMap<Value *, AllocaInst *> &AllocaMap,
    [[maybe_unused]] DenseSet<Value *> &VisitedLiveValues) {
  for (auto RematerializedValuePair : RematerializedValues) {
    Instruction *RematerializedValue = RematerializedValuePair.first;
    Value *OriginalValue = RematerializedValuePair.second;

    assert(AllocaMap.count(OriginalValue) &&
           "Can not find alloca for rematerialized value");
    Value *Alloca = AllocaMap[OriginalValue];

    new StoreInst(RematerializedValue, Alloca,
                  std::next(RematerializedValue->getIterator()));

#ifndef NDEBUG
    VisitedLiveValues.insert(OriginalValue);
#endif
  }
}

static void replaceUsesOfWith(Instruction *I, Value *From, Value *To) {
  if (From == To)
    return;

  if (I->getMetadata("noreloc"))
    return;

  assert((!isa<Constant>(I) || isa<GlobalValue>(I)) &&
         "Cannot call replaceUsesOfWith on a constant!");

  unsigned StructLiveBegin = 0;
  unsigned StructLiveEnd = 0;
  bool HasStructLive = false;
  if (auto Statepoint = dyn_cast_or_null<GCStatepointInst>(I)) {
    if (!Statepoint->struct_args().empty()) {
      StructLiveBegin =
          Statepoint->struct_args_begin() - Statepoint->arg_begin();
      StructLiveEnd = Statepoint->struct_args_end() - Statepoint->arg_begin();
      HasStructLive = true;
    }
  }

  for (unsigned i = 0, E = I->getNumOperands(); i != E; ++i) {
    if (I->getOperand(i) == From) {
      if (HasStructLive && i >= StructLiveBegin && i < StructLiveEnd)
        continue;

      I->setOperand(i, To);
    }
  }
  if (auto DVI = dyn_cast_or_null<DbgVariableIntrinsic>(I)) {
    if (is_contained(DVI->location_ops(), From)) {
      DVI->replaceVariableLocationOp(From, To);
    }
  }
}

// Block insertion points include leading debug records. Keep ordinary
// instructions after those records, as with Instruction::getIterator().
static BasicBlock::iterator afterDebugRecords(BasicBlock::iterator Pos) {
  Pos.setHeadBit(false);
  return Pos;
}

/// Do all the relocation update via allocas and mem2reg
static void relocationViaAlloca(Function &F, DominatorTree &DT,
                                ArrayRef<Value *> Live,
                                ArrayRef<SafepointRecord> Records) {
#ifndef NDEBUG
  // record initial number of (static) allocas; we'll check we have the same
  // number when we get done.
  int InitialAllocaNum = 0;
  for (Instruction &I : F.getEntryBlock())
    if (isa<AllocaInst>(I))
      InitialAllocaNum++;
#endif

  if (Live.empty())
    return;

  DenseMap<const Instruction *, unsigned> InstOrder;
  InstOrder.reserve(F.getInstructionCount());
  unsigned NextInstOrder = 0;
  for (BasicBlock &BB : F)
    for (Instruction &I : BB)
      InstOrder[&I] = NextInstOrder++;

  // Live contains each original definition exactly once, including values
  // rematerialized after a statepoint but not present in any gc-live bundle.
  DenseMap<Value *, AllocaInst *> AllocaMap;
  AllocaMap.reserve(Live.size());
  SmallVector<AllocaInst *, 200> PromotableAllocas;
  PromotableAllocas.reserve(Live.size());
  const DataLayout &DL = F.getParent()->getDataLayout();
  for (Value *V : Live) {
    auto *Alloca = new AllocaInst(
        V->getType(), DL.getAllocaAddrSpace(), "",
        afterDebugRecords(F.getEntryBlock().getFirstNonPHIIt()));
    AllocaMap[V] = Alloca;
    PromotableAllocas.push_back(Alloca);
  }

  // The next two loops are part of the same conceptual operation.  We need to
  // insert a store to the alloca after the original def and at each
  // redefinition.  We need to insert a load before each use.  These are split
  // into distinct loops for performance reasons.

  // Update gc pointer after each statepoint: either store a relocated value or
  // null (if no relocated value was found for this gc pointer and it is not a
  // gc_result).  This must happen before we update the statepoint with load of
  // alloca otherwise we lose the link between statepoint and old def.
  for (const auto &Info : Records) {
    Value *Statepoint = Info.StatepointToken;

    // This will be used for consistency check
    DenseSet<Value *> VisitedLiveValues;

    // Insert stores for normal statepoint gc relocates
    insertRelocationStores(Statepoint->users(), AllocaMap, VisitedLiveValues);

    // In case if it was invoke statepoint
    // we will insert stores for exceptional path gc relocates.
    if (isa<InvokeInst>(Statepoint)) {
      insertRelocationStores(Info.UnwindToken->users(), AllocaMap,
                             VisitedLiveValues);
    }

    // Do similar thing with rematerialized values
    insertRematerializationStores(Info.RematerializedValues, AllocaMap,
                                  VisitedLiveValues);
  }

  // Update use with load allocas and add store for gc_relocated.
  for (auto Pair : AllocaMap) {
    Value *Def = Pair.first;
    AllocaInst *Alloca = Pair.second;

    // We pre-record the uses of allocas so that we dont have to worry about
    // later update that changes the user information..

    SmallVector<Instruction *, 20> Uses;
    // PERF: trade a linear scan for repeated reallocation
    Uses.reserve(Def->getNumUses());
    for (User *U : Def->users()) {
      if (!isa<ConstantExpr>(U)) {
        // If the def has a ConstantExpr use, then the def is either a
        // ConstantExpr use itself or null.  In either case
        // (recursively in the first, directly in the second), the oop
        // it is ultimately dependent on is null and this particular
        // use does not need to be fixed up.
        Uses.push_back(cast<Instruction>(U));
      }
    }

    llvm::sort(Uses, [&](Instruction *L, Instruction *R) {
      return InstOrder.lookup(L) < InstOrder.lookup(R);
    });
    auto Last = std::unique(Uses.begin(), Uses.end());
    Uses.erase(Last, Uses.end());

    for (Instruction *Use : Uses) {
      if (isa<PHINode>(Use)) {
        PHINode *Phi = cast<PHINode>(Use);
        for (unsigned i = 0; i < Phi->getNumIncomingValues(); i++) {
          if (Def == Phi->getIncomingValue(i)) {
            LoadInst *Load = new LoadInst(
                Alloca->getAllocatedType(), Alloca, "",
                Phi->getIncomingBlock(i)->getTerminator()->getIterator());
            Phi->setIncomingValue(i, Load);
          }
        }
      } else {
        LoadInst *Load = new LoadInst(Alloca->getAllocatedType(), Alloca, "",
                                      Use->getIterator());
        replaceUsesOfWith(Use, Def, Load);
      }
    }

    // Emit store for the initial gc value.  Store must be inserted after load,
    // otherwise store will be in alloca's use list and an extra load will be
    // inserted before it.
    StoreInst *Store = new StoreInst(Def, Alloca, /*volatile*/ false,
                                     DL.getABITypeAlign(Def->getType()));
    if (Instruction *Inst = dyn_cast<Instruction>(Def)) {
      if (InvokeInst *Invoke = dyn_cast<InvokeInst>(Inst)) {
        // InvokeInst is a terminator so the store need to be inserted into its
        // normal destination block.
        BasicBlock *NormalDest = Invoke->getNormalDest();
        Store->insertBefore(afterDebugRecords(NormalDest->getFirstNonPHIIt()));
      } else {
        assert(!Inst->isTerminator() &&
               "The only terminator that can produce a value is "
               "InvokeInst which is handled above.");
        Store->insertAfter(Inst);
      }
    } else {
      assert(isa<Argument>(Def));
      Store->insertAfter(cast<Instruction>(Alloca));
    }
  }

  assert(AllocaMap.size() == Live.size() && "duplicate relocation slot");
  PromoteMemToReg(PromotableAllocas, DT);

#ifndef NDEBUG
  for (auto &I : F.getEntryBlock())
    if (isa<AllocaInst>(I))
      InitialAllocaNum--;
  assert(InitialAllocaNum == 0 && "We must not introduce any extra allocas");
#endif
}

/// Insert holders so that each Value is obviously live through the entire
/// lifetime of the call.
static void insertUseHolderAfter(CallBase *Call, const ArrayRef<Value *> Values,
                                 SmallVectorImpl<CallInst *> &Holders) {
  if (Values.empty())
    // No values to hold live, might as well not insert the empty holder
    return;

  Module *M = Call->getModule();
  // Use a dummy vararg function to actually hold the values live
  FunctionCallee Func = M->getOrInsertFunction(
      "__tmp_use", FunctionType::get(Type::getVoidTy(M->getContext()), true));
  if (isa<CallInst>(Call)) {
    // For call safepoints insert dummy calls right after safepoint
    Holders.push_back(
        CallInst::Create(Func, Values, "", std::next(Call->getIterator())));
    return;
  }
  // For invoke safepooints insert dummy calls both in normal and
  // exceptional destination blocks
  auto *II = cast<InvokeInst>(Call);
  for (BasicBlock *Dest : {II->getNormalDest(), II->getUnwindDest()})
    Holders.push_back(CallInst::Create(
        Func, Values, "", afterDebugRecords(Dest->getFirstInsertionPt())));
}

static unsigned computeArrayTypeOffsets(ArrayType *AT,
                                        MapVector<uint64_t, bool> &StructDL,
                                        const DataLayout &DL,
                                        uint64_t BaseOff) {
  unsigned GCFieldNum = 0;
  uint64_t Size = AT->getNumElements();
  Type *ElementType = AT->getArrayElementType();
  uint64_t ElementSize = DL.getTypeAllocSize(ElementType).getFixedValue();
  if (isGCPointerType(ElementType)) {
    for (unsigned Index = 0; Index < Size; Index++) {
      uint64_t EleOff = BaseOff + Index * ElementSize;
      StructDL[EleOff] = true;
    }
    GCFieldNum += Size;
  } else if (StructType *ArrayStruct = dyn_cast<StructType>(ElementType)) {
    for (unsigned Index = 0; Index < Size; Index++) {
      GCFieldNum += computeStructTypeOffsets(ArrayStruct, StructDL, DL,
                                             BaseOff + Index * ElementSize);
    }
  } else if (ArrayType *NestedArray = dyn_cast<ArrayType>(ElementType)) {
    for (unsigned Index = 0; Index < Size; Index++) {
      GCFieldNum += computeArrayTypeOffsets(NestedArray, StructDL, DL,
                                            BaseOff + Index * ElementSize);
    }
  }
  return GCFieldNum;
}

// StructDL: <Offset(Int64), IsGCPointer(Bool)>
// Given a StrcutType and Calculate the GCPointer layout and return the
// number of gcptr fields.
unsigned llvm::computeStructTypeOffsets(StructType *ST,
                                         MapVector<uint64_t, bool> &StructDL,
                                         const DataLayout &DL,
                                         uint64_t BaseOff) {
  unsigned GCFieldNum = 0;
  const StructLayout *Layout = DL.getStructLayout(ST);
  for (uint32_t STNum = 0; STNum < ST->getNumElements(); STNum++) {
    auto Offset = Layout->getElementOffset(STNum) + BaseOff;
    auto ET = ST->getElementType(STNum);
    if (auto PT = dyn_cast<PointerType>(ET)) {
      if (isGCPointerType(PT)) {
        StructDL[Offset] = true;
        GCFieldNum++;
      }
    } else if (auto EST = dyn_cast<StructType>(ET)) {
      GCFieldNum += computeStructTypeOffsets(EST, StructDL, DL, Offset);
    } else if (auto EAT = dyn_cast<ArrayType>(ET)) {
      GCFieldNum += computeArrayTypeOffsets(EAT, StructDL, DL, Offset);
    } else {
      StructDL[Offset] = false;
    }
  }
  return GCFieldNum;
}

static void computeStructTypeLayouts(Function &F,
                                     AllocaAnalysisData &AllocaData) {
  // CJIRVerifier.cpp::isRegisteredSubObjectCopy relies on this whole recursive
  // registration surface for entry-block struct allocas.  Registering only a
  // subset of nested GC slots would silently weaken that admission premise;
  // keep nested-struct-layout.ll as the cross-pass tripwire.
  // Collect all AllocaInsts
  for (auto &I : F.getEntryBlock()) {
    auto *AI = dyn_cast<AllocaInst>(&I);
    if (!AI)
      continue;

    auto *ST = dyn_cast<StructType>(AI->getAllocatedType());
    if (ST && containsGCPtrType(ST)) {
      unsigned GCFieldNum =
          computeStructTypeOffsets(ST, AllocaData.StructLayoutGCPtrMap[AI],
                                   F.getParent()->getDataLayout());
      if (GCFieldNum > StructContainGCFieldThreshold)
        AllocaData.LargeStructs.insert(AI);

      AllocaData.StructGCFieldNum[AI] = GCFieldNum;
      AllocaData.Structs.insert(AI);
    }
  }
}

// Calculate the mapping table between phi and alloca.
static void computePHINodeToAllocaInsts(Function &F,
                                        PhiToAllocasTy &PhiToAllocasMap) {
  // clean up before use PhiToAllocasMap.
  PhiToAllocasMap.clear();
  for (auto &I : instructions(F)) {
    if (!isa<PHINode>(&I) && !isa<SelectInst>(&I)) {
      continue;
    }
    if (!I.getType()->isPointerTy()) {
      continue;
    }
    SetVector<Value *> BaseSet;
    if (!findAllocaInsts(&I, BaseSet)) {
      continue;
    }
    PhiToAllocasMap.insert({&I, BaseSet});
  }
}

static void computeAllocaAnalysisData(Function &F,
                                      AllocaAnalysisData &AllocaData) {
  computeStructTypeLayouts(F, AllocaData);
  computePHINodeToAllocaInsts(F, AllocaData.PhiToAllocasMap);
}

static bool isNoopCast(CastInst *CI, const DataLayout &DL) {
  return CI->isNoopCast(DL) || isa<AddrSpaceCastInst>(CI);
}

// Helper function for the "rematerializeLiveValues". It walks use chain
// starting from the "CurrentValue" until it reaches the root of the chain, i.e.
// the base or a value it cannot process. Only "simple" values are processed
// (currently it is GEP's and casts). The returned root is  examined by the
// callers of findRematerializableChainToBasePointer.  Fills "ChainToBase" array
// with all visited values.
static Value *findRematerializableChainToBasePointer(
    SmallVectorImpl<Instruction *> &ChainToBase, Value *CurrentValue) {
  if (GetElementPtrInst *GEP = dyn_cast<GetElementPtrInst>(CurrentValue)) {
    ChainToBase.push_back(GEP);
    return findRematerializableChainToBasePointer(ChainToBase,
                                                  GEP->getPointerOperand());
  }

  if (CastInst *CI = dyn_cast<CastInst>(CurrentValue)) {
    if (!isNoopCast(CI, CI->getModule()->getDataLayout()))
      return CI;

    ChainToBase.push_back(CI);
    return findRematerializableChainToBasePointer(ChainToBase,
                                                  CI->getOperand(0));
  }

  // We have reached the root of the chain, which is either equal to the base or
  // is the first unsupported value along the use chain.
  return CurrentValue;
}

// Helper function for the "rematerializeLiveValues". Compute cost of the use
// chain we are going to rematerialize.
static InstructionCost
chainToBasePointerCost(SmallVectorImpl<Instruction *> &Chain,
                       TargetTransformInfo &TTI) {
  InstructionCost Cost = 0;

  for (Instruction *Instr : Chain) {
    if (CastInst *CI = dyn_cast<CastInst>(Instr)) {
      assert(isNoopCast(CI, CI->getModule()->getDataLayout()) &&
             "non noop cast is found during rematerialization");

      Type *SrcTy = CI->getOperand(0)->getType();
      Cost += TTI.getCastInstrCost(CI->getOpcode(), CI->getType(), SrcTy,
                                   TTI::getCastContextHint(CI),
                                   TargetTransformInfo::TCK_SizeAndLatency, CI);
    } else if (GetElementPtrInst *GEP = dyn_cast<GetElementPtrInst>(Instr)) {
      // Cost of the address calculation
      Type *ValTy = GEP->getSourceElementType();
      Cost += TTI.getAddressComputationCost(
          ValTy, nullptr, nullptr, TargetTransformInfo::TCK_SizeAndLatency);

      // And cost of the GEP itself
      // TODO: Use TTI->getGEPCost here (it exists, but appears to be not
      //       allowed for the external usage)
      if (!GEP->hasAllConstantIndices())
        Cost += 2;
    } else {
      llvm_unreachable("unsupported instruction type during rematerialization");
    }
  }

  return Cost;
}

static bool AreEquivalentPhiNodes(PHINode &OrigRootPhi,
                                  PHINode &AlternateRootPhi) {
  unsigned PhiNum = OrigRootPhi.getNumIncomingValues();
  if (PhiNum != AlternateRootPhi.getNumIncomingValues() ||
      OrigRootPhi.getParent() != AlternateRootPhi.getParent())
    return false;
  // Map of incoming values and their corresponding basic blocks of
  // OrigRootPhi.
  SmallDenseMap<Value *, BasicBlock *, 8> CurrentIncomingValues;
  for (unsigned i = 0; i < PhiNum; i++)
    CurrentIncomingValues[OrigRootPhi.getIncomingValue(i)] =
        OrigRootPhi.getIncomingBlock(i);

  // Both current and base PHIs should have same incoming values and
  // the same basic blocks corresponding to the incoming values.
  for (unsigned i = 0; i < PhiNum; i++) {
    auto CIVI =
        CurrentIncomingValues.find(AlternateRootPhi.getIncomingValue(i));
    if (CIVI == CurrentIncomingValues.end())
      return false;
    BasicBlock *CurrentIncomingBB = CIVI->second;
    if (CurrentIncomingBB != AlternateRootPhi.getIncomingBlock(i))
      return false;
  }
  return true;
}

// Find derived pointers that can be recomputed cheap enough and fill
// RematerizationCandidates with such candidates.
static void
findRematerializationCandidates(const PointerToBaseTy &PointerToBase,
                                RematCandTy &RematerizationCandidates,
                                TargetTransformInfo &TTI) {
  const unsigned int ChainLengthThreshold = 10;

  for (auto [Derived, Base] : PointerToBase) {
    // Consider only derived pointers.
    if (Derived == Base)
      continue;

    // For each live pointer find its defining chain.
    SmallVector<Instruction *, 3> ChainToBase;
    Value *RootOfChain =
        findRematerializableChainToBasePointer(ChainToBase, Derived);

    // Nothing to do, or chain is too long
    if (ChainToBase.size() == 0 || ChainToBase.size() > ChainLengthThreshold)
      continue;

    // Handle the scenario where the RootOfChain is not equal to the
    // Base Value, but they are essentially the same phi values.
    if (RootOfChain != Base) {
      PHINode *OrigRootPhi = dyn_cast<PHINode>(RootOfChain);
      PHINode *AlternateRootPhi = dyn_cast<PHINode>(Base);
      if (!OrigRootPhi || !AlternateRootPhi)
        continue;
      // PHI nodes that have the same incoming values, and belonging to the same
      // basic blocks are essentially the same SSA value.  When the original phi
      // has incoming values with different base pointers, the original phi is
      // marked as conflict, and an additional `AlternateRootPhi` with the same
      // incoming values get generated by the findBasePointer function. We need
      // to identify the newly generated AlternateRootPhi (.base version of phi)
      // and RootOfChain (the original phi node itself) are the same, so that we
      // can rematerialize the gep and casts. This is a workaround for the
      // deficiency in the findBasePointer algorithm.
      if (!AreEquivalentPhiNodes(*OrigRootPhi, *AlternateRootPhi))
        continue;
    }
    // Compute cost of this chain.
    InstructionCost Cost = chainToBasePointerCost(ChainToBase, TTI);
    // Neither use-site nor post-statepoint rematerialization accepts these.
    if (Cost >= RematerializationThreshold)
      continue;
    // TODO: We can also account for cases when we will be able to remove some
    //       of the rematerialized values by later optimization passes. I.e if
    //       we rematerialized several intersecting chains. Or if original
    //       values don't have any uses besides this statepoint.

    // Ok, there is a candidate.
    RematerizlizationCandidateRecord Record;
    Record.ChainToBase = std::move(ChainToBase);
    Record.RootOfChain = RootOfChain;
    Record.Cost = Cost;
    RematerizationCandidates.insert({Derived, std::move(Record)});
  }
}

// Utility function which clones all instructions from "ChainToBase"
// and inserts them before "InsertBefore". Returns rematerialized value
// which should be used after statepoint.
static Instruction *rematerializeChain(ArrayRef<Instruction *> ChainToBase,
                                       Instruction *InsertBefore,
                                       Value *RootOfChain,
                                       Value *AlternateLiveBase) {
  Instruction *LastClonedValue = nullptr;
  Instruction *LastValue = nullptr;
  // Walk backwards to visit top-most instructions first.
  for (Instruction *Instr :
       make_range(ChainToBase.rbegin(), ChainToBase.rend())) {
    // Only GEP's and casts are supported as we need to be careful to not
    // introduce any new uses of pointers not in the liveset.
    // Note that it's fine to introduce new uses of pointers which were
    // otherwise not used after this statepoint.
    assert(isa<GetElementPtrInst>(Instr) || isa<CastInst>(Instr));
    Instruction *ClonedValue = Instr->clone();
    ClonedValue->insertBefore(InsertBefore->getIterator());
    ClonedValue->setName(Instr->getName() + ".remat");
    Instruction *PrevInst = ClonedValue->getPrevNode();
    while (PrevInst && isa<DbgInfoIntrinsic>(PrevInst))
      PrevInst = PrevInst->getPrevNode();
    if (PrevInst)
      ClonedValue->setDebugLoc(PrevInst->getDebugLoc());

    // If it is not first instruction in the chain then it uses previously
    // cloned value. We should update it to use cloned value.
    if (LastClonedValue) {
      assert(LastValue);
      ClonedValue->replaceUsesOfWith(LastValue, LastClonedValue);
#ifndef NDEBUG
      for (auto *OpValue : ClonedValue->operand_values()) {
        // Assert that cloned instruction does not use any instructions from
        // this chain other than LastClonedValue
        assert(!is_contained(ChainToBase, OpValue) &&
               "incorrect use in rematerialization chain");
        // Assert that the cloned instruction does not use the RootOfChain
        // or the AlternateLiveBase.
        assert(OpValue != RootOfChain && OpValue != AlternateLiveBase);
      }
#endif
    } else {
      // For the first instruction, replace the use of unrelocated base i.e.
      // RootOfChain/OrigRootPhi, with the corresponding PHI present in the
      // live set. They have been proved to be the same PHI nodes.  Note
      // that the *only* use of the RootOfChain in the ChainToBase list is
      // the first Value in the list.
      if (RootOfChain != AlternateLiveBase)
        ClonedValue->replaceUsesOfWith(RootOfChain, AlternateLiveBase);
    }
    LastClonedValue = ClonedValue;
    LastValue = Instr;
  }
  assert(LastClonedValue);
  return LastClonedValue;
}

// A PHI operand is used on its incoming edge. Only clone constant-offset
// GEPs on an unconditional edge, after any calls in the predecessor. The
// only external SSA operand is then the actual live base, which relocation
// will update in the usual way. Validate all edges before changing any use.
static bool canRematerializeOnEdges(Instruction *Cand, Value *Base,
                                     ArrayRef<Instruction *> Chain,
                                     DominatorTree &DT) {
  if (Chain.back()->getOperand(0) != Base || !Base->getType()->isPointerTy() ||
      Base->getType()->getPointerAddressSpace() != 1)
    return false;
  for (Instruction *I : Chain) {
    auto *GEP = dyn_cast<GetElementPtrInst>(I);
    if (!GEP || !GEP->getType()->isPointerTy() ||
        !GEP->hasAllConstantIndices() || GEP->hasMetadataOtherThanDebugLoc())
      return false;
  }
  for (Use &U : Cand->uses()) {
    auto *Phi = dyn_cast<PHINode>(U.getUser());
    if (!Phi || Phi->getMetadata("noreloc"))
      return false;
    Instruction *Term = Phi->getIncomingBlock(U)->getTerminator();
    if (!isa<UncondBrInst>(Term) || !DT.dominates(Cand, Term) ||
        !DT.dominates(Base, Term))
      return false;
  }
  return true;
}

// Try to rematerialize derived pointers immediately before their uses
// (instead of rematerializing after every statepoint it is live through).
// This can be beneficial when derived pointer is live across many
// statepoints, but uses are rare.
static void
rematerializeLiveValuesAtUses(RematCandTy &RematerizationCandidates,
                              MutableArrayRef<SafepointRecord> Records,
                              PointerToBaseTy &PointerToBase,
                              DominatorTree &DT) {
  if (!RematDerivedAtUses || RematerizationCandidates.empty())
    return;

  SmallPtrSet<Value *, 32> LiveValuesToBeDeleted;

  LLVM_DEBUG(dbgs() << "Rematerialize derived pointers at uses, "
                    << "Num statepoints: " << Records.size() << '\n');

  for (auto &It : RematerizationCandidates) {
    Instruction *Cand = cast<Instruction>(It.first);
    auto &Record = It.second;

    if (Cand->user_empty())
      continue;

    if (Cand->hasOneUse())
      if (auto *U = dyn_cast<Instruction>(*Cand->user_begin()))
        if (U->getParent() == Cand->getParent())
          continue;

    LLVM_DEBUG(dbgs() << "Trying cand " << *Cand << " ... ");

    // Count of rematerialization instructions we introduce is equal to number
    // of candidate uses.
    // Count of rematerialization instructions we eliminate is equal to number
    // of statepoints it is live through.
    // Consider transformation profitable if latter is greater than former
    // (in other words, we create less than eliminate).
    unsigned NumLiveStatepoints = llvm::count_if(
        Records, [Cand](const auto &R) { return R.LiveSet.contains(Cand); });
    unsigned NumUses = Cand->getNumUses();

    LLVM_DEBUG(dbgs() << "Num uses: " << NumUses << " Num live statepoints: "
                      << NumLiveStatepoints << " ");

    if (NumLiveStatepoints < NumUses) {
      LLVM_DEBUG(dbgs() << "not profitable\n");
      continue;
    }

    // If rematerialization is 'free', then favor rematerialization at
    // uses as it generally shortens live ranges.
    if (NumLiveStatepoints == NumUses && Record.Cost > 0) {
      LLVM_DEBUG(dbgs() << "not profitable\n");
      continue;
    }

    LLVM_DEBUG(dbgs() << "looks profitable\n");

    // ChainToBase may contain another remat candidate (as a sub chain) which
    // has been rewritten by now. Need to recollect chain to have up to date
    // value.
    if (Record.ChainToBase.size() > 1) {
      Record.ChainToBase.clear();
      findRematerializableChainToBasePointer(Record.ChainToBase, Cand);
    }

    Value *Base = PointerToBase.lookup(Cand);
    bool OnEdges = llvm::any_of(Cand->users(),
                                [](User *U) { return isa<PHINode>(U); });
    if (OnEdges &&
        (Record.RootOfChain != Base ||
         !canRematerializeOnEdges(Cand, Base, Record.ChainToBase, DT) ||
         llvm::any_of(Records, [&](const SafepointRecord &R) {
           return R.LiveSet.contains(Cand) && !R.LiveSet.contains(Base);
         })))
      continue;

    // Eliminate every use so no liveness recomputation is needed. PHIs
    // require updating only this incoming operand, never the other edges.
    while (!Cand->user_empty()) {
      Use &U = *Cand->use_begin();
      Instruction *UserI = cast<Instruction>(U.getUser());
      Instruction *InsertBefore = UserI;
      if (OnEdges)
        InsertBefore =
            cast<PHINode>(UserI)->getIncomingBlock(U)->getTerminator();
      Instruction *RematChain = rematerializeChain(
          Record.ChainToBase, InsertBefore, Record.RootOfChain, Base);
      if (OnEdges)
        U.set(RematChain);
      else
        UserI->replaceUsesOfWith(Cand, RematChain);
      PointerToBase[RematChain] = Base;
    }
    LiveValuesToBeDeleted.insert(Cand);
  }

  LLVM_DEBUG(dbgs() << "Rematerialized " << LiveValuesToBeDeleted.size()
                    << " derived pointers\n");
  if (!LiveValuesToBeDeleted.empty()) {
    // Compact each ordered container once, even for many cheap candidates.
    RematerizationCandidates.remove_if([&](const auto &P) {
      return LiveValuesToBeDeleted.contains(P.first);
    });
    for (auto &R : Records)
      R.LiveSet.remove_if([&](Value *V) {
        if (!LiveValuesToBeDeleted.contains(V))
          return false;
        assert(V->use_empty() && R.LiveSet.contains(PointerToBase.lookup(V)));
        return true;
      });

    // Recollect remaining chains whose sub-chains may have been rewritten.
    for (auto &P : RematerizationCandidates) {
      auto &R = P.second;
      if (R.ChainToBase.size() > 1) {
        R.ChainToBase.clear();
        findRematerializableChainToBasePointer(R.ChainToBase, P.first);
      }
    }
  }
}

static void rematerializeLiveValues(CallBase *Call, Value *LiveValue,
                                    SafepointRecord &Info,
                                    PointerToBaseTy &PointerToBase,
                                    RematerizlizationCandidateRecord &Record) {
  // Clone instructions and record them inside "Info" structure.

  // Different cases for calls and invokes. For invokes we need to clone
  // instructions both on normal and unwind path.
  if (isa<CallInst>(Call)) {
    Instruction *InsertBefore = Call->getNextNode();
    assert(InsertBefore);
    Instruction *RematerializedValue =
        rematerializeChain(Record.ChainToBase, InsertBefore, Record.RootOfChain,
                           PointerToBase[LiveValue]);
    Info.RematerializedValues[RematerializedValue] = LiveValue;
  } else {
    auto *Invoke = cast<InvokeInst>(Call);

    Instruction *NormalInsertBefore =
        &*Invoke->getNormalDest()->getFirstInsertionPt();
    Instruction *UnwindInsertBefore =
        &*Invoke->getUnwindDest()->getFirstInsertionPt();

    Instruction *NormalRematerializedValue =
        rematerializeChain(Record.ChainToBase, NormalInsertBefore,
                           Record.RootOfChain, PointerToBase[LiveValue]);
    Instruction *UnwindRematerializedValue =
        rematerializeChain(Record.ChainToBase, UnwindInsertBefore,
                           Record.RootOfChain, PointerToBase[LiveValue]);

    Info.RematerializedValues[NormalRematerializedValue] = LiveValue;
    Info.RematerializedValues[UnwindRematerializedValue] = LiveValue;
  }
}

// From the statepoint live set pick values that are cheaper to recompute then
// to relocate. Remove this values from the live set, rematerialize them after
// statepoint and record them in "Info" structure. Note that similar to
// relocated values we don't do any user adjustments here.
static void rematerializeLiveValues(CallBase *Call, SafepointRecord &Info,
                                    PointerToBaseTy &PointerToBase,
                                    RematCandTy &RematerizationCandidates) {
  if (RematerizationCandidates.empty())
    return;
  Info.LiveSet.remove_if([&](Value *LiveValue) {
    auto It = RematerizationCandidates.find(LiveValue);
    if (It == RematerizationCandidates.end())
      return false;
    auto &Record = It->second;
    // An invoke needs a copy on both the normal and the unwind path.
    if (isa<InvokeInst>(Call) && Record.Cost * 2 >= RematerializationThreshold)
      return false;
    rematerializeLiveValues(Call, LiveValue, Info, PointerToBase, Record);
    return true;
  });
}

static void printBases(PointerToBaseTy &PointerToBase, bool Before) {
  if (Before) {
    errs() << "Base Pairs (w/o Relocation before the revision):\n";
  } else {
    errs() << "Base Pairs (w/o Relocation after the revision):\n";
  }
  for (auto &Pair : PointerToBase) {
    errs() << " derived ";
    Pair.first->printAsOperand(errs(), false);
    errs() << " base ";
    Pair.second->printAsOperand(errs(), false);
    errs() << "\n";
  }
}

static Constant *normalizeUndefOrPoisonConstant(Constant *C) {
  if (isa<UndefValue>(C) || isa<PoisonValue>(C))
    return Constant::getNullValue(C->getType());
  if (isa<GlobalValue>(C) || isa<BlockAddress>(C))
    return C;

  SmallVector<Constant *, 8> NormalizedOperands;
  bool Changed = false;
  for (Value *Operand : C->operands()) {
    auto *OperandC = dyn_cast<Constant>(Operand);
    if (!OperandC)
      return C;
    Constant *Normalized = normalizeUndefOrPoisonConstant(OperandC);
    NormalizedOperands.push_back(Normalized);
    Changed |= Normalized != OperandC;
  }
  if (!Changed)
    return C;

  Constant *Normalized = nullptr;
  if (auto *CE = dyn_cast<ConstantExpr>(C))
    Normalized = CE->getWithOperands(NormalizedOperands);
  else if (auto *CS = dyn_cast<ConstantStruct>(C))
    Normalized = ConstantStruct::get(CS->getType(), NormalizedOperands);
  else if (auto *CA = dyn_cast<ConstantArray>(C))
    Normalized = ConstantArray::get(CA->getType(), NormalizedOperands);
  else if (isa<ConstantVector>(C))
    Normalized = ConstantVector::get(NormalizedOperands);

  if (!Normalized)
    return C;
  if (isa<UndefValue>(Normalized) || isa<PoisonValue>(Normalized))
    return Constant::getNullValue(Normalized->getType());
  return Normalized;
}

static void normalizeUndefOrPoisonInLiveValue(Value *V,
                                               DenseSet<Value *> &Visited) {
  if (!Visited.insert(V).second)
    return;

  auto *I = dyn_cast<Instruction>(V);
  // Calls and loads are opaque definitions. Their operands do not determine
  // whether the returned or loaded GC value is undef or poison.
  if (!I || isa<CallBase>(I) || isa<LoadInst>(I))
    return;

  for (Use &Operand : I->operands()) {
    if (auto *C = dyn_cast<Constant>(Operand.get())) {
      Operand.set(normalizeUndefOrPoisonConstant(C));
      continue;
    }
    normalizeUndefOrPoisonInLiveValue(Operand.get(), Visited);
  }
}

static void
normalizeUndefOrPoisonInLiveValues(ArrayRef<SafepointRecord> Records) {
  DenseSet<Value *> Visited;
  for (const SafepointRecord &Info : Records)
    for (Value *LiveV : Info.LiveSet)
      normalizeUndefOrPoisonInLiveValue(LiveV, Visited);
}

// Stack liveness and the stack map describe struct slots only. A one-element
// struct has the same size, alignment and field offsets as the array it wraps,
// so retyping the slot registers the array's references without touching uses.
static void wrapGCArrayAllocas(Function &F) {
  const DataLayout &DL = F.getParent()->getDataLayout();
  for (Instruction &I : instructions(F)) {
    auto *AI = dyn_cast<AllocaInst>(&I);
    if (!AI || !containsGCPtrType(AI->getAllocatedType()))
      continue;
    Type *Ty = AI->getAllocatedType();
    if (AI->isArrayAllocation()) {
      auto *Count = dyn_cast<ConstantInt>(AI->getArraySize());
      if (!Count || Count->getValue().getActiveBits() > 32)
        report_fatal_error("Variable-length GC pointer alloca in " +
                           F.getName());
      if (Count->isZero() || DL.getTypeAllocSize(Ty).isZero())
        continue;
      Ty = ArrayType::get(Ty, Count->getZExtValue());
      AI->setOperand(0, ConstantInt::get(Count->getType(), 1));
    }
    if (Ty->isArrayTy() && Ty->getArrayNumElements() > 0 &&
        !DL.getTypeAllocSize(Ty).isZero())
      AI->setAllocatedType(StructType::get(F.getContext(), ArrayRef<Type *>(Ty)));
  }
}

static void
collectAggregateGCPtrLeaves(Type *Ty, SmallVectorImpl<unsigned> &Path,
                            SmallVectorImpl<SmallVector<unsigned, 4>> &Leaves) {
  if (!Ty->isAggregateType()) {
    if (isGCPointerType(Ty))
      Leaves.emplace_back(Path.begin(), Path.end());
    return;
  }
  if (!containsGCPtrType(Ty))
    return;
  auto *ST = dyn_cast<StructType>(Ty);
  uint64_t Num = ST ? ST->getNumElements() : Ty->getArrayNumElements();
  for (unsigned Idx = 0; Idx < Num; ++Idx) {
    Path.push_back(Idx);
    collectAggregateGCPtrLeaves(
        ST ? ST->getElementType(Idx) : Ty->getArrayElementType(), Path, Leaves);
    Path.pop_back();
  }
}

static void collectAggregateLeaves(Type *Ty, SmallVectorImpl<unsigned> &Path,
                                   SmallVectorImpl<SmallVector<unsigned, 4>> &Leaves) {
  if (!Ty->isAggregateType()) {
    Leaves.emplace_back(Path.begin(), Path.end());
    return;
  }
  auto *ST = dyn_cast<StructType>(Ty);
  uint64_t Num = ST ? ST->getNumElements() : Ty->getArrayNumElements();
  for (unsigned Idx = 0; Idx < Num; ++Idx) {
    Path.push_back(Idx);
    collectAggregateLeaves(ST ? ST->getElementType(Idx)
                              : Ty->getArrayElementType(),
                           Path, Leaves);
    Path.pop_back();
  }
}

// gc.relocate has no aggregate form, so an SSA struct or array that lives across
// a safepoint would keep stale references. Carry its scalar leaves across
// instead, and rebuild the aggregate right before each use. GCLiveAnalysis
// rejects any aggregate this cannot split.
static void splitLiveGCAggregates(Function &F, DominatorTree &DT,
                                  ArrayRef<CallBase *> ParsePoints) {
  auto IsCandidate = [](Type *Ty) {
    return Ty->isAggregateType() && containsGCPtrType(Ty);
  };

  // An invoke result is split in its normal destination, which must therefore
  // be reached only through that invoke.
  SmallVector<InvokeInst *, 4> Invokes;
  for (Instruction &I : instructions(F))
    if (auto *II = dyn_cast<InvokeInst>(&I))
      if (IsCandidate(II->getType()))
        Invokes.push_back(II);
  for (InvokeInst *II : Invokes)
    normalizeForInvokeSafepoint(II->getNormalDest(), II->getParent(), DT);

  SmallVector<Value *, 8> Aggregates;
  for (Argument &A : F.args())
    if (IsCandidate(A.getType()))
      Aggregates.push_back(&A);
  for (Instruction &I : instructions(F))
    if (IsCandidate(I.getType()))
      Aggregates.push_back(&I);
  if (Aggregates.empty())
    return;

  DenseMap<BasicBlock *, SmallVector<CallBase *, 4>> BlockParsePoints;
  for (CallBase *Call : ParsePoints)
    BlockParsePoints[Call->getParent()].push_back(Call);

  for (Value *V : Aggregates) {
    auto *Def = dyn_cast<Instruction>(V);
    BasicBlock *DefBB = Def ? Def->getParent() : &F.getEntryBlock();
    // A PHI reads its operand at the end of the incoming block.
    auto GetUsePoint = [](Use &U) -> Instruction * {
      auto *UserI = cast<Instruction>(U.getUser());
      if (auto *PN = dyn_cast<PHINode>(UserI))
        return PN->getIncomingBlock(U)->getTerminator();
      return UserI;
    };

    SmallVector<Use *, 8> CrossingUses;
    for (Use &U : V->uses()) {
      Instruction *UsePoint = GetUsePoint(U);
      bool Crosses = UsePoint->getParent() != DefBB ||
                     any_of(BlockParsePoints[DefBB], [&](CallBase *Call) {
                       return (!Def || Def->comesBefore(Call)) &&
                              Call->comesBefore(UsePoint);
                     });
      if (Crosses && !UsePoint->isEHPad())
        CrossingUses.push_back(&U);
    }
    if (CrossingUses.empty())
      continue;

    BasicBlock::iterator InsertPt = F.getEntryBlock().getFirstNonPHIOrDbgOrAlloca();
    if (Def) {
      auto AfterDef = Def->getInsertionPointAfterDef();
      if (!AfterDef)
        continue;
      InsertPt = *AfterDef;
    }
    IRBuilder<> DefBuilder(InsertPt->getParent(), InsertPt);
    if (Def)
      DefBuilder.SetCurrentDebugLocation(Def->getDebugLoc());

    SmallVector<unsigned, 4> Path;
    SmallVector<SmallVector<unsigned, 4>, 4> Leaves;
    collectAggregateLeaves(V->getType(), Path, Leaves);
    SmallVector<Value *, 4> Scalars;
    for (ArrayRef<unsigned> Leaf : Leaves) {
      // Prefer the inserted scalar: its base pointer is known, whereas an
      // extracted reference is assumed to be its own base.
      Value *Scalar = FindInsertedValue(V, Leaf);
      Scalars.push_back(Scalar ? Scalar
                               : DefBuilder.CreateExtractValue(
                                     V, Leaf, V->getName() + ".leaf"));
    }

    // Entries of one PHI for the same predecessor must agree.
    DenseMap<BasicBlock *, Value *> RebuiltForPHI;
    for (Use *U : CrossingUses) {
      Instruction *UsePoint = GetUsePoint(*U);
      if (auto *EV = dyn_cast<ExtractValueInst>(U->getUser())) {
        auto It = find_if(Leaves, [&](ArrayRef<unsigned> Leaf) {
          return Leaf == EV->getIndices();
        });
        if (It != Leaves.end()) {
          EV->replaceAllUsesWith(Scalars[It - Leaves.begin()]);
          EV->eraseFromParent();
          continue;
        }
      }
      bool IsPHI = isa<PHINode>(U->getUser());
      Value *Rebuilt = IsPHI ? RebuiltForPHI.lookup(UsePoint->getParent()) : nullptr;
      if (!Rebuilt) {
        IRBuilder<> Builder(UsePoint);
        Rebuilt = PoisonValue::get(V->getType());
        for (auto [Leaf, Scalar] : zip_equal(Leaves, Scalars))
          Rebuilt = Builder.CreateInsertValue(Rebuilt, Scalar, Leaf);
        if (IsPHI)
          RebuiltForPHI[UsePoint->getParent()] = Rebuilt;
      }
      U->set(Rebuilt);
    }
  }
}

// Non-Cangjie (native/runtime/indirect) calls cannot relocate GC pointer
// arguments themselves, so the caller must keep those pointers in gc-live.
// For an aggregate argument, extract its scalar GC pointer leaves (reusing
// inserted or already-extracted leaves when available) so liveness and
// gc.relocate track scalars instead of the aggregate itself.
static void
extractNativeCallAggregateLeaves(DominatorTree &DT,
                                 ArrayRef<CallBase *> ParsePoints,
                                 NativeArgLeavesMapTy &NativeArgLeaves) {
  for (CallBase *Call : ParsePoints) {
    Function *Callee = Call->getCalledFunction();
    bool CalleeHasCangjieGC =
        Callee && Callee->hasGC() && Callee->getGC() == "cangjie";
    if (CalleeHasCangjieGC)
      continue;

    SmallSetVector<Value *, 4> LeavesForCall;
    for (Value *Arg : Call->args()) {
      if (isa<Constant>(Arg))
        continue;
      Type *ArgTy = Arg->getType();
      if (!ArgTy->isAggregateType() || !containsGCPtrType(ArgTy) ||
          containsGCVector(ArgTy))
        continue;

      SmallVector<unsigned, 4> Path;
      SmallVector<SmallVector<unsigned, 4>, 4> LeafPaths;
      collectAggregateGCPtrLeaves(ArgTy, Path, LeafPaths);
      for (ArrayRef<unsigned> LeafPath : LeafPaths) {
        Value *Scalar = FindInsertedValue(Arg, LeafPath);
        if (!Scalar) {
          for (User *U : Arg->users()) {
            auto *EV = dyn_cast<ExtractValueInst>(U);
            if (EV && EV->getIndices() == LeafPath && DT.dominates(EV, Call)) {
              Scalar = EV;
              break;
            }
          }
        }
        if (!Scalar) {
          IRBuilder<> Builder(Call);
          Builder.SetCurrentDebugLocation(Call->getDebugLoc());
          Scalar = Builder.CreateExtractValue(Arg, LeafPath,
                                              Arg->getName() + ".leaf");
        }
        if (!isa<Constant>(Scalar))
          LeavesForCall.insert(Scalar);
      }
    }
    if (!LeavesForCall.empty())
      NativeArgLeaves[Call].assign(LeavesForCall.begin(), LeavesForCall.end());
  }
}

static bool insertParsePoints(Function &F, DominatorTree &DT,
                              TargetTransformInfo &TTI,
                              SmallVectorImpl<CallBase *> &ToUpdate,
                              DefiningValueMapTy &DVCache,
                              IsKnownBaseMapTy &KnownBases, unsigned OptLevel) {
#ifndef NDEBUG
  // Validate the input
  std::set<CallBase *> Uniqued;
  Uniqued.insert(ToUpdate.begin(), ToUpdate.end());
  assert(Uniqued.size() == ToUpdate.size() && "no duplicates please!");

  for (CallBase *Call : ToUpdate)
    assert(Call->getFunction() == &F);
#endif

  // When inserting gc.relocates for invokes, we need to be able to insert at
  // the top of the successor blocks.  See the comment on
  // normalForInvokeSafepoint on exactly what is needed.  Note that this step
  // may restructure the CFG.
  for (CallBase *Call : ToUpdate) {
    auto *II = dyn_cast<InvokeInst>(Call);
    if (!II)
      continue;
    normalizeForInvokeSafepoint(II->getNormalDest(), II->getParent(), DT);
    normalizeForInvokeSafepoint(II->getUnwindDest(), II->getParent(), DT);
  }

  wrapGCArrayAllocas(F);
  splitLiveGCAggregates(F, DT, ToUpdate);
  NativeArgLeavesMapTy NativeArgLeaves;
  extractNativeCallAggregateLeaves(DT, ToUpdate, NativeArgLeaves);

  // A list of dummy calls added to the IR to keep various values obviously
  // live in the IR.  We'll remove all of these when done.
  SmallVector<CallInst *, 64> Holders;

  // Record the analysis result data of each alloca.
  AllocaAnalysisData AllocaData;

  // Prepare the analysis data for each alloca.
  computeAllocaAnalysisData(F, AllocaData);

  SmallVector<SafepointRecord, 64> Records(ToUpdate.size());

  // Prepare records for Liveness Variable Analysis
  LivenessData Data(F, DT, OptLevel, AllocaData, ToUpdate, &NativeArgLeaves);

  // A) Identify all gc pointers which are statically live at the given call
  // site.
  Data.findLiveReferences(Records);

  // clear AllocaData after struct liveness analysis.
  AllocaData.clear();

  // Global mapping from gc-live pointers to a base-defining-value.
  PointerToBaseTy PointerToBase;

  // B) Find the base pointers for each gc-live pointer. There is no base
  // for struct-live, but we need to legalize the phi node and record the
  // referenced stack objects.
  for (size_t i = 0; i < Records.size(); i++) {
    SafepointRecord &info = Records[i];
    findBasePointers(DT, DVCache, info, PointerToBase, KnownBases);
  }

  if (PrintBasePointers) {
    printBases(PointerToBase, false);
  }

  // The base phi insertion logic (for any safepoint) may have inserted new
  // instructions which are now live at some safepoint.  The simplest such
  // example is:
  // loop:
  //   phi a  <-- will be a new base_phi here
  //   safepoint 1 <-- that needs to be live here
  //   gep a + 1
  //   safepoint 2
  //   br loop
  // We insert some dummy calls after each safepoint to definitely hold live
  // the base pointers which were identified for that safepoint.  We'll then
  // ask liveness for _every_ base inserted to see what is now live.  Then we
  // remove the dummy calls.
  Holders.reserve(Records.size());
  for (size_t i = 0; i < Records.size(); i++) {
    SafepointRecord &Info = Records[i];

    SmallVector<Value *, 128> Bases;
    for (auto *Derived : Info.LiveSet) {
      assert(PointerToBase.count(Derived) && "Missed base for derived pointer");
      Bases.push_back(PointerToBase[Derived]);
    }
    insertUseHolderAfter(ToUpdate[i], Bases, Holders);
  }

  // By selecting base pointers, we've effectively inserted new uses. Thus, we
  // need to rerun liveness.  We may *also* have inserted new defs, but that's
  // not the key issue.
  Data.recomputeLiveInValues(Records, PointerToBase);

  // Liveness excludes constants themselves, but an optimizer can hide undef
  // or poison inside a non-constant GC value such as a phi, select, cast, or
  // aggregate constructor. The base computation above already maps those
  // constants to null; normalize the corresponding derived value before it is
  // recorded in a statepoint as well.
  normalizeUndefOrPoisonInLiveValues(Records);

  if (PrintBasePointers) {
    printBases(PointerToBase, true);
  }

  // It is possible that non-constant live variables have a constant base.  For
  // example, a GEP with a variable offset from a global.  In this case we can
  // remove it from the liveset.  We already don't add constants to the liveset
  // because we assume they won't move at runtime and the GC doesn't need to be
  // informed about them.  The same reasoning applies if the base is constant.
  // Note that the relocation placement code relies on this filtering for
  // correctness as it expects the base to be in the liveset, which isn't true
  // if the base is constant.
  for (auto &Info : Records) {
    Info.LiveSet.remove_if([&](Value *LiveV) {
      assert(PointerToBase.count(LiveV) && "Missed base for derived pointer");
      return isa<Constant>(PointerToBase[LiveV]);
    });
  }

  for (CallInst *CI : Holders)
    CI->eraseFromParent();

  Holders.clear();

  // Compute the cost of possible re-materialization of derived pointers.
  RematCandTy RematerizationCandidates;
  findRematerializationCandidates(PointerToBase, RematerizationCandidates, TTI);

  // In order to reduce live set of statepoint we might choose to rematerialize
  // some values instead of relocating them. This is purely an optimization and
  // does not influence correctness.
  // First try rematerialization at uses, then after statepoints.
  rematerializeLiveValuesAtUses(RematerizationCandidates, Records,
                                PointerToBase, DT);
  for (size_t i = 0; i < Records.size(); i++)
    rematerializeLiveValues(ToUpdate[i], Records[i], PointerToBase,
                            RematerizationCandidates);

  // We need this to safely RAUW and delete call or invoke return values that
  // may themselves be live over a statepoint.  For details, please see usage in
  // makeStatepointExplicitImpl.
  std::vector<DeferredReplacement> Replacements;
  Replacements.reserve(Records.size());

  // This does not affect the correctness, but is purely for the readability of
  // the IR.
  std::reverse(ToUpdate.begin(), ToUpdate.end());
  std::reverse(Records.begin(), Records.end());

  // Now run through and replace the existing statepoints with new ones with
  // the live variables listed.  We do not yet update uses of the values being
  // relocated. We have references to live variables that need to
  // survive to the last iteration of this loop.  (By construction, the
  // previous statepoint can not be a live variable, thus we can and remove
  // the old statepoint calls as we go.)
  for (size_t i = 0; i < Records.size(); i++)
    makeStatepointExplicit(ToUpdate[i], Records[i], Replacements,
                           PointerToBase);

  ToUpdate.clear(); // prevent accident use of invalid calls.

  for (auto &PR : Replacements)
    PR.doReplacement();

  Replacements.clear();

  for (auto &Info : Records) {
    // These live sets may contain state Value pointers, since we replaced calls
    // with operand bundles with calls wrapped in gc.statepoint, and some of
    // those calls may have been def'ing live gc pointers.  Clear these out to
    // avoid accidentally using them.
    //
    // TODO: We should create a separate data structure that does not contain
    // these live sets, and migrate to using that data structure from this point
    // onward.
    Info.LiveSet.clear();
  }
  PointerToBase.clear();

  // Deduplicate as we collect, keeping first occurrence order and avoiding
  // a temporary vector proportional to the sum of all live-set sizes.
  SmallSetVector<Value *, 16> Live;
  for (size_t i = 0; i < Records.size(); i++) {
    SafepointRecord &Info = Records[i];

    // We can't simply save the live set from the original insertion.  One of
    // the live values might be the result of a call which needs a safepoint.
    // That Value* no longer exists and we need to use the new gc_result.
    // Thankfully, the live set is embedded in the statepoint (and updated), so
    // we just grab that.
    Live.insert_range(Info.StatepointToken->gc_live());
#ifndef NDEBUG
    // Do some basic validation checking on our liveness results before
    // performing relocation.  Relocation can and will turn mistakes in liveness
    // results into non-sensical code which is must harder to debug.
    // TODO: It would be nice to test consistency as well
    assert(DT.isReachableFromEntry(Info.StatepointToken->getParent()) &&
           "statepoint must be reachable or liveness is meaningless");
    for (Value *V : Info.StatepointToken->gc_live()) {
      if (!isa<Instruction>(V))
        // Non-instruction values trivial dominate all possible uses
        continue;
      auto *LiveInst = cast<Instruction>(V);
      assert(DT.isReachableFromEntry(LiveInst->getParent()) &&
             "unreachable values should never be live");
      assert(DT.dominates(LiveInst, Info.StatepointToken) &&
             "basic SSA liveness expectation violated by liveness analysis");
    }
#endif
  }
  // Include definitions rematerialized after calls, in their original
  // order following gc-live values. Edge-only remats need no such slot.
  for (const auto &Info : Records)
    for (const auto &Pair : Info.RematerializedValues)
      Live.insert(Pair.second);

#ifndef NDEBUG
  // Validation check
  for (auto *Ptr : Live) {
    Type *Pointee = getCJPointeeType(Ptr);
    assert((isHandledGCPointerType(Ptr->getType()) ||
            (Pointee && containsGCPtrType(Pointee))) &&
           "must be a gc pointer type");
  }
#endif

  relocationViaAlloca(F, DT, Live.getArrayRef(), Records);
  return !Records.empty();
}

// List of all parameter and return attributes which must be stripped when
// lowering from the abstract machine model.  Note that we list attributes
// here which aren't valid as return attributes, that is okay.
static AttributeMask getParamAndReturnAttributesToRemove() {
  AttributeMask R;
  R.addAttribute(Attribute::Dereferenceable);
  R.addAttribute(Attribute::DereferenceableOrNull);
  R.addAttribute(Attribute::ReadNone);
  R.addAttribute(Attribute::ReadOnly);
  R.addAttribute(Attribute::WriteOnly);
  R.addAttribute(Attribute::NoAlias);
  R.addAttribute(Attribute::NoFree);
  return R;
}

static void stripNonValidAttributesFromPrototype(Function &F) {
  LLVMContext &Ctx = F.getContext();

  // Intrinsics are very delicate.  Lowering sometimes depends the presence
  // of certain attributes for correctness, but we may have also inferred
  // additional ones in the abstract machine model which need stripped.  This
  // assumes that the attributes defined in Intrinsic.td are conservatively
  // correct for both physical and abstract model.
  if (Intrinsic::ID id = F.getIntrinsicID()) {
    F.setAttributes(Intrinsic::getAttributes(Ctx, id, F.getFunctionType()));
    return;
  }

  AttributeMask R = getParamAndReturnAttributesToRemove();
  for (Argument &A : F.args())
    if (isa<PointerType>(A.getType()))
      F.removeParamAttrs(A.getArgNo(), R);

  if (isa<PointerType>(F.getReturnType()))
    F.removeRetAttrs(R);

  for (auto Attr : FnAttrsToStrip)
    F.removeFnAttr(Attr);
}

/// Certain metadata on instructions are invalid after running RS4GC.
/// Optimizations that run after RS4GC can incorrectly use this metadata to
/// optimize functions. We drop such metadata on the instruction.
static void stripInvalidMetadataFromInstruction(Instruction &I) {
  if (!isa<LoadInst>(I) && !isa<StoreInst>(I))
    return;
  // These are the attributes that are still valid on loads and stores after
  // RS4GC.
  // The metadata implying dereferenceability and noalias are (conservatively)
  // dropped.  This is because semantically, after RewriteStatepointsForGC runs,
  // all calls to gc.statepoint "free" the entire heap. Also, gc.statepoint can
  // touch the entire heap including noalias objects. Note: The reasoning is
  // same as stripping the dereferenceability and noalias attributes that are
  // analogous to the metadata counterparts.
  // We also drop the invariant.load metadata on the load because that metadata
  // implies the address operand to the load points to memory that is never
  // changed once it became dereferenceable. This is no longer true after RS4GC.
  // Similar reasoning applies to invariant.group metadata, which applies to
  // loads within a group.
  LLVMContext &Ctx = I.getContext();
  unsigned ValidMetadataAfterRS4GC[] = {
      LLVMContext::MD_tbaa,
      LLVMContext::MD_range,
      LLVMContext::MD_alias_scope,
      LLVMContext::MD_nontemporal,
      LLVMContext::MD_nonnull,
      LLVMContext::MD_align,
      LLVMContext::MD_type,
      LLVMContext::MD_untrusted_ref,
      Ctx.getMDKindID("cj.heap.slot"),
      Ctx.getMDKindID("cj.plain.slot"),
      Ctx.getMDKindID("cj.colored.value"),
      Ctx.getMDKindID("cj.barrier.elided")};

  // Drops all metadata on the instruction other than ValidMetadataAfterRS4GC.
  I.dropUnknownNonDebugMetadata(ValidMetadataAfterRS4GC);
}

static void stripNonValidDataFromBody(Function &F) {
  if (F.empty())
    return;

  LLVMContext &Ctx = F.getContext();
  MDBuilder Builder(Ctx);

  // Set of invariantstart instructions that we need to remove.
  // Use this to avoid invalidating the instruction iterator.
  SmallVector<IntrinsicInst *, 12> InvariantStartInstructions;

  for (Instruction &I : instructions(F)) {
    // invariant.start on memory location implies that the referenced memory
    // location is constant and unchanging. This is no longer true after
    // RewriteStatepointsForGC runs because there can be calls to gc.statepoint
    // which frees the entire heap and the presence of invariant.start allows
    // the optimizer to sink the load of a memory location past a statepoint,
    // which is incorrect.
    if (auto *II = dyn_cast<IntrinsicInst>(&I))
      if (II->getIntrinsicID() == Intrinsic::invariant_start) {
        InvariantStartInstructions.push_back(II);
        continue;
      }

    if (MDNode *Tag = I.getMetadata(LLVMContext::MD_tbaa)) {
      MDNode *MutableTBAA = Builder.createMutableTBAAAccessTag(Tag);
      I.setMetadata(LLVMContext::MD_tbaa, MutableTBAA);
    }

    stripInvalidMetadataFromInstruction(I);

    AttributeMask R = getParamAndReturnAttributesToRemove();
    if (auto *Call = dyn_cast<CallBase>(&I)) {
      for (int i = 0, e = Call->arg_size(); i != e; i++)
        if (isa<PointerType>(Call->getArgOperand(i)->getType()))
          Call->removeParamAttrs(i, R);
      if (isa<PointerType>(Call->getType()))
        Call->removeRetAttrs(R);
    }
  }

  // Delete the invariant.start instructions and RAUW undef.
  for (auto *II : InvariantStartInstructions) {
    II->replaceAllUsesWith(UndefValue::get(II->getType()));
    II->eraseFromParent();
  }
}

/// Returns true if this function should be rewritten by this pass.  The main
/// point of this function is as an extension point for custom logic.
static bool shouldRewriteStatepointsIn(Function &F) { return F.hasCangjieGC(); }

// MergeFunctions thunks can forward a slot with a different nominal struct
// type. Registration depends on its allocation size and GC byte offsets.
bool llvm::hasCompatibleSRetLayout(Type *SlotTy, Type *SRetTy,
                                   const DataLayout &DL) {
  if (SlotTy == SRetTy)
    return true;

  auto *Slot = dyn_cast_or_null<StructType>(SlotTy);
  auto *Result = dyn_cast<StructType>(SRetTy);
  if (!Slot || !Result || !Slot->isSized() || !Result->isSized() ||
      containsGCVector(Slot) || containsGCVector(Result))
    return false;
  TypeSize Size = DL.getTypeAllocSize(Slot);
  if (Size.isScalable() || Size != DL.getTypeAllocSize(Result))
    return false;

  // The maps also contain non-GC fields, which may differ between types.
  MapVector<uint64_t, bool> SlotLayout, ResultLayout;
  if (computeStructTypeOffsets(Slot, SlotLayout, DL) !=
      computeStructTypeOffsets(Result, ResultLayout, DL))
    return false;
  for (auto [Offset, IsGC] : SlotLayout)
    if (IsGC && !ResultLayout.lookup(Offset))
      return false;
  return true;
}

// Decide whether the result slot is inside the statepoint registration
// surface.  Aggregate slots are registered by computeStructTypeLayouts, while
// a slot whose payload is itself a GC pointer participates in pointer
// liveness.  In particular, array payloads and zero-offset array elements are
// not whole registered slots even when their address equals an allocation.
static bool isRegisteredSRetSlot(Value *Base, Type *SRetTy) {
  if (auto *AI = dyn_cast<AllocaInst>(Base))
    return AI->getParent() == &AI->getFunction()->getEntryBlock() &&
           AI->isStaticAlloca() && !AI->isArrayAllocation() &&
           hasCompatibleSRetLayout(AI->getAllocatedType(), SRetTy,
                                   AI->getDataLayout());

  auto *Arg = dyn_cast<Argument>(Base);
  if (!Arg || !Arg->hasNoAliasAttr() || Arg->hasByValAttr())
    return false;

  const Function *F = Arg->getParent();
  if (!F || !F->hasCangjieGC() || F->hasFnAttribute("cfunc") ||
      F->hasFnAttribute("c2cj") || F->hasFnAttribute("cj2c") ||
      F->hasFnAttribute("pkg_c_wrapper") || F->hasFnAttribute("cjstub"))
    return false;

  auto *ArgPtrTy = dyn_cast<PointerType>(Arg->getType());
  return ArgPtrTy && ArgPtrTy->getAddressSpace() == 0 &&
         hasCompatibleSRetLayout(getCJPointeeType(Arg), SRetTy,
                                 F->getDataLayout());
}

static bool isRegisteredSRetCallArgument(Value *Ptr, Type *SRetTy) {
  auto *PtrTy = dyn_cast<PointerType>(Ptr->getType());
  if (!PtrTy || PtrTy->getAddressSpace() != 0 || !SRetTy ||
      (!isa<StructType>(SRetTy) && !isGCPointerType(SRetTy)))
    return false;

  // SimplifyCFG can merge calls with different result slots. Keep visited
  // values in the worklist so loop backedges never enqueue a value twice.
  SmallSetVector<Value *, 8> Worklist;
  Worklist.insert(Ptr);
  bool FoundSlot = false;
  for (size_t I = 0; I < Worklist.size(); ++I) {
    Value *V = Worklist[I];
    if (auto *Phi = dyn_cast<PHINode>(V)) {
      Worklist.insert_range(Phi->incoming_values());
    } else if (auto *Sel = dyn_cast<SelectInst>(V)) {
      Worklist.insert(Sel->getTrueValue());
      Worklist.insert(Sel->getFalseValue());
    } else if (isa<BitCastInst, AddrSpaceCastInst>(V)) {
      Worklist.insert(cast<CastInst>(V)->getOperand(0));
    } else {
      if (!isRegisteredSRetSlot(V, SRetTy))
        return false;
      FoundSlot = true;
    }
  }
  return FoundSlot;
}

static bool calleeHasNoAliasSRet(const CallBase &Call, unsigned ArgNo) {
  if (!Call.paramHasAttr(ArgNo, Attribute::StructRet))
    return false;
  if (Call.paramHasAttr(ArgNo, Attribute::NoAlias))
    return true;
  const Function *Callee = Call.getCalledFunction();
  return Callee && Callee->hasParamAttribute(ArgNo, Attribute::NoAlias);
}

static void diagnoseUnregisteredSRetArguments(Function &F) {
  for (Instruction &I : instructions(F)) {
    auto *Call = dyn_cast<CallBase>(&I);
    if (!Call)
      continue;
    for (unsigned ArgNo = 0; ArgNo < Call->arg_size(); ++ArgNo) {
      if (!calleeHasNoAliasSRet(*Call, ArgNo))
        continue;
      Type *SRetTy = Call->getParamStructRetType(ArgNo);
      Value *Arg = Call->getArgOperand(ArgNo);
      if (!SRetTy || !containsGCPtrType(SRetTy) ||
          isa<PoisonValue, UndefValue>(Arg) ||
          isRegisteredSRetCallArgument(Arg, SRetTy))
        continue;

      StringRef CalleeName = "<indirect>";
      if (const Function *Callee = Call->getCalledFunction())
        CalleeName = Callee->hasName() ? Callee->getName() : "<unnamed>";
      errs() << "sret-arg-unregistered " << F.getName() << ' '
             << CalleeName << '\n';
      if (RejectUnregisteredSRetArgument)
        report_fatal_error("Cangjie sret argument is not a registered root");
    }
  }
}

// Rewrite CJ_MCC_ThrowException with empty live set.
static bool rewriteCJThrowException(Module &M) {
  if (Triple(M.getTargetTriple()).isOSWindows())
    return false;
  Function *F = M.getFunction("CJ_MCC_ThrowException");
  if (!F || F->use_empty())
    return false;
  SmallVector<CallBase *, 32> Users;
  for (Use &U : F->uses()) {
    auto *CB = dyn_cast<CallBase>(U.getUser());
    if (!CB || !CB->isCallee(&U) || isa<GCStatepointInst>(CB))
      continue;
    Users.push_back(CB);
  }
  if (Users.empty())
    return false;
  std::vector<DeferredReplacement> Replacements;
  for (auto *CB : Users) {
    SafepointRecord Result;
    makeStatepointExplicitImpl(CB, SmallVector<Value *>{},
                               SmallVector<Value *>{}, Result, Replacements);
  }
  for (auto &DR : Replacements)
    DR.doReplacement();
  return true;
}

void prepareBlackHoleBody(Function *F) {
  F->setLinkage(GlobalValue::PrivateLinkage);
  BasicBlock *BB = BasicBlock::Create(F->getContext(), "entry", F);
  ReturnInst::Create(F->getContext(), F->getArg(0), BB);
}

static bool deleteUnusedBlackHole(Module &M) {
  Function *F = M.getFunction("CJ_LLVM_BlackHole");
  if (!F || F->use_empty())
    return false;
  prepareBlackHoleBody(F);
  SmallVector<CallBase *, 32> Users;
  for (auto *U : F->users()) {
    auto *CB = dyn_cast<CallBase>(U);
    assert(CB != nullptr &&
           "User of CJ_LLVM_BlackHole must be call instruction");
    Users.push_back(CB);
  }
  for (auto *CB : Users) {
    if (CB->use_empty()) {
      CB->eraseFromParent();
    }
  }
  return true;
}

static void stripNonValidData(Module &M) {
#ifndef NDEBUG
  assert(llvm::any_of(M, shouldRewriteStatepointsIn) && "precondition!");
#endif

  for (Function &F : M)
    stripNonValidAttributesFromPrototype(F);

  for (Function &F : M)
    stripNonValidDataFromBody(F);
}

// Preserve the in-object relation of direct, constant receiver fields before
// stripping dereferenceable. Relocation can change the object's address, but
// preserves its extent. Limit this to one pointer-sized step scaled by a
// nonnegative index, with no truncation or signed overflow in the GEP.
static bool markReceiverField(GetElementPtrInst &GEP, const DataLayout &DL) {
  if (GEP.isInBounds() || !GEP.getType()->isPointerTy() ||
      GEP.getNumIndices() != 1 || GEP.getPointerAddressSpace() != 1 ||
      !GEP.getSourceElementType()->isPointerTy() ||
      DL.getIndexSizeInBits(1) != 64)
    return false;
  auto *Arg = dyn_cast<Argument>(GEP.getPointerOperand());
  auto *Index = dyn_cast<ConstantInt>(GEP.getOperand(1));
  if (!Arg || !Index || Index->isNegative() || Index->getBitWidth() != 64)
    return false;
  bool CanBeNull, CanBeFreed;
  uint64_t Bytes = Arg->getPointerDereferenceableBytes(DL, CanBeNull, &CanBeFreed);
  uint64_t Stride = DL.getTypeAllocSize(GEP.getSourceElementType());
  if (CanBeNull || CanBeFreed || Bytes > INT64_MAX ||
      Index->getZExtValue() >= Bytes / Stride)
    return false;
  GEP.setIsInBounds(true);
  return true;
}

bool CJRewriteStatepoint::runOnFunction(Function &F, DominatorTree &DT,
                                        TargetTransformInfo &TTI,
                                        const TargetLibraryInfo &TLI) {
  assert(!F.isDeclaration() && !F.empty() &&
         "need function body to rewrite statepoints in");
  assert(shouldRewriteStatepointsIn(F) && "mismatch in rewrite decision");

  // Opaque alloca pointers hide their payload from SSA liveness. Reject
  // unlowered vector slots before any early return or stack layout analysis.
  for (Instruction &I : instructions(F)) {
    auto *AI = dyn_cast<AllocaInst>(&I);
    if (AI && containsGCVector(AI->getAllocatedType()))
      report_fatal_error("Unscalarized GC pointer vector alloca in " +
                         F.getName() + ". Run cj-scalarize-gc-vectors before "
                                       "cj-rewrite-statepoint");
  }

  auto NeedsRewrite = [&TLI](Instruction &I) {
    const auto *Call = dyn_cast<CallBase>(&I);
    if (!Call || isa<CallBrInst>(Call) || isa<GCStatepointInst>(Call) ||
        Call->isInlineAsm() || callsGCLeafFunction(Call, TLI)) {
      return false;
    }
    return true;
  };

  // Delete any unreachable statepoints so that we don't have unrewritten
  // statepoints surviving this pass.  This makes testing easier and the
  // resulting IR less confusing to human readers.
  DomTreeUpdater DTU(DT, DomTreeUpdater::UpdateStrategy::Lazy);
  bool MadeChange = removeUnreachableBlocks(F, &DTU);
  // Flush the Dominator Tree.
  DTU.getDomTree();

  diagnoseUnregisteredSRetArguments(F);

  // record whether the func has actual callsite.
  bool HasCallSite = false;

  // Gather all the statepoints which need rewritten.  Be careful to only
  // consider those in reachable code since we need to ask dominance queries
  // when rewriting.  We'll delete the unreachable ones in a moment.
  SmallVector<CallBase *, 64> ParsePointNeeded;
  // To accelerate liveness analysis, we need to store the locations that need
  // to be rewritten in the BB in reverse order.
  for (auto &BB :
       make_range(++F.end().getReverse(), ++F.begin().getReverse())) {
    for (auto &I : make_range(BB.rbegin(), BB.rend())) {
      if (auto *Call = dyn_cast<CallBase>(&I)) {
        if (!isa<IntrinsicInst>(Call))
          HasCallSite = true;
      }
      // TODO: only the ones with the flag set!
      if (NeedsRewrite(I)) {
        // NOTE removeUnreachableBlocks() is stronger than
        // DominatorTree::isReachableFromEntry(). In other words
        // removeUnreachableBlocks can remove some blocks for which
        // isReachableFromEntry() returns true.
        assert(DT.isReachableFromEntry(I.getParent()) &&
               "no unreachable blocks expected");
        ParsePointNeeded.push_back(cast<CallBase>(&I));
      }
    }
  }
  if (!HasCallSite)
    return MadeChange;

  // Return early if no work to do.
  if (ParsePointNeeded.empty())
    return MadeChange;

  // As a prepass, go ahead and aggressively destroy single entry phi nodes.
  // These are created by LCSSA.  They have the effect of increasing the size
  // of liveness sets for no good reason.  It may be harder to do this post
  // insertion since relocations and base phis can confuse things.
  for (BasicBlock &BB : F)
    if (BB.getUniquePredecessor())
      MadeChange |= FoldSingleEntryPHINodes(&BB);

  // Inlining can leave identical owner and address-base phis. Once the
  // live set is built, each gets its own root and relocation. Visit the
  // backedge merges first so their users can also fold in the header.
  if (OptLevel >= 2) {
    for (BasicBlock &BB : reverse(F)) {
      // Keep GC-specific annotations such as noreloc on their original phi.
      if (llvm::any_of(BB.phis(), [](PHINode &PN) {
            return PN.hasMetadataOtherThanDebugLoc();
          }))
        continue;
      if (llvm::any_of(BB.phis(), [](PHINode &PN) {
            return PN.getType()->isPointerTy() &&
                   PN.getType()->getPointerAddressSpace() == 1;
          }))
        MadeChange |= EliminateDuplicatePHINodes(&BB);
    }
  }

  // Before we start introducing relocations, we want to tweak the IR a bit to
  // avoid unfortunate code generation effects.  The main example is that we
  // want to try to make sure the comparison feeding a branch is after any
  // safepoints.  Otherwise, we end up with a comparison of pre-relocation
  // values feeding a branch after relocation.  This is semantically correct,
  // but results in extra register pressure since both the pre-relocation and
  // post-relocation copies must be available in registers.  For code without
  // relocations this is handled elsewhere, but teaching the scheduler to
  // reverse the transform we're about to do would be slightly complex.
  // Note: This may extend the live range of the inputs to the icmp and thus
  // increase the liveset of any statepoint we move over.  This is profitable
  // as long as all statepoints are in rare blocks.  If we had in-register
  // lowering for live values this would be a much safer transform.
  auto getConditionInst = [](Instruction *TI) -> Instruction * {
    if (auto *BI = dyn_cast<CondBrInst>(TI))
      return dyn_cast<Instruction>(BI->getCondition());
    // TODO: Extend this to handle switches
    return nullptr;
  };
  for (BasicBlock &BB : F) {
    Instruction *TI = BB.getTerminator();
    if (auto *Cond = getConditionInst(TI))
      // TODO: Handle more than just ICmps here.  We should be able to move
      // most instructions without side effects or memory access.
      if (isa<ICmpInst>(Cond) && Cond->hasOneUse()) {
        MadeChange = true;
        Cond->moveBefore(TI->getIterator());
      }
  }

  // Nasty workaround - The base computation code in the main algorithm doesn't
  // consider the fact that a GEP can be used to convert a scalar to a vector.
  // The right fix for this is to integrate GEPs into the base rewriting
  // algorithm properly, this is just a short term workaround to prevent
  // crashes by canonicalizing such GEPs into fully vector GEPs.
  for (Instruction &I : instructions(F)) {
    if (!isa<GetElementPtrInst>(I))
      continue;

    if (OptLevel >= 2)
      MadeChange |= markReceiverField(cast<GetElementPtrInst>(I),
                                     F.getParent()->getDataLayout());

    unsigned VF = 0;
    for (unsigned i = 0; i < I.getNumOperands(); i++)
      if (auto *OpndVTy = dyn_cast<VectorType>(I.getOperand(i)->getType())) {
        assert(VF == 0 ||
               VF == cast<FixedVectorType>(OpndVTy)->getNumElements());
        VF = cast<FixedVectorType>(OpndVTy)->getNumElements();
      }

    // It's the vector to scalar traversal through the pointer operand which
    // confuses base pointer rewriting, so limit ourselves to that case.
    if (!I.getOperand(0)->getType()->isVectorTy() && VF != 0) {
      IRBuilder<> B(&I);
      auto *Splat = B.CreateVectorSplat(VF, I.getOperand(0));
      I.setOperand(0, Splat);
      MadeChange = true;
    }
  }

  // Cache the 'defining value' relation used in the computation and
  // insertion of base phis and selects.  This ensures that we don't insert
  // large numbers of duplicate base_phis. Use one cache for both
  // inlineGetBaseAndOffset() and insertParsePoints().
  DefiningValueMapTy DVCache;

  // Mapping between a base values and a flag indicating whether it's a known
  // base or not.
  IsKnownBaseMapTy KnownBases;

  if (!ParsePointNeeded.empty())
    MadeChange |= insertParsePoints(F, DT, TTI, ParsePointNeeded,
                                    DVCache, KnownBases, OptLevel);

  return MadeChange;
}
