//===- CJFinalFieldCSE.h - CSE and LICM for !cj.final fields ----*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//

#ifndef CJCJ_TRANSFORMS_SCALAR_CJFINALFIELDCSE_H
#define CJCJ_TRANSFORMS_SCALAR_CJFINALFIELDCSE_H

#include "llvm/IR/PassManager.h"

namespace llvm {
struct CJFinalFieldCSEPass : PassInfoMixin<CJFinalFieldCSEPass> {
  PreservedAnalyses run(Function &F, FunctionAnalysisManager &AM);
};
} // namespace llvm

#endif // CJCJ_TRANSFORMS_SCALAR_CJFINALFIELDCSE_H
