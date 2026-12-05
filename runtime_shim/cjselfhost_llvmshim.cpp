// Self-host LLVM FFI C-shim.
//
// Bridges LLVM C++ APIs that have NO LLVM-C (C ABI) equivalent, so the
// self-hosted Cangjie CodeGen can faithfully mirror the C++ compiler.
// Linked statically into the `cjc` executable (see packages/cjc/cjpm.toml
// link-option). Undefined LLVM symbols resolve against libLLVM-15.so, which
// cjc already links at runtime.
//
// Build: runtime_shim/build_shim.sh
//
// Entries (grow as more LLVM-C gaps surface during the port):
//   LLVM 15 C API gaps consumed by packages/codegen/src/LLVM.cj:406,529,530
//   (foreign relocations; bodies are LLVM 20 Core.cpp:1055-1057,3824-3831):
//         LLVMGetValueContext, LLVMCanValueUseFastMathFlags, LLVMSetFastMathFlags.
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
#include <mutex>
#include <new>
#include <shared_mutex>
#include <vector>

#include "macro_runtime_binding.inc"

#include "llvm/ADT/StringRef.h"
#include "llvm/Analysis/LoopInfo.h"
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
#include "llvm/Transforms/Utils/ValueMapper.h"
#include "llvm/IR/Value.h"

#include "llvm/ADT/ScopeExit.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/CodeGen/CommandFlags.h"
#include "llvm/CodeGen/MachineModuleInfo.h"
#include "llvm/InitializePasses.h"
#include "llvm/IR/DiagnosticInfo.h"
#include "llvm/IR/DiagnosticPrinter.h"
#include "llvm/IR/LegacyPassManager.h"
#include "llvm/IR/Verifier.h"
#include "llvm/MC/SubtargetFeature.h"
#include "llvm/MC/TargetRegistry.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/Passes/StandardInstrumentations.h"
#include "llvm/Support/FileSystem.h"
#include "llvm/Support/Host.h"
#include "llvm/Support/TargetSelect.h"
#include "llvm/Target/TargetLoweringObjectFile.h"
#include "llvm/Target/TargetMachine.h"

#include "flatbuffers/CjoFormat_generated.h"
#include "llvm/Analysis/CallGraph.h"

using namespace llvm;

constexpr int CJOF_FB_MAX_DEPTH = 128;
constexpr int CJOF_FB_MAX_TABLES = 2000000;

