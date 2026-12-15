// In-process LLVM optimization and object emission for the self-hosted compiler.
#include <algorithm>
#include <atomic>
#include <cstdint>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "llvm-c/Core.h"
#include "llvm/ADT/ScopeExit.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/AssumptionCache.h"
#include "llvm/Analysis/CallGraph.h"
#include "llvm/Analysis/ConstantFolding.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/Analysis/ScalarEvolution.h"
#include "llvm/Analysis/ScalarEvolutionExpressions.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/CodeGen/CommandFlags.h"
#include "llvm/CodeGen/MachineModuleInfo.h"
#include "llvm/InitializePasses.h"
#include "llvm/IR/DiagnosticInfo.h"
#include "llvm/IR/DiagnosticPrinter.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/IntrinsicInst.h"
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
#include "llvm/Transforms/InstCombine/InstCombine.h"
#include "llvm/Transforms/Scalar/LoopRotation.h"
#include "llvm/Transforms/Scalar/SROA.h"
#include "llvm/Transforms/Scalar/SimplifyCFG.h"
#include "llvm/Transforms/Utils/LCSSA.h"
#include "llvm/Transforms/Utils/LoopPeel.h"
#include "llvm/Transforms/Utils/LoopUtils.h"
#include "llvm/Transforms/Utils/Mem2Reg.h"

using namespace llvm;

struct LLVMSelfhostBackendConfig {
    const char *passes, *triple, *cpu, *features, *framePointer;
    int32_t cgOptLevel, relocMode, codeModel;
    uint8_t functionSections, dataSections, useDefaultDataSections, fastMathContract, verifyOut;
};

namespace llvm {
extern cl::opt<bool> CJPipeline, DisableGCSupport, EnableBarrierOnly, EnableSafepointOnly;
}

