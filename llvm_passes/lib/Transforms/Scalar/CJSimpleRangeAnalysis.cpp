//===- CJSimpleRangeAnalysis.cpp --------------------------------*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// This pass implements simple range analysis for integers and floats whose
// values are integers, and optimizes CFG based on the analysis result.
//
//===----------------------------------------------------------------------===//
#include "cjcj/Transforms/Scalar/CJSimpleRangeAnalysis.h"

#include "llvm/ADT/STLExtras.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/DomTreeUpdater.h"
#include "llvm/Analysis/MemoryLocation.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/IR/PatternMatch.h"
#include "llvm/IR/ValueHandle.h"
#include "llvm/InitializePasses.h"
#include "llvm/Support/KnownBits.h"
#include "llvm/Support/MathExtras.h"
#include "llvm/Transforms/Scalar.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/Local.h"
#include "llvm/Transforms/Utils/LoopUtils.h"
#include "llvm/Transforms/Utils/SSAUpdater.h"
#include "llvm/Transforms/Utils/ValueMapper.h"
#include <cstdint>
#include <limits>

using namespace llvm;
static cl::opt<bool> EnableCJSimpleRA("enable-cj-simple-ra", cl::Hidden,
                                      cl::init(true));
static cl::opt<bool> EnableCJLoopBCVersion("enable-cj-loop-bc-version",
                                           cl::Hidden, cl::init(true));
static cl::opt<unsigned> CJLoopBCVersionMaxBlocks(
    "cj-loop-bc-version-max-blocks", cl::Hidden, cl::init(24),
    cl::desc("Maximum basic blocks in a loop eligible for BCE versioning"));
static cl::opt<unsigned> CJLoopBCVersionMaxInsts(
    "cj-loop-bc-version-max-insts", cl::Hidden, cl::init(160),
    cl::desc("Maximum instructions in a loop eligible for BCE versioning"));

constexpr unsigned BIT_WIDTH_64 = 64;

// Get integer value of a double ConstantFP if it is an exact int32 integer.
std::pair<bool, int64_t>
CJSimpleRangeAnalysisPass::getValidFPConstantInteger(Value *V) {
  if (auto *CFP = dyn_cast<ConstantFP>(V)) {
    APFloat APF = CFP->getValueAPF();
    if (APF.isInfinity() || !APF.isInteger() || APF.isNaN() ||
        !V->getType()->isDoubleTy())
      return {false, 0};
    double Value = APF.convertToDouble();
    // The integers represented by double are also inaccurate up to a certain
    // point. Conservatively, only double in the int32 range is considered.
    if (Value > static_cast<double>(INT32_MAX) ||
        Value < static_cast<double>(INT32_MIN))
      return {false, 0};
    return {true, static_cast<int64_t>(Value)};
  }
  return {false, 0};
}

// Calculate the modular width-W difference of integer V from its base value.
Value *CJSimpleRangeAnalysisPass::getIntRangeFromInitValue(
    Value *V, APInt &Diff, SmallSet<Value *, 8> &Visited) {
  Value *OPLHS;
  ConstantInt *OPConstInt;
  if (!Visited.insert(V).second)
    return V;
  if (auto *Phi = dyn_cast<PHINode>(V)) {
    Value *OriginBV = nullptr;
    APInt OriginDiff = Diff;
    auto *L = LI->getLoopFor(Phi->getParent());
    if (L && L->getHeader() == Phi->getParent())
      return V;
    for (unsigned I = 0, E = Phi->getNumIncomingValues(); I != E; ++I) {
      APInt TmpDiff = Diff;
      auto *BV =
          getIntRangeFromInitValue(Phi->getIncomingValue(I), TmpDiff, Visited);
      if (!OriginBV) {
        OriginBV = BV;
        OriginDiff = TmpDiff;
      } else if (OriginBV != BV || OriginDiff != TmpDiff) {
        return V;
      }
    }
    if (!OriginBV)
      return V;
    Diff = OriginDiff;
    return OriginBV;
  }
  using namespace PatternMatch;
  if (match(V, m_Add(m_Value(OPLHS), m_ConstantInt(OPConstInt)))) {
    Diff += OPConstInt->getValue();
    return getIntRangeFromInitValue(OPLHS, Diff, Visited);
  }
  if (match(V, m_Sub(m_Value(OPLHS), m_ConstantInt(OPConstInt)))) {
    Diff -= OPConstInt->getValue();
    return getIntRangeFromInitValue(OPLHS, Diff, Visited);
  }
  return V;
}

// Calculate the integer-valued difference of double V from its base value.
// When CommonFMF is non-null, every traversed FP arithmetic step must allow
// reassociation and CommonFMF accumulates the intersection of fast-math flags.
Value *CJSimpleRangeAnalysisPass::getFPRangeFromInitValue(
    Value *V, int64_t &Diff, SmallSet<Value *, 8> &Visited,
    FastMathFlags *CommonFMF) {
  Value *OPLHS;
  if (!Visited.insert(V).second)
    return V;
  if (auto *Phi = dyn_cast<PHINode>(V)) {
    Value *OriginBV = nullptr;
    int64_t OriginDiff = Diff;
    FastMathFlags MergedFMF = CommonFMF ? *CommonFMF : FastMathFlags();
    auto *L = LI->getLoopFor(Phi->getParent());
    if (L && L->getHeader() == Phi->getParent())
      return V;
    for (unsigned I = 0, E = Phi->getNumIncomingValues(); I != E; ++I) {
      int64_t TmpDiff = Diff;
      FastMathFlags TmpFMF = CommonFMF ? *CommonFMF : FastMathFlags();
      auto *BV = getFPRangeFromInitValue(Phi->getIncomingValue(I), TmpDiff,
                                         Visited,
                                         CommonFMF ? &TmpFMF : nullptr);
      if (!OriginBV) {
        OriginBV = BV;
        OriginDiff = TmpDiff;
        MergedFMF = TmpFMF;
      } else if (OriginBV != BV || OriginDiff != TmpDiff) {
        return V;
      } else if (CommonFMF) {
        MergedFMF &= TmpFMF;
      }
    }
    if (!OriginBV)
      return V;
    Diff = OriginDiff;
    if (CommonFMF)
      *CommonFMF = MergedFMF;
    return OriginBV;
  }
  using namespace PatternMatch;
  ConstantFP *OPConstFP;
  if (auto *BO = dyn_cast<BinaryOperator>(V)) {
    if (CommonFMF && !BO->hasAllowReassoc())
      return V;
    if (match(BO, m_FAdd(m_Value(OPLHS), m_ConstantFP(OPConstFP)))) {
      std::pair<bool, int64_t> Parsed = getValidFPConstantInteger(OPConstFP);
      int64_t Next;
      if (Parsed.first && !AddOverflow(Diff, Parsed.second, Next) &&
          Next >= INT32_MIN && Next <= INT32_MAX) {
        Diff = Next;
        if (CommonFMF)
          *CommonFMF &= BO->getFastMathFlags();
        return getFPRangeFromInitValue(OPLHS, Diff, Visited, CommonFMF);
      }
    }
    if (match(BO, m_FSub(m_Value(OPLHS), m_ConstantFP(OPConstFP)))) {
      std::pair<bool, int64_t> Parsed = getValidFPConstantInteger(OPConstFP);
      int64_t Next;
      if (Parsed.first && !SubOverflow(Diff, Parsed.second, Next) &&
          Next >= INT32_MIN && Next <= INT32_MAX) {
        Diff = Next;
        if (CommonFMF)
          *CommonFMF &= BO->getFastMathFlags();
        return getFPRangeFromInitValue(OPLHS, Diff, Visited, CommonFMF);
      }
    }
  }
  return V;
}

CJSimpleRangeAnalysisPass::ConditionState
CJSimpleRangeAnalysisPass::extractConditionState(CondBrInst *BI,
                                                 ConditionResult CR,
                                                 BasicBlock *BB) {
  if (auto *ICmp = dyn_cast<ICmpInst>(BI->getCondition())) {
    Value *CmpLHS = ICmp->getOperand(0);
    Value *CmpRHS = ICmp->getOperand(1);
    if (!CmpLHS->getType()->isIntegerTy())
      return ConditionState();
    auto *RHSConst = dyn_cast<ConstantInt>(CmpRHS);
    if (!RHSConst)
      return ConditionState();
    unsigned W = CmpLHS->getType()->getIntegerBitWidth();
    APInt Diff(W, 0);
    SmallSet<Value *, 8> Visited;
    Value *BV = getIntRangeFromInitValue(CmpLHS, Diff, Visited);
    ConditionState CS;
    CS.BV = BV;
    CS.IsFP = false;
    CS.Diff = std::move(Diff);
    CS.CI = RHSConst->getValue();
    CS.Pred = ICmp->getPredicate();
    CS.PredCR = CR;
    CS.BB = BB;
    return CS;
  }
  if (auto *FCmp = dyn_cast<FCmpInst>(BI->getCondition())) {
    Value *CmpLHS = FCmp->getOperand(0);
    Value *CmpRHS = FCmp->getOperand(1);
    CmpInst::Predicate Pred = FCmp->getPredicate();
    if (!CmpLHS->getType()->isDoubleTy() || Pred < CmpInst::FCMP_OEQ ||
        Pred > CmpInst::FCMP_ONE)
      return ConditionState();
    std::pair<bool, int64_t> Parsed = getValidFPConstantInteger(CmpRHS);
    if (!Parsed.first)
      return ConditionState();
    int64_t FPDiff = 0;
    SmallSet<Value *, 8> Visited;
    Value *BV = getFPRangeFromInitValue(CmpLHS, FPDiff, Visited);
    ConditionState CS;
    CS.BV = BV;
    CS.IsFP = true;
    CS.FPDiff = FPDiff;
    CS.FPViaFAdd = BV != CmpLHS;
    CS.FPCI = Parsed.second;
    CS.Pred = Pred;
    CS.PredCR = CR;
    CS.BB = BB;
    return CS;
  }
  return ConditionState();
}

// This function does exactly what its name implies, and in addition
// calculates the difference between the cmp comparator and its base value.
CJSimpleRangeAnalysisPass::ConditionState
CJSimpleRangeAnalysisPass::findMostRecentConditionBr(BasicBlock *BB,
                                                     BasicBlock *Succ) {
  // multi prodecessor, handle this in the future.
  //      1   2
  //       \ / \
  //        3   4
  //        |
  //        5 (curr BB)
  //       / \
  //      6   7
  while (BB->getSingleSuccessor()) {
    // BB is not which we want, just seach above.
    auto *Pred = BB->getSinglePredecessor();
    // Must be single, not unique.
    if (!Pred)
      return ConditionState();
    Succ = BB;
    BB = Pred;
  }
  auto *BI = dyn_cast<CondBrInst>(BB->getTerminator());
  if (!BI || BI->getSuccessor(0) == BI->getSuccessor(1) ||
      !isa<CmpInst>(BI->getCondition()))
    return ConditionState();
  ConditionResult CR = BI->getSuccessor(0) == Succ ? ConditionResult::TRUE
                                                   : ConditionResult::FALSE;
  return extractConditionState(BI, CR);
}

