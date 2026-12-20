#ifndef LLVM_TRANSFORMS_SCALAR_INSERT_CJ_TBAA_H
#define LLVM_TRANSFORMS_SCALAR_INSERT_CJ_TBAA_H
#include "llvm/IR/PassManager.h"
namespace llvm { struct InsertCJTBAA : PassInfoMixin<InsertCJTBAA> { PreservedAnalyses run(Function &, FunctionAnalysisManager &) const { return PreservedAnalyses::all(); } }; }
#endif
