//===- PlaceSafepoints.cpp - Place GC Safepoints --------------------------===//
//
// Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
// See https://llvm.org/LICENSE.txt for license information.
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
//
//===----------------------------------------------------------------------===//
//
// Place garbage collection safepoints at appropriate locations in the IR. This
// does not make relocation semantics or variable liveness explicit.  That's
// done by RewriteStatepointsForGC.
//
// Terminology:
// - A call is said to be "parseable" if there is a stack map generated for the
// return PC of the call.  A runtime can determine where values listed in the
// deopt arguments and (after RewriteStatepointsForGC) gc arguments are located
// on the stack when the code is suspended inside such a call.  Every parse
// point is represented by a call wrapped in an gc.statepoint intrinsic.
// - A "poll" is an explicit check in the generated code to determine if the
// runtime needs the generated code to cooperate by calling a helper routine
// and thus suspending its execution at a known state. The call to the helper
// routine will be parseable.  The (gc & runtime specific) logic of a poll is
// assumed to be provided in a function of the name "gc.safepoint_poll".
//
// We aim to insert polls such that running code can quickly be brought to a
// well defined state for inspection by the collector.  In the current
// implementation, this is done via the insertion of poll sites at method entry
// and the backedge of most loops.  We try to avoid inserting more polls than
// are necessary to ensure a finite period between poll sites.  This is not
// because the poll itself is expensive in the generated code; it's not.  Polls
// do tend to impact the optimizer itself in negative ways; we'd like to avoid
// perturbing the optimization of the method as much as we can.
//
// We also need to make most call sites parseable.  The callee might execute a
// poll (or otherwise be inspected by the GC).  If so, the entire stack
// (including the suspended frame of the current method) must be parseable.
//
// This pass will insert:
// - Call parse points ("call safepoints") for any call which may need to
// reach a safepoint during the execution of the callee function.
// - Backedge safepoint polls and entry safepoint polls to ensure that
// executing code reaches a safepoint poll in a finite amount of time.
//
// We do not currently support return statepoints, but adding them would not
// be hard.  They are not required for correctness - entry safepoints are an
// alternative - but some GCs may prefer them.  Patches welcome.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/PlaceSafepoints.h"

#include "llvm/InitializePasses.h"
#include "llvm/Pass.h"

#include "llvm/ADT/SetVector.h"
#include "llvm/ADT/Statistic.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Analysis/CFG.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/Analysis/ScalarEvolution.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/CJIntrinsics.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/LegacyPassManager.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/IR/PatternMatch.h"
#include "llvm/IR/Statepoint.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Support/Debug.h"
#include "llvm/Support/KnownBits.h"
#include "llvm/Transforms/Scalar.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/Local.h"

#define DEBUG_TYPE "safepoint-placement"

STATISTIC(NumEntrySafepoints, "Number of entry safepoints inserted");
STATISTIC(NumBackedgeSafepoints, "Number of backedge safepoints inserted");

STATISTIC(CallInLoop,
          "Number of loops without safepoints due to calls in loop");
STATISTIC(FiniteExecution,
          "Number of loops without safepoints finite execution");

using namespace llvm;

// Ignore opportunities to avoid placing safepoints on backedges, useful for
// validation
static cl::opt<bool> AllBackedges("cj-spp-all-backedges", cl::Hidden,
                                  cl::init(false));

static cl::opt<bool> CJAggressiveSafepoint("cj-agg-safepoint", cl::Hidden,
                                           cl::init(false));

/// How narrow does the trip count of a loop have to be to have to be considered
/// "counted"?  Counted loops do not get safepoints at backedges.
cl::opt<int> CountedLoopTripWidth("cj-spp-counted-loop-trip-width", cl::Hidden,
                                  cl::init(32));

// If true, split the backedge of a loop when placing the safepoint, otherwise
// split the latch block itself.  Both are useful to support for
// experimentation, but in practice, it looks like splitting the backedge
// optimizes better.
static cl::opt<bool> SplitBackedge("cj-spp-split-backedge", cl::Hidden,
                                   cl::init(false));

static cl::opt<bool> InvokeGC(
    "insert-invokegc-before-safepoint",
    llvm::cl::desc("Insert InvokeGC before safepoint to execute CJ GC"),
    cl::Hidden, cl::init(false));

static cl::opt<unsigned> CJStripMineChunkBits(
    "cj-strip-mine-chunk-bits", cl::Hidden, cl::init(10),
    cl::desc("Log2 chunk size for Cangjie counted-loop strip-mining "
             "(0 disables strip-mining)"));

struct CountedLoopStripInfo {
  BasicBlock *Pre = nullptr;
  BasicBlock *Header = nullptr;
  BasicBlock *Latch = nullptr;
  PHINode *IV = nullptr;
  Instruction *Next = nullptr;
  ICmpInst *Cmp = nullptr;
  unsigned LimitOpIdx = 1;
  unsigned StepLog2 = 0; // |Step| = 2^StepLog2, StepLog2 in [0, 6]
  bool IsAscending = true;
  bool IsHeaderCounted = false;
  unsigned HeaderBodyIdx = 0;
  bool EntryGuarded = false;
  bool AlignmentGuaranteed = true;
  ICmpInst::Predicate ContinuePred = ICmpInst::BAD_ICMP_PREDICATE;
};

namespace llvm {
extern cl::opt<bool> DisableGCSupport;
extern cl::opt<bool> EnableBarrierOnly;
}
namespace {

/// An analysis pass whose purpose is to identify each of the backedges in
/// the function which require a safepoint poll to be inserted.
struct PlaceBackedgeSafepointsImpl : public FunctionPass {
  static char ID;

  /// The output of the pass - gives a list of each backedge (described by
  /// pointing at the branch) which need a poll inserted.
  std::vector<Instruction *> PollLocations;
  SmallVector<CountedLoopStripInfo, 4> StripMinedLoops;
  /// Upper bound on unpolled iterations per entry for loops whose backedge
  /// poll was elided (finite/bounded loops) or moved to strip.poll.backedge
  /// (strip-mined loops). Used to soundly bound TTSP of enclosing loops.
  DenseMap<Loop *, uint64_t> BoundedUnpolledTrips;

  /// True unless we're running spp-no-calls in which case we need to disable
  /// the call-dependent placement opts.
  bool CallSafepointsEnabled;
  unsigned TripWidth;

  ScalarEvolution *SE = nullptr;
  DominatorTree *DT = nullptr;
  LoopInfo *LI = nullptr;
  TargetLibraryInfo *TLI = nullptr;

  PlaceBackedgeSafepointsImpl(bool CallSafepoints = false,
                             unsigned TripWidth = CountedLoopTripWidth)
      : FunctionPass(ID), CallSafepointsEnabled(CallSafepoints),
        TripWidth(TripWidth) {
  }

  bool runOnLoop(Loop *);
  void runOnLoopAndSubLoops(Loop *L) {
    // Visit all the subloops
    for (Loop *I : *L)
      runOnLoopAndSubLoops(I);
    runOnLoop(L);
  }

  bool runOnFunction(Function &F) override {
    SE = &getAnalysis<ScalarEvolutionWrapperPass>().getSE();
    DT = &getAnalysis<DominatorTreeWrapperPass>().getDomTree();
    LI = &getAnalysis<LoopInfoWrapperPass>().getLoopInfo();
    TLI = &getAnalysis<TargetLibraryInfoWrapperPass>().getTLI(F);
    for (Loop *I : *LI) {
      runOnLoopAndSubLoops(I);
    }
    return false;
  }

  void getAnalysisUsage(AnalysisUsage &AU) const override {
    AU.addRequired<DominatorTreeWrapperPass>();
    AU.addRequired<ScalarEvolutionWrapperPass>();
    AU.addRequired<LoopInfoWrapperPass>();
    AU.addRequired<TargetLibraryInfoWrapperPass>();
    // We no longer modify the IR at all in this pass.  Thus all
    // analysis are preserved.
    AU.setPreservesAll();
  }
};
} // namespace

static cl::opt<bool> NoEntry("cj-spp-no-entry", cl::Hidden, cl::init(false));
static cl::opt<bool> NoCall("cj-spp-no-call", cl::Hidden, cl::init(false));
static cl::opt<bool> NoBackedge("cj-spp-no-backedge", cl::Hidden, cl::init(false));

namespace {
const char *MCCYieldStr = "CJ_MCC_HandleSafepoint";
const char *GCSafeStr = "gc.safepoint_poll";
const char *InvokeGCStr = "CJ_MCC_InvokeGC";
} // namespace

static bool createGCSafepointPoll(Module &M) {
  Function *GCSafePointFunc = M.getFunction(GCSafeStr);
  if (GCSafePointFunc != nullptr) { // have gc.safepoint_poll in module
    return false;
  }
  FunctionType *FuncType =
      FunctionType::get(Type::getVoidTy(M.getContext()), false);
  Function *MCCYieldFun =
      cast<Function>(M.getOrInsertFunction(MCCYieldStr, FuncType).getCallee());
  MCCYieldFun->setUnnamedAddr(GlobalVariable::UnnamedAddr::Local);
  if (!Triple(M.getTargetTriple()).isARM())
    MCCYieldFun->setCallingConv(CallingConv::CangjieGC);
  MCCYieldFun->addFnAttr("gc-safepoint");
  GlobalVariable *CJFuncGV = cast<GlobalVariable>(M.getOrInsertGlobal(
      "CJ_MCC_HandleSafepoint.CJStubGV", MCCYieldFun->getType()));
  CJFuncGV->setInitializer(MCCYieldFun);
  CJFuncGV->setLinkage(GlobalVariable::InternalLinkage);
  CJFuncGV->addAttribute("cj-native");
  Function *DoSafepointFun =
      cast<Function>(M.getOrInsertFunction(GCSafeStr, FuncType).getCallee());
  BasicBlock *BB = BasicBlock::Create(M.getContext(), "entry", DoSafepointFun);
  IRBuilder<> builder(BB);
  CallInst *Call = builder.CreateCall(MCCYieldFun);
  if (!Triple(M.getTargetTriple()).isARM())
    Call->setCallingConv(CallingConv::CangjieGC);
  builder.CreateRetVoid();
  return true;
}

static void removeGCSafepointPoll(Module &M) {
  auto *F = M.getFunction("gc.safepoint_poll");
  assert(F && "gc.safepoint_poll function is missing");
  // The PlaceSafepoints pass is complete, "gc.safepoint_poll" function
  // is discarded now.
  F->eraseFromParent();
}

static bool placeSafepoint(Function &F, const TargetLibraryInfo &TLI,
                           unsigned TripWidth);

namespace {
class PlaceSafepointsLegacyPass : public ModulePass {
public:
  static char ID; // Pass identification, replacement for typeid

  explicit PlaceSafepointsLegacyPass(unsigned TripWidth = 0)
      : ModulePass(ID), TripWidth(TripWidth) {
  }
  ~PlaceSafepointsLegacyPass() = default;

  bool runOnModule(Module &M) override {
    bool Changed = false;

    if (DisableGCSupport || EnableBarrierOnly)
      return Changed;
    // See PlaceSafepoints::run.
    if (Triple(M.getTargetTriple()).isWasm())
      return Changed;

    // create gc.safepoint_poll for PlaceSafepoints pass.
    bool IsCreated = createGCSafepointPoll(M);
    for (auto &F : M) {
      const TargetLibraryInfo &TLI =
          getAnalysis<TargetLibraryInfoWrapperPass>().getTLI(F);
      Changed |= placeSafepoint(F, TLI, TripWidth);
    }
    if (IsCreated) {
      removeGCSafepointPoll(M);
      Changed = true;
    }
    return Changed;
  }