namespace {
// Owns the immutable buffer behind every pointer returned by the CJOF package
// accessors below.  Returned string bytes are borrowed from this buffer and are
// valid until CJOFPackageViewClose is called; callers must copy them before then.
struct CJOFPackageView {
    unsigned char *data = nullptr;
    size_t size = 0;
    const PackageFormat::Package *package = nullptr;
};

const unsigned char *CJOFStringBytes(const flatbuffers::String *value, size_t *length)
{
    if (length == nullptr) {
        return nullptr;
    }
    *length = 0;
    if (value == nullptr) {
        return nullptr;
    }
    *length = value->size();
    return value->Data();
}

bool CJOFStringBytesEqual(const flatbuffers::String *left, const flatbuffers::String *right)
{
    if (left == nullptr || right == nullptr || left->size() != right->size()) {
        return false;
    }
    return left->size() == 0 || std::memcmp(left->Data(), right->Data(), left->size()) == 0;
}

template <typename T>
size_t CJOFVectorSize(const T *value)
{
    return value == nullptr ? 0 : value->size();
}

const PackageFormat::Decl *CJOFDeclAt(const CJOFPackageView *view, size_t index)
{
    if (view == nullptr || view->package == nullptr) {
        return nullptr;
    }
    const auto *decls = view->package->allDecls();
    return decls == nullptr || index >= decls->size() ? nullptr : decls->Get(index);
}

constexpr size_t CJOF_READ_SURFACE_FIELD_COUNT = 217;

struct CJOFReadSurfaceFingerprint {
    uint64_t hits[CJOF_READ_SURFACE_FIELD_COUNT] = {};
    uint64_t fnv[CJOF_READ_SURFACE_FIELD_COUNT] = {};
    uint64_t mix[CJOF_READ_SURFACE_FIELD_COUNT] = {};
};

void CJOFReadSurfaceByte(CJOFReadSurfaceFingerprint &out, size_t field, unsigned char byte)
{
    out.fnv[field] ^= byte;
    out.fnv[field] *= 1099511628211ULL;
    out.mix[field] ^= static_cast<uint64_t>(byte) + 0x9eU;
    out.mix[field] *= 0x9e3779b185ebca87ULL;
}

void CJOFReadSurfaceAdd(CJOFReadSurfaceFingerprint &out, size_t field, uint64_t value)
{
    for (unsigned int shift = 0; shift < 64; shift += 8) {
        CJOFReadSurfaceByte(out, field, static_cast<unsigned char>(value >> shift));
    }
}

void CJOFReadSurfaceBegin(CJOFReadSurfaceFingerprint &out, size_t field)
{
    if (out.hits[field]++ == 0) {
        out.fnv[field] = 14695981039346656037ULL;
        out.mix[field] = 0xd6e8feb86659fd93ULL;
    }
    CJOFReadSurfaceAdd(out, field, 0xc10f000000000000ULL | field);
}

void CJOFReadSurfaceString(
    CJOFReadSurfaceFingerprint &out, size_t field, const flatbuffers::String *value)
{
    const size_t length = value == nullptr ? 0 : value->size();
    CJOFReadSurfaceAdd(out, field, length);
    if (value != nullptr) {
        for (size_t index = 0; index < length; ++index) {
            CJOFReadSurfaceByte(out, field, value->Data()[index]);
        }
    }
}

#include "cjo_read_surface_official.inc"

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

CallInst *CreateCall(IRBuilder<> &builder, FunctionType *functionType, Value *callee, ArrayRef<Value*> args,
    const Twine &name = "")
{
    if (auto *func = dyn_cast<Function>(callee)) {
        return builder.CreateCall(func, args, name);
    }
    return builder.CreateCall(functionType, callee, args, name);
}

CallInst *CreateCall(IRBuilder<> &builder, Function *callee, ArrayRef<Value*> args, const Twine &name = "")
{
    return builder.CreateCall(callee, args, name);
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
    auto *func = Intrinsic::getDeclaration(module, ID, {sizeType});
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
    auto *inst = CreateCall(*builder, func, args);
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

extern "C" double CJSelfhostStrtoldToFloat32(const char *Value)
{
    return static_cast<float>(strtold(Value, nullptr));
}

// Mirror C++ `llvm::ArrayType::get(Type*, uint64_t)` as used by CGVArrayType::GenLLVMType
// (src/CodeGen/Base/CGTypes/CGVArrayType.cpp:22-44). LLVM 15 has no LLVMArrayType2 C API and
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

// LLVM 15 llvm-c/Core.h has no LLVMFastMathFlags. Bits match LLVM 18 Core.h
// (LLVMFastMathAllowReassoc = 1<<0 .. LLVMFastMathApproxFunc = 1<<6) and
// llvm_rebase llvm/include/llvm/IR/FMF.h:40-47. Setters stay public;
// FastMathFlags(unsigned) is private (FMF.h:27).
namespace {
enum {
    LLVMFastMathAllowReassoc = (1 << 0),
    LLVMFastMathNoNaNs = (1 << 1),
    LLVMFastMathNoInfs = (1 << 2),
    LLVMFastMathNoSignedZeros = (1 << 3),
    LLVMFastMathAllowReciprocal = (1 << 4),
    LLVMFastMathAllowContract = (1 << 5),
    LLVMFastMathApproxFunc = (1 << 6),
};

// LLVM 20 llvm/lib/IR/Core.cpp:3583-3593 (same body as LLVM 18 Core.cpp:3322-3332).
FastMathFlags mapFromLLVMFastMathFlags(unsigned FMF)
{
    FastMathFlags NewFMF;
    NewFMF.setAllowReassoc((FMF & LLVMFastMathAllowReassoc) != 0);
    NewFMF.setNoNaNs((FMF & LLVMFastMathNoNaNs) != 0);
    NewFMF.setNoInfs((FMF & LLVMFastMathNoInfs) != 0);
    NewFMF.setNoSignedZeros((FMF & LLVMFastMathNoSignedZeros) != 0);
    NewFMF.setAllowReciprocal((FMF & LLVMFastMathAllowReciprocal) != 0);
    NewFMF.setAllowContract((FMF & LLVMFastMathAllowContract) != 0);
    NewFMF.setApproxFunc((FMF & LLVMFastMathApproxFunc) != 0);
    return NewFMF;
}
} // namespace

// LLVM 20 llvm/lib/IR/Core.cpp:1055-1057. C++ Value::getContext is llvm_rebase Value.h:258.
extern "C" LLVMContextRef LLVMGetValueContext(LLVMValueRef Val)
{
    return wrap(&unwrap(Val)->getContext());
}

// LLVM 20 llvm/lib/IR/Core.cpp:3829-3831. FPMathOperator is llvm_rebase Operator.h:167.
// LLVMBool is int, matching packages/codegen/src/LLVM.cj:529 Int32.
extern "C" int LLVMCanValueUseFastMathFlags(LLVMValueRef V)
{
    Value *Val = unwrap<Value>(V);
    return isa<FPMathOperator>(Val);
}

// LLVM 20 llvm/lib/IR/Core.cpp:3824-3826. Instruction::setFastMathFlags asserts
// isa<FPMathOperator> (llvm_rebase Instruction.cpp:239-241); keep that assert.
// flags is UInt32 at packages/codegen/src/LLVM.cj:530; LLVM 18 typedefs
// LLVMFastMathFlags as unsigned.
extern "C" void LLVMSetFastMathFlags(LLVMValueRef FPMathInst, unsigned FMF)
{
    Value *P = unwrap<Value>(FPMathInst);
    cast<Instruction>(P)->setFastMathFlags(mapFromLLVMFastMathFlags(FMF));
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
    return isa<BranchInst>(unwrap<Value>(Inst)) ? 1 : 0;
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
    unwrap<Instruction>(Inst)->moveBefore(unwrap<Instruction>(Other));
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

// The region stub identifies the owner by its caller frame. LLVM 15's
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
    auto *builder = unwrap(Builder);
    std::vector<Value*> args;
    args.reserve(NumArgs);
    for (unsigned idx = 0; idx < NumArgs; ++idx) {
        args.push_back(unwrap(Args[idx]));
    }
    auto *callee = unwrap<Value>(Callee);
    if (auto *func = dyn_cast<Function>(callee)) {
        return wrap(CreateCall(*builder, func, args, Name));
    }
    return wrap(CreateCall(*builder, unwrap<FunctionType>(FunctionTy), callee, args, Name));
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

	extern "C" LLVMValueRef LLVMSelfhostCreateAtomicCmpXchg(
	    LLVMBuilderRef Builder, LLVMValueRef Ptr, LLVMValueRef Cmp, LLVMValueRef NewVal)
	{
	    auto *builder = unwrap(Builder);
	    return wrap(builder->CreateAtomicCmpXchg(unwrap(Ptr), unwrap(Cmp), unwrap(NewVal), MaybeAlign(),
	        AtomicOrdering::SequentiallyConsistent, AtomicOrdering::SequentiallyConsistent));
	}

	extern "C" LLVMValueRef LLVMSelfhostCreateAtomicRMW(
	    LLVMBuilderRef Builder, unsigned Op, LLVMValueRef Ptr, LLVMValueRef Val)
	{
	    auto *builder = unwrap(Builder);
	    return wrap(builder->CreateAtomicRMW(static_cast<AtomicRMWInst::BinOp>(Op), unwrap(Ptr), unwrap(Val),
	        MaybeAlign(), AtomicOrdering::SequentiallyConsistent));
	}

	extern "C" LLVMValueRef LLVMSelfhostCreateAtomicLoad(
	    LLVMBuilderRef Builder, LLVMTypeRef ValueTy, LLVMValueRef Ptr, unsigned AlignBytes, const char *Name)
	{
	    auto *builder = unwrap(Builder);
	    auto *load = builder->CreateLoad(unwrap<Type>(ValueTy), unwrap(Ptr), Name);
	    load->setAlignment(Align(AlignBytes));
	    load->setAtomic(AtomicOrdering::SequentiallyConsistent);
	    return wrap(load);
	}

	extern "C" LLVMValueRef LLVMSelfhostCreateAtomicStore(
	    LLVMBuilderRef Builder, LLVMValueRef Val, LLVMValueRef Ptr, unsigned AlignBytes)
	{
	    auto *builder = unwrap(Builder);
	    auto *store = builder->CreateStore(unwrap(Val), unwrap(Ptr));
	    store->setAlignment(Align(AlignBytes));
	    store->setAtomic(AtomicOrdering::SequentiallyConsistent);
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
        unwrap<DIType>(UnderlyingType), StringRef(UniqueIdentifier, UniqueIdentifierLen), IsScoped));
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
    unsigned iid = Function::lookupIntrinsicID(name);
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
    Type *i8 = Type::getInt8Ty(ctx);
    Type *ptrTy = PointerType::get(i8, 0);
    FunctionType *fnTy = FunctionType::get(Type::getVoidTy(ctx), {ptrTy, ptrTy, sizeType}, false);
    FunctionCallee callee = module->getOrInsertFunction("llvm.cj.copy.no.ref.struct", fnTy);
    if (auto *fn = dyn_cast<Function>(callee.getCallee())) {
        fn->setDoesNotThrow();
        fn->addFnAttr(Attribute::NoUnwind);
        fn->addFnAttr("gc-leaf-function");
    }
    auto as0i8 = [&](Value *p) -> Value * {
        unsigned as = p->getType()->getPointerAddressSpace();
        Value *i8p = builder->CreateBitCast(p, PointerType::get(i8, as));
        if (as == 0) {
            return i8p;
        }
        return builder->CreateIntToPtr(builder->CreatePtrToInt(i8p, Type::getInt64Ty(ctx)), ptrTy);
    };
    Value *sizeAdj = builder->CreateZExtOrTrunc(size, sizeType);
    std::vector<Value*> args{as0i8(dest), as0i8(source), sizeAdj};
    auto *inst = CreateCall(*builder, fnTy, callee.getCallee(), args);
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
    auto *func = Intrinsic::getDeclaration(module, Intrinsic::cj_gcwrite_static_struct, {sizeType});
    std::vector<Value*> args;
    ConvertArgsType(*builder, func, args);
}

extern "C" uint64_t LLVMSelfhostGetPrimitiveSizeInBits(LLVMTypeRef Ty)
{
    return unwrap<Type>(Ty)->getPrimitiveSizeInBits().getFixedSize();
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

extern "C" int CJOFVerifyPackageBuffer(const unsigned char *Data, size_t Size)
{
    if (Data == nullptr) {
        return 0;
    }
    flatbuffers::Verifier verifier(Data, Size, CJOF_FB_MAX_DEPTH, CJOF_FB_MAX_TABLES);
    return PackageFormat::VerifyPackageBuffer(verifier) ? 1 : 0;
}

extern "C" void *CJOFPackageViewOpen(const unsigned char *Data, size_t Size)
{
    if (CJOFVerifyPackageBuffer(Data, Size) == 0) {
        return nullptr;
    }
    auto *view = new (std::nothrow) CJOFPackageView();
    if (view == nullptr) {
        return nullptr;
    }
    view->data = static_cast<unsigned char *>(std::malloc(Size));
    if (view->data == nullptr) {
        delete view;
        return nullptr;
    }
    std::memcpy(view->data, Data, Size);
    view->size = Size;
    view->package = PackageFormat::GetPackage(view->data);
    return view;
}

extern "C" void CJOFPackageViewClose(void *RawView)
{
    auto *view = static_cast<CJOFPackageView *>(RawView);
    if (view == nullptr) {
        return;
    }
    std::free(view->data);
    delete view;
}

// The returned bytes are not NUL-terminated API strings.  The (pointer,
// length) pair is borrowed from RawView and becomes invalid at Close.
extern "C" const unsigned char *CJOFPackageViewGetFullPkgName(const void *RawView, size_t *Length)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    return CJOFStringBytes(view == nullptr ? nullptr : view->package->fullPkgName(), Length);
}

extern "C" size_t CJOFPackageViewGetDependencyCount(const void *RawView)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    if (view == nullptr) {
        return 0;
    }
    const auto *imports = view->package->imports();
    const auto *fullPkgName = view->package->fullPkgName();
    if (imports == nullptr) {
        return 0;
    }
    size_t count = 0;
    for (const auto *name : *imports) {
        if (!CJOFStringBytesEqual(name, fullPkgName)) {
            ++count;
        }
    }
    return count;
}

