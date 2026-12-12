// Build with the shim's LLVM headers and flags, -pthread and -lLLVM-15.
// Run with --tsan to also instrument atomic operations in the emitted code.
#include "../cjc_llvm_backend.cpp"
#include "llvm/ADT/StringExtras.h"
#include "llvm/AsmParser/Parser.h"
#include "llvm/IR/ValueHandle.h"
#include "llvm/Support/MemoryBuffer.h"
#include "llvm/Support/SHA256.h"
#include "llvm/Support/SourceMgr.h"

#include <array>
#include <chrono>
#include <thread>

namespace {
// The memset spans both fields, so CJ SROA must track the GC slot when
// partitioning the alloca. The root survives both edges of the invoke.
constexpr StringLiteral input = R"(
    declare void @llvm.cj.memset(ptr, i8, i64, i1)
    declare void @poll() gc "cangjie"
    declare i32 @personality(...)
    @counter = global i64 0
    define ptr addrspace(1) @probe(ptr addrspace(1) %root, i32 %n)
        gc "cangjie" personality ptr @personality {
    entry:
      %pair = alloca { i64, ptr addrspace(1) }
      call void @llvm.cj.memset(ptr %pair, i8 0, i64 16, i1 false)
      %slot = getelementptr { i64, ptr addrspace(1) }, ptr %pair, i32 0, i32 1
      store ptr addrspace(1) %root, ptr %slot
      br label %loop
    loop:
      %i = phi i32 [0, %entry], [%next, %loop]
      %next = add i32 %i, 1
      store volatile i32 %next, ptr %pair
      %done = icmp eq i32 %next, %n
      br i1 %done, label %call, label %loop
    call:
      %live = load ptr addrspace(1), ptr %slot
      store atomic i64 1, ptr @counter release, align 8
      invoke void @poll() to label %normal unwind label %unwind
    normal:
      ret ptr addrspace(1) %live
    unwind:
      %pad = landingpad token cleanup
      %derived = getelementptr i8, ptr addrspace(1) %live, i64 8
      ret ptr addrspace(1) %derived
    }
)";

constexpr unsigned workers = 8;
constexpr unsigned rounds = 4;
constexpr const char *triples[] = {"x86_64-unknown-linux-gnu", "aarch64-unknown-linux-gnu"};
constexpr unsigned cases = 2 * std::size(triples);

struct RegistrationCheck : PassRegistrationListener {
    std::atomic<bool> late{false};

    void passRegistered(const PassInfo *pass) override
    {
        errs() << "pass registered after initialization: " << pass->getPassName() << '\n';
        late = true;
    }
};

// Wait inside statepoint rewriting on the first round. A serialized backend
// cannot pass this check even if parsing and file reads happen concurrently.
class InvokeObserver : public CallbackVH {
    std::atomic<unsigned> *arrived;

public:
    bool overlapped = false;

    InvokeObserver(Function &poll, std::atomic<unsigned> *arrived)
        : CallbackVH(arrived ? poll.user_back() : nullptr), arrived(arrived) {}

    void deleted() override
    {
        CallbackVH::deleted();
        auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(10);
        ++*arrived;
        while (*arrived < workers && std::chrono::steady_clock::now() < deadline)
            std::this_thread::yield();
        overlapped = *arrived == workers;
    }
};

std::string compile(unsigned index, const std::string &path, bool tsan, std::atomic<unsigned> *arrived = nullptr)
{
    LLVMContext context;
    SMDiagnostic diagnostic;
    auto module = parseAssemblyString(input, diagnostic, context);
    if (!module) {
        diagnostic.print("parallel_backend", errs());
        return {};
    }

    LLVMSelfhostBackendConfig cfg{};
    cfg.cgOptLevel = index % 2 ? 2 : 0;
    cfg.triple = triples[index / 2];
    cfg.cpu = "generic";
    cfg.features = "";
    cfg.framePointer = "non-leaf";
    cfg.relocMode = 2;
    cfg.functionSections = cfg.verifyOut = true;
    std::string pipeline = cfg.cgOptLevel ? "default<O2>" : "default<O0>";
    if (tsan)
        pipeline += ",tsan";
    cfg.passes = pipeline.c_str();

    InvokeObserver observer(*module->getFunction("poll"), arrived);
    char *error = nullptr;
    if (LLVMSelfhostCompileModuleToObject(wrap(module.get()), &cfg, path.c_str(), &error)) {
        errs() << cfg.triple << " " << pipeline << ": " << error << '\n';
        LLVMDisposeMessage(error);
        return {};
    }
    auto file = MemoryBuffer::getFile(path);
    if (!file || (arrived && !observer.overlapped))
        return {};
    StringRef object = (*file)->getBuffer();
    if (!object.startswith("\x7f" "ELF") || !object.contains(".cjmetadata.stackmap") ||
        !module->getFunction("llvm.cj.gc.statepoint") ||
        (tsan && !object.contains("__tsan_atomic64_store")))
        return {};
    return object.str();
}
} // namespace

