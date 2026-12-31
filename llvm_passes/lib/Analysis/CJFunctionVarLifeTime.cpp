//===- CJFunctionVarLifeTime.cpp -
//----------------------------------------------*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===-----------------------------------------------------------------------------------===//
//
// This file provides interface to "Cangjie intra-function variable life time
// analysis" pass.
//
// Through RPO travel CFG to index insrtruction and analysis the def index and
//  the lastes use index for each SSA var.
//===-----------------------------------------------------------------------------------===//

#include "cjcj/Analysis/CJFunctionVarLifeTime.h"

#include "llvm/ADT/PostOrderIterator.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/Instruction.h"
#include "llvm/IR/Instructions.h"

using namespace llvm;

AnalysisKey CJFunctionVarLifeTime::Key;

FunctionVarLifeTimeResult
CJFunctionVarLifeTime::run(Function &F, FunctionAnalysisManager &FAM) {
  FunctionVarLifeTimeResult Res = FunctionVarLifeTimeResult();
  auto &AA = FAM.getResult<AAManager>(F);
  BatchAAResults BatchAA(AA);
  linerByRPOT(F, Res);
  analysisLiveInterval(F, Res, BatchAA, FAM.getResult<LoopAnalysis>(F));
  return Res;
}

void CJFunctionVarLifeTime::linerByRPOT(
    Function &F, FunctionVarLifeTimeResult &LifeTimeResult) {
  BasicBlock *Entry = &F.front();
  ReversePostOrderTraversal<BasicBlock *> RPOT(Entry);
  uint64_t BasicBlockIndex = 0;
  uint64_t InstructionIndex = 0;
  for (BasicBlock *BB : RPOT) {
    LifeTimeResult.BasicBlocksToIndex[BB] = BasicBlockIndex++;
    for (Instruction &Instr : *BB) {
      LifeTimeResult.InstrsToIndex[&Instr] = InstructionIndex++;
    }
  }
}

void CJFunctionVarLifeTime::analysisLiveInterval(
    Function &F, FunctionVarLifeTimeResult &LifeTimeResult,
    BatchAAResults &AA, LoopInfo &LI) {
  auto &Indices = LifeTimeResult.InstrsToIndex;
  // RPO can place a latch (or another path to a latch) after the last
  // textual use. The outermost loop covers all nested backedges, including
  // uses through a cast inside the loop of storage allocated before it.
  DenseMap<const Loop *, uint64_t> LoopEnds;
  for (Loop *L : LI) {
    uint64_t End = 0;
    for (BasicBlock *BB : L->blocks())
      End = std::max(End, Indices.lookup(BB->getTerminator()));
    LoopEnds[L] = End;
  }

  for (auto &Instr : instructions(F)) {
    if (!Instr.getType()->isPointerTy() || !Indices.count(&Instr))
      continue;
    uint64_t LiveStart = Indices.lookup(&Instr);
    uint64_t LiveEnd = LiveStart;
    for (User *U : Instr.users()) {
      auto *Use = dyn_cast<Instruction>(U);
      if (!Use || !Indices.count(Use) ||
          isNoModRef(AA.getModRefInfo(Use, MemoryLocation::getAfter(&Instr))))
        continue;
      // A write through a reused address can clobber another object's data.
      LiveEnd = std::max(LiveEnd, Indices.lookup(Use));
      if (Loop *L = LI.getLoopFor(Use->getParent()))
        LiveEnd = std::max(LiveEnd, LoopEnds.lookup(L->getOutermostLoop()));
    }
    LifeTimeResult.SSAVarToLiveInterval[&Instr] = {LiveStart, LiveEnd};
  }
}