namespace {
std::once_flag passesOnce, optionsOnce;
// Before argv is frozen, count standalone frontend batches so parsing cannot
// race their option reads. Once configured, dispatch and workers only read.
constexpr int parsing = -1, ready = -2, failed = -3;
std::atomic<int> backendState{0};

bool isArrayViewBackingRead(const Instruction &inst)
{
    const auto *call = dyn_cast<IntrinsicInst>(&inst);
    if (!call || call->getIntrinsicID() != Intrinsic::cj_gcread_ref)
        return false;
    // A native Array argument exposes the view storage to alias analysis.
    // A view fetched from a mutable field may need another read each trip.
    const auto *backing = dyn_cast<LoadInst>(call->getArgOperand(0));
    const auto *view = backing ? dyn_cast<Argument>(getUnderlyingObject(backing->getPointerOperand())) : nullptr;
    if (!view || view->getDereferenceableBytes() == 0)
        return false;
    const auto layoutAttr = view->getParent()->getAttributes().getParamAttr(view->getArgNo(), "cj-agg-type");
    if (!layoutAttr.isStringAttribute() || layoutAttr.getValueAsString() != "record.std.core:Array<T>")
        return false;
    const auto *slot = dyn_cast<GetElementPtrInst>(call->getArgOperand(1));
    const auto *layout = slot ? dyn_cast<StructType>(slot->getSourceElementType()) : nullptr;
    if (!layout || !layout->hasName())
        return false;
    // After InstCombine the zero-offset backing field GEP can disappear.
    if (layout->getName() == "ArrayLayout.std.core:Array<T>")
        return true;
    if (layout->getName() != "record.std.core:Array<T>")
        return false;
    const auto *element = dyn_cast<GetElementPtrInst>(slot->getPointerOperand());
    const auto *array = element ? dyn_cast<StructType>(element->getSourceElementType()) : nullptr;
    return array && array->hasName() && array->getName() == "ArrayLayout.std.core:Array<T>";
}

// This is a profitability test. Loads through an invariant address can still
// change in the loop. LLVM's LICM must independently prove memory invariance.
bool hasInvariantInputs(const Value *value, const Loop &loop, bool checkedSum, unsigned depth = 0)
{
    if (loop.isLoopInvariant(value))
        return true;
    constexpr unsigned maxAddressDepth = 8;
    if (depth == maxAddressDepth)
        return false;
    const auto *inst = dyn_cast<Instruction>(value);
    const auto *load = dyn_cast_or_null<LoadInst>(inst);
    const auto *call = dyn_cast_or_null<IntrinsicInst>(inst);
    const bool pure = checkedSum && (isa_and_nonnull<ExtractValueInst>(inst) ||
                                    (call && call->getIntrinsicID() == Intrinsic::sadd_with_overflow));
    if (!inst || !(isa<GetElementPtrInst>(inst) || isa<CastInst>(inst) ||
                   isa<BinaryOperator>(inst) || (load && load->isSimple()) || pure))
        return false;
    return llvm::all_of(inst->operand_values(), [&](const Value *operand) {
        return hasInvariantInputs(operand, loop, checkedSum, depth + 1);
    });
}

bool canPeelFrontendLoop(Loop &loop)
{
    if (!loop.isInnermost() || !canPeel(&loop) || !loop.isSafeToClone() ||
        hasDisableAllTransformsHint(&loop) || getOptionalIntLoopAttribute(&loop, "llvm.loop.peeled.count"))
        return false;
    return llvm::none_of(loop.blocks(), [](const BasicBlock *block) {
        return llvm::any_of(*block, [](const Instruction &inst) {
            const auto *call = dyn_cast<CallBase>(&inst);
            return call && call->isConvergent();
        });
    });
}

bool shouldPeelArrayViewLoop(Loop &loop, const DominatorTree &dom, ScalarEvolution &evolution)
{
    constexpr unsigned maxBlocks = 16;
    if (loop.getNumBlocks() > maxBlocks || !canPeelFrontendLoop(loop))
        return false;
    // Leave short counted loops for normal unrolling. A first-iteration
    // copy is most valuable when the removed reads repeat many times.
    auto *count = dyn_cast<SCEVConstant>(evolution.getExitCount(&loop, loop.getLoopLatch()));
    if (count && count->getAPInt().ult(7))
        return false;
    for (const auto *block : loop.blocks()) {
        if (!dom.dominates(block, loop.getLoopLatch()))
            continue;
        for (const auto &inst : *block) {
            if (isArrayViewBackingRead(inst) &&
                hasInvariantInputs(cast<CallInst>(inst).getArgOperand(1), loop, false))
                return true;
        }
    }
    return false;
}

bool isSignedInt64CheckedAdd(const Instruction &inst)
{
    const auto *call = dyn_cast<IntrinsicInst>(&inst);
    return call && call->getIntrinsicID() == Intrinsic::sadd_with_overflow &&
           call->getArgOperand(0)->getType()->isIntegerTy(64);
}

bool mayFoldCheckedSum(const Loop &loop)
{
    if (!loop.isInnermost() || loop.getNumBlocks() > 32)
        return false;
    bool checkedAdd = false;
    bool constantExit = false;
    for (const auto *block : loop.blocks()) {
        for (const auto &inst : *block) {
            if (const auto *call = dyn_cast<IntrinsicInst>(&inst)) {
                if (isSignedInt64CheckedAdd(inst))
                    checkedAdd = true;
                else if (call->getIntrinsicID() != Intrinsic::expect && !isa<DbgInfoIntrinsic>(inst))
                    return false;
            } else if (const auto *store = dyn_cast<StoreInst>(&inst)) {
                if (!store->isSimple() || !isa<AllocaInst>(store->getPointerOperand()))
                    return false;
            } else if (inst.mayHaveSideEffects()) {
                return false;
            }
        }
        const auto *branch = dyn_cast<BranchInst>(block->getTerminator());
        if (branch && branch->isConditional() && loop.isLoopExiting(block)) {
            const auto *compare = dyn_cast<ICmpInst>(branch->getCondition());
            constantExit |= compare && (isa<ConstantInt>(compare->getOperand(0)) ||
                                        isa<ConstantInt>(compare->getOperand(1)));
        }
    }
    return checkedAdd && constantExit;
}

Value *singleIncomingValue(Value *value)
{
    for (unsigned i = 0; i < 8; ++i) {
        auto *phi = dyn_cast<PHINode>(value);
        if (!phi || phi->getNumIncomingValues() != 1 || phi->getIncomingValue(0) == phi)
            break;
        value = phi->getIncomingValue(0);
    }
    return value;
}

IntrinsicInst *getCheckedAdd(Value *value, unsigned component)
{
    auto *extract = dyn_cast<ExtractValueInst>(singleIncomingValue(value));
    if (!extract || extract->getNumIndices() != 1 || *extract->idx_begin() != component)
        return nullptr;
    auto *call = dyn_cast<IntrinsicInst>(extract->getAggregateOperand());
    return call && isSignedInt64CheckedAdd(*call) ? call : nullptr;
}

BasicBlock *latchExit(Loop &loop)
{
    auto *latch = loop.getLoopLatch();
    auto *branch = dyn_cast_or_null<BranchInst>(latch ? latch->getTerminator() : nullptr);
    if (!branch || !branch->isConditional() || !loop.isLoopExiting(latch))
        return nullptr;
    auto *first = branch->getSuccessor(0);
    auto *second = branch->getSuccessor(1);
    if (loop.contains(first) == loop.contains(second))
        return nullptr;
    return loop.contains(first) ? second : first;
}

struct CheckedSum {
    PHINode *accumulator;
    uint64_t remainingIterations;
    SmallVector<Value *, 8> terms;
};

std::optional<CheckedSum> matchCheckedSum(Loop &loop, ScalarEvolution &evolution, DominatorTree &dom)
{
    constexpr unsigned maxBlocks = 20;
    constexpr unsigned minRemainingIterations = 16;
    constexpr unsigned maxTerms = 8;
    if (loop.getNumBlocks() > maxBlocks || !canPeelFrontendLoop(loop))
        return std::nullopt;

    auto *latch = loop.getLoopLatch();
    auto *exit = latchExit(loop);
    if (!exit)
        return std::nullopt;
    // The latch count describes executions that complete the body. A checked
    // arithmetic exit can still throw earlier on the original path.
    const auto *count = dyn_cast<SCEVConstant>(evolution.getExitCount(&loop, latch));
    if (!count || count->getAPInt().getActiveBits() > 31 ||
        count->getAPInt().getZExtValue() < minRemainingIterations || exit->phis().empty())
        return std::nullopt;

    auto *last = singleIncomingValue(exit->phis().begin()->getIncomingValueForBlock(latch));
    auto *value = last;
    SmallVector<Value *, maxTerms> terms;
    SmallPtrSet<const IntrinsicInst *, maxTerms> updates;
    while (auto *add = getCheckedAdd(value, 0)) {
        auto *term = add->getArgOperand(1);
        if (!loop.contains(add) || !dom.dominates(add->getParent(), latch) ||
            terms.size() == maxTerms || !updates.insert(add).second ||
            !hasInvariantInputs(term, loop, true))
            return std::nullopt;
        terms.push_back(term);
        value = singleIncomingValue(add->getArgOperand(0));
    }
    auto *accumulator = dyn_cast<PHINode>(value);
    if (!accumulator || accumulator->getParent() != loop.getHeader() || terms.empty() ||
        singleIncomingValue(accumulator->getIncomingValueForBlock(latch)) != last)
        return std::nullopt;
    for (auto &phi : exit->phis()) {
        if (singleIncomingValue(phi.getIncomingValueForBlock(latch)) != last)
            return std::nullopt;
    }
    for (auto *block : loop.blocks()) {
        const auto *branch = dyn_cast<BranchInst>(block->getTerminator());
        if (!branch)
            return std::nullopt;
        if (block != latch && branch->isConditional()) {
            auto *flag = branch->getCondition();
            if (auto *expect = dyn_cast<IntrinsicInst>(flag); expect && expect->getIntrinsicID() == Intrinsic::expect)
                flag = expect->getArgOperand(0);
            const auto *add = getCheckedAdd(flag, 1);
            if (!add || loop.contains(branch->getSuccessor(0)) || !loop.contains(branch->getSuccessor(1)) ||
                (!updates.count(add) && !hasInvariantInputs(add, loop, true)))
                return std::nullopt;
        }
        for (const auto &inst : *block) {
            if (const auto *load = dyn_cast<LoadInst>(&inst)) {
                if (!load->isSimple() || !hasInvariantInputs(load->getPointerOperand(), loop, false))
                    return std::nullopt;
            } else if (const auto *call = dyn_cast<IntrinsicInst>(&inst)) {
                if (!isSignedInt64CheckedAdd(inst) && call->getIntrinsicID() != Intrinsic::expect &&
                    !isa<DbgInfoIntrinsic>(inst))
                    return std::nullopt;
            } else if (inst.mayHaveSideEffects() || inst.mayReadFromMemory() ||
                       inst.isIntDivRem() || isa<AllocaInst>(inst) ||
                       (!isa<PHINode>(inst) && !inst.isTerminator() && !isSafeToSpeculativelyExecute(&inst))) {
                return std::nullopt;
            }
        }
    }
    std::reverse(terms.begin(), terms.end());
    return CheckedSum{accumulator, count->getAPInt().getZExtValue(), terms};
}

bool foldCheckedSum(Loop &loop, const CheckedSum &sum, LoopInfo &loopInfo, ScalarEvolution &evolution,
                    DominatorTree &dom, AssumptionCache &assumptions)
{
    if (!latchExit(loop))
        return false;

    auto &function = *loop.getHeader()->getParent();
    auto &context = function.getContext();
    // LLVM's peeler owns the clone map. Use temporary markers to identify the
    // values actually computed by the original first iteration.
    const auto kind = context.getMDKindID("cj.checked.sum.term");
    DenseMap<Value *, MDNode *> markers;
    for (auto *term : sum.terms) {
        if (!loop.isLoopInvariant(term) && !markers.count(term)) {
            auto *marker = MDNode::getDistinct(context, {});
            markers[term] = marker;
            cast<Instruction>(term)->setMetadata(kind, marker);
        }
    }
    auto clearMarkers = make_scope_exit([&] {
        for (auto &inst : instructions(function)) {
            if (inst.getMetadata(kind))
                inst.setMetadata(kind, nullptr);
        }
    });
    if (!peelLoop(&loop, 1, &loopInfo, &evolution, dom, &assumptions, /*PreserveLCSSA=*/true))
        return false;

    auto *exit = latchExit(loop);
    if (!exit || exit->phis().empty())
        return false;
    auto *preheader = loop.getLoopPreheader();
    auto *branch = preheader->getTerminator();
    DenseMap<MDNode *, Value *> copies;
    for (auto &inst : instructions(function)) {
        if (auto *marker = inst.getMetadata(kind); marker && !loop.contains(&inst) && dom.dominates(&inst, branch))
            copies[marker] = &inst;
    }
    SmallVector<Value *, 8> terms;
    for (auto *term : sum.terms) {
        auto *marker = markers.lookup(term);
        auto *copy = marker ? copies.lookup(marker) : term;
        if (!copy)
            return false;
        terms.push_back(copy);
    }
    // Each prefix follows an affine sequence across iterations. Checking its
    // first and last value bounds every intermediate checked addition,
    // including mixed-sign additions whose complete sum fits.
    IRBuilder<> builder(branch);
    auto *wide = builder.getInt128Ty();
    auto *start = builder.CreateSExt(sum.accumulator->getIncomingValueForBlock(preheader), wide);
    Value *step = ConstantInt::get(wide, 0);
    SmallVector<Value *, 8> prefixes;
    for (auto *term : terms) {
        step = builder.CreateAdd(step, builder.CreateSExt(term, wide));
        prefixes.push_back(step);
    }
    // Eight signed 64-bit terms times fewer than 2^31 iterations fit in i128.
    auto *tail = builder.CreateMul(step, ConstantInt::get(wide, sum.remainingIterations - 1));
    auto *min = ConstantInt::getSigned(wide, std::numeric_limits<int64_t>::min());
    auto *max = ConstantInt::getSigned(wide, std::numeric_limits<int64_t>::max());
    Value *valid = builder.getTrue();
    for (auto *prefix : prefixes) {
        auto *first = builder.CreateAdd(start, prefix);
        auto *last = builder.CreateAdd(first, tail);
        for (auto *value : {first, last}) {
            auto *fits = builder.CreateAnd(builder.CreateICmpSGE(value, min), builder.CreateICmpSLE(value, max));
            valid = builder.CreateAnd(valid, fits);
        }
    }
    auto *total = builder.CreateTrunc(builder.CreateAdd(start, builder.CreateAdd(tail, step)), builder.getInt64Ty());
    auto *fast = BasicBlock::Create(context, "checked.sum.fast", &function, exit);
    auto *slow = BasicBlock::Create(context, "checked.sum.loop", &function, loop.getHeader());
    builder.CreateCondBr(valid, fast, slow);
    branch->eraseFromParent();
    BranchInst::Create(loop.getHeader(), slow);
    BranchInst::Create(exit, fast);
    for (auto &phi : loop.getHeader()->phis())
        phi.setIncomingBlock(phi.getBasicBlockIndex(preheader), slow);
    for (auto &phi : exit->phis())
        phi.addIncoming(total, fast);
    return true;
}

void initializeBackendPasses()
{
    // LLVM 15's InitializeAllTargets also calls InitializeAllTargetInfos.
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
    initializeAnalysis(registry); // LLVMInitializeIPA also delegates here in LLVM 15.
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
    initializeGlobalISel(registry);
    initializeCJBarrierLoweringPass(registry);
    initializeCJMemsetLoweringLegacyPassPass(registry);
    initializeThreadSanitizerPassPass(registry);
    initializeRegAllocScoringPass(registry);
    initializeBreakFalseDepsPass(registry);
    initializeLoopStrengthReducePass(registry);
    initializeLowerIntrinsicsPass(registry);
    initializeConstantHoistingLegacyPassPass(registry);
    initializeTLSVariableHoistLegacyPassPass(registry);
    initializeScavengerTestPass(registry);
}

// LLVM 15 omits AArch64CondBrTuning from target registration and keeps its
// initializer private. Construct the optimized pipeline once to register it.
void initializeAArch64Passes()
{
    constexpr auto triple = "aarch64-unknown-linux-gnu";
    std::string error;
    const Target *target = TargetRegistry::lookupTarget(triple, error);
    if (!target)
        return;
    std::unique_ptr<TargetMachine> tm(target->createTargetMachine(triple, "generic", "", TargetOptions(), Reloc::PIC_));
    if (tm) {
        raw_null_ostream sink;
        legacy::PassManager pm;
        tm->addPassesToEmitFile(pm, sink, nullptr, CGFT_Null);
    }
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
        codegen::setFunctionAttributes(cpu, features, f);
    }
}

