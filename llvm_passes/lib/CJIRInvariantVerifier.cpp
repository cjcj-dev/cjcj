//===- CJIRInvariantVerifier.cpp - Cangjie GC invariant checker -----------===//
//
// Fail-closed checks for functions with gc "cangjie". A violation of any of
// them survives code generation silently and corrupts the heap at run time, so
// report every violation in the module and then stop the compilation.
//
// A  gc-pointer-vector: no vector of managed references in an instruction,
//    operand or alloca. Statepoint liveness only tracks scalar references and
//    leaves the lanes of a vector out of gc-live.
//
// B  unbarriered-memory-intrinsic: CJBarrierLowering turns a typed store of a
//    managed reference into a store barrier. A memset or memcpy that replaces
//    such stores has no type left to lower, so the barrier is lost. Pointers
//    are opaque and most of these intrinsics are legal (Array start and length
//    fields, fresh objects, stack storage). Only report a write that provably
//    covers a reference slot; see provesReferenceSlot.
//
// C  gc-pointer-integer-cast: an integer copy of a reference is invisible to
//    the collector. Comparing addresses, and recovering the same reference by
//    constant bit operations, is fine as long as no safepoint intervenes.
//
// D  statepoint-structure: before rewriting there are no statepoints and no
//    safepoint call that cj-rewrite-statepoint would skip. After rewriting
//    every such call is wrapped, bundles have the types the stack map builder
//    expects, and no unrelocated reference is used across a statepoint. Stack
//    checks and throws are exempt: the rewriter gives them no live set.
//
// E  mutation-attributes: a write barrier is not marked readonly, and a
//    function does not write through its own readonly argument. Alias analysis
//    would drop or move the write.
//
//===----------------------------------------------------------------------===//

#include "cjcj/CJIRVerifier.h"
#include "cjcj/CJDirectRuntime.h"
#include "cjcj/CJSupport.h"
#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/STLExtras.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/CJIntrinsics.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/ModuleSlotTracker.h"
#include "llvm/IR/Operator.h"
#include "llvm/IR/PatternMatch.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/IR/Statepoint.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Support/ErrorHandling.h"
#include "llvm/Support/Process.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Transforms/Utils/Local.h"
#include <limits>

using namespace llvm;
using cjcj::CJIRVerifyStage;

static cl::opt<bool> VerifyFatal(
    "cj-ir-verify-fatal", cl::Hidden, cl::init(true),
    cl::desc("Stop the compilation if cj-ir-verify finds a violation"));

static cl::opt<bool> VerifyInPipelines(
    "cj-ir-verify-pipeline", cl::Hidden, cl::init(false),
    cl::desc("Run cj-ir-verify around statepoint rewriting in the Cangjie "
             "pipelines (also enabled by CJCJ_VERIFY_IR=1)"));

