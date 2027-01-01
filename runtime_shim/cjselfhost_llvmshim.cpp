// Self-host LLVM FFI C-shim.
//
// Bridges LLVM C++ APIs that have NO LLVM-C (C ABI) equivalent, so the
// self-hosted Cangjie CodeGen can faithfully mirror the C++ compiler.
// Linked statically into the `cjc` executable (see packages/cjc/cjpm.toml
// link-option). Undefined LLVM symbols resolve against the versioned libLLVM
// shared library selected by LLVM_VERSION, which
// cjc already links at runtime.
//
// Build: runtime_shim/build_shim.mjs
//
// Entries grow as more LLVM-C gaps surface during the port.
//   R-A': GlobalVariable::addAttribute(StringRef,StringRef)  -- no LLVM-C ABI.
//         C++ use: src/CodeGen/CJNative/EmitPackageIR.cpp:701  gv->addAttribute(GC_KLASS_ATTR)
//         GC_KLASS_ATTR = "CFileKlass"  (src/CodeGen/Utils/Constants.h:35)
//   CGFunction::AddZeroInitForStructWithRefField support:
//         src/CodeGen/CGFunction.cpp:262-274, 329-350.
//   CGFunction::EraseReplaceableAlloca support:
//         src/CodeGen/CGFunction.cpp:252  specificInst->moveBefore(&entryBB.front())
//   CGCFFI ABI classifier support:
//         src/CodeGen/CJNative/CJNativeCGCFFI.cpp:542  type.getPrimitiveSizeInBits()
//   With-TypeInfo wrapper rewrite support:
//         src/CodeGen/CJNative/EmitPackageIR.cpp:526-616  llvm::CallBase/InvokeInst APIs.
//   Constant array literal support:
//         src/CodeGen/Utils/CGUtils.cpp:250-255  llvm::dyn_cast<llvm::Constant>(value).
//   IRBuilder2::IsGlobalVariableBasePtr support:
//         src/CodeGen/CJNative/CJNativeIRBuilder.cpp:456-459  Value::stripInBoundsOffsets().
//   IRBuilder2 fast-math default flags:
//         src/CodeGen/IRBuilder.cpp:19-22 and IRBuilder.h:34-37
//         FastMathFlags::setFast + IRBuilder::setFastMathFlags.
//   DIBuilder subprogram support:
//         src/CodeGen/DIBuilder.cpp:204-207, 282-283, 455-476  C++ overloads not exposed exactly by LLVM-C.
//   DIBuilder composite type support:
//         src/CodeGen/DIBuilder.cpp:718-722, 899-917, 1102-1539.
//   CGFunction::RemoveUnreachableBlocks support:
//         src/CodeGen/CGFunction.cpp:211-217  llvm::removeUnreachableBlocks(Function&).
//   IncrementalGen LLVM value mapper support:
//         src/CodeGen/IncrementalGen/IncrementalGen.cpp:159-166,275-365
//         llvm::ValueToValueMapTy/MapValue/MapMetadata/CloneFunctionInto/CloneBasicBlock.
//   IncrementalGen module-merge support:
//         src/CodeGen/IncrementalGen/IncrementalGen.cpp:52-91,143-176,214-224,228-273,298-334,349,433-459,462-525
//         and src/CodeGen/CGModule.cpp:183-188: GlobalVariable attribute copy/query/removal,
//         Function::Create with address space, copyAttributesFrom, DISubprogram::replaceUnit,
//         BasicBlock::dropAllReferences, GlobalObject::clearMetadata, DICompileUnit
//         global-variable tuple lifecycle, generic Use::getUser, removeDeadConstantUsers,
//         setDSOLocal, NamedMDNode clearOperands/eraseFromParent.

#include <llvm-c/Core.h>
#include <llvm-c/DebugInfo.h>
#include <llvm-c/Target.h>

#include <algorithm>
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <type_traits>
#include <vector>

#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/StringRef.h"
#include "llvm/Analysis/LoopInfo.h"
#include "llvm/Bitcode/BitcodeReader.h"
#include "llvm/Object/Archive.h"
#include "llvm/Support/MemoryBuffer.h"
#include "llvm/IR/BasicBlock.h"
#include "llvm/IR/CFG.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/Support/ErrorHandling.h"
#include "llvm/IR/DIBuilder.h"
#include "llvm/IR/DebugInfoMetadata.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/GlobalObject.h"
#include "llvm/IR/GlobalVariable.h"
#include "llvm/IR/InlineAsm.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/InstrTypes.h"
#include "llvm/IR/Instruction.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/Metadata.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Operator.h"
#include "llvm/IR/Use.h"
#include "llvm/IR/User.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/Local.h"
#include "llvm/Transforms/Utils/ModuleUtils.h"
#include "llvm/Transforms/Utils/ValueMapper.h"
#include "llvm/IR/Value.h"

#include "llvm/Analysis/CallGraph.h"

using namespace llvm;

// Read metadata eagerly, leaving function bodies lazy. A bitcode file can
// itself contain multiple modules. Every module must opt into the contract.
static bool hasClosedInterfaceTables(MemoryBufferRef Buffer)
{
    auto Modules = getBitcodeModuleList(Buffer);
    if (!Modules) {
        consumeError(Modules.takeError());
        return false;
    }
    for (auto &BC : *Modules) {
        LLVMContext Context;
        auto M = BC.getLazyModule(Context, false, false);
        if (!M) {
            consumeError(M.takeError());
            return false;
        }
        auto *Flag = mdconst::dyn_extract_or_null<ConstantInt>((*M)->getModuleFlag("CJ.InterfaceWPD"));
        if (!Flag || !Flag->isOne() || (*M)->getModuleFlag("CJ.OpenInterfaceTables"))
            return false;
    }
    return !Modules->empty();
}

extern "C" int LLVMSelfhostHasClosedInterfaceTables(const char *Path)
{
    auto File = MemoryBuffer::getFile(Path);
    if (!File)
        return false;
    auto Buffer = (*File)->getMemBufferRef();
    if (!Buffer.getBuffer().starts_with("!<arch>\n"))
        return hasClosedInterfaceTables(Buffer);

    auto Archive = object::Archive::create(Buffer);
    if (!Archive) {
        consumeError(Archive.takeError());
        return false;
    }
    bool Found = false;
    Error Err = Error::success();
    for (auto &Child : (*Archive)->children(Err)) {
        auto Member = Child.getMemoryBufferRef();
        if (!Member) {
            consumeError(Member.takeError());
            return false;
        }
        if (!hasClosedInterfaceTables(*Member))
            return false;
        Found = true;
    }
    if (Err) {
        consumeError(std::move(Err));
        return false;
    }
    return Found;
}

namespace {
struct LLVMSelfhostLoopInfoState {
    DominatorTree domTree;
    LoopInfoBase<BasicBlock, Loop> loopInfo;

    explicit LLVMSelfhostLoopInfoState(Function& function) : domTree(function), loopInfo()
    {
        loopInfo.analyze(domTree);
    }
};

[[noreturn]] void FailConvertArgsType(const char *reason)
{
    std::fprintf(stderr, "cjcj LLVM shim: ConvertArgsType rejected invalid call: %s\n", reason);
    std::fflush(stderr);
    std::exit(EXIT_FAILURE);
}

void ConvertArgsType(IRBuilder<> &builder, Function *func, std::vector<Value*> &args)
{
    if (func == nullptr) {
        FailConvertArgsType("null callee");
    }
    auto *functionType = func->getFunctionType();
    if (args.size() != func->arg_size()) {
        FailConvertArgsType("argument count does not match callee parameter count");
    }
    for (size_t idx = 0; idx < args.size(); ++idx) {
        if (args[idx] == nullptr) {
            FailConvertArgsType("null argument");
        }
        auto *argumentType = args[idx]->getType();
        auto *parameterType = functionType->getParamType(idx);
        if (argumentType == parameterType) {
            continue;
        }
        if (!argumentType->isPointerTy()) {
            continue;
        }
        if (parameterType == nullptr || !parameterType->isPointerTy()) {
            FailConvertArgsType("pointer argument has a non-pointer parameter type");
        }
        args[idx] = builder.CreatePointerCast(args[idx], parameterType);
    }
}

LLVMValueRef CreateGCStaticAggCall(LLVMBuilderRef Builder, LLVMModuleRef Module, LLVMTypeRef AggType,
    LLVMValueRef Dest, LLVMValueRef Source, LLVMValueRef Size, LLVMTypeRef SizeType, Intrinsic::ID ID)
{
    if (Builder == nullptr || Module == nullptr || SizeType == nullptr || Dest == nullptr || Source == nullptr ||
        Size == nullptr) {
        FailConvertArgsType("null LLVM C API handle");
    }
    auto *builder = unwrap(Builder);
    auto *module = unwrap(Module);
    auto *sizeType = unwrap<Type>(SizeType);
    auto *dest = unwrap(Dest);
    auto *source = unwrap(Source);
    auto *size = unwrap(Size);
    if (builder == nullptr || module == nullptr || sizeType == nullptr || dest == nullptr || source == nullptr ||
        size == nullptr) {
        FailConvertArgsType("unwrap produced a null LLVM object");
    }
    auto *func = Intrinsic::getOrInsertDeclaration(module, ID, {sizeType});
    if (func == nullptr) {
        FailConvertArgsType("intrinsic declaration is null");
    }
    std::vector<Value*> args{dest, source, size};
    if (ID == Intrinsic::cj_gcwrite_static_struct) {
        if (auto *size = dyn_cast<ConstantInt>(args[2]); size && size->isZero()) {
            return nullptr;
        }
    }
    args[2] = builder->CreateZExtOrTrunc(args[2], sizeType);
    ConvertArgsType(*builder, func, args);
    auto *inst = builder->CreateCall(func->getFunctionType(), func, args);
    (void)AggType;
    return wrap(inst);
}
} // namespace

using LLVMSelfhostLoopInfoRef = LLVMSelfhostLoopInfoState*;
using LLVMSelfhostLoopRef = Loop*;
using LLVMSelfhostValueToValueMapRef = ValueToValueMapTy*;

// Mirror TranslateLitConstant's `static_cast<float>(strtold(...))`
// (src/CHIR/AST2CHIR/TranslateASTNode/TranslateLitConstExpr.cpp:25,80).
// LLVM's generated lists enumerate the components present in the linked library.
// A null name registers every configured target; a named request reports absence.
extern "C" int LLVMSelfhostInitTargetComponent(const char *name, unsigned component)
{
    bool found = false;
    switch (component) {
    case 0:
#define LLVM_TARGET(T) if (!name || std::strcmp(name, #T) == 0) { LLVMInitialize##T##TargetInfo(); found = true; }
#include "llvm/Config/Targets.def"
        break;
    case 1:
#define LLVM_TARGET(T) if (!name || std::strcmp(name, #T) == 0) { LLVMInitialize##T##Target(); found = true; }
#include "llvm/Config/Targets.def"
        break;
    case 2:
#define LLVM_TARGET(T) if (!name || std::strcmp(name, #T) == 0) { LLVMInitialize##T##TargetMC(); found = true; }
#include "llvm/Config/Targets.def"
        break;
    case 3:
#define LLVM_ASM_PRINTER(T) if (!name || std::strcmp(name, #T) == 0) { LLVMInitialize##T##AsmPrinter(); found = true; }
#include "llvm/Config/AsmPrinters.def"
        break;
    case 4:
#define LLVM_ASM_PARSER(T) if (!name || std::strcmp(name, #T) == 0) { LLVMInitialize##T##AsmParser(); found = true; }
#include "llvm/Config/AsmParsers.def"
        break;
    case 5:
#define LLVM_DISASSEMBLER(T) if (!name || std::strcmp(name, #T) == 0) { LLVMInitialize##T##Disassembler(); found = true; }
#include "llvm/Config/Disassemblers.def"
        break;
    default: break;
    }
    return found;
}

