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

#include "llvm/Analysis/DomTreeUpdater.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/IR/PatternMatch.h"
#include "llvm/InitializePasses.h"
#include "llvm/Support/MathExtras.h"
#include "llvm/Transforms/Scalar.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/Local.h"
#include "llvm/Transforms/Utils/LoopUtils.h"
#include "llvm/Transforms/Utils/SSAUpdater.h"
#include "llvm/Transforms/Utils/ValueMapper.h"
#include <cstdint>

using namespace llvm;
static cl::opt<bool> EnableCJSimpleRA("enable-cj-simple-ra", cl::Hidden,
                                      cl::init(true));
static cl::opt<bool> EnableCJLoopBCVersion("enable-cj-loop-bc-version",
                                           cl::Hidden, cl::init(true));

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
Value *CJSimpleRangeAnalysisPass::getFPRangeFromInitValue(
    Value *V, int64_t &Diff, SmallSet<Value *, 8> &Visited) {
  Value *OPLHS;
  if (!Visited.insert(V).second)
    return V;
  if (auto *Phi = dyn_cast<PHINode>(V)) {
    Value *OriginBV = nullptr;
    int64_t OriginDiff = Diff;
    auto *L = LI->getLoopFor(Phi->getParent());
    if (L && L->getHeader() == Phi->getParent())
      return V;
    for (unsigned I = 0, E = Phi->getNumIncomingValues(); I != E; ++I) {
      int64_t TmpDiff = Diff;
      auto *BV =
          getFPRangeFromInitValue(Phi->getIncomingValue(I), TmpDiff, Visited);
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
  ConstantFP *OPConstFP;
  if (match(V, m_FAdd(m_Value(OPLHS), m_ConstantFP(OPConstFP)))) {
    std::pair<bool, int64_t> Parsed = getValidFPConstantInteger(OPConstFP);
    int64_t Next;
    if (Parsed.first && !AddOverflow(Diff, Parsed.second, Next) &&
        Next >= INT32_MIN && Next <= INT32_MAX) {
      Diff = Next;
      return getFPRangeFromInitValue(OPLHS, Diff, Visited);
    }
  }
  if (match(V, m_FSub(m_Value(OPLHS), m_ConstantFP(OPConstFP)))) {
    std::pair<bool, int64_t> Parsed = getValidFPConstantInteger(OPConstFP);
    int64_t Next;
    if (Parsed.first && !SubOverflow(Diff, Parsed.second, Next) &&
        Next >= INT32_MIN && Next <= INT32_MAX) {
      Diff = Next;
      return getFPRangeFromInitValue(OPLHS, Diff, Visited);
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
  if (!BI || !isa<CmpInst>(BI->getCondition()))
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
  SmallMapVector<Instruction *, std::pair<Value *, APInt>, 8> DeadIntInsts;
  SmallMapVector<Instruction *, std::pair<Value *, int64_t>, 8> DeadFPInsts;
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
               BO->getType()->isDoubleTy()) {
      int64_t Diff = 0;
      SmallSet<Value *, 8> Visited;
      Value *V = getFPRangeFromInitValue(&I, Diff, Visited);
      if (V && V != &I && V != BO->getOperand(0))
        DeadFPInsts[&I] = {V, Diff};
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
    Value *Base = ResolveBase(Info.first);
    auto *CV =
        ConstantFP::get(Base->getType(), static_cast<double>(Info.second));
    auto *New = BinaryOperator::Create(Instruction::FAdd, Base, CV, "",
                                       I->getIterator());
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
  Value *LatchInit = nullptr;
  Value *LatchLimit = nullptr;
  ICmpInst::Predicate ContinuePred = ICmpInst::BAD_ICMP_PREDICATE;
  SmallVector<std::pair<PHINode *, Value *>, 4> UnitIVs; // (IV, Init)
};

struct GuardedBoundsCheck {
  CondBrInst *BI = nullptr;
  BasicBlock *InLoopSucc = nullptr;
  BasicBlock *ThrowSucc = nullptr;
  Value *Init = nullptr;
  Value *Len = nullptr;
  Value *LatchInit = nullptr;
  Value *LatchLimit = nullptr;
  ICmpInst::Predicate ContinuePred = ICmpInst::BAD_ICMP_PREDICATE;
};
} // namespace

static bool isLoopMarkedBCVersioned(const Loop *L) {
  for (const Loop *Cur = L; Cur; Cur = Cur->getParentLoop()) {
    if (findOptionMDForLoop(Cur, "llvm.loop.cj.bc.versioned"))
      return true;
  }
  return false;
}

static bool matchUnitStepCountedLoop(Loop *L, UnitStepLoopInfo &Out) {
  using namespace PatternMatch;
  BasicBlock *Header = L->getHeader();
  BasicBlock *Pre = L->getLoopPredecessor();
  BasicBlock *Latch = L->getLoopLatch();
  if (!Header || !Pre || !Latch || !L->isLoopExiting(Latch))
    return false;
  auto *LatchBr = dyn_cast<CondBrInst>(Latch->getTerminator());
  if (!LatchBr)
    return false;
  unsigned BackedgeIdx =
      LatchBr->getSuccessor(0) == Header
          ? 0
          : (LatchBr->getSuccessor(1) == Header ? 1 : 2);
  if (BackedgeIdx == 2)
    return false;
  auto *LatchCmp = dyn_cast<ICmpInst>(LatchBr->getCondition());
  if (!LatchCmp || LatchCmp->getParent() != Latch)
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
    if (match(Next, m_c_Add(m_Specific(&PN), m_One())))
      Out.UnitIVs.push_back({&PN, PN.getIncomingValueForBlock(Pre)});
  }
  if (Out.UnitIVs.empty())
    return false;

  auto TryMatchLatch = [&](Value *LHS, Value *RHS,
                           ICmpInst::Predicate Pred) -> bool {
    if (!L->isLoopInvariant(RHS))
      return false;
    ICmpInst::Predicate ContPred =
        BackedgeIdx == 1 ? ICmpInst::getInversePredicate(Pred) : Pred;
    if (ContPred != ICmpInst::ICMP_NE && ContPred != ICmpInst::ICMP_SLT &&
        ContPred != ICmpInst::ICMP_ULT)
      return false;
    for (const auto &Entry : Out.UnitIVs) {
      PHINode *IV = Entry.first;
      Value *Init = Entry.second;
      if (IV->getIncomingValueForBlock(Latch) == LHS &&
          IV->getType() == RHS->getType()) {
        Out.LatchIV = IV;
        Out.LatchInit = Init;
        Out.LatchLimit = RHS;
        Out.ContinuePred = ContPred;
        return true;
      }
    }
    return false;
  };

  if (TryMatchLatch(LatchCmp->getOperand(0), LatchCmp->getOperand(1),
                    LatchCmp->getPredicate()))
    return true;
  return TryMatchLatch(LatchCmp->getOperand(1), LatchCmp->getOperand(0),
                       ICmpInst::getSwappedPredicate(LatchCmp->getPredicate()));
}

static Value *emitBoundsCheckGuard(IRBuilder<> &B, const GuardedBoundsCheck &C) {
  using namespace PatternMatch;
  Type *Ty = C.Len->getType();
  Value *LatchInit = isa<ConstantInt>(C.LatchInit)
                         ? C.LatchInit
                         : B.CreateFreeze(C.LatchInit, "bc.linit");
  Value *LatchLimit = isa<ConstantInt>(C.LatchLimit)
                          ? C.LatchLimit
                          : B.CreateFreeze(C.LatchLimit, "bc.llimit");
  Value *Init =
      isa<ConstantInt>(C.Init) ? C.Init : B.CreateFreeze(C.Init, "bc.init");
  Value *Len =
      isa<ConstantInt>(C.Len) ? C.Len : B.CreateFreeze(C.Len, "bc.len");

  // Compute exact backedge count LastOffset = (TripCount - 1) mod 2^W.
  // Because matched rotated loops evaluate ContinuePred(LatchIV + 1,
  // LatchLimit) on every iteration without nsw/nuw, test FirstNext =
  // LatchInit + 1 against LatchLimit:
  // - For ICMP_NE: if LatchLimit == LatchInit (full 2^W wrap), RawLast =
  //   LatchLimit - (LatchInit + 1) = UINT_MAX, which unconditionally makes
  //   the guard false (slow path).
  // - For SLT/ULT: if !ContinuePred(FirstNext, LatchLimit), the loop exits
  //   after iteration k = 0 (LastOffset = 0). Otherwise FirstNext < LatchLimit
  //   and increments monotonically to LatchLimit in exactly
  //   LatchLimit - FirstNext backedges — even when LatchInit == INT_MAX (SLT)
  //   or UINT_MAX (ULT) wraps FirstNext to INT_MIN / 0!
  Value *One = ConstantInt::get(Ty, 1);
  Value *Zero = ConstantInt::get(Ty, 0);
  Value *FirstNext = B.CreateAdd(LatchInit, One, "bc.first");
  Value *RawLast = B.CreateSub(LatchLimit, FirstNext, "bc.last");
  Value *LastOffset = RawLast;
  if (C.ContinuePred != ICmpInst::ICMP_NE) {
    Value *InRange = B.CreateICmp(C.ContinuePred, FirstNext, LatchLimit);
    LastOffset = B.CreateSelect(InRange, RawLast, Zero, "bc.lastoff");
  }

  // Prove Init + k <u Len for all 0 <= k <= LastOffset without wrap:
  // !uadd.with.overflow(Init, LastOffset).ov && (Init + LastOffset) <u Len.
  if (match(Init, m_Zero()))
    return B.CreateICmpULT(LastOffset, Len, "bc.ok");

  Function *UAddOv = Intrinsic::getOrInsertDeclaration(
      B.GetInsertBlock()->getModule(), Intrinsic::uadd_with_overflow, {Ty});
  Value *Pair = B.CreateCall(UAddOv, {Init, LastOffset}, "bc.end.ov");
  Value *End = B.CreateExtractValue(Pair, 0, "bc.end");
  Value *Ov = B.CreateExtractValue(Pair, 1, "bc.ov");
  Value *NoOv = B.CreateNot(Ov, "bc.noov");
  Value *InBounds = B.CreateICmpULT(End, Len, "bc.inbounds");
  return B.CreateAnd(NoOv, InBounds, "bc.ok");
}

// Sound loop bounds-check versioning: for small unit-step counted loops (up to
// 2 levels) with cold unreachable-terminated bounds-check exits, emit an
// overflow-safe runtime guard in the preheader and clone a fast-path loop with
// all guarded bounds checks folded away while preserving the untouched original
// loop as the slow-path fallback (exact exception & side-effect semantics).
static bool versionLoopsForBoundsChecks(Function &F, LoopInfo &LI,
                                        DominatorTree &DT) {
  if (!EnableCJLoopBCVersion || !F.hasCangjieGC() || F.hasOptSize() ||
      F.hasMinSize())
    return false;

  // Collect candidate loop headers in outer-to-inner BFS order so small 2-level
  // loops (such as fasta generateDna's line loop + symbol search loop) are
  // versioned as a single unit with one preheader guard.
  SmallVector<BasicBlock *, 16> CandidateHeaders;
  SmallVector<Loop *, 16> Worklist(LI.begin(), LI.end());
  for (unsigned Idx = 0; Idx < Worklist.size(); ++Idx) {
    Loop *L = Worklist[Idx];
    CandidateHeaders.push_back(L->getHeader());
    for (Loop *SubL : L->getSubLoops())
      Worklist.push_back(SubL);
  }

  bool EverChanged = false;
  for (BasicBlock *Header : CandidateHeaders) {
    Loop *L = LI.getLoopFor(Header);
    if (!L || L->getHeader() != Header || isLoopMarkedBCVersioned(L))
      continue;
    if (!L->isLoopSimplifyForm())
      continue;
    if (L->getSubLoops().size() > 1)
      continue;
    Loop *SubL = L->getSubLoops().empty() ? nullptr : L->getSubLoops().front();
    if (SubL && !SubL->isInnermost())
      continue;

    // Tight code-size budget: prevent bloating large loops.
    if (L->getNumBlocks() > 10)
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
        if (++NumInsts > 64 || isa<AllocaInst>(I) || I.getType()->isTokenTy()) {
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
    if (!Pre || !Latch || !L->isLoopExiting(Latch))
      continue;
    auto *LatchBr = dyn_cast<CondBrInst>(Latch->getTerminator());
    if (!LatchBr)
      continue;
    BasicBlock *NormalExit = LatchBr->getSuccessor(0) == Header
                                 ? LatchBr->getSuccessor(1)
                                 : LatchBr->getSuccessor(0);
    if (L->contains(NormalExit) || NormalExit->isEHPad())
      continue;

    UnitStepLoopInfo MainInfo;
    if (!matchUnitStepCountedLoop(L, MainInfo))
      continue;

    UnitStepLoopInfo SubInfo;
    bool HasUsableSubLoop = false;
    if (SubL && matchUnitStepCountedLoop(SubL, SubInfo) &&
        L->isLoopInvariant(SubInfo.LatchInit) &&
        L->isLoopInvariant(SubInfo.LatchLimit))
      HasUsableSubLoop = true;

    // Helper to match a bounds-check branch exiting to an unreachable throw
    // block.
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
      auto TryPair = [&](Value *Idx, Value *Len,
                         ICmpInst::Predicate P) -> std::optional<GuardedBoundsCheck> {
        if (P != ICmpInst::ICMP_ULT && P != ICmpInst::ICMP_NE)
          return std::nullopt;
        if (!L->isLoopInvariant(Len))
          return std::nullopt;
        for (const auto &Entry : LInfo.UnitIVs) {
          PHINode *IV = Entry.first;
          Value *Init = Entry.second;
          if (IV == Idx && IV->getType() == Len->getType() &&
              IV->getType() == LInfo.LatchIV->getType() &&
              (!IsSub || L->isLoopInvariant(Init))) {
            GuardedBoundsCheck C;
            C.BI = BI;
            C.InLoopSucc = InSucc;
            C.ThrowSucc = ThrowSucc;
            C.Init = Init;
            C.Len = Len;
            C.LatchInit = LInfo.LatchInit;
            C.LatchLimit = LInfo.LatchLimit;
            C.ContinuePred = LInfo.ContinuePred;
            return C;
          }
        }
        return std::nullopt;
      };
      if (auto C = TryPair(Op0, Op1, StayPred))
        return C;
      return TryPair(Op1, Op0, ICmpInst::getSwappedPredicate(StayPred));
    };

    // Inspect every exiting block of L: Latch must be the sole exit to
    // NormalExit, and every other exiting edge out of L must be a matched
    // bounds-check branch targeting an unreachable throw block (so FastLoop
    // has zero edges to any throw block and dominance of throw blocks stays
    // strictly inside SlowLoop).
    SmallVector<GuardedBoundsCheck, 4> Checks;
    SmallPtrSet<BasicBlock *, 4> ThrowExits;
    bool CanVersion = true;
    for (BasicBlock *BB : L->blocks()) {
      if (BB == Latch)
        continue;
      auto *Term = BB->getTerminator();
      SmallVector<BasicBlock *, 2> OutsideSuccs;
      for (BasicBlock *Succ : successors(BB)) {
        if (!L->contains(Succ))
          OutsideSuccs.push_back(Succ);
      }
      if (OutsideSuccs.empty())
        continue;
      auto *BI = dyn_cast<CondBrInst>(Term);
      if (!BI || OutsideSuccs.size() != 1) {
        CanVersion = false;
        break;
      }
      BasicBlock *ThrowSucc = OutsideSuccs.front();
      BasicBlock *InSucc =
          BI->getSuccessor(0) == ThrowSucc ? BI->getSuccessor(1)
                                           : BI->getSuccessor(0);
      if (ThrowSucc == NormalExit ||
          !isa<UnreachableInst>(ThrowSucc->getTerminator())) {
        CanVersion = false;
        break;
      }
      bool InSub = (SubL && SubL->contains(BB));
      std::optional<GuardedBoundsCheck> Matched;
      if (InSub) {
        if (HasUsableSubLoop)
          Matched = MatchBoundsCheck(BI, InSucc, ThrowSucc, SubInfo, true);
        if (!Matched)
          Matched = MatchBoundsCheck(BI, InSucc, ThrowSucc, MainInfo, false);
      } else {
        Matched = MatchBoundsCheck(BI, InSucc, ThrowSucc, MainInfo, false);
      }
      if (!Matched) {
        CanVersion = false;
        break;
      }
      Checks.push_back(*Matched);
      ThrowExits.insert(ThrowSucc);
    }

    if (!CanVersion || Checks.empty())
      continue;

    // Emit runtime guard in Pre (GuardBB) before splitting SlowPH.
    BasicBlock *GuardBB = Pre;
    IRBuilder<> B(GuardBB->getTerminator());
    B.SetCurrentDebugLocation(LatchBr->getDebugLoc());
    Value *AllOk = nullptr;
    for (const GuardedBoundsCheck &C : Checks) {
      Value *Ok = emitBoundsCheckGuard(B, C);
      AllOk = AllOk ? B.CreateAnd(AllOk, Ok, "bc.all.ok") : Ok;
    }

    BasicBlock *SlowPH =
        SplitBlock(GuardBB, GuardBB->getTerminator(), &DT, &LI, nullptr,
                   Header->getName() + ".bc.slow.ph");

    ValueToValueMapTy VMap;
    SmallVector<BasicBlock *, 16> FastBlocks;
    Loop *FastLoop = cloneLoopWithPreheader(SlowPH, GuardBB, L, VMap,
                                            ".bc.fast", &LI, &DT, FastBlocks);
    remapInstructionsInBlocks(FastBlocks, VMap);
    BasicBlock *FastPH = FastLoop->getLoopPreheader();
    BasicBlock *FastLatch = cast<BasicBlock>(VMap[Latch]);

    // Branch from GuardBB to FastPH (hot) vs SlowPH (cold fallback).
    Instruction *OrigGuardTerm = GuardBB->getTerminator();
    B.SetInsertPoint(OrigGuardTerm);
    MDBuilder MDB(F.getContext());
    B.CreateCondBr(AllOk, FastPH, SlowPH, MDB.createBranchWeights(2000, 1));
    OrigGuardTerm->eraseFromParent();

    // Fold every guarded bounds check inside FastLoop to unconditional
    // in-loop branches, severing all FastLoop -> ThrowSucc edges.
    for (const GuardedBoundsCheck &C : Checks) {
      auto *FastBI = cast<CondBrInst>(VMap[C.BI]);
      auto *FastInSucc = cast<BasicBlock>(VMap[C.InLoopSucc]);
      UncondBrInst::Create(FastInSucc, FastBI->getIterator());
      FastBI->eraseFromParent();
    }

    // Update existing PHIs in NormalExit for the new edge FastLatch ->
    // NormalExit, and rewrite any non-PHI external uses of values defined in L
    // via SSAUpdater (skipping ThrowExits, which remain strictly dominated by
    // SlowLoop).
    SmallPtrSet<PHINode *, 8> UpdatedExitPhis;
    for (PHINode &PN : NormalExit->phis()) {
      int Idx = PN.getBasicBlockIndex(Latch);
      if (Idx >= 0) {
        Value *V = PN.getIncomingValue(Idx);
        Value *FastV = VMap.count(V) ? static_cast<Value *>(VMap[V]) : V;
        PN.addIncoming(FastV, FastLatch);
        UpdatedExitPhis.insert(&PN);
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
          if (auto *PN = dyn_cast<PHINode>(UserI))
            if (UpdatedExitPhis.count(PN))
              continue;
          ExternalUses.push_back(&U);
        }
        if (ExternalUses.empty())
          continue;
        SSAUpdater Updater;
        Updater.Initialize(Def.getType(), Def.getName());
        Updater.AddAvailableValue(Latch, &Def);
        Updater.AddAvailableValue(FastLatch, cast<Instruction>(VMap[&Def]));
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

    // Refresh DT and LI cleanly for subsequent candidate loops.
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
  EverChanged |= removeDeadBlocks(F, &DT);
  EverChanged |= simplifyBinaryInst(F);
  do {
    Changed = false;
    for (auto &BB : F) // Simplify RangeAnalysis
      Changed |= processBasicBlock(BB);
    EverChanged |= Changed;
  } while (Changed);
  BBValueCRs.clear(); // Must clear it.
  if (EverChanged) {
    DT.recalculate(F);
    LI.releaseMemory();
    LI.analyze(DT);
  }
  EverChanged |= versionLoopsForBoundsChecks(F, LI, DT);
  return EverChanged;
}

PreservedAnalyses CJSimpleRangeAnalysisPass::run(Function &F,
                                                 FunctionAnalysisManager &AM) {
  auto &LI = AM.getResult<LoopAnalysis>(F);
  auto &DT = AM.getResult<DominatorTreeAnalysis>(F);
  bool Changed = runImpl(F, LI, DT);
  if (Changed)
    return PreservedAnalyses::none();
  return PreservedAnalyses::all();
}
