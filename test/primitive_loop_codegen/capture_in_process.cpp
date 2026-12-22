// Capture the actual in-process module at the optimizer and codegen boundaries.
// --save-temps disables that backend, so this probe is loaded only by the smoke.
#include <cstdlib>
#include <dlfcn.h>
#include <string>
#include <system_error>

#include "llvm/Bitcode/BitcodeWriter.h"
#include "llvm/CodeGen/CommandFlags.h"
#include "llvm/IR/LegacyPassManager.h"
#include "llvm/IR/Module.h"
#include "llvm/Support/ErrorHandling.h"
#include "llvm/Support/raw_ostream.h"

namespace {
void capture(const llvm::Module &module, const char *name)
{
    const auto *directory = std::getenv("CJCJ_TEST_IR_DIR");
    const auto *anchor = std::getenv("CJCJ_TEST_IR_ANCHOR");
    if (!directory || !module.getFunction(anchor ? anchor : "_CN7default10checkedSumHlll"))
        return;
    std::error_code error;
    llvm::raw_fd_ostream output(std::string(directory) + "/" + name, error);
    if (error)
        llvm::report_fatal_error(error.message().c_str());
    llvm::WriteBitcodeToFile(module, output);
}

template <typename T> T nextSymbol(const char *name)
{
    auto *symbol = dlsym(RTLD_NEXT, name);
    if (!symbol)
        llvm::report_fatal_error(dlerror());
    return reinterpret_cast<T>(symbol);
}
} // namespace

void llvm::codegen::setFunctionAttributes(Module &module, StringRef cpu, StringRef features, StringRef tuneCPU)
{
    using SetAttrs = void (*)(Module &, StringRef, StringRef, StringRef);
    static auto original =
        nextSymbol<SetAttrs>("_ZN4llvm7codegen21setFunctionAttributesERNS_6ModuleENS_9StringRefES3_S3_");
    capture(module, "main.bc");
    original(module, cpu, features, tuneCPU);
}

bool llvm::legacy::PassManager::run(Module &module)
{
    using Run = bool (*)(PassManager *, Module &);
    static auto original = nextSymbol<Run>("_ZN4llvm6legacy11PassManager3runERNS_6ModuleE");
    capture(module, "main.opt.bc");
    return original(this, module);
}