// Mirror C++ `llvm::ArrayType::get(Type*, uint64_t)` as used by CGVArrayType::GenLLVMType
// (src/CodeGen/Base/CGTypes/CGVArrayType.cpp:22-44). LLVM's LLVMArrayType2 C API is
// the C LLVMArrayType truncates to unsigned; VArray element counts are uint64_t in C++.
extern "C" LLVMTypeRef LLVMSelfhostArrayType64(LLVMTypeRef ElementType, uint64_t ElementCount)
{
    return wrap(ArrayType::get(unwrap(ElementType), ElementCount));
}

// Mirror C++ `gv->addAttribute(Kind, Val)` (llvm/IR/GlobalVariable.h:239).
// Val may be empty (KLen/VLen are explicit lengths; no NUL assumption).
extern "C" void LLVMGlobalObjectAddStringAttribute(
        LLVMValueRef GV, const char *K, unsigned KLen, const char *V, unsigned VLen) {
    unwrap<GlobalVariable>(GV)->addAttribute(StringRef(K, KLen), StringRef(V, VLen));
}

// Mirror C++ `rawGV->addAttribute(llvm::Attribute::ReadOnly)`
// (src/CodeGen/EmitGlobalVariableIR.cpp:63).
extern "C" void LLVMSelfhostGlobalVariableAddDebugInfo(LLVMValueRef GV, LLVMMetadataRef Expression)
{
    unwrap<GlobalVariable>(GV)->addDebugInfo(unwrap<DIGlobalVariableExpression>(Expression));
}

extern "C" void LLVMSelfhostGlobalVariableAddEnumAttribute(LLVMValueRef GV, unsigned KindId)
{
    unwrap<GlobalVariable>(GV)->addAttribute(static_cast<Attribute::AttrKind>(KindId));
}

extern "C" LLVMBasicBlockRef LLVMSelfhostGetNearestCommonAncestorOfBasicBlocks(
        LLVMBasicBlockRef *BBs, unsigned Count)
{
    if (Count == 0) {
        return nullptr;
    }
    auto *pre = unwrap(BBs[0]);
    auto *function = pre->getParent();
    DominatorTree dt(*function);
    for (unsigned idx = 1; idx < Count; ++idx) {
        auto *cur = unwrap(BBs[idx]);
        pre = dt.findNearestCommonDominator(pre, cur);
    }
    return wrap(pre);
}

extern "C" LLVMSelfhostLoopInfoRef LLVMSelfhostCreateLoopInfo(LLVMValueRef Fn)
{
    return new LLVMSelfhostLoopInfoState(*unwrap<Function>(Fn));
}

extern "C" void LLVMSelfhostDisposeLoopInfo(LLVMSelfhostLoopInfoRef Info)
{
    delete Info;
}

extern "C" LLVMSelfhostValueToValueMapRef LLVMSelfhostCreateValueToValueMap()
{
    return new ValueToValueMapTy();
}

extern "C" void LLVMSelfhostDisposeValueToValueMap(LLVMSelfhostValueToValueMapRef ValueMap)
{
    delete ValueMap;
}

extern "C" void LLVMSelfhostValueToValueMapSet(
    LLVMSelfhostValueToValueMapRef ValueMap, LLVMValueRef Source, LLVMValueRef Dest)
{
    (*ValueMap)[unwrap(Source)] = unwrap(Dest);
}

extern "C" LLVMValueRef LLVMSelfhostMapValue(
    LLVMValueRef ValueRef, LLVMSelfhostValueToValueMapRef ValueMap)
{
    return wrap(MapValue(unwrap(ValueRef), *ValueMap));
}

extern "C" LLVMMetadataRef LLVMSelfhostMapMetadata(
    LLVMMetadataRef MetadataRef, LLVMSelfhostValueToValueMapRef ValueMap)
{
    return wrap(MapMetadata(unwrap(MetadataRef), *ValueMap));
}

extern "C" void LLVMSelfhostCloneFunctionInto(
    LLVMValueRef NewFunction, LLVMValueRef OldFunction, LLVMSelfhostValueToValueMapRef ValueMap)
{
    SmallVector<ReturnInst*, 8> returns;
    CloneFunctionInto(unwrap<Function>(NewFunction), unwrap<Function>(OldFunction), *ValueMap,
        CloneFunctionChangeType::DifferentModule, returns);
}

namespace {
// Clones every definition that may reach a suspending import (directly, via
// indirect calls / closures / vtables, or across packages) with one trailing
// private owner parameter. Indirect calls look up the immutable function-pair
// table (orig -> owned) without ever storing an owner in TLS or a global.
class JspiOwnerThreader {
public:
    JspiOwnerThreader(Module &M, LLVMValueRef *Imports, LLVMValueRef *Fibers, LLVMValueRef *Legacies, unsigned Count)
        : M(M), Ctx(M.getContext()), PtrTy(PointerType::getUnqual(Ctx)), I32Ty(Type::getInt32Ty(Ctx)),
          VoidTy(Type::getVoidTy(Ctx))
    {
        SmallVector<Function *, 16> Work;
        for (unsigned I = 0; I != Count; ++I) {
            auto *Import = unwrap<Function>(Imports[I]);
            auto *Fiber = unwrap<Function>(Fibers[I]);
            auto *Legacy = unwrap<Function>(Legacies[I]);
            ImportSet.insert(Import);
            Targets[Import] = Fiber;
            ImportPairs.push_back({Legacy, Fiber});
            Work.push_back(Import);
        }

        // Seed functions that make indirect calls or call external cross-package
        // functions: either can dynamically reach a suspending import.
        for (Function &F : M) {
            if (!isCloneableDefinition(&F)) { continue; }
            bool MayReach = false;
            for (Instruction &I : instructions(F)) {
                auto *Call = dyn_cast<CallBase>(&I);
                if (!Call || Call->isInlineAsm()) { continue; }
                Value *Op = Call->getCalledOperand();
                Function *Callee = dyn_cast<Function>(Op->stripPointerCasts());
                if (!Callee || Callee->getFunctionType() != Call->getFunctionType()) {
                    if (!Call->getFunctionType()->isVarArg()) { MayReach = true; break; }
                } else if (isCrossPackageTarget(Callee)) {
                    MayReach = true; break;
                }
            }
            if (MayReach && Suspending.insert(&F).second) { Work.push_back(&F); }
        }

        while (!Work.empty()) {
            Function *Callee = Work.pop_back_val();
            for (User *U : Callee->users()) {
                auto *Call = dyn_cast<CallBase>(U);
                if (!Call || Call->getCalledOperand() != Callee) { continue; }
                Function *Caller = Call->getFunction();
                if (isCloneableDefinition(Caller) && Suspending.insert(Caller).second) {
                    Work.push_back(Caller);
                }
            }
        }
    }

    Function *runRoot(Function *Root)
    {
        Function *Result = owned(Root);
        drainPending();
        return Result ? Result : Root;
    }

    void materializeExportedAndAddressTaken()
    {
        SmallVector<Function *, 32> Candidates;
        for (Function &F : M) {
            if (Suspending.contains(&F) && !ImportSet.contains(&F)) {
                if (!F.hasLocalLinkage() || F.hasAddressTaken(nullptr, false, true, true)) {
                    Candidates.push_back(&F);
                }
            }
        }
        for (Function *F : Candidates) { (void)owned(F); }
        drainPending();
    }

    void finalizeMap()
    {
        SmallVector<std::pair<Function *, Function *>, 32> Pairs(ImportPairs.begin(), ImportPairs.end());
        for (auto &[Orig, Clone] : ClonedDefs) {
            if (!Orig->hasLocalLinkage() || Orig->hasAddressTaken(nullptr, false, true, true)) {
                Pairs.push_back({Orig, Clone});
            }
        }
        if (Pairs.empty() && !LookupFn) { return; }

        GlobalVariable *Head = getOrCreateMapHead();
        if (LookupFn) { (void)getOrCreateLookupFn(); }
        if (Pairs.empty()) { return; }

        auto *PairTy = StructType::get(Ctx, {PtrTy, PtrTy});
        auto *NodeTy = getMapNodeType();
        SmallVector<Constant *, 32> Entries;
        Entries.reserve(Pairs.size());
        for (auto &[Orig, Owned] : Pairs) {
            Entries.push_back(ConstantStruct::get(PairTy, {Orig, Owned}));
        }
        auto *ArrTy = ArrayType::get(PairTy, Entries.size());
        auto *PairsGV = new GlobalVariable(M, ArrTy, /*isConstant=*/true, GlobalValue::InternalLinkage,
            ConstantArray::get(ArrTy, Entries), ".cj.wasm.jspi.pairs");
        auto *NodeInit = ConstantStruct::get(NodeTy, {
            ConstantPointerNull::get(PtrTy),
            PairsGV,
            ConstantInt::get(I32Ty, Entries.size()),
            ConstantInt::get(I32Ty, 0)
        });
        auto *NodeGV = new GlobalVariable(M, NodeTy, /*isConstant=*/false, GlobalValue::InternalLinkage,
            NodeInit, ".cj.wasm.jspi.node");

        auto *CtorTy = FunctionType::get(VoidTy, false);
        auto *Ctor = Function::Create(CtorTy, GlobalValue::InternalLinkage, ".cj.wasm.jspi.register_map", &M);
        Ctor->addFnAttr("cj-wasm-frameless");
        auto *EntryBB = BasicBlock::Create(Ctx, "entry", Ctor);
        auto *RegBB = BasicBlock::Create(Ctx, "register", Ctor);
        auto *DoneBB = BasicBlock::Create(Ctx, "done", Ctor);
        IRBuilder<> B(EntryBB);
        Value *FlagPtr = B.CreateStructGEP(NodeTy, NodeGV, 3);
        Value *Registered = B.CreateLoad(I32Ty, FlagPtr);
        B.CreateCondBr(B.CreateICmpNE(Registered, ConstantInt::get(I32Ty, 0)), DoneBB, RegBB);
        B.SetInsertPoint(RegBB);
        B.CreateStore(ConstantInt::get(I32Ty, 1), FlagPtr);
        Value *Prev = B.CreateLoad(PtrTy, Head);
        B.CreateStore(Prev, B.CreateStructGEP(NodeTy, NodeGV, 0));
        B.CreateStore(NodeGV, Head);
        B.CreateBr(DoneBB);
        B.SetInsertPoint(DoneBB);
        B.CreateRetVoid();
        appendToGlobalCtors(M, Ctor, 65535);
    }

private:
    static bool isRuntimeOrIntrinsic(const Function *F)
    {
        if (F->isIntrinsic()) { return true; }
        StringRef Name = F->getName();
        if (Name.starts_with("cjw_") || Name.starts_with("CJ_MCC_") || Name.starts_with("CJ_MRT_") ||
            Name.starts_with("__cjw_") || Name.starts_with("__wasm_") || Name.starts_with("llvm.") ||
            Name.starts_with(".cj.") || Name.contains(".jspi")) {
            return true;
        }
        return Name == "malloc" || Name == "free" || Name == "calloc" || Name == "realloc" ||
            Name == "memcpy" || Name == "memmove" || Name == "memset" ||
            Name == "abort" || Name == "exit" || Name == "_exit";
    }

