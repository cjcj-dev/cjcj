#ifndef CJCJ_LLVM_CJ_PASSES_H
#define CJCJ_LLVM_CJ_PASSES_H
#include "llvm/IR/PassManager.h"
namespace llvm {
#define CJCJ_MODULE_PASS(Name) struct Name : PassInfoMixin<Name> { PreservedAnalyses run(Module &, ModuleAnalysisManager &) const { return PreservedAnalyses::all(); } };
CJCJ_MODULE_PASS(CJIRVerifier)
CJCJ_MODULE_PASS(CJFillMetadata)
CJCJ_MODULE_PASS(CJRuntimeLowering)
CJCJ_MODULE_PASS(CJBarrierSplit)
CJCJ_MODULE_PASS(CJBarrierOpt)
CJCJ_MODULE_PASS(ManagedABIGateVerifierPass)
CJCJ_MODULE_PASS(CJWasmRootsPass)
#undef CJCJ_MODULE_PASS
struct InsertCJTBAA : PassInfoMixin<InsertCJTBAA> { PreservedAnalyses run(Function &, FunctionAnalysisManager &) const { return PreservedAnalyses::all(); } };
struct PlaceSafepoints : PassInfoMixin<PlaceSafepoints> { PreservedAnalyses run(Module &, ModuleAnalysisManager &) const; };
struct CJRewriteStatepoint : PassInfoMixin<CJRewriteStatepoint> { PreservedAnalyses run(Module &, ModuleAnalysisManager &) const; };
}
#endif
