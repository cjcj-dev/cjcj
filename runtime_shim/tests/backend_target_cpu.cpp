// Build with the shim's LLVM headers and flags and the selected libLLVM soname.
// Checks that an explicit CPU reaches the optimizer and that defaults do not change.
#include "llvm-c/Core.h"
#include "llvm/ADT/StringMap.h"
#include "llvm/AsmParser/Parser.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/Module.h"
#include "llvm/Support/SourceMgr.h"
#include "llvm/Support/raw_ostream.h"

#include <cstdio>
#include <unistd.h>

using namespace llvm;

struct LLVMSelfhostBackendConfig {
    const char *passes, *triple, *cpu, *features, *framePointer;
    int32_t cgOptLevel, relocMode, codeModel;
    uint8_t functionSections, dataSections, useDefaultDataSections, fastMathContract, verifyOut, freestanding;
    const char *pgoProfileFile;
    uint8_t pgoAction;
};

extern "C" int LLVMSelfhostInitBackend(int argc, const char *const *argv, char **outError);
extern "C" int LLVMSelfhostCompileModuleToObject(
    LLVMModuleRef module, const LLVMSelfhostBackendConfig *cfg, const char *objPath, char **outError);

namespace cjcj::backend {
int compileModuleToObjectWithHost(LLVMModuleRef module, const LLVMSelfhostBackendConfig *cfg,
                                  const char *objPath, char **outError,
                                  StringRef (*getHostCPU)(),
                                  StringMap<bool> (*getHostFeatures)());
}

namespace {
constexpr StringLiteral input = R"(
    define void @add(ptr noalias %out, ptr noalias %in) {
    entry:
      br label %loop
    loop:
      %i = phi i64 [0, %entry], [%next, %loop]
      %from = getelementptr i32, ptr %in, i64 %i
      %to = getelementptr i32, ptr %out, i64 %i
      %value = load i32, ptr %from, align 4
      %sum = add i32 %value, 7
      store i32 %sum, ptr %to, align 4
      %next = add i64 %i, 1
      %done = icmp eq i64 %next, 4096
      br i1 %done, label %exit, label %loop
    exit:
      ret void
    }
)";

struct Result {
    unsigned vectorBits = 0;
    std::string cpu, features, framePointer;
};

StringRef genericHostCPU() { return "generic"; }

// A module supplied through the C API need not carry a data layout. InstCombine
// must fold the pointer stride using the requested target, not the host default.
bool checkPointerStride(const char *triple, unsigned expected, const std::string &path)
{
    LLVMContext context;
    SMDiagnostic diagnostic;
    auto module = parseAssemblyString(R"(
        define i32 @stride() {
          %next = getelementptr ptr, ptr null, i32 1
          %bytes = ptrtoint ptr %next to i32
          ret i32 %bytes
        }
    )", diagnostic, context);
    if (!module) {
        diagnostic.print("backend_target_cpu", errs());
        return false;
    }
    LLVMSelfhostBackendConfig config{"function(instcombine)", triple, "", "", "",
        2, 0, 0, 0, 0, 1, 0, 1, 0, "", 0};
    char *error = nullptr;
    if (LLVMSelfhostCompileModuleToObject(wrap(module.get()), &config, path.c_str(), &error)) {
        errs() << "compile failed: " << (error ? error : "unknown") << '\n';
        LLVMDisposeMessage(error);
        return false;
    }
    auto *ret = cast<ReturnInst>(module->getFunction("stride")->getEntryBlock().getTerminator());
    auto *stride = dyn_cast<ConstantInt>(ret->getReturnValue());
    if (stride && stride->equalsInt(expected))
        return true;
    errs() << triple << ": expected stride " << expected << ", got " << *ret << '\n';
    return false;
}

StringMap<bool> avx2HostFeatures()
{
    StringMap<bool> features;
    features["avx2"] = true;
    return features;
}