  void getAnalysisUsage(AnalysisUsage &AU) const override {
    // We modify the graph wholesale (inlining, block insertion, etc).  We
    // preserve nothing at the moment.  We could potentially preserve dom tree
    // if that was worth doing
    AU.addRequired<TargetLibraryInfoWrapperPass>();
  }

private:
  unsigned TripWidth;
};
} // namespace

// Insert a safepoint poll immediately before the given instruction.  Does
// not handle the parsability of state at the runtime call, that's the
// callers job.
char PlaceBackedgeSafepointsImpl::ID = 0;
char PlaceSafepointsLegacyPass::ID = 0;

static void
InsertSafepointPoll(Instruction *InsertBefore,
                    std::vector<CallBase *> &ParsePointsNeeded /*rval*/,
                    const TargetLibraryInfo &TLI);

static bool isCangjieFunc(const Function *F) {
  if (F != nullptr) {
    return F->hasCangjieGC();
  } else {
    return false;
  }
}

static bool needsStatepoint(CallBase *Call, const TargetLibraryInfo &TLI) {
  if (callsGCLeafFunction(Call, TLI))
    return false;
  if (auto *CI = dyn_cast<CallInst>(Call)) {
    if (CI->isInlineAsm())
      return false;
  }
  if (!isCangjieFunc(Call->getCalledFunction())) {
    // Return false, which means that the safepoint will not be inserted.
    // We assume that the safepoint is inserted only in the Cangjie function,
    // and other functions(e.g: std and runtime functions) do not.
    return false;
  }
  return !(isa<GCStatepointInst>(Call) || isa<GCRelocateInst>(Call) ||
           isa<GCResultInst>(Call));
}

/// Returns true if this loop is known to contain a call safepoint which
/// must unconditionally execute on any iteration of the loop which returns
/// to the loop header via an edge from Pred.  Returns a conservative correct
/// answer; i.e. false is always valid.
static bool containsUnconditionalCallSafepoint(Loop *L, BasicBlock *Header,
                                               BasicBlock *Pred,
                                               DominatorTree &DT,
                                               const TargetLibraryInfo &TLI) {
  // In general, we're looking for any cut of the graph which ensures
  // there's a call safepoint along every edge between Header and Pred.
  // For the moment, we look only for the 'cuts' that consist of a single call
  // instruction in a block which is dominated by the Header and dominates the
  // loop latch (Pred) block.  Somewhat surprisingly, walking the entire chain
  // of such dominating blocks gets substantially more occurrences than just
  // checking the Pred and Header blocks themselves.  This may be due to the
  // density of loop exit conditions caused by range and null checks.
  // TODO: structure this as an analysis pass, cache the result for subloops,
  // avoid dom tree recalculations
  assert(DT.dominates(Header, Pred) && "loop latch not dominated by header?");

  BasicBlock *Current = Pred;
  while (true) {
    for (Instruction &I : *Current) {
      if (auto *Call = dyn_cast<CallBase>(&I))
        // Note: Technically, needing a safepoint isn't quite the right
        // condition here.  We should instead be checking if the target method
        // has an
        // unconditional poll. In practice, this is only a theoretical concern
        // since we don't have any methods with conditional-only safepoint
        // polls.
        if (needsStatepoint(Call, TLI) &&
            !Call->getCalledFunction()->isDeclaration() &&
            !Call->getCalledFunction()->hasFnAttribute("cj_fast_call"))
          return true;
    }

    if (Current == Header)
      break;
    Current = DT.getNode(Current)->getIDom()->getBlock();
  }

  return false;
}

// A checked search carries the sum instead of the midpoint. The overflow
// edge must leave the loop before the sum can reach the next iteration.
static unsigned getCheckedBisectionBound(Loop *L, BasicBlock *Latch,
                                         Value *Mid, PHINode *NextLo,
                                         PHINode *NextHi, Value *First,
                                         Value *Last) {
  using namespace PatternMatch;
  Value *SumValue;
  PHINode *Sum;
  if (!match(First, m_Zero()) ||
      !match(Mid, m_AShr(m_Value(SumValue), m_One())) ||
      !(Sum = dyn_cast<PHINode>(SumValue)) ||
      Sum->getParent() != L->getHeader() ||
      Sum->getIncomingValueForBlock(L->getLoopPreheader()) != Last)
    return 0;

  auto *Guard = dyn_cast<BranchInst>(NextLo->getParent()->getTerminator());
  Value *Pair;
  if (!Guard || !Guard->isConditional() || L->contains(Guard->getSuccessor(0)) ||
      !match(Guard->getCondition(), m_ExtractValue<1>(m_Value(Pair))) ||
      !match(Pair, m_Intrinsic<Intrinsic::sadd_with_overflow>(
                       m_Specific(NextLo), m_Specific(NextHi))) ||
      !match(Sum->getIncomingValueForBlock(Latch),
             m_ExtractValue<0>(m_Specific(Pair))))
    return 0;

  // A negative Last fails the latch test after either update. Otherwise
  // [0, Last] has at most 2^(W-1) elements. The signed shift leaves room
  // for both +/- 1 updates, and each successful backedge at least halves
  // the interval. At most W iterations include the final failed test.
  return Sum->getType()->getIntegerBitWidth();
}

// SCEV cannot express a bisection as an add recurrence. Recognize a
// rotated search with a loop-carried midpoint or sum. On each incoming edge of
// the latch exactly one endpoint moves past the midpoint. The signed
// latch test rejects empty intervals, so the number of remaining elements
// at least halves on every backedge.
static unsigned getBisectionTripBound(Loop *L, BasicBlock *Latch) {
  using namespace PatternMatch;
  BasicBlock *Pre = L->getLoopPreheader();
  auto *Br = dyn_cast<BranchInst>(Latch->getTerminator());
  if (!Pre || L->getLoopLatch() != Latch || !Br || !Br->isConditional() ||
      !L->isLoopExiting(Latch))
    return 0;

  CmpPredicate Pred;
  PHINode *NextLo, *NextHi;
  Value *LoV = nullptr, *HiV = nullptr;
  if (!match(Br->getCondition(), m_ICmp(Pred, m_Value(LoV), m_Value(HiV))) ||
      !(NextLo = dyn_cast<PHINode>(LoV)) || !(NextHi = dyn_cast<PHINode>(HiV)) ||
      NextLo->getParent() != NextHi->getParent() ||
      !L->contains(NextLo->getParent()) ||
      NextLo->getNumIncomingValues() != 2)
    return 0;
  if (Br->getSuccessor(1) == L->getHeader())
    Pred = ICmpInst::getInversePredicate(Pred);
  if (Pred != ICmpInst::ICMP_SLE)
    return 0;

  // Identify the unchanged endpoints and the midpoint on the two edges.
  BasicBlock *Left = NextLo->getIncomingBlock(0);
  BasicBlock *Right = NextLo->getIncomingBlock(1);
  if (isa<PHINode>(NextLo->getIncomingValue(1)))
    std::swap(Left, Right);
  auto *Lo = dyn_cast<PHINode>(NextLo->getIncomingValueForBlock(Left));
  auto *Hi = dyn_cast<PHINode>(NextHi->getIncomingValueForBlock(Right));
  Value *Mid;
  if (!Lo || !Hi || Lo->getParent() != L->getHeader() ||
      Hi->getParent() != L->getHeader() ||
      !match(NextLo->getIncomingValueForBlock(Right),
             m_Add(m_Value(Mid), m_One())) ||
      !match(NextHi->getIncomingValueForBlock(Left),
             m_Add(m_Specific(Mid), m_AllOnes())) ||
      Lo->getIncomingValueForBlock(Latch) != NextLo ||
      Hi->getIncomingValueForBlock(Latch) != NextHi)
    return 0;

  auto *MidPhi = dyn_cast<PHINode>(Mid);
  if (!MidPhi)
    return getCheckedBisectionBound(L, Latch, Mid, NextLo, NextHi,
                                    Lo->getIncomingValueForBlock(Pre),
                                    Hi->getIncomingValueForBlock(Pre));
  if (NextLo->getParent() != Latch || MidPhi->getParent() != L->getHeader() ||
      !match(MidPhi->getIncomingValueForBlock(Latch),
             m_AShr(m_c_Add(m_Specific(NextLo), m_Specific(NextHi)), m_One())))
    return 0;

  const APInt *First, *Last, *Center;
  if (!match(Lo->getIncomingValueForBlock(Pre), m_APInt(First)) ||
      !match(Hi->getIncomingValueForBlock(Pre), m_APInt(Last)) ||
      !match(MidPhi->getIncomingValueForBlock(Pre), m_APInt(Center)) ||
      First->isNegative() || First->ugt(*Last) ||
      Last->getActiveBits() + 2 > Last->getBitWidth() ||
      *Center != (*First + *Last).lshr(1))
    return 0;
  // Twice Last fits in the signed type, as do Mid +/- 1.
  return (*Last - *First + 1).getActiveBits();
}

static bool mustBeCJFiniteCountedLoop(Loop *L, ScalarEvolution *SE,
                                      BasicBlock *Pred, APInt &LoopCount,
                                      unsigned TripWidth) {
  APInt MaxSubLoopCount(64, 1);
  for (const auto &SubL : L->getSubLoops()) {
    SmallVector<BasicBlock*, 16> LoopLatches;
    SubL->getLoopLatches(LoopLatches);
    for (BasicBlock *SubPred : LoopLatches) {
      assert(SubL->contains(SubPred));
      APInt SubLoopCount(64, 1);
      if (!mustBeCJFiniteCountedLoop(SubL, SE, SubPred, SubLoopCount, TripWidth)) {
        return false;
      }
      if (SubLoopCount.getZExtValue() > MaxSubLoopCount.getZExtValue()) {
        MaxSubLoopCount = SubLoopCount;
      }
    }
  }

  auto FitsBudget = [&](const SCEV *Backedges) {
    if (isa<SCEVCouldNotCompute>(Backedges))
      return false;
    APInt Count = SE->getUnsignedRange(Backedges).getUnsignedMax();
    if (!Count.isIntN(64))
      return false;
    bool Overflow;
    APInt Trips = Count.zextOrTrunc(64).uadd_ov(APInt(64, 1), Overflow);
    if (Overflow)
      return false;
    LoopCount = Trips.umul_ov(MaxSubLoopCount, Overflow);
    return !Overflow && (LoopCount - 1).isIntN(TripWidth);
  };
  if (FitsBudget(SE->getConstantMaxBackedgeTakenCount(L)))
    return true;

  if (L->isLoopExiting(Pred)) {
    if (FitsBudget(SE->getExitCount(L, Pred)))
      return true;
    if (L->isInnermost()) {
      if (unsigned Trips = getBisectionTripBound(L, Pred)) {
        LoopCount = APInt(64, Trips);
        return (LoopCount - 1).isIntN(TripWidth);
      }
    }
    if (!CJAggressiveSafepoint)
      return false;
    BranchInst *BI = dyn_cast<BranchInst>(Pred->getTerminator());
    if (!BI) {
      return false;
    }
    MDNode *MD = BI->getMetadata(LLVMContext::MD_prof);
    if (MD) {
      BasicBlock *TrueBB = BI->getSuccessor(0);
      uint32_t TrueInt =
          mdconst::extract<ConstantInt>(MD->getOperand(1))->getZExtValue();
      uint32_t FalseInt =
          mdconst::extract<ConstantInt>(MD->getOperand(2))->getZExtValue();
      // 1000: When average of loop times don't reach 1000, we will reduce
      // safepoint on backedges.
      if (L->contains(TrueBB)) {
        if ((TrueInt / FalseInt) < 1000)
            return true;
      } else if ((FalseInt / TrueInt) < 1000) {
        return true;
      }
    }
  }

  return /* not finite */ false;
}

