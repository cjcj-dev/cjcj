#ifndef CJCJ_CJ_ALLOCATION_SIZE_CHECK_H
#define CJCJ_CJ_ALLOCATION_SIZE_CHECK_H
#include "llvm/IR/PassManager.h"
namespace llvm { struct CJAllocationSizeCheck : PassInfoMixin<CJAllocationSizeCheck> { PreservedAnalyses run(Module &, ModuleAnalysisManager &) const; }; }
#endif
