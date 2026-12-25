// Browser-ready LLVM 23 WebAssembly backend + Cangjie pass pipeline + wasm-ld driver.
// Compiled via Emscripten (em++) into llvm-wasm-backend.{wasm,mjs}.
//
// Exposes a minimal C ABI over Emscripten MEMFS:
//   - cj_llvm_wasm_init(): initialize WebAssembly target & pass registries once
//   - cj_llvm_wasm_compile_ir(): parse .ll/.bc -> Cangjie + LLVM opt -> WebAssembly .o
//   - cj_llvm_wasm_link(): invoke lld::wasm::link with clean re-entrant teardown
//   - cj_llvm_wasm_cleanup_lld(): defensive teardown if lld::fatal unwound via exit()
//   - cj_llvm_wasm_last_stderr() / stdout() / opt_ms() / codegen_ms()

#include <chrono>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#ifdef __EMSCRIPTEN__
#include <emscripten/emscripten.h>
#define CJ_WASM_EXPORT extern "C" EMSCRIPTEN_KEEPALIVE
#else
#define CJ_WASM_EXPORT extern "C"
#endif

#include "cjcj/Analysis/CJAliasAnalysis.h"
#include "cjcj/CJPasses.h"
#include "lld/Common/CommonLinkerContext.h"
#include "lld/Common/Driver.h"
#include "llvm/ADT/ArrayRef.h"
#include "llvm/ADT/ScopeExit.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/ADT/StringRef.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/CGSCCPassManager.h"
#include "llvm/Analysis/LoopAnalysisManager.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/CodeGen/CommandFlags.h"
#include "llvm/CodeGen/MachineModuleInfo.h"
#include "llvm/IR/DiagnosticInfo.h"
#include "llvm/IR/DiagnosticPrinter.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/LegacyPassManager.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/PassManager.h"
#include "llvm/IR/Verifier.h"
#include "llvm/IRReader/IRReader.h"
#include "llvm/MC/TargetRegistry.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/Passes/StandardInstrumentations.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Support/Error.h"
#include "llvm/Support/FileSystem.h"
#include "llvm/Support/SourceMgr.h"
#include "llvm/Support/TargetSelect.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/Target/TargetLoweringObjectFile.h"
#include "llvm/Target/TargetMachine.h"
#include "llvm/TargetParser/SubtargetFeature.h"
#include "llvm/TargetParser/Triple.h"

LLD_HAS_DRIVER(wasm)

namespace llvm::WebAssembly {
extern cl::opt<bool> WasmUseLegacyEH;
}

using namespace llvm;

namespace {

bool g_initialized = false;
std::string g_lastStderr;
std::string g_lastStdout;
double g_lastOptMs = 0.0;
double g_lastCodegenMs = 0.0;

struct CaptureDiagnostics : DiagnosticHandler {
  std::string &errors;
  explicit CaptureDiagnostics(std::string &errors) : errors(errors) {}
  bool handleDiagnostics(const DiagnosticInfo &info) override {
    if (info.getSeverity() != DS_Error)
      return false;
    raw_string_ostream os(errors);
    DiagnosticPrinterRawOStream printer(os);
    info.print(printer);
    os << '\n';
    return true;
  }
};

void ensureInitialized() {
  if (g_initialized)
    return;
  LLVMInitializeWebAssemblyTargetInfo();
  LLVMInitializeWebAssemblyTarget();
  LLVMInitializeWebAssemblyTargetMC();
  LLVMInitializeWebAssemblyAsmPrinter();
  LLVMInitializeWebAssemblyAsmParser();
  static codegen::RegisterCodeGenFlags flags;
  g_initialized = true;
}

void applyBackendAttributes(
    Module &m, StringRef cpu, StringRef features, StringRef framePointer,
    const SmallPtrSetImpl<const Function *> &featuresAppliedTo) {
  auto hasFeatureSuffix = [](StringRef existing, StringRef suffix) {
    return existing == suffix ||
           (existing.size() > suffix.size() && existing.ends_with(suffix) &&
            existing[existing.size() - suffix.size() - 1] == ',');
  };
  for (Function &f : m) {
    if (!framePointer.empty() && !f.hasFnAttribute("frame-pointer"))
      f.addFnAttr("frame-pointer", framePointer);
    StringRef existing = f.getFnAttribute("target-features").getValueAsString();
    bool applied = !features.empty() &&
                   ((featuresAppliedTo.contains(&f) && !existing.empty()) ||
                    (!featuresAppliedTo.empty() &&
                     hasFeatureSuffix(existing, features)));
    codegen::setFunctionAttributes(f, cpu, applied ? StringRef() : features);
  }
}

std::string normalizePipeline(StringRef requested) {
  if (requested.empty())
    return "cangjie-o2";
  std::string pipeline = requested.str();
  static constexpr StringRef Levels[] = {"O0", "O1", "O2", "O3", "Os", "Oz"};
  static constexpr StringRef CangjieLevels[] = {"cangjie-o0", "cangjie-o1",
                                                "cangjie-o2", "cangjie-o3",
                                                "cangjie-os", "cangjie-oz"};
  for (size_t i = 0; i < std::size(Levels); ++i) {
    if (pipeline == Levels[i])
      return CangjieLevels[i].str();
  }
  return pipeline;
}

Error optimizeModule(Module &m, TargetMachine *tm,
                     const TargetLibraryInfoImpl &tli, StringRef pipelineStr,
                     bool verifyOut, std::string &verifyErr) {
  LoopAnalysisManager lam;
  FunctionAnalysisManager fam;
  CGSCCAnalysisManager cgam;
  ModuleAnalysisManager mam;
  PassInstrumentationCallbacks pic;
  StandardInstrumentations si(m.getContext(), false, false);
  si.registerCallbacks(pic, &mam);

  std::string pipeline = normalizePipeline(pipelineStr);
  PipelineTuningOptions pto;
  pto.LoopVectorization = true;
  pto.SLPVectorization = true;
  pto.LoopInterleaving = true;
  pto.LoopUnrolling = true;
  pto.MergeFunctions = StringRef(pipeline).starts_with("cangjie-os") ||
                       StringRef(pipeline).starts_with("cangjie-oz");

  PassBuilder pb(tm, pto, std::nullopt, &pic);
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
  pm.run(m, mam);
  if (verifyOut) {
    raw_string_ostream vos(verifyErr);
    if (verifyModule(m, &vos))
      return createStringError(inconvertibleErrorCode(),
                               "invalid optimized LLVM module");
  }
  return Error::success();
}

double elapsedMs(std::chrono::steady_clock::time_point start) {
  auto end = std::chrono::steady_clock::now();
  return std::chrono::duration<double, std::milli>(end - start).count();
}

} // namespace