// DependencyIndex addresses the filtered imports table (the package's own
// fullPkgName entry is excluded).  The returned (pointer, length) pair has the
// same RawView-owned lifetime as CJOFPackageViewGetFullPkgName.
extern "C" const unsigned char *CJOFPackageViewGetDependencyName(
    const void *RawView, size_t DependencyIndex, size_t *Length)
{
    if (Length == nullptr) {
        return nullptr;
    }
    *Length = 0;
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    if (view == nullptr) {
        return nullptr;
    }
    const auto *imports = view->package->imports();
    const auto *fullPkgName = view->package->fullPkgName();
    if (imports == nullptr) {
        return nullptr;
    }
    size_t currentIndex = 0;
    for (const auto *name : *imports) {
        if (CJOFStringBytesEqual(name, fullPkgName)) {
            continue;
        }
        if (currentIndex == DependencyIndex) {
            return CJOFStringBytes(name, Length);
        }
        ++currentIndex;
    }
    return nullptr;
}

extern "C" const unsigned char *CJOFPackageViewGetPkgDepInfo(const void *RawView, size_t *Length)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    return CJOFStringBytes(view == nullptr ? nullptr : view->package->pkgDepInfo(), Length);
}

extern "C" size_t CJOFPackageViewGetImportCount(const void *RawView)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    return view == nullptr ? 0 : CJOFVectorSize(view->package->imports());
}