/// Returns true if this loop is known to terminate in a finite number of
/// iterations.  Note that this function may return false for a loop which
/// does actual terminate in a finite constant number of iterations due to
/// conservatism in the analysis.
static bool mustBeFiniteCountedLoop(Loop *L, ScalarEvolution *SE,
                                    BasicBlock *Pred, unsigned TripWidth) {
  // A conservative bound on the loop as a whole.
  const SCEV *MaxTrips = SE->getConstantMaxBackedgeTakenCount(L);
  if (!isa<SCEVCouldNotCompute>(MaxTrips) &&
      SE->getUnsignedRange(MaxTrips).getUnsignedMax().isIntN(
          TripWidth))
    return true;

  // If this is a conditional branch to the header with the alternate path
  // being outside the loop, we can ask questions about the execution frequency
  // of the exit block.
  if (L->isLoopExiting(Pred)) {
    // This returns an exact expression only.  TODO: We really only need an
    // upper bound here, but SE doesn't expose that.
    const SCEV *MaxExec = SE->getExitCount(L, Pred);
    if (!isa<SCEVCouldNotCompute>(MaxExec) &&
        SE->getUnsignedRange(MaxExec).getUnsignedMax().isIntN(
            TripWidth))
        return true;
  }

  return /* not finite */ false;
}

static void scanOneBB(Instruction *Start, Instruction *End,
                      std::vector<CallInst *> &Calls,
                      DenseSet<BasicBlock *> &Seen,
                      std::vector<BasicBlock *> &Worklist) {
  for (BasicBlock::iterator BBI(Start), BBE0 = Start->getParent()->end(),
                                        BBE1 = BasicBlock::iterator(End);
       BBI != BBE0 && BBI != BBE1; BBI++) {
    if (CallInst *CI = dyn_cast<CallInst>(&*BBI))
      Calls.push_back(CI);

    // FIXME: This code does not handle invokes
    assert(!isa<InvokeInst>(&*BBI) &&
           "support for invokes in poll code needed");

    // Only add the successor blocks if we reach the terminator instruction
    // without encountering end first
    if (BBI->isTerminator()) {
      BasicBlock *BB = BBI->getParent();
      for (BasicBlock *Succ : successors(BB)) {
        if (Seen.insert(Succ).second) {
          Worklist.push_back(Succ);
        }
      }
    }
  }
}

static void scanInlinedCode(Instruction *Start, Instruction *End,
                            std::vector<CallInst *> &Calls,
                            DenseSet<BasicBlock *> &Seen) {
  Calls.clear();
  std::vector<BasicBlock *> Worklist;
  Seen.insert(Start->getParent());
  scanOneBB(Start, End, Calls, Seen, Worklist);
  while (!Worklist.empty()) {
    BasicBlock *BB = Worklist.back();
    Worklist.pop_back();
    scanOneBB(&*BB->begin(), End, Calls, Seen, Worklist);
  }
}

// Prove (Limit - Init) == 0 (mod 2^StepLog2) at CtxI without relying on
// nsw/nuw. Handles aligned LoopVectorize bounds (Init = 0, Limit = N & -step),
// congruent low bits, and explicit Limit = Init +/- aligned_offset shapes.
static bool isDiffDivisibleByPow2(Value *Init, Value *Limit, unsigned StepLog2,
                                  const DataLayout &DL, Instruction *CtxI,
                                  DominatorTree *DT) {
  if (StepLog2 == 0 || Init == Limit)
    return true;

  KnownBits InitKB = computeKnownBits(Init, DL, nullptr, CtxI, DT);
  KnownBits LimitKB = computeKnownBits(Limit, DL, nullptr, CtxI, DT);
  APInt LowMask = APInt::getLowBitsSet(InitKB.getBitWidth(), StepLog2);
  if (((InitKB.Zero | InitKB.One) & LowMask) == LowMask &&
      ((LimitKB.Zero | LimitKB.One) & LowMask) == LowMask &&
      (InitKB.One & LowMask) == (LimitKB.One & LowMask))
    return true;

  using namespace PatternMatch;
  auto HasAlignedOffset = [&](Value *A, Value *B) -> bool {
    Value *Offset = nullptr;
    if (match(A, m_c_Add(m_Specific(B), m_Value(Offset))) ||
        match(A, m_Sub(m_Specific(B), m_Value(Offset)))) {
      KnownBits OffKB = computeKnownBits(Offset, DL, nullptr, CtxI, DT);
      return OffKB.countMinTrailingZeros() >= StepLog2;
    }
    return false;
  };
  return HasAlignedOffset(Limit, Init) || HasAlignedOffset(Init, Limit);
}

// Check whether a signed integer value X is provably strictly positive (> 0)
// upon entering AtBB, including loop-header PHIs whose incoming values are all
// guarded by a positive branch condition on their incoming edges.
// When RequireBranchGuardOnly is true (used when unwrapping FreezeInst), do
// not rely on SCEV nsw/nuw positivity which can hold for poison values; only
// accept constants or explicit dominating branch guards (branching on
// undef/poison is UB in LLVM IR).
static bool isProvablyPositiveAt(Value *X, BasicBlock *AtBB,
                                 ScalarEvolution *SE, DominatorTree *DT,
                                 bool RequireBranchGuardOnly = false) {
  if (auto *CI = dyn_cast<ConstantInt>(X))
    return CI->getValue().isStrictlyPositive();
  if (!RequireBranchGuardOnly && SE && SE->isKnownPositive(SE->getSCEV(X)))
    return true;
  if (!DT)
    return false;

  auto IsGuardedPositiveOnEdge = [&](Value *V, BasicBlock *Src,
                                     BasicBlock *Dst) -> bool {
    if (auto *CI = dyn_cast<ConstantInt>(V))
      return CI->getValue().isStrictlyPositive();
    if (!RequireBranchGuardOnly && SE && SE->isKnownPositive(SE->getSCEV(V)))
      return true;
    // Walk up dominating single-edge guards starting from Src -> Dst.
    BasicBlock *CurDst = Dst;
    BasicBlock *CurSrc = Src;
    for (unsigned Hops = 0; Hops < 6 && CurSrc; ++Hops) {
      if (auto *Br = dyn_cast<BranchInst>(CurSrc->getTerminator())) {
        if (Br->isConditional() && Br->getSuccessor(0) != Br->getSuccessor(1)) {
          bool TakenTrue = (Br->getSuccessor(0) == CurDst);
          if (TakenTrue || Br->getSuccessor(1) == CurDst) {
            if (auto *ICmp = dyn_cast<ICmpInst>(Br->getCondition())) {
              ICmpInst::Predicate P =
                  TakenTrue ? ICmp->getPredicate()
                            : ICmp->getInversePredicate();
              Value *Op0 = ICmp->getOperand(0);
              Value *Op1 = ICmp->getOperand(1);
              if (Op1 == V) {
                std::swap(Op0, Op1);
                P = ICmpInst::getSwappedPredicate(P);
              }
              if (Op0 == V) {
                if (auto *C = dyn_cast<ConstantInt>(Op1)) {
                  if ((P == ICmpInst::ICMP_SGT && !C->getValue().isNegative()) ||
                      (P == ICmpInst::ICMP_SGE &&
                       C->getValue().isStrictlyPositive()))
                    return true;
                }
              }
            }
          }
        }
      }
      BasicBlock *SinglePred = CurSrc->getSinglePredecessor();
      CurDst = CurSrc;
      CurSrc = SinglePred;
    }
    return false;
  };

  if (auto *PN = dyn_cast<PHINode>(X)) {
    if (PN->getNumIncomingValues() == 0 || PN->getNumIncomingValues() > 4)
      return false;
    BasicBlock *PhiBB = PN->getParent();
    bool SawNonSelf = false;
    for (unsigned I = 0, E = PN->getNumIncomingValues(); I < E; ++I) {
      Value *InV = PN->getIncomingValue(I);
      BasicBlock *InBB = PN->getIncomingBlock(I);
      if (InV == PN)
        continue;
      SawNonSelf = true;
      if (!IsGuardedPositiveOnEdge(InV, InBB, PhiBB))
        return false;
    }
    return SawNonSelf && DT->dominates(PhiBB, AtBB);
  }

  // Walk immediate dominators of AtBB to find a dominating positive edge guard.
  // Require the edge Src -> Dst to actually exist and dominate AtBB so
  // triangle/diamond merges (where IDom is the branch block but another path
  // bypasses the guard) are never falsely treated as guarded.
  DomTreeNode *Node = DT->getNode(AtBB);
  for (unsigned Hops = 0; Hops < 8 && Node && Node->getIDom(); ++Hops) {
    BasicBlock *Dst = Node->getBlock();
    BasicBlock *Src = Node->getIDom()->getBlock();
    if (llvm::is_contained(successors(Src), Dst) &&
        DT->dominates(BasicBlockEdge(Src, Dst), AtBB) &&
        IsGuardedPositiveOnEdge(X, Src, Dst))
      return true;
    Node = Node->getIDom();
  }
  return false;
}

