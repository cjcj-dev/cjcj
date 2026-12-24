//===- CJWideMulOpt.h - Recognise 64x64->128 bit products -----*- C++ -*-===//

#ifndef CJCJ_TRANSFORMS_SCALAR_CJWIDEMULOPT_H
#define CJCJ_TRANSFORMS_SCALAR_CJWIDEMULOPT_H

#include "llvm/IR/PassManager.h"

namespace llvm {
/// Replaces a full product that is assembled from 32-bit partial products by
/// one wide multiplication.
struct CJWideMulOpt : public PassInfoMixin<CJWideMulOpt> {
  PreservedAnalyses run(Function &F, FunctionAnalysisManager &AM) const;
};
} // namespace llvm

#endif // CJCJ_TRANSFORMS_SCALAR_CJWIDEMULOPT_H