extern "C" const unsigned char *CJOFPackageViewGetImportName(
    const void *RawView, size_t Index, size_t *Length)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    const auto *values = view == nullptr ? nullptr : view->package->imports();
    return CJOFStringBytes(values == nullptr || Index >= values->size() ? nullptr : values->Get(Index), Length);
}

extern "C" size_t CJOFPackageViewGetAllFileCount(const void *RawView)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    return view == nullptr ? 0 : CJOFVectorSize(view->package->allFiles());
}

extern "C" const unsigned char *CJOFPackageViewGetAllFileName(
    const void *RawView, size_t Index, size_t *Length)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    const auto *values = view == nullptr ? nullptr : view->package->allFiles();
    return CJOFStringBytes(values == nullptr || Index >= values->size() ? nullptr : values->Get(Index), Length);
}

extern "C" size_t CJOFPackageViewGetAllFileImportCount(const void *RawView)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    return view == nullptr ? 0 : CJOFVectorSize(view->package->allFileImports());
}

extern "C" size_t CJOFPackageViewGetAllTypeCount(const void *RawView)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    return view == nullptr ? 0 : CJOFVectorSize(view->package->allTypes());
}

extern "C" size_t CJOFPackageViewGetAllDeclCount(const void *RawView)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    return view == nullptr ? 0 : CJOFVectorSize(view->package->allDecls());
}

