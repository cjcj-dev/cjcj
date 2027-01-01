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
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/CallGraph.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/CodeGen/CommandFlags.h"
#include "llvm/CodeGen/Passes.h"
#include "llvm/CodeGen/MachineModuleInfo.h"
#include "llvm/InitializePasses.h"
#include "llvm/IR/DiagnosticInfo.h"
#include "llvm/IR/DiagnosticPrinter.h"
#include "llvm/IR/EHPersonalities.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/LegacyPassManager.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Verifier.h"
#include "llvm/TargetParser/SubtargetFeature.h"
#include "llvm/MC/TargetRegistry.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/ProfileData/InstrProfReader.h"
#include "llvm/Passes/StandardInstrumentations.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Support/FileSystem.h"
#include "llvm/Support/MemoryBuffer.h"
#include "llvm/Support/xxhash.h"
#include "llvm/TargetParser/Host.h"
#include "llvm/Support/TargetSelect.h"
#include "llvm/Target/TargetLoweringObjectFile.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Target/TargetMachine.h"
#include "cjcj/CJPasses.h"
#include "cjcj/CJDirectRuntime.h"
#include "cjcj/Analysis/CJAliasAnalysis.h"

using namespace llvm;

struct LLVMSelfhostBackendConfig {
    const char *passes, *triple, *cpu, *features, *framePointer;
    int32_t cgOptLevel, relocMode, codeModel;
    uint8_t functionSections, dataSections, useDefaultDataSections, fastMathContract, verifyOut, freestanding;
    const char *pgoProfileFile;
    uint8_t pgoAction;
};

namespace llvm {
extern cl::opt<bool> DisableGCSupport, EnableBarrierOnly, EnableSafepointOnly;
}

namespace {
// CJBarrierLowering belongs to the target pipeline, after the last optimizer
// extension point. Let LLVM choose the ZGC fast paths, strengths, GCTibs and
// slow-call arguments first. Only the residual calls need ABI adaptation.
struct DirectRuntimeCalls final : ModulePass {
    static char ID;
    DirectRuntimeCalls() : ModulePass(ID) {}
    StringRef getPassName() const override { return "Cangjie direct runtime calls"; }

    bool runOnModule(Module &m) override {
        using namespace cjcj::direct_runtime;
        // Bootstrap SDKs can supply an older optimizer pass archive.
        bool changed = lower(m, Queries);
        changed |= lower(m, Generics);
        changed |= lower(m, Barriers);
        return changed;
    }
};
char DirectRuntimeCalls::ID;

class BackendPassManager final : public legacy::PassManager {
    bool direct;

public:
    explicit BackendPassManager(const Module &m) : direct(cjcj::direct_runtime::enabled(m)) {}