Result compile(const char *cpu, const char *features, const std::string &path,
               StringRef existingFeatures = "", const char *framePointer = "",
               bool useGenericAvx2Host = false)
{
    LLVMContext context;
    SMDiagnostic diagnostic;
    auto module = parseAssemblyString(input, diagnostic, context);
    if (!module) {
        diagnostic.print("backend_target_cpu", errs());
        exit(1);
    }
    if (!existingFeatures.empty())
        module->getFunction("add")->addFnAttr("target-features", existingFeatures);
    LLVMSelfhostBackendConfig config{"default<O2>", "x86_64-unknown-linux-gnu", cpu, features, framePointer,
        2, 2, 0, 0, 0, 1, 0, 1, 0, "", 0};
    char *error = nullptr;
    int rc = useGenericAvx2Host
                 ? cjcj::backend::compileModuleToObjectWithHost(
                       wrap(module.get()), &config, path.c_str(), &error, &genericHostCPU, &avx2HostFeatures)
                 : LLVMSelfhostCompileModuleToObject(wrap(module.get()), &config, path.c_str(), &error);
    if (rc) {
        errs() << "compile failed: " << (error ? error : "unknown") << '\n';
        exit(1);
    }
    Result result;
    Function &f = *module->getFunction("add");
    result.cpu = f.getFnAttribute("target-cpu").getValueAsString().str();
    result.features = f.getFnAttribute("target-features").getValueAsString().str();
    result.framePointer = f.getFnAttribute("frame-pointer").getValueAsString().str();
    for (BasicBlock &block : f)
        for (Instruction &inst : block)
            if (auto *vector = dyn_cast<FixedVectorType>(inst.getType()))
                result.vectorBits = std::max<unsigned>(result.vectorBits, vector->getPrimitiveSizeInBits());
    return result;
}

bool check(const char *cpu, const char *features, unsigned bits, StringRef expectedCPU, const std::string &path,
           StringRef existingFeatures = "", StringRef expectedFeatures = "", const char *framePointer = "",
           bool useGenericAvx2Host = false)
{
    Result result = compile(cpu, features, path, existingFeatures, framePointer, useGenericAvx2Host);
    StringRef wantFeatures = expectedFeatures.empty() && existingFeatures.empty() ? StringRef(features) : expectedFeatures;
    bool ok = result.vectorBits == bits && result.cpu == expectedCPU && result.features == wantFeatures &&
              result.framePointer == framePointer;
    outs() << (ok ? "PASS" : "FAIL") << " cpu='" << cpu << "' features='" << features
           << "' existing='" << existingFeatures << "' host=" << (useGenericAvx2Host ? "generic+avx2" : "real")
           << " vector=" << result.vectorBits << " (want " << bits << ") attrs='" << result.cpu << "','"
           << result.features << "' (want '" << expectedCPU << "','" << wantFeatures << "') fp='"
           << result.framePointer << "'\n";
    return ok;
}
}

int main()
{
    const char *args[] = {"backend_target_cpu"};
    char *error = nullptr;
    if (LLVMSelfhostInitBackend(1, args, &error)) {
        errs() << "init failed: " << (error ? error : "unknown") << '\n';
        return 1;
    }
    std::string path = "/tmp/backend_target_cpu." + std::to_string(getpid()) + ".o";
    bool ok = check("", "", 128, "", path);
    ok &= checkPointerStride("x86_64-unknown-linux-gnu", 8, path);
    ok &= checkPointerStride("wasm32-unknown-wasi", 4, path);
    ok &= check("generic", "", 128, "generic", path);
    ok &= check("generic", "+avx2", 256, "generic", path);
    ok &= check("generic", "+avx2,-avx", 128, "generic", path);
    ok &= check("haswell", "", 256, "haswell", path);
    ok &= check("x86-64", "+avx2", 256, "x86-64", path);
    // Pre-existing target-features must receive requested features exactly once, not twice.
    ok &= check("skylake", "-avx", 128, "skylake", path, "+avx", "+avx,-avx", "non-leaf");
    ok &= check("x86-64", "+avx2", 256, "x86-64", path, "+avx", "+avx,+avx2");
    ok &= check("generic", "-avx", 128, "generic", path, "+avx", "+avx,-avx");
    // --target-cpu=native must preserve host features on optTM even when host CPU name is "generic".
    ok &= check("native", "", 256, "generic", path, "", "+avx2", "", true);
    ok &= check("native", "", 256, "generic", path, "+avx", "+avx,+avx2", "", true);
    std::remove(path.c_str());
    return ok ? 0 : 1;
}
