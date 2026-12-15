// In-process LLVM optimization and object emission for the self-hosted compiler.
#include <algorithm>
#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "llvm-c/Core.h"
#include "llvm/ADT/ScopeExit.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/CallGraph.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/CodeGen/CommandFlags.h"
#include "llvm/CodeGen/MachineModuleInfo.h"
#include "llvm/InitializePasses.h"
#include "llvm/IR/DiagnosticInfo.h"
#include "llvm/IR/DiagnosticPrinter.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/LegacyPassManager.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Verifier.h"
#include "llvm/MC/SubtargetFeature.h"
#include "llvm/MC/TargetRegistry.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/Passes/StandardInstrumentations.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Support/FileSystem.h"
#include "llvm/Support/Host.h"
#include "llvm/Support/TargetSelect.h"
#include "llvm/Target/TargetLoweringObjectFile.h"
#include "llvm/Target/TargetMachine.h"

using namespace llvm;

struct LLVMSelfhostBackendConfig {
    const char *passes, *triple, *cpu, *features, *framePointer;
    int32_t cgOptLevel, relocMode, codeModel;
    uint8_t functionSections, dataSections, useDefaultDataSections, fastMathContract, verifyOut;
};

namespace llvm {
extern cl::opt<bool> CJPipeline, DisableGCSupport, EnableBarrierOnly, EnableSafepointOnly;
}

