//===- CJIRVerifier.h - Cangjie GC invariant checker ------------*- C++ -*-===//
//
// cj-ir-verify checks the GC invariants that the late Cangjie pipeline relies
// on and that LLVM's own verifier knows nothing about. It is unrelated to
// cj-ir-verifier (Transforms/Scalar/CJIRVerifier.h), which checks the shape of
// freshly generated frontend IR.
//
//===----------------------------------------------------------------------===//

#ifndef CJCJ_CJIRVERIFIER_H
#define CJCJ_CJIRVERIFIER_H

#include "llvm/ADT/StringRef.h"
#include "llvm/IR/PassManager.h"
#include <optional>

namespace cjcj {

/// The pipeline position being verified.
enum class CJIRVerifyStage {
  /// PostStatepoint if the module contains statepoints, else PreStatepoint
  /// without the checks that only hold ahead of cj-barrier-opt.
  Auto,
  /// After cj-scalarize-gc-vectors and before cj-barrier-opt.
  PreStatepoint,
  /// After cj-rewrite-statepoint.
  PostStatepoint,
};

class CJIRVerifierPass : public llvm::PassInfoMixin<CJIRVerifierPass> {
public:
  explicit CJIRVerifierPass(CJIRVerifyStage Stage = CJIRVerifyStage::Auto)
      : Stage(Stage) {}

  llvm::PreservedAnalyses run(llvm::Module &M, llvm::ModuleAnalysisManager &AM);

  /// optnone and opt-bisect must not switch the checks off.
  static bool isRequired() { return true; }

  /// True if the Cangjie pipelines should include this pass: with
  /// -cj-ir-verify-pipeline or CJCJ_VERIFY_IR=1 in the environment.
  static bool isEnabledInPipelines();

  /// Parse "cj-ir-verify", "cj-ir-verify<pre-statepoint>" or
  /// "cj-ir-verify<post-statepoint>".
  static std::optional<CJIRVerifyStage> parsePassName(llvm::StringRef Name);

private:
  CJIRVerifyStage Stage;
};

} // namespace cjcj

#endif // CJCJ_CJIRVERIFIER_H
