#include "llvm/IR/PassManager.h"
#include "llvm/Analysis/CJAliasAnalysis.h"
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
        if (Name == "cangjie-o0") {
          MPM.addPass(CJIRVerifier());
          MPM.addPass(createModuleToFunctionPassAdaptor(InsertCJTBAA()));
          MPM.addPass(CJAllocationSizeCheck());
          MPM.addPass(CJFillMetadata());
          MPM.addPass(CJRuntimeLowering());
          MPM.addPass(CJBarrierSplit());
          MPM.addPass(ManagedABIGateVerifierPass());
          MPM.addPass(PlaceSafepoints());
          MPM.addPass(CJBarrierOpt());
          MPM.addPass(CJRewriteStatepoint());
          MPM.addPass(CJWasmRootsPass());
          return true;
        }
        return false;
      });

  PB.registerPipelineParsingCallback(
      [](StringRef Name, FunctionPassManager &FPM,
         ArrayRef<PassBuilder::PipelineElement>) {
        if (Name == "insert-cj-tbaa") { FPM.addPass(InsertCJTBAA()); return true; }
        return false;
      });
}
} // namespace cjcj

extern "C" LLVM_ATTRIBUTE_WEAK PassPluginLibraryInfo llvmGetPassPluginInfo() {
  return {LLVM_PLUGIN_API_VERSION, "cjcj-llvm-passes", LLVM_VERSION_STRING,
          [](PassBuilder &PB) { cjcj::registerCangjiePasses(PB); }};
}