struct PromoteCJFieldDerefPass : PassInfoMixin<PromoteCJFieldDerefPass> {
    PreservedAnalyses run(Module &M, ModuleAnalysisManager &) const
    {
        LLVMContext &Ctx = M.getContext();
        const unsigned CJDerefKind = Ctx.getMDKindID("cj.deref");
        Type *I64Ty = Type::getInt64Ty(Ctx);
        MDNode *Align8MD = MDNode::get(Ctx, ConstantAsMetadata::get(ConstantInt::get(I64Ty, 8)));
        bool Changed = false;
        for (Function &F : M) {
            if (F.isDeclaration())
                continue;
            for (Instruction &I : instructions(F)) {
                auto *LI = dyn_cast<LoadInst>(&I);
                if (!LI)
                    continue;
                MDNode *MD = LI->getMetadata(CJDerefKind);
                if (!MD)
                    continue;
                auto *PT = dyn_cast<PointerType>(LI->getType());
                if (PT && PT->getAddressSpace() == 1 && MD->getNumOperands() == 1) {
                    if (auto *CAM = dyn_cast<ConstantAsMetadata>(MD->getOperand(0))) {
                        if (auto *CI = dyn_cast<ConstantInt>(CAM->getValue());
                            CI && CI->getZExtValue() >= 8) {
                            LI->setMetadata(LLVMContext::MD_dereferenceable,
                                            MDNode::get(Ctx, ConstantAsMetadata::get(CI)));
                            LI->setMetadata(LLVMContext::MD_align, Align8MD);
                        }
                    }
                }
                LI->setMetadata(CJDerefKind, nullptr);
                Changed = true;
            }
        }
        return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
    }
};

