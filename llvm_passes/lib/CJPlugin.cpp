#include "cjcj/CJPasses.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/Plugins/PassPlugin.h"

using namespace llvm;

extern "C" LLVM_ATTRIBUTE_WEAK PassPluginLibraryInfo llvmGetPassPluginInfo() {
  return {LLVM_PLUGIN_API_VERSION, "cjcj-llvm-passes", LLVM_VERSION_STRING,
          [](PassBuilder &PB) { cjcj::registerCangjiePasses(PB); }};
}