int main(int argc, char **argv)
{
    bool tsan = argc == 2 && StringRef(argv[1]) == "--tsan";
    std::vector<const char *> args = {"parallel_backend", "--cangjie-pipeline", "-cj-safepoint-outline=false",
        "-max-registers-for-gc-values=4", "-use-registers-for-gc-values-in-landing-pad",
        "-fixup-allow-gcptr-in-csr"};
    if (tsan)
        args.insert(args.end(), {"-cj-tsan=true", "-tsan-instrument-atomics=false",
                                "--cj-tsan-support-for-mutexopt", "-tsan"});
    char *error = nullptr;
    LLVMSelfhostBeginFrontendLoops();
    if (!LLVMSelfhostInitBackend(args.size(), args.data(), &error))
        return 1;
    LLVMDisposeMessage(error);
    LLVMSelfhostEndFrontendLoops();
    LLVMSelfhostEndFrontendLoops(); // An unmatched end must not underflow.
    if (LLVMSelfhostInitBackend(args.size(), args.data(), &error)) {
        errs() << error << '\n';
        LLVMDisposeMessage(error);
        return 1;
    }
    RegistrationCheck registrations;
    auto *registry = PassRegistry::getPassRegistry();
    registry->addRegistrationListener(&registrations);
    auto removeListener = make_scope_exit([&] { registry->removeRegistrationListener(&registrations); });
    SmallString<128> dir;
    if (sys::fs::createUniqueDirectory("parallel-backend", dir))
        return 1;
    auto cleanup = make_scope_exit([&] { sys::fs::remove_directories(dir); });
    std::array<std::string, cases> references;
    for (unsigned i = 0; i < cases; ++i) {
        references[i] = compile(i, (dir + "/reference.o").str(), tsan);
        if (references[i].empty()) {
            errs() << "invalid serial ELF for case " << i << '\n';
            return 1;
        }
        auto digest = SHA256::hash(arrayRefFromStringRef(references[i]));
        outs() << triples[i / 2] << " O" << (i % 2 ? 2 : 0) << " " << toHex(digest) << '\n';
    }

    auto run = [&](unsigned width) {
        std::atomic<unsigned> arrived{0};
        std::atomic<unsigned> matches{0};
        std::vector<std::thread> threads;
        auto start = std::chrono::steady_clock::now();
        for (unsigned worker = 0; worker < width; ++worker) {
            threads.emplace_back([&, worker] {
                std::string path = (dir + "/" + Twine(worker) + ".o").str();
                for (unsigned j = 0; j < rounds * cases * workers / width; ++j) {
                    unsigned index = (worker + j) % cases;
                    auto *barrier = width == workers && j == 0 ? &arrived : nullptr;
                    if (compile(index, path, tsan, barrier) == references[index])
                        ++matches;
                }
            });
        }
        for (auto &thread : threads)
            thread.join();
        std::chrono::duration<double> elapsed = std::chrono::steady_clock::now() - start;
        outs() << width << " threads: " << matches.load() << " matches in " << elapsed.count() << " s\n";
        return matches == rounds * cases * workers ? elapsed.count() : 0.0;
    };

    double serial = run(1);
    double parallel = run(workers);
    if (registrations.late || !serial || !parallel)
        return 1;
    outs() << "speedup: " << serial / parallel << "x\n";
    return 0;
}