    bool isNonSuspendingWasmImport(const Function *F) const
    {
        return F->hasFnAttribute("wasm-import-module") && !ImportSet.contains(F);
    }

    bool isCrossPackageTarget(const Function *F) const
    {
        return (F->isDeclaration() || F->hasAvailableExternallyLinkage()) && !F->isVarArg() &&
            !isRuntimeOrIntrinsic(F) && !isNonSuspendingWasmImport(F) && !ImportSet.contains(F);
    }

    bool isCloneableDefinition(const Function *F) const
    {
        return !F->isDeclaration() && !F->hasAvailableExternallyLinkage() && !F->isVarArg() &&
            !isRuntimeOrIntrinsic(F) && !F->hasFnAttribute("wasm-export-name") &&
            !F->hasFnAttribute("cj-wasm-frameless");
    }

    void drainPending()
    {
        while (!Pending.empty()) { rewrite(*Pending.pop_back_val()); }
    }

    StructType *getMapNodeType()
    {
        return StructType::get(Ctx, {PtrTy, PtrTy, I32Ty, I32Ty});
    }

    GlobalVariable *getOrCreateMapHead()
    {
        if (MapHead) { return MapHead; }
        if (auto *Existing = M.getNamedGlobal("__cjw_jspi_map_head")) {
            MapHead = Existing;
            return MapHead;
        }
        MapHead = new GlobalVariable(M, PtrTy, /*isConstant=*/false, GlobalValue::LinkOnceODRLinkage,
            ConstantPointerNull::get(PtrTy), "__cjw_jspi_map_head");
        return MapHead;
    }

    Function *getOrCreateLookupFn()
    {
        if (LookupFn) { return LookupFn; }
        if (auto *Existing = M.getFunction("__cjw_jspi_lookup_owned")) {
            LookupFn = Existing;
            return LookupFn;
        }
        auto *FnTy = FunctionType::get(PtrTy, {PtrTy}, false);
        LookupFn = Function::Create(FnTy, GlobalValue::LinkOnceODRLinkage, "__cjw_jspi_lookup_owned", &M);
        LookupFn->addFnAttr("cj-wasm-frameless");
        GlobalVariable *Head = getOrCreateMapHead();
        auto *PairTy = StructType::get(Ctx, {PtrTy, PtrTy});
        auto *NodeTy = getMapNodeType();

        auto *EntryBB = BasicBlock::Create(Ctx, "entry", LookupFn);
        auto *NodeLoop = BasicBlock::Create(Ctx, "node.loop", LookupFn);
        auto *NodeBody = BasicBlock::Create(Ctx, "node.body", LookupFn);
        auto *PairLoop = BasicBlock::Create(Ctx, "pair.loop", LookupFn);
        auto *PairCheck = BasicBlock::Create(Ctx, "pair.check", LookupFn);
        auto *FoundBB = BasicBlock::Create(Ctx, "found", LookupFn);
        auto *PairNext = BasicBlock::Create(Ctx, "pair.next", LookupFn);
        auto *NodeNext = BasicBlock::Create(Ctx, "node.next", LookupFn);
        auto *NotFoundBB = BasicBlock::Create(Ctx, "not.found", LookupFn);

        Value *FP = LookupFn->getArg(0);
        FP->setName("fp");

        IRBuilder<> B(EntryBB);
        Value *First = B.CreateLoad(PtrTy, Head);
        B.CreateBr(NodeLoop);

        B.SetInsertPoint(NodeLoop);
        PHINode *NodePhi = B.CreatePHI(PtrTy, 2, "node");
        NodePhi->addIncoming(First, EntryBB);
        B.CreateCondBr(B.CreateICmpEQ(NodePhi, ConstantPointerNull::get(PtrTy)), NotFoundBB, NodeBody);

        B.SetInsertPoint(NodeBody);
        Value *Pairs = B.CreateLoad(PtrTy, B.CreateStructGEP(NodeTy, NodePhi, 1));
        Value *Count = B.CreateLoad(I32Ty, B.CreateStructGEP(NodeTy, NodePhi, 2));
        B.CreateBr(PairLoop);

        B.SetInsertPoint(PairLoop);
        PHINode *IdxPhi = B.CreatePHI(I32Ty, 2, "idx");
        IdxPhi->addIncoming(ConstantInt::get(I32Ty, 0), NodeBody);
        B.CreateCondBr(B.CreateICmpEQ(IdxPhi, Count), NodeNext, PairCheck);

        B.SetInsertPoint(PairCheck);
        Value *OrigPtr = B.CreateInBoundsGEP(PairTy, Pairs, {IdxPhi, ConstantInt::get(I32Ty, 0)});
        Value *Orig = B.CreateLoad(PtrTy, OrigPtr);
        B.CreateCondBr(B.CreateICmpEQ(Orig, FP), FoundBB, PairNext);

        B.SetInsertPoint(FoundBB);
        Value *OwnedPtr = B.CreateInBoundsGEP(PairTy, Pairs, {IdxPhi, ConstantInt::get(I32Ty, 1)});
        B.CreateRet(B.CreateLoad(PtrTy, OwnedPtr));

        B.SetInsertPoint(PairNext);
        Value *NextIdx = B.CreateAdd(IdxPhi, ConstantInt::get(I32Ty, 1), "", /*HasNUW=*/true);
        IdxPhi->addIncoming(NextIdx, PairNext);
        B.CreateBr(PairLoop);

        B.SetInsertPoint(NodeNext);
        Value *NextNode = B.CreateLoad(PtrTy, B.CreateStructGEP(NodeTy, NodePhi, 0));
        NodePhi->addIncoming(NextNode, NodeNext);
        B.CreateBr(NodeLoop);

        B.SetInsertPoint(NotFoundBB);
        B.CreateRet(ConstantPointerNull::get(PtrTy));
        return LookupFn;
    }

    Function *owned(Function *F)
    {
        if (Function *Known = Targets.lookup(F)) { return Known; }
        if (!Suspending.contains(F) || F->isVarArg()) { return nullptr; }
        SmallVector<Type *, 8> Params(F->getFunctionType()->params());
        Params.push_back(PtrTy);
        GlobalValue::LinkageTypes Linkage = F->hasLocalLinkage()
            ? GlobalValue::InternalLinkage
            : (F->isWeakForLinker() ? GlobalValue::WeakODRLinkage : GlobalValue::ExternalLinkage);
        auto *Clone = Function::Create(FunctionType::get(F->getReturnType(), Params, false),
            Linkage, F->getAddressSpace(), F->getName() + ".jspi", F->getParent());
        ValueToValueMapTy Values;
        for (Argument &A : F->args()) {
            Values[&A] = Clone->getArg(A.getArgNo());
            Clone->getArg(A.getArgNo())->setName(A.getName());
        }
        Clone->getArg(F->arg_size())->setName("jspi.owner");
        SmallVector<ReturnInst *, 8> Returns;
        CloneFunctionInto(Clone, F, Values, CloneFunctionChangeType::LocalChangesOnly, Returns);
        Clone->setVisibility(GlobalValue::DefaultVisibility);
        Clone->setDLLStorageClass(GlobalValue::DefaultStorageClass);
        Clone->setLinkage(Linkage);
        Clone->setComdat(nullptr);
        Clone->removeFnAttr("wasm-export-name");
        Targets[F] = Clone;
        ClonedDefs.push_back({F, Clone});
        Pending.push_back(Clone);
        return Clone;
    }

    // Weak interposable fallback for cross-package declarations. A strong
    // `<callee>.jspi` in another package compiled with --wasm-stack-switching
    // overrides this at link time; packages compiled without it keep the
    // direct call with no undefined symbol.
    Function *getOrCreateCrossPackageStub(Function *Callee)
    {
        if (Function *Known = Targets.lookup(Callee)) { return Known; }
        SmallVector<Type *, 8> Params(Callee->getFunctionType()->params());
        Params.push_back(PtrTy);
        auto *StubTy = FunctionType::get(Callee->getReturnType(), Params, false);
        auto *Stub = Function::Create(StubTy, GlobalValue::WeakAnyLinkage, Callee->getAddressSpace(),
            Callee->getName() + ".jspi", &M);
        Stub->setCallingConv(Callee->getCallingConv());
        Stub->addFnAttr(Attribute::NoInline);
        AttributeList OrigAttrs = Callee->getAttributes();
        for (unsigned I = 0, E = Callee->arg_size(); I != E; ++I) {
            Stub->addParamAttrs(I, AttrBuilder(Ctx, OrigAttrs.getParamAttrs(I)));
        }
        Stub->addRetAttrs(AttrBuilder(Ctx, OrigAttrs.getRetAttrs()));
        auto *BB = BasicBlock::Create(Ctx, "entry", Stub);
        IRBuilder<> B(BB);
        SmallVector<Value *, 8> Args;
        for (unsigned I = 0, E = Callee->arg_size(); I != E; ++I) { Args.push_back(Stub->getArg(I)); }
        auto *Forward = B.CreateCall(Callee->getFunctionType(), Callee, Args);
        Forward->setCallingConv(Callee->getCallingConv());
        Forward->setAttributes(OrigAttrs);
        if (Callee->getReturnType()->isVoidTy()) { B.CreateRetVoid(); }
        else { B.CreateRet(Forward); }
        Targets[Callee] = Stub;
        return Stub;
    }

    static CallBase *createCallLike(CallBase *Orig, FunctionType *FTy, Value *Callee, ArrayRef<Value *> Args,
        ArrayRef<OperandBundleDef> Bundles, BasicBlock *NormDest, BasicBlock *UnwDest, BasicBlock *InsertBB)
    {
        CallBase *New;
        if (isa<InvokeInst>(Orig)) {
            New = InvokeInst::Create(FTy, Callee, NormDest, UnwDest, Args, Bundles, "", InsertBB);
        } else {
            New = CallInst::Create(FTy, Callee, Args, Bundles, "", InsertBB);
        }
        New->setCallingConv(Orig->getCallingConv());
        New->setAttributes(Orig->getAttributes());
        New->copyMetadata(*Orig);
        return New;
    }

