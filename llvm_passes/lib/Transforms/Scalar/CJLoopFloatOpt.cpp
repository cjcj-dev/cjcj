//===- CJLoopFloatOpt.cpp ---------------------------------------*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// This pass optimizes the scene where a top-level loop only involves
// straightforward floating-point computations.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJLoopFloatOpt.h"

#include "llvm/Analysis/LoopInfo.h"
#include "llvm/Analysis/ScalarEvolution.h"
#include "llvm/Analysis/ScalarEvolutionExpressions.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/InitializePasses.h"
#include "llvm/Transforms/Scalar.h"
#include <cmath>

using namespace llvm;

static double convertToDouble(Value *V) {
  ConstantFP *FPVal = cast<ConstantFP>(V);
  const APFloat &APF = FPVal->getValueAPF();
  return APF.convertToDouble();
}

static int64_t convertToInt64(Value *V) {
  return static_cast<int64_t>(convertToDouble(V));
}

static ConstantInt *getConstIntByDouble(Value *V) {
  // 64: 64bit
  APInt IntVal(64, convertToInt64(V), true);
  return ConstantInt::get(V->getContext(), IntVal);
}

static bool isConstantDouble(Value *V) {
  if (!V->getType()->isDoubleTy()) {
    return false;
  }
  ConstantFP *FPVal = dyn_cast<ConstantFP>(V);
  if (!FPVal) {
    return false;
  }
  const APFloat &APF = FPVal->getValueAPF();
  if (!APF.isFinite()) {
    return false;
  }
  return true;
}

static bool isNoDecimalDouble(Value *V) {
  if (!isConstantDouble(V)) {
    return false;
  }
  ConstantFP *FPVal = cast<ConstantFP>(V);
  const APFloat &APF = FPVal->getValueAPF();
  double doubleVal = APF.convertToDouble();
  if (doubleVal > (double)INT32_MAX || doubleVal < (double)INT32_MIN) {
    return false;
  }
  return APF.isInteger();
}

struct FPConvertCheckChain {
  IntrinsicInst *GetFpState = nullptr;
  BinaryOperator *AndInst = nullptr;
  ICmpInst *CmpInst = nullptr;
  CondBrInst *BRInst = nullptr;
  BasicBlock *NormalBB = nullptr;
  BasicBlock *ExcepBB = nullptr;
};

static bool hasFPConvertCheckTag(const CondBrInst *BR, StringRef Tag) {
  if (!BR)
    return false;
  const MDNode *MD = BR->getMetadata("cj.fp.convert.check");
  if (!MD || MD->getNumOperands() != 1)
    return false;
  auto *S = dyn_cast_or_null<MDString>(MD->getOperand(0).get());
  return S && S->getString() == Tag;
}

static bool matchFPToSICheckChain(Instruction *FPToSI,
                                  FPConvertCheckChain &Out) {
  if (!FPToSI || !FPToSI->getType()->isIntegerTy(64))
    return false;
  BasicBlock *BB = FPToSI->getParent();
  for (User *U : FPToSI->users()) {
    auto *CI = dyn_cast<IntrinsicInst>(U);
    if (!CI || CI->getIntrinsicID() != Intrinsic::cj_get_fp_state ||
        CI->getParent() != BB || !CI->hasOneUse())
      continue;
    auto *AndInst = dyn_cast<BinaryOperator>(*CI->user_begin());
    if (!AndInst || AndInst->getOpcode() != Instruction::And ||
        AndInst->getParent() != BB || !AndInst->hasOneUse())
      continue;
    auto *Mask = dyn_cast<ConstantInt>(AndInst->getOperand(1));
    if (!Mask || !Mask->isOne())
      continue;
    auto *CmpInst = dyn_cast<ICmpInst>(*AndInst->user_begin());
    if (!CmpInst || CmpInst->getParent() != BB || !CmpInst->hasOneUse())
      continue;
    auto *Zero = dyn_cast<ConstantInt>(CmpInst->getOperand(1));
    if (!Zero || !Zero->isZero())
      continue;
    auto *BRInst = dyn_cast<CondBrInst>(*CmpInst->user_begin());
    if (!BRInst || BRInst->getParent() != BB ||
        !hasFPConvertCheckTag(BRInst, "fp.convert.exception"))
      continue;
    if (CmpInst->getPredicate() == ICmpInst::ICMP_EQ) {
      Out.NormalBB = BRInst->getSuccessor(0);
      Out.ExcepBB = BRInst->getSuccessor(1);
    } else if (CmpInst->getPredicate() == ICmpInst::ICMP_NE) {
      Out.NormalBB = BRInst->getSuccessor(1);
      Out.ExcepBB = BRInst->getSuccessor(0);
    } else {
      continue;
    }
    Out.GetFpState = CI;
    Out.AndInst = AndInst;
    Out.CmpInst = CmpInst;
    Out.BRInst = BRInst;
    return true;
  }
  return false;
}