namespace {

constexpr StringLiteral InvariantA = "A (gc-pointer-vector)";
constexpr StringLiteral InvariantB = "B (unbarriered-memory-intrinsic)";
constexpr StringLiteral InvariantC = "C (gc-pointer-integer-cast)";
constexpr StringLiteral InvariantD = "D (statepoint-structure)";
constexpr StringLiteral InvariantE = "E (mutation-attributes)";

bool isGCPtrOrVector(Type *Ty) { return isGCPointerType(Ty->getScalarType()); }

/// Whether bytes [Begin, End) of a value of type Ty overlap a managed
/// reference. Offsets may lie outside of the value.
bool overlapsReference(Type *Ty, int64_t Begin, int64_t End,
                       const DataLayout &DL) {
  if (!containsGCPtrType(Ty) || !Ty->isSized() || Ty->isScalableTy())
    return false;
  int64_t Size = DL.getTypeAllocSize(Ty).getFixedValue();
  if (auto *AT = dyn_cast<ArrayType>(Ty)) {
    Type *ElemTy = AT->getElementType();
    int64_t Stride = DL.getTypeAllocSize(ElemTy).getFixedValue();
    // [0 x T] is a flexible trailing array.
    if (AT->getNumElements() == 0)
      Size = std::numeric_limits<int64_t>::max();
    Begin = std::max<int64_t>(Begin, 0);
    End = std::min(End, Size);
    if (!Stride || Begin >= End)
      return false;
    int64_t Base = (Begin / Stride) * Stride;
    Begin -= Base;
    End = std::min(End - Base, 2 * Stride);
    return overlapsReference(ElemTy, Begin, End, DL) ||
           overlapsReference(ElemTy, Begin - Stride, End - Stride, DL);
  }
  if (End <= 0 || Begin >= Size)
    return false;
  if (auto *ST = dyn_cast<StructType>(Ty)) {
    const StructLayout *SL = DL.getStructLayout(ST);
    for (auto [I, ElemTy] : enumerate(ST->elements())) {
      int64_t Offset = SL->getElementOffset(I).getFixedValue();
      if (overlapsReference(ElemTy, Begin - Offset, End - Offset, DL))
        return true;
    }
    return false;
  }
  return true;
}

/// An address split into a base and a constant offset.
struct Address {
  const Value *Base;
  int64_t Offset;
};

Address decompose(const Value *Ptr, const DataLayout &DL) {
  APInt Offset(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
  const Value *Base = Ptr->stripAndAccumulateConstantOffsets(
      DL, Offset, /*AllowNonInbounds=*/true);
  return {Base, Offset.getSExtValue()};
}

bool isFreshAllocation(const Value *V) {
  auto *CB = dyn_cast<CallBase>(V);
  if (!CB)
    return false;
  if (auto *Result = dyn_cast<GCResultInst>(CB)) {
    auto *SP = dyn_cast<GCStatepointInst>(Result->getStatepoint());
    const Function *Callee = SP ? SP->getActualCalledFunction() : nullptr;
    return Callee && Callee->getName().starts_with("CJ_MCC_New");
  }
  switch (CB->getIntrinsicID()) {
  case Intrinsic::cj_malloc_object:
  case Intrinsic::cj_malloc_array:
  case Intrinsic::cj_malloc_array_generic:
  case Intrinsic::cj_malloc_local_object:
  case Intrinsic::cj_malloc_local_array:
  case Intrinsic::cj_malloc_local_array_generic:
    return true;
  default:
    break;
  }
  const Function *Callee = CB->getCalledFunction();
  return Callee && (Callee->hasFnAttribute("cj-heapmalloc") ||
                    Callee->getName().starts_with("CJ_MCC_New"));
}

/// The reference that a relocate replaces, through any number of statepoints.
const Value *stripRelocates(const Value *V) {
  while (auto *Relocate = dyn_cast<GCRelocateInst>(V))
    V = Relocate->getDerivedPtr();
  return V;
}

class InvariantVerifier {
  const DataLayout &DL;
  CJIRVerifyStage Stage;
  bool HasStatepoints;
  ModuleSlotTracker MST;
  unsigned NumViolations = 0;

  // State for the current function.
  Function *F = nullptr;
  mutable std::optional<DominatorTree> DT;
  using SlotAccess = std::pair<int64_t, const Instruction *>;
  DenseMap<const Value *, SmallVector<SlotAccess, 4>> ReferenceSlots{};
  DenseMap<const Instruction *, unsigned> Order{};
  DenseMap<const BasicBlock *, SmallVector<const Instruction *, 4>>
      Safepoints{};

public:
  InvariantVerifier(const Module &M, CJIRVerifyStage Stage, bool HasStatepoints)
      : DL(M.getDataLayout()), Stage(Stage), HasStatepoints(HasStatepoints),
        MST(&M) {}
  InvariantVerifier(const InvariantVerifier &) = delete;
  InvariantVerifier &operator=(const InvariantVerifier &) = delete;

  unsigned getNumViolations() const { return NumViolations; }

  void verify(Function &Fn, const TargetLibraryInfo &TLI) {
    F = &Fn;
    DT.reset();
    ReferenceSlots.clear();
    Order.clear();
    Safepoints.clear();
    collect(TLI);
    for (Instruction &I : instructions(Fn)) {
      checkVectors(I);
      if (auto *MI = dyn_cast<MemIntrinsic>(&I))
        checkMemIntrinsic(*MI);
      checkIntegerCasts(I);
      checkReadOnlyArgument(I);
      if (auto *CB = dyn_cast<CallBase>(&I)) {
        checkAttributes(*CB);
        checkCall(*CB, TLI);
      }
    }
    if (HasStatepoints && Stage != CJIRVerifyStage::PreStatepoint)
      checkRelocation();
  }

private:
  void report(StringRef Invariant, const Twine &Message, const Value &V) {
    ++NumViolations;
    raw_ostream &OS = errs();
    OS << "cj-ir-verify: invariant " << Invariant << " violated in function '"
       << F->getName() << "': " << Message << "\n";
    MST.incorporateFunction(*F);
    V.print(OS, MST);
    OS << "\n";
  }

  void collect(const TargetLibraryInfo &TLI) {
    // Before rewriting, plain calls are safepoints even if a stray statepoint
    // is already present.
    const bool CallsAreSafepoints =
        Stage == CJIRVerifyStage::PreStatepoint || !HasStatepoints;
    unsigned Position = 0;
    for (Instruction &I : instructions(*F)) {
      Order[&I] = ++Position;
      auto *CB = dyn_cast<CallBase>(&I);
      if (CB && (isa<GCStatepointInst>(CB) ||
                 (CallsAreSafepoints && !callsGCLeafFunction(CB, TLI))))
        Safepoints[I.getParent()].push_back(&I);

      if (isManagedAS1RefAccess(I)) {
        recordSlot(getLoadStorePointerOperand(&I), I);
        continue;
      }
      switch (CB ? CB->getIntrinsicID() : Intrinsic::not_intrinsic) {
      case Intrinsic::cj_gcwrite_ref:
      case Intrinsic::cj_gcread_ref:
      case Intrinsic::cj_gcwrite_static_ref:
      case Intrinsic::cj_gcread_static_ref:
        recordSlot(cangjie::getPointerArg(CB), I);
        break;
      default:
        break;
      }
    }
  }

  void recordSlot(const Value *Ptr, const Instruction &Access) {
    Address Slot = decompose(Ptr, DL);
    ReferenceSlots[Slot.Base].emplace_back(Slot.Offset, &Access);
  }

  // StoreUnknownSizeManagedMemberValue uses the same destination for a
  // reference, a boxed primitive word and a generic record. A barrier on
  // the reference arm is not evidence about the primitive arm. Keep all
  // typed layout evidence and require the same kind to guard each access.
  bool isPrimitiveAlternative(const Instruction &Site,
                              const Instruction &Access) const {
    using namespace PatternMatch;
    using namespace cangjie;
    auto *Copy = dyn_cast<MemCpyInst>(&Site);
    if (!Copy || Copy->isVolatile() || DL.getPointerSize(1) != 8 ||
        !match(Copy->getLength(), m_SpecificInt(8)))
      return false;
    auto *Pred = Site.getParent()->getSinglePredecessor();
    auto *Guard = Pred ? dyn_cast<CondBrInst>(Pred->getTerminator()) : nullptr;
    if (!Guard || Guard->getSuccessor(0) != Site.getParent())
      return false;
    for (const Instruction &I : *Guard->getSuccessor(1)) {
      auto *Gen = dyn_cast<IntrinsicInst>(&I);
      if (!Gen || Gen->getIntrinsicID() != Intrinsic::cj_gcwrite_generic ||
          Gen->getArgOperand(GCWriteGeneric::DstPtr) != Copy->getRawDest())
        continue;
      Value *Box = Gen->getArgOperand(GCWriteGeneric::SrcPtr);
      Address Payload = decompose(Copy->getRawSource(), DL);
      if (Payload.Base != Box || Payload.Offset != 8)
        continue;
      Value *Kind;
      Value *Size = Gen->getArgOperand(GCWriteGeneric::Size);
      auto Scalar = m_SpecificICmp(ICmpInst::ICMP_ULT, m_Value(Kind),
                                   m_SpecificInt(20));
      auto Word = m_SpecificICmp(ICmpInst::ICMP_EQ, m_Specific(Size),
                                 m_SpecificInt(8));
      auto Present = m_SpecificICmp(ICmpInst::ICMP_NE, m_Specific(Box), m_Zero());
      auto Plain = m_c_And(Present, m_c_And(Scalar, Word));
      if (!match(Guard->getCondition(), Plain) || !Kind->getType()->isIntegerTy(8))
        continue;
      // Threading can separate the reference test from both accesses.
      // Its true edge must dominate the evidence, including AS1 loads.
      if (!DT)
        DT.emplace(*F);
      for (User *U : Kind->users()) {
        if (!match(U, m_SpecificICmp(ICmpInst::ICMP_SLT, m_Specific(Kind),
                                     m_Zero())))
          continue;
        for (User *Use : U->users()) {
          auto *Br = dyn_cast<CondBrInst>(Use);
          if (Br && DT->dominates(BasicBlockEdge(Br->getParent(),
                                                Br->getSuccessor(0)),
                                  Access.getParent()))
            return true;
        }
      }
    }
    return false;
  }

  /// Whether [Ptr, Ptr + Length) contains a reference slot according to a GEP
  /// on the way to Ptr, the type of its base, or another access in this
  /// function that goes through a barrier.
  bool provesReferenceSlot(const Value *Ptr, int64_t Length,
                           const Instruction &Site) const {
    int64_t Offset = 0;
    for (const Value *V = Ptr;;) {
      if (isa<BitCastOperator, AddrSpaceCastOperator>(V)) {
        V = cast<Operator>(V)->getOperand(0);
        continue;
      }
      auto *GEP = dyn_cast<GEPOperator>(V);
      if (!GEP)
        break;
      if (overlapsReference(GEP->getResultElementType(), Offset,
                            Offset + Length, DL))
        return true;
      APInt Delta(DL.getIndexTypeSizeInBits(GEP->getType()), 0);
      if (!GEP->accumulateConstantOffset(DL, Delta))
        break;
      Offset += Delta.getSExtValue();
      V = GEP->getPointerOperand();
    }

    Address Dest = decompose(Ptr, DL);
    Type *BaseTy = getCJPointeeType(Dest.Base, &Site);
    if (BaseTy &&
        overlapsReference(BaseTy, Dest.Offset, Dest.Offset + Length, DL))
      return true;
    auto Slots = ReferenceSlots.find(Dest.Base);
    int64_t RefSize = DL.getPointerSize(1);
    return Slots != ReferenceSlots.end() &&
           any_of(Slots->second, [&](const SlotAccess &Entry) {
             auto [Slot, Access] = Entry;
             return Slot < Dest.Offset + Length && Dest.Offset < Slot + RefSize &&
                    !isPrimitiveAlternative(Site, *Access);
           });
  }

  void checkVectors(const Instruction &I) {
    if (containsGCVector(I.getType()))
      return report(InvariantA, "vector of GC pointers in SSA form", I);
    if (auto *AI = dyn_cast<AllocaInst>(&I))
      if (containsGCVector(AI->getAllocatedType()))
        return report(InvariantA, "vector of GC pointers in an alloca", I);
    if (any_of(I.operands(),
               [](const Use &U) { return containsGCVector(U->getType()); }))
      report(InvariantA, "vector of GC pointers used as an operand", I);
  }

  void checkMemIntrinsic(const MemIntrinsic &MI) {
    // A length that is not constant is at least one reference if the
    // destination starts at a reference slot.
    int64_t Length = DL.getPointerSize(1);
    if (auto *Size = dyn_cast<ConstantInt>(MI.getLength()))
      Length =
          Size->getValue().getLimitedValue(std::numeric_limits<int32_t>::max());
    if (!Length || !provesReferenceSlot(MI.getRawDest(), Length, MI))
      return;

    auto *Set = dyn_cast<MemSetInst>(&MI);
    if (Set && !isa<UndefValue>(Set->getValue())) {
      auto *Fill = dyn_cast<ConstantInt>(Set->getValue());
      if (!Fill || !Fill->isZero())
        return report(InvariantB, "memset forges a managed reference", MI);
    }

    // cj-barrier-opt turns barriers it proves redundant into plain copies.
    if (!Set && Stage != CJIRVerifyStage::PreStatepoint)
      return;
    const Value *Base = stripRelocates(decompose(MI.getRawDest(), DL).Base);
    if (!isGCPointerType(MI.getRawDest()->getType()) || isGCPlainOrFresh(Base))
      return;
    report(InvariantB,
           Set ? "memset clears a managed reference without a write barrier"
               : "copy overwrites a managed reference without a write barrier",
           MI);
  }

  /// Storage that needs no barrier: the stack, and objects allocated here.
  static bool isGCPlainOrFresh(const Value *Base) {
    SmallPtrSet<const Value *, 8> Seen;
    SmallVector<const Value *, 8> Worklist{Base};
    while (!Worklist.empty()) {
      const Value *V = stripRelocates(Worklist.pop_back_val());
      if (!Seen.insert(V).second)
        continue;
      if (auto *Phi = dyn_cast<PHINode>(V)) {
        append_range(Worklist, Phi->incoming_values());
      } else if (auto *Sel = dyn_cast<SelectInst>(V)) {
        Worklist.push_back(Sel->getTrueValue());
        Worklist.push_back(Sel->getFalseValue());
      } else if (isa<GEPOperator, BitCastOperator, AddrSpaceCastOperator,
                     FreezeInst>(V)) {
        Worklist.push_back(cast<User>(V)->getOperand(0));
      } else if (!isa<AllocaInst>(V) && !isFreshAllocation(V)) {
        return false;
      }
    }
    return true;
  }

  /// Whether a safepoint lies between From and To in the same block.
  bool crossesSafepoint(const Instruction *From, const Instruction *To) const {
    auto It = Safepoints.find(From->getParent());
    return It != Safepoints.end() &&
           any_of(It->second, [&](const Instruction *SP) {
             return Order.lookup(From) < Order.lookup(SP) &&
                    Order.lookup(SP) < Order.lookup(To);
           });
  }

  // DirectRuntimeLeaves converts generic barrier addresses to UInt64 after
  // relocation. Only the pointer positions of the exact native leaf ABI
  // consume those addresses synchronously. A leaf alone can still capture.
  bool isDirectBarrierAddress(const Use &U) const {
    auto *CB = dyn_cast<CallBase>(U.getUser());
    if (!CB || !HasStatepoints || Stage == CJIRVerifyStage::PreStatepoint ||
        !CB->isArgOperand(&U) || !cjcj::direct_runtime::enabled(*F->getParent()))
      return false;
    const Function *Leaf = CB->getCalledFunction();
    if (!Leaf || !Leaf->isDeclaration() || !Leaf->hasCangjieGC() ||
        !Leaf->hasFnAttribute("gc-leaf-function") ||
        Leaf->hasFnAttribute("gc-safepoint") || CB->hasFnAttr("cj2c") ||
        CB->getCallingConv() != CallingConv::C ||
        Leaf->getCallingConv() != CallingConv::C || Leaf->isVarArg() ||
        !CB->getType()->isIntegerTy(64) ||
        !all_of(CB->args(), [](const Use &A) {
          return A->getType()->isIntegerTy(64);
        }))
      return false;
    for (const auto &Entry : cjcj::direct_runtime::Generics)
      if (Leaf->getName() == Entry.Native &&
          Entry.Signature.size() == CB->arg_size() + 1)
        return Entry.Signature[1 + CB->getArgOperandNo(&U)] == 'p';
    return false;
  }

  /// Follow the integer copy of a reference made by Root.
  bool isTransientAddress(const Instruction *Root) const {
    SmallPtrSet<const Instruction *, 8> Seen;
    SmallVector<const Instruction *, 8> Worklist{Root};
    while (!Worklist.empty()) {
      const Instruction *I = Worklist.pop_back_val();
      if (!Seen.insert(I).second)
        continue;
      for (const Use &U : I->uses()) {
        auto *UI = cast<Instruction>(U.getUser());
        if (UI->getParent() != Root->getParent() || crossesSafepoint(Root, UI))
          return false;
        // checkIntegerCasts covers a cast back to a managed reference. Any
        // other pointer is one more copy that the collector does not see.
        if ((I == Root && isa<PtrToIntInst>(I) && isDirectBarrierAddress(U)) ||
            isa<ICmpInst>(UI) ||
            (isa<IntToPtrInst>(UI) && isGCPtrOrVector(UI->getType())))
          continue;
        if (!isa<BinaryOperator>(UI) && !isa<CastInst>(UI) &&
            !isa<FreezeInst>(UI))
          return false;
        Worklist.push_back(UI);
      }
    }
    return true;
  }

  /// Match inttoptr(bitops(ptrtoint P)) with constant bit operations, which
  /// strips or adds the color bits of the reference P.
  bool isRecoveredReference(const IntToPtrInst &Cast) const {
    const Value *V = Cast.getOperand(0);
    while (auto *BO = dyn_cast<BinaryOperator>(V)) {
      if (!BO->isBitwiseLogicOp() && !BO->isShift())
        return false;
      if (!isa<ConstantInt>(BO->getOperand(1)))
        return false;
      V = BO->getOperand(0);
    }
    auto *Bits = dyn_cast<PtrToIntInst>(V);
    return Bits && isGCPointerType(Bits->getPointerOperand()->getType()) &&
           Bits->getParent() == Cast.getParent() &&
           !crossesSafepoint(Bits, &Cast);
  }

  void checkIntegerCasts(const Instruction &I) {
    if (auto *Cast = dyn_cast<IntToPtrInst>(&I)) {
      if (isGCPtrOrVector(Cast->getType()) && !isRecoveredReference(*Cast))
        report(InvariantC, "inttoptr forges a managed reference", I);
    } else if (isa<PtrToIntInst, PtrToAddrInst>(&I)) {
      if (isGCPtrOrVector(I.getOperand(0)->getType()) &&
          !isTransientAddress(&I))
        report(InvariantC, "integer copy of a managed reference escapes", I);
    }
    for (const Use &U : I.operands()) {
      auto *CE = dyn_cast<ConstantExpr>(U);
      if (CE && CE->getOpcode() == Instruction::IntToPtr &&
          isGCPtrOrVector(CE->getType()))
        report(InvariantC, "constant inttoptr used as a managed reference", I);
    }
  }

  void checkAttributes(const CallBase &CB) {
    if (isCJWriteBarrierIntrinsic(CB.getIntrinsicID()) && CB.onlyReadsMemory())
      report(InvariantE, "write barrier is marked as not writing memory", CB);
  }

  void checkReadOnlyArgument(const Instruction &I) {
    const Value *Ptr = getLoadStorePointerOperand(&I);
    if (auto *MI = dyn_cast<MemIntrinsic>(&I))
      Ptr = MI->getRawDest();
    else if (!isa<StoreInst>(I))
      return;
    auto *Arg = dyn_cast<Argument>(getUnderlyingObject(Ptr));
    if (Arg && Arg->onlyReadsMemory())
      report(InvariantE, "store through a readonly argument", I);
  }

  void checkCall(const CallBase &CB, const TargetLibraryInfo &TLI) {
    if (Stage == CJIRVerifyStage::PreStatepoint || !HasStatepoints) {
      if (isa<GCStatepointInst, GCRelocateInst, GCResultInst>(CB))
        report(InvariantD, "statepoint exists before statepoint rewriting", CB);
      // cj-rewrite-statepoint has no way to wrap a callbr and skips it.
      else if (isa<CallBrInst>(CB) && !callsGCLeafFunction(&CB, TLI))
        report(InvariantD, "callbr cannot be rewritten into a statepoint", CB);
      return;
    }

    if (auto *Relocate = dyn_cast<GCRelocateInst>(&CB)) {
      if (!isGCPointerType(Relocate->getType()))
        report(InvariantD, "relocate does not yield a scalar GC pointer", CB);
      return;
    }
    if (isa<GCStatepointInst>(CB)) {
      if (auto Live = CB.getOperandBundle(LLVMContext::OB_gc_live))
        if (any_of(Live->Inputs,
                   [](const Use &U) { return !isGCPointerType(U->getType()); }))
          report(InvariantD, "gc-live operand is not a scalar GC pointer", CB);
      if (auto Live = CB.getOperandBundle("struct-live"))
        if (any_of(Live->Inputs, [](const Use &U) {
              return !U->getType()->isPointerTy() ||
                     isGCPointerType(U->getType());
            }))
          report(InvariantD, "struct-live operand is not a stack address", CB);
      return;
    }
    if (!isa<IntrinsicInst>(CB) && !callsGCLeafFunction(&CB, TLI))
      report(InvariantD, "safepoint call is not wrapped in a statepoint", CB);
  }

  // The Cangjie value ABI passes aggregate descriptors by address. The
  // caller roots the contents, while the slot itself cannot move. Rewriting
  // strips noalias and dereferenceable, but retains the parameter layout.
  // An arbitrary AS0 pointer (in particular a load) has no such guarantee.
  static bool isCallerSlot(const Argument &A) {
    const Function *F = A.getParent();
    return A.getType()->isPointerTy() && A.getType()->getPointerAddressSpace() == 0 &&
           F->hasCangjieGC() && !F->hasFnAttribute("cfunc") &&
           !F->hasFnAttribute("c2cj") && !F->hasFnAttribute("cj2c") &&
           !F->hasFnAttribute("pkg_c_wrapper") && !F->hasFnAttribute("cjstub") &&
           getCJParamLayout(F, A.getArgNo());
  }

  /// Constants and stack addresses are not moved by the collector. Any other
  /// origin may be, including integers and pointers outside addrspace(1).
  static bool mayBeRelocated(const Value *V) {
    SmallPtrSet<const Value *, 8> Seen;
    SmallVector<const Value *, 8> Worklist{V};
    while (!Worklist.empty()) {
      V = Worklist.pop_back_val();
      if (!Seen.insert(V).second)
        continue;
      if (isa<Constant, AllocaInst>(V))
        continue;
      if (auto *Arg = dyn_cast<Argument>(V); Arg && isCallerSlot(*Arg))
        continue;
      if (auto *Phi = dyn_cast<PHINode>(V)) {
        append_range(Worklist, Phi->incoming_values());
      } else if (auto *Sel = dyn_cast<SelectInst>(V)) {
        Worklist.push_back(Sel->getTrueValue());
        Worklist.push_back(Sel->getFalseValue());
      } else if (isa<GetElementPtrInst, BitCastInst, AddrSpaceCastInst,
                     FreezeInst>(V)) {
        Worklist.push_back(cast<Instruction>(V)->getOperand(0));
      } else if (auto *Relocate = dyn_cast<GCRelocateInst>(V)) {
        Worklist.push_back(Relocate->getDerivedPtr());
      } else {
        return true;
      }
    }
    return false;
  }

  /// cj-rewrite-statepoint deliberately records no live set for stack checks
  /// and for CJ_MCC_ThrowException, so there is no relocation to require.
  static bool hasLiveSet(const GCStatepointInst &SP) {
    const Function *Callee = SP.getActualCalledFunction();
    return SP.getID() != Cangjie::CJStatepointID::StackCheck &&
           !(Callee && Callee->getName() == "CJ_MCC_ThrowException");
  }

  /// The last statepoint in BB with a live set and an order in (Begin, End).
  const Instruction *findSafepoint(const BasicBlock *BB, unsigned Begin,
                                   unsigned End) const {
    auto It = Safepoints.find(BB);
    if (It == Safepoints.end())
      return nullptr;
    for (const Instruction *SP : reverse(It->second)) {
      if (!hasLiveSet(*cast<GCStatepointInst>(SP)))
        continue;
      unsigned Position = Order.lookup(SP);
      if (Begin < Position && Position < End)
        return SP;
    }
    return nullptr;
  }

  /// Walk backwards from every use of V to its definition.
  void checkRelocation(const Value &V) {
    constexpr unsigned BlockEnd = std::numeric_limits<unsigned>::max();
    auto *Def = dyn_cast<Instruction>(&V);
    const BasicBlock *DefBB = Def ? Def->getParent() : &F->getEntryBlock();
    const unsigned DefOrder = Def ? Order.lookup(Def) : 0;
    SmallPtrSet<const BasicBlock *, 16> LiveOut;
    SmallVector<const BasicBlock *, 16> Worklist;

    auto Visit = [&](const BasicBlock *BB, unsigned End) {
      if (BB == DefBB)
        return findSafepoint(BB, DefOrder, End);
      if (const Instruction *SP = findSafepoint(BB, 0, End))
        return SP;
      append_range(Worklist, predecessors(BB));
      return static_cast<const Instruction *>(nullptr);
    };

    for (const Use &U : V.uses()) {
      auto *User = cast<Instruction>(U.getUser());
      const Instruction *SP;
      if (auto *Phi = dyn_cast<PHINode>(User)) {
        const BasicBlock *Pred = Phi->getIncomingBlock(U);
        SP = LiveOut.insert(Pred).second ? Visit(Pred, BlockEnd) : nullptr;
      } else {
        SP = Visit(User->getParent(), Order.lookup(User));
      }
      while (!SP && !Worklist.empty()) {
        const BasicBlock *BB = Worklist.pop_back_val();
        if (LiveOut.insert(BB).second)
          SP = Visit(BB, BlockEnd);
      }
      if (!SP)
        continue;
      if (!mayBeRelocated(&V))
        return;
      report(InvariantD, "unrelocated reference is used after a statepoint", V);
      errs() << "  used by:";
      User->print(errs(), MST);
      errs() << "\n  across:";
      SP->print(errs(), MST);
      errs() << "\n";
      return;
    }
  }

  void checkRelocation() {
    if (Safepoints.empty())
      return;
    for (const Argument &Arg : F->args())
      if (isGCPtrOrVector(Arg.getType()))
        checkRelocation(Arg);
    for (const Instruction &I : instructions(*F))
      if (isGCPtrOrVector(I.getType()))
        checkRelocation(I);
  }
};

bool containsStatepoints(const Module &M) {
  return M.getModuleFlag("HasRewrittenStatepoint") ||
         any_of(M, [](const Function &F) {
           return F.getIntrinsicID() == Intrinsic::cj_gc_statepoint &&
                  !F.use_empty();
         });
}

} // namespace

namespace cjcj {

std::optional<CJIRVerifyStage> CJIRVerifierPass::parsePassName(StringRef Name) {
  if (Name == "cj-ir-verify")
    return CJIRVerifyStage::Auto;
  if (Name == "cj-ir-verify<pre-statepoint>")
    return CJIRVerifyStage::PreStatepoint;
  if (Name == "cj-ir-verify<post-statepoint>")
    return CJIRVerifyStage::PostStatepoint;
  return std::nullopt;
}

bool CJIRVerifierPass::isEnabledInPipelines() {
  if (VerifyInPipelines)
    return true;
  std::optional<std::string> Env = sys::Process::GetEnv("CJCJ_VERIFY_IR");
  return Env && *Env == "1";
}

PreservedAnalyses CJIRVerifierPass::run(Module &M, ModuleAnalysisManager &AM) {
  // Wasm has no statepoints: roots live in the shadow frames of cj-wasm-roots.
  bool HasStatepoints =
      !M.getTargetTriple().isWasm() &&
      (Stage == CJIRVerifyStage::PostStatepoint || containsStatepoints(M));
  auto &FAM = AM.getResult<FunctionAnalysisManagerModuleProxy>(M).getManager();
  InvariantVerifier Verifier(M, Stage, HasStatepoints);
  for (Function &F : M)
    if (!F.isDeclaration() && F.hasCangjieGC())
      Verifier.verify(F, FAM.getResult<TargetLibraryAnalysis>(F));

  if (unsigned N = Verifier.getNumViolations()) {
    std::string Message = "cj-ir-verify: " + std::to_string(N) +
                          " invariant violation(s) in module '" +
                          M.getName().str() + "'";
    if (VerifyFatal)
      report_fatal_error(StringRef(Message), /*gen_crash_diag=*/false);
    errs() << Message << "\n";
  }
  return PreservedAnalyses::all();
}

} // namespace cjcj