// Return Prev CR and Curr CR.
std::pair<ConstantRange, ConstantRange>
CJSimpleRangeAnalysisPass::getCRs(const ConditionState &Prev,
                                  const ConditionState &Curr) {
  if (!Prev.BV || !Curr.BV || Prev.IsFP != Curr.IsFP ||
      Prev.BV->getType() != Curr.BV->getType())
    return {ConstantRange::getFull(BIT_WIDTH_64),
            ConstantRange::getFull(BIT_WIDTH_64)};

  auto LookupCachedPrev = [&](ConstantRange &OutCR) -> bool {
    auto BBIt = BBValueCRs.find(Prev.BB);
    if (BBIt == BBValueCRs.end())
      return false;
    auto ValIt = BBIt->second.find(Prev.BV);
    if (ValIt == BBIt->second.end())
      return false;
    OutCR = Prev.PredCR == ConditionResult::FALSE ? ValIt->second.FCR
                                                  : ValIt->second.TCR;
    return true;
  };

  // Integer path: exact modular arithmetic at exact bitwidth W.
  if (!Prev.IsFP) {
    if (!CmpInst::isIntPredicate(Prev.Pred) ||
        !CmpInst::isIntPredicate(Curr.Pred))
      return {ConstantRange::getFull(BIT_WIDTH_64),
              ConstantRange::getFull(BIT_WIDTH_64)};
    unsigned W = Curr.BV->getType()->getIntegerBitWidth();
    assert(Prev.CI.getBitWidth() == W && Prev.Diff.getBitWidth() == W &&
           Curr.CI.getBitWidth() == W && Curr.Diff.getBitWidth() == W);
    auto BuildIntCR = [](const ConditionState &CS) {
      return ConstantRange::makeExactICmpRegion(CS.Pred, CS.CI)
          .sub(ConstantRange(CS.Diff));
    };
    ConstantRange CurrCR = BuildIntCR(Curr);
    ConstantRange PrevCR = ConstantRange::getFull(W);
    if (!LookupCachedPrev(PrevCR)) {
      PrevCR = BuildIntCR(Prev);
      if (Prev.PredCR == ConditionResult::FALSE)
        PrevCR = PrevCR.inverse();
    }
    assert(PrevCR.getBitWidth() == W && CurrCR.getBitWidth() == W);
    return {PrevCR, CurrCR};
  }

  return {ConstantRange::getFull(BIT_WIDTH_64),
          ConstantRange::getFull(BIT_WIDTH_64)};
}

// Double conditions are reasoned about through a monotone "half-integer"
// encoding of the base value into i64: an integer-valued double k is encoded
// as 2*k and every value strictly between k and k+1 as 2*k+1. Values whose
// magnitude is far beyond the int32 constants accepted here saturate, so every
// ordered compare against such a constant is decided exactly by the encoding.
// NaN has no encoding and is tracked separately; every predicate handled here
// is ordered and therefore false for NaN.
//
// A condition on fl(Base + Diff) is translated back to Base. Whenever the
// compared value is reached through fadds (even ones whose constants sum to
// zero), rounding may move a non-integer value onto a neighbouring integer, so
// the encoded Base is only known up to +-1 and the region is widened by one in
// each direction. The result is an over-approximation of
// the set of base values that take the requested edge.
static constexpr int64_t FP_CODE_LIMIT = int64_t(1) << 62;

static CmpInst::Predicate getFPIntPredicate(CmpInst::Predicate Pred) {
  switch (Pred) {
  case CmpInst::FCMP_OEQ:
    return CmpInst::ICMP_EQ;
  case CmpInst::FCMP_OGT:
    return CmpInst::ICMP_SGT;
  case CmpInst::FCMP_OGE:
    return CmpInst::ICMP_SGE;
  case CmpInst::FCMP_OLT:
    return CmpInst::ICMP_SLT;
  case CmpInst::FCMP_OLE:
    return CmpInst::ICMP_SLE;
  case CmpInst::FCMP_ONE:
    return CmpInst::ICMP_NE;
  default:
    return CmpInst::BAD_ICMP_PREDICATE;
  }
}

CJSimpleRangeAnalysisPass::FPRegion
CJSimpleRangeAnalysisPass::getFPEdgeRegion(const ConditionState &CS,
                                           bool OnTrueEdge) {
  CmpInst::Predicate IntPred = getFPIntPredicate(CS.Pred);
  if (IntPred == CmpInst::BAD_ICMP_PREDICATE)
    return {ConstantRange::getFull(BIT_WIDTH_64), true};
  // On non-NaN values an ordered predicate is false exactly when the inverse
  // integer predicate holds on the encoding.
  if (!OnTrueEdge)
    IntPred = CmpInst::getInversePredicate(IntPred);
  auto MakeAPInt = [](int64_t V) {
    return APInt(BIT_WIDTH_64, static_cast<uint64_t>(V), /*isSigned=*/true);
  };
  ConstantRange Window(MakeAPInt(-FP_CODE_LIMIT), MakeAPInt(FP_CODE_LIMIT));
  ConstantRange R =
      ConstantRange::makeExactICmpRegion(IntPred, MakeAPInt(2 * CS.FPCI))
          .intersectWith(Window)
          .sub(ConstantRange(MakeAPInt(2 * CS.FPDiff)));
  if (CS.FPViaFAdd)
    R = R.add(ConstantRange(MakeAPInt(-1), MakeAPInt(2)));
  return {R, !OnTrueEdge};
}

CJSimpleRangeAnalysisPass::FPRegion
CJSimpleRangeAnalysisPass::getFPPrevRegion(const ConditionState &Prev) {
  bool OnTrueEdge = Prev.PredCR != ConditionResult::FALSE;
  auto BBIt = BBValueCRs.find(Prev.BB);
  if (BBIt != BBValueCRs.end()) {
    auto ValIt = BBIt->second.find(Prev.BV);
    if (ValIt != BBIt->second.end()) {
      const TermCR &Cached = ValIt->second;
      return OnTrueEdge ? FPRegion{Cached.TCR, Cached.TNaN}
                        : FPRegion{Cached.FCR, Cached.FNaN};
    }
  }
  return getFPEdgeRegion(Prev, OnTrueEdge);
}

void CJSimpleRangeAnalysisPass::rewriteUses(
    BasicBlock *BB, BasicBlock *NewBB,
    DenseMap<Instruction *, Instruction *> &InstMapping) {
  SmallVector<Use *, 8> RewriteInsts;
  for (auto BI = BB->begin(), BE = std::prev(BB->end()); BI != BE; ++BI) {
    for (auto &U : BI->uses()) {
      auto *User = dyn_cast<Instruction>(U.getUser());
      if (User && User->getParent() != BB)
        RewriteInsts.push_back(&U);
    }
    SSAUpdater SSAUpdate;
    SSAUpdate.Initialize(BI->getType(), BI->getName());
    SSAUpdate.AddAvailableValue(BB, &*BI);
    SSAUpdate.AddAvailableValue(NewBB, InstMapping[&*BI]);
    while (!RewriteInsts.empty())
      SSAUpdate.RewriteUse(*RewriteInsts.pop_back_val());
  }
}

// The initial state is Pred->BB->Succ, after this function, the state is
// Pred->New->Succ.
void CJSimpleRangeAnalysisPass::createJumpBB(BasicBlock *Pred, BasicBlock *BB,
                                             BasicBlock *Succ) {
  BasicBlock *NewBB = BasicBlock::Create(
      BB->getContext(), BB->getName() + ".split", BB->getParent(), BB);
  DenseMap<Instruction *, Instruction *> InstMapping;
  auto BI = BB->begin();
  auto BE = std::prev(BB->end());
  // Clone phi node of BB into NewBB.
  for (; PHINode *PN = dyn_cast<PHINode>(BI); ++BI) {
    auto *NewPN =
        PHINode::Create(PN->getType(), 1, PN->getName() + ".split",
                        NewBB->getFirstNonPHIIt());
    NewPN->addIncoming(PN->getIncomingValueForBlock(Pred), Pred);
    InstMapping[PN] = NewPN;
  }
  // Clone other instructions. Some instructions may be redundant, which will be
  // removed in later pass.
  for (; BI != BE; ++BI) { // The last instruction is terminator.
    Instruction *NewI = BI->clone();
    NewI->insertInto(NewBB, NewBB->end());
    InstMapping[&*BI] = NewI;
    // Update operand of NewI.
    for (unsigned I = 0, E = BI->getNumOperands(); I != E; ++I) {
      auto *Inst = dyn_cast<Instruction>(BI->getOperand(I));
      if (Inst == nullptr) {
        continue;
      }
      auto Iter = InstMapping.find(Inst);
      if (Iter != InstMapping.end())
        NewI->setOperand(I, Iter->second);
    }
  }
  // Create terminator instruction of NewBB, and add incoming value of phi in
  // Succ.
  UncondBrInst::Create(Succ, NewBB);
  for (auto &PN : Succ->phis()) {
    Value *V = PN.getIncomingValueForBlock(BB);
    if (auto *I = dyn_cast<Instruction>(V)) {
      auto Iter = InstMapping.find(I);
      if (Iter != InstMapping.end())
        V = Iter->second;
    }
    PN.addIncoming(V, NewBB);
  }
  // Last, update terminator of Pred, jump to NewBB instead of BB. This must be
  // done at the end, because doing it early will cause the phi information in
  // the BB to be lost.
  auto *TI = Pred->getTerminator();
  for (unsigned I = 0, E = TI->getNumSuccessors(); I != E; ++I) {
    if (TI->getSuccessor(I) == BB) {
      BB->removePredecessor(Pred, true); // Must be true, rewrite need it.
      TI->setSuccessor(I, NewBB);
    }
  }
  // Rewrite uses of instructions in BB outside.
  rewriteUses(BB, NewBB, InstMapping);
  // Do a quick simplify, delete dead instruction.
  SimplifyInstructionsInBlock(NewBB);
}

