#include "llvm/IR/PassManager.h"
#include "llvm/Analysis/CJAliasAnalysis.h"
#include "llvm/Analysis/CJFunctionVarLifeTime.h"
#include "cjcj/llvm/CJPasses.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/Passes/PassPlugin.h"
#include "llvm/Transforms/Scalar/CJAllocationSizeCheck.h"
#include "llvm/Transforms/Scalar/CJBarrierOpt.h"
#include "llvm/Transforms/Scalar/CJBarrierSplit.h"
#include "llvm/Transforms/Scalar/CJFillMetadata.h"
#include "llvm/Transforms/Scalar/CJGCLiveAnalysis.h"
#include "llvm/Transforms/Scalar/CJIRVerifier.h"
#include "llvm/Transforms/Scalar/CJRewriteStatepoint.h"
#include "llvm/Transforms/Scalar/CJRuntimeLowering.h"
#include "llvm/Transforms/Scalar/CJWasmRoots.h"
#include "llvm/Transforms/Scalar/CJSimpleOpt.h"
#include "llvm/Transforms/Scalar/CJSpecificOpt.h"
#include "llvm/Transforms/Scalar/CJDevirtualOpt.h"
#include "llvm/Transforms/Scalar/CJObjectReuseOpt.h"
#include "llvm/Transforms/Scalar/CJGenericIntrinsicOpt.h"
#include "llvm/Transforms/Scalar/CJSimpleRangeAnalysis.h"
#include "llvm/Transforms/Scalar/CJRSSCE.h"
#include "llvm/Transforms/Scalar/CJFrontendLoopOpt.h"
#include "llvm/Transforms/Scalar/CJLoopFloatOpt.h"
#include "llvm/Transforms/Scalar/CJExceptionTailOutline.h"
#include "llvm/Transforms/Scalar/CJAnnotationOutline.h"
#include "llvm/Transforms/Scalar/CJInsertRemoveLocalFinalizer.h"
#include "llvm/Transforms/IPO/CJPartialEscapeAnalysis.h"
#include "llvm/Transforms/Scalar/InsertCJTBAA.h"
#include "llvm/Transforms/Scalar/ManagedABIGateVerifier.h"
#include "llvm/Transforms/Scalar/PlaceSafepoints.h"
#include "llvm/Transforms/Utils/CJSimpleGraphColoring.h"
#include "llvm/IR/Dominators.h"

using namespace llvm;

namespace {
struct CJGCLiveAnalysisPass : PassInfoMixin<CJGCLiveAnalysisPass> {
  PreservedAnalyses run(Module &M, ModuleAnalysisManager &) {
    for (Function &F : M) {
      if (F.isDeclaration() || F.empty() || F.getGC() != "cangjie")
        continue;
      DominatorTree DT(F);
      GCLiveAnalysis Analysis(F, DT);
      Analysis.computeLiveness();
    }
    return PreservedAnalyses::all();
  }
};

struct CJSimpleGraphColoringPass : PassInfoMixin<CJSimpleGraphColoringPass> {
  PreservedAnalyses run(Module &M, ModuleAnalysisManager &) {
    for (Function &F : M) {
      SmallVector<CallBase *, 4> Calls;
      for (BasicBlock &BB : F)
        for (Instruction &I : BB)
          if (auto *CB = dyn_cast<CallBase>(&I))
            Calls.push_back(CB);
      SmallDenseMap<Value *, FunctionVarLifeTimeResult::LiveInterval, 16> Intervals;
      InstrLiveIntervalConflictGraph Graph(Calls, Intervals);
      SimpleGraphColoring<InstrLiveIntervalConflictGraph *> Coloring(&Graph);
      Coloring.color();
    }
    return PreservedAnalyses::all();
  }
};
} // namespace

namespace cjcj {
void registerCangjiePasses(PassBuilder &PB) {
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
        if (Name == "cj-ir-verifier") { MPM.addPass(CJIRVerifier()); return true; }
        if (Name == "cj-allocation-size-check") { MPM.addPass(CJAllocationSizeCheck()); return true; }
        if (Name == "cj-fill-metadata") { MPM.addPass(CJFillMetadata()); return true; }
        if (Name == "cj-runtime-lowering") { MPM.addPass(CJRuntimeLowering()); return true; }
        if (Name == "cj-barrier-split") { MPM.addPass(CJBarrierSplit()); return true; }
        if (Name == "cj-barrier-opt") { MPM.addPass(CJBarrierOpt()); return true; }
        if (Name == "managed-abi-gate-verifier") { MPM.addPass(ManagedABIGateVerifierPass()); return true; }
        if (Name == "place-safepoints") { MPM.addPass(PlaceSafepoints()); return true; }
        if (Name == "cj-rewrite-statepoint") { MPM.addPass(CJRewriteStatepoint()); return true; }
        if (Name == "cj-wasm-roots") { MPM.addPass(CJWasmRootsPass()); return true; }
        if (Name == "cj-gc-live-analysis") {
          MPM.addPass(CJGCLiveAnalysisPass());
          return true;
        }
        if (Name == "cj-simple-graph-coloring") {
          MPM.addPass(CJSimpleGraphColoringPass());
          return true;
        }
        if (Name == "cj-specific-opt") { MPM.addPass(CJSpecificOpt()); return true; }
        if (Name == "cj-type-info-context") { MPM.addPass(CJTypeInfoContext()); return true; }
        if (Name == "cj-exception-tail-outline") { MPM.addPass(CJExceptionTailOutline()); return true; }
        if (Name == "cj-annotation-outline") { MPM.addPass(CJAnnotationOutline()); return true; }
        if (Name == "cj-partial-escape-analysis") {
          MPM.addPass(createModuleToPostOrderCGSCCPassAdaptor(CJPartialEscapeAnalysisPass()));
          return true;
        }
        return false;
      });

  PB.registerPipelineParsingCallback(
      [](StringRef Name, FunctionPassManager &FPM,
         ArrayRef<PassBuilder::PipelineElement>) {
        if (Name == "insert-cj-tbaa") { FPM.addPass(InsertCJTBAA()); return true; }
        if (Name == "cj-simple-opt") { FPM.addPass(CJSimpleOpt()); return true; }
        if (Name == "cj-object-reuse-opt") { FPM.addPass(CJObjectReuseOpt()); return true; }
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

extern "C" LLVM_ATTRIBUTE_WEAK PassPluginLibraryInfo llvmGetPassPluginInfo() {
  return {LLVM_PLUGIN_API_VERSION, "cjcj-llvm-passes", LLVM_VERSION_STRING,
          [](PassBuilder &PB) { cjcj::registerCangjiePasses(PB); }};
}