static bool checkFPUse(PHINode *PHI, Loop *L, Value *LatchVal,
                       bool &HasUnsignedSat) {
  bool hasSimpleFloatComputation = false;
  HasUnsignedSat = false;
  SmallPtrSet<BasicBlock *, 4> ExcepBlocks;
  SmallPtrSet<BasicBlock *, 4> BoundCheckBlocks;

  // First collect exception-path blocks anchored by !cj.fp.convert.check
  // chains on FPToSI users of PHI (zero BB-name dependence).
  for (User *U : PHI->users()) {
    auto *Inst = dyn_cast<Instruction>(U);
    if (!Inst || Inst->getOpcode() != Instruction::FPToSI)
      continue;
    FPConvertCheckChain Chain;
    if (!matchFPToSICheckChain(Inst, Chain))
      return false;
    ExcepBlocks.insert(Chain.ExcepBB);
    if (auto *BR0 = dyn_cast<CondBrInst>(Chain.ExcepBB->getTerminator())) {
      if (hasFPConvertCheckTag(BR0, "not.inf.nan")) {
        for (unsigned I = 0; I < 2; ++I) {
          BasicBlock *S1 = BR0->getSuccessor(I);
          auto *BR1 = dyn_cast<CondBrInst>(S1->getTerminator());
          if (!hasFPConvertCheckTag(BR1, "lower.bound.ok"))
            continue;
          BoundCheckBlocks.insert(S1);
          for (unsigned J = 0; J < 2; ++J) {
            BasicBlock *S2 = BR1->getSuccessor(J);
            if (hasFPConvertCheckTag(dyn_cast<CondBrInst>(S2->getTerminator()),
                                     "upper.bound.ok"))
              BoundCheckBlocks.insert(S2);
          }
        }
      }
    }
  }

  for (auto Use : PHI->users()) {
    auto *Inst = dyn_cast<Instruction>(Use);
    if (!Inst) {
      return false;
    }
    if (!L->contains(Inst->getParent())) {
      return false;
    }
    switch (Inst->getOpcode()) {
    case Instruction::Call: {
      auto *CI = dyn_cast<IntrinsicInst>(Inst);
      if (!CI || (CI->getIntrinsicID() != Intrinsic::fptosi_sat &&
                  CI->getIntrinsicID() != Intrinsic::fptoui_sat)) {
        return false;
      }
      // replaceFloatToInt replaces Call users with a scalar i64 PHI.
      if (!CI->getType()->isIntegerTy(64)) {
        return false;
      }
      if (CI->getIntrinsicID() == Intrinsic::fptoui_sat) {
        HasUnsignedSat = true;
      }
      break;
    }
    case Instruction::FPToSI: {
      FPConvertCheckChain Chain;
      if (!matchFPToSICheckChain(Inst, Chain)) {
        return false;
      }
      break;
    }
    case Instruction::BitCast: {
      if (!ExcepBlocks.contains(Inst->getParent())) {
        return false;
      }
      break;
    }
    case Instruction::FCmp: {
      if (!BoundCheckBlocks.contains(Inst->getParent())) {
        return false;
      }
      break;
    }
    case Instruction::FAdd:
    case Instruction::FSub: {
      // First operand must be PHI.
      if (Inst->getOperand(0) != PHI) {
        return false;
      }
      // Only support single fadd or fsub.
      if (Inst != LatchVal) {
        return false;
      }
      // Another operand can be constantFP or selectVal.
      if (auto *SelectI = dyn_cast<SelectInst>(Inst->getOperand(1))) {
        if (!isNoDecimalDouble(SelectI->getTrueValue()) ||
            !isNoDecimalDouble(SelectI->getFalseValue())) {
          return false;
        }
      } else if (isa<ConstantFP>(Inst->getOperand(1))) {
        if (!isNoDecimalDouble(Inst->getOperand(1))) {
          return false;
        }
      } else {
        return false;
      }
      hasSimpleFloatComputation = true;
      break;
    }
    default:
      return false;
    }
  }
  return hasSimpleFloatComputation;
}

