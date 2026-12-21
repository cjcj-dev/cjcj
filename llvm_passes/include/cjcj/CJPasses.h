#ifndef CJCJ_LLVM_PUBLIC_CJ_PASSES_H
#define CJCJ_LLVM_PUBLIC_CJ_PASSES_H
namespace llvm { class PassBuilder; }
namespace cjcj {
void registerCangjiePasses(llvm::PassBuilder &PB);
void registerCangjiePipeline(llvm::PassBuilder &PB);
}
#endif