    void rewriteIndirect(CallBase *Call, Value *Owner)
    {
        FunctionType *OrigFTy = Call->getFunctionType();
        if (OrigFTy->isVarArg()) { return; }
        Value *CalleeOp = Call->getCalledOperand();
        SmallVector<Type *, 8> OwnedParams(OrigFTy->params());
        OwnedParams.push_back(PtrTy);
        auto *OwnedFTy = FunctionType::get(OrigFTy->getReturnType(), OwnedParams, false);

        SmallVector<Value *, 8> OrigArgs(Call->args());
        SmallVector<Value *, 8> OwnedArgs(Call->args());
        OwnedArgs.push_back(Owner);
        SmallVector<OperandBundleDef, 1> Bundles;
        Call->getOperandBundlesAsDefs(Bundles);

        Function *Lookup = getOrCreateLookupFn();
        BasicBlock *OrigBB = Call->getParent();
        Function *ParentFn = OrigBB->getParent();

        if (auto *Invoke = dyn_cast<InvokeInst>(Call)) {
            BasicBlock *NormDest = Invoke->getNormalDest();
            BasicBlock *UnwDest = Invoke->getUnwindDest();
            auto *OwnedBB = BasicBlock::Create(Ctx, "jspi.ind.owned", ParentFn);
            auto *PlainBB = BasicBlock::Create(Ctx, "jspi.ind.orig", ParentFn);
            auto *MergeBB = BasicBlock::Create(Ctx, "jspi.ind.merge", ParentFn);

            IRBuilder<> B(Call);
            Value *OwnedFP = B.CreateCall(Lookup->getFunctionType(), Lookup, {CalleeOp});
            Value *HasOwned = B.CreateICmpNE(OwnedFP, ConstantPointerNull::get(PtrTy));
            B.CreateCondBr(HasOwned, OwnedBB, PlainBB);

            CallBase *OwnedCall = createCallLike(Invoke, OwnedFTy, OwnedFP, OwnedArgs, Bundles, MergeBB, UnwDest, OwnedBB);
            CallBase *PlainCall = createCallLike(Invoke, OrigFTy, CalleeOp, OrigArgs, Bundles, MergeBB, UnwDest, PlainBB);

            IRBuilder<> MB(MergeBB);
            if (!OrigFTy->getReturnType()->isVoidTy()) {
                PHINode *Res = MB.CreatePHI(OrigFTy->getReturnType(), 2);
                Res->addIncoming(OwnedCall, OwnedBB);
                Res->addIncoming(PlainCall, PlainBB);
                Res->takeName(Invoke);
                Invoke->replaceAllUsesWith(Res);
            }
            MB.CreateBr(NormDest);

            for (PHINode &P : NormDest->phis()) {
                for (unsigned I = 0, E = P.getNumIncomingValues(); I != E; ++I) {
                    if (P.getIncomingBlock(I) == OrigBB) { P.setIncomingBlock(I, MergeBB); }
                }
            }
            for (PHINode &P : UnwDest->phis()) {
                int Idx = P.getBasicBlockIndex(OrigBB);
                if (Idx >= 0) {
                    Value *Incoming = P.getIncomingValue(Idx);
                    P.removeIncomingValue(Idx, /*DeletePHIIfEmpty=*/false);
                    P.addIncoming(Incoming, OwnedBB);
                    P.addIncoming(Incoming, PlainBB);
                }
            }
            Invoke->eraseFromParent();
            return;
        }

        BasicBlock *MergeBB = OrigBB->splitBasicBlock(Call, "jspi.ind.merge");
        auto *OwnedBB = BasicBlock::Create(Ctx, "jspi.ind.owned", ParentFn, MergeBB);
        auto *PlainBB = BasicBlock::Create(Ctx, "jspi.ind.orig", ParentFn, MergeBB);
        OrigBB->getTerminator()->eraseFromParent();
        IRBuilder<> B(OrigBB);
        Value *OwnedFP = B.CreateCall(Lookup->getFunctionType(), Lookup, {CalleeOp});
        Value *HasOwned = B.CreateICmpNE(OwnedFP, ConstantPointerNull::get(PtrTy));
        B.CreateCondBr(HasOwned, OwnedBB, PlainBB);

        CallBase *OwnedCall = createCallLike(Call, OwnedFTy, OwnedFP, OwnedArgs, Bundles, nullptr, nullptr, OwnedBB);
        UncondBrInst::Create(MergeBB, OwnedBB);
        CallBase *PlainCall = createCallLike(Call, OrigFTy, CalleeOp, OrigArgs, Bundles, nullptr, nullptr, PlainBB);
        UncondBrInst::Create(MergeBB, PlainBB);

        if (!OrigFTy->getReturnType()->isVoidTy()) {
            IRBuilder<> MB(MergeBB, MergeBB->begin());
            PHINode *Res = MB.CreatePHI(OrigFTy->getReturnType(), 2);
            Res->addIncoming(OwnedCall, OwnedBB);
            Res->addIncoming(PlainCall, PlainBB);
            Res->takeName(Call);
            Call->replaceAllUsesWith(Res);
        }
        Call->eraseFromParent();
    }

    void rewrite(Function &Clone)
    {
        SmallVector<CallBase *, 16> Calls;
        for (Instruction &I : instructions(Clone)) {
            if (auto *Call = dyn_cast<CallBase>(&I)) { Calls.push_back(Call); }
        }
        Value *Owner = Clone.getArg(Clone.arg_size() - 1);
        for (CallBase *Call : Calls) {
            if (Call->isInlineAsm()) { continue; }
            auto *Callee = dyn_cast<Function>(Call->getCalledOperand()->stripPointerCasts());
            if (!Callee || Callee->getFunctionType() != Call->getFunctionType()) {
                rewriteIndirect(Call, Owner);
                continue;
            }
            Function *Target = owned(Callee);
            if (!Target && isCrossPackageTarget(Callee)) { Target = getOrCreateCrossPackageStub(Callee); }
            if (!Target) { continue; }
            SmallVector<Value *, 8> Args(Call->args());
            Args.push_back(Owner);
            SmallVector<OperandBundleDef, 1> Bundles;
            Call->getOperandBundlesAsDefs(Bundles);
            CallBase *New;
            if (auto *Invoke = dyn_cast<InvokeInst>(Call)) {
                New = InvokeInst::Create(Target->getFunctionType(), Target, Invoke->getNormalDest(),
                    Invoke->getUnwindDest(), Args, Bundles, "", Call->getIterator());
            } else {
                New = CallInst::Create(Target->getFunctionType(), Target, Args, Bundles, "", Call->getIterator());
            }
            New->setCallingConv(Target->getCallingConv());
            New->setAttributes(Call->getAttributes());
            New->copyMetadata(*Call);
            New->takeName(Call);
            Call->replaceAllUsesWith(New);
            Call->eraseFromParent();
        }
    }

    Module &M;
    LLVMContext &Ctx;
    PointerType *PtrTy;
    IntegerType *I32Ty;
    Type *VoidTy;
    GlobalVariable *MapHead = nullptr;
    Function *LookupFn = nullptr;
    SmallPtrSet<const Function *, 16> ImportSet;
    SmallVector<std::pair<Function *, Function *>, 16> ImportPairs;
    SmallVector<std::pair<Function *, Function *>, 32> ClonedDefs;
    DenseMap<Function *, Function *> Targets;
    SmallPtrSet<Function *, 32> Suspending;
    SmallVector<Function *, 16> Pending;
};
} // namespace

// Threads private JSPI owners through direct, indirect, closure and
// cross-package calls, and tags the module for fiber stack-bound checks.
extern "C" void LLVMSelfhostThreadJspiOwner(LLVMModuleRef ModRef, LLVMValueRef *Roots, uint32_t RootCount,
    LLVMValueRef *Imports, LLVMValueRef *Fibers, LLVMValueRef *Legacies, uint32_t ImportCount)
{
    Module &M = *unwrap(ModRef);
    M.setModuleFlag(Module::Override, "cj.wasm.stack_switching", 1u);
    JspiOwnerThreader Threader(M, Imports, Fibers, Legacies, ImportCount);
    for (uint32_t I = 0; I != RootCount; ++I) { Roots[I] = wrap(Threader.runRoot(unwrap<Function>(Roots[I]))); }
    Threader.materializeExportedAndAddressTaken();
    Threader.finalizeMap();
}

extern "C" LLVMBasicBlockRef LLVMSelfhostCloneBasicBlock(
    LLVMBasicBlockRef BasicBlockRef, LLVMSelfhostValueToValueMapRef ValueMap, LLVMValueRef FunctionRef)
{
    return wrap(CloneBasicBlock(unwrap(BasicBlockRef), *ValueMap, "", unwrap<Function>(FunctionRef)));
}

extern "C" LLVMSelfhostLoopRef LLVMSelfhostLoopInfoGetLoopFor(
        LLVMSelfhostLoopInfoRef Info, LLVMBasicBlockRef BB)
{
    return Info->loopInfo.getLoopFor(unwrap(BB));
}

extern "C" LLVMSelfhostLoopRef LLVMSelfhostLoopGetOutermostLoop(LLVMSelfhostLoopRef LoopRef)
{
    return LoopRef->getOutermostLoop();
}

extern "C" LLVMBasicBlockRef LLVMSelfhostLoopGetLoopPreheader(LLVMSelfhostLoopRef LoopRef)
{
    return wrap(LoopRef->getLoopPreheader());
}

extern "C" LLVMBasicBlockRef LLVMSelfhostLoopGetHeader(LLVMSelfhostLoopRef LoopRef)
{
    return wrap(LoopRef->getHeader());
}

extern "C" int LLVMSelfhostLoopContainsBasicBlock(LLVMSelfhostLoopRef LoopRef, LLVMBasicBlockRef BB)
{
    return LoopRef->contains(unwrap(BB)) ? 1 : 0;
}

extern "C" unsigned LLVMSelfhostGetBasicBlockPredecessorCount(LLVMBasicBlockRef BB)
{
    return pred_size(unwrap(BB));
}

extern "C" void LLVMSelfhostGetBasicBlockPredecessors(LLVMBasicBlockRef BB, LLVMBasicBlockRef *Preds)
{
    unsigned idx = 0;
    for (auto *pred : predecessors(unwrap(BB))) {
        Preds[idx++] = wrap(pred);
    }
}

extern "C" LLVMBasicBlockRef LLVMSelfhostBasicBlockGetUniqueSuccessor(LLVMBasicBlockRef BB)
{
    return wrap(unwrap(BB)->getUniqueSuccessor());
}

extern "C" int LLVMSelfhostIsBranchInst(LLVMValueRef Inst)
{
    return isa<CondBrInst, UncondBrInst>(unwrap<Value>(Inst)) ? 1 : 0;
}

extern "C" LLVMBasicBlockRef LLVMSelfhostSplitBasicBlock(
        LLVMBasicBlockRef BB, LLVMValueRef BeforeInst, const char *Name)
{
    return wrap(unwrap(BB)->splitBasicBlock(unwrap<Instruction>(BeforeInst), Name));
}

