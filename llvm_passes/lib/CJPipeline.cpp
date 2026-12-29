#include "llvm/ADT/StringSwitch.h"
#include <optional>
#include "cjcj/CJIRVerifier.h"
#include "cjcj/CJDirectRuntime.h"
#include "cjcj/CJPasses.h"
#include "cjcj/Transforms/Scalar/PlaceSafepoints.h"
#include "cjcj/Transforms/Instrumentation/CJThreadSanitizer.h"
#include "llvm/Analysis/CGSCCPassManager.h"
#include "llvm/IR/PassManager.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/Transforms/IPO/MergeFunctions.h"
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
#include "cjcj/Transforms/Scalar/CJBoolSlotOpt.h"
#include "cjcj/Transforms/Scalar/CJWideMulOpt.h"
#include "cjcj/Transforms/Scalar/CJSimpleOpt.h"
#include "cjcj/Transforms/Scalar/CJEndianLoadOpt.h"
#include "cjcj/Transforms/Scalar/CJSimpleRangeAnalysis.h"
#include "cjcj/Transforms/Scalar/CJSpecificOpt.h"
#include "cjcj/Transforms/Scalar/CJFinalFieldCSE.h"
#include "cjcj/Transforms/Scalar/CJAllocationSizeCheck.h"
#include "cjcj/Transforms/Scalar/CJFillMetadata.h"
#include "cjcj/Transforms/Scalar/CJIRVerifier.h"
#include "cjcj/Transforms/Scalar/ManagedABIGateVerifier.h"
#include "cjcj/Transforms/Scalar/PlaceSafepoints.h"
#include "cjcj/Transforms/Scalar/CJRewriteStatepoint.h"
#include "cjcj/Transforms/Scalar/CJScalarizeGCPtrVectors.h"
#include "cjcj/Transforms/Scalar/CJWasmRoots.h"
#include "cjcj/Transforms/Scalar/InsertCJTBAA.h"
#include "llvm/Transforms/Scalar/LoopPassManager.h"
#include "llvm/Transforms/Scalar/LoopRotation.h"
#include "llvm/Transforms/Utils/Mem2Reg.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/StringExtras.h"
#include "llvm/IR/LLVMContext.h"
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
  // LLVM 23: OptimizationLevel is an enum class O0..O3 (Os/Oz were removed;
  // size optimization is expressed via OptimizeForSize below).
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

