#ifndef CJCJ_LLVM_ANALYSIS_CJ_ALIAS_ANALYSIS_H
#define CJCJ_LLVM_ANALYSIS_CJ_ALIAS_ANALYSIS_H
#include "llvm/IR/PassManager.h"
namespace llvm {
struct CJAliasResult {
  bool invalidate(Function &, const PreservedAnalyses &,
                  FunctionAnalysisManager::Invalidator &) { return false; }
};
struct CangjieAA : AnalysisInfoMixin<CangjieAA> {
  using Result = CJAliasResult;
  static inline AnalysisKey Key;
  Result run(Function &, FunctionAnalysisManager &) { return {}; }
};
}
#endif