struct StripCJGCLoadMetadataPass : PassInfoMixin<StripCJGCLoadMetadataPass> {
    PreservedAnalyses run(Module &M, ModuleAnalysisManager &) const
    {
        LLVMContext &Ctx = M.getContext();
        const unsigned CJDerefKind = Ctx.getMDKindID("cj.deref");
        bool Changed = false;
        for (Function &F : M) {
            if (F.isDeclaration())
                continue;
            for (Instruction &I : instructions(F)) {
                auto *LI = dyn_cast<LoadInst>(&I);
                if (!LI)
                    continue;
                auto *PT = dyn_cast<PointerType>(LI->getType());
                if (!PT || PT->getAddressSpace() != 1)
                    continue;
                const unsigned Kinds[] = {
                    LLVMContext::MD_dereferenceable,
                    LLVMContext::MD_dereferenceable_or_null,
                    LLVMContext::MD_align,
                    LLVMContext::MD_nonnull,
                    CJDerefKind,
                };
                for (unsigned Kind : Kinds) {
                    if (LI->getMetadata(Kind)) {
                        LI->setMetadata(Kind, nullptr);
                        Changed = true;
                    }
                }
            }
        }
        return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
    }
};

Error optimizeBackendModule(Module &m, TargetMachine *tm, const TargetLibraryInfoImpl &tli,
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
    PassBuilder pb(tm, pto, None, &pic);
    if (CJPipeline) {
        pb.registerPipelineStartEPCallback([](ModulePassManager &MPM, OptimizationLevel Level) {
            if (Level.getSpeedupLevel() >= 2)
                MPM.addPass(PromoteCJFieldDerefPass());
        });
        pb.registerOptimizerLastEPCallback([](ModulePassManager &MPM, OptimizationLevel Level) {
            if (Level.getSpeedupLevel() >= 2)
                MPM.addPass(StripCJGCLoadMetadataPass());
        });
    }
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

static void optimizeFrontendFunctionLoops(Function &function)
{
    if (function.isDeclaration() || !llvm::any_of(instructions(function), [](const Instruction &inst) {
            return isArrayViewBackingRead(inst) || isSignedInt64CheckedAdd(inst);
        }))
        return;
    DominatorTree initialDom(function);
    LoopInfo initialLoops(initialDom);
    const bool checkedSum = llvm::any_of(initialLoops.getLoopsInPreorder(), [](const Loop *loop) {
        return mayFoldCheckedSum(*loop);
    });
    const bool arrayView = llvm::any_of(instructions(function), [&](const Instruction &inst) {
        return isArrayViewBackingRead(inst) && initialLoops.getLoopFor(inst.getParent());
    });
    if (!checkedSum && !arrayView)
        return;

    // Run before either backend consumes the frontend IR. Keep the first
    // iteration's guards and effects in their original order. The resulting
    // control flow lets LICM use the accesses that already succeeded.
    PassBuilder builder;
    LoopAnalysisManager loops;
    FunctionAnalysisManager functions;
    CGSCCAnalysisManager sccs;
    ModuleAnalysisManager modules;
    functions.registerPass([&] { return builder.buildDefaultAAPipeline(); });
    builder.registerLoopAnalyses(loops);
    builder.registerFunctionAnalyses(functions);
    builder.registerCGSCCAnalyses(sccs);
    builder.registerModuleAnalyses(modules);
    builder.crossRegisterProxies(loops, functions, sccs, modules);

    // Standalone users can enter with LLVM's generic pipeline. Preserve CJ's
    // FP overflow result before generic InstCombine folds the cast to poison.
    if (!CJPipeline) {
        for (auto &inst : instructions(function)) {
            auto *state = dyn_cast<IntrinsicInst>(&inst);
            if (!state || state->getIntrinsicID() != Intrinsic::cj_get_fp_state)
                continue;
            auto *cast = dyn_cast<Instruction>(state->getArgOperand(0));
            if (cast && (isa<FPToSIInst>(cast) || isa<FPToUIInst>(cast)) &&
                isa_and_nonnull<PoisonValue>(ConstantFoldInstruction(cast, function.getParent()->getDataLayout())))
                state->replaceAllUsesWith(ConstantInt::get(state->getType(), 1));
        }
    }

    FunctionPassManager prepare;
    prepare.addPass(PromotePass());
    prepare.addPass(SROAPass());
    prepare.addPass(InstCombinePass());
    prepare.addPass(SimplifyCFGPass());
    prepare.addPass(createFunctionToLoopPassAdaptor(LoopRotatePass()));
    prepare.addPass(LCSSAPass());
    prepare.run(function, functions);

    auto &dom = functions.getResult<DominatorTreeAnalysis>(function);
    auto &loopInfo = functions.getResult<LoopAnalysis>(function);
    auto &evolution = functions.getResult<ScalarEvolutionAnalysis>(function);
    auto &assumptions = functions.getResult<AssumptionAnalysis>(function);
    for (auto *loop : loopInfo.getLoopsInPreorder()) {
        if (checkedSum) {
            if (auto sum = matchCheckedSum(*loop, evolution, dom);
                sum && foldCheckedSum(*loop, *sum, loopInfo, evolution, dom, assumptions))
                return;
        }
        if (arrayView && shouldPeelArrayViewLoop(*loop, dom, evolution))
            peelLoop(loop, 1, &loopInfo, &evolution, dom, &assumptions, /*PreserveLCSSA=*/true);
    }
}

// Standalone frontend batches can precede backend setup. Finish registry
// initialization before dispatch and keep the first parse out of that batch.
extern "C" void LLVMSelfhostBeginFrontendLoops()
{
    std::call_once(passesOnce, initializeBackendPasses);
    int count = backendState.load();
    for (;;) {
        // Both terminal states are immutable. Workers skip the passes on failure.
        if (count == ready || count == failed)
            return;
        if (count == parsing) {
            std::this_thread::yield();
            count = backendState.load();
        } else if (backendState.compare_exchange_weak(count, count + 1)) {
            return;
        }
    }
}

extern "C" void LLVMSelfhostEndFrontendLoops()
{
    int count = backendState.load();
    while (count > 0 && !backendState.compare_exchange_weak(count, count - 1)) {}
}

bool isCjStringBackingRead(const Instruction *inst, const GlobalVariable *backingGV)
{
    const auto *call = dyn_cast_or_null<CallInst>(inst);
    if (!call || call->arg_size() < 1)
        return false;
    const Function *callee = call->getCalledFunction();
    if (!callee || callee->getName() != "llvm.cj.gcread.static.ref")
        return false;
    return call->getArgOperand(0)->stripPointerCasts() == backingGV;
}

bool getStringStructFieldIndex(const Value *ptr, const AllocaInst *ai, int &fieldIdx)
{
    if (ptr == ai) {
        fieldIdx = 0;
        return true;
    }
    const auto *gep = dyn_cast<GetElementPtrInst>(ptr);
    if (!gep || gep->getPointerOperand()->stripPointerCasts() != ai ||
        gep->getSourceElementType() != ai->getAllocatedType())
        return false;
    if (gep->getNumIndices() == 1) {
        const auto *idx0 = dyn_cast<ConstantInt>(gep->getOperand(1));
        if (!idx0 || !idx0->isZero())
            return false;
        fieldIdx = 0;
        return true;
    }
    if (gep->getNumIndices() != 2)
        return false;
    const auto *idx0 = dyn_cast<ConstantInt>(gep->getOperand(1));
    const auto *idx1 = dyn_cast<ConstantInt>(gep->getOperand(2));
    if (!idx0 || !idx0->isZero() || !idx1)
        return false;
    const uint64_t f = idx1->getZExtValue();
    if (f > 2)
        return false;
    fieldIdx = static_cast<int>(f);
    return true;
}

GlobalVariable *extractConstStringStartGV(const Value *val, LoadInst *&startLoadOut)
{
    auto *load = dyn_cast<LoadInst>(const_cast<Value *>(val));
    if (!load || !load->isSimple())
        return nullptr;
    const Value *ptr = load->getPointerOperand();
    const GlobalVariable *gv = nullptr;
    if (const auto *ce = dyn_cast<ConstantExpr>(ptr)) {
        if (ce->getOpcode() == Instruction::GetElementPtr && ce->getNumOperands() == 3) {
            const auto *idx0 = dyn_cast<ConstantInt>(ce->getOperand(1));
            const auto *idx1 = dyn_cast<ConstantInt>(ce->getOperand(2));
            if (idx0 && idx0->isZero() && idx1 && idx1->getZExtValue() == 1)
                gv = dyn_cast<GlobalVariable>(ce->getOperand(0)->stripPointerCasts());
        }
    } else if (const auto *gep = dyn_cast<GetElementPtrInst>(ptr)) {
        if (gep->getNumIndices() == 2) {
            const auto *idx0 = dyn_cast<ConstantInt>(gep->getOperand(1));
            const auto *idx1 = dyn_cast<ConstantInt>(gep->getOperand(2));
            if (idx0 && idx0->isZero() && idx1 && idx1->getZExtValue() == 1)
                gv = dyn_cast<GlobalVariable>(gep->getPointerOperand()->stripPointerCasts());
        }
    }
    if (!gv || !gv->isConstant() || !gv->hasPrivateLinkage())
        return nullptr;
    startLoadOut = load;
    return const_cast<GlobalVariable *>(gv);
}

bool isReadOnlyCjStringCallee(const CallBase *cb)
{
    const Function *callee = cb->getCalledFunction();
    if (!callee)
        return false;
    StringRef name = callee->getName();
    return name.startswith("_CN") || name.startswith("_CV") || name.startswith("_CPI");
}

struct VerifiedStringLiteralSlot {
    AllocaInst *ai = nullptr;
    CallInst *memsetCall = nullptr;
    StoreInst *store0 = nullptr;
    StoreInst *store1 = nullptr;
    StoreInst *store2 = nullptr;
    StoreInst *lastInitStore = nullptr;
    LoadInst *startLoad = nullptr;
    GlobalVariable *constStringGV = nullptr;
    uint64_t byteCount = 0;
    SmallVector<Instruction *, 4> initHelpers;
};

bool analyzeStringLiteralSlot(AllocaInst *ai, const GlobalVariable *backingGV, const DominatorTree &dom,
                              VerifiedStringLiteralSlot &out)
{
    if (!ai->isStaticAlloca() || !ai->getName().startswith("string.literal"))
        return false;
    const auto *st = dyn_cast<StructType>(ai->getAllocatedType());
    if (!st || !st->hasName() || st->getName() != "record.std.core:String" || st->getNumElements() != 3)
        return false;

    out.ai = ai;
    SmallVector<Instruction *, 8> nonInitUsers;
    SmallVector<Value *, 8> worklist{ai};
    SmallPtrSet<const Value *, 16> visited{ai};

    while (!worklist.empty()) {
        Value *cur = worklist.pop_back_val();
        for (Use &u : cur->uses()) {
            User *user = u.getUser();
            auto *inst = dyn_cast<Instruction>(user);
            if (!inst)
                return false;
            if (auto *bc = dyn_cast<BitCastInst>(inst)) {
                if (visited.insert(bc).second)
                    worklist.push_back(bc);
                continue;
            }
            if (auto *gep = dyn_cast<GetElementPtrInst>(inst)) {
                if (gep->getPointerOperand() != cur)
                    return false;
                if (visited.insert(gep).second)
                    worklist.push_back(gep);
                continue;
            }
            if (auto *si = dyn_cast<StoreInst>(inst)) {
                // Address escape (storing the alloca pointer as a value) or non-simple store is not allowed.
                if (!si->isSimple() || si->getPointerOperand() != cur || si->getValueOperand() == cur)
                    return false;
                int fieldIdx = -1;
                if (!getStringStructFieldIndex(cur, ai, fieldIdx))
                    return false;
                if (fieldIdx == 0) {
                    if (out.store0 || !isCjStringBackingRead(dyn_cast<Instruction>(si->getValueOperand()), backingGV))
                        return false;
                    out.store0 = si;
                } else if (fieldIdx == 1) {
                    LoadInst *load = nullptr;
                    GlobalVariable *gv = extractConstStringStartGV(si->getValueOperand(), load);
                    if (out.store1 || !gv)
                        return false;
                    out.store1 = si;
                    out.constStringGV = gv;
                    out.startLoad = load;
                } else if (fieldIdx == 2) {
                    const auto *ci = dyn_cast<ConstantInt>(si->getValueOperand());
                    if (out.store2 || !ci)
                        return false;
                    out.store2 = si;
                    out.byteCount = ci->getZExtValue();
                } else {
                    return false;
                }
                if (auto *helper = dyn_cast<Instruction>(cur);
                    helper && helper != ai && !llvm::is_contained(out.initHelpers, helper))
                    out.initHelpers.push_back(helper);
                continue;
            }
            if (auto *li = dyn_cast<LoadInst>(inst)) {
                if (!li->isSimple())
                    return false;
                nonInitUsers.push_back(inst);
                continue;
            }
            if (auto *mc = dyn_cast<MemCpyInst>(inst)) {
                if (mc->getRawDest() == cur)
                    return false;
                nonInitUsers.push_back(inst);
                continue;
            }
            if (auto *cb = dyn_cast<CallBase>(inst)) {
                const Function *callee = cb->getCalledFunction();
                if (callee && (callee->getName() == "llvm.cj.memset" || callee->getName().startswith("llvm.cj.memset."))) {
                    if (out.memsetCall || inst->getParent() != ai->getParent() || u.getOperandNo() != 0)
                        return false;
                    out.memsetCall = dyn_cast<CallInst>(cb);
                    if (!out.memsetCall)
                        return false;
                    if (auto *helper = dyn_cast<Instruction>(cur);
                        helper && helper != ai && !llvm::is_contained(out.initHelpers, helper))
                        out.initHelpers.push_back(helper);
                    continue;
                }
                if (!isReadOnlyCjStringCallee(cb))
                    return false;
                unsigned argNo = u.getOperandNo();
                if (argNo >= cb->arg_size() || cb->paramHasAttr(argNo, Attribute::StructRet))
                    return false;
                nonInitUsers.push_back(inst);
                continue;
            }
            return false;
        }
    }

    if (!out.store0 || !out.store1 || !out.store2 || !out.constStringGV)
        return false;
    BasicBlock *initBB = out.store0->getParent();
    if (out.store1->getParent() != initBB || out.store2->getParent() != initBB)
        return false;
    if (out.memsetCall &&
        (!dom.dominates(out.memsetCall, out.store0) ||
         !dom.dominates(out.memsetCall, out.store1) ||
         !dom.dominates(out.memsetCall, out.store2)))
        return false;
    StoreInst *last = out.store0;
    if (last->comesBefore(out.store1))
        last = out.store1;
    if (last->comesBefore(out.store2))
        last = out.store2;
    out.lastInitStore = last;
    for (Instruction *userInst : nonInitUsers) {
        if (!dom.dominates(out.lastInitStore, userInst))
            return false;
    }
    return true;
}

void cseCjStringBackingInDomSubtree(DomTreeNode *node, GlobalVariable *backingGV, Value *domRead)
{
    for (Instruction &inst : make_early_inc_range(*node->getBlock())) {
        if (isCjStringBackingRead(&inst, backingGV)) {
            if (domRead) {
                inst.replaceAllUsesWith(domRead);
                inst.eraseFromParent();
            } else {
                domRead = &inst;
            }
        }
    }
    for (DomTreeNode *child : node->children())
        cseCjStringBackingInDomSubtree(child, backingGV, domRead);
}

using StringLitKey = std::pair<GlobalVariable *, uint64_t>;

void collectStringLiteralDedupInDomSubtree(
    DomTreeNode *node,
    const DenseMap<Instruction *, VerifiedStringLiteralSlot *> &byLastStore,
    DenseMap<StringLitKey, AllocaInst *> &activeSlots,
    SmallVectorImpl<std::pair<VerifiedStringLiteralSlot *, AllocaInst *>> &replacements)
{
    SmallVector<StringLitKey, 8> inserted;
    for (Instruction &inst : *node->getBlock()) {
        auto it = byLastStore.find(&inst);
        if (it == byLastStore.end())
            continue;
        VerifiedStringLiteralSlot *slot = it->second;
        StringLitKey key{slot->constStringGV, slot->byteCount};
        if (auto active = activeSlots.find(key); active != activeSlots.end()) {
            replacements.push_back({slot, active->second});
        } else {
            activeSlots[key] = slot->ai;
            inserted.push_back(key);
        }
    }
    for (DomTreeNode *child : node->children())
        collectStringLiteralDedupInDomSubtree(child, byLastStore, activeSlots, replacements);
    for (const auto &key : inserted)
        activeSlots.erase(key);
}

void optimizeCjStringLiteralReads(Function &function, GlobalVariable *backingGV)
{
    if (!backingGV || function.isDeclaration())
        return;
    StringRef name = function.getName();
    if (name.contains(".cjstring.materialize.") || name.startswith("_CGP"))
        return;

    unsigned backingReads = 0;
    for (const Instruction &inst : instructions(function)) {
        if (isCjStringBackingRead(&inst, backingGV) && ++backingReads >= 2)
            break;
    }
    if (backingReads < 2)
        return;

    DominatorTree dom(function);
    cseCjStringBackingInDomSubtree(dom.getRootNode(), backingGV, nullptr);

    std::vector<VerifiedStringLiteralSlot> slots;
    for (Instruction &inst : function.getEntryBlock()) {
        if (auto *ai = dyn_cast<AllocaInst>(&inst)) {
            VerifiedStringLiteralSlot slot;
            if (analyzeStringLiteralSlot(ai, backingGV, dom, slot))
                slots.push_back(std::move(slot));
        }
    }
    if (slots.size() < 2)
        return;

    DenseMap<Instruction *, VerifiedStringLiteralSlot *> byLastStore;
    byLastStore.reserve(slots.size());
    for (auto &slot : slots)
        byLastStore[slot.lastInitStore] = &slot;

    DenseMap<StringLitKey, AllocaInst *> activeSlots;
    SmallVector<std::pair<VerifiedStringLiteralSlot *, AllocaInst *>, 32> replacements;
    collectStringLiteralDedupInDomSubtree(dom.getRootNode(), byLastStore, activeSlots, replacements);

    for (auto &[slot, domAI] : replacements) {
        slot->store0->eraseFromParent();
        slot->store1->eraseFromParent();
        slot->store2->eraseFromParent();
        if (slot->memsetCall)
            slot->memsetCall->eraseFromParent();
        if (slot->startLoad && slot->startLoad->use_empty())
            slot->startLoad->eraseFromParent();
        for (Instruction *helper : slot->initHelpers) {
            if (helper->use_empty())
                helper->eraseFromParent();
        }
        if (slot->ai->getParent() == domAI->getParent() && slot->ai->comesBefore(domAI))
            domAI->moveBefore(slot->ai);
        if (slot->ai->getAlign() > domAI->getAlign())
            domAI->setAlignment(slot->ai->getAlign());
        slot->ai->replaceAllUsesWith(domAI);
        if (slot->ai->use_empty())
            slot->ai->eraseFromParent();
    }
}

// Each worker owns its module, context and pass managers for the whole call.
extern "C" void LLVMSelfhostOptimizeFrontendLoops(LLVMModuleRef rawModule)
{
    if (backendState.load(std::memory_order_acquire) == failed)
        return;
    Module *mod = unwrap(rawModule);
    GlobalVariable *backingGV = mod->getNamedGlobal(".cjstring.backing");
    for (auto &function : *mod) {
        optimizeCjStringLiteralReads(function, backingGV);
        optimizeFrontendFunctionLoops(function);
    }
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
    int idle = 0;
    if (!backendState.compare_exchange_strong(idle, parsing) && idle > 0)
        return backendError(outError, "cannot initialize LLVM options during frontend loop optimization");
    std::call_once(optionsOnce, [&] {
        bool succeeded = false;
        auto publish = make_scope_exit([&] {
            if (!succeeded)
                cl::ResetAllOptionOccurrences();
            backendState.store(succeeded ? ready : failed);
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
        initializeAArch64Passes();
        succeeded = true;
    });
    if (backendState.load() == failed)
        return backendError(outError, initError);
    if (!std::equal(args.begin(), args.end(), argv, argv + argc))
        return backendError(outError, "LLVM backend options are fixed at initialization");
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

    if (backendState.load(std::memory_order_acquire) != ready)
        return backendError(outError, "initialize the LLVM backend before compiling");
    Module &m = *unwrap(module);
    if (cfg->triple && *cfg->triple)
        m.setTargetTriple(Triple::normalize(cfg->triple));
    Triple tt(m.getTargetTriple().empty() ? sys::getDefaultTargetTriple() : m.getTargetTriple());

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

    auto options = codegen::InitTargetOptionsFromCodeGenFlags(tt);
    TargetLibraryInfoImpl tli{Triple(m.getTargetTriple())};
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
    {
        // External opt -passes= keeps the module DataLayout and CodeGenOpt::None
        // (llvm/tools/opt/opt.cpp:384, 705-720). Native targets pass -mcpu/-mattr
        // only to llc, whereas Wasm passes its -mattr list to both opt and llc
        // (packages/driver/src/ToolOptions.cj:34-42).
        std::unique_ptr<TargetMachine> optTM;
        std::string optCPU, optFeatures;
        if (Triple(m.getTargetTriple()).getArch() != Triple::UnknownArch) {
            optCPU = codegen::getCPUStr();
            optFeatures = tt.isWasm() && !featureString.empty() ? featureString : codegen::getFeaturesStr();
            optTM.reset(target->createTargetMachine(tt.str(), optCPU, optFeatures, options,
                codegen::getExplicitRelocModel(), codegen::getExplicitCodeModel(), CodeGenOpt::None));
            if (!optTM)
                return backendError(outError, "could not create LLVM optimizer target machine");
        }
        codegen::setFunctionAttributes(optCPU, optFeatures, m);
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
    // Match llc's CJ instruction selector on targets defaulting to GlobalISel.
    if (CJPipeline)
        tm->setGlobalISel(false);
    m.setDataLayout(tm->createDataLayout());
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