// Prove a constant small upper bound (<= MaxBound) on the total number of
// iterations executed per entry to loop L (latch Pred), without assuming
// nsw/nuw on wrapping modular unit-step counters.
static std::optional<uint64_t>
getBoundedLoopMaxTrips(Loop *L, ScalarEvolution *SE, BasicBlock *Pred,
                       DominatorTree *DT, uint64_t MaxBound = 64) {
  auto CheckSCEVCount = [&](const SCEV *BE) -> std::optional<uint64_t> {
    if (isa<SCEVCouldNotCompute>(BE))
      return std::nullopt;
    APInt Count = SE->getUnsignedRange(BE).getUnsignedMax();
    if (Count.getActiveBits() <= 64 && Count.ult(MaxBound))
      return Count.getZExtValue() + 1;
    return std::nullopt;
  };
  if (SE) {
    if (auto Trips = CheckSCEVCount(SE->getConstantMaxBackedgeTakenCount(L)))
      return Trips;
    if (L->isLoopExiting(Pred))
      if (auto Trips = CheckSCEVCount(SE->getExitCount(L, Pred)))
        return Trips;
  }

  // Modular unit-step equality latch: IV starts at Init, increments by +1,
  // exits when (IV + 1) == (Init + Delta) where 1 <= Delta <= MaxBound.
  // Because arithmetic is mod 2^W, (Init + 1, ..., Init + Delta) hits
  // Init + Delta in exactly Delta iterations even if Init + Delta wraps.
  BasicBlock *Header = L->getHeader();
  BasicBlock *Pre = L->getLoopPredecessor();
  if (!Pre || L->getLoopLatch() != Pred || !L->isLoopExiting(Pred))
    return std::nullopt;
  auto *Br = dyn_cast<BranchInst>(Pred->getTerminator());
  if (!Br || !Br->isConditional())
    return std::nullopt;
  unsigned BackedgeIdx =
      Br->getSuccessor(0) == Header ? 0 : (Br->getSuccessor(1) == Header ? 1 : 2);
  if (BackedgeIdx == 2)
    return std::nullopt;
  auto *Cmp = dyn_cast<ICmpInst>(Br->getCondition());
  if (!Cmp || Cmp->getParent() != Pred)
    return std::nullopt;
  ICmpInst::Predicate ContinuePred =
      BackedgeIdx == 1 ? Cmp->getInversePredicate() : Cmp->getPredicate();
  if (ContinuePred != ICmpInst::ICMP_NE)
    return std::nullopt;

  using namespace PatternMatch;
  Value *Op0 = Cmp->getOperand(0);
  Value *Op1 = Cmp->getOperand(1);
  auto MatchUnitInc = [&](Value *Cand, Value *Limit) -> std::optional<uint64_t> {
    if (!L->isLoopInvariant(Limit))
      return std::nullopt;
    Value *IVVal = nullptr;
    if (!match(Cand, m_c_Add(m_Value(IVVal), m_One())))
      return std::nullopt;
    auto *IV = dyn_cast<PHINode>(IVVal);
    if (!IV || IV->getParent() != Header || IV->getNumIncomingValues() != 2 ||
        IV->getBasicBlockIndex(Pre) < 0 || IV->getBasicBlockIndex(Pred) < 0 ||
        IV->getIncomingValueForBlock(Pred) != Cand)
      return std::nullopt;
    Value *Init = IV->getIncomingValueForBlock(Pre);
    Value *Delta = nullptr;
    if (match(Init, m_Zero())) {
      Delta = Limit;
    } else if (!match(Limit, m_c_Add(m_Specific(Init), m_Value(Delta)))) {
      return std::nullopt;
    }
    if (!L->isLoopInvariant(Delta))
      return std::nullopt;
    // Unwrap FreezeInst only if the unfrozen operand is guaranteed not to be
    // undef/poison at Pre, OR if we prove strict positivity purely via
    // dominating branch guards (branching on undef/poison is UB in LLVM IR).
    Value *UnfrozenDelta = Delta;
    bool RequireBranchGuard = false;
    if (auto *FI = dyn_cast<FreezeInst>(UnfrozenDelta)) {
      UnfrozenDelta = FI->getOperand(0);
      if (!DT || !isGuaranteedNotToBeUndefOrPoison(
                     UnfrozenDelta, nullptr, Pre->getTerminator(), DT))
        RequireBranchGuard = true;
    }
    if (auto *C = dyn_cast<ConstantInt>(UnfrozenDelta)) {
      if (C->getValue().uge(1) && C->getValue().ule(MaxBound))
        return C->getZExtValue();
      return std::nullopt;
    }
    Value *X = nullptr;
    const APInt *Cap = nullptr;
    if (match(UnfrozenDelta, m_SMax(m_Value(), m_Value())))
      return std::nullopt;
    if (match(UnfrozenDelta, m_SMin(m_Value(X), m_APInt(Cap))) ||
        match(UnfrozenDelta, m_SMin(m_APInt(Cap), m_Value(X)))) {
      if (Cap->isStrictlyPositive() && Cap->ule(MaxBound) &&
          isProvablyPositiveAt(X, Header, SE, DT, RequireBranchGuard))
        return Cap->getZExtValue();
    }
    if (match(UnfrozenDelta, m_UMin(m_Value(X), m_APInt(Cap))) ||
        match(UnfrozenDelta, m_UMin(m_APInt(Cap), m_Value(X)))) {
      if (Cap->uge(1) && Cap->ule(MaxBound) &&
          ((!RequireBranchGuard && SE && SE->isKnownNonZero(SE->getSCEV(X))) ||
           isProvablyPositiveAt(X, Header, SE, DT, RequireBranchGuard)))
        return Cap->getZExtValue();
    }
    return std::nullopt;
  };

  if (auto Trips = MatchUnitInc(Op0, Op1))
    return Trips;
  return MatchUnitInc(Op1, Op0);
}

// Check that blocks owned directly by L (excluding subloops) contain no
// non-gc-leaf calls, inline asm, or EH pads.
static bool isCallFreeOwnedBlocks(Loop *L, const LoopInfo *LI,
                                  const TargetLibraryInfo &TLI) {
  for (BasicBlock *BB : L->blocks()) {
    if (LI && LI->getLoopFor(BB) != L)
      continue;
    if (BB->isEHPad())
      return false;
    Instruction *Term = BB->getTerminator();
    if (!isa<BranchInst>(Term) && !isa<SwitchInst>(Term))
      return false;
    for (Instruction &I : *BB) {
      if (isa<DbgInfoIntrinsic>(I))
        continue;
      if (auto *Call = dyn_cast<CallBase>(&I)) {
        if (auto *CI = dyn_cast<CallInst>(Call))
          if (CI->isInlineAsm())
            return false;
        if (!callsGCLeafFunction(Call, TLI))
          return false;
      }
    }
  }
  return true;
}

