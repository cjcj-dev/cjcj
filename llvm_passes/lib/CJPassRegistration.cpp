#include "llvm/IR/PassManager.h"
#include "llvm/Transforms/Instrumentation/AddressSanitizer.h"
#include "cjcj/Analysis/CJAliasAnalysis.h"
#include "cjcj/Analysis/CJFunctionVarLifeTime.h"
#include "cjcj/Analysis/ObfConfigAnalysis.h"
#include "cjcj/Transforms/CJCFI/PtrAuthBackwardCFI.h"
#include "cjcj/Transforms/Obfuscator/ControlFlowObfuscator.h"
#include "cjcj/Transforms/Obfuscator/DataObfuscator.h"
#include "cjcj/Transforms/Obfuscator/LayoutObfuscator.h"
#include "cjcj/CJIRVerifier.h"
#include "cjcj/CJPasses.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/Plugins/PassPlugin.h"
#include "cjcj/Transforms/Scalar/CJAllocationSizeCheck.h"
#include "cjcj/Transforms/Scalar/CJBarrierOpt.h"
#include "cjcj/Transforms/Scalar/CJBarrierSplit.h"
#include "cjcj/Transforms/Scalar/CJFillMetadata.h"
#include "cjcj/Transforms/Scalar/CJGCLiveAnalysis.h"
#include "cjcj/Transforms/Scalar/CJIRVerifier.h"
#include "cjcj/Transforms/Scalar/CJRewriteStatepoint.h"
#include "cjcj/Transforms/Scalar/CJScalarizeGCPtrVectors.h"
#include "cjcj/Transforms/Scalar/CJRuntimeLowering.h"
#include "cjcj/Transforms/Scalar/CJWasmRoots.h"
#include "cjcj/Transforms/Scalar/CJBoolSlotOpt.h"
#include "cjcj/Transforms/Scalar/CJWideMulOpt.h"
#include "cjcj/Transforms/Scalar/CJSimpleOpt.h"
#include "cjcj/Transforms/Scalar/CJEndianLoadOpt.h"
#include "cjcj/Transforms/Scalar/CJSpecificOpt.h"
#include "cjcj/Transforms/Scalar/CJFinalFieldCSE.h"
#include "cjcj/Transforms/Scalar/CJDevirtualOpt.h"
#include "cjcj/Transforms/Scalar/CJObjectReuseOpt.h"
#include "cjcj/Transforms/Scalar/CJGenericIntrinsicOpt.h"
#include "cjcj/Transforms/Scalar/CJSimpleRangeAnalysis.h"
#include "cjcj/Transforms/Scalar/CJRSSCE.h"
#include "cjcj/Transforms/Scalar/CJFrontendLoopOpt.h"
#include "cjcj/Transforms/Scalar/CJLoopFloatOpt.h"
#include "cjcj/Transforms/Scalar/CJExceptionTailOutline.h"
#include "cjcj/Transforms/Scalar/CJAnnotationOutline.h"
#include "cjcj/Transforms/Scalar/CJInsertRemoveLocalFinalizer.h"
#include "cjcj/Transforms/IPO/CJPartialEscapeAnalysis.h"
#include "cjcj/Transforms/Scalar/InsertCJTBAA.h"
#include "cjcj/Transforms/Scalar/ManagedABIGateVerifier.h"
#include "cjcj/Transforms/Scalar/PlaceSafepoints.h"
#include "cjcj/Transforms/Instrumentation/CJThreadSanitizer.h"
#include "cjcj/Transforms/Utils/CJSimpleGraphColoring.h"
#include "llvm/IR/Dominators.h"
#include "llvm/Support/CommandLine.h"

using namespace llvm;

cl::opt<bool> EnableCJThreadSanitizer(
    "cj-tsan", cl::init(false), cl::Hidden,
    cl::desc("Enable the Cangjie thread sanitizer pass"));