// return
//  - 0: condition of curr is always false
//  - 1: condition of curr is always true
//  - 2: condition of curr is unknown
CJSimpleRangeAnalysisPass::ConditionResult
CJSimpleRangeAnalysisPass::getConditionResult(const ConditionState &Prev,
                                              const ConditionState &Curr) {
  // Optimization is possible only when the base of the compared value is the
  // same and both conditions have the same type and representation.
  if (!Prev.BV || Prev.BV != Curr.BV || Prev.IsFP != Curr.IsFP ||
      Prev.BV->getType() != Curr.BV->getType())
    return ConditionResult::UNKNOWN;
  assert(Prev.PredCR != ConditionResult::UNKNOWN);
  if (Prev.IsFP) {
    FPRegion Known = getFPPrevRegion(Prev);
    if (Known.R.isFullSet() || (Known.R.isEmptySet() && !Known.MayBeNaN))
      return ConditionResult::UNKNOWN;
    // TRUE needs every reaching value, NaN included, to satisfy Curr; ordered
    // predicates are never satisfied by NaN.
    if (!Known.MayBeNaN &&
        getFPEdgeRegion(Curr, false).R.inverse().contains(Known.R))
      return ConditionResult::TRUE;
    if (getFPEdgeRegion(Curr, true).R.inverse().contains(Known.R))
      return ConditionResult::FALSE;
    return ConditionResult::UNKNOWN;
  }
  std::pair<ConstantRange, ConstantRange> CRs = getCRs(Prev, Curr);
  const ConstantRange &PrevCR = CRs.first;
  const ConstantRange &CurrCR = CRs.second;
  if (PrevCR.isFullSet() || PrevCR.isEmptySet() || CurrCR.isFullSet())
    return ConditionResult::UNKNOWN;
  if (CurrCR.contains(PrevCR))
    return ConditionResult::TRUE;
  if (CurrCR.inverse().contains(PrevCR))
    return ConditionResult::FALSE;
  return ConditionResult::UNKNOWN;
}

// For a BB with only one precursor, record the value range info of the BB
// exit. The BB with multiple predecessors and multiple successors is not
// processed because there are too many combinations.
void CJSimpleRangeAnalysisPass::updateBBValueCRs(
    BasicBlock *BB, MapVector<BasicBlock *, ConditionState> &PredInfo,
    ConditionState &CurrCS) {
  auto *Single = BB->getSinglePredecessor();
  if (!Single)
    return;
  for (auto &Entry : PredInfo) {
    BasicBlock *PredBB = Entry.first;
    const ConditionState &CS = Entry.second;
    if (!CS.BV || CurrCS.BV != CS.BV || CS.IsFP != CurrCS.IsFP ||
        CS.BV->getType() != CurrCS.BV->getType() || PredBB != Single)
      continue;
    if (CurrCS.IsFP) {
      FPRegion Known = getFPPrevRegion(CS);
      if (Known.R.isFullSet() && Known.MayBeNaN)
        return;
      FPRegion T = getFPEdgeRegion(CurrCS, true);
      FPRegion F = getFPEdgeRegion(CurrCS, false);
      auto &ValMap = BBValueCRs[BB];
      ValMap.erase(CurrCS.BV);
      ValMap.try_emplace(CurrCS.BV, T.R.intersectWith(Known.R),
                         F.R.intersectWith(Known.R),
                         Known.MayBeNaN && T.MayBeNaN,
                         Known.MayBeNaN && F.MayBeNaN);
      continue;
    }
    std::pair<ConstantRange, ConstantRange> CRs = getCRs(CS, CurrCS);
    const ConstantRange &PredCR = CRs.first;
    const ConstantRange &CurrCR = CRs.second;
    if (PredCR.isFullSet() || CurrCR.isFullSet())
      return;
    auto &ValMap = BBValueCRs[BB];
    ValMap.erase(CurrCS.BV);
    ValMap.try_emplace(CurrCS.BV, CurrCR.intersectWith(PredCR),
                       CurrCR.inverse().intersectWith(PredCR));
  }
  return;
}

bool CJSimpleRangeAnalysisPass::processBasicBlock(BasicBlock &BB) {
  auto *BI = dyn_cast<CondBrInst>(BB.getTerminator());
  if (!BI)
    return false;
  // Loop header can not be jumped.
  if (auto *Loop = LI->getLoopFor(&BB))
    if (Loop->getHeader() == &BB)
      return false;
  ConditionState CurrCS =
      extractConditionState(BI, ConditionResult::UNKNOWN, &BB);
  if (!CurrCS.BV)
    return false;
  // Traverse each edge that reaches BB through conditional br and check
  // whether the condition of BB is true for each edge.
  //            bb0 (we find this basic block)
  //           /  \
  //          bb1  bb2 (maybe create an edge from bb2 to bb5)
  //           \  /
  //            bb3 (BB)
  //           /  \
  //         bb4  bb5
  MapVector<BasicBlock *, ConditionState> PredInfo;
  for (auto *PredBB : predecessors(&BB)) {
    auto *L = LI->getLoopFor(PredBB);
    if (L && L->isLoopLatch(PredBB)) // Latch may refresh all values in Loop.
      continue;
    auto TP = findMostRecentConditionBr(PredBB, &BB);
    TP.BB = PredBB;
    PredInfo[PredBB] = TP;
  }
  bool Changed = false;
  for (auto &Entry : PredInfo) {
    BasicBlock *PredBB = Entry.first;
    const ConditionState &CS = Entry.second;
    if (!CS.BV)
      continue;
    ConditionResult CR = getConditionResult(CS, CurrCS);
    if (CR == ConditionResult::UNKNOWN)
      continue;
    createJumpBB(PredBB, &BB, BI->getSuccessor(static_cast<unsigned>(CR) == 0));
    Changed = true;
  }
  updateBBValueCRs(&BB, PredInfo, CurrCS);
  return Changed;
}

// %0 = fadd double %n, -2.000000e+00
// %1 = fadd double %0, -2.000000e+00
// => %1 = fadd double %n, -4.000000e+00
bool CJSimpleRangeAnalysisPass::simplifyBinaryInst(Function &F) {
  bool Changed = false;
  struct FoldedFPInfo {
    Value *Base = nullptr;
    int64_t Diff = 0;
    FastMathFlags FMF;
  };
  SmallMapVector<Instruction *, std::pair<Value *, APInt>, 8> DeadIntInsts;
  SmallMapVector<Instruction *, FoldedFPInfo, 8> DeadFPInsts;
  for (auto &I : instructions(F)) {
    auto *BO = dyn_cast<BinaryOperator>(&I);
    if (!BO)
      continue;
    unsigned Opcode = BO->getOpcode();
    if ((Opcode == Instruction::Add || Opcode == Instruction::Sub) &&
        BO->getType()->isIntegerTy()) {
      unsigned W = BO->getType()->getIntegerBitWidth();
      APInt Diff(W, 0);
      SmallSet<Value *, 8> Visited;
      Value *V = getIntRangeFromInitValue(&I, Diff, Visited);
      if (V && V != &I && V != BO->getOperand(0))
        DeadIntInsts[&I] = {V, std::move(Diff)};
    } else if ((Opcode == Instruction::FAdd || Opcode == Instruction::FSub) &&
               BO->getType()->isDoubleTy() && BO->hasAllowReassoc()) {
      int64_t Diff = 0;
      SmallSet<Value *, 8> Visited;
      FastMathFlags CommonFMF = BO->getFastMathFlags();
      Value *V = getFPRangeFromInitValue(&I, Diff, Visited, &CommonFMF);
      // Do not fold/reassociate floating-point fadd/fsub chains unless every
      // participating FP instruction explicitly allows reassociation, and
      // preserve signed-zero semantics when constants cancel to zero.
      if (V && V != &I && V != BO->getOperand(0) && CommonFMF.allowReassoc() &&
          (Diff != 0 || CommonFMF.noSignedZeros()))
        DeadFPInsts[&I] = {V, Diff, CommonFMF};
    }
  }
  DenseMap<Value *, Value *> Replaced;
  auto ResolveBase = [&](Value *Base) {
    while (Value *Next = Replaced.lookup(Base))
      Base = Next;
    return Base;
  };
  SmallVector<Instruction *, 8> ToErase;
  for (auto &Entry : DeadIntInsts) {
    Instruction *I = Entry.first;
    auto &Info = Entry.second;
    Value *Base = ResolveBase(Info.first);
    // Do not copy nsw/nuw onto synthesized folded add: folding chains or
    // converting sub -> add can introduce overflow where intermediate steps
    // did not wrap.
    auto *CV = ConstantInt::get(Base->getType(), Info.second);
    auto *New = BinaryOperator::Create(Instruction::Add, Base, CV, "",
                                       I->getIterator());
    I->replaceAllUsesWith(New);
    Replaced[I] = New;
    ToErase.push_back(I);
    Changed = true;
  }
  for (auto &Entry : DeadFPInsts) {
    Instruction *I = Entry.first;
    auto &Info = Entry.second;
    Value *Base = ResolveBase(Info.Base);
    auto *CV =
        ConstantFP::get(Base->getType(), static_cast<double>(Info.Diff));
    auto *New = BinaryOperator::Create(Instruction::FAdd, Base, CV, "",
                                       I->getIterator());
    New->setFastMathFlags(Info.FMF);
    I->replaceAllUsesWith(New);
    Replaced[I] = New;
    ToErase.push_back(I);
    Changed = true;
  }
  for (Instruction *I : ToErase)
    I->eraseFromParent();
  return Changed;
}

// Dead blocks may cause pass to enter an infinite loop in
// getRangeFromInitValue, must be removed before analysis. For example, a dead
// loop contains the instruction %n = add i64%n, 1.
static bool removeDeadBlocks(Function &F, DominatorTree *DT) {
  DomTreeUpdater DTU(DT, DomTreeUpdater::UpdateStrategy::Lazy);
  return removeUnreachableBlocks(F, DT ? &DTU : nullptr);
}

namespace {
struct UnitStepLoopInfo {
  PHINode *LatchIV = nullptr;
  const APInt *HeaderOffset = nullptr;
  Value *LatchInit = nullptr;
  Value *LatchLimit = nullptr;
  BasicBlock *ExitCondBlock = nullptr;
  BasicBlock *BodyEntry = nullptr;
  BasicBlock *NormalExit = nullptr;
  ICmpInst::Predicate ContinuePred = ICmpInst::BAD_ICMP_PREDICATE;
  bool ComparesNext = true;
  bool IsHeaderExit = false;
  SmallVector<std::pair<PHINode *, Value *>, 4> UnitIVs; // (IV, Init)
};

struct GuardedBoundsCheck {
  CondBrInst *BI = nullptr;
  BasicBlock *InLoopSucc = nullptr;
  BasicBlock *ThrowSucc = nullptr;
  Value *Init = nullptr;
  ConstantInt *IndexMax = nullptr; // Trip-independent alternative to Init + k.
  SmallVector<std::pair<Value *, bool>, 2> Offsets; // (InvOffset, IsSub)
  Value *Len = nullptr;
  LoadInst *BoundLoad = nullptr;
  bool BoundNeedsGuardChain = false;
  ICmpInst::Predicate CheckPred = ICmpInst::ICMP_ULT;
  Value *LatchInit = nullptr;
  Value *LatchLimit = nullptr;
  ICmpInst::Predicate ContinuePred = ICmpInst::BAD_ICMP_PREDICATE;
  bool ComparesNext = true;
  bool IsHeaderExit = false;
};
} // namespace