// Generalized counted-loop strip-mining (aligned with HotSpot/ZGC
// LoopStripMiningIter): split an innermost call-free counted loop into an
// unpolled inner chunk of at most 2^CJStripMineChunkBits iterations and an
// outer backedge-only safepoint poll. Short dynamic loops (<= 2^ChunkBits)
// execute zero safepoint polls, and CJBarrierLowering automatically hoists
// ThreadGCData* / LoadBadMask into strip.chunk.
static std::optional<CountedLoopStripInfo>
getStripMineableCountedLoop(Loop *L, const TargetLibraryInfo &TLI,
                            ScalarEvolution *SE, DominatorTree *DT) {
  BasicBlock *Pre = L->getLoopPredecessor();
  BasicBlock *Header = L->getHeader();
  BasicBlock *Latch = L->getLoopLatch();
  if (!Pre || !Header || !Latch || !L->isInnermost())
    return std::nullopt;

  Function *F = Header->getParent();
  if (F->hasOptSize() || F->hasMinSize())
    return std::nullopt;

  auto *PreBr = dyn_cast<BranchInst>(Pre->getTerminator());
  if (!PreBr)
    return std::nullopt;
  if (PreBr->isConditional()) {
    // Allow conditional entry guards (e.g. SimplifyCFG-folded preheaders) as
    // long as exactly one outgoing edge targets Header.
    if ((PreBr->getSuccessor(0) == Header) ==
        (PreBr->getSuccessor(1) == Header))
      return std::nullopt;
  } else if (PreBr->getSuccessor(0) != Header) {
    return std::nullopt;
  }

  if (Header->hasNPredecessorsOrMore(3))
    return std::nullopt;
  unsigned NumHeaderPhis = 0;
  unsigned NumFPHeaderPhis = 0;
  for (PHINode &PN : Header->phis()) {
    if (PN.getNumIncomingValues() != 2 || PN.getBasicBlockIndex(Pre) < 0 ||
        PN.getBasicBlockIndex(Latch) < 0)
      return std::nullopt;
    ++NumHeaderPhis;
    if (PN.getType()->isFPOrFPVectorTy())
      ++NumFPHeaderPhis;
  }

  using namespace PatternMatch;
  auto MatchNextIV = [&](Value *Cand, PHINode *&OutIV, bool &OutAscending,
                         unsigned &OutStepLog2) -> Instruction * {
    auto *NextInst = dyn_cast<Instruction>(Cand);
    if (!NextInst || !L->contains(NextInst->getParent()))
      return nullptr;
    Value *IVVal = nullptr;
    const APInt *StepVal = nullptr;
    bool Asc = true;
    unsigned StepLog2 = 0;
    auto MatchPow2Mag = [](const APInt &V, unsigned &Log2) -> bool {
      if (!V.isPowerOf2() || !V.ule(64))
        return false;
      Log2 = V.exactLogBase2();
      return true;
    };
    if (match(NextInst, m_c_Add(m_Value(IVVal), m_APInt(StepVal)))) {
      if (MatchPow2Mag(*StepVal, StepLog2))
        Asc = true;
      else if (MatchPow2Mag(-(*StepVal), StepLog2))
        Asc = false;
      else
        return nullptr;
    } else if (match(NextInst, m_Sub(m_Value(IVVal), m_APInt(StepVal)))) {
      if (MatchPow2Mag(*StepVal, StepLog2))
        Asc = false;
      else if (MatchPow2Mag(-(*StepVal), StepLog2))
        Asc = true;
      else
        return nullptr;
    } else {
      return nullptr;
    }
    auto *IV = dyn_cast<PHINode>(IVVal);
    if (!IV || IV->getParent() != Header ||
        (!IV->getType()->isIntegerTy(32) && !IV->getType()->isIntegerTy(64)))
      return nullptr;
    if (IV->getIncomingValueForBlock(Latch) != NextInst)
      return nullptr;
    OutIV = IV;
    OutAscending = Asc;
    OutStepLog2 = StepLog2;
    return NextInst;
  };

  auto IsValidContinuePred = [](ICmpInst::Predicate ContinuePred,
                                bool IsAscending, unsigned StepLog2) -> bool {
    if (ContinuePred == ICmpInst::ICMP_NE)
      return true;
    if (StepLog2 == 0) {
      if (IsAscending)
        return ContinuePred == ICmpInst::ICMP_SLT ||
               ContinuePred == ICmpInst::ICMP_SLE ||
               ContinuePred == ICmpInst::ICMP_ULT ||
               ContinuePred == ICmpInst::ICMP_ULE;
      return ContinuePred == ICmpInst::ICMP_SGT ||
             ContinuePred == ICmpInst::ICMP_SGE ||
             ContinuePred == ICmpInst::ICMP_UGT ||
             ContinuePred == ICmpInst::ICMP_UGE;
    }
    if (IsAscending)
      return ContinuePred == ICmpInst::ICMP_SLT ||
             ContinuePred == ICmpInst::ICMP_ULT;
    return ContinuePred == ICmpInst::ICMP_SGT ||
           ContinuePred == ICmpInst::ICMP_UGT;
  };

  PHINode *IV = nullptr;
  bool IsAscending = true;
  unsigned StepLog2 = 0;
  Instruction *Next = nullptr;
  ICmpInst *Cmp = nullptr;
  unsigned LimitOpIdx = 1;
  ICmpInst::Predicate ContinuePred = ICmpInst::BAD_ICMP_PREDICATE;
  bool IsHeaderCounted = false;
  unsigned HeaderBodyIdx = 0;

  // Pattern 1: Latch-counted loop (rotated form: latch tests Next vs Limit).
  auto *LatchBr = dyn_cast<BranchInst>(Latch->getTerminator());
  if (LatchBr && LatchBr->isConditional() && L->isLoopExiting(Latch)) {
    unsigned BackedgeIdx = 2;
    BasicBlock *Exit = nullptr;
    if (LatchBr->getSuccessor(0) == Header) {
      BackedgeIdx = 0;
      Exit = LatchBr->getSuccessor(1);
    } else if (LatchBr->getSuccessor(1) == Header) {
      BackedgeIdx = 1;
      Exit = LatchBr->getSuccessor(0);
    }
    if (BackedgeIdx != 2 && !L->contains(Exit)) {
      if (auto *LatchCmp = dyn_cast<ICmpInst>(LatchBr->getCondition())) {
        if (LatchCmp->hasOneUse() && LatchCmp->getParent() == Latch) {
          ICmpInst::Predicate Pred = LatchCmp->getPredicate();
          if (L->isLoopInvariant(LatchCmp->getOperand(1))) {
            Next =
                MatchNextIV(LatchCmp->getOperand(0), IV, IsAscending, StepLog2);
            LimitOpIdx = 1;
          }
          if (!Next && L->isLoopInvariant(LatchCmp->getOperand(0))) {
            Next =
                MatchNextIV(LatchCmp->getOperand(1), IV, IsAscending, StepLog2);
            LimitOpIdx = 0;
            Pred = ICmpInst::getSwappedPredicate(Pred);
          }
          if (Next) {
            ICmpInst::Predicate CandPred =
                BackedgeIdx == 1 ? ICmpInst::getInversePredicate(Pred) : Pred;
            if (IsValidContinuePred(CandPred, IsAscending, StepLog2)) {
              Cmp = LatchCmp;
              ContinuePred = CandPred;
              IsHeaderCounted = false;
            } else {
              Next = nullptr;
              IV = nullptr;
            }
          }
        }
      }
    }
  }

  // Pattern 2: Header-counted early-exit loop (e.g. while (i < n && a[i] < p)):
  // Header contains only PHIs + Cmp(IV, Limit) + Br(Body, HeaderExit), while
  // Latch updates IV by +/- 1 and branches back to Header (unconditionally or
  // on a data-dependent early exit).
  if (!Next && Header != Latch && LatchBr) {
    auto *HeaderBr = dyn_cast<BranchInst>(Header->getTerminator());
    if (HeaderBr && HeaderBr->isConditional()) {
      BasicBlock *S0 = HeaderBr->getSuccessor(0);
      BasicBlock *S1 = HeaderBr->getSuccessor(1);
      unsigned BodyIdx = 2;
      if (L->contains(S0) && !L->contains(S1))
        BodyIdx = 0;
      else if (L->contains(S1) && !L->contains(S0))
        BodyIdx = 1;
      auto *HeaderCmp = dyn_cast<ICmpInst>(HeaderBr->getCondition());
      bool HeaderPure = (BodyIdx != 2) && HeaderCmp && HeaderCmp->hasOneUse() &&
                        HeaderCmp->getParent() == Header;
      if (HeaderPure) {
        for (Instruction &I : *Header) {
          if (!isa<PHINode>(I) && !isa<DbgInfoIntrinsic>(I) &&
              &I != HeaderCmp && &I != HeaderBr) {
            HeaderPure = false;
            break;
          }
        }
      }
      if (HeaderPure) {
        auto MatchHeaderIV = [&](Value *CandIV, Value *CandLimit,
                                 ICmpInst::Predicate Pred) -> bool {
          if (!L->isLoopInvariant(CandLimit))
            return false;
          auto *CandPN = dyn_cast<PHINode>(CandIV);
          if (!CandPN || CandPN->getParent() != Header ||
              (!CandPN->getType()->isIntegerTy(32) &&
               !CandPN->getType()->isIntegerTy(64)))
            return false;
          PHINode *MatchedIV = nullptr;
          bool Asc = true;
          unsigned SL2 = 0;
          Instruction *StepInst = MatchNextIV(
              CandPN->getIncomingValueForBlock(Latch), MatchedIV, Asc, SL2);
          if (!StepInst || MatchedIV != CandPN || SL2 != 0)
            return false;
          ICmpInst::Predicate CandPred =
              BodyIdx == 1 ? ICmpInst::getInversePredicate(Pred) : Pred;
          if (!IsValidContinuePred(CandPred, Asc, 0))
            return false;
          IV = CandPN;
          Next = StepInst;
          IsAscending = Asc;
          StepLog2 = 0;
          Cmp = HeaderCmp;
          ContinuePred = CandPred;
          IsHeaderCounted = true;
          HeaderBodyIdx = BodyIdx;
          return true;
        };
        if (MatchHeaderIV(HeaderCmp->getOperand(0), HeaderCmp->getOperand(1),
                          HeaderCmp->getPredicate())) {
          LimitOpIdx = 1;
        } else if (MatchHeaderIV(HeaderCmp->getOperand(1),
                                 HeaderCmp->getOperand(0),
                                 ICmpInst::getSwappedPredicate(
                                     HeaderCmp->getPredicate()))) {
          LimitOpIdx = 0;
        }
      }
    }
  }

  if (!Next || !Cmp)
    return std::nullopt;

  // Nested dynamic-bound inner loops (such as short triangular FP loops like
  // nbody advance()) pay strip.chunk + strip.poll entry overhead on every outer
  // iteration. Gate nested loops by workload shape:
  // - Power-of-2 stepped (vectorized) inner loops: <= 2 blocks, <= 96 insts,
  //   <= 8 PHIs (guarded by LoopVectorize's min.iters.check).
  // - Non-FP integer / managed reference-scan / sort inner loops (zero FP ops):
  //   <= 8 blocks, <= 48 insts, <= 8 PHIs — covers pdqSortLoopAsc, HashMap,
  //   Scanner, and multi-block ref scans where strip-mining also hoists
  //   LoadBadMask and removes per-iteration GC pointer relocations.
  // - FP scalar inner loops: <= 4 blocks, <= 32 insts, <= 3 PHIs (or <= 2 PHIs
  //   when carrying FP PHIs), covering fasta generateDna while keeping heavy
  //   FP inner loops like nbody advance() (~42 insts) out of strip-mining.
  const bool IsNested = L->getParentLoop() != nullptr;
  const unsigned HardMaxBlocks = !IsNested ? 24 : (StepLog2 > 0 ? 2 : 8);
  const unsigned HardMaxInsts = !IsNested ? 192 : (StepLog2 > 0 ? 96 : 48);
  const unsigned HardMaxNestedPhis = 8;
  if (IsNested && NumHeaderPhis > HardMaxNestedPhis)
    return std::nullopt;
  if (L->getNumBlocks() > HardMaxBlocks)
    return std::nullopt;

  unsigned NumInsts = 0;
  bool HasFPOp = false;
  for (BasicBlock *BB : L->blocks()) {
    if (BB->isEHPad())
      return std::nullopt;
    Instruction *Term = BB->getTerminator();
    if (!isa<BranchInst>(Term) && !isa<SwitchInst>(Term))
      return std::nullopt;
    for (Instruction &I : *BB) {
      if (isa<DbgInfoIntrinsic>(I))
        continue;
      if (++NumInsts > HardMaxInsts)
        return std::nullopt;
      if (I.getType()->isFPOrFPVectorTy() ||
          llvm::any_of(I.operands(), [](const Use &U) {
            return U->getType()->isFPOrFPVectorTy();
          }))
        HasFPOp = true;
      if (auto *Call = dyn_cast<CallBase>(&I)) {
        if (auto *CI = dyn_cast<CallInst>(Call))
          if (CI->isInlineAsm())
            return std::nullopt;
        if (!callsGCLeafFunction(Call, TLI))
          return std::nullopt;
      }
    }
  }
  if (IsNested && StepLog2 == 0 && HasFPOp &&
      (L->getNumBlocks() > 4 || NumInsts > 32 ||
       NumHeaderPhis > (NumFPHeaderPhis > 0 ? 2u : 3u)))
    return std::nullopt;

  Value *Init = IV->getIncomingValueForBlock(Pre);
  Value *Limit = Cmp->getOperand(LimitOpIdx);
  const DataLayout &DL = F->getParent()->getDataLayout();
  if (StepLog2 > 0 &&
      !isDiffDivisibleByPow2(Init, Limit, StepLog2, DL, Pre->getTerminator(),
                             DT))
    return std::nullopt;

  bool BothNotUndefOrPoison =
      DT &&
      isGuaranteedNotToBeUndefOrPoison(Init, nullptr, Pre->getTerminator(),
                                       DT) &&
      isGuaranteedNotToBeUndefOrPoison(Limit, nullptr, Pre->getTerminator(),
                                       DT);

  CountedLoopStripInfo Info;
  Info.Pre = Pre;
  Info.Header = Header;
  Info.Latch = Latch;
  Info.IV = IV;
  Info.Next = Next;
  Info.Cmp = Cmp;
  Info.LimitOpIdx = LimitOpIdx;
  Info.StepLog2 = StepLog2;
  Info.IsAscending = IsAscending;
  Info.IsHeaderCounted = IsHeaderCounted;
  Info.HeaderBodyIdx = HeaderBodyIdx;
  Info.ContinuePred = ContinuePred;
  Info.AlignmentGuaranteed = (StepLog2 == 0) || BothNotUndefOrPoison;
  if (SE && BothNotUndefOrPoison &&
      (ContinuePred == ICmpInst::ICMP_SLT ||
       ContinuePred == ICmpInst::ICMP_ULT ||
       ContinuePred == ICmpInst::ICMP_SGT ||
       ContinuePred == ICmpInst::ICMP_UGT)) {
    // Require Init and Limit to be guaranteed non-undef/non-poison at Pre so
    // freezing them in stripMineCountedLoop preserves the dominating entry
    // guard ContinuePred(Init, Limit).
    Info.EntryGuarded = SE->isLoopEntryGuardedByCond(
        L, ContinuePred, SE->getSCEV(Init), SE->getSCEV(Limit));
  }
  return Info;
}

