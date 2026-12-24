//===- CJWideMulOpt.cpp - Recognise 64x64->128 bit products --------------===//
//
// Cangjie has no 128-bit integer, so libraries build the 128-bit product of two
// UInt64 values from four 32-bit partial products. AggressiveInstCombine
// recognises the high half of such a product, but only when nothing else uses
// the cross products. The low half, (x1 * y0 + x0 * y1) << 32 + x0 * y0, does.
//
// That low half equals x * y modulo 2^64. This pass rewrites it and then runs
// AggressiveInstCombine again. If the partial products are still needed
// afterwards, the rewrite only added a multiplication, and it is undone.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJWideMulOpt.h"

#include "llvm/ADT/STLExtras.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/PatternMatch.h"
#include "llvm/IR/ValueHandle.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Transforms/AggressiveInstCombine/AggressiveInstCombine.h"
#include "llvm/Transforms/Utils/Local.h"

using namespace llvm;
using namespace llvm::PatternMatch;

namespace {
struct LowHalf {
  WeakVH Product;
  WeakVH Low;    // x0 * y0
  WeakVH Cross1; // x0 * y1
  WeakVH Cross2; // x1 * y0
};
} // namespace

// Matches ((Cross1 + Cross2) << 32) + Low and finds the factors X and Y. The
// partial products need other users, without them there is no high half.
static bool matchLowHalf(Instruction &I, Value *&X, Value *&Y, Value *&Low,
                         Value *&Cross1, Value *&Cross2) {
  if (!I.getType()->isIntegerTy(64) ||
      !match(&I, m_c_Add(m_Shl(m_Add(m_Value(Cross1), m_Value(Cross2)),
                               m_SpecificInt(32)),
                         m_Value(Low))))
    return false;

  Value *X0, *Y0;
  if (!match(Low, m_Mul(m_Value(X0), m_Value(Y0))) ||
      !match(X0, m_And(m_Value(X), m_SpecificInt(0xffffffff))) ||
      !match(Y0, m_And(m_Value(Y), m_SpecificInt(0xffffffff))))
    return false;

  auto IsCross = [](Value *V, Value *LowPart, Value *Whole) {
    return match(V, m_c_Mul(m_Specific(LowPart),
                            m_LShr(m_Specific(Whole), m_SpecificInt(32))));
  };
  if (!(IsCross(Cross1, X0, Y) && IsCross(Cross2, Y0, X)) &&
      !(IsCross(Cross2, X0, Y) && IsCross(Cross1, Y0, X)))
    return false;
  return !Low->hasOneUse() && !Cross1->hasOneUse() && !Cross2->hasOneUse();
}

PreservedAnalyses CJWideMulOpt::run(Function &F,
                                    FunctionAnalysisManager &AM) const {
  // Elsewhere a 128-bit multiplication is a library call.
  const Triple &TT = F.getParent()->getTargetTriple();
  if (!TT.isX86_64() && !TT.isAArch64())
    return PreservedAnalyses::all();

  // Collect first, so that deleting operands cannot invalidate the traversal.
  // In unreachable code an operand may even follow its user.
  const auto &DT = AM.getResult<DominatorTreeAnalysis>(F);
  SmallVector<Instruction *, 4> Candidates;
  Value *X, *Y, *Low, *Cross1, *Cross2;
  for (BasicBlock &BB : F) {
    if (!DT.isReachableFromEntry(&BB))
      continue;
    for (Instruction &I : BB)
      if (matchLowHalf(I, X, Y, Low, Cross1, Cross2))
        Candidates.push_back(&I);
  }

  SmallVector<LowHalf, 4> Rewritten;
  for (Instruction *I : Candidates) {
    // An earlier rewrite may have replaced a factor or removed a user. It never
    // deletes another candidate: it deletes only the shift, the sum and the
    // partial products with their operands, while X and Y stay in use.
    if (!matchLowHalf(*I, X, Y, Low, Cross1, Cross2))
      continue;
    IRBuilder<> Builder(I);
    Value *Product = Builder.CreateMul(X, Y);
    Product->takeName(I);
    I->replaceAllUsesWith(Product);
    Rewritten.push_back({Product, Low, Cross1, Cross2});
    RecursivelyDeleteTriviallyDeadInstructions(I);
  }
  if (Rewritten.empty())
    return PreservedAnalyses::all();

  PreservedAnalyses PA;
  PA.preserveSet<CFGAnalyses>();
  AM.invalidate(F, PA);
  PA.intersect(AggressiveInstCombinePass().run(F, AM));

  for (LowHalf &L : Rewritten) {
    auto *Product = dyn_cast_or_null<Instruction>(L.Product);
    if (!Product || !L.Low || !L.Cross1 || !L.Cross2)
      continue;
    IRBuilder<> Builder(Product);
    Value *Sum = Builder.CreateAdd(L.Cross1, L.Cross2);
    Value *Restored = Builder.CreateAdd(Builder.CreateShl(Sum, 32), L.Low);
    Restored->takeName(Product);
    Product->replaceAllUsesWith(Restored);
    Product->eraseFromParent();
  }
  return PA;
}