extern "C" void LLVMSelfhostRemoveUnreachableBlocks(LLVMValueRef Fn)
{
    auto *function = unwrap<Function>(Fn);
    if (function->isDeclaration()) {
        return;
    }
    removeUnreachableBlocks(*function);
}

extern "C" int LLVMSelfhostInstructionComesBefore(LLVMValueRef Inst, LLVMValueRef Other)
{
    return unwrap<Instruction>(Inst)->comesBefore(unwrap<Instruction>(Other)) ? 1 : 0;
}

extern "C" void LLVMSelfhostInstructionMoveBefore(LLVMValueRef Inst, LLVMValueRef Other)
{
    unwrap<Instruction>(Inst)->moveBefore(unwrap<Instruction>(Other)->getIterator());
}

extern "C" int LLVMSelfhostIsCallInst(LLVMValueRef Inst)
{
    return isa<CallInst>(unwrap<Value>(Inst)) ? 1 : 0;
}

extern "C" int LLVMSelfhostIsInvokeInst(LLVMValueRef Inst)
{
    return isa<InvokeInst>(unwrap<Value>(Inst)) ? 1 : 0;
}

extern "C" int LLVMSelfhostIsConstant(LLVMValueRef Val)
{
    return isa<Constant>(unwrap<Value>(Val)) ? 1 : 0;
}

extern "C" int LLVMSelfhostIsConstantInt(LLVMValueRef Val)
{
    return isa<ConstantInt>(unwrap<Value>(Val)) ? 1 : 0;
}

extern "C" int LLVMSelfhostIsAddrSpaceCastOperator(LLVMValueRef Val)
{
    return Val != nullptr && isa<AddrSpaceCastOperator>(unwrap<Value>(Val)) ? 1 : 0;
}

extern "C" LLVMValueRef LLVMSelfhostAddrSpaceCastOperatorGetOperand(LLVMValueRef Val)
{
    auto *addrSpaceCast = Val == nullptr ? nullptr : dyn_cast<AddrSpaceCastOperator>(unwrap<Value>(Val));
    return addrSpaceCast == nullptr ? nullptr : wrap(addrSpaceCast->getOperand(0));
}

extern "C" int LLVMSelfhostIsNullConstant(LLVMValueRef Val)
{
    auto *constant = dyn_cast<Constant>(unwrap<Value>(Val));
    return constant && constant->isNullValue() ? 1 : 0;
}

extern "C" int LLVMSelfhostCallBaseHasStructRetAttr(LLVMValueRef Call)
{
    return unwrap<CallBase>(Call)->hasStructRetAttr() ? 1 : 0;
}

extern "C" int LLVMSelfhostFunctionHasStructRetAttr(LLVMValueRef Fn)
{
    return unwrap<Function>(Fn)->hasStructRetAttr() ? 1 : 0;
}

extern "C" unsigned LLVMSelfhostCallBaseArgSize(LLVMValueRef Call)
{
    return unwrap<CallBase>(Call)->arg_size();
}

extern "C" LLVMValueRef LLVMSelfhostCallBaseGetArgOperand(LLVMValueRef Call, unsigned Index)
{
    return wrap(unwrap<CallBase>(Call)->getArgOperand(Index));
}

extern "C" LLVMAttributeRef LLVMSelfhostCallBaseGetStructRetAttr(LLVMValueRef Call)
{
    return wrap(unwrap<CallBase>(Call)->getAttributeAtIndex(AttributeList::FirstArgIndex, Attribute::StructRet));
}

extern "C" void LLVMSelfhostCallBaseAddAttributeAtIndex(LLVMValueRef Call, unsigned Index, LLVMAttributeRef Attr)
{
    unwrap<CallBase>(Call)->addAttributeAtIndex(Index, unwrap(Attr));
}

extern "C" LLVMBasicBlockRef LLVMSelfhostInvokeGetNormalDest(LLVMValueRef Inst)
{
    return wrap(cast<InvokeInst>(unwrap<Value>(Inst))->getNormalDest());
}

extern "C" LLVMBasicBlockRef LLVMSelfhostInvokeGetUnwindDest(LLVMValueRef Inst)
{
    return wrap(cast<InvokeInst>(unwrap<Value>(Inst))->getUnwindDest());
}

extern "C" LLVMValueRef LLVMSelfhostBasicBlockGetFirstInsertionPoint(LLVMBasicBlockRef BB)
{
    BasicBlock *block = unwrap(BB);
    auto insertPoint = block->getFirstInsertionPt();
    if (insertPoint == block->end()) {
        return nullptr;
    }
    return wrap(&*insertPoint);
}

// Named Cangjie layouts may be refined after recursive C function fields are known.
// N's CJ setter preserves the packing bit; establish it at the first definition.
extern "C" void LLVMSelfhostSetStructBodyForCJ(LLVMTypeRef type, LLVMTypeRef *elements,
    unsigned count, int packed)
{
    auto *layout = llvm::cast<llvm::StructType>(llvm::unwrap(type));
    llvm::ArrayRef<llvm::Type *> fields(llvm::unwrap(elements), count);
    if (layout->isOpaque()) {
        layout->setBody(fields, packed != 0);
    } else {
        if (layout->isPacked() != (packed != 0))
            llvm::report_fatal_error("inconsistent packing for Cangjie struct layout");
        layout->setBodyForCJ(fields);
    }
}

// The region stub identifies the owner by its caller frame. LLVM's
// LLVMSetTailCall(false) clears a hint but does not forbid tail calls.
extern "C" void LLVMSelfhostMarkNoTail(LLVMValueRef call)
{
    if (auto *inst = llvm::dyn_cast<llvm::CallInst>(llvm::unwrap(call))) {
        inst->setTailCallKind(llvm::CallInst::TCK_NoTail);
    }
}

extern "C" LLVMValueRef LLVMSelfhostGetInsertPointInstruction(LLVMBuilderRef Builder)
{
    auto *builder = unwrap(Builder);
    auto *block = builder->GetInsertBlock();
    if (block == nullptr) {
        return nullptr;
    }
    auto insertPoint = builder->GetInsertPoint();
    if (insertPoint == block->end()) {
        return nullptr;
    }
    return wrap(&*insertPoint);
}

extern "C" LLVMValueRef LLVMSelfhostCreateCall(LLVMBuilderRef Builder, LLVMTypeRef FunctionTy, LLVMValueRef Callee,
    LLVMValueRef *Args, unsigned NumArgs, const char *Name)
{
    return LLVMBuildCall2(Builder, FunctionTy, Callee, Args, NumArgs, Name);
}

	extern "C" LLVMValueRef LLVMSelfhostCreatePointerCast(
	    LLVMBuilderRef Builder, LLVMValueRef Value, LLVMTypeRef DestTy, const char *Name)
	{
	    return wrap(unwrap(Builder)->CreatePointerCast(unwrap(Value), unwrap<Type>(DestTy), Name));
	}

	extern "C" void LLVMSelfhostSetAnyRegCallingConv(LLVMValueRef Inst)
	{
	    if (auto *callBase = dyn_cast<CallBase>(unwrap<Value>(Inst))) {
	        callBase->setCallingConv(CallingConv::AnyReg);
	    }
	}

	extern "C" LLVMTypeRef LLVMSelfhostGetGEPResultElementType(LLVMValueRef Gep)
	{
	    if (auto *gep = dyn_cast<GetElementPtrInst>(unwrap<Value>(Gep))) {
	        return wrap(gep->getResultElementType());
	    }
	    return nullptr;
	}

extern "C" LLVMValueRef LLVMSelfhostStripInBoundsOffsets(LLVMValueRef Value)
{
    return wrap(unwrap(Value)->stripInBoundsOffsets());
}

extern "C" void LLVMSelfhostBuilderSetFastMath(LLVMBuilderRef Builder)
{
    FastMathFlags fmf;
    fmf.setFast(true);
    unwrap(Builder)->setFastMathFlags(fmf);
}

static AtomicOrdering DecodeC11AtomicOrdering(unsigned Order)
{
    switch (Order) {
        case 0: // memory_order_relaxed
            return AtomicOrdering::Monotonic;
        case 1: // memory_order_consume (LLVM models consume as acquire)
        case 2: // memory_order_acquire
            return AtomicOrdering::Acquire;
        case 3: // memory_order_release
            return AtomicOrdering::Release;
        case 4: // memory_order_acq_rel
            return AtomicOrdering::AcquireRelease;
        case 5: // memory_order_seq_cst
        default:
            return AtomicOrdering::SequentiallyConsistent;
    }
}

static AtomicOrdering DecodeLoadAtomicOrdering(unsigned Order)
{
    switch (DecodeC11AtomicOrdering(Order)) {
        case AtomicOrdering::Monotonic:
            return AtomicOrdering::Monotonic;
        case AtomicOrdering::Acquire:
            return AtomicOrdering::Acquire;
        default:
            return AtomicOrdering::SequentiallyConsistent;
    }
}

static AtomicOrdering DecodeStoreAtomicOrdering(unsigned Order)
{
    switch (DecodeC11AtomicOrdering(Order)) {
        case AtomicOrdering::Monotonic:
            return AtomicOrdering::Monotonic;
        case AtomicOrdering::Release:
            return AtomicOrdering::Release;
        default:
            return AtomicOrdering::SequentiallyConsistent;
    }
}

static AtomicOrdering DecodeCmpXchgFailureOrdering(unsigned Order)
{
    switch (DecodeC11AtomicOrdering(Order)) {
        case AtomicOrdering::Monotonic:
        case AtomicOrdering::Release:
            return AtomicOrdering::Monotonic;
        case AtomicOrdering::Acquire:
        case AtomicOrdering::AcquireRelease:
            return AtomicOrdering::Acquire;
        default:
            return AtomicOrdering::SequentiallyConsistent;
    }
}

