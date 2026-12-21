#include "cjcj/CJPasses.h"
#include "cjcj/Transforms/Scalar/PlaceSafepoints.h"
#include "cjcj/Transforms/Instrumentation/CJThreadSanitizer.h"
#include "llvm/Analysis/CGSCCPassManager.h"
#include "llvm/IR/PassManager.h"
#include "llvm/Passes/PassBuilder.h"
#include "cjcj/Transforms/IPO/CJPartialEscapeAnalysis.h"
#include "cjcj/Transforms/Scalar/CJAnnotationOutline.h"
#include "cjcj/Transforms/Scalar/CJBarrierOpt.h"
#include "cjcj/Transforms/Scalar/CJBarrierSplit.h"
#include "cjcj/Transforms/Scalar/CJDevirtualOpt.h"
#include "cjcj/Transforms/Scalar/CJExceptionTailOutline.h"
#include "cjcj/Transforms/Scalar/CJFrontendLoopOpt.h"
#include "cjcj/Transforms/Scalar/CJGenericIntrinsicOpt.h"
#include "cjcj/Transforms/Scalar/CJInsertRemoveLocalFinalizer.h"
#include "cjcj/Transforms/Scalar/CJLoopFloatOpt.h"
#include "cjcj/Transforms/Scalar/CJObjectReuseOpt.h"
#include "cjcj/Transforms/Scalar/CJRSSCE.h"
#include "cjcj/Transforms/Scalar/CJRuntimeLowering.h"
#include "cjcj/Transforms/Scalar/CJSimpleOpt.h"
#include "cjcj/Transforms/Scalar/CJSimpleRangeAnalysis.h"
#include "cjcj/Transforms/Scalar/CJSpecificOpt.h"
#include "cjcj/Transforms/Scalar/CJAllocationSizeCheck.h"
#include "cjcj/Transforms/Scalar/CJFillMetadata.h"
#include "cjcj/Transforms/Scalar/CJIRVerifier.h"
#include "cjcj/Transforms/Scalar/ManagedABIGateVerifier.h"
#include "cjcj/Transforms/Scalar/PlaceSafepoints.h"
#include "cjcj/Transforms/Scalar/CJRewriteStatepoint.h"
#include "cjcj/Transforms/Scalar/CJWasmRoots.h"
#include "cjcj/Transforms/Scalar/InsertCJTBAA.h"
#include "llvm/Transforms/Utils/Mem2Reg.h"
#include "llvm/IR/InstIterator.h"
#include "cjcj/Transforms/CJCFI/PtrAuthBackwardCFI.h"
#include "cjcj/Transforms/Obfuscator/ControlFlowObfuscator.h"
#include "cjcj/Transforms/Obfuscator/DataObfuscator.h"
#include "cjcj/Transforms/Obfuscator/LayoutObfuscator.h"
#include "llvm/Support/CommandLine.h"
#include <iterator>

using namespace llvm;

extern cl::opt<bool> EnableConfigFlatten;
extern cl::opt<bool> EnableConfigBcf;
extern cl::opt<bool> EnableConfigObfString;
extern cl::opt<bool> EnableConfigObfConst;
extern cl::opt<bool> EnableObfLayout;
extern cl::opt<bool> EnableCJPtrAuthBackwardCFI;
extern cl::opt<bool> EnableCJThreadSanitizer;

