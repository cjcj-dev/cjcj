// In-process LLVM optimization and object emission for the self-hosted compiler.
#include <algorithm>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "llvm-c/Core.h"
#include "llvm/ADT/ScopeExit.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/CodeGen/CommandFlags.h"
#include "llvm/CodeGen/MachineModuleInfo.h"
#include "llvm/InitializePasses.h"
#include "llvm/IR/DiagnosticInfo.h"
#include "llvm/IR/DiagnosticPrinter.h"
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
extern cl::opt<bool> CJPipeline, EnableCJBarrierSplit, EnableCJNewArrayFast, CJDisableEscapeAnalysis, CJDisablePEA;
extern cl::opt<bool> DisableGCSupport, EnableBarrierOnly, EnableSafepointOnly;
}
extern cl::opt<cl::boolOrDefault> EnableGlobalISelOption;

namespace {
// LLVM passes can write to the process-wide option registry during both
// optimization and codegen. Hold the same lock through initialization and compilation.
std::mutex backendMutex;
std::once_flag backendOnce;
std::vector<std::string> backendArgs;

template <typename T> class ScopedBackendOption {
    cl::opt<T> *option;
    T saved;

public:
    explicit ScopedBackendOption(StringRef name)
        : option(static_cast<cl::opt<T> *>(cl::getRegisteredOptions().lookup(name))),
          saved(option ? option->getValue() : T()) {}
    ScopedBackendOption(const ScopedBackendOption &) = delete;
    ScopedBackendOption &operator=(const ScopedBackendOption &) = delete;
    ~ScopedBackendOption() { set(saved); }

    void set(T value)
    {
        if (option)
            *option = value;
    }
};

void initializeBackendPasses()
{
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
    initializeAnalysis(registry);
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
    initializeLoopStrengthReducePass(registry);
    initializeLowerIntrinsicsPass(registry);
    initializeConstantHoistingLegacyPassPass(registry);
    initializeTLSVariableHoistLegacyPassPass(registry);
    initializeScavengerTestPass(registry);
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
        // CommandFlags appends features. Preserve the IR's attributes across
        // both applications, including those already set by the optimizer.
        codegen::setFunctionAttributes(cpu, f.hasFnAttribute("target-features") ? StringRef() : features, f);
    }
}

Error optimizeBackendModule(Module &m, TargetMachine &tm, const TargetLibraryInfoImpl &tli,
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
    PassBuilder pb(&tm, pto, None, &pic);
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

extern "C" int LLVMSelfhostInitBackend(int argc, const char *const *argv, char **outError)
{
    if (outError)
        *outError = nullptr;
    if (!argv || argc < 1 || std::find(argv, argv + argc, nullptr) != argv + argc)
        return backendError(outError, "expected LLVM argv including the program name");

    std::lock_guard<std::mutex> lock(backendMutex);
    std::call_once(backendOnce, initializeBackendPasses);
    std::vector<std::string> args(argv, argv + argc);
    if (args == backendArgs)
        return 0;
    if (!backendArgs.empty())
        cl::ResetAllOptionOccurrences();
    // Some registered options store StringRefs into argv. Keep the backing
    // strings alive until the next reset, independently of the FFI caller.
    backendArgs = std::move(args);
    std::vector<const char *> pointers;
    pointers.reserve(backendArgs.size());
    for (const auto &arg : backendArgs)
        pointers.push_back(arg.c_str());
    std::string errors;
    raw_string_ostream os(errors);
    if (!cl::ParseCommandLineOptions(argc, pointers.data(), "", &os) ||
        DisableGCSupport + EnableBarrierOnly + EnableSafepointOnly > 1) {
        cl::ResetAllOptionOccurrences();
        backendArgs.clear();
        return backendError(outError, errors.empty() ? "incompatible Cangjie GC options" : errors);
    }
    if (CJPipeline)
        EnableGlobalISelOption = cl::BOU_FALSE;
    return 0;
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

    Module &m = *unwrap(module);
    if (cfg->triple && *cfg->triple)
        m.setTargetTriple(Triple::normalize(cfg->triple));
    Triple tt(m.getTargetTriple().empty() ? sys::getDefaultTargetTriple() : m.getTargetTriple());
    std::lock_guard<std::mutex> lock(backendMutex);
    if (backendArgs.empty())
        return backendError(outError, "initialize the LLVM backend before compiling");

    // Older Cangjie LLVM builds use this switch to put GC pointers in callee-saved
    // registers. Match llc's O0 guard so invoke statepoints spill before unwinding.
    // The pinned LLVM handles that decision per statepoint and has no such switch.
    ScopedBackendOption<bool> calleeSavedStackMap("enable-callee-saved-stackmap");
    ScopedBackendOption<unsigned> maxGCRegisters("max-registers-for-gc-values");
    ScopedBackendOption<bool> landingPadGCRegisters("use-registers-for-gc-values-in-landing-pad");
    ScopedBackendOption<bool> gcPointersInCSR("fixup-allow-gcptr-in-csr");
    const bool useCalleeSavedStackMap = CJPipeline && cfg->cgOptLevel != 0;
    calleeSavedStackMap.set(useCalleeSavedStackMap);
    if (!useCalleeSavedStackMap) {
        maxGCRegisters.set(0);
        landingPadGCRegisters.set(false);
        gcPointersInCSR.set(false);
    }

    // Restore the init-time values after passes that tune these options by opt level.
    ScopedBackendOption<int> maxRecursionInline("max-recursion-inline");
    ScopedBackendOption<int> countedLoopTripWidth("spp-counted-loop-trip-width");

    // opt.cpp overrides process globals for the duration of an ARM compile.
    const bool arm = tt.isARM() && CJPipeline;
    const bool barrier = EnableCJBarrierSplit, array = EnableCJNewArrayFast;
    const bool escape = CJDisableEscapeAnalysis, pea = CJDisablePEA;
    auto restoreArm = make_scope_exit([&] {
        if (arm) {
            EnableCJBarrierSplit = barrier;
            EnableCJNewArrayFast = array;
            CJDisableEscapeAnalysis = escape;
            CJDisablePEA = pea;
        }
    });
    if (arm) {
        EnableCJBarrierSplit = false;
        EnableCJNewArrayFast = false;
        CJDisableEscapeAnalysis = true;
        CJDisablePEA = true;
    }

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
    auto options = codegen::InitTargetOptionsFromCodeGenFlags(tt);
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
    m.setDataLayout(tm->createDataLayout());
    TargetLibraryInfoImpl tli(tt);
    applyBackendAttributes(m, cpu, featureString, framePointer);
    if (auto err = optimizeBackendModule(m, *tm, tli, *cfg))
        return backendError(outError, toString(std::move(err)));
    if (!errors.empty())
        return backendError(outError, errors);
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
