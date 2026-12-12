// Exercise raw LLVM shapes that Cangjie guards or LLVM can simplify away.
#include "../../runtime_shim/cjc_llvm_backend.cpp"

#include "llvm/AsmParser/Parser.h"
#include "llvm/IR/ValueHandle.h"
#include "llvm/Support/SourceMgr.h"
#include "llvm/Transforms/Utils/Cloning.h"

#include <atomic>
#include <chrono>
#include <thread>

namespace {
constexpr unsigned workers = 8;
constexpr unsigned rounds = 32;

// InstCombine deletes the constant conversion. Rendezvous inside the pass so
// parallel parsing or verification cannot mask serialized loop preparation.
struct PassBarrier {
    std::atomic<unsigned> arrived{0};
    std::atomic<bool> failed{false};
};

class ConversionObserver : public CallbackVH {
    PassBarrier &barrier;

public:
    ConversionObserver(Value *conversion, PassBarrier &barrier) : CallbackVH(conversion), barrier(barrier) {}

    void deleted() override
    {
        CallbackVH::deleted();
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        ++barrier.arrived;
        while (barrier.arrived < workers && !barrier.failed) {
            if (std::chrono::steady_clock::now() >= deadline)
                barrier.failed = true;
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    }
};

bool stressFrontendLoops(StringRef ir, StringRef expected)
{
    PassBarrier barrier;
    std::vector<std::thread> threads;
    bool success[workers] = {};
    LLVMSelfhostBeginFrontendLoops();
    for (unsigned i = 0; i < workers; ++i) {
        threads.emplace_back([&, i] {
            for (unsigned round = 0; round < rounds; ++round) {
                LLVMContext context;
                SMDiagnostic diagnostic;
                auto module = parseAssemblyString(ir, diagnostic, context);
                if (!module)
                    return;
                auto &entry = module->getFunction("checked_sum")->getEntryBlock();
                ConversionObserver observer(round == 0 ? &entry.front() : nullptr, barrier);
                LLVMSelfhostOptimizeFrontendLoops(wrap(module.get()));
                std::string result;
                raw_string_ostream output(result);
                module->print(output, nullptr);
                if (verifyModule(*module) || result != expected)
                    return;
            }
            success[i] = true;
        });
    }
    for (auto &thread : threads)
        thread.join();
    LLVMSelfhostEndFrontendLoops();
    if (barrier.failed || barrier.arrived != workers) {
        errs() << "frontend loop passes failed to overlap across " << workers << " workers\n";
        return false;
    }
    if (!llvm::all_of(success, [](bool ok) { return ok; })) {
        errs() << "invalid or nondeterministic parallel frontend IR\n";
        return false;
    }
    outs() << "PASS parallel frontend loops (" << workers << " workers x " << rounds << " modules)\n";
    return true;
}
} // namespace

int main()
{
    LLVMContext context;
    SMDiagnostic diagnostic;
    const char *ir = R"(
        declare { i64, i1 } @llvm.sadd.with.overflow.i64(i64, i64)
        declare i64 @llvm.cj.get.fp.state.i64(i64)
        declare void @overflow_trap() noreturn

        define i64 @checked_sum(i64 %seed, i64 %term, i64 %selector) {
        entry:
          %converted = fptosi double 1.0e+100 to i64
          %overflowed = call i64 @llvm.cj.get.fp.state.i64(i64 %converted)
          %initial = xor i64 %seed, %overflowed
          br label %unrotated
        unrotated:
          %u = phi i64 [ 0, %entry ], [ %u.next, %unrotated.latch ]
          %u.done = icmp eq i64 %u, 2
          br i1 %u.done, label %switch.header, label %unrotated.latch
        unrotated.latch:
          %u.next = add i64 %u, 1
          br label %unrotated
        switch.header:
          %s = phi i64 [ %selector, %unrotated ], [ %s.next, %switch.latch ]
          br label %switch.latch
        switch.latch:
          %s.next = add i64 %s, -1
          switch i64 %s.next, label %switch.header [
              i64 0, label %preheader
              i64 1, label %preheader
          ]
        preheader:
          br label %loop
        loop:
          %i = phi i64 [ 0, %preheader ], [ %next, %latch ]
          %total = phi i64 [ %initial, %preheader ], [ %sum, %latch ]
          %add = call { i64, i1 } @llvm.sadd.with.overflow.i64(i64 %total, i64 %term)
          %sum = extractvalue { i64, i1 } %add, 0
          %overflow = extractvalue { i64, i1 } %add, 1
          br i1 %overflow, label %trap, label %latch
        latch:
          %next = add nuw nsw i64 %i, 1
          %done = icmp eq i64 %next, 64
          br i1 %done, label %exit, label %loop
        trap:
          call void @overflow_trap()
          unreachable
        exit:
          %result = phi i64 [ %sum, %latch ]
          ret i64 %result
        }
    )";
    auto module = parseAssemblyString(ir, diagnostic, context);
    if (!module) {
        diagnostic.print("checked-sum", errs());
        return 1;
    }
    if (verifyModule(*module, &errs()))
        return 1;