static bool isLoopMarkedBCVersioned(const Loop *L) {
  for (const Loop *Cur = L; Cur; Cur = Cur->getParentLoop()) {
    if (findOptionMDForLoop(Cur, "llvm.loop.cj.bc.versioned"))
      return true;
  }
  return false;
}

static bool matchAddOrSubInst(Value *V, Value *&A, Value *&B, bool &IsSub) {
  using namespace PatternMatch;
  if (match(V, m_Add(m_Value(A), m_Value(B)))) {
    IsSub = false;
    return true;
  }
  if (match(V, m_Sub(m_Value(A), m_Value(B)))) {
    IsSub = true;
    return true;
  }
  if (auto *EV = dyn_cast<ExtractValueInst>(V)) {
    if (EV->getNumIndices() == 1 && EV->idx_begin()[0] == 0) {
      if (auto *II = dyn_cast<IntrinsicInst>(EV->getAggregateOperand())) {
        Intrinsic::ID ID = II->getIntrinsicID();
        if (ID == Intrinsic::sadd_with_overflow ||
            ID == Intrinsic::uadd_with_overflow) {
          A = II->getArgOperand(0);
          B = II->getArgOperand(1);
          IsSub = false;
          return true;
        }
        if (ID == Intrinsic::ssub_with_overflow ||
            ID == Intrinsic::usub_with_overflow) {
          A = II->getArgOperand(0);
          B = II->getArgOperand(1);
          IsSub = true;
          return true;
        }
      }
    }
  }
  return false;
}

static bool matchUnitStepAddOne(Value *Next, PHINode *IV) {
  using namespace PatternMatch;
  Value *A = nullptr, *B = nullptr;
  bool IsSub = false;
  if (!matchAddOrSubInst(Next, A, B, IsSub) || IsSub)
    return false;
  return (A == IV && match(B, m_One())) || (B == IV && match(A, m_One()));
}

static const APInt *checkedOffset(Value *V, PHINode *IV, bool Signed) {
  using namespace PatternMatch;
  const APInt *C;
  auto *Add = dyn_cast<BinaryOperator>(V);
  if (!Add || !match(Add, m_c_Add(m_Specific(IV), m_APInt(C))) ||
      C->isNegative() ||
      !(Signed ? Add->hasNoSignedWrap() : Add->hasNoUnsignedWrap()))
    return nullptr;
  return C;
}

static bool matchUnitStepCountedLoop(Loop *L, UnitStepLoopInfo &Out,
                                     bool ForVersioning = true) {
  BasicBlock *Header = L->getHeader();
  BasicBlock *Pre = L->getLoopPredecessor();
  BasicBlock *Latch = L->getLoopLatch();
  if (!Header || !Pre || !Latch)
    return false;

  // Collect all 32/64-bit unit-step (+1) induction variables in Header.
  Out.UnitIVs.clear();
  for (PHINode &PN : Header->phis()) {
    if (PN.getNumIncomingValues() != 2 || PN.getBasicBlockIndex(Pre) < 0 ||
        PN.getBasicBlockIndex(Latch) < 0)
      continue;
    if (!PN.getType()->isIntegerTy(32) && !PN.getType()->isIntegerTy(64))
      continue;
    Value *Next = PN.getIncomingValueForBlock(Latch);
    if (matchUnitStepAddOne(Next, &PN))
      Out.UnitIVs.push_back({&PN, PN.getIncomingValueForBlock(Pre)});
  }
  if (Out.UnitIVs.empty())
    return false;

  auto TryMatchCond = [&](ICmpInst *Cmp, unsigned ContinueSuccIdx,
                          bool AllowNext, BasicBlock *ExitCondBB,
                          BasicBlock *BodyEntryBB, BasicBlock *NormalExitBB,
                          bool IsHeaderExit) -> bool {
    auto TryOrder = [&](Value *LHS, Value *RHS,
                        ICmpInst::Predicate Pred) -> bool {
      if (!L->isLoopInvariant(RHS))
        return false;
      ICmpInst::Predicate ContPred =
          ContinueSuccIdx == 1 ? ICmpInst::getInversePredicate(Pred) : Pred;
      if (ContPred != ICmpInst::ICMP_NE && ContPred != ICmpInst::ICMP_SLT &&
          ContPred != ICmpInst::ICMP_ULT && ContPred != ICmpInst::ICMP_SLE &&
          ContPred != ICmpInst::ICMP_ULE)
        return false;
      for (const auto &Entry : Out.UnitIVs) {
        PHINode *IV = Entry.first;
        Value *Init = Entry.second;
        if (IV->getType() != RHS->getType())
          continue;
        if (AllowNext && IV->getIncomingValueForBlock(Latch) == LHS) {
          Out.LatchIV = IV;
          Out.LatchInit = Init;
          Out.LatchLimit = RHS;
          Out.ExitCondBlock = ExitCondBB;
          Out.BodyEntry = BodyEntryBB;
          Out.NormalExit = NormalExitBB;
          Out.ContinuePred = ContPred;
          Out.ComparesNext = true;
          Out.IsHeaderExit = IsHeaderExit;
          return true;
        }
        // Direct elimination can use an existing checked offset guard.
        // Versioning would need to reproduce its arithmetic on entry.
        const APInt *Offset = nullptr;
        if (!ForVersioning && IsHeaderExit &&
            (ContPred == ICmpInst::ICMP_SLT || ContPred == ICmpInst::ICMP_ULT))
          Offset = checkedOffset(LHS, IV, ContPred == ICmpInst::ICMP_SLT);
        if (IV == LHS || Offset) {
          Out.HeaderOffset = Offset;
          Out.LatchIV = IV;
          Out.LatchInit = Init;
          Out.LatchLimit = RHS;
          Out.ExitCondBlock = ExitCondBB;
          Out.BodyEntry = BodyEntryBB;
          Out.NormalExit = NormalExitBB;
          Out.ContinuePred = ContPred;
          Out.ComparesNext = false;
          Out.IsHeaderExit = IsHeaderExit;
          return true;
        }
      }
      return false;
    };
    if (TryOrder(Cmp->getOperand(0), Cmp->getOperand(1), Cmp->getPredicate()))
      return true;
    return TryOrder(Cmp->getOperand(1), Cmp->getOperand(0),
                    ICmpInst::getSwappedPredicate(Cmp->getPredicate()));
  };

  // Pattern 1: Rotated loop (conditional branch in Latch).
  if (auto *LatchBr = dyn_cast<CondBrInst>(Latch->getTerminator())) {
    if (L->isLoopExiting(Latch)) {
      unsigned BackedgeIdx =
          LatchBr->getSuccessor(0) == Header
              ? 0
              : (LatchBr->getSuccessor(1) == Header ? 1 : 2);
      if (BackedgeIdx != 2) {
        BasicBlock *NormalExit = LatchBr->getSuccessor(1 - BackedgeIdx);
        auto *LatchCmp = dyn_cast<ICmpInst>(LatchBr->getCondition());
        if (!L->contains(NormalExit) && !NormalExit->isEHPad() && LatchCmp &&
            LatchCmp->getParent() == Latch &&
            TryMatchCond(LatchCmp, BackedgeIdx, /*AllowNext=*/true, Latch,
                         Header, NormalExit, /*IsHeaderExit=*/false))
          return true;
      }
    }
  }

  // Pattern 2: Unrotated loop (conditional exit in Header, unconditional
  // backedge from Latch to Header).
  if (auto *LatchUncond = dyn_cast<UncondBrInst>(Latch->getTerminator())) {
    if (LatchUncond->getSuccessor() == Header) {
      if (auto *HeaderBr = dyn_cast<CondBrInst>(Header->getTerminator())) {
        BasicBlock *S0 = HeaderBr->getSuccessor(0);
        BasicBlock *S1 = HeaderBr->getSuccessor(1);
        bool S0In = L->contains(S0);
        bool S1In = L->contains(S1);
        if (S0In != S1In) {
          unsigned BodyIdx = S0In ? 0 : 1;
          BasicBlock *BodyEntry = BodyIdx == 0 ? S0 : S1;
          BasicBlock *NormalExit = BodyIdx == 0 ? S1 : S0;
          auto *HeaderCmp = dyn_cast<ICmpInst>(HeaderBr->getCondition());
          if (!NormalExit->isEHPad() && HeaderCmp &&
              HeaderCmp->getParent() == Header) {
            // Only versioning duplicates the header test before its original
            // position and therefore needs a side-effect-free header.
            bool HeaderPure = true;
            for (Instruction &I : *Header) {
              if (isa<PHINode>(I) || &I == HeaderCmp || &I == HeaderBr ||
                  isa<DbgInfoIntrinsic>(I))
                continue;
              HeaderPure = false;
              break;
            }
            if ((!ForVersioning || HeaderPure) &&
                TryMatchCond(HeaderCmp, BodyIdx, /*AllowNext=*/false, Header,
                             BodyEntry, NormalExit, /*IsHeaderExit=*/true))
              return true;
          }
        }
      }
    }
  }
  return false;
}

// Prove an upper bound on the entry edge only. A test in the loop body or
// on one arm of a diamond is not a precondition of the first iteration.
static bool impliesOnEntry(Loop &L, ICmpInst::Predicate P, Value *A, Value *B,
                           const DataLayout &DL) {
  BasicBlock *Pred = L.getLoopPredecessor();
  if (auto *Br = dyn_cast<CondBrInst>(Pred->getTerminator())) {
    if (Br->getSuccessor(0) == Br->getSuccessor(1))
      return false;
    return isImpliedCondition(Br->getCondition(), P, A, B, DL,
                              Br->getSuccessor(0) == L.getHeader()) == true;
  }
  return L.getLoopPreheader() &&
         isImpliedByDomCondition(P, A, B, Pred->getTerminator(), DL) == true;
}