static bool checkInt64Bound(unsigned Opcode, double Base, double Num,
                            uint64_t LoopCount, bool RequireNonNegative) {
  if (RequireNonNegative && Base < 0.0) {
    return false;
  }
  double Val = 0;
  if (Opcode == Instruction::FAdd) {
    Val = Base + Num * LoopCount;
  } else {
    Val = Base - Num * LoopCount;
  }
  if (!std::isfinite(Val)) {
    return false;
  }
  if (RequireNonNegative && Val < 0.0) {
    return false;
  }
  // Keep values strictly inside IEEE-754 double exact-integer range (2^53)
  // so i64 arithmetic matches double without overflow or rounding divergence.
  constexpr double MaxExactDoubleInt = 9007199254740992.0; // 2^53
  return Val < MaxExactDoubleInt && Val > -MaxExactDoubleInt;
}

static bool checkIntOverflow(PHINode *PHI, uint64_t LoopCount,
                             Value *InitialVal, bool RequireNonNegative) {
  double Base = convertToDouble(InitialVal);
  for (auto Use : PHI->users()) {
    auto *Inst = cast<Instruction>(Use);
    unsigned Opcode = Inst->getOpcode();
    if (Opcode == Instruction::FAdd || Opcode == Instruction::FSub) {
      auto *SelectI = dyn_cast<SelectInst>(Inst->getOperand(1));
      if (SelectI) {
        double TrueValue = convertToDouble(SelectI->getTrueValue());
        double FalseValue = convertToDouble(SelectI->getFalseValue());
        return checkInt64Bound(Opcode, Base, TrueValue, LoopCount,
                               RequireNonNegative) &&
               checkInt64Bound(Opcode, Base, FalseValue, LoopCount,
                               RequireNonNegative);
      }
      double Val = convertToDouble(Inst->getOperand(1));
      return checkInt64Bound(Opcode, Base, Val, LoopCount, RequireNonNegative);
    }
  }
  return false;
}

static PHINode *replacePHI(PHINode *PHI, Value *InitialVal) {
  ConstantInt *Val = getConstIntByDouble(InitialVal);
  IRBuilder<> Builder(PHI->getParent(), PHI->getParent()->begin());
  Builder.SetCurrentDebugLocation(PHI->getDebugLoc());
  Type *Int64Type = Type::getInt64Ty(PHI->getContext());
  PHINode *NewPHI = Builder.CreatePHI(Int64Type, 2);
  if (isa<ConstantFP>(PHI->getIncomingValue(0))) {
    NewPHI->addIncoming(Val, PHI->getIncomingBlock(0));
  } else {
    NewPHI->addIncoming(Val, PHI->getIncomingBlock(1));
  }
  return NewPHI;
}