    void add(Pass *p) override {
        bool afterBarriers = direct && p->getPassID() == &CJBarrierLoweringID;
        legacy::PassManager::add(p);
        if (afterBarriers)
            legacy::PassManager::add(new DirectRuntimeCalls());
    }
};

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
    InitializeAllTargets();
    InitializeAllTargetMCs();
    InitializeAllAsmPrinters();
    InitializeAllAsmParsers();
    static codegen::RegisterCodeGenFlags flags;
    // LLVM 23 keeps EXT-TSP behind a hidden command-line option. The in-process
    // backend has no argv pass-through, so enable the registered option once
    // after CodeGen's option registry has been initialized. O0 still bypasses
    // the optimized block-placement machinery in LLVM's code generator.
    auto &registered = cl::getRegisteredOptions();
    auto it = registered.find("enable-ext-tsp-block-placement");
    if (it != registered.end())
        it->second->addOccurrence(0, "enable-ext-tsp-block-placement", "true");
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

void applyBackendAttributes(Module &m, StringRef cpu, StringRef features, StringRef framePointer,
                            const SmallPtrSetImpl<const Function *> &featuresAppliedTo)
{
    auto hasFeatureSuffix = [](StringRef existing, StringRef suffix) {
        return existing == suffix ||
               (existing.size() > suffix.size() && existing.ends_with(suffix) &&
                existing[existing.size() - suffix.size() - 1] == ',');
    };
    for (Function &f : m) {
        if (!framePointer.empty() && !f.hasFnAttribute("frame-pointer"))
            f.addFnAttr("frame-pointer", framePointer);
        // Optimization may already have appended these features; LLVM's helper
        // always appends, so avoid duplicating them on existing or cloned functions
        // while still populating newly synthesized functions.
        StringRef existing = f.getFnAttribute("target-features").getValueAsString();
        bool applied = !features.empty() &&
                       ((featuresAppliedTo.contains(&f) && !existing.empty()) ||
                        (!featuresAppliedTo.empty() && hasFeatureSuffix(existing, features)));
        codegen::setFunctionAttributes(f, cpu, applied ? StringRef() : features);
    }
}

static void stripPseudoCallsFromCGProfile(Module &m);

Error optimizeBackendModule(Module &m, TargetMachine *tm, const TargetLibraryInfoImpl &tli,
                           const LLVMSelfhostBackendConfig &cfg)
{
    LoopAnalysisManager lam;
    FunctionAnalysisManager fam;
    CGSCCAnalysisManager cgam;
    ModuleAnalysisManager mam;
    PassInstrumentationCallbacks pic;
    StandardInstrumentations si(m.getContext(), false, false);
    si.registerCallbacks(pic, &mam);
    // The frontend's in-process configuration historically used LLVM's
    // default<O*> spelling, while the Cangjie lowering pipeline is required
    // before LLVM instruction selection. Keep the public configuration
    // stable and route every default optimization spelling through the
    // Cangjie pipeline registered above.
    std::string pipeline = cfg.passes;
    static constexpr StringRef Levels[] = {"O0", "O1", "O2", "O3", "Os", "Oz"};
    static constexpr StringRef CangjieLevels[] = {"cangjie-o0", "cangjie-o1",
                                                   "cangjie-o2", "cangjie-o3",
                                                   "cangjie-os", "cangjie-oz"};
    for (size_t I = 0; I < std::size(Levels); ++I) {
        std::string Prefix = (Twine("default<") + Levels[I] + ">").str();
        if (StringRef(pipeline).starts_with(Prefix)) {
            pipeline.replace(0, Prefix.size(), CangjieLevels[I]);
            break;
        }
    }
    PipelineTuningOptions pto;
    // Keep Cangjie's in-process O2/O3 pipelines aligned with LLVM's native
    // optimizer defaults instead of relying on process-global command-line
    // state.
    pto.LoopVectorization = true;
    pto.SLPVectorization = true;
    pto.LoopInterleaving = true;
    pto.LoopUnrolling = true;
    // Only the size pipelines trade stack-trace identity for smaller code.
    pto.MergeFunctions = StringRef(pipeline).starts_with("cangjie-os") ||
                         StringRef(pipeline).starts_with("cangjie-oz");
    std::optional<PGOOptions> pgo;
    if (cfg.pgoAction == 1) {
        pgo.emplace(cfg.pgoProfileFile ? cfg.pgoProfileFile : "", "", "", "",
                    PGOOptions::IRInstr);
    } else if (cfg.pgoAction == 2) {
        if (!cfg.pgoProfileFile || !*cfg.pgoProfileFile)
            return createStringError(inconvertibleErrorCode(),
                                     "--pgo-use requires a .profdata file");
        auto reader = IndexedInstrProfReader::create(cfg.pgoProfileFile,
                                                     *vfs::getRealFileSystem());
        if (!reader)
            return reader.takeError();
        pgo.emplace(cfg.pgoProfileFile, "", "", "", PGOOptions::IRUse);
    }
    PassBuilder pb(tm, pto, std::move(pgo), &pic, vfs::getRealFileSystem());
    cjcj::registerCangjiePasses(pb);
    AAManager aa = pb.buildDefaultAAPipeline();
    aa.registerFunctionAnalysis<CangjieAA>();
    fam.registerPass([&] { return std::move(aa); });
    fam.registerPass([&] { return TargetLibraryAnalysis(tli); });
    pb.registerModuleAnalyses(mam);
    pb.registerCGSCCAnalyses(cgam);
    pb.registerFunctionAnalyses(fam);
    pb.registerLoopAnalyses(lam);
    pb.crossRegisterProxies(lam, fam, cgam, mam);

    ModulePassManager pm;
    if (auto err = pb.parsePassPipeline(pm, pipeline))
        return err;
    if (cfg.verifyOut)
        pm.addPass(VerifierPass(/*FatalErrors=*/false));
    pm.run(m, mam);
    stripPseudoCallsFromCGProfile(m);
    if (cfg.verifyOut) {
        auto result = mam.getResult<VerifierAnalysis>(m);
        if (result.IRBroken || result.DebugInfoBroken)
            return createStringError(inconvertibleErrorCode(), "invalid optimized LLVM module");
    }
    return Error::success();
}

static bool isCompilerExpandedPseudoCall(StringRef name)
{
    return name == "GetCJThreadIdForMutexOpt" ||
           name == "CJ_MCC_StackCheck" ||
           name == "CJ_Safepoint_Stub" ||
           name == "CJ_MRT_PreInitializePackage";
}

// CGProfilePass runs after CJSimpleOpt under --pgo-instr-use and records edges
// to pseudo-calls like GetCJThreadIdForMutexOpt that AsmPrinter expands inline
// without emitting a real call. Keeping those edges in .llvm.call-graph-profile
// registers an undefined COFF symbol that breaks Windows ld.lld linking.
static void stripPseudoCallsFromCGProfile(Module &m)
{
    NamedMDNode *flags = m.getModuleFlagsMetadata();
    if (!flags)
        return;
    for (unsigned i = 0; i < flags->getNumOperands(); ++i) {
        MDNode *flag = flags->getOperand(i);
        if (!flag || flag->getNumOperands() < 3)
            continue;
        auto *key = dyn_cast_or_null<MDString>(flag->getOperand(1));
        if (!key || key->getString() != "CG Profile")
            continue;
        auto *entries = dyn_cast_or_null<MDTuple>(flag->getOperand(2));
        if (!entries)
            continue;
        SmallVector<Metadata *, 16> kept;
        bool changed = false;
        for (const MDOperand &op : entries->operands()) {
            auto *edge = dyn_cast_or_null<MDNode>(op.get());
            bool drop = false;
            if (edge && edge->getNumOperands() >= 2) {
                for (unsigned k = 0; k < 2; ++k) {
                    if (auto *vm = dyn_cast_or_null<ValueAsMetadata>(edge->getOperand(k))) {
                        if (auto *fn = dyn_cast_or_null<Function>(vm->getValue())) {
                            if (isCompilerExpandedPseudoCall(fn->getName())) {
                                drop = true;
                                break;
                            }
                        }
                    }
                }
            }
            if (drop)
                changed = true;
            else
                kept.push_back(op.get());
        }
        if (changed)
            flag->replaceOperandWith(2, MDTuple::getDistinct(m.getContext(), kept));
    }
}

static bool isOptimizedElfTarget(const Triple &tt, int32_t cgOptLevel)
{
    return cgOptLevel >= 2 && tt.isOSLinux() && tt.isOSBinFormatELF() &&
           (tt.getArch() == Triple::x86_64 || tt.getArch() == Triple::aarch64);
}

static void markNonInterposableDefinitionsDSOLocal(Module &m)
{
    auto mark = [](GlobalValue &gv) {
        if (!gv.isDeclaration() &&
            (gv.hasLocalLinkage() || gv.hasHiddenVisibility() || gv.hasProtectedVisibility()))
            gv.setDSOLocal(true);
    };
    for (Function &f : m)
        mark(f);
    for (GlobalVariable &gv : m.globals())
        mark(gv);
}
} // namespace