static Instruction *stripMineCountedLoop(const CountedLoopStripInfo &Info) {
  BasicBlock *Header = Info.Header;
  BasicBlock *Latch = Info.Latch;
  // Re-discover the unique outside predecessor of Header at rewrite time in
  // case a preceding strip-mined loop split its own latch block that exited
  // directly into Header.
  BasicBlock *Pre = nullptr;
  for (BasicBlock *P : predecessors(Header)) {
    if (P != Latch) {
      assert(!Pre && "strip-mined header must have one outside predecessor");
      Pre = P;
    }
  }
  assert(Pre && "strip-mined header missing outside predecessor");

  Instruction *CountTerm =
      Info.IsHeaderCounted ? Header->getTerminator() : Latch->getTerminator();
  DebugLoc DL = CountTerm->getDebugLoc();

  // If Pre ends in a conditional branch (e.g. SimplifyCFG-folded entry guard),
  // split the Pre -> Header edge into a dedicated preheader so Freeze runs once
  // on loop entry and strip.chunk has a clean Pre predecessor.
  auto *PreBr = cast<BranchInst>(Pre->getTerminator());
  if (PreBr->isConditional()) {
    BasicBlock *DedicatedPre = BasicBlock::Create(
        Header->getContext(), "strip.pre", Header->getParent(), Header);
    BranchInst::Create(Header, DedicatedPre)->setDebugLoc(DL);
    for (unsigned I = 0; I < PreBr->getNumSuccessors(); ++I) {
      if (PreBr->getSuccessor(I) == Header)
        PreBr->setSuccessor(I, DedicatedPre);
    }
    Header->replacePhiUsesWith(Pre, DedicatedPre);
    Pre = DedicatedPre;
  }

  struct SavedPhi {
    PHINode *PN;
    Value *PreVal;
    Value *LatchVal;
  };
  SmallVector<SavedPhi, 8> SavedPhis;
  for (PHINode &PN : Header->phis()) {
    SavedPhis.push_back({&PN, PN.getIncomingValueForBlock(Pre),
                         PN.getIncomingValueForBlock(Latch)});
  }

  IRBuilder<> B(Pre->getTerminator());
  B.SetCurrentDebugLocation(DL);
  for (SavedPhi &SP : SavedPhis) {
    if (SP.PN == Info.IV && !isa<ConstantInt>(SP.PreVal))
      SP.PreVal = B.CreateFreeze(SP.PreVal, "strip.init");
  }
  Value *Limit = Info.Cmp->getOperand(Info.LimitOpIdx);
  Value *FrozenLimit = B.CreateFreeze(Limit, "strip.limit");
  Info.Cmp->setOperand(Info.LimitOpIdx, FrozenLimit);

  BasicBlock *Chunk = Pre->splitBasicBlock(Pre->getTerminator(), "strip.chunk");
  MDBuilder MDB(Header->getContext());
  Type *IVTy = Info.IV->getType();
  unsigned IVBits = IVTy->getIntegerBitWidth();
  unsigned EffChunkBits =
      std::min<unsigned>(CJStripMineChunkBits, IVBits - Info.StepLog2 - 1);
  uint64_t ChunkSize = 1ULL << EffChunkBits;
  Constant *Zero = ConstantInt::get(IVTy, 0);

  if (Info.IsHeaderCounted) {
    assert(Info.StepLog2 == 0 && "header-counted strip-mining requires |step|=1");
    auto *HeaderBr = cast<BranchInst>(Header->getTerminator());
    unsigned BodyIdx = Info.HeaderBodyIdx;
    BasicBlock *Body = HeaderBr->getSuccessor(BodyIdx);
    BasicBlock *HeaderExit = HeaderBr->getSuccessor(1 - BodyIdx);

    BasicBlock *Poll = BasicBlock::Create(
        Header->getContext(), "strip.poll", Header->getParent(),
        Latch->getNextNode());
    BasicBlock *PollBackedge = BasicBlock::Create(
        Header->getContext(), "strip.poll.backedge", Header->getParent(),
        Poll->getNextNode());
    BranchInst *BackedgeBr = BranchInst::Create(Chunk, PollBackedge);
    BackedgeBr->setDebugLoc(DL);

    // Move original header Cmp and Br into strip.poll: if ContinuePred still
    // holds at Stop, branch to strip.poll.backedge (safepoint poll -> chunk);
    // otherwise exit to HeaderExit.
    Info.Cmp->moveBefore(*Poll, Poll->end());
    HeaderBr->moveBefore(*Poll, Poll->end());
    HeaderBr->replaceSuccessorWith(Body, PollBackedge);
    HeaderBr->setMetadata(
        LLVMContext::MD_prof,
        MDB.createBranchWeights(BodyIdx == 0 ? 1 : 1000,
                                BodyIdx == 0 ? 1000 : 1));
    HeaderExit->replacePhiUsesWith(Header, Poll);

    B.SetInsertPoint(Chunk->getTerminator());
    B.SetCurrentDebugLocation(DL);
    PHINode *Start = nullptr;
    for (SavedPhi &SP : SavedPhis) {
      Twine Name = SP.PN == Info.IV ? Twine("strip.start")
                                    : Twine(SP.PN->getName(), ".strip");
      // Ahead of any debug records on the terminator.
      PHINode *OuterPN = PHINode::Create(SP.PN->getType(), 2, Name,
                                         Chunk->getFirstNonPHIIt());
      OuterPN->setDebugLoc(DL);
      OuterPN->addIncoming(SP.PreVal, Pre);
      OuterPN->addIncoming(SP.PN, PollBackedge);
      if (SP.PN == Info.IV)
        Start = OuterPN;
      SP.PN->setIncomingValueForBlock(Chunk, OuterPN);
    }
    assert(Start && "IV must be among Header PHIs");

    // Overflow-safe modular chunk bound Stop for header-checked loops:
    // If ContinuePred(Start, Limit) is false, Step = 0 so Stop = Start and
    // Header immediately exits to strip.poll -> HeaderExit with 0 body iters.
    // Otherwise 1 <= Step <= ChunkSize so IV hits Stop in exactly Step iters.
    Value *RawDist = Info.IsAscending
                         ? B.CreateSub(FrozenLimit, Start, "strip.dist")
                         : B.CreateSub(Start, FrozenLimit, "strip.dist");
    Value *Step = nullptr;
    if (Info.ContinuePred == ICmpInst::ICMP_NE || Info.EntryGuarded) {
      Step = B.CreateBinaryIntrinsic(Intrinsic::umin, RawDist,
                                     ConstantInt::get(IVTy, ChunkSize), nullptr,
                                     "strip.step");
    } else if (Info.ContinuePred == ICmpInst::ICMP_SLT ||
               Info.ContinuePred == ICmpInst::ICMP_ULT ||
               Info.ContinuePred == ICmpInst::ICMP_SGT ||
               Info.ContinuePred == ICmpInst::ICMP_UGT) {
      Value *InRange = B.CreateICmp(Info.ContinuePred, Start, FrozenLimit);
      Value *Clamped = B.CreateBinaryIntrinsic(
          Intrinsic::umin, RawDist, ConstantInt::get(IVTy, ChunkSize));
      Step = B.CreateSelect(InRange, Clamped, Zero, "strip.step");
    } else {
      Constant *One = ConstantInt::get(IVTy, 1);
      Value *InRange = B.CreateICmp(Info.ContinuePred, Start, FrozenLimit);
      Value *Clamped = B.CreateBinaryIntrinsic(
          Intrinsic::umin, RawDist, ConstantInt::get(IVTy, ChunkSize - 1));
      Value *StepIn = B.CreateAdd(Clamped, One);
      Step = B.CreateSelect(InRange, StepIn, Zero, "strip.step");
    }
    Value *Stop = Info.IsAscending ? B.CreateAdd(Start, Step, "strip.stop")
                                   : B.CreateSub(Start, Step, "strip.stop");

    B.SetInsertPoint(Header);
    B.SetCurrentDebugLocation(DL);
    Value *ChunkDone = B.CreateICmpEQ(Info.IV, Stop, "strip.done");
    B.CreateCondBr(ChunkDone, Poll, Body, MDB.createBranchWeights(1, 15));
    return BackedgeBr;
  }

  auto *Br = cast<BranchInst>(Latch->getTerminator());
  BasicBlock *Poll = Latch->splitBasicBlock(Br, "strip.poll");
  Info.Cmp->moveBefore(Br);

  BasicBlock *PollBackedge = BasicBlock::Create(
      Header->getContext(), "strip.poll.backedge", Header->getParent(),
      Poll->getNextNode());
  BranchInst *BackedgeBr = BranchInst::Create(Chunk, PollBackedge);
  BackedgeBr->setDebugLoc(DL);
  unsigned PollBackedgeIdx = Br->getSuccessor(0) == Header ? 0 : 1;
  Br->replaceSuccessorWith(Header, PollBackedge);
  // Mark strip.poll -> strip.poll.backedge cold so register allocation and
  // block placement keep spills/reloads inside strip.poll.backedge rather than
  // hoisting them into strip.chunk on the fast path of short loops.
  Br->setMetadata(LLVMContext::MD_prof,
                  MDB.createBranchWeights(PollBackedgeIdx == 0 ? 1 : 1000,
                                          PollBackedgeIdx == 0 ? 1000 : 1));

  B.SetInsertPoint(Chunk->getTerminator());
  B.SetCurrentDebugLocation(DL);
  PHINode *Start = nullptr;
  for (SavedPhi &SP : SavedPhis) {
    Twine Name = SP.PN == Info.IV ? Twine("strip.start")
                                  : Twine(SP.PN->getName(), ".strip");
    // Ahead of any debug records on the terminator.
    PHINode *OuterPN = PHINode::Create(SP.PN->getType(), 2, Name,
                                       Chunk->getFirstNonPHIIt());
    OuterPN->setDebugLoc(DL);
    OuterPN->addIncoming(SP.PreVal, Pre);
    OuterPN->addIncoming(SP.LatchVal, PollBackedge);
    if (SP.PN == Info.IV)
      Start = OuterPN;

    // splitBasicBlock updated Header PHI incoming blocks from (Pre, Latch) to
    // (Chunk, Poll). Rewire them to (Chunk -> OuterPN, Latch -> LatchVal).
    SP.PN->setIncomingValueForBlock(Chunk, OuterPN);
    SP.PN->setIncomingBlock(SP.PN->getBasicBlockIndex(Poll), Latch);
  }
  assert(Start && "IV must be among Header PHIs");

  // Overflow-safe modular chunk bound Stop (zero nsw/nuw assumptions):
  // Let S = 2^StepLog2 and FirstNext = Start +/- S (mod 2^W) be Next on
  // iteration 1 of the chunk. Compute Step = (m - 1) * S with
  // 1 <= m <= min(EffChunkSize, k*) where k* is the exact exit iteration of
  // the original loop (or infinity for non-terminating bounds such as SLE with
  // INT_MAX / ULE with UINT_MAX).
  uint64_t StepStride = 1ULL << Info.StepLog2;
  uint64_t MaxStep = (ChunkSize - 1) * StepStride;
  Constant *StrideConst = ConstantInt::get(IVTy, StepStride);

  Value *FirstNext = Info.IsAscending
                         ? B.CreateAdd(Start, StrideConst, "strip.first")
                         : B.CreateSub(Start, StrideConst, "strip.first");
  Value *RawDist = Info.IsAscending
                       ? B.CreateSub(FrozenLimit, FirstNext, "strip.dist")
                       : B.CreateSub(FirstNext, FrozenLimit, "strip.dist");
  if (Info.StepLog2 > 0 && !Info.AlignmentGuaranteed) {
    // Preserve Step % S == 0 unconditionally even if Freeze materialized an
    // unaligned value from undef/poison, guaranteeing bounded inner TTSP.
    Constant *AlignMask = ConstantInt::get(IVTy, ~(StepStride - 1));
    RawDist = B.CreateAnd(RawDist, AlignMask, "strip.dist.aligned");
  }
  Value *Step = nullptr;
  if (Info.ContinuePred == ICmpInst::ICMP_NE || Info.EntryGuarded) {
    // For ICMP_NE, or for strict inequalities where entry is guarded by
    // ContinuePred(Init, Limit) (and strip.poll guarantees ContinuePred(Next,
    // Limit) on every chunk backedge), Start satisfies ContinuePred(Start,
    // Limit) so FirstNext never passes Limit and RawDist is exact without a
    // runtime InRange select.
    Step = B.CreateBinaryIntrinsic(Intrinsic::umin, RawDist,
                                   ConstantInt::get(IVTy, MaxStep), nullptr,
                                   "strip.step");
  } else if (Info.ContinuePred == ICmpInst::ICMP_SLT ||
             Info.ContinuePred == ICmpInst::ICMP_ULT ||
             Info.ContinuePred == ICmpInst::ICMP_SGT ||
             Info.ContinuePred == ICmpInst::ICMP_UGT) {
    Value *InRange = B.CreateICmp(Info.ContinuePred, FirstNext, FrozenLimit);
    Value *Clamped = B.CreateBinaryIntrinsic(
        Intrinsic::umin, RawDist, ConstantInt::get(IVTy, MaxStep));
    Step = B.CreateSelect(InRange, Clamped, Zero, "strip.step");
  } else {
    // Non-strict inequalities (SLE, ULE, SGE, UGE; StepLog2 == 0 only): clamp
    // RawDist to ChunkSize - 2 and add 1 so even Limit == INT_MAX / UINT_MAX /
    // INT_MIN / 0 never wraps and still polls every ChunkSize iterations.
    assert(Info.StepLog2 == 0 && "non-strict predicates require |step| == 1");
    Constant *One = ConstantInt::get(IVTy, 1);
    Value *InRange = B.CreateICmp(Info.ContinuePred, FirstNext, FrozenLimit);
    Value *Clamped = B.CreateBinaryIntrinsic(
        Intrinsic::umin, RawDist, ConstantInt::get(IVTy, ChunkSize - 2));
    Value *StepIn = B.CreateAdd(Clamped, One);
    Step = B.CreateSelect(InRange, StepIn, Zero, "strip.step");
  }
  Value *Stop = Info.IsAscending ? B.CreateAdd(FirstNext, Step, "strip.stop")
                                 : B.CreateSub(FirstNext, Step, "strip.stop");

  Instruction *Jump = Latch->getTerminator();
  B.SetInsertPoint(Jump);
  B.SetCurrentDebugLocation(DL);
  // Keep inner-latch backedge weight modest (matching typical loop heuristic)
  // so cold slow paths inside the inner loop (e.g. ZGC barrier slow paths)
  // do not appear hot enough for GreedyRA to hoist their spills into the
  // preheader.
  Value *ChunkDone = B.CreateICmpEQ(Info.Next, Stop, "strip.done");
  B.CreateCondBr(ChunkDone, Poll, Header, MDB.createBranchWeights(1, 15));
  Jump->eraseFromParent();

  return BackedgeBr;
}