extern "C" size_t CJOFPackageViewGetAllExprCount(const void *RawView)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    return view == nullptr ? 0 : CJOFVectorSize(view->package->allExprs());
}

extern "C" unsigned char CJOFPackageViewGetKind(const void *RawView)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    return view == nullptr ? 0 : static_cast<unsigned char>(view->package->kind());
}

extern "C" unsigned char CJOFPackageViewGetAccess(const void *RawView)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    return view == nullptr ? 0 : static_cast<unsigned char>(view->package->access());
}

extern "C" size_t CJOFPackageViewGetAllFileInfoCount(const void *RawView)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    return view == nullptr ? 0 : CJOFVectorSize(view->package->allFileInfo());
}

extern "C" size_t CJOFPackageViewGetDependentStdPkgCount(const void *RawView)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    return view == nullptr ? 0 : CJOFVectorSize(view->package->allDependentStdPkgs());
}

extern "C" const unsigned char *CJOFPackageViewGetDependentStdPkgName(
    const void *RawView, size_t Index, size_t *Length)
{
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    const auto *values = view == nullptr ? nullptr : view->package->allDependentStdPkgs();
    return CJOFStringBytes(values == nullptr || Index >= values->size() ? nullptr : values->Get(Index), Length);
}

extern "C" unsigned short CJOFPackageViewGetDeclKind(const void *RawView, size_t Index)
{
    const auto *decl = CJOFDeclAt(static_cast<const CJOFPackageView *>(RawView), Index);
    return decl == nullptr ? 0 : static_cast<unsigned short>(decl->kind());
}