// For a strict unit-step loop starting at zero, the body executes with
// 0 <= IV < Limit. Even an unflagged increment cannot wrap: IV is strictly
// below the largest representable value. Signed bounds therefore also
// justify the unsigned comparisons used by inlined subscripts.
static bool provesIndexBound(Loop &L, const UnitStepLoopInfo &Info, Value *Idx,
                             Value *Len, ICmpInst::Predicate P,
                             const DataLayout &DL) {
  bool Signed = Info.ContinuePred == ICmpInst::ICMP_SLT;
  if (P != ICmpInst::ICMP_ULT && !(Signed && P == ICmpInst::ICMP_SLT))
    return false;
  Value *Limit = Info.LatchLimit;
  if (!L.isLoopInvariant(Len) || isa<UndefValue>(Len) ||
      Len->getType() != Limit->getType())
    return false;
  if (Idx == Info.LatchIV)
    return Limit == Len ||
           impliesOnEntry(L, Signed ? ICmpInst::ICMP_SLE : ICmpInst::ICMP_ULE,
                          Limit, Len, DL);

  const APInt *C = checkedOffset(Idx, Info.LatchIV, Signed);
  if (!C)
    return false;
  // IV + K < Len also proves IV + C < Len for 0 <= C <= K.
  if (Info.HeaderOffset && Limit == Len)
    return C->ule(*Info.HeaderOffset);

  // IV < Len - K requires a non-wrapping subtraction in the same domain.
  auto *End = dyn_cast<OverflowingBinaryOperator>(Limit);
  if (!End || !(Signed ? End->hasNoSignedWrap() : End->hasNoUnsignedWrap()))
    return false;
  using namespace PatternMatch;
  const APInt *K;
  if (match(Limit, m_Sub(m_Specific(Len), m_APInt(K))))
    return !K->isNegative() && C->ule(*K);
  // InstCombine canonicalizes signed subtraction to addition of -K.
  return Signed && match(Limit, m_Add(m_Specific(Len), m_APInt(K))) &&
         K->isNegative() && C->ule(-*K);
}

// Discharge statically proven checks before paying for versioning. Do not
// speculate length loads or move any overflow/exception edges.
static bool eliminateCountedLoopChecks(Function &F, LoopInfo &LI,
                                       DominatorTree &DT) {
  if (!F.hasCangjieGC())
    return false;
  const DataLayout &DL = F.getDataLayout();
  SmallVector<std::pair<CondBrInst *, bool>, 8> Fold;
  for (Loop *L : LI.getLoopsInPreorder()) {
    UnitStepLoopInfo Info;
    if (!matchUnitStepCountedLoop(L, Info, /*ForVersioning=*/false) ||
        !PatternMatch::match(Info.LatchInit, PatternMatch::m_Zero()) ||
        (Info.ContinuePred != ICmpInst::ICMP_SLT &&
         Info.ContinuePred != ICmpInst::ICMP_ULT) ||
        isa<UndefValue>(Info.LatchLimit))
      continue;
    // A rotated loop executes its first iteration unconditionally.
    if (!Info.IsHeaderExit &&
        (!Info.ComparesNext ||
         !impliesOnEntry(*L, Info.ContinuePred, Info.LatchInit,
                         Info.LatchLimit, DL)))
      continue;
    for (BasicBlock *BB : L->blocks()) {
      if (BB == Info.ExitCondBlock || LI.getLoopFor(BB) != L)
        continue;
      auto *Br = dyn_cast<CondBrInst>(BB->getTerminator());
      if (!Br || L->contains(Br->getSuccessor(0)) ==
                     L->contains(Br->getSuccessor(1)))
        continue;
      bool Stay = L->contains(Br->getSuccessor(0));
      auto *Cmp = dyn_cast<ICmpInst>(Br->getCondition());
      BasicBlock *Exit = Br->getSuccessor(Stay ? 1 : 0);
      if (!Cmp || !isa<UnreachableInst>(Exit->getTerminator()))
        continue;
      auto P = Stay ? Cmp->getPredicate() : Cmp->getInversePredicate();
      Value *A = Cmp->getOperand(0), *B = Cmp->getOperand(1);
      if (provesIndexBound(*L, Info, A, B, P, DL) ||
          provesIndexBound(*L, Info, B, A, ICmpInst::getSwappedPredicate(P), DL))
        Fold.emplace_back(Br, Stay);
    }
  }
  if (Fold.empty())
    return false;
  for (auto [Br, Stay] : Fold) {
    Value *Cond = Br->getCondition();
    Br->setCondition(ConstantInt::getBool(F.getContext(), Stay));
    ConstantFoldTerminator(Br->getParent());
    RecursivelyDeleteTriviallyDeadInstructions(Cond);
  }
  removeDeadBlocks(F, nullptr);
  DT.recalculate(F);
  LI.releaseMemory();
  LI.analyze(DT);
  return true;
}

static bool hasAddrSpaceCastOrEscapeUse(const AllocaInst *AI) {
  SmallVector<const Value *, 8> Worklist{AI};
  SmallPtrSet<const Value *, 16> Visited;
  while (!Worklist.empty()) {
    const Value *V = Worklist.pop_back_val();
    if (!Visited.insert(V).second)
      continue;
    for (const User *U : V->users()) {
      if (isa<LoadInst>(U))
        continue;
      if (const auto *SI = dyn_cast<StoreInst>(U)) {
        if (SI->getPointerOperand() == V)
          continue;
        return true;
      }
      if (isa<GetElementPtrInst>(U) || isa<BitCastInst>(U)) {
        Worklist.push_back(U);
        continue;
      }
      if (const auto *II = dyn_cast<IntrinsicInst>(U)) {
        if (II->isLifetimeStartOrEnd() ||
            II->getIntrinsicID() == Intrinsic::memset ||
            II->getIntrinsicID() == Intrinsic::cj_memset)
          continue;
      }
      return true;
    }
  }
  return false;
}

static bool isLoopInvariantAddrChain(const Value *Ptr, const Loop *L,
                                     unsigned Depth = 0) {
  if (Depth > 6)
    return false;
  if (L->isLoopInvariant(const_cast<Value *>(Ptr)))
    return true;
  if (const auto *GEP = dyn_cast<GetElementPtrInst>(Ptr)) {
    if (!isLoopInvariantAddrChain(GEP->getPointerOperand(), L, Depth + 1))
      return false;
    for (const Value *Idx : GEP->indices())
      if (!L->isLoopInvariant(const_cast<Value *>(Idx)))
        return false;
    return true;
  }
  if (const auto *BC = dyn_cast<BitCastInst>(Ptr))
    return isLoopInvariantAddrChain(BC->getOperand(0), L, Depth + 1);
  return false;
}

static Value *cloneInvariantAddrChain(Value *Ptr, const Loop *L,
                                      IRBuilder<> &B) {
  if (L->isLoopInvariant(Ptr))
    return Ptr;
  if (auto *GEP = dyn_cast<GetElementPtrInst>(Ptr)) {
    Value *Base = cloneInvariantAddrChain(GEP->getPointerOperand(), L, B);
    SmallVector<Value *, 4> Idxs(GEP->indices());
    // The original no-wrap guarantees need not hold on speculative paths.
    return B.CreateGEP(GEP->getSourceElementType(), Base, Idxs,
                       GEP->getName() + ".bc.hoist");
  }
  if (auto *BC = dyn_cast<BitCastInst>(Ptr)) {
    Value *Src = cloneInvariantAddrChain(BC->getOperand(0), L, B);
    return B.CreateBitCast(Src, BC->getType(), BC->getName() + ".bc.hoist");
  }
  llvm_unreachable("unexpected non-invariant address chain");
}

static bool isBoundLoadInvariantInLoop(LoadInst *LI, const Loop *L,
                                       AAResults *AA) {
  if (!LI->isSimple())
    return false;
  if (!isLoopInvariantAddrChain(LI->getPointerOperand(), L))
    return false;
  MemoryLocation Loc = MemoryLocation::get(LI);
  const Value *LoadBase = getUnderlyingObject(LI->getPointerOperand());
  for (BasicBlock *BB : L->blocks()) {
    for (Instruction &I : *BB) {
      if (!I.mayWriteToMemory())
        continue;
      if (auto *CB = dyn_cast<CallBase>(&I)) {
        if (CB->onlyReadsMemory() || CB->doesNotAccessMemory())
          continue;
        return false;
      }
      // A readonly argument can still alias a store through another path.
      if (auto *SI = dyn_cast<StoreInst>(&I)) {
        const Value *StoreBase = getUnderlyingObject(SI->getPointerOperand());
        if (const auto *AI = dyn_cast<AllocaInst>(StoreBase)) {
          if (AI != LoadBase &&
              (LI->getPointerAddressSpace() == 1 || isa<Argument>(LoadBase) ||
               isa<AllocaInst>(LoadBase)) &&
              !hasAddrSpaceCastOrEscapeUse(AI))
            continue;
        }
      }
      if (AA && !isModSet(AA->getModRefInfo(&I, Loc)))
        continue;
      return false;
    }
  }
  return true;
}

static Value *cloneHoistedBoundValue(Value *Bound, const Loop *L,
                                     IRBuilder<> &B) {
  if (L->isLoopInvariant(Bound))
    return Bound;
  if (auto *ZE = dyn_cast<ZExtInst>(Bound)) {
    Value *Src = cloneHoistedBoundValue(ZE->getOperand(0), L, B);
    return B.CreateZExt(Src, ZE->getType(), ZE->getName() + ".bc.hoist");
  }
  auto *LI = cast<LoadInst>(Bound);
  Value *Addr = cloneInvariantAddrChain(LI->getPointerOperand(), L, B);
  LoadInst *NewLI = B.CreateAlignedLoad(LI->getType(), Addr, LI->getAlign(),
                                        LI->getName() + ".bc.hoist");
  if (MDNode *RangeMD = LI->getMetadata(LLVMContext::MD_range))
    NewLI->setMetadata(LLVMContext::MD_range, RangeMD);
  return NewLI;
}