bool PlaceBackedgeSafepointsImpl::runOnLoop(Loop *L) {
  // Loop through all loop latches (branches controlling backedges).  We need
  // to place a safepoint on every backedge (potentially).
  // Note: In common usage, there will be only one edge due to LoopSimplify
  // having run sometime earlier in the pipeline, but this code must be correct
  // w.r.t. loops with multiple backedges.
  BasicBlock *Header = L->getHeader();
  SmallVector<BasicBlock*, 16> LoopLatches;
  L->getLoopLatches(LoopLatches);
  for (BasicBlock *Pred : LoopLatches) {
    assert(L->contains(Pred));

    // Make a policy decision about whether this loop needs a safepoint or
    // not.  Note that this is about unburdening the optimizer in loops, not
    // avoiding the runtime cost of the actual safepoint.
    if (!AllBackedges) {
      APInt LoopCount(64, 1);
      // Subloops are visited first. An unsplit latch poll also runs on
      // exit, so a dominating poll inside this loop covers every path
      // from the header to this backedge, including the first iteration.
      if (!SplitBackedge && !L->isInnermost() &&
          llvm::any_of(PollLocations, [&](Instruction *Poll) {
            BasicBlock *BB = Poll->getParent();
            return L->contains(BB) && DT->dominates(BB, Pred);
          }))
        continue;
      if (mustBeCJFiniteCountedLoop(L, SE, Pred, LoopCount, TripWidth)) {
        LLVM_DEBUG(dbgs() << "skipping safepoint placement in finite loop\n");
        BoundedUnpolledTrips[L] =
            std::max(BoundedUnpolledTrips[L], LoopCount.getZExtValue());
        FiniteExecution++;
        continue;
      }
      if (CallSafepointsEnabled &&
          containsUnconditionalCallSafepoint(L, Header, Pred, *DT, *TLI)) {
        // Note: This is only semantically legal since we won't do any further
        // IPO or inlining before the actual call insertion..  If we hadn't, we
        // might latter loose this call safepoint.
        LLVM_DEBUG(
            dbgs()
            << "skipping safepoint placement due to unconditional call\n");
        CallInLoop++;
        continue;
      }
    }

    // Bounded-inner-loop safepoint elision: if L has an enclosing parent loop,
    // is call-free in its own blocks, has a provably constant small maximum
    // trip count (<= 64), and every subloop (if any) is finite-bounded or
    // strip-mined such that MaxTrips * MaxSubUnpolled <= 2^TripWidth, elide
    // L's backedge poll entirely (and avoid strip.chunk overhead). Because L
    // is not added to PollLocations, the enclosing parent loop retains its own
    // safepoint poll (or call safepoint), guaranteeing bounded TTSP.
    if (!SplitBackedge && !AllBackedges && !InvokeGC &&
        L->getParentLoop() != nullptr && isCangjieFunc(Header->getParent()) &&
        isCallFreeOwnedBlocks(L, LI, *TLI)) {
      if (std::optional<uint64_t> MaxTrips =
              getBoundedLoopMaxTrips(L, SE, Pred, DT, /*MaxBound=*/64)) {
        // Sum unpolled budgets across all sibling subloops (a single iteration
        // of L may execute multiple sequential sibling subloops).
        APInt SubUnpolledSum(64, 0);
        bool SubLoopsBounded = true;
        bool Ov = false;
        for (Loop *SubL : L->getSubLoops()) {
          auto It = BoundedUnpolledTrips.find(SubL);
          if (It == BoundedUnpolledTrips.end()) {
            SubLoopsBounded = false;
            break;
          }
          SubUnpolledSum = SubUnpolledSum.uadd_ov(APInt(64, It->second), Ov);
          if (Ov) {
            SubLoopsBounded = false;
            break;
          }
        }
        if (SubLoopsBounded && *MaxTrips > 0) {
          APInt PerIterUnpolled =
              L->getSubLoops().empty() ? APInt(64, 1) : SubUnpolledSum;
          APInt Total = APInt(64, *MaxTrips).umul_ov(PerIterUnpolled, Ov);
          if (!Ov && Total.uge(1) && (Total - 1).isIntN(TripWidth)) {
            BoundedUnpolledTrips[L] =
                std::max(BoundedUnpolledTrips[L], Total.getZExtValue());
            LLVM_DEBUG(dbgs() << "eliding safepoint in bounded nested loop\n");
            FiniteExecution++;
            continue;
          }
        }
      }
    }

    if (!SplitBackedge && !AllBackedges && !InvokeGC &&
        CJStripMineChunkBits > 0 && CJStripMineChunkBits <= 30 &&
        TripWidth >= CJStripMineChunkBits &&
        isCangjieFunc(Header->getParent())) {
      if (std::optional<CountedLoopStripInfo> Info =
              getStripMineableCountedLoop(L, *TLI, SE, DT)) {
        // Keep strip-mined loops out of PollLocations during loop analysis:
        // their poll lives only on strip.poll.backedge (not on exit), so an
        // enclosing parent loop must retain its own safepoint poll for
        // bounded TTSP.
        unsigned IVBits = Info->IV->getType()->getIntegerBitWidth();
        unsigned EffChunkBits = std::min<unsigned>(
            CJStripMineChunkBits, IVBits - Info->StepLog2 - 1);
        BoundedUnpolledTrips[L] = std::max<uint64_t>(
            BoundedUnpolledTrips[L], uint64_t{1} << EffChunkBits);
        StripMinedLoops.push_back(*Info);
        continue;
      }
    }

    // Safepoint insertion would involve creating a new basic block (as the
    // target of the current backedge) which does the safepoint (of all live
    // variables) and branches to the true header
    Instruction *Term = Pred->getTerminator();

    LLVM_DEBUG(dbgs() << "[LSP] terminator instruction: " << *Term);

    PollLocations.push_back(Term);
  }

  return false;
}

/// Returns true if an entry safepoint is not required before this callsite in
/// the caller function.
static bool doesNotRequireEntrySafepointBefore(CallBase *Call) {
  if (IntrinsicInst *II = dyn_cast<IntrinsicInst>(Call)) {
    switch (II->getIntrinsicID()) {
    case Intrinsic::cj_gc_statepoint:
    case Intrinsic::experimental_gc_statepoint:
    case Intrinsic::experimental_patchpoint_void:
    case Intrinsic::dbg_declare:
    case Intrinsic::dbg_value:
    case Intrinsic::dbg_label:
      // The can wrap an actual call which may grow the stack by an unbounded
      // amount or run forever.
      return false;
    default:
      // Most LLVM intrinsics are things which do not expand to actual calls, or
      // at least if they do, are leaf functions that cause only finite stack
      // growth.  In particular, the optimizer likes to form things like memsets
      // out of stores in the original IR.  Another important example is
      // llvm.localescape which must occur in the entry block.  Inserting a
      // safepoint before it is not legal since it could push the localescape
      // out of the entry block.
      return true;
    }
  }

  Function *Callee = Call->getCalledFunction();
  if (Callee && Callee->isCangjieStackCheck())
    return true;

  return false;
}

static Instruction *findLocationForEntrySafepoint(Function &F,
                                                  DominatorTree &DT) {

  // Conceptually, this poll needs to be on method entry, but in
  // practice, we place it as late in the entry block as possible.  We
  // can place it as late as we want as long as it dominates all calls
  // that can grow the stack.  This, combined with backedge polls,
  // give us all the progress guarantees we need.

  // hasNextInstruction and nextInstruction are used to iterate
  // through a "straight line" execution sequence.

  auto HasNextInstruction = [](Instruction *I) {
    if (!I->isTerminator())
      return true;

    BasicBlock *nextBB = I->getParent()->getUniqueSuccessor();
    return nextBB && (nextBB->getUniquePredecessor() != nullptr);
  };

  auto NextInstruction = [&](Instruction *I) {
    assert(HasNextInstruction(I) &&
           "first check if there is a next instruction!");

    if (I->isTerminator())
      return &I->getParent()->getUniqueSuccessor()->front();
    return &*++I->getIterator();
  };

  Instruction *Cursor = nullptr;
  for (Cursor = &F.getEntryBlock().front(); HasNextInstruction(Cursor);
       Cursor = NextInstruction(Cursor)) {

    // We need to ensure a safepoint poll occurs before any 'real' call.  The
    // easiest way to ensure finite execution between safepoints in the face of
    // recursive and mutually recursive functions is to enforce that each take
    // a safepoint.  Additionally, we need to ensure a poll before any call
    // which can grow the stack by an unbounded amount.  This isn't required
    // for GC semantics per se, but is a common requirement for languages
    // which detect stack overflow via guard pages and then throw exceptions.
    if (auto *Call = dyn_cast<CallBase>(Cursor)) {
      if (doesNotRequireEntrySafepointBefore(Call))
        continue;
      break;
    }
  }

  assert((HasNextInstruction(Cursor) || Cursor->isTerminator()) &&
         "either we stopped because of a call, or because of terminator");

  return Cursor;
}

const char GCSafepointPollName[] = "gc.safepoint_poll";

static bool isGCSafepointPoll(Function &F) {
  return F.getName() == GCSafepointPollName;
}

/// Returns true if this function should be rewritten to include safepoint
/// polls and parseable call sites.  The main point of this function is to be
/// an extension point for custom logic.
static bool shouldRewriteFunction(Function &F) {
  // TODO: This should check the GCStrategy
  if (F.hasGC()) {
    const auto &FunctionGCName = F.getGC();
    const StringRef StatepointExampleName("statepoint-example");
    const StringRef CoreCLRName("coreclr");
    const StringRef CangjieName("cangjie");
    if (CangjieName == FunctionGCName) {
      return !F.hasFnAttribute("gc-leaf-function") &&
             !F.hasFnAttribute("cj_fast_call");
    }
    return (StatepointExampleName == FunctionGCName) ||
           (CoreCLRName == FunctionGCName);
  } else
    return false;
}

// TODO: These should become properties of the GCStrategy, possibly with
// command line overrides.
static bool enableEntrySafepoints(Function &F) { return !NoEntry; }
static bool enableBackedgeSafepoints(Function &F) { return !NoBackedge; }
static bool enableCallSafepoints(Function &F) { return !NoCall; }