namespace cjcj {
namespace {
unsigned speedupLevel(OptimizationLevel Level) {
  return static_cast<unsigned>(Level);
}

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
  if (speedupLevel(Level) >= 2)
    addFunctionPass(MPM, InsertCJTBAA());
  MPM.addPass(CJFillMetadata());
  if (speedupLevel(Level) >= 2)
    MPM.addPass(CJTypeInfoContext());
}

struct PromoteCJFieldDerefPass : PassInfoMixin<PromoteCJFieldDerefPass> {
  PreservedAnalyses run(Module &M, ModuleAnalysisManager &) const {
    LLVMContext &Ctx = M.getContext();
    const unsigned CJDerefKind = Ctx.getMDKindID("cj.deref");
    Type *I64Ty = Type::getInt64Ty(Ctx);
    MDNode *Align8MD = MDNode::get(
        Ctx, ConstantAsMetadata::get(ConstantInt::get(I64Ty, 8)));
    bool Changed = false;
    for (Function &F : M) {
      if (F.isDeclaration())
        continue;
      for (Instruction &I : instructions(F)) {
        auto *LI = dyn_cast<LoadInst>(&I);
        if (!LI)
          continue;
        MDNode *MD = LI->getMetadata(CJDerefKind);
        if (!MD)
          continue;
        auto *PT = dyn_cast<PointerType>(LI->getType());
        if (PT && PT->getAddressSpace() == 1 && MD->getNumOperands() == 1) {
          if (auto *CAM = dyn_cast<ConstantAsMetadata>(MD->getOperand(0))) {
            if (auto *CI = dyn_cast<ConstantInt>(CAM->getValue());
                CI && CI->getZExtValue() >= 8) {
              LI->setMetadata(LLVMContext::MD_dereferenceable,
                              MDNode::get(Ctx, ConstantAsMetadata::get(CI)));
              LI->setMetadata(LLVMContext::MD_align, Align8MD);
            }
          }
        }
        LI->setMetadata(CJDerefKind, nullptr);
        Changed = true;
      }
    }
    return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
  }
};

struct StripCJGCLoadMetadataPass : PassInfoMixin<StripCJGCLoadMetadataPass> {
  PreservedAnalyses run(Module &M, ModuleAnalysisManager &) const {
    const unsigned CJDerefKind = M.getContext().getMDKindID("cj.deref");
    bool Changed = false;
    for (Function &F : M) {
      if (F.isDeclaration())
        continue;
      for (Instruction &I : instructions(F)) {
        auto *LI = dyn_cast<LoadInst>(&I);
        auto *PT = LI ? dyn_cast<PointerType>(LI->getType()) : nullptr;
        if (!PT || PT->getAddressSpace() != 1)
          continue;
        const unsigned Kinds[] = {LLVMContext::MD_dereferenceable,
                                  LLVMContext::MD_dereferenceable_or_null,
                                  LLVMContext::MD_align, LLVMContext::MD_nonnull,
                                  CJDerefKind};
        for (unsigned Kind : Kinds) {
          if (LI->getMetadata(Kind)) {
            LI->setMetadata(Kind, nullptr);
            Changed = true;
          }
        }
      }
    }
    return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
  }
};

void addCangjiePre(ModulePassManager &MPM, OptimizationLevel Level) {
  const unsigned Speed = speedupLevel(Level);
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
                    bool PreLink = false, bool OptimizeForSize = false) {
  const unsigned Speed = speedupLevel(Level);
  if (Speed >= 2)
    MPM.addPass(CJRuntimeLowering(CJRuntimeLowering::Mode::OnlyVTableFunc));
  if (!PreLink)
    MPM.addPass(CJExceptionTailOutline());
  if (PreLink)
    return;
  MPM.addPass(ManagedABIGateVerifierPass());
  MPM.addPass(CJSpecificOpt(Speed, OptimizeForSize));
  MPM.addPass(CJAnnotationOutline());
  addFunctionPass(MPM, CJInsertRemoveLocalFinalizer());
  MPM.addPass(PlaceSafepoints(Speed > 2 ? 64 : 16));
  MPM.addPass(CJBarrierOpt());
  MPM.addPass(CJRewriteStatepoint(Speed));
  if (EnableConfigFlatten || EnableConfigBcf)
    MPM.addPass(ControlFlowObfuscatorPass());
  if (EnableConfigObfString || EnableConfigObfConst)
    MPM.addPass(DataObfuscatorPass());
  if (EnableObfLayout)
    MPM.addPass(LayoutObfuscatorPass());
  MPM.addPass(CJWasmRootsPass());
}

void addO2Extras(ModulePassManager &MPM) {
  addFunctionPass(MPM, CJObjectReuseOpt());
  addFunctionPass(MPM, CJGenericIntrinsicOpt());
  addFunctionPass(MPM, CJSimpleRangeAnalysisPass());
  addFunctionPass(MPM, CJRSSCEPass());
  addFunctionPass(MPM, CJLoopFloatOpt());
  addFunctionPass(MPM, CJFrontendLoopOptPass());
}

void addDefaultCangjiePipeline(ModulePassManager &MPM, PassBuilder &PB,
                              OptimizationLevel Level,
                              bool OptimizeForSize = false) {
  addCangjieFrontend(MPM, Level);
  if (EnableCJThreadSanitizer)
    MPM.addPass(CJThreadSanitizerPass());
  addCangjiePre(MPM, Level);
  if (EnableCJPtrAuthBackwardCFI)
    MPM.addPass(PtrAuthBackwardCFIPass());
  MPM.addPass(CJIRVerifier());
  if (speedupLevel(Level) >= 2)
    addO2Extras(MPM);
  MPM.addPass(PB.buildPerModuleDefaultPipeline(Level));
  addCangjiePost(MPM, Level, false, OptimizeForSize);
}
} // namespace

