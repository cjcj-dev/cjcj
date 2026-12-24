//===- CJEndianLoadOpt.h - Little-endian load optimization ------*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// Optimizes little-endian scalar reads in two ways on little-endian targets:
// 1. Inlines a guarded wide-load fast path for declaration-only std.binary
//    readLittleEndian / readBigEndian calls, preserving exact slow-path
//    out-of-bounds exceptions and unwind edges.
// 2. Combines contiguous little-endian byte/subword load trees (including
//    balanced and nested OR/ADD trees) within a basic block into a single wide
//    load when target alignment/legality and alias analysis prove it safe.
//
//===----------------------------------------------------------------------===//

#ifndef CJCJ_TRANSFORMS_SCALAR_CJENDIANLOADOPT_H
#define CJCJ_TRANSFORMS_SCALAR_CJENDIANLOADOPT_H

#include "llvm/IR/PassManager.h"

namespace llvm {
class Function;

struct CJEndianLoadOpt : public PassInfoMixin<CJEndianLoadOpt> {
  PreservedAnalyses run(Function &F, FunctionAnalysisManager &AM) const;
};
} // namespace llvm

#endif // CJCJ_TRANSFORMS_SCALAR_CJENDIANLOADOPT_H
