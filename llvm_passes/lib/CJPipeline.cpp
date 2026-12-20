#include "cjcj/llvm/CJPasses.h"
#include "llvm/Analysis/CGSCCPassManager.h"
#include "llvm/IR/PassManager.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/Transforms/IPO/CJPartialEscapeAnalysis.h"
#include "llvm/Transforms/Scalar/CJAnnotationOutline.h"
#include "llvm/Transforms/Scalar/CJBarrierOpt.h"
#include "llvm/Transforms/Scalar/CJBarrierSplit.h"
#include "llvm/Transforms/Scalar/CJDevirtualOpt.h"
#include "llvm/Transforms/Scalar/CJExceptionTailOutline.h"
#include "llvm/Transforms/Scalar/CJFrontendLoopOpt.h"
#include "llvm/Transforms/Scalar/CJGenericIntrinsicOpt.h"
#include "llvm/Transforms/Scalar/CJInsertRemoveLocalFinalizer.h"
#include "llvm/Transforms/Scalar/CJLoopFloatOpt.h"
#include "llvm/Transforms/Scalar/CJObjectReuseOpt.h"
#include "llvm/Transforms/Scalar/CJRSSCE.h"
#include "llvm/Transforms/Scalar/CJRuntimeLowering.h"
#include "llvm/Transforms/Scalar/CJSimpleOpt.h"
#include "llvm/Transforms/Scalar/CJSimpleRangeAnalysis.h"
#include "llvm/Transforms/Scalar/CJSpecificOpt.h"
#include "llvm/Transforms/Scalar/CJAllocationSizeCheck.h"
#include "llvm/Transforms/Scalar/CJFillMetadata.h"
#include "llvm/Transforms/Scalar/CJIRVerifier.h"
#include "llvm/Transforms/Scalar/ManagedABIGateVerifier.h"
#include "llvm/Transforms/Scalar/PlaceSafepoints.h"
#include "llvm/Transforms/Scalar/CJRewriteStatepoint.h"
#include "llvm/Transforms/Scalar/CJWasmRoots.h"
#include "llvm/Transforms/Scalar/InsertCJTBAA.h"
#include "llvm/Transforms/Utils/Mem2Reg.h"

using namespace llvm;

namespace cjcj {
namespace {
template <typename PassT>
void addFunctionPass(ModulePassManager &MPM, PassT Pass) {
  FunctionPassManager FPM;
  FPM.addPass(std::move(Pass));
  MPM.addPass(createModuleToFunctionPassAdaptor(std::move(FPM)));
}

void addCangjieFrontend(ModulePassManager &MPM, OptimizationLevel Level) {
  MPM.addPass(CJAllocationSizeCheck());
  if (Level != OptimizationLevel::O0)
    addFunctionPass(MPM, PromotePass());
  if (Level.getSpeedupLevel() >= 2)
    addFunctionPass(MPM, InsertCJTBAA());
  MPM.addPass(CJFillMetadata());
  if (Level.getSpeedupLevel() >= 2)
    MPM.addPass(CJTypeInfoContext());
}

void addCangjiePre(ModulePassManager &MPM, OptimizationLevel Level) {
  const unsigned Speed = Level.getSpeedupLevel();
  MPM.addPass(CJRuntimeLowering(
      Speed >= 2 ? CJRuntimeLowering::Mode::DeferVTableFunc
                 : CJRuntimeLowering::Mode::LowerAll));
  MPM.addPass(CJBarrierSplit());
  if (Speed >= 2) {
    addFunctionPass(MPM, CJStringLiteralOptPass());
    addFunctionPass(MPM, CJSimpleOpt());
  }
}

void addCangjiePost(ModulePassManager &MPM, OptimizationLevel Level,
                    bool PreLink = false) {
  const unsigned Speed = Level.getSpeedupLevel();
  if (Speed >= 2)
    MPM.addPass(CJRuntimeLowering(CJRuntimeLowering::Mode::OnlyVTableFunc));
  if (!PreLink)
    MPM.addPass(CJExceptionTailOutline());
  if (PreLink)
    return;
  MPM.addPass(ManagedABIGateVerifierPass());
  MPM.addPass(CJSpecificOpt(Speed, Level.isOptimizingForSize()));
  MPM.addPass(CJAnnotationOutline());
  addFunctionPass(MPM, CJInsertRemoveLocalFinalizer());
  MPM.addPass(PlaceSafepoints(Speed > 2 ? 64 : 16));
  MPM.addPass(CJBarrierOpt());
  MPM.addPass(CJRewriteStatepoint(Speed));
  MPM.addPass(CJWasmRootsPass());
}

void addO2Extras(ModulePassManager &MPM) {
  MPM.addPass(createModuleToPostOrderCGSCCPassAdaptor(CJDevirtualOpt()));
  MPM.addPass(
      createModuleToPostOrderCGSCCPassAdaptor(CJPartialEscapeAnalysisPass()));
  addFunctionPass(MPM, CJObjectReuseOpt());
  addFunctionPass(MPM, CJGenericIntrinsicOpt());
  addFunctionPass(MPM, CJSimpleRangeAnalysisPass());
  addFunctionPass(MPM, CJRSSCEPass());
  addFunctionPass(MPM, CJLoopFloatOpt());
  addFunctionPass(MPM, CJFrontendLoopOptPass());
}

void addDefaultCangjiePipeline(ModulePassManager &MPM, PassBuilder &PB,
                              OptimizationLevel Level) {
  addCangjieFrontend(MPM, Level);
  addCangjiePre(MPM, Level);
  MPM.addPass(CJIRVerifier());
  if (Level.getSpeedupLevel() >= 2)
    addO2Extras(MPM);
  MPM.addPass(PB.buildPerModuleDefaultPipeline(Level));
  addCangjiePost(MPM, Level);
}
} // namespace

void registerCangjiePipeline(PassBuilder &PB) {
  PB.registerPipelineParsingCallback(
      [&PB](StringRef Name, ModulePassManager &MPM,
            ArrayRef<PassBuilder::PipelineElement>) {
        if (Name == "cangjie-o0") {
          addDefaultCangjiePipeline(MPM, PB, OptimizationLevel::O0);
          return true;
        }
        if (Name == "cangjie-o2") {
          addDefaultCangjiePipeline(MPM, PB, OptimizationLevel::O2);
          return true;
        }
        if (Name == "cangjie-o3") {
          addDefaultCangjiePipeline(MPM, PB, OptimizationLevel::O3);
          return true;
        }
        if (Name == "cangjie-lto-prelink") {
          addCangjieFrontend(MPM, OptimizationLevel::O2);
          addCangjiePre(MPM, OptimizationLevel::O2);
          MPM.addPass(CJIRVerifier());
          MPM.addPass(PB.buildLTOPreLinkDefaultPipeline(OptimizationLevel::O2));
          addCangjiePost(MPM, OptimizationLevel::O2, true);
          return true;
        }
        if (Name == "cangjie-lto-postlink") {
          MPM.addPass(PB.buildLTODefaultPipeline(OptimizationLevel::O2, nullptr));
          addCangjiePost(MPM, OptimizationLevel::O2);
          return true;
        }
        return false;
      });
}
} // namespace cjcj