namespace {
std::once_flag targetsOnce, passesOnce, optionsOnce;
constexpr int uninitialized = 0, ready = 1, failed = 2;
std::atomic<int> backendState{uninitialized};

void initializeTargetInfos()
{
    std::call_once(targetsOnce, [] { InitializeAllTargetInfos(); });
}

void initializeBackendPasses()
{
    initializeTargetInfos();
    // LLVM 15's InitializeAllTargets also calls InitializeAllTargetInfos.
    InitializeAllTargets();
    InitializeAllTargetMCs();
    InitializeAllAsmPrinters();
    InitializeAllAsmParsers();
    static codegen::RegisterCodeGenFlags flags;
    auto &registry = *PassRegistry::getPassRegistry();
    initializeCore(registry);
    initializeScalarOpts(registry);
    initializeObjCARCOpts(registry);
    initializeVectorization(registry);
    initializeIPO(registry);
    initializeAnalysis(registry); // LLVMInitializeIPA also delegates here in LLVM 15.
    initializeTransformUtils(registry);
    initializeInstCombine(registry);
    initializeAggressiveInstCombine(registry);
    initializeInstrumentation(registry);
    initializeTarget(registry);
    initializeExpandMemCmpPassPass(registry);
    initializeScalarizeMaskedMemIntrinLegacyPassPass(registry);
    initializeSelectOptimizePass(registry);
    initializeCodeGenPreparePass(registry);
    initializeAtomicExpandPass(registry);
    initializeRewriteSymbolsLegacyPassPass(registry);
    initializeWinEHPreparePass(registry);
    initializeDwarfEHPrepareLegacyPassPass(registry);
    initializeSafeStackLegacyPassPass(registry);
    initializeSjLjEHPreparePass(registry);
    initializePreISelIntrinsicLoweringLegacyPassPass(registry);
    initializeGlobalMergePass(registry);
    initializeIndirectBrExpandPassPass(registry);
    initializeInterleavedLoadCombinePass(registry);
    initializeInterleavedAccessPass(registry);
    initializeUnreachableBlockElimLegacyPassPass(registry);
    initializeExpandReductionsPass(registry);
    initializeExpandVectorPredicationPass(registry);
    initializeWasmEHPreparePass(registry);
    initializeWriteBitcodePassPass(registry);
    initializeHardwareLoopsPass(registry);
    initializeTypePromotionPass(registry);
    initializeReplaceWithVeclibLegacyPass(registry);
    initializeJMCInstrumenterPass(registry);
    initializeCodeGen(registry);
    initializeGlobalISel(registry);
    initializeCJBarrierLoweringPass(registry);
    initializeCJMemsetLoweringLegacyPassPass(registry);
    initializeThreadSanitizerPassPass(registry);
    initializeRegAllocScoringPass(registry);
    initializeBreakFalseDepsPass(registry);
    initializeLoopStrengthReducePass(registry);
    initializeLowerIntrinsicsPass(registry);
    initializeConstantHoistingLegacyPassPass(registry);
    initializeTLSVariableHoistLegacyPassPass(registry);
    initializeScavengerTestPass(registry);
}

// LLVM 15 omits AArch64CondBrTuning from target registration and keeps its
// initializer private. Construct the optimized pipeline once to register it.
void initializeAArch64Passes()
{
    constexpr auto triple = "aarch64-unknown-linux-gnu";
    std::string error;
    const Target *target = TargetRegistry::lookupTarget(triple, error);
    if (!target)
        return;
    std::unique_ptr<TargetMachine> tm(target->createTargetMachine(triple, "generic", "", TargetOptions(), Reloc::PIC_));
    if (tm) {
        raw_null_ostream sink;
        legacy::PassManager pm;
        tm->addPassesToEmitFile(pm, sink, nullptr, CGFT_Null);
    }
}

int backendError(char **outError, const Twine &message)
{
    if (outError)
        *outError = LLVMCreateMessage(message.str().c_str());
    return 1;
}

struct BackendDiagnostics : DiagnosticHandler {
    std::string &errors;
    explicit BackendDiagnostics(std::string &errors) : errors(errors) {}
    bool handleDiagnostics(const DiagnosticInfo &info) override
    {
        if (info.getSeverity() != DS_Error)
            return false;
        raw_string_ostream os(errors);
        DiagnosticPrinterRawOStream printer(os);
        info.print(printer);
        os << '\n';
        return true;
    }
};

void applyBackendAttributes(Module &m, StringRef cpu, StringRef features, StringRef framePointer)
{
    for (Function &f : m) {
        if (!framePointer.empty() && !f.hasFnAttribute("frame-pointer"))
            f.addFnAttr("frame-pointer", framePointer);
        codegen::setFunctionAttributes(cpu, features, f);
    }
}

struct PromoteCJFieldDerefPass : PassInfoMixin<PromoteCJFieldDerefPass> {
    PreservedAnalyses run(Module &M, ModuleAnalysisManager &) const
    {
        LLVMContext &Ctx = M.getContext();
        const unsigned CJDerefKind = Ctx.getMDKindID("cj.deref");
        Type *I64Ty = Type::getInt64Ty(Ctx);
        MDNode *Align8MD = MDNode::get(Ctx, ConstantAsMetadata::get(ConstantInt::get(I64Ty, 8)));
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
    PreservedAnalyses run(Module &M, ModuleAnalysisManager &) const
    {
        LLVMContext &Ctx = M.getContext();
        const unsigned CJDerefKind = Ctx.getMDKindID("cj.deref");
        bool Changed = false;
        for (Function &F : M) {
            if (F.isDeclaration())
                continue;
            for (Instruction &I : instructions(F)) {
                auto *LI = dyn_cast<LoadInst>(&I);
                if (!LI)
                    continue;
                auto *PT = dyn_cast<PointerType>(LI->getType());
                if (!PT || PT->getAddressSpace() != 1)
                    continue;
                const unsigned Kinds[] = {
                    LLVMContext::MD_dereferenceable,
                    LLVMContext::MD_dereferenceable_or_null,
                    LLVMContext::MD_align,
                    LLVMContext::MD_nonnull,
                    CJDerefKind,
                };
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

Error optimizeBackendModule(Module &m, TargetMachine *tm, const TargetLibraryInfoImpl &tli,
                           const LLVMSelfhostBackendConfig &cfg)
{
    LoopAnalysisManager lam;
    FunctionAnalysisManager fam;
    CGSCCAnalysisManager cgam;
    ModuleAnalysisManager mam;
    PassInstrumentationCallbacks pic;
    StandardInstrumentations si(false, false);
    si.registerCallbacks(pic, &fam);
    PipelineTuningOptions pto;
    PassBuilder pb(tm, pto, None, &pic);
    if (CJPipeline) {
        pb.registerPipelineStartEPCallback([](ModulePassManager &MPM, OptimizationLevel Level) {
            if (Level.getSpeedupLevel() >= 2)
                MPM.addPass(PromoteCJFieldDerefPass());
        });
        pb.registerOptimizerLastEPCallback([](ModulePassManager &MPM, OptimizationLevel Level) {
            if (Level.getSpeedupLevel() >= 2)
                MPM.addPass(StripCJGCLoadMetadataPass());
        });
    }
    AAManager aa;
    if (auto err = pb.parseAAPipeline(aa, "default"))
        return err;
    fam.registerPass([&] { return std::move(aa); });
    fam.registerPass([&] { return TargetLibraryAnalysis(tli); });
    pb.registerModuleAnalyses(mam);
    pb.registerCGSCCAnalyses(cgam);
    pb.registerFunctionAnalyses(fam);
    pb.registerLoopAnalyses(lam);
    pb.crossRegisterProxies(lam, fam, cgam, mam);

    ModulePassManager pm;
    if (auto err = pb.parsePassPipeline(pm, cfg.passes))
        return err;
    if (cfg.verifyOut)
        pm.addPass(VerifierPass(/*FatalErrors=*/false));
    pm.run(m, mam);
    if (cfg.verifyOut) {
        auto result = mam.getResult<VerifierAnalysis>(m);
        if (result.IRBroken || result.DebugInfoBroken)
            return createStringError(inconvertibleErrorCode(), "invalid optimized LLVM module");
    }
    return Error::success();
}
} // namespace

// Keep the startup section for package initialization and functions that run
// exclusively within it. Moving a shared constructor alone separates it from
// the methods usually called on the resulting object.
extern "C" void LLVMSelfhostMarkPackageInitFunctions(LLVMValueRef InitRef)
{
    auto *init = unwrap<Function>(InitRef);
    CallGraph graph(*init->getParent());
    auto *root = graph[init];
    SmallPtrSet<CallGraphNode *, 32> startup{root};
    std::vector<CallGraphNode *> pending{root};
    for (size_t i = 0; i < pending.size(); ++i) {
        for (auto &edge : *pending[i]) {
            auto *callee = edge.second;
            auto *fn = callee->getFunction();
            if (fn && !fn->isDeclaration() && fn->hasLocalLinkage() &&
                !fn->hasAddressTaken() && startup.insert(callee).second)
                pending.push_back(callee);
        }
    }

    // Remove helpers that also have a caller outside the startup set, then
    // propagate that fact through their callees, including recursive groups.
    std::vector<CallGraphNode *> shared;
    for (auto *node : pending) {
        if (node == root)
            continue;
        for (const auto &use : node->getFunction()->uses()) {
            const auto *call = dyn_cast<CallBase>(use.getUser());
            if (!call || !call->isCallee(&use) || !startup.contains(graph[call->getFunction()])) {
                shared.push_back(node);
                break;
            }
        }
    }
    for (size_t i = 0; i < shared.size(); ++i) {
        if (!startup.erase(shared[i]))
            continue;
        for (auto &edge : *shared[i])
            if (edge.second != root && startup.contains(edge.second))
                shared.push_back(edge.second);
    }

    for (auto *node : startup) {
        auto *fn = node->getFunction();
        if (!fn->hasSection())
            fn->addFnAttr("cjinit");
    }
}

extern "C" int LLVMSelfhostInitBackend(int argc, const char *const *argv, char **outError)
{
    if (outError)
        *outError = nullptr;
    if (!argv || argc < 1 || std::find(argv, argv + argc, nullptr) != argv + argc)
        return backendError(outError, "expected LLVM argv including the program name");

    // LLVM retains StringRefs into argv. Own the strings for the lifetime of
    // the process and never reset the registry underneath an active worker.
    static std::vector<std::string> args;
    static std::string initError;
    std::call_once(passesOnce, initializeBackendPasses);
    std::call_once(optionsOnce, [&] {
        bool succeeded = false;
        auto publish = make_scope_exit([&] {
            if (!succeeded)
                cl::ResetAllOptionOccurrences();
            backendState.store(succeeded ? ready : failed, std::memory_order_release);
        });
        args.assign(argv, argv + argc);
        std::vector<const char *> pointers;
        for (const auto &arg : args)
            pointers.push_back(arg.c_str());
        pointers.push_back(nullptr);
        raw_string_ostream os(initError);
        if (!cl::ParseCommandLineOptions(argc, pointers.data(), "", &os)) {
            if (initError.empty())
                initError = "invalid LLVM backend options";
            return;
        }
        if (DisableGCSupport + EnableBarrierOnly + EnableSafepointOnly > 1) {
            initError = "incompatible Cangjie GC options";
            return;
        }
        initializeAArch64Passes();
        succeeded = true;
    });
    if (backendState.load() == failed)
        return backendError(outError, initError);
    if (!std::equal(args.begin(), args.end(), argv, argv + argc))
        return backendError(outError, "LLVM backend options are fixed at initialization");
    return 0;
}

extern "C" uint8_t CJCLLVMHasTargetForTriple(const char *triple)
{
    initializeTargetInfos();
    std::string normalized = (triple && *triple) ? Triple::normalize(triple) : sys::getDefaultTargetTriple();
    std::string error;
    return TargetRegistry::lookupTarget(normalized, error) != nullptr ? 1u : 0u;
}

// M and its LLVMContext belong to the calling worker, and may be mutated.
extern "C" int LLVMSelfhostCompileModuleToObject(LLVMModuleRef module, const LLVMSelfhostBackendConfig *cfg,
                                                  const char *objPath, char **outError)
{
    if (outError)
        *outError = nullptr;
    if (!module || !cfg || !cfg->passes || !*cfg->passes || !objPath || !*objPath ||
        cfg->cgOptLevel < 0 || cfg->cgOptLevel > 3 || cfg->relocMode < 0 || cfg->relocMode > 2 ||
        cfg->codeModel < 0 || cfg->codeModel > 1)
        return backendError(outError, "invalid LLVM backend configuration");

    if (backendState.load(std::memory_order_acquire) != ready)
        return backendError(outError, "initialize the LLVM backend before compiling");
    Module &m = *unwrap(module);
    if (cfg->triple && *cfg->triple)
        m.setTargetTriple(Triple::normalize(cfg->triple));
    Triple tt(m.getTargetTriple().empty() ? sys::getDefaultTargetTriple() : m.getTargetTriple());

    LLVMContext &ctx = m.getContext();
    ctx.enableDebugTypeODRUniquing();
    std::string errors;
    auto prior = ctx.getDiagnosticHandler();
    ctx.setDiagnosticHandler(std::make_unique<BackendDiagnostics>(errors));
    auto restoreHandler = make_scope_exit([&] { ctx.setDiagnosticHandler(std::move(prior)); });

    std::string lookupError;
    const Target *target = TargetRegistry::lookupTarget(tt.str(), lookupError);
    if (!target)
        return backendError(outError, lookupError);

    auto options = codegen::InitTargetOptionsFromCodeGenFlags(tt);
    TargetLibraryInfoImpl tli{Triple(m.getTargetTriple())};
    StringRef cpu(cfg->cpu), framePointer(cfg->framePointer);
    SubtargetFeatures features;
    if (cpu == "native") {
        cpu = sys::getHostCPUName();
        StringMap<bool> host;
        if (sys::getHostCPUFeatures(host))
            for (const auto &f : host)
                features.AddFeature(f.first(), f.second);
    }
    SmallVector<StringRef, 8> requested;
    StringRef(cfg->features).split(requested, ',', -1, false);
    for (StringRef f : requested)
        features.AddFeature(f);
    std::string featureString = features.getString();
    {
        // External opt -passes= keeps the module DataLayout and CodeGenOpt::None
        // (llvm/tools/opt/opt.cpp:384, 705-720). Native targets pass -mcpu/-mattr
        // only to llc, whereas Wasm passes its -mattr list to both opt and llc
        // (packages/driver/src/ToolOptions.cj:34-42).
        std::unique_ptr<TargetMachine> optTM;
        std::string optCPU, optFeatures;
        if (Triple(m.getTargetTriple()).getArch() != Triple::UnknownArch) {
            optCPU = codegen::getCPUStr();
            optFeatures = tt.isWasm() && !featureString.empty() ? featureString : codegen::getFeaturesStr();
            optTM.reset(target->createTargetMachine(tt.str(), optCPU, optFeatures, options,
                codegen::getExplicitRelocModel(), codegen::getExplicitCodeModel(), CodeGenOpt::None));
            if (!optTM)
                return backendError(outError, "could not create LLVM optimizer target machine");
        }
        codegen::setFunctionAttributes(optCPU, optFeatures, m);
        if (auto err = optimizeBackendModule(m, optTM.get(), tli, *cfg))
            return backendError(outError, toString(std::move(err)));
        if (!errors.empty())
            return backendError(outError, errors);
    }

    options.FunctionSections = cfg->functionSections;
    options.DataSections = cfg->useDefaultDataSections ? tt.hasDefaultDataSections() : cfg->dataSections;
    options.AllowFPOpFusion = cfg->fastMathContract ? FPOpFusion::Fast : FPOpFusion::Standard;
    options.ObjectFilenameForDebug = objPath;
    options.MCOptions.AsmVerbose = true;
    options.MCOptions.PreserveAsmComments = true;
    Optional<Reloc::Model> reloc;
    if (cfg->relocMode)
        reloc = cfg->relocMode == 1 ? Reloc::Static : Reloc::PIC_;
    auto model = m.getCodeModel();
    if (cfg->codeModel)
        model = CodeModel::Large;
    std::unique_ptr<TargetMachine> tm(target->createTargetMachine(tt.str(), cpu, featureString, options,
        reloc, model, static_cast<CodeGenOpt::Level>(cfg->cgOptLevel)));
    if (!tm)
        return backendError(outError, "could not create LLVM target machine");
    // Match llc's CJ instruction selector on targets defaulting to GlobalISel.
    if (CJPipeline)
        tm->setGlobalISel(false);
    m.setDataLayout(tm->createDataLayout());
    applyBackendAttributes(m, cpu, featureString, framePointer);

    // Publish only a complete object, including when overwriting an earlier build.
    sys::fs::file_status status;
    if (auto ec = sys::fs::status(objPath, status)) {
        // The Windows executable and LLVM DLL can have distinct libc++ error categories.
        if (status.type() != sys::fs::file_type::file_not_found)
            return backendError(outError, ec.message());
    } else if (!sys::fs::is_regular_file(status)) {
        return backendError(outError, "object destination must be a regular file");
    }
    auto tmp = sys::fs::TempFile::create(Twine(objPath) + ".tmp-%%%%%%");
    if (!tmp)
        return backendError(outError, toString(tmp.takeError()));
    auto discard = make_scope_exit([&] { consumeError(tmp->discard()); });
    {
        raw_fd_ostream os(tmp->FD, false);
        legacy::PassManager pm;
        pm.add(new TargetLibraryInfoWrapperPass(tli));
        auto &llvmTM = static_cast<LLVMTargetMachine &>(*tm);
        auto *mmi = new MachineModuleInfoWrapperPass(&llvmTM);
        if (tm->addPassesToEmitFile(pm, os, nullptr, CGFT_ObjectFile, false, mmi))
            return backendError(outError, "target cannot emit object files");
        const_cast<TargetLoweringObjectFile *>(tm->getObjFileLowering())->Initialize(mmi->getMMI().getContext(), *tm);
        pm.run(m);
        os.flush();
        if (os.has_error()) {
            auto ec = os.error();
            os.clear_error();
            return backendError(outError, ec.message());
        }
        if (!errors.empty())
            return backendError(outError, errors);
    }
    discard.release(); // keep() assumes responsibility for closing and removing the temporary file.
    if (auto err = tmp->keep(objPath))
        return backendError(outError, toString(std::move(err)));
    return 0;
}