CJ_WASM_EXPORT int cj_llvm_wasm_init() {
  ensureInitialized();
  return 0;
}

CJ_WASM_EXPORT const char *cj_llvm_wasm_version() {
  return "llvm-23.1.8-wasm32-cjcj-0.0.8";
}

CJ_WASM_EXPORT const char *cj_llvm_wasm_last_stderr() {
  return g_lastStderr.c_str();
}

CJ_WASM_EXPORT const char *cj_llvm_wasm_last_stdout() {
  return g_lastStdout.c_str();
}

CJ_WASM_EXPORT double cj_llvm_wasm_last_opt_ms() { return g_lastOptMs; }

CJ_WASM_EXPORT double cj_llvm_wasm_last_codegen_ms() { return g_lastCodegenMs; }

CJ_WASM_EXPORT void cj_llvm_wasm_cleanup_lld() {
  if (lld::hasContext())
    lld::CommonLinkerContext::destroy();
}

CJ_WASM_EXPORT int cj_llvm_wasm_compile_ir(const char *irPath,
                                           const char *objPath,
                                           const char *tripleCStr,
                                           const char *cpuCStr,
                                           const char *featuresCStr,
                                           const char *pipelineCStr,
                                           int cgOptLevel, int verifyOut,
                                           int useLegacyEh) {
  ensureInitialized();
  g_lastStderr.clear();
  g_lastStdout.clear();
  g_lastOptMs = 0.0;
  g_lastCodegenMs = 0.0;

  if (!irPath || !*irPath || !objPath || !*objPath) {
    g_lastStderr = "error: irPath and objPath are required\n";
    return 1;
  }
  if (cgOptLevel < 0 || cgOptLevel > 3)
    cgOptLevel = 2;

  llvm::WebAssembly::WasmUseLegacyEH = (useLegacyEh != 0);

  LLVMContext ctx;
  ctx.enableDebugTypeODRUniquing();
  std::string diagErrors;
  ctx.setDiagnosticHandler(std::make_unique<CaptureDiagnostics>(diagErrors));

  SMDiagnostic smDiag;
  std::unique_ptr<Module> mod = parseIRFile(irPath, smDiag, ctx);
  if (!mod) {
    raw_string_ostream os(g_lastStderr);
    smDiag.print("llvm-wasm-backend", os, /*ShowColors=*/false);
    if (!diagErrors.empty())
      os << diagErrors;
    return 2;
  }

  StringRef reqTriple = (tripleCStr && *tripleCStr)
                            ? StringRef(tripleCStr)
                            : StringRef("wasm32-unknown-unknown");
  if (!reqTriple.empty())
    mod->setTargetTriple(Triple(Triple::normalize(reqTriple)));
  else if (mod->getTargetTriple().empty())
    mod->setTargetTriple(Triple("wasm32-unknown-unknown"));

  Triple tt(mod->getTargetTriple());
  std::string lookupError;
  const Target *target = TargetRegistry::lookupTarget(tt, lookupError);
  if (!target) {
    g_lastStderr = "error: target lookup failed: " + lookupError + "\n";
    return 3;
  }

  TargetOptions options = codegen::InitTargetOptionsFromCodeGenFlags(tt);
  TargetLibraryInfoImpl tli{tt};

  StringRef cpu = (cpuCStr && *cpuCStr) ? StringRef(cpuCStr) : StringRef("generic");
  StringRef rawFeatures = (featuresCStr && *featuresCStr) ? StringRef(featuresCStr) : StringRef();
  SubtargetFeatures features;
  SmallVector<StringRef, 16> requested;
  rawFeatures.split(requested, ',', -1, false);
  for (StringRef f : requested)
    features.AddFeature(f.trim());
  std::string featureString = features.getString();

  // Phase 1: Cangjie + LLVM optimization pipeline (New Pass Manager)
  auto tOptStart = std::chrono::steady_clock::now();
  SmallPtrSet<const Function *, 32> featuresAppliedTo;
  {
    std::string optCPU = (cpu != "generic") ? cpu.str() : std::string();
    std::unique_ptr<TargetMachine> optTM(target->createTargetMachine(
        tt, optCPU, featureString, options, Reloc::Static, std::nullopt,
        CodeGenOptLevel::None));
    if (!optTM) {
      g_lastStderr = "error: could not create WebAssembly optimizer TargetMachine\n";
      return 4;
    }
    if (!featureString.empty()) {
      for (const Function &f : *mod)
        featuresAppliedTo.insert(&f);
    }
    codegen::setFunctionAttributes(*mod, optCPU, featureString);

    std::string verifyErr;
    StringRef pipeline =
        (pipelineCStr && *pipelineCStr) ? StringRef(pipelineCStr) : StringRef("cangjie-o2");
    if (auto err = optimizeModule(*mod, optTM.get(), tli, pipeline,
                                  verifyOut != 0, verifyErr)) {
      g_lastStderr = "error: optimization pipeline failed: " +
                     toString(std::move(err)) + "\n";
      if (!verifyErr.empty())
        g_lastStderr += verifyErr;
      if (!diagErrors.empty())
        g_lastStderr += diagErrors;
      return 5;
    }
    if (!diagErrors.empty()) {
      g_lastStderr = diagErrors;
      return 5;
    }
  }
  g_lastOptMs = elapsedMs(tOptStart);

  // Phase 2: WebAssembly object emission (llc equivalent)
  auto tCgStart = std::chrono::steady_clock::now();
  options.ObjectFilenameForDebug = objPath;
  options.MCOptions.AsmVerbose = false;
  options.MCOptions.PreserveAsmComments = false;
  std::unique_ptr<TargetMachine> tm(target->createTargetMachine(
      tt, cpu, featureString, options, Reloc::Static, std::nullopt,
      static_cast<CodeGenOptLevel>(cgOptLevel)));
  if (!tm) {
    g_lastStderr = "error: could not create WebAssembly codegen TargetMachine\n";
    return 6;
  }
  tm->setGlobalISel(false);
  mod->setDataLayout(tm->createDataLayout());
  applyBackendAttributes(*mod, cpu, featureString, "non-leaf",
                         featuresAppliedTo);

  std::error_code ec;
  raw_fd_ostream os(objPath, ec, sys::fs::OF_None);
  if (ec) {
    g_lastStderr = "error: cannot open object output '" + std::string(objPath) +
                   "': " + ec.message() + "\n";
    return 7;
  }

  legacy::PassManager pm;
  pm.add(new TargetLibraryInfoWrapperPass(tli));
  auto *mmi = new MachineModuleInfoWrapperPass(tm.get());
  if (tm->addPassesToEmitFile(pm, os, nullptr, CodeGenFileType::ObjectFile,
                              /*DisableVerify=*/false, mmi)) {
    g_lastStderr = "error: WebAssembly target cannot emit object files\n";
    return 8;
  }
  const_cast<TargetLoweringObjectFile *>(tm->getObjFileLowering())
      ->Initialize(mmi->getMMI().getContext(), *tm);
  pm.run(*mod);
  os.flush();
  if (os.has_error()) {
    auto writeEc = os.error();
    os.clear_error();
    g_lastStderr = "error: failed writing object file: " + writeEc.message() + "\n";
    return 9;
  }
  if (!diagErrors.empty()) {
    g_lastStderr = diagErrors;
    return 10;
  }
  g_lastCodegenMs = elapsedMs(tCgStart);
  return 0;
}

CJ_WASM_EXPORT int cj_llvm_wasm_link(int argc, const char *const *argv) {
  ensureInitialized();
  g_lastStderr.clear();
  g_lastStdout.clear();

  if (argc < 1 || !argv) {
    g_lastStderr = "error: wasm-ld requires argv\n";
    return 1;
  }

  // Ensure any leftover context from a prior interrupted link is released.
  if (lld::hasContext())
    lld::CommonLinkerContext::destroy();

  scope_exit cleanup([] {
    if (lld::hasContext())
      lld::CommonLinkerContext::destroy();
  });

  raw_string_ostream outOS(g_lastStdout);
  raw_string_ostream errOS(g_lastStderr);
  bool ok = lld::wasm::link(ArrayRef<const char *>(argv, static_cast<size_t>(argc)),
                            outOS, errOS, /*exitEarly=*/false,
                            /*disableOutput=*/false);
  outOS.flush();
  errOS.flush();
  return ok ? 0 : 1;
}