// LLVM's sample loader ignores functions without this frontend opt-in, even
// when opt was given a profile and the module has a profile summary. Set it
// before the default/prelink pipeline and keep it on bitcode for LTO.
struct PrepareSampleProfilePass : PassInfoMixin<PrepareSampleProfilePass> {
  PreservedAnalyses run(Module &M, ModuleAnalysisManager &) const {
    for (Function &F : M)
      if (!F.isDeclaration() && F.getSubprogram())
        F.addFnAttr("use-sample-profile");
    return PreservedAnalyses::none();
  }
};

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
  bool StripFinalFieldMD;
  explicit StripCJGCLoadMetadataPass(bool StripFinalFieldMD = true)
      : StripFinalFieldMD(StripFinalFieldMD) {}

  PreservedAnalyses run(Module &M, ModuleAnalysisManager &) const {
    const unsigned CJDerefKind = M.getContext().getMDKindID("cj.deref");
    const unsigned CJFinalKind = M.getContext().getMDKindID("cj.final");
    bool Changed = false;
    for (Function &F : M) {
      if (F.isDeclaration())
        continue;
      for (Instruction &I : instructions(F)) {
        auto *LI = dyn_cast<LoadInst>(&I);
        if (!LI)
          continue;
        if (StripFinalFieldMD && LI->getMetadata(CJFinalKind)) {
          LI->setMetadata(CJFinalKind, nullptr);
          Changed = true;
        }
        auto *PT = dyn_cast<PointerType>(LI->getType());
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

// Keep the canonical call names through devirtualization, MTable fusion,
// subtype fast paths, barrier analysis and both statepoint verifiers.
struct DirectRuntimeLeaves : PassInfoMixin<DirectRuntimeLeaves> {
  PreservedAnalyses run(Module &M, ModuleAnalysisManager &) const {
    if (!direct_runtime::enabled(M))
      return PreservedAnalyses::all();
    bool Changed = direct_runtime::lower(M, direct_runtime::Queries);
    Changed |= direct_runtime::lower(M, direct_runtime::Generics, /*FromIntrinsic=*/true);
    return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
  }
};

void addCangjiePre(ModulePassManager &MPM, OptimizationLevel Level) {
  const unsigned Speed = speedupLevel(Level);
  MPM.addPass(CJRuntimeLowering(
      Speed >= 2 ? CJRuntimeLowering::Mode::DeferVTableFunc
                 : CJRuntimeLowering::Mode::LowerAll));
  // Runtime lowering creates the final allocator declarations. Re-run the
  // metadata pass so their LLVM 23 contracts are present before optimization.
  MPM.addPass(CJFillMetadata());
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
  // LLVM's native instrumentation PGO counters are emitted in static, non-GC
  // storage. They are deliberately left in the ordinary memory domain so
  // PlaceSafepoints and CJRewriteStatepoint never treat them as managed roots.
  // SLP may have packed references. Expose individual roots to barriers,
  // native relocation and Wasm shadow frames after the last vectorizer.
  MPM.addPass(CJScalarizeGCPtrVectors());
  const bool VerifyIR = CJIRVerifierPass::isEnabledInPipelines();
  if (VerifyIR)
    MPM.addPass(CJIRVerifierPass(CJIRVerifyStage::PreStatepoint));
  MPM.addPass(CJBarrierOpt());
  // Also cover levels that skip the optimizer extension points.
  MPM.addPass(StripCJGCLoadMetadataPass());
  MPM.addPass(CJRewriteStatepoint(Speed));
  if (VerifyIR)
    MPM.addPass(CJIRVerifierPass(CJIRVerifyStage::PostStatepoint));
  MPM.addPass(DirectRuntimeLeaves());
  if (EnableConfigFlatten || EnableConfigBcf)
    MPM.addPass(ControlFlowObfuscatorPass());
  if (EnableConfigObfString || EnableConfigObfConst)
    MPM.addPass(DataObfuscatorPass());
  if (EnableObfLayout)
    MPM.addPass(LayoutObfuscatorPass());
  MPM.addPass(CJWasmRootsPass());
  MPM.addPass(CJWasmLowerAddrSpacePass());
}

void addO2Extras(ModulePassManager &MPM) {
  addFunctionPass(MPM, CJObjectReuseOpt());
  addFunctionPass(MPM, CJGenericIntrinsicOpt());
  addFunctionPass(MPM, CJSimpleRangeAnalysisPass());
  addFunctionPass(MPM, CJRSSCEPass());
  addFunctionPass(MPM, CJLoopFloatOpt());
  // CJFrontendLoopOpt matches loops whose latch exits, so rotate them first.
  FunctionPassManager FPM;
  FPM.addPass(PromotePass());
  FPM.addPass(createFunctionToLoopPassAdaptor(LoopRotatePass()));
  FPM.addPass(CJFrontendLoopOptPass());
  MPM.addPass(createModuleToFunctionPassAdaptor(std::move(FPM)));
}

thread_local bool InCangjiePipeline = false;

constexpr StringRef MergeKeyAttr = "cj-merge-key";
constexpr StringRef ParamLayoutsMD = "cj.param.layouts";

// LLVM's FunctionComparator ignores Cangjie metadata, yet the GC lowering that
// runs after MergeFunctions reads struct layouts from it. Two bodies with equal
// instructions but different reference maps must stay separate. Function
// attributes do take part in the comparison, so encode the metadata in one.
struct CJMergeKeyPass : PassInfoMixin<CJMergeKeyPass> {
  PreservedAnalyses run(Module &M, ModuleAnalysisManager &) {
    // First-seen numbering keeps the output independent of addresses.
    DenseMap<const MDNode *, unsigned> Ids;
    SmallVector<std::pair<unsigned, MDNode *>, 8> MDs;
    for (Function &F : M) {
      if (F.isDeclaration() || !F.hasCangjieGC())
        continue;
      std::string Key;
      auto Append = [&](unsigned Position) {
        for (auto &[Kind, Node] : MDs) {
          // The fixed Cangjie kinds start at MD_cj_agg and carry layouts too.
          if (Kind < LLVMContext::MD_cj_agg)
            continue;
          unsigned Id = Ids.try_emplace(Node, Ids.size()).first->second;
          Key += utostr(Position) + ":" + utostr(Kind) + ":" + utostr(Id) + ";";
        }
        MDs.clear();
      };
      F.getAllMetadata(MDs);
      Append(0);
      unsigned Position = 0;
      for (Instruction &I : instructions(F)) {
        ++Position;
        if (!I.hasMetadataOtherThanDebugLoc())
          continue;
        I.getAllMetadataOtherThanDebugLoc(MDs);
        Append(Position);
      }
      F.addFnAttr(MergeKeyAttr, Key);
    }
    return PreservedAnalyses::none();
  }
  static bool isRequired() { return true; }
};

// The callee, also when the call reaches it through pointer casts.
Function *getDirectCallee(const CallBase &Call) {
  return dyn_cast<Function>(Call.getCalledOperand()->stripPointerCasts());
}

// Return the forwarding call if F is a thunk that MergeFunctions wrote. It
// copies the callee's attributes to that call, so only this call has a key.
CallInst *getMergeThunkCall(Function &F) {
  if (F.size() != 1)
    return nullptr;
  CallInst *Call = nullptr;
  for (Instruction &I : F.front()) {
    if (auto *CI = dyn_cast<CallInst>(&I)) {
      if (Call)
        return nullptr;
      Call = CI;
    } else if (!isa<CastInst, ExtractValueInst, InsertValueInst, ReturnInst>(I)) {
      return nullptr;
    }
  }
  if (!Call || !Call->getAttributes().hasFnAttr(MergeKeyAttr))
    return nullptr;
  Function *Callee = getDirectCallee(*Call);
  if (!Callee || Callee == &F || Call->arg_size() != F.arg_size() ||
      Callee->getFnAttribute(MergeKeyAttr) != F.getFnAttribute(MergeKeyAttr))
    return nullptr;
  for (auto [Actual, Formal] : zip_equal(Call->args(), F.args()))
    if (Actual->getType() == Formal.getType() && Actual.get() != &Formal)
      return nullptr;
  Value *Result = cast<ReturnInst>(F.front().getTerminator())->getReturnValue();
  if (Result && Result->getType() == Call->getType() && Result != Call)
    return nullptr;
  return Call;
}

// Finish the thunks MergeFunctions wrote, then drop the keys.
struct CJMergeKeyCleanupPass : PassInfoMixin<CJMergeKeyCleanupPass> {
  PreservedAnalyses run(Module &M, ModuleAnalysisManager &) {
    for (Function &F : M) {
      if (F.isDeclaration() || !F.hasFnAttribute(MergeKeyAttr))
        continue;
      CallInst *CI = getMergeThunkCall(F);
      if (!CI)
        continue;
      // Metadata is not copied to a thunk. Equal keys mean equal layouts.
      MDNode *Layouts = getDirectCallee(*CI)->getMetadata(ParamLayoutsMD);
      if (Layouts && !F.getMetadata(ParamLayoutsMD)) {
        F.setMetadata(ParamLayoutsMD, Layouts);
        CI->setMetadata(ParamLayoutsMD, Layouts);
      }
    }
    for (Function &F : M) {
      F.removeFnAttr(MergeKeyAttr);
      for (Instruction &I : instructions(F)) {
        auto *CB = dyn_cast<CallBase>(&I);
        if (!CB || !CB->getAttributes().hasFnAttr(MergeKeyAttr))
          continue;
        // Only a thunk's forwarding call has a key. It becomes a statepoint,
        // and lowering a tail statepoint drops the caller's return sequence.
        // This includes musttail, which MergeFunctions writes for swifttailcc.
        if (auto *CI = dyn_cast<CallInst>(CB); CI && !CI->isNoTailCall())
          CI->setTailCallKind(CallInst::TCK_None);
        CB->removeFnAttr(MergeKeyAttr);
      }
    }
    return PreservedAnalyses::none();
  }
  static bool isRequired() { return true; }
};

// MergeFunctions needs the keys right before it and the cleanup right after it.
void addMergeFunctions(ModulePassManager &MPM) {
  MPM.addPass(CJMergeKeyPass());
  MPM.addPass(MergeFunctionsPass());
  MPM.addPass(CJMergeKeyCleanupPass());
}

// LLVM's builders add MergeFunctions themselves if the tuning options ask for
// it. No extension point directly precedes it in the full LTO pipeline, and
// keys from an earlier point go stale. So edit the pass list after it is built.
struct MergeFunctionsWrapper : ModulePassManager {
  explicit MergeFunctionsWrapper(ModulePassManager &&Built) {
    addPass(std::move(Built));
    auto Unwrapped = std::move(Passes);
    Passes.clear();
    for (auto &Pass : Unwrapped) {
      if (Pass->name() == MergeFunctionsPass::name())
        addMergeFunctions(*this);
      else
        Passes.push_back(std::move(Pass));
    }
  }
};

// Every pipeline that an LLVM builder returns must be added through here.
void addBuiltPipeline(ModulePassManager &MPM, ModulePassManager &&Built) {
  ModulePassManager &&Wrapped = MergeFunctionsWrapper(std::move(Built));
  MPM.addPass(std::move(Wrapped));
}

// PassBuilder only enables SLP vectorization by itself when it parses a
// pipeline alias. Building through the alias gives `opt` the same tuning
// options as the in-process backend, which already sets them.
void addLLVMPipeline(ModulePassManager &MPM, PassBuilder &PB, StringRef Alias,
                     OptimizationLevel Level) {
  ModulePassManager Built;
  cantFail(PB.parsePassPipeline(
      Built, (Alias + "<O" + Twine(speedupLevel(Level)) + ">").str()));
  addBuiltPipeline(MPM, std::move(Built));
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
  if (speedupLevel(Level) >= 2)
    addLLVMPipeline(MPM, PB, "default", Level);
  else
    addBuiltPipeline(MPM, PB.buildPerModuleDefaultPipeline(Level));
  if (speedupLevel(Level) >= 2) {
    // HotColdSplitting is not safe for Cangjie functions: CodeExtractor
    // rejects gc "cangjie" regions, and must not be allowed to outline managed
    // calls or roots without Cangjie GC metadata. Keep function merging, which
    // compares and preserves the GC strategy and Cangjie attributes.
    addMergeFunctions(MPM);
  }
  addCangjiePost(MPM, Level, false, OptimizeForSize);
}
struct CangjiePipelineScope {
  bool Saved;
  CangjiePipelineScope() : Saved(InCangjiePipeline) { InCangjiePipeline = true; }
  ~CangjiePipelineScope() { InCangjiePipeline = Saved; }
};

struct PostlinkLevel {
  OptimizationLevel Speed;
  bool OptimizeForSize = false;
};

// Accepts "", "<O0>".."<O3>", "<Os>" or "<Oz>"; empty defaults to O2. The size
// levels use the O2 pipeline with OptimizeForSize, like cangjie-os/cangjie-oz.
std::optional<PostlinkLevel> parsePostlinkLevel(StringRef Params) {
  if (Params.empty())
    return PostlinkLevel{OptimizationLevel::O2};
  if (!Params.consume_front("<") || !Params.consume_back(">"))
    return std::nullopt;
  return StringSwitch<std::optional<PostlinkLevel>>(Params)
      .Case("O0", PostlinkLevel{OptimizationLevel::O0})
      .Case("O1", PostlinkLevel{OptimizationLevel::O1})
      .Case("O2", PostlinkLevel{OptimizationLevel::O2})
      .Case("O3", PostlinkLevel{OptimizationLevel::O3})
      .Case("Os", PostlinkLevel{OptimizationLevel::O2, true})
      .Case("Oz", PostlinkLevel{OptimizationLevel::O2, true})
      .Default(std::nullopt);
}
} // namespace

void registerCangjiePipeline(PassBuilder &PB) {
  PB.registerPipelineStartEPCallback(
      [](ModulePassManager &MPM, OptimizationLevel Level) {
        if (InCangjiePipeline && speedupLevel(Level) >= 2) {
          MPM.addPass(PromoteCJFieldDerefPass());
          addFunctionPass(MPM, CJEndianLoadOpt());
        }
      });
  PB.registerScalarOptimizerLateEPCallback(
      [](FunctionPassManager &FPM, OptimizationLevel Level) {
        if (InCangjiePipeline && speedupLevel(Level) >= 2)
          FPM.addPass(CJEndianLoadOpt());
      });
  // The first peephole point follows the SROA that splits aggregate copies.
  PB.registerPeepholeEPCallback(
      [](FunctionPassManager &FPM, OptimizationLevel Level) {
        if (InCangjiePipeline && speedupLevel(Level) >= 2) {
          FPM.addPass(CJBoolSlotOpt());
          FPM.addPass(CJWideMulOpt());
        }
      });
  PB.registerScalarOptimizerLateEPCallback(
      [](FunctionPassManager &FPM, OptimizationLevel Level) {
        if (InCangjiePipeline && speedupLevel(Level) >= 2)
          FPM.addPass(CJFinalFieldCSEPass());
      });
  PB.registerCGSCCOptimizerLateEPCallback(
      [](CGSCCPassManager &CGPM, OptimizationLevel Level) {
        if (InCangjiePipeline && speedupLevel(Level) >= 2) {
          CGPM.addPass(CJDevirtualOpt());
          CGPM.addPass(CJPartialEscapeAnalysisPass());
        }
      });
  PB.registerOptimizerLastEPCallback(
      [](ModulePassManager &MPM, OptimizationLevel Level,
         ThinOrFullLTOPhase Phase) {
        if (InCangjiePipeline && speedupLevel(Level) >= 2) {
          addFunctionPass(MPM, CJFinalFieldCSEPass());
          bool IsPreLink = Phase == ThinOrFullLTOPhase::ThinLTOPreLink ||
                           Phase == ThinOrFullLTOPhase::FullLTOPreLink;
          MPM.addPass(StripCJGCLoadMetadataPass(!IsPreLink));
        }
      });
  PB.registerFullLinkTimeOptimizationLastEPCallback(
      [](ModulePassManager &MPM, OptimizationLevel) {
        if (InCangjiePipeline)
          MPM.addPass(StripCJGCLoadMetadataPass());
      });
  PB.registerPipelineParsingCallback(
      [&PB](StringRef Name, ModulePassManager &MPM,
            ArrayRef<PassBuilder::PipelineElement>) {
        if (Name == "cj-prepare-sample-profile") {
          MPM.addPass(PrepareSampleProfilePass());
          return true;
        }
        if (Name == "cj-merge-key") {
          MPM.addPass(CJMergeKeyPass());
          return true;
        }
        if (Name == "cj-merge-key-cleanup") {
          MPM.addPass(CJMergeKeyCleanupPass());
          return true;
        }
        if (!Name.starts_with("cangjie-"))
          return false;
        // EP callbacks above only fire while a Cangjie pipeline is built.
        CangjiePipelineScope Scope;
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
          addLLVMPipeline(MPM, PB, "lto-pre-link", OptimizationLevel::O2);
          addO2Extras(MPM);
          addCangjiePost(MPM, OptimizationLevel::O2, true);
          return true;
        }
        bool IsThin = false;
        std::optional<PostlinkLevel> PostLevel;
        if (Name.consume_front("cangjie-lto-postlink"))
          PostLevel = parsePostlinkLevel(Name);
        else if (Name.consume_front("cangjie-thinlto-postlink")) {
          IsThin = true;
          PostLevel = parsePostlinkLevel(Name);
        }
        if (PostLevel) {
          if (EnableCJPtrAuthBackwardCFI)
            MPM.addPass(PtrAuthBackwardCFIPass());
          // Prelink SLP may have packed references. Unpack them before escape
          // analysis, and before ArgumentPromotion can make them parameters.
          MPM.addPass(CJScalarizeGCPtrVectors());
          const OptimizationLevel Speed = PostLevel->Speed;
          // LTOBackend sets only the active partition's summary index; a split
          // or hybrid link runs both partitions under one --lto-newpm-passes
          // name. `opt` sets neither and keeps the textual aliases.
          if (const ModuleSummaryIndex *ImportSummary =
                  PB.getThinLTOImportSummary())
            addBuiltPipeline(
                MPM, PB.buildThinLTODefaultPipeline(Speed, ImportSummary));
          else if (ModuleSummaryIndex *ExportSummary =
                       PB.getLTOExportSummary())
            addBuiltPipeline(MPM,
                             PB.buildLTODefaultPipeline(Speed, ExportSummary));
          else if (speedupLevel(Speed) >= 2)
            addLLVMPipeline(MPM, PB, IsThin ? "thinlto" : "lto", Speed);
          else if (IsThin)
            addBuiltPipeline(MPM,
                             PB.buildThinLTODefaultPipeline(Speed, nullptr));
          else
            addBuiltPipeline(MPM, PB.buildLTODefaultPipeline(Speed, nullptr));
          if (speedupLevel(Speed) >= 2)
            addO2Extras(MPM);
          addCangjiePost(MPM, Speed, false, PostLevel->OptimizeForSize);
          return true;
        }
        return false;
      });
}
} // namespace cjcj