static Value *emitBoundsCheckGuard(IRBuilder<> &B, const GuardedBoundsCheck &C,
                                   Value *LenVal) {
  using namespace PatternMatch;
  Type *Ty = LenVal->getType();
  Value *Len =
      isa<ConstantInt>(LenVal) ? LenVal : B.CreateFreeze(LenVal, "bc.len");
  if (C.IndexMax)
    return B.CreateICmpULT(C.IndexMax, Len, "bc.ok");

  Value *LatchInit = isa<ConstantInt>(C.LatchInit)
                         ? C.LatchInit
                         : B.CreateFreeze(C.LatchInit, "bc.linit");
  Value *LatchLimit = isa<ConstantInt>(C.LatchLimit)
                          ? C.LatchLimit
                          : B.CreateFreeze(C.LatchLimit, "bc.llimit");
  Value *Init =
      isa<ConstantInt>(C.Init) ? C.Init : B.CreateFreeze(C.Init, "bc.init");

  // Compute modular starting index BaseInit = Init +/- Offsets (mod 2^W).
  // Addition/subtraction modulo 2^W is associative, so on iteration k the
  // checked index bit-pattern is always (BaseInit + k) mod 2^W.
  Value *BaseInit = Init;
  for (const auto &OffEntry : C.Offsets) {
    Value *Off = isa<ConstantInt>(OffEntry.first)
                     ? OffEntry.first
                     : B.CreateFreeze(OffEntry.first, "bc.off");
    BaseInit = OffEntry.second ? B.CreateSub(BaseInit, Off, "bc.base")
                               : B.CreateAdd(BaseInit, Off, "bc.base");
  }

  // Compute exact backedge count LastOffset = (TripCount - 1) mod 2^W and an
  // optional LoopFiniteOk guard for inclusive SLE/ULE loops.
  Value *One = ConstantInt::get(Ty, 1);
  Value *Zero = ConstantInt::get(Ty, 0);
  Value *LoopFiniteOk = nullptr;
  Value *LastOffset = nullptr;
  if (C.IsHeaderExit) {
    // Caller ensures LoopEntered (LatchInit <ContinuePred> LatchLimit) holds
    // before evaluating this check, so TripCount >= 1.
    Value *Diff = B.CreateSub(LatchLimit, LatchInit, "bc.diff");
    if (C.ContinuePred == ICmpInst::ICMP_SLE ||
        C.ContinuePred == ICmpInst::ICMP_ULE) {
      unsigned BitWidth = Ty->getIntegerBitWidth();
      APInt MaxInt = C.ContinuePred == ICmpInst::ICMP_SLE
                         ? APInt::getSignedMaxValue(BitWidth)
                         : APInt::getMaxValue(BitWidth);
      LoopFiniteOk = B.CreateICmpNE(LatchLimit, ConstantInt::get(Ty, MaxInt),
                                    "bc.finite");
      LastOffset = Diff;
    } else {
      LastOffset = B.CreateSub(Diff, One, "bc.lastoff");
    }
  } else {
    Value *FirstCmpVal =
        C.ComparesNext ? B.CreateAdd(LatchInit, One, "bc.first") : LatchInit;
    Value *RawDiff = B.CreateSub(LatchLimit, FirstCmpVal, "bc.last");
    LastOffset = RawDiff;
    if (C.ContinuePred == ICmpInst::ICMP_SLT ||
        C.ContinuePred == ICmpInst::ICMP_ULT) {
      Value *InRange = B.CreateICmp(C.ContinuePred, FirstCmpVal, LatchLimit);
      LastOffset = B.CreateSelect(InRange, RawDiff, Zero, "bc.lastoff");
    } else if (C.ContinuePred == ICmpInst::ICMP_SLE ||
               C.ContinuePred == ICmpInst::ICMP_ULE) {
      unsigned BitWidth = Ty->getIntegerBitWidth();
      APInt MaxInt = C.ContinuePred == ICmpInst::ICMP_SLE
                         ? APInt::getSignedMaxValue(BitWidth)
                         : APInt::getMaxValue(BitWidth);
      LoopFiniteOk = B.CreateICmpNE(LatchLimit, ConstantInt::get(Ty, MaxInt),
                                    "bc.finite");
      Value *InRange = B.CreateICmp(C.ContinuePred, FirstCmpVal, LatchLimit);
      Value *IncDiff = B.CreateAdd(RawDiff, One, "bc.last.inc");
      LastOffset = B.CreateSelect(InRange, IncDiff, Zero, "bc.lastoff");
    }
  }

  Value *CheckOk = nullptr;
  if (C.CheckPred == ICmpInst::ICMP_ULT || C.CheckPred == ICmpInst::ICMP_NE) {
    // Prove BaseInit + k <u Len for all 0 <= k <= LastOffset without wrap:
    // !uadd.with.overflow(BaseInit, LastOffset).ov && (BaseInit + LastOffset) <u Len.
    if (match(BaseInit, m_Zero())) {
      CheckOk = B.CreateICmpULT(LastOffset, Len, "bc.ok");
    } else {
      Function *UAddOv = Intrinsic::getOrInsertDeclaration(
          B.GetInsertBlock()->getModule(), Intrinsic::uadd_with_overflow, {Ty});
      Value *Pair = B.CreateCall(UAddOv, {BaseInit, LastOffset}, "bc.end.ov");
      Value *End = B.CreateExtractValue(Pair, 0, "bc.end");
      Value *Ov = B.CreateExtractValue(Pair, 1, "bc.ov");
      Value *NoOv = B.CreateNot(Ov, "bc.noov");
      Value *InBounds = B.CreateICmpULT(End, Len, "bc.inbounds");
      CheckOk = B.CreateAnd(NoOv, InBounds, "bc.ok");
    }
  } else if (C.CheckPred == ICmpInst::ICMP_SLT ||
             C.CheckPred == ICmpInst::ICMP_SLE) {
    // Prove BaseInit + k <s/<=s Len for all 0 <= k <= LastOffset without
    // signed wraparound: LastOffset >=s 0 && !sadd.ov && End <s/<=s Len.
    Value *LastNonNeg = B.CreateICmpSGE(LastOffset, Zero, "bc.last.nonneg");
    Function *SAddOv = Intrinsic::getOrInsertDeclaration(
        B.GetInsertBlock()->getModule(), Intrinsic::sadd_with_overflow, {Ty});
    Value *Pair = B.CreateCall(SAddOv, {BaseInit, LastOffset}, "bc.send.ov");
    Value *End = B.CreateExtractValue(Pair, 0, "bc.send");
    Value *Ov = B.CreateExtractValue(Pair, 1, "bc.sov");
    Value *NoOv = B.CreateNot(Ov, "bc.snoov");
    Value *InBounds = B.CreateICmp(C.CheckPred, End, Len, "bc.sinbounds");
    CheckOk = B.CreateAnd(B.CreateAnd(LastNonNeg, NoOv), InBounds, "bc.sok");
  } else if (C.CheckPred == ICmpInst::ICMP_SGE ||
             C.CheckPred == ICmpInst::ICMP_SGT) {
    // Prove BaseInit + k >=s/>s Bound for all 0 <= k <= LastOffset without
    // signed wraparound: BaseInit >=s/>s Bound && LastOffset >=s 0 && !sadd.ov.
    Value *StartOk = B.CreateICmp(C.CheckPred, BaseInit, Len, "bc.start.ok");
    Value *LastNonNeg = B.CreateICmpSGE(LastOffset, Zero, "bc.last.nonneg");
    Function *SAddOv = Intrinsic::getOrInsertDeclaration(
        B.GetInsertBlock()->getModule(), Intrinsic::sadd_with_overflow, {Ty});
    Value *Pair = B.CreateCall(SAddOv, {BaseInit, LastOffset}, "bc.send.ov");
    Value *Ov = B.CreateExtractValue(Pair, 1, "bc.sov");
    Value *NoOv = B.CreateNot(Ov, "bc.snoov");
    CheckOk = B.CreateAnd(B.CreateAnd(StartOk, LastNonNeg), NoOv, "bc.lbok");
  } else {
    llvm_unreachable("unexpected bounds check predicate");
  }

  return LoopFiniteOk ? B.CreateAnd(LoopFiniteOk, CheckOk, "bc.fok") : CheckOk;
}

