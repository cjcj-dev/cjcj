#ifndef CJCJ_LLVM_CJ_THREAD_SANITIZER_H
#define CJCJ_LLVM_CJ_THREAD_SANITIZER_H

#include "llvm/IR/PassManager.h"

namespace cjcj {

/// Instruments the Cangjie managed memory ABI for the Cangjie TSan runtime.
///
/// This pass deliberately stays separate from LLVM's native ThreadSanitizer
/// pass. Managed pointers use address space 1 and their accesses must be sent
/// to the Cangjie runtime hooks. Managed atomics retain their GC barriers
/// and report slot accesses through the same runtime hooks.
class CJThreadSanitizerPass : public llvm::PassInfoMixin<CJThreadSanitizerPass> {
public:
  llvm::PreservedAnalyses run(llvm::Module &, llvm::ModuleAnalysisManager &);
};

} // namespace cjcj

#endif