static void InsertFunctionCheck(Instruction *InsertBefore,
                                const char *FunctionStr) {
  Module *M = InsertBefore->getModule();
  assert(M && "must be part of a module");

  Function *Func = M->getFunction(FunctionStr);
  if (Func == nullptr) {
    FunctionType *FuncType =
        FunctionType::get(Type::getVoidTy(M->getContext()), false);
    Func = cast<Function>(
        M->getOrInsertFunction(FunctionStr, FuncType).getCallee());
  }

  assert(Func && FunctionStr && "function is missing");
  CallInst::Create(Func->getFunctionType(), Func, "", InsertBefore);
}

static bool placeSafepoint(Function &F, const TargetLibraryInfo &TLI,
                           unsigned TripWidth) {
  if (F.isDeclaration() || F.empty()) {
    // This is a declaration, nothing to do.  Must exit early to avoid crash in
    // dom tree calculation
    return false;
  }

  if (isGCSafepointPoll(F)) {
    // Given we're inlining this inside of safepoint poll insertion, this
    // doesn't make any sense.  Note that we do make any contained calls
    // parseable after we inline a poll.
    return false;
  }

  if (!shouldRewriteFunction(F))
    return false;

  bool Modified = false;

  // In various bits below, we rely on the fact that uses are reachable from
  // defs.  When there are basic blocks unreachable from the entry, dominance
  // and reachablity queries return non-sensical results.  Thus, we preprocess
  // the function to ensure these properties hold.
  Modified |= removeUnreachableBlocks(F);

  // STEP 1 - Insert the safepoint polling locations.  We do not need to
  // actually insert parse points yet.  That will be done for all polls and
  // calls in a single pass.

  DominatorTree DT;
  DT.recalculate(F);

  SmallVector<Instruction *, 16> PollsNeeded;
  std::vector<CallBase *> ParsePointNeeded;

  if (enableBackedgeSafepoints(F)) {
    // Construct a pass manager to run the LoopPass backedge logic.  We
    // need the pass manager to handle scheduling all the loop passes
    // appropriately.  Doing this by hand is painful and just not worth messing
    // with for the moment.
    legacy::FunctionPassManager FPM(F.getParent());
    bool CanAssumeCallSafepoints = enableCallSafepoints(F);
    auto *PBS = new PlaceBackedgeSafepointsImpl(
        CanAssumeCallSafepoints, TripWidth ? TripWidth : CountedLoopTripWidth);
    FPM.add(PBS);
    FPM.run(F);

    auto &PollLocations = PBS->PollLocations;

    // Finish all loop and dominance queries before changing the CFG. Each
    // strip-mined loop places its poll exclusively on strip.poll.backedge.
    for (const CountedLoopStripInfo &Info : PBS->StripMinedLoops) {
      PollLocations.push_back(stripMineCountedLoop(Info));
      Modified = true;
    }

    // We preserve dominance information when inserting the poll, otherwise
    // we'd have to recalculate this on every insert
    DT.recalculate(F);

    auto OrderByBBName = [](Instruction *a, Instruction *b) {
      return a->getParent()->getName() < b->getParent()->getName();
    };
    // We need the order of list to be stable so that naming ends up stable
    // when we split edges.  This makes test cases much easier to write.
    llvm::sort(PollLocations, OrderByBBName);

    // We can sometimes end up with duplicate poll locations.  This happens if
    // a single loop is visited more than once.   The fact this happens seems
    // wrong, but it does happen for the split-backedge.ll test case.
    PollLocations.erase(std::unique(PollLocations.begin(),
                                    PollLocations.end()),
                        PollLocations.end());

    // Insert a poll at each point the analysis pass identified
    // The poll location must be the terminator of a loop latch block.
    for (Instruction *Term : PollLocations) {
      // We are inserting a poll, the function is modified
      Modified = true;

      if (SplitBackedge) {
        // Split the backedge of the loop and insert the poll within that new
        // basic block.  This creates a loop with two latches per original
        // latch (which is non-ideal), but this appears to be easier to
        // optimize in practice than inserting the poll immediately before the
        // latch test.

        // Since this is a latch, at least one of the successors must dominate
        // it. Its possible that we have a) duplicate edges to the same header
        // and b) edges to distinct loop headers.  We need to insert pools on
        // each.
        SetVector<BasicBlock *> Headers;
        for (unsigned i = 0; i < Term->getNumSuccessors(); i++) {
          BasicBlock *Succ = Term->getSuccessor(i);
          if (DT.dominates(Succ, Term->getParent())) {
            Headers.insert(Succ);
          }
        }
        assert(!Headers.empty() && "poll location is not a loop latch?");

        // The split loop structure here is so that we only need to recalculate
        // the dominator tree once.  Alternatively, we could just keep it up to
        // date and use a more natural merged loop.
        SetVector<BasicBlock *> SplitBackedges;
        for (BasicBlock *Header : Headers) {
          BasicBlock *NewBB = SplitEdge(Term->getParent(), Header, &DT);
          PollsNeeded.push_back(NewBB->getTerminator());
          NumBackedgeSafepoints++;
        }
      } else {
        // Split the latch block itself, right before the terminator.
        PollsNeeded.push_back(Term);
        NumBackedgeSafepoints++;
      }
    }
  }

  if (enableEntrySafepoints(F)) {
    if (Instruction *Location = findLocationForEntrySafepoint(F, DT)) {
      PollsNeeded.push_back(Location);
      Modified = true;
      NumEntrySafepoints++;
    }
    // TODO: else we should assert that there was, in fact, a policy choice to
    // not insert a entry safepoint poll.
  }

  // Now that we've identified all the needed safepoint poll locations, insert
  // safepoint polls themselves.
  for (Instruction *PollLocation : PollsNeeded) {
    if (InvokeGC) {
      InsertFunctionCheck(PollLocation, InvokeGCStr);
    }
    std::vector<CallBase *> RuntimeCalls;
    InsertSafepointPoll(PollLocation, RuntimeCalls, TLI);
    llvm::append_range(ParsePointNeeded, RuntimeCalls);
  }

  return Modified;
}

PreservedAnalyses PlaceSafepoints::run(Module &M,
                                       ModuleAnalysisManager &AM) const {
  if (DisableGCSupport || EnableBarrierOnly)
    return PreservedAnalyses::all();
  // WebAssembly has no machine stack walk and no statepoint lowering: roots on
  // wasm come from the shadow root stack instead (CJ wasm runtime), so no
  // statepoints/polls are placed for wasm modules.
  if (Triple(M.getTargetTriple()).isWasm())
    return PreservedAnalyses::all();

  bool Changed = false;

  // create gc.safepoint_poll for PlaceSafepoints pass.
  bool IsCreated = createGCSafepointPoll(M);
  for (auto &F : M) {
    auto &FAM =
        AM.getResult<FunctionAnalysisManagerModuleProxy>(M).getManager();
    auto &TLI = FAM.getResult<TargetLibraryAnalysis>(F);
    Changed |= placeSafepoint(F, TLI, TripWidth);
  }
  if (IsCreated) {
    removeGCSafepointPoll(M);
    Changed = true;
  }

  if (Changed) {
    return PreservedAnalyses::none();
  }

  return PreservedAnalyses::all();
}

#if 0
char PlaceBackedgeSafepointsImpl::ID = 0;
char PlaceSafepointsLegacyPass::ID = 0;

ModulePass *llvm::createPlaceSafepointsLegacyPass(unsigned TripWidth) {
  return new PlaceSafepointsLegacyPass(TripWidth);
}

INITIALIZE_PASS_BEGIN(PlaceBackedgeSafepointsImpl,
                      "place-backedge-safepoints-impl",
                      "Place Backedge Safepoints", false, false)
INITIALIZE_PASS_DEPENDENCY(ScalarEvolutionWrapperPass)
INITIALIZE_PASS_DEPENDENCY(DominatorTreeWrapperPass)
INITIALIZE_PASS_DEPENDENCY(LoopInfoWrapperPass)
INITIALIZE_PASS_END(PlaceBackedgeSafepointsImpl,
                    "place-backedge-safepoints-impl",
                    "Place Backedge Safepoints", false, false)

INITIALIZE_PASS_BEGIN(PlaceSafepointsLegacyPass, "place-safepoints",
                      "Place Safepoints", false, false)
INITIALIZE_PASS_DEPENDENCY(TargetLibraryInfoWrapperPass)
INITIALIZE_PASS_END(PlaceSafepointsLegacyPass, "place-safepoints",
                    "Place Safepoints", false, false)

#endif

static void
InsertSafepointPoll(Instruction *InsertBefore,
                    std::vector<CallBase *> &ParsePointsNeeded /*rval*/,
                    const TargetLibraryInfo &TLI) {
  BasicBlock *OrigBB = InsertBefore->getParent();
  Module *M = InsertBefore->getModule();
  assert(M && "must be part of a module");

  // Inline the safepoint poll implementation - this will get all the branch,
  // control flow, etc..  Most importantly, it will introduce the actual slow
  // path call - where we need to insert a safepoint (parsepoint).

  auto *F = M->getFunction(GCSafepointPollName);
  assert(F && "gc.safepoint_poll function is missing");
  assert(F->getValueType() ==
         FunctionType::get(Type::getVoidTy(M->getContext()), false) &&
         "gc.safepoint_poll declared with wrong type");
  assert(!F->empty() && "gc.safepoint_poll must be a non-empty function");
  CallInst *PollCall = CallInst::Create(F, "", InsertBefore);
  BasicBlock::iterator FindDL(PollCall);
  auto *DL = FindDL->getDebugLoc().get();
  while (!DL) {
    FindDL++;
    if (FindDL == OrigBB->end())
      break;

    DL = FindDL->getDebugLoc().get();
  }
  PollCall->setDebugLoc(DL);

  // Record some information about the call site we're replacing
  BasicBlock::iterator Before(PollCall), After(PollCall);
  bool IsBegin = false;
  if (Before == OrigBB->begin())
    IsBegin = true;
  else
    Before--;

  After++;
  assert(After != OrigBB->end() && "must have successor");

  // Do the actual inlining
  InlineFunctionInfo IFI;
  bool InlineStatus = InlineFunction(*PollCall, IFI).isSuccess();
  assert(InlineStatus && "inline must succeed");
  (void)InlineStatus; // suppress warning in release-asserts

  // Check post-conditions
  assert(IFI.StaticAllocas.empty() && "can't have allocs");

  std::vector<CallInst *> Calls; // new calls
  DenseSet<BasicBlock *> BBs;    // new BBs + insertee

  // Include only the newly inserted instructions, Note: begin may not be valid
  // if we inserted to the beginning of the basic block
  BasicBlock::iterator Start = IsBegin ? OrigBB->begin() : std::next(Before);

  // If your poll function includes an unreachable at the end, that's not
  // valid.  Bugpoint likes to create this, so check for it.
  assert(isPotentiallyReachable(&*Start, &*After) &&
         "malformed poll function");

  scanInlinedCode(&*Start, &*After, Calls, BBs);
  assert(!Calls.empty() && "slow path not found for safepoint poll");

  // Record the fact we need a parsable state at the runtime call contained in
  // the poll function.  This is required so that the runtime knows how to
  // parse the last frame when we actually take  the safepoint (i.e. execute
  // the slow path)
  assert(ParsePointsNeeded.empty());
  for (auto *CI : Calls) {
    // No safepoint needed or wanted
    if (!needsStatepoint(CI, TLI))
      continue;

    // These are likely runtime calls.  Should we assert that via calling
    // convention or something?
    ParsePointsNeeded.push_back(CI);
  }
  assert(ParsePointsNeeded.size() <= Calls.size());
}