// Sound loop bounds-check versioning: for small unit-step counted loops (up to
// 2 levels) with cold unreachable-terminated bounds-check exits, emit an
// overflow-safe runtime guard in the preheader and clone a fast-path loop with
// all guarded bounds checks folded away while preserving the untouched original
// loop as the slow-path fallback (exact exception & side-effect semantics).
static bool versionLoopsForBoundsChecks(Function &F, LoopInfo &LI,
                                        DominatorTree &DT,
                                        AAResults *AA = nullptr) {
  if (!EnableCJLoopBCVersion || !F.hasCangjieGC() || F.hasOptSize() ||
      F.hasMinSize())
    return false;

  // Collect candidate loop headers in outer-to-inner BFS order so small 2-level
  // loops (such as fasta generateDna's line loop + symbol search loop) are
  // versioned as a single unit with one preheader guard.
  SmallVector<WeakTrackingVH, 16> CandidateHeaders;
  SmallVector<Loop *, 16> Worklist(LI.begin(), LI.end());
  for (unsigned Idx = 0; Idx < Worklist.size(); ++Idx) {
    Loop *L = Worklist[Idx];
    CandidateHeaders.push_back(L->getHeader());
    for (Loop *SubL : L->getSubLoops())
      Worklist.push_back(SubL);
  }

  bool EverChanged = false;
  for (WeakTrackingVH HeaderVH : CandidateHeaders) {
    auto *Header = dyn_cast_or_null<BasicBlock>(static_cast<Value *>(HeaderVH));
    if (!Header || Header->getParent() != &F)
      continue;
    Loop *L = LI.getLoopFor(Header);
    if (!L || L->getHeader() != Header || isLoopMarkedBCVersioned(L))
      continue;
    if (!L->getLoopPreheader() || !L->getLoopLatch())
      continue;
    if (L->getSubLoops().size() > 1)
      continue;
    Loop *SubL = L->getSubLoops().empty() ? nullptr : L->getSubLoops().front();
    if (SubL && (!SubL->isInnermost() || !SubL->getLoopPreheader() ||
                 !SubL->getLoopLatch()))
      continue;

    // Code-size budget: prevent bloating large loops.
    if (L->getNumBlocks() > CJLoopBCVersionMaxBlocks)
      continue;
    unsigned NumInsts = 0;
    bool Unsafe = false;
    for (BasicBlock *BB : L->blocks()) {
      if (BB->isEHPad() || isa<IndirectBrInst>(BB->getTerminator()) ||
          isa<InvokeInst>(BB->getTerminator())) {
        Unsafe = true;
        break;
      }
      for (Instruction &I : *BB) {
        if (isa<DbgInfoIntrinsic>(I))
          continue;
        if (++NumInsts > CJLoopBCVersionMaxInsts || isa<AllocaInst>(I) ||
            I.getType()->isTokenTy()) {
          Unsafe = true;
          break;
        }
        if (auto *CB = dyn_cast<CallBase>(&I)) {
          if (CB->cannotDuplicate() || CB->isConvergent()) {
            Unsafe = true;
            break;
          }
        }
      }
      if (Unsafe)
        break;
    }
    if (Unsafe)
      continue;

    BasicBlock *Pre = L->getLoopPreheader();
    BasicBlock *Latch = L->getLoopLatch();
    if (!Pre || !Latch)
      continue;

    UnitStepLoopInfo MainInfo;
    if (!matchUnitStepCountedLoop(L, MainInfo))
      continue;
    BasicBlock *ExitCondBlock = MainInfo.ExitCondBlock;
    BasicBlock *NormalExit = MainInfo.NormalExit;

    UnitStepLoopInfo SubInfo;
    bool HasUsableSubLoop = false;
    if (SubL && matchUnitStepCountedLoop(SubL, SubInfo) &&
        !SubInfo.IsHeaderExit && L->isLoopInvariant(SubInfo.LatchInit) &&
        L->isLoopInvariant(SubInfo.LatchLimit))
      HasUsableSubLoop = true;

    // Helper to decompose an affine index `IV`, `IV +/- Inv1`, or
    // `(IV +/- Inv1) +/- Inv2` (including sadd/ssub.with.overflow results)
    // relative to one of LInfo's unit-step induction variables.
    auto MatchAffineIV = [&](Value *Idx, const UnitStepLoopInfo &LInfo,
                             bool IsSub, Value *&OutInit,
                             SmallVectorImpl<std::pair<Value *, bool>> &OutOffs)
        -> bool {
      OutOffs.clear();
      Value *Cur = Idx;
      for (unsigned Step = 0; Step <= 2; ++Step) {
        for (const auto &Entry : LInfo.UnitIVs) {
          PHINode *IV = Entry.first;
          Value *Init = Entry.second;
          if (IV == Cur && IV->getType() == LInfo.LatchIV->getType() &&
              (!IsSub || L->isLoopInvariant(Init))) {
            OutInit = Init;
            std::reverse(OutOffs.begin(), OutOffs.end());
            return true;
          }
        }
        if (Step == 2)
          break;
        Value *A = nullptr, *B = nullptr;
        bool IsSubOp = false;
        if (!matchAddOrSubInst(Cur, A, B, IsSubOp))
          break;
        if (L->isLoopInvariant(B)) {
          OutOffs.push_back({B, IsSubOp});
          Cur = A;
        } else if (!IsSubOp && L->isLoopInvariant(A)) {
          OutOffs.push_back({A, false});
          Cur = B;
        } else {
          break;
        }
      }
      OutOffs.clear();
      return false;
    };

    // Helper to match a bounds-check branch exiting to an unreachable throw
    // block, allowing loop-invariant bounds or hoistable loop-invariant loads
    // (optionally zero-extended, e.g. String UInt32 byte length).
    auto MatchBoundsCheck = [&](CondBrInst *BI,
                                BasicBlock *InSucc, BasicBlock *ThrowSucc,
                                const UnitStepLoopInfo &LInfo,
                                bool IsSub) -> std::optional<GuardedBoundsCheck> {
      auto *Cmp = dyn_cast<ICmpInst>(BI->getCondition());
      if (!Cmp)
        return std::nullopt;
      bool InIsTrue = (BI->getSuccessor(0) == InSucc);
      ICmpInst::Predicate StayPred =
          InIsTrue ? Cmp->getPredicate() : Cmp->getInversePredicate();
      Value *Op0 = Cmp->getOperand(0);
      Value *Op1 = Cmp->getOperand(1);
      auto TryPair = [&](Value *Idx, Value *Bound,
                         ICmpInst::Predicate P) -> std::optional<GuardedBoundsCheck> {
        if (P != ICmpInst::ICMP_ULT && P != ICmpInst::ICMP_NE &&
            P != ICmpInst::ICMP_SLT && P != ICmpInst::ICMP_SLE &&
            P != ICmpInst::ICMP_SGE && P != ICmpInst::ICMP_SGT)
          return std::nullopt;
        if (Idx->getType() != Bound->getType())
          return std::nullopt;

        LoadInst *BoundLoad = nullptr;
        bool NeedsGuardChain = false;
        if (!L->isLoopInvariant(Bound)) {
          // Only hoist loop-internal bounds for the main loop.
          if (IsSub)
            return std::nullopt;
          Value *Inner = Bound;
          if (auto *ZE = dyn_cast<ZExtInst>(Inner))
            Inner = ZE->getOperand(0);
          BoundLoad = dyn_cast<LoadInst>(Inner);
          if (!BoundLoad || !L->contains(BoundLoad->getParent()) ||
              !isBoundLoadInvariantInLoop(BoundLoad, L, AA))
            return std::nullopt;
          if (!isSafeToSpeculativelyExecute(BoundLoad, Pre->getTerminator(),
                                            nullptr, &DT))
            NeedsGuardChain = true;
        }

        GuardedBoundsCheck C;
        if (!MatchAffineIV(Idx, LInfo, IsSub, C.Init, C.Offsets)) {
          // Byte/short table lookups and masked ring offsets need no affine
          // relation to the IV. KnownBits bounds every defined index, even
          // when the index arithmetic wraps. Compare in the index width.
          if (P != ICmpInst::ICMP_ULT || L->isLoopInvariant(Idx) ||
              isa<Constant>(Bound) ||
              !(Idx->getType()->isIntegerTy(32) || Idx->getType()->isIntegerTy(64)))
            return std::nullopt;
          APInt Max = computeKnownBits(Idx, F.getDataLayout()).getMaxValue();
          // Limit cloning to small tables. A loose upper bound would send
          // almost every call down the original loop.
          if (Max.getActiveBits() > 16)
            return std::nullopt;
          C.IndexMax = ConstantInt::get(F.getContext(), Max);
        }
        C.BI = BI;
        C.InLoopSucc = InSucc;
        C.ThrowSucc = ThrowSucc;
        C.Len = Bound;
        C.BoundLoad = BoundLoad;
        C.BoundNeedsGuardChain = NeedsGuardChain;
        C.CheckPred = P;
        C.LatchInit = LInfo.LatchInit;
        C.LatchLimit = LInfo.LatchLimit;
        C.ContinuePred = LInfo.ContinuePred;
        C.ComparesNext = LInfo.ComparesNext;
        C.IsHeaderExit = LInfo.IsHeaderExit;
        return C;
      };
      if (auto C = TryPair(Op0, Op1, StayPred))
        return C;
      return TryPair(Op1, Op0, ICmpInst::getSwappedPredicate(StayPred));
    };

    // Inspect every exiting block of L: matched bounds-check branches to
    // unreachable throw blocks are folded away in FastLoop; other non-EH exits
    // (such as ExitCondBlock -> NormalExit or early break/return exits) are
    // preserved in FastLoop with updated exit PHIs / SSA.
    SmallVector<GuardedBoundsCheck, 4> Checks;
    SmallPtrSet<BasicBlock *, 4> ThrowExits;
    SmallVector<std::pair<BasicBlock *, BasicBlock *>, 4> PreservedExitEdges;
    SmallPtrSet<BasicBlock *, 4> PreservedExitBlocks;
    SmallPtrSet<BasicBlock *, 4> PreservedExitingBlocks;
    PreservedExitEdges.push_back({ExitCondBlock, NormalExit});
    PreservedExitBlocks.insert(NormalExit);
    PreservedExitingBlocks.insert(ExitCondBlock);
    bool CanVersion = true;
    for (BasicBlock *BB : L->blocks()) {
      if (BB == ExitCondBlock)
        continue;
      auto *Term = BB->getTerminator();
      SmallVector<BasicBlock *, 2> OutsideSuccs;
      for (BasicBlock *Succ : successors(BB)) {
        if (!L->contains(Succ))
          OutsideSuccs.push_back(Succ);
      }
      if (OutsideSuccs.empty())
        continue;
      for (BasicBlock *Succ : OutsideSuccs) {
        if (Succ->isEHPad()) {
          CanVersion = false;
          break;
        }
      }
      if (!CanVersion)
        break;
      auto *BI = dyn_cast<CondBrInst>(Term);
      if (BI && OutsideSuccs.size() == 1) {
        BasicBlock *OutsideSucc = OutsideSuccs.front();
        BasicBlock *InSucc =
            BI->getSuccessor(0) == OutsideSucc ? BI->getSuccessor(1)
                                               : BI->getSuccessor(0);
        if (OutsideSucc != NormalExit &&
            isa<UnreachableInst>(OutsideSucc->getTerminator())) {
          bool InSub = (SubL && SubL->contains(BB));
          std::optional<GuardedBoundsCheck> Matched;
          if (InSub) {
            if (HasUsableSubLoop)
              Matched = MatchBoundsCheck(BI, InSucc, OutsideSucc, SubInfo, true);
            if (!Matched)
              Matched = MatchBoundsCheck(BI, InSucc, OutsideSucc, MainInfo, false);
          } else {
            Matched = MatchBoundsCheck(BI, InSucc, OutsideSucc, MainInfo, false);
          }
          if (Matched) {
            Checks.push_back(*Matched);
            ThrowExits.insert(OutsideSucc);
            continue;
          }
        }
      }
      // Preserve non-bounds-check exits (e.g. early break/return).
      for (BasicBlock *Succ : OutsideSuccs) {
        PreservedExitEdges.push_back({BB, Succ});
        PreservedExitBlocks.insert(Succ);
        PreservedExitingBlocks.insert(BB);
      }
    }

    // Verify fault-safety for any check whose hoisted bound load is not
    // unconditionally speculatable: the load must lie on a unique straight-line
    // path from BodyEntry through only unconditional branches and earlier
    // matched bounds checks, without crossing effects or potential faults.
    DenseMap<BasicBlock *, unsigned> CheckIdxByBB;
    for (unsigned i = 0; i < Checks.size(); ++i)
      CheckIdxByBB[Checks[i].BI->getParent()] = i;

    SmallVector<GuardedBoundsCheck, 4> ValidChecks;
    SmallPtrSet<BasicBlock *, 4> ValidThrowExits;
    // Order checks by dominator-tree DFS preorder number (breaking ties by
    // original index) so every dominating block precedes every dominated block
    // under a true strict weak ordering.
    DT.updateDFSNumbers();
    SmallVector<unsigned, 4> Order(Checks.size());
    std::iota(Order.begin(), Order.end(), 0);
    llvm::sort(Order, [&](unsigned A, unsigned B) {
      DomTreeNode *NA = DT.getNode(Checks[A].BI->getParent());
      DomTreeNode *NB = DT.getNode(Checks[B].BI->getParent());
      unsigned DfsA = NA ? NA->getDFSNumIn() : std::numeric_limits<unsigned>::max();
      unsigned DfsB = NB ? NB->getDFSNumIn() : std::numeric_limits<unsigned>::max();
      if (DfsA != DfsB)
        return DfsA < DfsB;
      return A < B;
    });

    SmallPtrSet<const Instruction *, 4> GuardedLoads;
    auto IsSafeAfterEarlierChecks = [&](LoadInst *TargetLI,
                                        const SmallPtrSetImpl<BasicBlock *> &GuardedCheckBBs)
        -> bool {
      BasicBlock *Cur = MainInfo.BodyEntry;
      SmallPtrSet<BasicBlock *, 16> Seen;
      while (Cur && Seen.insert(Cur).second) {
        for (Instruction &I : *Cur) {
          if (&I == TargetLI)
            return true;
          // Branches are validated below. Earlier bound loads already
          // execute in order in the short-circuit guard chain.
          if (I.isTerminator() || isa<PHINode, DbgInfoIntrinsic>(I) ||
              GuardedLoads.contains(&I))
            continue;
          if (I.mayWriteToMemory() || isa<LoadInst>(I) ||
              !isSafeToSpeculativelyExecute(&I))
            return false;
        }
        if (Cur == TargetLI->getParent())
          return false;
        Instruction *Term = Cur->getTerminator();
        if (auto *UB = dyn_cast<UncondBrInst>(Term)) {
          BasicBlock *Next = UB->getSuccessor();
          if (!L->contains(Next) || Next == Header)
            return false;
          Cur = Next;
          continue;
        }
        if (GuardedCheckBBs.contains(Cur)) {
          auto It = CheckIdxByBB.find(Cur);
          if (It != CheckIdxByBB.end()) {
            BasicBlock *Next = Checks[It->second].InLoopSucc;
            if (L->contains(Next) && Next != Header) {
              Cur = Next;
              continue;
            }
          }
        }
        return false;
      }
      return false;
    };

    SmallPtrSet<BasicBlock *, 4> GuardedSoFar;
    for (unsigned Idx : Order) {
      const GuardedBoundsCheck &C = Checks[Idx];
      if (!C.BoundNeedsGuardChain ||
          IsSafeAfterEarlierChecks(C.BoundLoad, GuardedSoFar)) {
        ValidChecks.push_back(C);
        ValidThrowExits.insert(C.ThrowSucc);
        GuardedSoFar.insert(C.BI->getParent());
        if (C.BoundLoad)
          GuardedLoads.insert(C.BoundLoad);
      } else {
        // Keep this unmatched check as a preserved exit in FastLoop.
        PreservedExitEdges.push_back({C.BI->getParent(), C.ThrowSucc});
        PreservedExitBlocks.insert(C.ThrowSucc);
        PreservedExitingBlocks.insert(C.BI->getParent());
      }
    }
    Checks = std::move(ValidChecks);
    ThrowExits = std::move(ValidThrowExits);

    // Do not version if any exit block is both folded and preserved.
    for (BasicBlock *TB : ThrowExits) {
      if (PreservedExitBlocks.contains(TB)) {
        CanVersion = false;
        break;
      }
    }

    if (!CanVersion || Checks.empty())
      continue;

    BasicBlock *GuardEntryBB = Pre;
    BasicBlock *SlowPH =
        SplitBlock(GuardEntryBB, GuardEntryBB->getTerminator(), &DT, &LI,
                   nullptr, Header->getName() + ".bc.slow.ph");

    ValueToValueMapTy VMap;
    SmallVector<BasicBlock *, 16> FastBlocks;
    Loop *FastLoop = cloneLoopWithPreheader(SlowPH, GuardEntryBB, L, VMap,
                                            ".bc.fast", &LI, &DT, FastBlocks);
    remapInstructionsInBlocks(FastBlocks, VMap);
    BasicBlock *FastPH = FastLoop->getLoopPreheader();

    MDBuilder MDB(F.getContext());
    MDNode *HotWeights = MDB.createBranchWeights(2000, 1);
    DebugLoc GuardDL = ExitCondBlock->getTerminator()->getDebugLoc();

    // Build the guard chain starting at GuardEntryBB (replacing its
    // unconditional jump to SlowPH). Every failure jumps to SlowPH; only full
    // success enters FastPH.
    BasicBlock *CurGuardBB = GuardEntryBB;
    CurGuardBB->getTerminator()->eraseFromParent();
    IRBuilder<> B(CurGuardBB);
    B.SetCurrentDebugLocation(GuardDL);

    auto BranchToNextGuard = [&](Value *Cond, const Twine &NextName) {
      BasicBlock *NextBB = BasicBlock::Create(F.getContext(), NextName, &F,
                                              SlowPH);
      B.CreateCondBr(Cond, NextBB, SlowPH, HotWeights);
      CurGuardBB = NextBB;
      B.SetInsertPoint(CurGuardBB);
      B.SetCurrentDebugLocation(GuardDL);
    };

    // For unrotated loops (header exit), verify LoopEntered first so that
    // TripCount >= 1 and any non-speculatable iteration-0 bound loads execute
    // only when the original loop would enter BodyEntry.
    if (MainInfo.IsHeaderExit) {
      Value *LInit = isa<ConstantInt>(MainInfo.LatchInit)
                         ? MainInfo.LatchInit
                         : B.CreateFreeze(MainInfo.LatchInit, "bc.enter.init");
      Value *LLim = isa<ConstantInt>(MainInfo.LatchLimit)
                        ? MainInfo.LatchLimit
                        : B.CreateFreeze(MainInfo.LatchLimit, "bc.enter.lim");
      Value *LoopEntered =
          B.CreateICmp(MainInfo.ContinuePred, LInit, LLim, "bc.entered");
      BranchToNextGuard(LoopEntered, Header->getName() + ".bc.chk");
    }

    Value *AllOk = nullptr;
    for (unsigned i = 0; i < Checks.size(); ++i) {
      const GuardedBoundsCheck &C = Checks[i];
      if (C.BoundNeedsGuardChain && AllOk) {
        BranchToNextGuard(AllOk, Header->getName() + ".bc.chk");
        AllOk = nullptr;
      }
      Value *LenVal =
          C.BoundLoad ? cloneHoistedBoundValue(C.Len, L, B) : C.Len;
      Value *Ok = emitBoundsCheckGuard(B, C, LenVal);
      AllOk = AllOk ? B.CreateAnd(AllOk, Ok, "bc.all.ok") : Ok;
    }
    B.CreateCondBr(AllOk, FastPH, SlowPH, HotWeights);

    // Fold every guarded bounds check inside FastLoop to unconditional
    // in-loop branches, severing all FastLoop -> ThrowSucc edges.
    for (const GuardedBoundsCheck &C : Checks) {
      auto *FastBI = cast<CondBrInst>(VMap[C.BI]);
      auto *FastInSucc = cast<BasicBlock>(VMap[C.InLoopSucc]);
      UncondBrInst::Create(FastInSucc, FastBI->getIterator());
      FastBI->eraseFromParent();
    }

    // Update existing PHIs in all preserved exit blocks for the new edges
    // FastExitingBB -> ExitBB, and rewrite any non-PHI external uses (or PHI
    // uses whose incoming block is outside both L and FastLoop) via SSAUpdater.
    SmallDenseSet<std::pair<BasicBlock *, BasicBlock *>, 8> SeenExitEdges;
    for (const auto &Edge : PreservedExitEdges) {
      if (!SeenExitEdges.insert(Edge).second)
        continue;
      BasicBlock *ExitingBB = Edge.first;
      BasicBlock *ExitBB = Edge.second;
      auto *FastExitingBB = cast<BasicBlock>(VMap[ExitingBB]);
      for (PHINode &PN : ExitBB->phis()) {
        unsigned NumInc = PN.getNumIncomingValues();
        for (unsigned Idx = 0; Idx < NumInc; ++Idx) {
          if (PN.getIncomingBlock(Idx) == ExitingBB) {
            Value *V = PN.getIncomingValue(Idx);
            Value *FastV = VMap.count(V) ? static_cast<Value *>(VMap[V]) : V;
            PN.addIncoming(FastV, FastExitingBB);
          }
        }
      }
    }

    for (BasicBlock *BB : L->blocks()) {
      for (Instruction &Def : *BB) {
        SmallVector<Use *, 8> ExternalUses;
        for (Use &U : Def.uses()) {
          auto *UserI = dyn_cast<Instruction>(U.getUser());
          if (!UserI)
            continue;
          BasicBlock *UserBB = UserI->getParent();
          if (L->contains(UserBB) || FastLoop->contains(UserBB) ||
              ThrowExits.count(UserBB))
            continue;
          if (auto *PN = dyn_cast<PHINode>(UserI)) {
            BasicBlock *IncBB = PN->getIncomingBlock(U);
            if (L->contains(IncBB) || FastLoop->contains(IncBB))
              continue;
          }
          ExternalUses.push_back(&U);
        }
        if (ExternalUses.empty())
          continue;
        SSAUpdater Updater;
        Updater.Initialize(Def.getType(), Def.getName());
        auto *FastDef = cast<Instruction>(VMap[&Def]);
        for (BasicBlock *ExitingBB : PreservedExitingBlocks) {
          if (DT.dominates(Def.getParent(), ExitingBB)) {
            Updater.AddAvailableValue(ExitingBB, &Def);
            Updater.AddAvailableValue(cast<BasicBlock>(VMap[ExitingBB]),
                                      FastDef);
          }
        }
        for (Use *U : ExternalUses)
          Updater.RewriteUse(*U);
      }
    }

    // Mark both loops (and any subloops) so they are never versioned again.
    auto MarkLoopAndSubs = [](Loop *Root) {
      addStringMetadataToLoop(Root, "llvm.loop.cj.bc.versioned", 1);
      for (Loop *Sub : Root->getSubLoops())
        addStringMetadataToLoop(Sub, "llvm.loop.cj.bc.versioned", 1);
    };
    MarkLoopAndSubs(L);
    MarkLoopAndSubs(FastLoop);

    // Refresh DT and LI cleanly for subsequent candidate loops, pruning any
    // blocks made unreachable by folded bounds checks so cloneLoopWithPreheader
    // never inherits stale unreachable PHI predecessors.
    removeDeadBlocks(F, nullptr);
    DT.recalculate(F);
    LI.releaseMemory();
    LI.analyze(DT);
    EverChanged = true;
  }

  return EverChanged;
}