namespace cjcj {
void registerCangjiePasses(PassBuilder &PB) {
  PB.registerAnalysisRegistrationCallback([](ModuleAnalysisManager &MAM) {
    MAM.registerPass([] { return ObfConfigAnalysis(); });
  });

  PB.registerAnalysisRegistrationCallback([](FunctionAnalysisManager &FAM) {
    FAM.registerPass([] { return CangjieAA(); });
    FAM.registerPass([] { return CJFunctionVarLifeTime(); });
  });

  PB.registerParseAACallback([](StringRef Name, AAManager &AA) {
    if (Name == "cj-alias-analysis") {
      AA.registerFunctionAnalysis<CangjieAA>();
      return true;
    }
    return false;
  });

  PB.registerPipelineParsingCallback(
      [](StringRef Name, ModulePassManager &MPM,
         ArrayRef<PassBuilder::PipelineElement>) {
        if (auto Stage = CJIRVerifierPass::parsePassName(Name)) { MPM.addPass(CJIRVerifierPass(*Stage)); return true; }
        if (Name == "cj-ir-verifier") { MPM.addPass(CJIRVerifier()); return true; }
        if (Name == "cj-allocation-size-check") { MPM.addPass(CJAllocationSizeCheck()); return true; }
        if (Name == "cj-fill-metadata") { MPM.addPass(CJFillMetadata()); return true; }
        if (Name == "cj-runtime-lowering") { MPM.addPass(CJRuntimeLowering()); return true; }
        if (Name == "cj-barrier-split") { MPM.addPass(CJBarrierSplit()); return true; }
        if (Name == "cj-scalarize-gc-vectors") { MPM.addPass(CJScalarizeGCPtrVectors()); return true; }
        if (Name == "cj-barrier-opt") { MPM.addPass(CJBarrierOpt()); return true; }
        if (Name == "managed-abi-gate-verifier") { MPM.addPass(ManagedABIGateVerifierPass()); return true; }
        // LLVM's built-in "place-safepoints" function pass shadows our spelling in
        // opt; "cj-place-safepoints" always selects this module pass.
        if (Name == "place-safepoints" || Name == "cj-place-safepoints") { MPM.addPass(PlaceSafepoints()); return true; }
        if (Name == "cj-rewrite-statepoint") { MPM.addPass(CJRewriteStatepoint()); return true; }
        if (Name == "cj-wasm-roots") { MPM.addPass(CJWasmRootsPass()); return true; }
        if (Name == "cj-wasm-lower-addrspace") { MPM.addPass(CJWasmLowerAddrSpacePass()); return true; }
        if (Name == "cj-tsan") { MPM.addPass(CJThreadSanitizerPass()); return true; }
        if (Name == "asan-module") {
          // Legacy spelling used by the driver; maps to upstream "asan".
          MPM.addPass(AddressSanitizerPass(AddressSanitizerOptions()));
          return true;
        }
        if (Name == "cj-specific-opt") { MPM.addPass(CJSpecificOpt()); return true; }
        if (Name == "cj-specific-opt<O2>") { MPM.addPass(CJSpecificOpt(2)); return true; }
        if (Name == "cj-type-info-context") { MPM.addPass(CJTypeInfoContext()); return true; }
        if (Name == "cj-exception-tail-outline") { MPM.addPass(CJExceptionTailOutline()); return true; }
        if (Name == "cj-annotation-outline") { MPM.addPass(CJAnnotationOutline()); return true; }
        if (Name == "cj-partial-escape-analysis") {
          MPM.addPass(createModuleToPostOrderCGSCCPassAdaptor(CJPartialEscapeAnalysisPass()));
          return true;
        }
        if (Name == "obf-controlflow") { MPM.addPass(ControlFlowObfuscatorPass()); return true; }
        if (Name == "obf-data") { MPM.addPass(DataObfuscatorPass()); return true; }
        if (Name == "obf-layout") { MPM.addPass(LayoutObfuscatorPass()); return true; }
        if (Name == "cj-ptrauth-backward-cfi") { MPM.addPass(PtrAuthBackwardCFIPass()); return true; }
        return false;
      });

  PB.registerPipelineParsingCallback(
      [](StringRef Name, FunctionPassManager &FPM,
         ArrayRef<PassBuilder::PipelineElement>) {
        if (Name == "insert-cj-tbaa") { FPM.addPass(InsertCJTBAA()); return true; }
        if (Name == "cj-bool-slot-opt") { FPM.addPass(CJBoolSlotOpt()); return true; }
        if (Name == "cj-wide-mul-opt") { FPM.addPass(CJWideMulOpt()); return true; }
        if (Name == "cj-simple-opt") { FPM.addPass(CJSimpleOpt()); return true; }
        if (Name == "cj-endian-load-opt") { FPM.addPass(CJEndianLoadOpt()); return true; }
        if (Name == "cj-final-field-cse") { FPM.addPass(CJFinalFieldCSEPass()); return true; }
        if (Name == "cj-object-reuse-opt") { FPM.addPass(CJObjectReuseOpt()); return true; }
        if (Name == "cj-generic-return-opt") { FPM.addPass(CJGenericReturnOpt()); return true; }
        if (Name == "cj-generic-intrinsic-opt") { FPM.addPass(CJGenericIntrinsicOpt()); return true; }
        if (Name == "cj-simple-range-analysis") { FPM.addPass(CJSimpleRangeAnalysisPass()); return true; }
        if (Name == "cj-rssce") { FPM.addPass(CJRSSCEPass()); return true; }
        if (Name == "cj-frontend-loop-opt") { FPM.addPass(CJFrontendLoopOptPass()); return true; }
        if (Name == "cj-string-literal-opt") { FPM.addPass(CJStringLiteralOptPass()); return true; }
        if (Name == "cj-loop-float-opt") { FPM.addPass(CJLoopFloatOpt()); return true; }
        if (Name == "cj-insert-remove-local-finalizer") { FPM.addPass(CJInsertRemoveLocalFinalizer()); return true; }
        return false;
      });

  PB.registerPipelineParsingCallback(
      [](StringRef Name, CGSCCPassManager &CGPM,
         ArrayRef<PassBuilder::PipelineElement>) {
        if (Name == "cj-devirtual-opt") { CGPM.addPass(CJDevirtualOpt()); return true; }
        return false;
      });

  registerCangjiePipeline(PB);
}
} // namespace cjcj