extern "C" unsigned char CJOFPackageViewGetDeclIsTopLevel(const void *RawView, size_t Index)
{
    const auto *decl = CJOFDeclAt(static_cast<const CJOFPackageView *>(RawView), Index);
    return decl != nullptr && decl->isTopLevel() ? 1 : 0;
}

#define CJOF_DECL_STRING_GETTER(Name, Accessor) \
    extern "C" const unsigned char *Name(const void *RawView, size_t Index, size_t *Length) \
    { \
        const auto *decl = CJOFDeclAt(static_cast<const CJOFPackageView *>(RawView), Index); \
        return CJOFStringBytes(decl == nullptr ? nullptr : decl->Accessor(), Length); \
    }

CJOF_DECL_STRING_GETTER(CJOFPackageViewGetDeclIdentifier, identifier)
CJOF_DECL_STRING_GETTER(CJOFPackageViewGetDeclFullPkgName, fullPkgName)
CJOF_DECL_STRING_GETTER(CJOFPackageViewGetDeclExportId, exportId)
CJOF_DECL_STRING_GETTER(CJOFPackageViewGetDeclMangledName, mangledName)
CJOF_DECL_STRING_GETTER(CJOFPackageViewGetDeclMangledBeforeSema, mangledBeforeSema)

#undef CJOF_DECL_STRING_GETTER

extern "C" size_t CJOFPackageViewGetDeclGenericArity(const void *RawView, size_t Index)
{
    const auto *decl = CJOFDeclAt(static_cast<const CJOFPackageView *>(RawView), Index);
    const auto *generic = decl == nullptr ? nullptr : decl->generic();
    return generic == nullptr ? 0 : CJOFVectorSize(generic->typeParameters());
}

extern "C" unsigned int CJOFPackageViewGetDeclType(const void *RawView, size_t Index)
{
    const auto *decl = CJOFDeclAt(static_cast<const CJOFPackageView *>(RawView), Index);
    return decl == nullptr ? 0 : decl->type();
}

extern "C" unsigned char CJOFPackageViewGetDeclInfoType(const void *RawView, size_t Index)
{
    const auto *decl = CJOFDeclAt(static_cast<const CJOFPackageView *>(RawView), Index);
    return decl == nullptr ? 0 : static_cast<unsigned char>(decl->info_type());
}

