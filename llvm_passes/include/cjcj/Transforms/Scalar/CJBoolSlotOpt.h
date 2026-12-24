//===- CJBoolSlotOpt.h - Promote Bool slots of local aggregates -*- C++ -*-===//

#ifndef CJCJ_TRANSFORMS_SCALAR_CJBOOLSLOTOPT_H
#define CJCJ_TRANSFORMS_SCALAR_CJBOOLSLOTOPT_H

#include "llvm/IR/PassManager.h"

namespace llvm {
/// Gives the i1 accesses of a local slot the width of its byte accesses, so
/// that SROA can promote the slot.
struct CJBoolSlotOpt : public PassInfoMixin<CJBoolSlotOpt> {
  PreservedAnalyses run(Function &F, FunctionAnalysisManager &AM) const;
};
} // namespace llvm

#endif // CJCJ_TRANSFORMS_SCALAR_CJBOOLSLOTOPT_H
