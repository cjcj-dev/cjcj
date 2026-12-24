#ifndef CJCJ_LLVM_CJ_THREAD_SANITIZER_H
#define CJCJ_LLVM_CJ_THREAD_SANITIZER_H

#include "llvm/IR/PassManager.h"

namespace cjcj {

/// Instruments the Cangjie managed memory ABI for the Cangjie TSan runtime.
///
/// This pass deliberately stays separate from LLVM's native ThreadSanitizer
/// pass. Managed pointers use address space 1 and their accesses must be sent
/// to the Cangjie runtime hooks. Cangjie atomic intrinsics are lowered here so
/// that no target-specific code-generation pass is required.
class CJThreadSanitizerPass : public llvm::PassInfoMixin<CJThreadSanitizerPass> {
public:
  llvm::PreservedAnalyses run(llvm::Module &, llvm::ModuleAnalysisManager &);
};

} // namespace cjcj

#endif