    auto &function = *module->getFunction("checked_sum");
    DominatorTree dom(function);
    LoopInfo loops(dom);
    AssumptionCache assumptions(function);
    TargetLibraryInfoImpl libraryImpl;
    TargetLibraryInfo library(libraryImpl);
    ScalarEvolution evolution(function, library, assumptions, dom, loops);
    auto getLoop = [&](StringRef header) {
        return loops.getLoopFor(&*llvm::find_if(function, [&](const BasicBlock &block) {
            return block.getName() == header;
        }));
    };
    auto *checked = getLoop("loop");
    if (!matchCheckedSum(*checked, evolution, dom)) {
        errs() << "plain checked sum did not match\n";
        return 1;
    }
    bool passed = true;
    auto *induction = &*checked->getHeader()->phis().begin();
    const auto where = checked->getHeader()->getFirstInsertionPt();
    IRBuilder<> builder(&*where);
    auto *divisor = builder.CreateSub(builder.getInt64(17), induction);
    for (const auto opcode : {Instruction::SDiv, Instruction::UDiv, Instruction::SRem, Instruction::URem}) {
        auto *operation = cast<Instruction>(builder.CreateBinOp(opcode, function.getArg(1), divisor));
        if (matchCheckedSum(*checked, evolution, dom)) {
            errs() << "checked sum accepted " << operation->getOpcodeName() << " with a divisor that reaches zero\n";
            passed = false;
        }
        operation->eraseFromParent();
    }
    cast<Instruction>(divisor)->eraseFromParent();
    auto *allocation = builder.CreateAlloca(builder.getInt64Ty(), induction);
    if (matchCheckedSum(*checked, evolution, dom)) {
        errs() << "checked sum accepted a loop-local alloca\n";
        passed = false;
    }
    allocation->eraseFromParent();

    for (const auto header : {"unrotated", "switch.header"}) {
        if (latchExit(*getLoop(header))) {
            errs() << "unexpected latch exit for " << header << '\n';
            passed = false;
        }
    }

    // InstCombine treats the overflowing FP conversion in the entry differently
    // in the CJ pipeline. Both incoming states must produce the same frontend IR.
    std::string prepared[2];
    for (const bool pipeline : {false, true}) {
        CJPipeline = pipeline;
        auto arm = CloneModule(*module);
        LLVMSelfhostBeginFrontendLoops();
        LLVMSelfhostOptimizeFrontendLoops(wrap(arm.get()));
        LLVMSelfhostEndFrontendLoops();
        if (CJPipeline != pipeline) {
            errs() << "frontend loop preparation did not restore CJPipeline\n";
            return 1;
        }
        if (verifyModule(*arm, &errs()))
            return 1;
        const auto &result = *arm->getFunction("checked_sum");
        if (llvm::none_of(result, [](const BasicBlock &block) { return block.getName() == "checked.sum.fast"; })) {
            errs() << "checked sum beside the other loops did not fold\n";
            passed = false;
        }
        raw_string_ostream output(prepared[pipeline]);
        arm->print(output, nullptr);
    }
    if (prepared[0] != prepared[1]) {
        errs() << "incoming CJPipeline changed the prepared frontend IR\n";
        passed = false;
    }
    if (passed)
        outs() << "PASS raw LLVM latch, div/rem, alloca, and CJPipeline checks\n";
    return passed && stressFrontendLoops(ir, prepared[1]) ? 0 : 1;
}