bool CJSimpleRangeAnalysisPass::runImpl(Function &F, LoopInfo &LI,
                                        DominatorTree &DT) {
  if (!EnableCJSimpleRA)
    return false;
  this->LI = &LI;
  bool Changed;
  bool EverChanged = false;
  if (removeDeadBlocks(F, &DT)) {
    EverChanged = true;
    LI.releaseMemory();
    LI.analyze(DT);
  }
  EverChanged |= simplifyBinaryInst(F);
  do {
    Changed = false;
    for (auto &BB : F) // Simplify RangeAnalysis
      Changed |= processBasicBlock(BB);
    EverChanged |= Changed;
  } while (Changed);
  BBValueCRs.clear(); // Must clear it.
  if (EverChanged) {
    removeDeadBlocks(F, nullptr);
    DT.recalculate(F);
    LI.releaseMemory();
    LI.analyze(DT);
  }
  return EverChanged;
}

PreservedAnalyses CJSimpleRangeAnalysisPass::run(Function &F,
                                                 FunctionAnalysisManager &AM) {
  auto &LI = AM.getResult<LoopAnalysis>(F);
  auto &DT = AM.getResult<DominatorTreeAnalysis>(F);
  auto &AA = AM.getResult<AAManager>(F);
  bool Changed = runImpl(F, LI, DT);
  if (EnableCJSimpleRA) {
    Changed |= eliminateCountedLoopChecks(F, LI, DT);
    Changed |= versionLoopsForBoundsChecks(F, LI, DT, &AA);
  }
  if (Changed)
    return PreservedAnalyses::none();
  return PreservedAnalyses::all();
}
