//===- CJSimpleRangeAnalysis.h - --------------------------------*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// This file provides interface to "CJ Simple Range Analysis" pass.
//
// This pass implements simple range analysis for integers and floats whose
// values are integers, and optimizes CFG based on the analysis result.
//
//===----------------------------------------------------------------------===//
#ifndef LLVM_TRANSFORMS_SCALAR_CJSIMPLERANGEANALYSIS_H
#define LLVM_TRANSFORMS_SCALAR_CJSIMPLERANGEANALYSIS_H

#include "llvm/ADT/SmallSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/IR/ConstantRange.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/Operator.h"
#include "llvm/IR/PassManager.h"

namespace llvm {
struct CJSimpleRangeAnalysisPass
    : public PassInfoMixin<CJSimpleRangeAnalysisPass> {
  LoopInfo *LI;

  enum ConditionResult : uint64_t { FALSE = 0, TRUE = 1, UNKNOWN = 2 };

  // Record constant range of condition in each BB terminator.
  // pair:
  //  - 0: false branch range
  //  - 1: true branch range
  // Currently, only BBs with a single predecessor are recorded, because of the
  // combinatorial explosion that occurs when there are multiple predecessors
  // and multiple successors.
  // For double base values the ranges are over the half-integer encoding (see
  // getFPEdgeRegion), and TNaN/FNaN record whether NaN may reach each edge.
  struct TermCR {
    ConstantRange TCR;
    ConstantRange FCR;
    bool TNaN = true;
    bool FNaN = true;
    TermCR(ConstantRange T, ConstantRange F, bool TN = true, bool FN = true)
        : TCR(std::move(T)), FCR(std::move(F)), TNaN(TN), FNaN(FN) {}
  };

  // Over-approximation of the values a double base value may hold: encoded
  // non-NaN values in R, plus NaN if MayBeNaN.
  struct FPRegion {
    ConstantRange R;
    bool MayBeNaN;
  };
  DenseMap<BasicBlock *, DenseMap<Value *, TermCR>> BBValueCRs;

  struct ConditionState {
    Value *BV = nullptr;      // base value
    bool IsFP = false;        // true for double FP, false for integer APInt
    APInt Diff = APInt(1, 0); // integer diff from base value at exact width W
    APInt CI = APInt(1, 0);   // integer cmp RHS constant at exact width W
    int64_t FPDiff = 0;       // double FP integer-valued diff
    int64_t FPCI = 0;         // double FP integer-valued cmp RHS
    bool FPViaFAdd = false;   // double FP compared value is not BV itself
    CmpInst::Predicate Pred = CmpInst::Predicate::BAD_ICMP_PREDICATE;
    ConditionResult PredCR = ConditionResult::UNKNOWN;
    BasicBlock *BB = nullptr; // BB to which this condition state belongs
  };

  std::pair<bool, int64_t> getValidFPConstantInteger(Value *V);

  Value *getIntRangeFromInitValue(Value *V, APInt &Diff,
                                  SmallSet<Value *, 8> &Visited);

  Value *getFPRangeFromInitValue(Value *V, int64_t &Diff,
                                 SmallSet<Value *, 8> &Visited,
                                 FastMathFlags *CommonFMF = nullptr);

  ConditionState extractConditionState(CondBrInst *BI, ConditionResult CR,
                                       BasicBlock *BB = nullptr);

  ConditionState findMostRecentConditionBr(BasicBlock *BB, BasicBlock *Succ);

  std::pair<ConstantRange, ConstantRange> getCRs(const ConditionState &Prev,
                                                 const ConditionState &Curr);

  FPRegion getFPEdgeRegion(const ConditionState &CS, bool OnTrueEdge);

  FPRegion getFPPrevRegion(const ConditionState &Prev);

  void rewriteUses(BasicBlock *BB, BasicBlock *NewBB,
                   DenseMap<Instruction *, Instruction *> &InstMapping);

  void createJumpBB(BasicBlock *Pred, BasicBlock *BB, BasicBlock *Succ);

  ConditionResult getConditionResult(const ConditionState &Prev,
                                     const ConditionState &Curr);

  void updateBBValueCRs(BasicBlock *BB,
                        MapVector<BasicBlock *, ConditionState> &PredInfo,
                        ConditionState &CurrCS);

  bool processBasicBlock(BasicBlock &BB);
  bool simplifyBinaryInst(Function &F);
  bool runImpl(Function &F, LoopInfo &LI, DominatorTree &DT);

  PreservedAnalyses run(Function &F, FunctionAnalysisManager &AM);
};
} // namespace llvm

#endif