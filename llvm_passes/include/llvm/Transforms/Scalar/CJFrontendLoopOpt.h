//===- CJFrontendLoopOpt.h - Cangjie loop & string-literal opts -*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// Function passes migrated from the compiler frontend shim into the standard
// Cangjie LLVM optimization pipeline:
//   - CJStringLiteralOptPass: dominator-tree CSE for .cjstring.backing reads
//     and deduplication of dominated read-only string.literal allocas.
//   - CJFrontendLoopOptPass: affine checked-sum loop folding and first-trip
//     peeling of Array<T> backing-read loops.
//
//===----------------------------------------------------------------------===//

#ifndef LLVM_TRANSFORMS_SCALAR_CJFRONTENDLOOPOPT_H
#define LLVM_TRANSFORMS_SCALAR_CJFRONTENDLOOPOPT_H

#include "llvm/IR/PassManager.h"

namespace llvm {

class Function;

class CJStringLiteralOptPass : public PassInfoMixin<CJStringLiteralOptPass> {
public:
  PreservedAnalyses run(Function &F, FunctionAnalysisManager &FAM);
};

class CJFrontendLoopOptPass : public PassInfoMixin<CJFrontendLoopOptPass> {
public:
  PreservedAnalyses run(Function &F, FunctionAnalysisManager &FAM);
};

} // namespace llvm

#endif // LLVM_TRANSFORMS_SCALAR_CJFRONTENDLOOPOPT_H