static Align ResolveMemoryAlign(IRBuilder<> *Builder, Type *ValueTy, unsigned AlignBytes)
{
    if (AlignBytes > 0) {
        return Align(AlignBytes);
    }
    if (auto *BB = Builder->GetInsertBlock()) {
        if (auto *M = BB->getModule()) {
            uint64_t StoreSize = M->getDataLayout().getTypeStoreSize(ValueTy).getFixedValue();
            if (StoreSize > 0) {
                return Align(StoreSize);
            }
        }
    }
    return Align(1);
}

	extern "C" LLVMValueRef LLVMSelfhostCreateAtomicCmpXchg(
	    LLVMBuilderRef Builder, LLVMValueRef Ptr, LLVMValueRef Cmp, LLVMValueRef NewVal,
	    unsigned AlignBytes, unsigned SuccessOrdering, unsigned FailureOrdering, int IsWeak)
	{
	    auto *builder = unwrap(Builder);
	    MaybeAlign align = AlignBytes > 0 ? MaybeAlign(Align(AlignBytes)) : MaybeAlign();
	    auto *inst = builder->CreateAtomicCmpXchg(unwrap(Ptr), unwrap(Cmp), unwrap(NewVal), align,
	        DecodeC11AtomicOrdering(SuccessOrdering), DecodeCmpXchgFailureOrdering(FailureOrdering));
	    if (IsWeak != 0) {
	        inst->setWeak(true);
	    }
	    return wrap(inst);
	}

	extern "C" LLVMValueRef LLVMSelfhostCreateAtomicRMW(
	    LLVMBuilderRef Builder, unsigned Op, LLVMValueRef Ptr, LLVMValueRef Val,
	    unsigned AlignBytes, unsigned Ordering)
	{
	    auto *builder = unwrap(Builder);
	    MaybeAlign align = AlignBytes > 0 ? MaybeAlign(Align(AlignBytes)) : MaybeAlign();
	    return wrap(builder->CreateAtomicRMW(static_cast<AtomicRMWInst::BinOp>(Op), unwrap(Ptr), unwrap(Val),
	        align, DecodeC11AtomicOrdering(Ordering)));
	}

	extern "C" LLVMValueRef LLVMSelfhostCreateAtomicLoad(
	    LLVMBuilderRef Builder, LLVMTypeRef ValueTy, LLVMValueRef Ptr,
	    unsigned AlignBytes, unsigned Ordering, const char *Name)
	{
	    auto *builder = unwrap(Builder);
	    auto *ty = unwrap<Type>(ValueTy);
	    auto *load = builder->CreateLoad(ty, unwrap(Ptr), Name);
	    load->setAlignment(ResolveMemoryAlign(builder, ty, AlignBytes));
	    load->setAtomic(DecodeLoadAtomicOrdering(Ordering));
	    return wrap(load);
	}

	extern "C" LLVMValueRef LLVMSelfhostCreateAtomicStore(
	    LLVMBuilderRef Builder, LLVMValueRef Val, LLVMValueRef Ptr,
	    unsigned AlignBytes, unsigned Ordering)
	{
	    auto *builder = unwrap(Builder);
	    auto *val = unwrap(Val);
	    auto *store = builder->CreateStore(val, unwrap(Ptr));
	    store->setAlignment(ResolveMemoryAlign(builder, val->getType(), AlignBytes));
	    store->setAtomic(DecodeStoreAtomicOrdering(Ordering));
	    return wrap(store);
	}

	extern "C" LLVMValueRef LLVMSelfhostCreateFence(
	    LLVMBuilderRef Builder, unsigned Ordering, int SingleThread)
	{
	    AtomicOrdering ord = DecodeC11AtomicOrdering(Ordering);
	    if (ord == AtomicOrdering::Monotonic) {
	        // Relaxed fence is a no-op; LLVM verifier forbids `fence monotonic`.
	        return nullptr;
	    }
	    auto *builder = unwrap(Builder);
	    SyncScope::ID ssid = SingleThread != 0 ? SyncScope::SingleThread : SyncScope::System;
	    return wrap(builder->CreateFence(ord, ssid));
	}

	extern "C" LLVMValueRef LLVMSelfhostCreateVolatileLoad(
	    LLVMBuilderRef Builder, LLVMTypeRef ValueTy, LLVMValueRef Ptr,
	    unsigned AlignBytes, const char *Name)
	{
	    auto *builder = unwrap(Builder);
	    auto *ty = unwrap<Type>(ValueTy);
	    auto *load = builder->CreateLoad(ty, unwrap(Ptr), Name);
	    load->setAlignment(ResolveMemoryAlign(builder, ty, AlignBytes));
	    load->setVolatile(true);
	    return wrap(load);
	}

	extern "C" LLVMValueRef LLVMSelfhostCreateVolatileStore(
	    LLVMBuilderRef Builder, LLVMValueRef Val, LLVMValueRef Ptr, unsigned AlignBytes)
	{
	    auto *builder = unwrap(Builder);
	    auto *val = unwrap(Val);
	    auto *store = builder->CreateStore(val, unwrap(Ptr));
	    store->setAlignment(ResolveMemoryAlign(builder, val->getType(), AlignBytes));
	    store->setVolatile(true);
	    return wrap(store);
	}

extern "C" void LLVMSelfhostInstructionSetMetadata(
    LLVMValueRef Inst, const char *Kind, unsigned KindLen, LLVMMetadataRef Metadata)
{
    if (Inst == nullptr || Metadata == nullptr) {
        return;
    }
    auto *node = cast<MDNode>(unwrap(Metadata));
    auto *value = unwrap<Value>(Inst);
    if (auto *instruction = dyn_cast<Instruction>(value)) {
        instruction->setMetadata(StringRef(Kind, KindLen), node);
        return;
    }
    if (auto *globalObject = dyn_cast<GlobalObject>(value)) {
        globalObject->setMetadata(StringRef(Kind, KindLen), node);
    }
}

extern "C" void LLVMSelfhostInstructionCopyMetadata(LLVMValueRef Dest, LLVMValueRef Src)
{
    if (Dest == nullptr || Src == nullptr) {
        return;
    }
    auto *destValue = unwrap<Value>(Dest);
    auto *srcValue = unwrap<Value>(Src);
    auto *destInst = dyn_cast<Instruction>(destValue);
    auto *srcInst = dyn_cast<Instruction>(srcValue);
    if (destInst == nullptr || srcInst == nullptr) {
        return;
    }
    destInst->copyMetadata(*srcInst);
}

extern "C" LLVMMetadataRef LLVMSelfhostDIBuilderCreateSubroutineType(
    LLVMDIBuilderRef Builder, LLVMMetadataRef *Types, size_t Count, unsigned Flags)
{
    auto *builder = unwrap(Builder);
    std::vector<Metadata*> eltTys;
    eltTys.reserve(Count);
    for (size_t idx = 0; idx < Count; ++idx) {
        eltTys.push_back(Types[idx] == nullptr ? nullptr : unwrap(Types[idx]));
    }
    auto diFlags = static_cast<DINode::DIFlags>(Flags);
    return wrap(builder->createSubroutineType(builder->getOrCreateTypeArray(eltTys), diFlags));
}

extern "C" LLVMMetadataRef LLVMSelfhostDIBuilderCreateFunction(LLVMDIBuilderRef Builder, LLVMMetadataRef Scope,
    const char *Name, size_t NameLen, const char *LinkageName, size_t LinkageNameLen, LLVMMetadataRef File,
    unsigned LineNo, LLVMMetadataRef Ty, unsigned ScopeLine, unsigned Flags, unsigned SPFlags,
    LLVMMetadataRef TParams, LLVMMetadataRef Decl)
{
    auto *builder = unwrap(Builder);
    auto *scope = unwrap<DIScope>(Scope);
    auto *file = unwrap<DIFile>(File);
    auto *type = unwrap<DISubroutineType>(Ty);
    auto diFlags = static_cast<DINode::DIFlags>(Flags);
    auto spFlags = static_cast<DISubprogram::DISPFlags>(SPFlags);
    auto *templateParams = TParams == nullptr ? nullptr : unwrap<MDTuple>(TParams);
    auto *declaration = Decl == nullptr ? nullptr : unwrap<DISubprogram>(Decl);
    return wrap(builder->createFunction(scope, StringRef(Name, NameLen), StringRef(LinkageName, LinkageNameLen),
        file, LineNo, type, ScopeLine, diFlags, spFlags, templateParams, declaration));
}

extern "C" LLVMMetadataRef LLVMSelfhostDIBuilderCreateMethod(LLVMDIBuilderRef Builder, LLVMMetadataRef Scope,
    const char *Name, size_t NameLen, const char *LinkageName, size_t LinkageNameLen, LLVMMetadataRef File,
    unsigned LineNo, LLVMMetadataRef Ty, unsigned VTableIndex, int ThisAdjustment, LLVMMetadataRef VTableHolder,
    unsigned Flags, unsigned SPFlags)
{
    auto *builder = unwrap(Builder);
    auto *scope = unwrap<DIScope>(Scope);
    auto *file = unwrap<DIFile>(File);
    auto *type = unwrap<DISubroutineType>(Ty);
    auto *vtableHolder = VTableHolder == nullptr ? nullptr : unwrap<DIType>(VTableHolder);
    auto diFlags = static_cast<DINode::DIFlags>(Flags);
    auto spFlags = static_cast<DISubprogram::DISPFlags>(SPFlags);
    return wrap(builder->createMethod(scope, StringRef(Name, NameLen), StringRef(LinkageName, LinkageNameLen), file,
        LineNo, type, VTableIndex, ThisAdjustment, vtableHolder, diFlags, spFlags));
}

extern "C" LLVMMetadataRef LLVMSelfhostDIBuilderReplaceArrays(
    LLVMDIBuilderRef Builder, LLVMMetadataRef Composite, LLVMMetadataRef Elements)
{
    auto *builder = unwrap(Builder);
    auto *composite = unwrap<DICompositeType>(Composite);
    auto *elements = Elements == nullptr ? nullptr : unwrap<MDTuple>(Elements);
    for (auto *member : composite->getElements()) {
        if (!elements || llvm::is_contained(elements->operands(), member))
            continue;
        llvm::errs() << "incomplete debug type member replacement for " << composite->getName()
                     << " (" << composite->getIdentifier() << "), missing: ";
        if (member) member->print(llvm::errs());
        else llvm::errs() << "null";
        llvm::errs() << "\n";
        llvm::report_fatal_error("debug type completion lost an existing member");
    }
    builder->replaceArrays(composite, DINodeArray(elements));
    return wrap(composite);
}

extern "C" LLVMMetadataRef LLVMSelfhostDIBuilderCreateArrayType(LLVMDIBuilderRef Builder,
    uint64_t SizeInBits, uint32_t AlignInBits, LLVMMetadataRef Ty, LLVMMetadataRef Subscripts)
{
    auto *builder = unwrap(Builder);
    auto *subscripts = Subscripts == nullptr ? nullptr : unwrap<MDTuple>(Subscripts);
    return wrap(builder->createArrayType(
        SizeInBits, AlignInBits, unwrap<DIType>(Ty), DINodeArray(subscripts)));
}

// LLVM may represent a declaration as a DbgRecord. The Cangjie binding only
// uses the return value as an optional instruction handle, so preserve that ABI
// while allowing LLVM to choose its native debug-info representation.
extern "C" LLVMValueRef LLVMSelfhostDIBuilderInsertDeclareAtEnd(
    LLVMDIBuilderRef Builder, LLVMValueRef Storage, LLVMMetadataRef VarInfo,
    LLVMMetadataRef Expr, LLVMMetadataRef DebugLoc, LLVMBasicBlockRef Block)
{
    auto result = unwrap(Builder)->insertDeclare(
        unwrap(Storage), unwrap<DILocalVariable>(VarInfo), unwrap<DIExpression>(Expr),
        unwrap<DILocation>(DebugLoc), unwrap(Block));
    if (auto *instruction = result.dyn_cast<Instruction *>())
        return wrap(instruction);
    return nullptr;
}

extern "C" LLVMMetadataRef LLVMSelfhostMDNodeReplaceWithDistinct(LLVMMetadataRef Composite)
{
    auto *composite = unwrap<DICompositeType>(Composite);
    return wrap(MDNode::replaceWithDistinct(TempDICompositeType(composite)));
}

