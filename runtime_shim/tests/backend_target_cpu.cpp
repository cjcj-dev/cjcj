// Build with the shim's LLVM headers and flags and the selected libLLVM soname.
// Checks that an explicit CPU reaches the optimizer and that defaults do not change.
#include "llvm-c/Core.h"
#include "llvm/AsmParser/Parser.h"
#include "llvm/IR/Function.h"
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
    uint8_t functionSections, dataSections, useDefaultDataSections, fastMathContract, verifyOut;
};

extern "C" int LLVMSelfhostInitBackend(int argc, const char *const *argv, char **outError);
extern "C" int LLVMSelfhostCompileModuleToObject(
    LLVMModuleRef module, const LLVMSelfhostBackendConfig *cfg, const char *objPath, char **outError);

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
    std::string cpu, features;
};

Result compile(const char *cpu, const char *features, const std::string &path)
{
    LLVMContext context;
    SMDiagnostic diagnostic;
    auto module = parseAssemblyString(input, diagnostic, context);
    if (!module) {
        diagnostic.print("backend_target_cpu", errs());
        exit(1);
    }
    LLVMSelfhostBackendConfig config{"default<O2>", "x86_64-unknown-linux-gnu", cpu, features, "",
        2, 2, 0, 0, 0, 1, 0, 1};
    char *error = nullptr;
    if (LLVMSelfhostCompileModuleToObject(wrap(module.get()), &config, path.c_str(), &error)) {
        errs() << "compile failed: " << (error ? error : "unknown") << '\n';
        exit(1);
    }
    Result result;
    Function &f = *module->getFunction("add");
    result.cpu = f.getFnAttribute("target-cpu").getValueAsString().str();
    result.features = f.getFnAttribute("target-features").getValueAsString().str();
    for (BasicBlock &block : f)
        for (Instruction &inst : block)
            if (auto *vector = dyn_cast<FixedVectorType>(inst.getType()))
                result.vectorBits = std::max<unsigned>(result.vectorBits, vector->getPrimitiveSizeInBits());
    return result;
}

bool check(const char *cpu, const char *features, unsigned bits, StringRef expectedCPU, const std::string &path)
{
    Result result = compile(cpu, features, path);
    bool ok = result.vectorBits == bits && result.cpu == expectedCPU && result.features == features;
    outs() << (ok ? "PASS" : "FAIL") << " cpu='" << cpu << "' features='" << features << "' vector=" << result.vectorBits
           << " (want " << bits << ") attrs='" << result.cpu << "','" << result.features << "'\n";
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
    ok &= check("generic", "", 128, "generic", path);
    ok &= check("generic", "+avx2", 128, "generic", path);
    ok &= check("haswell", "", 256, "haswell", path);
    ok &= check("x86-64", "+avx2", 256, "x86-64", path);
    std::remove(path.c_str());
    return ok ? 0 : 1;
}
