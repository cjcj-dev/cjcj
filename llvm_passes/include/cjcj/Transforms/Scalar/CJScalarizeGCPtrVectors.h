//===- CJScalarizeGCPtrVectors.h - Expose managed pointer lanes -*- C++ -*-===//

#ifndef CJCJ_TRANSFORMS_SCALAR_CJSCALARIZEGCPTRVECTORS_H
#define CJCJ_TRANSFORMS_SCALAR_CJSCALARIZEGCPTRVECTORS_H

#include "llvm/IR/PassManager.h"

namespace llvm {
struct CJScalarizeGCPtrVectors
    : public RequiredPassInfoMixin<CJScalarizeGCPtrVectors> {
  PreservedAnalyses run(Module &M, ModuleAnalysisManager &) const;
};
} // namespace llvm

#endif