static void replaceFloatToInt(PHINode *PHI,
                              SetVector<Instruction *> &RemoveInsts,
                              Value *InitialVal) {
  PHINode *NewPHI = replacePHI(PHI, InitialVal);
  Value *ComputationResult = nullptr;

  for (auto Use : PHI->users()) {
    auto *Inst = cast<Instruction>(Use);
    switch (Inst->getOpcode()) {
    case Instruction::Call:
      RemoveInsts.insert(Inst); // fptosi.sat or fptoui.sat
      Inst->replaceAllUsesWith(NewPHI);
      break;
    case Instruction::FPToSI: {
      FPConvertCheckChain Chain;
      bool Matched = matchFPToSICheckChain(Inst, Chain);
      assert(Matched && "Expected verified FPToSI check chain");
      (void)Matched;
      RemoveInsts.insert(Chain.BRInst);
      RemoveInsts.insert(Chain.CmpInst);
      RemoveInsts.insert(Chain.AndInst);
      RemoveInsts.insert(Chain.GetFpState);
      RemoveInsts.insert(Inst);
      IRBuilder<> Builder(Chain.BRInst);
      Builder.CreateBr(Chain.NormalBB);
      Inst->replaceAllUsesWith(NewPHI);
      break;
    }
    case Instruction::BitCast:
    case Instruction::FCmp:
      // remove later by DCE
      break;
    case Instruction::FAdd:
    case Instruction::FSub: {
      Value *Val = nullptr;
      IRBuilder<> Builder(Inst);
      auto *SelectI = dyn_cast<SelectInst>(Inst->getOperand(1));
      if (SelectI) {
        ConstantInt *TrueValue = getConstIntByDouble(SelectI->getTrueValue());
        ConstantInt *FalseValue = getConstIntByDouble(SelectI->getFalseValue());
        Val = Builder.CreateSelect(SelectI->getCondition(), TrueValue,
                                   FalseValue);
      } else {
        Val = getConstIntByDouble(Inst->getOperand(1));
      }
      if (Inst->getOpcode() == Instruction::FAdd) {
        ComputationResult = Builder.CreateAdd(NewPHI, Val);
      } else {
        ComputationResult = Builder.CreateSub(NewPHI, Val);
      }
      auto *SItoFPInst =
          Builder.CreateSIToFP(ComputationResult, Inst->getType());
      Inst->replaceAllUsesWith(SItoFPInst);
      RemoveInsts.insert(Inst);
      if (SelectI && SelectI->hasOneUse())
        RemoveInsts.insert(SelectI);
      break;
    }
    default:
      assert(false && "Unsupported instr opcode in CJLoopFloatOpt");
      return;
    }
  }
  if (isa<ConstantFP>(PHI->getIncomingValue(0))) {
    NewPHI->addIncoming(ComputationResult, PHI->getIncomingBlock(1));
  } else {
    NewPHI->addIncoming(ComputationResult, PHI->getIncomingBlock(0));
  }
}

static void eraseInsts(SetVector<Instruction *> &RemoveInsts) {
  if (!RemoveInsts.empty()) {
    for (auto *I : RemoveInsts) {
      I->eraseFromParent();
    }
  }
  RemoveInsts.clear();
}

/**
 * Optimize the scene where a top-level loop only involves
 * straightforward floating-point computations without any decimal operations.
 *
 * for example:
 *
 * ## before opt
 * ===========================================================
 * loop.header:
 * %fpVal = phi double [ 1.000000e+00, %preheader ], [ %faddVal, %loop.body ]
 * ...
 * %26 = fptosi double %fpVal to i64
 * %27 = call i64 @llvm.cj.get.fp.state.i64(i64 %26)
 * %28 = and i64 %27, 1
 * %29 = icmp eq i64 %28, 0
 * br i1 %29, label %loop.body, label %fp.convert.exception
 *
 * fp.convert.exception:
 * %30 = bitcast double %fpVal to i64
 *
 * not.inf.nan:
 * %f2i.lt.min = fcmp ogt double %fpVal, 0xC3E0000000000001
 *
 * lower.bound.ok:
 * %f2i.gt.max = fcmp olt double %fpVal, 0x43E0000000000000
 *
 * loop.body:
 * %selectVal = select i1 %icmpeq, double 1.000000e+00, double 2.000000e+00
 * %faddVal = fadd double %fpVal, %selectVal
 * %exitcond.not = icmp eq i64 %25, 3000000
 * br i1 %exitcond.not, label %exit, label %loop.header
 *
 * ## after opt
 * ===========================================================
 * loop.header:
 * %25 = phi i64 [ 1, %preheader ], [ %34, %loop.body ]
 * br label %loop.body
 *
 * loop.body:
 * %33 = select i1 %icmpeq, i64 1, i64 2
 * %34 = add i64 %25, %33
 * %35 = sitofp i64 %34 to double
 * %exitcond.not = icmp eq i64 %26, 3000000
 * br i1 %exitcond.not, label %exit, label %loop.header
 */