extern "C" LLVMMetadataRef LLVMSelfhostDIBuilderCreateEnumerationType(LLVMDIBuilderRef Builder,
    LLVMMetadataRef Scope, const char *Name, size_t NameLen, LLVMMetadataRef File, unsigned LineNo,
    uint64_t SizeInBits, uint32_t AlignInBits, LLVMMetadataRef *Elements, size_t Count,
    LLVMMetadataRef UnderlyingType, const char *UniqueIdentifier, size_t UniqueIdentifierLen, bool IsScoped)
{
    auto *builder = unwrap(Builder);
    std::vector<Metadata*> elements;
    elements.reserve(Count);
    for (size_t idx = 0; idx < Count; ++idx) {
        elements.push_back(unwrap(Elements[idx]));
    }
    return wrap(builder->createEnumerationType(unwrap<DIScope>(Scope), StringRef(Name, NameLen),
        unwrap<DIFile>(File), LineNo, SizeInBits, AlignInBits, builder->getOrCreateArray(elements),
        unwrap<DIType>(UnderlyingType), 0u, StringRef(UniqueIdentifier, UniqueIdentifierLen), IsScoped));
}

extern "C" size_t LLVMSelfhostDICompositeTypeGetElements(
    LLVMMetadataRef Composite, LLVMMetadataRef *Elements, size_t Capacity)
{
    auto elements = unwrap<DICompositeType>(Composite)->getElements();
    size_t count = elements.size();
    size_t outputCount = std::min(count, Capacity);
    for (size_t idx = 0; idx < outputCount; ++idx) {
        Elements[idx] = wrap(elements[idx]);
    }
    return count;
}

extern "C" unsigned LLVMSelfhostDINodeGetTag(LLVMMetadataRef Node)
{
    return unwrap<DINode>(Node)->getTag();
}

extern "C" LLVMMetadataRef LLVMSelfhostDIDerivedTypeGetBaseType(LLVMMetadataRef Type)
{
    return wrap(unwrap<DIDerivedType>(Type)->getBaseType());
}

extern "C" const char *LLVMSelfhostDISubprogramGetLinkageName(LLVMMetadataRef Subprogram, size_t *Length)
{
    StringRef name = unwrap<DISubprogram>(Subprogram)->getLinkageName();
    *Length = name.size();
    return name.data();
}

extern "C" LLVMMetadataRef LLVMSelfhostDILocationGet(LLVMContextRef Context, unsigned Line, unsigned Column,
    LLVMMetadataRef Scope, LLVMMetadataRef InlinedAt, bool IsImplicitCode)
{
    auto *scope = unwrap<Metadata>(Scope);
    auto *inlinedAt = InlinedAt == nullptr ? nullptr : unwrap<DILocation>(InlinedAt);
    return wrap(DILocation::get(*unwrap(Context), Line, Column, scope, inlinedAt, IsImplicitCode));
}

static Intrinsic::ID LookupCJIntrinsicOr(const char *name, Intrinsic::ID fallback)
{
    unsigned iid = Intrinsic::lookupIntrinsicID(name);
    if (iid != Intrinsic::not_intrinsic) {
        return static_cast<Intrinsic::ID>(iid);
    }
    return fallback;
}

extern "C" LLVMValueRef LLVMSelfhostCreateGCReadStaticAgg(LLVMBuilderRef Builder, LLVMModuleRef Module,
    LLVMTypeRef Type, LLVMValueRef Dest, LLVMValueRef Source, LLVMValueRef Size, LLVMTypeRef SizeType)
{
    return CreateGCStaticAggCall(Builder, Module, Type, Dest, Source, Size, SizeType,
        LookupCJIntrinsicOr("llvm.cj.gcread.static.struct", Intrinsic::cj_gcread_static_struct));
}

extern "C" LLVMValueRef LLVMSelfhostCreateGCWriteStaticAgg(LLVMBuilderRef Builder, LLVMModuleRef Module,
    LLVMTypeRef Type, LLVMValueRef Dest, LLVMValueRef Source, LLVMValueRef Size, LLVMTypeRef SizeType)
{
    return CreateGCStaticAggCall(Builder, Module, Type, Dest, Source, Size, SizeType,
        LookupCJIntrinsicOr("llvm.cj.gcwrite.static.struct", Intrinsic::cj_gcwrite_static_struct));
}

extern "C" LLVMValueRef LLVMSelfhostCreateCopyNoRefStruct(LLVMBuilderRef Builder, LLVMModuleRef Module,
    LLVMTypeRef AggType, LLVMValueRef Dest, LLVMValueRef Source, LLVMValueRef Size, LLVMTypeRef SizeType)
{
    if (Builder == nullptr || Module == nullptr || SizeType == nullptr || Dest == nullptr || Source == nullptr ||
        Size == nullptr) {
        FailConvertArgsType("null LLVM C API handle");
    }
    auto *builder = unwrap(Builder);
    auto *module = unwrap(Module);
    auto *sizeType = unwrap<Type>(SizeType);
    auto *dest = unwrap(Dest);
    auto *source = unwrap(Source);
    auto *size = unwrap(Size);
    if (builder == nullptr || module == nullptr || sizeType == nullptr || dest == nullptr || source == nullptr ||
        size == nullptr) {
        FailConvertArgsType("unwrap produced a null LLVM object");
    }
    if (auto *sizeConst = dyn_cast<ConstantInt>(size); sizeConst && sizeConst->isZero()) {
        FailConvertArgsType("llvm.cj.copy.no.ref.struct size must be a nonzero constant");
    }
    LLVMContext &ctx = module->getContext();
    Type *ptrTy = PointerType::get(ctx, 0);
    auto *callee = Intrinsic::getOrInsertDeclaration(module, Intrinsic::cj_copy_no_ref_struct, {sizeType});
    callee->setDoesNotThrow();
    callee->addFnAttr("gc-leaf-function");
    const DataLayout &layout = module->getDataLayout();
    auto asNative = [&](Value *p) -> Value * {
        if (!p->getType()->isPointerTy()) {
            FailConvertArgsType("copy operand is not a pointer");
        }
        unsigned as = p->getType()->getPointerAddressSpace();
        if (as == 0) {
            return p;
        }
        // Only integral pointers of equal width can share an integer bridge.
        if (layout.isNonIntegralAddressSpace(as) || layout.getPointerSizeInBits(as) != layout.getPointerSizeInBits(0)) {
            return builder->CreateAddrSpaceCast(p, ptrTy);
        }
        return builder->CreateIntToPtr(builder->CreatePtrToInt(p, layout.getIntPtrType(ctx, as)), ptrTy);
    };
    Value *sizeAdj = builder->CreateZExtOrTrunc(size, sizeType);
    std::vector<Value*> args{asNative(dest), asNative(source), sizeAdj};
    auto *inst = builder->CreateCall(callee->getFunctionType(), callee, args);
    (void)AggType;
    return wrap(inst);
}

extern "C" void LLVMSelfhostConvertArgsTypeFailClosedProbe(LLVMBuilderRef Builder, LLVMModuleRef Module)
{
    if (Builder == nullptr || Module == nullptr) {
        FailConvertArgsType("null LLVM C API handle");
    }
    auto *builder = unwrap(Builder);
    auto *module = unwrap(Module);
    if (builder == nullptr || module == nullptr) {
        FailConvertArgsType("unwrap produced a null LLVM object");
    }
    auto *sizeType = Type::getInt64Ty(module->getContext());
    auto *func = Intrinsic::getOrInsertDeclaration(module, Intrinsic::cj_gcwrite_static_struct, {sizeType});
    std::vector<Value*> args;
    ConvertArgsType(*builder, func, args);
}

extern "C" uint64_t LLVMSelfhostGetPrimitiveSizeInBits(LLVMTypeRef Ty)
{
    return unwrap<Type>(Ty)->getPrimitiveSizeInBits().getFixedValue();
}

extern "C" LLVMUseRef LLVMSelfhostGetFirstUse(LLVMValueRef Val)
{
    auto *value = unwrap(Val);
    auto iter = value->use_begin();
    if (iter == value->use_end()) {
        return nullptr;
    }
    return wrap(&*iter);
}

extern "C" LLVMUseRef LLVMSelfhostGetNextUse(LLVMUseRef UseRef)
{
    auto *next = unwrap(UseRef)->getNext();
    if (next) {
        return wrap(next);
    }
    return nullptr;
}

extern "C" LLVMValueRef LLVMSelfhostGetUserInstruction(LLVMUseRef UseRef)
{
    return wrap(dyn_cast<Instruction>(unwrap(UseRef)->getUser()));
}

// ---------------------------------------------------------------------------
// LLVM CallGraph C bindings for GenerateBinarySectionInfo.
// Merged in from the former binsecinfo_llvmshim.cpp (0713): keeping the shim as
// two objects meant a missing binsecinfo_llvmshim.o failed the top-level link
// with an error that pointed nowhere near the real cause.
// ---------------------------------------------------------------------------

extern "C" CallGraphWrapperPass *LLVMSelfhostCreateCallGraphWrapperPass(LLVMModuleRef ModuleRef)
{
    auto *callGraph = new CallGraphWrapperPass();
    callGraph->runOnModule(*unwrap(ModuleRef));
    return callGraph;
}

extern "C" void LLVMSelfhostDisposeCallGraphWrapperPass(CallGraphWrapperPass *CallGraph)
{
    delete CallGraph;
}

extern "C" CallGraphNode *LLVMSelfhostCallGraphGetNode(CallGraphWrapperPass *CallGraph, LLVMValueRef FunctionRef)
{
    return (*CallGraph)[unwrap<Function>(FunctionRef)];
}

extern "C" unsigned LLVMSelfhostCallGraphNodeSize(CallGraphNode *Node)
{
    return Node->size();
}

extern "C" CallGraphNode *LLVMSelfhostCallGraphNodeGetCallee(CallGraphNode *Node, unsigned Index)
{
    return (*Node)[Index];
}

extern "C" LLVMValueRef LLVMSelfhostCallGraphNodeGetFunction(CallGraphNode *Node)
{
    return wrap(Node->getFunction());
}

extern "C" int LLVMSelfhostGlobalObjectHasEmptySection(LLVMValueRef GlobalObjectRef)
{
    return unwrap<GlobalObject>(GlobalObjectRef)->getSection().empty() ? 1 : 0;
}

// ---------------------------------------------------------------------------
// IncrementalGen module-merge support.
// C++ use: src/CodeGen/IncrementalGen/IncrementalGen.cpp:52-91,143-176,214-224,
// 228-273,298-334,349,433-459,462-525; src/CodeGen/CGModule.cpp:183-188.
// ---------------------------------------------------------------------------

// Mirror `newGV->setAttributes(gv.getAttributes())` (IncrementalGen.cpp:62).
extern "C" void LLVMSelfhostGlobalVariableCopyAttributes(LLVMValueRef Dest, LLVMValueRef Src)
{
    unwrap<GlobalVariable>(Dest)->setAttributes(unwrap<GlobalVariable>(Src)->getAttributes());
}