// LLVMRunPasses uses a fresh PassBuilder without the out-of-tree CJ passes.
// Run individual CJ passes on a live module without invoking instruction selection.
extern "C" LLVMErrorRef LLVMSelfhostRunCJPasses(LLVMModuleRef module, const char *passes)
{
    Module &m = *unwrap(module);
    LLVMSelfhostBackendConfig cfg{};
    cfg.passes = passes;
    return wrap(optimizeBackendModule(m, nullptr, TargetLibraryInfoImpl(m.getTargetTriple()), cfg));
}

// LLVM 23 omits implicit dso_local and CJ store strength from printed IR.
extern "C" uint8_t LLVMSelfhostIsDSOLocal(LLVMValueRef value)
{
    return unwrap<GlobalValue>(value)->isDSOLocal();
}

extern "C" uint32_t LLVMSelfhostGetStoreCJStrength(LLVMValueRef store)
{
    return unwrap<StoreInst>(store)->getCJStoreStrength();
}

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

// Cache identity must distinguish local builds with the same version string.
// Map the running compiler only on first use and retain just the digest.
extern "C" const char *LLVMSelfhostCompilerIdentity()
{
    static const std::string identity = []() -> std::string {
#ifdef __linux__
        // An installed cjc may have been replaced since exec.
        const char *path = "/proc/self/exe";
#else
        auto path = sys::fs::getMainExecutable("cjc", reinterpret_cast<void *>(&LLVMSelfhostCompilerIdentity));
        if (path.empty()) return {};
#endif
        auto image = MemoryBuffer::getFile(path, /*IsText=*/false, /*RequiresNullTerminator=*/false);
        if (!image || !(*image)->getBufferSize()) return {};
        auto hash = xxh3_128bits(reinterpret_cast<const uint8_t *>((*image)->getBufferStart()),
                                 (*image)->getBufferSize());
        return LLVM_VERSION_STRING ":" + std::to_string(hash.high64) + ":" + std::to_string(hash.low64);
    }();
    return identity.c_str();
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
        scope_exit publish([&] {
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
    return TargetRegistry::lookupTarget(Triple(normalized), error) != nullptr ? 1u : 0u;
}

namespace cjcj::backend {
int compileModuleToObjectWithHost(LLVMModuleRef module, const LLVMSelfhostBackendConfig *cfg,
                                  const char *objPath, char **outError,
                                  StringRef (*getHostCPU)(),
                                  StringMap<bool> (*getHostFeatures)())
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
        m.setTargetTriple(Triple(Triple::normalize(cfg->triple)));
    std::string targetTriple = m.getTargetTriple().empty() ? sys::getDefaultTargetTriple() : m.getTargetTriple().str();
    Triple tt(targetTriple);

    // Match upstream tools (opt/llc/LTO): uniquing debug types by ODR identifier.
    // Codegen gives every member definition scoped in an identified composite
    // type a declaration, as the verifier requires in this mode.
    LLVMContext &ctx = m.getContext();
    ctx.enableDebugTypeODRUniquing();
    std::string errors;
    auto prior = ctx.getDiagnosticHandler();
    ctx.setDiagnosticHandler(std::make_unique<BackendDiagnostics>(errors));
    scope_exit restoreHandler([&] { ctx.setDiagnosticHandler(std::move(prior)); });

    std::string lookupError;
    const Target *target = TargetRegistry::lookupTarget(tt, lookupError);
    if (!target)
        return backendError(outError, lookupError);

    markNonInterposableDefinitionsDSOLocal(m);
    if (isOptimizedElfTarget(tt, cfg->cgOptLevel) && !m.getRtLibUseGOT())
        m.setRtLibUseGOT();

    auto options = codegen::InitTargetOptionsFromCodeGenFlags(tt);
    if (cfg->cgOptLevel >= 2 && !cfg->freestanding && tt.isOSBinFormatELF())
        options.EmitAddrsig = true;
    TargetLibraryInfoImpl tli{Triple(m.getTargetTriple())};
    StringRef cpu(cfg->cpu), framePointer(cfg->framePointer);
    bool explicitCPU = !cpu.empty() && cpu != "generic";
    SubtargetFeatures features;
    if (cpu == "native") {
        cpu = getHostCPU();
        auto host = getHostFeatures();
        for (const auto &f : host)
            features.AddFeature(f.first(), f.second);
    }
    SmallVector<StringRef, 8> requested;
    StringRef(cfg->features).split(requested, ',', -1, false);
    for (StringRef f : requested)
        features.AddFeature(f);
    std::string featureString = features.getString();
    SmallPtrSet<const Function *, 32> featuresAppliedTo;
    {
        // External opt -passes= keeps the module DataLayout and CodeGenOptLevel::None
        // (llvm/tools/opt/opt.cpp:384, 705-720) while forwarding explicit -mcpu and
        // -mattr options (packages/driver/src/ToolOptions.cj). Forward any explicit CPU
        // and non-empty target features to optTM so optimizer cost models and vector
        // widths match instruction selection even when the CPU stays "generic".
        std::unique_ptr<TargetMachine> optTM;
        std::string optCPU, optFeatures;
        if (Triple(m.getTargetTriple()).getArch() != Triple::UnknownArch) {
            optCPU = explicitCPU ? cpu.str() : codegen::getCPUStr();
            optFeatures = !featureString.empty() ? featureString : codegen::getFeaturesStr();
            optTM.reset(target->createTargetMachine(tt, optCPU, optFeatures, options,
                codegen::getExplicitRelocModel(), codegen::getExplicitCodeModel(), CodeGenOptLevel::None));
            if (!optTM)
                return backendError(outError, "could not create LLVM optimizer target machine");
        }
        if (!featureString.empty() && optFeatures == featureString) {
            for (const Function &f : m)
                featuresAppliedTo.insert(&f);
        }
        codegen::setFunctionAttributes(m, optCPU, optFeatures);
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
    std::optional<Reloc::Model> reloc;
    if (cfg->relocMode)
        reloc = cfg->relocMode == 1 ? Reloc::Static : Reloc::PIC_;
    auto model = m.getCodeModel();
    if (cfg->codeModel)
        model = CodeModel::Large;
    std::unique_ptr<TargetMachine> tm(target->createTargetMachine(tt, cpu, featureString, options,
        reloc, model, static_cast<CodeGenOptLevel>(cfg->cgOptLevel)));
    if (!tm)
        return backendError(outError, "could not create LLVM target machine");
    // Match llc's CJ instruction selector on targets defaulting to GlobalISel.
    tm->setGlobalISel(false);
    m.setDataLayout(tm->createDataLayout());
    stripPseudoCallsFromCGProfile(m);
    applyBackendAttributes(m, cpu, featureString, framePointer, featuresAppliedTo);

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
    scope_exit discard([&] { consumeError(tmp->discard()); });
    {
        raw_fd_ostream os(tmp->FD, false);
        BackendPassManager pm(m);
        pm.add(new TargetLibraryInfoWrapperPass(tli));
        auto *mmi = new MachineModuleInfoWrapperPass(tm.get());
        if (tm->addPassesToEmitFile(pm, os, nullptr, CodeGenFileType::ObjectFile, false, mmi))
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
} // namespace cjcj::backend

// M and its LLVMContext belong to the calling worker, and may be mutated.
extern "C" int LLVMSelfhostCompileModuleToObject(LLVMModuleRef module, const LLVMSelfhostBackendConfig *cfg,
                                                  const char *objPath, char **outError)
{
    return cjcj::backend::compileModuleToObjectWithHost(
        module, cfg, objPath, outError, &sys::getHostCPUName, &sys::getHostCPUFeatures);
}