void registerCangjiePipeline(PassBuilder &PB) {
  PB.registerPipelineStartEPCallback(
      [](ModulePassManager &MPM, OptimizationLevel Level) {
        if (speedupLevel(Level) >= 2)
          MPM.addPass(PromoteCJFieldDerefPass());
      });
  PB.registerCGSCCOptimizerLateEPCallback(
      [](CGSCCPassManager &CGPM, OptimizationLevel Level) {
        if (speedupLevel(Level) >= 2) {
          CGPM.addPass(CJDevirtualOpt());
          CGPM.addPass(CJPartialEscapeAnalysisPass());
        }
      });
  PB.registerOptimizerLastEPCallback(
      [](ModulePassManager &MPM, OptimizationLevel Level, ThinOrFullLTOPhase) {
        if (speedupLevel(Level) >= 2)
          MPM.addPass(StripCJGCLoadMetadataPass());
      });
  PB.registerPipelineParsingCallback(
      [&PB](StringRef Name, ModulePassManager &MPM,
            ArrayRef<PassBuilder::PipelineElement>) {
        if (Name == "cangjie-o0") {
          addDefaultCangjiePipeline(MPM, PB, OptimizationLevel::O0);
          return true;
        }
        if (Name == "cangjie-o1") {
          addDefaultCangjiePipeline(MPM, PB, OptimizationLevel::O1);
          return true;
        }
        if (Name == "cangjie-o2") {
          addDefaultCangjiePipeline(MPM, PB, OptimizationLevel::O2);
          return true;
        }
        if (Name == "cangjie-os") {
          addDefaultCangjiePipeline(MPM, PB, OptimizationLevel::O2, true);
          return true;
        }
        if (Name == "cangjie-oz") {
          addDefaultCangjiePipeline(MPM, PB, OptimizationLevel::O2, true);
          return true;
        }
        if (Name == "cangjie-o3") {
          addDefaultCangjiePipeline(MPM, PB, OptimizationLevel::O3);
          return true;
        }
        if (Name == "cangjie-lto-prelink") {
          addCangjieFrontend(MPM, OptimizationLevel::O2);
          if (EnableCJThreadSanitizer)
            MPM.addPass(CJThreadSanitizerPass());
          addCangjiePre(MPM, OptimizationLevel::O2);
          MPM.addPass(CJIRVerifier());
          MPM.addPass(PB.buildLTOPreLinkDefaultPipeline(OptimizationLevel::O2));
          addO2Extras(MPM);
          addCangjiePost(MPM, OptimizationLevel::O2, true);
          return true;
        }
        if (Name == "cangjie-lto-postlink") {
          if (EnableCJPtrAuthBackwardCFI)
            MPM.addPass(PtrAuthBackwardCFIPass());
          MPM.addPass(PB.buildLTODefaultPipeline(OptimizationLevel::O2, nullptr));
          addO2Extras(MPM);
          addCangjiePost(MPM, OptimizationLevel::O2);
          return true;
        }
        return false;
      });
}
} // namespace cjcj