// Mirror `newGV->copyAttributesFrom(&gv)` (IncrementalGen.cpp:64).
extern "C" void LLVMSelfhostGlobalVariableCopyAttributesFrom(LLVMValueRef Dest, LLVMValueRef Src)
{
    unwrap<GlobalVariable>(Dest)->copyAttributesFrom(unwrap<GlobalVariable>(Src));
}

// Mirror `gv.hasAttribute(Kind)` (IncrementalGen.cpp:88-91,306,472-473).
extern "C" int LLVMSelfhostGlobalVariableHasAttribute(LLVMValueRef GV, const char *Kind, unsigned KindLen)
{
    return unwrap<GlobalVariable>(GV)->hasAttribute(StringRef(Kind, KindLen)) ? 1 : 0;
}

// Mirror `gv.setAttributes(gv.getAttributes().removeAttribute(ctx, Kind))` (IncrementalGen.cpp:307).
extern "C" void LLVMSelfhostGlobalVariableRemoveAttribute(LLVMValueRef GV, const char *Kind, unsigned KindLen)
{
    auto *gv = unwrap<GlobalVariable>(GV);
    gv->setAttributes(gv->getAttributes().removeAttribute(gv->getContext(), StringRef(Kind, KindLen)));
}

// Mirror `func.getAddressSpace()` (IncrementalGen.cpp:269).
extern "C" unsigned LLVMSelfhostFunctionGetAddressSpace(LLVMValueRef Fn)
{
    return unwrap<Function>(Fn)->getAddressSpace();
}

// Mirror `llvm::Function::Create(fnType, linkage, addrSpace, name, module)`
// (IncrementalGen.cpp:268-269). Linkage arrives as the LLVM-C enum and is applied
// through LLVMSetLinkage so the C-API linkage mapping stays authoritative.
extern "C" LLVMValueRef LLVMSelfhostFunctionCreateWithAddressSpace(
    LLVMTypeRef FnTy, unsigned CLinkage, unsigned AddrSpace, const char *Name, unsigned NameLen, LLVMModuleRef M)
{
    auto *fn = Function::Create(
        unwrap<FunctionType>(FnTy), GlobalValue::ExternalLinkage, AddrSpace, StringRef(Name, NameLen), unwrap(M));
    auto ref = wrap(fn);
    LLVMSetLinkage(ref, static_cast<LLVMLinkage>(CLinkage));
    return ref;
}

// Mirror `newFunc->copyAttributesFrom(&func)` (IncrementalGen.cpp:270).
extern "C" void LLVMSelfhostFunctionCopyAttributesFrom(LLVMValueRef Dest, LLVMValueRef Src)
{
    unwrap<Function>(Dest)->copyAttributesFrom(unwrap<Function>(Src));
}

// Mirror `sp->replaceUnit(&newCU)` and `replaceUnit(nullptr)` (IncrementalGen.cpp:72,150).
extern "C" void LLVMSelfhostDISubprogramReplaceUnit(LLVMMetadataRef SP, LLVMMetadataRef CU)
{
    unwrap<DISubprogram>(SP)->replaceUnit(CU == nullptr ? nullptr : unwrap<DICompileUnit>(CU));
}

// Mirror `bb.dropAllReferences()` (IncrementalGen.cpp:80).
extern "C" void LLVMSelfhostBasicBlockDropAllReferences(LLVMBasicBlockRef BB)
{
    unwrap(BB)->dropAllReferences();
}

// Mirror `func->clearMetadata()` / `gvToBeUpdated->clearMetadata()` / `def->clearMetadata()`
// (IncrementalGen.cpp:85,317,418).
extern "C" void LLVMSelfhostGlobalObjectClearMetadata(LLVMValueRef GO)
{
    unwrap<GlobalObject>(GO)->clearMetadata();
}

// Mirror `**injectedModule->debug_compile_units_begin()` and the `llvm.dbg.cu` operand-0
// read (IncrementalGen.cpp:301-302,356); null when the module has no compile unit.
extern "C" LLVMMetadataRef LLVMSelfhostModuleGetFirstDICompileUnit(LLVMModuleRef M)
{
    auto *module = unwrap(M);
    auto it = module->debug_compile_units_begin();
    if (it == module->debug_compile_units_end()) {
        return nullptr;
    }
    return wrap(*it);
}

// Mirror `compileUnitToBeUpdated->getGlobalVariables()` (IncrementalGen.cpp:303); null when absent.
extern "C" LLVMMetadataRef LLVMSelfhostDICompileUnitGetGlobalVariables(LLVMMetadataRef CU)
{
    return wrap(unwrap<DICompileUnit>(CU)->getGlobalVariables().get());
}

// Mirror `currentGlobalVars ? currentGlobalVars->clone() : diBuilder.getOrCreateArray({})->clone()`
// (IncrementalGen.cpp:300-304). Returns a temporary MDTuple that must be finalized with
// LLVMSelfhostTempTupleReplaceWithPermanent.
extern "C" LLVMMetadataRef LLVMSelfhostCreateTempGlobalsTuple(LLVMModuleRef M, LLVMMetadataRef CurrentGlobalVars)
{
    if (CurrentGlobalVars != nullptr) {
        return wrap(cast<MDTuple>(unwrap(CurrentGlobalVars))->clone().release());
    }
    DIBuilder diBuilder(*unwrap(M));
    return wrap(diBuilder.getOrCreateArray({})->clone().release());
}

// Mirror `newGlobalVars->push_back(gvToBeUpdatedDbgInfo)` (IncrementalGen.cpp:325;
// push_back is the Cangjie-patched resizable-MDNode API, llvm/IR/Metadata.h:1386).
extern "C" void LLVMSelfhostTempTuplePushBack(LLVMMetadataRef Temp, LLVMMetadataRef MD)
{
    cast<MDTuple>(unwrap(Temp))->push_back(unwrap(MD));
}

// Mirror `MDNode::replaceWithPermanent(newGlobalVars->clone())` plus the TempMDTuple
// end-of-scope release (IncrementalGen.cpp:333).
extern "C" LLVMMetadataRef LLVMSelfhostTempTupleReplaceWithPermanent(LLVMMetadataRef Temp)
{
    auto *temp = cast<MDTuple>(unwrap(Temp));
    auto *permanent = MDNode::replaceWithPermanent(temp->clone());
    MDNode::deleteTemporary(temp);
    return wrap(permanent);
}

// Mirror `compileUnitToBeUpdated->replaceGlobalVariables(permanentNode)` (IncrementalGen.cpp:334).
extern "C" void LLVMSelfhostDICompileUnitReplaceGlobalVariables(LLVMMetadataRef CU, LLVMMetadataRef Permanent)
{
    unwrap<DICompileUnit>(CU)->replaceGlobalVariables(cast<MDTuple>(unwrap(Permanent)));
}

// Mirror the generic `it->getUser()` traversal that must also surface Constant users
// (IncrementalGen.cpp:380-397). LLVMSelfhostGetUserInstruction stays instruction-only
// for its existing callers.
extern "C" LLVMValueRef LLVMSelfhostGetUser(LLVMUseRef UseRef)
{
    return wrap(unwrap(UseRef)->getUser());
}

// Mirror `cur->removeDeadConstantUsers()` (IncrementalGen.cpp:453).
extern "C" void LLVMSelfhostGlobalValueRemoveDeadConstantUsers(LLVMValueRef GV)
{
    unwrap<GlobalValue>(GV)->removeDeadConstantUsers();
}

// Mirror `oldF->setDSOLocal(false)` / `oldV->setDSOLocal(false)` (IncrementalGen.cpp:218,223);
// no LLVM-C DSO-local accessor exists in this LLVM.
extern "C" void LLVMSelfhostGlobalValueSetDSOLocal(LLVMValueRef GV, int Local)
{
    unwrap<GlobalValue>(GV)->setDSOLocal(Local != 0);
}

// Mirror `namedMD->clearOperands()` (IncrementalGen.cpp:485,494,503,521); no-op when absent.
extern "C" void LLVMSelfhostNamedMetadataClearOperands(LLVMModuleRef M, const char *Name, unsigned NameLen)
{
    if (auto *namedMD = unwrap(M)->getNamedMetadata(StringRef(Name, NameLen))) {
        namedMD->clearOperands();
    }
}

// Mirror `namedMD->eraseFromParent()` (CGModule.cpp:183-188); no-op when absent.
extern "C" void LLVMSelfhostNamedMetadataEraseFromParent(LLVMModuleRef M, const char *Name, unsigned NameLen)
{
    if (auto *namedMD = unwrap(M)->getNamedMetadata(StringRef(Name, NameLen))) {
        namedMD->eraseFromParent();
    }
}

namespace {
template <typename T, typename = void>
struct HasSetCJStoreStrength : std::false_type {};

template <typename T>
struct HasSetCJStoreStrength<
    T, std::void_t<decltype(std::declval<T *>()->setCJStoreStrength(0u))>>
    : std::true_type {};

template <typename StoreT>
void SetStoreStrengthIfSupported(StoreT *store, uint32_t strength)
{
    if constexpr (HasSetCJStoreStrength<StoreT>::value) {
        store->setCJStoreStrength(strength);
    } else {
        (void)store;
        (void)strength;
    }
}
} // namespace

// W03: query whether the compiled LLVM headers support StoreInst::setCJStoreStrength.
extern "C" uint8_t CJCLLVMHasStoreCJStrength()
{
    return HasSetCJStoreStrength<StoreInst>::value ? 1u : 0u;
}

// W03: set managed AS1 store strength directly on llvm::StoreInst (llvm/IR/Instructions.h).
extern "C" void CJCSetStoreCJStrength(LLVMValueRef StoreInstRef, uint32_t Strength)
{
    if (StoreInstRef == nullptr) {
        return;
    }
    auto *store = dyn_cast<StoreInst>(unwrap(StoreInstRef));
    if (store == nullptr) {
        return;
    }
    SetStoreStrengthIfSupported(store, Strength);
}

// Inline assembly (asm / globalAsm) LLVM 23 bridge.
extern "C" LLVMValueRef LLVMSelfhostGetInlineAsm(
    LLVMTypeRef FunctionTy,
    const char *AsmString, size_t AsmStringSize,
    const char *Constraints, size_t ConstraintsSize,
    int HasSideEffects,
    int IsAlignStack,
    int Dialect,
    int CanThrow)
{
    auto *FTy = unwrap<FunctionType>(FunctionTy);
    auto AsmDialect = (Dialect != 0) ? InlineAsm::AD_Intel : InlineAsm::AD_ATT;
    return wrap(InlineAsm::get(
        FTy,
        StringRef(AsmString, AsmStringSize),
        StringRef(Constraints, ConstraintsSize),
        HasSideEffects != 0,
        IsAlignStack != 0,
        AsmDialect,
        CanThrow != 0));
}

extern "C" void LLVMSelfhostAppendModuleInlineAsm(
    LLVMModuleRef M,
    const char *Asm, size_t Len)
{
    unwrap(M)->appendModuleInlineAsm(StringRef(Asm, Len));
}