bool loopFPComputationOpt(Function &, LoopInfo &LI, ScalarEvolution &SE) {
  bool Changed = false;
  SetVector<Instruction *> RemoveInsts;
  for (Loop *L : LI) {
    if (!L->getSubLoops().empty()) {
      continue;
    }

    const SCEV *MaxTrips = SE.getConstantMaxBackedgeTakenCount(L);
    if (isa<SCEVCouldNotCompute>(MaxTrips)) {
      continue;
    }

    BasicBlock *HeaderBB = L->getHeader();
    for (Instruction &Inst : *HeaderBB) {
      if (auto *PHI = dyn_cast<PHINode>(&Inst)) {
        // 2: only support two coming BB
        if (PHI->getNumIncomingValues() != 2) {
          continue;
        }
        Value *LatchVal = nullptr;
        Value *InitialVal = nullptr;
        BasicBlock *Pred0 = PHI->getIncomingBlock(0);
        BasicBlock *Pred1 = PHI->getIncomingBlock(1);
        // Firstly: match the scene.
        if (isNoDecimalDouble(PHI->getIncomingValue(0)) &&
            !L->contains(Pred0) && L->contains(Pred1)) {
          InitialVal = PHI->getIncomingValue(0);
          LatchVal = PHI->getIncomingValue(1);
        } else if (isNoDecimalDouble(PHI->getIncomingValue(1)) &&
                   !L->contains(Pred1) && L->contains(Pred0)) {
          InitialVal = PHI->getIncomingValue(1);
          LatchVal = PHI->getIncomingValue(0);
        } else {
          continue;
        }

        // sitofp never produces -0.0, so the i64 rewrite cannot represent an
        // induction that starts at -0.0: a zero step (fsub -0.0, 0.0 or
        // fadd -0.0, -0.0) keeps -0.0 in the original loop but yields +0.0
        // after the rewrite. From any other integral start an exact
        // round-to-nearest fadd/fsub never produces -0.0, so rejecting this
        // single start value is sufficient.
        if (cast<ConstantFP>(InitialVal)->getValueAPF().isNegZero()) {
          continue;
        }

        // Check the use of FP.
        bool HasUnsignedSat = false;
        if (!checkFPUse(PHI, L, LatchVal, HasUnsignedSat)) {
          continue;
        }

        // Secondly: check for integer Overflow.
        APInt MaxCount = SE.getUnsignedRange(MaxTrips).getUnsignedMax();
        if (MaxCount.getActiveBits() > 64 ||
            MaxCount.getZExtValue() == UINT64_MAX) {
          continue;
        }
        if (!checkIntOverflow(PHI, MaxCount.getZExtValue() + 1,
                              InitialVal, HasUnsignedSat)) {
          continue;
        }

        // Thirdly: replace the fp instruction.
        replaceFloatToInt(PHI, RemoveInsts, InitialVal);
        Changed = true;
      } else {
        break;
      }
    }
  }
  eraseInsts(RemoveInsts);
  return Changed;
}

PreservedAnalyses CJLoopFloatOpt::run(Function &F,
                                      FunctionAnalysisManager &FAM) const {
  LoopInfo &LI = FAM.getResult<LoopAnalysis>(F);
  ScalarEvolution &SE = FAM.getResult<ScalarEvolutionAnalysis>(F);

  if (loopFPComputationOpt(F, LI, SE))
    return PreservedAnalyses::none();

  return PreservedAnalyses::all();
}