extern "C" int CJOFPackageViewGetReadSurfaceFingerprint(const void *RawView, uint64_t *Hits,
    uint64_t *Fnv, uint64_t *Mix, size_t FieldCount)
{
    if (RawView == nullptr || Hits == nullptr || Fnv == nullptr || Mix == nullptr ||
        FieldCount < CJOF_READ_SURFACE_FIELD_COUNT) {
        return 0;
    }
    const auto *view = static_cast<const CJOFPackageView *>(RawView);
    CJOFReadSurfaceFingerprint result;
    CJOFWalkOfficial_Package(view->package, result);
    std::copy_n(result.hits, CJOF_READ_SURFACE_FIELD_COUNT, Hits);
    std::copy_n(result.fnv, CJOF_READ_SURFACE_FIELD_COUNT, Fnv);
    std::copy_n(result.mix, CJOF_READ_SURFACE_FIELD_COUNT, Mix);
    return 1;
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

struct LLVMSelfhostBackendConfig {
    const char *passes, *triple, *cpu, *features, *framePointer;
    int32_t cgOptLevel, relocMode, codeModel;
    uint8_t functionSections, dataSections, useDefaultDataSections, fastMathContract, verifyOut;
};

namespace llvm {
extern cl::opt<bool> CJPipeline, EnableCJBarrierSplit, EnableCJNewArrayFast, CJDisableEscapeAnalysis, CJDisablePEA;
extern cl::opt<bool> DisableGCSupport, EnableBarrierOnly, EnableSafepointOnly;
}
extern cl::opt<cl::boolOrDefault> EnableGlobalISelOption;

namespace {
// LLVM's command-line registry is process-wide. Workers share a read lock;
// reconfiguration and the ARM32 opt overrides require exclusive access.
std::shared_mutex backendMutex;
std::once_flag backendOnce;
std::vector<std::string> backendArgs;

void initializeBackendPasses()
{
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
    initializeAnalysis(registry);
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
    initializeLoopStrengthReducePass(registry);
    initializeLowerIntrinsicsPass(registry);
    initializeConstantHoistingLegacyPassPass(registry);
    initializeTLSVariableHoistLegacyPassPass(registry);
    initializeScavengerTestPass(registry);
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
        // CommandFlags appends features. Preserve the IR's attributes across
        // both applications, including those already set by the optimizer.
        codegen::setFunctionAttributes(cpu, f.hasFnAttribute("target-features") ? StringRef() : features, f);
    }
}

Error optimizeBackendModule(Module &m, TargetMachine &tm, const TargetLibraryInfoImpl &tli,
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
    PassBuilder pb(&tm, pto, None, &pic);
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

extern "C" int LLVMSelfhostInitBackend(int argc, const char *const *argv, char **outError)
{
    if (outError)
        *outError = nullptr;
    if (!argv || argc < 1 || std::find(argv, argv + argc, nullptr) != argv + argc)
        return backendError(outError, "expected LLVM argv including the program name");

    std::unique_lock<std::shared_mutex> lock(backendMutex);
    std::call_once(backendOnce, initializeBackendPasses);
    std::vector<std::string> args(argv, argv + argc);
    if (args == backendArgs)
        return 0;
    if (!backendArgs.empty())
        cl::ResetAllOptionOccurrences();
    backendArgs.clear();
    // Some registered options store StringRefs into argv. Keep the backing
    // strings alive until the next reset, independently of the FFI caller.
    std::vector<const char *> pointers;
    pointers.reserve(args.size());
    for (const auto &arg : args)
        pointers.push_back(arg.c_str());
    std::string errors;
    raw_string_ostream os(errors);
    if (!cl::ParseCommandLineOptions(argc, pointers.data(), "", &os) ||
        DisableGCSupport + EnableBarrierOnly + EnableSafepointOnly > 1) {
        cl::ResetAllOptionOccurrences();
        return backendError(outError, errors.empty() ? "incompatible Cangjie GC options" : errors);
    }
    if (CJPipeline)
        EnableGlobalISelOption = cl::BOU_FALSE;
    backendArgs = std::move(args);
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

    Module &m = *unwrap(module);
    if (cfg->triple && *cfg->triple)
        m.setTargetTriple(Triple::normalize(cfg->triple));
    Triple tt(m.getTargetTriple().empty() ? sys::getDefaultTargetTriple() : m.getTargetTriple());
    std::shared_lock<std::shared_mutex> reader(backendMutex, std::defer_lock);
    std::unique_lock<std::shared_mutex> writer(backendMutex, std::defer_lock);
    if (tt.isARM())
        writer.lock();
    else
        reader.lock();
    if (backendArgs.empty())
        return backendError(outError, "initialize the LLVM backend before compiling");

    // opt.cpp overrides process globals for the duration of an ARM compile.
    const bool arm = tt.isARM() && CJPipeline;
    const bool barrier = EnableCJBarrierSplit, array = EnableCJNewArrayFast;
    const bool escape = CJDisableEscapeAnalysis, pea = CJDisablePEA;
    auto restoreArm = make_scope_exit([&] {
        if (arm) {
            EnableCJBarrierSplit = barrier;
            EnableCJNewArrayFast = array;
            CJDisableEscapeAnalysis = escape;
            CJDisablePEA = pea;
        }
    });
    if (arm) {
        EnableCJBarrierSplit = false;
        EnableCJNewArrayFast = false;
        CJDisableEscapeAnalysis = true;
        CJDisablePEA = true;
    }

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
    auto options = codegen::InitTargetOptionsFromCodeGenFlags(tt);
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
    m.setDataLayout(tm->createDataLayout());
    TargetLibraryInfoImpl tli(tt);
    applyBackendAttributes(m, cpu, featureString, framePointer);
    if (auto err = optimizeBackendModule(m, *tm, tli, *cfg))
        return backendError(outError, toString(std::move(err)));
    if (!errors.empty())
        return backendError(outError, errors);
    applyBackendAttributes(m, cpu, featureString, framePointer);

    // Publish only a complete object, including when overwriting an earlier build.
    sys::fs::file_status status;
    if (auto ec = sys::fs::status(objPath, status)) {
        if (ec != std::errc::no_such_file_or_directory)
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
