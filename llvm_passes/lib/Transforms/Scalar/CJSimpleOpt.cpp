//===- CJSimpleOpt.cpp - Simple opt of cangjie -------------------*- C++-*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// Some simple optimization points of cangjie
//
//===----------------------------------------------------------------------===//

#include "llvm/CodeGen/CangjieRuntimeLayout.h"
#include "cjcj/Transforms/Scalar/CJSimpleOpt.h"
#include "cjcj/Transforms/Scalar/CJRewriteStatepoint.h"

#include "llvm/ADT/SetVector.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Analysis/CFG.h"
#include "llvm/Analysis/CaptureTracking.h"
#include "llvm/Analysis/InstructionSimplify.h"
#include "llvm/Analysis/PostDominators.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/IR/CJStructTypeGCInfo.h"
#include "llvm/IR/ConstantRange.h"
#include "llvm/IR/DataLayout.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/InlineAsm.h"
#include "llvm/IR/Instruction.h"
#include "llvm/IR/InstrTypes.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/PatternMatch.h"
#include "llvm/Pass.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Transforms/Scalar.h"

using namespace llvm;

static cl::opt<bool> CJCallRetOpt("cj-callret-opt", cl::Hidden, cl::init(true));
static cl::opt<unsigned> CJCallRetMaxUses(
    "cj-callret-max-uses", cl::Hidden, cl::init(4096),
    cl::desc("Maximum destination use edges per CJ sret forwarding candidate"));
static cl::opt<bool> CJTsanSupport("cj-tsan-support-for-mutexopt", cl::Hidden,
                                   cl::init(false));

// Call ret opt
struct CallRetState {
  Function *F;
  PostDominatorTree &PDT;
  CallRetState(Function *F, PostDominatorTree &PDT) : F(F), PDT(PDT) {}

  class CallRetUnit {
  public:
    CallRetUnit(CallBase *CB, AllocaInst *CallRet, CallBase *CJMemset,
                CallBase *Memcpy, Value *DST, CallBase *DstCJMemset)
        : CB(CB), CallRet(CallRet), CJMemset(CJMemset), Memcpy(Memcpy),
          DST(DST), DstCJMemset(DstCJMemset){};
    ~CallRetUnit() = default;

    // The call of sret
    CallBase *CB;
    // Sret of the call
    AllocaInst *CallRet;
    // CJ memset of the sret if it exists
    CallBase *CJMemset;
    // Memcpy from sret to dst
    CallBase *Memcpy;
    // Dst of memcpy
    Value *DST;
    // Dst CJ memset if it exists
    CallBase *DstCJMemset;
  };

  // Scan all users of sret. When sret is only used as an intermediate
  // local variable of an assignment operation, it can be optimized.
  bool scanCallRetUses(CallRetUnit &CRU, Instruction *I,
                       SetVector<Instruction *> &Uses) {
    for (auto *Use : I->users()) {
      auto *Inst = dyn_cast<Instruction>(Use);
      if (Inst == nullptr)
        return false;
      if (Inst == CRU.CB || Uses.contains(Inst))
        continue;
      Uses.insert(Inst);
      if (isa<BitCastInst>(Inst) || isa<AddrSpaceCastInst>(Inst)) {
        if (scanCallRetUses(CRU, Inst, Uses))
          continue;
        return false;
      }
      auto *CB = dyn_cast<CallBase>(Inst);
      if (CB == nullptr) {
        return false;
      }
      if (CB->getIntrinsicID() != Intrinsic::cj_memset &&
          CB->getIntrinsicID() != Intrinsic::memcpy) {
        return false;
      }
      if (CB->getIntrinsicID() == Intrinsic::cj_memset) {
        if (CRU.CJMemset == nullptr) {
          CRU.CJMemset = CB;
          continue;
        }
        return false;
      }
      if (CB->getArgOperand(1)->stripPointerCasts() == CRU.CallRet &&
          CRU.Memcpy == nullptr) {
        CRU.Memcpy = CB;
        CRU.DST = CB->getArgOperand(0)->stripPointerCasts();
        continue;
      }
      return false;
    }
    return true;
  }

  // The insertion-ordered set doubles as a worklist. Count edges (including
  // repeated operands) and never scan a partial set after exhausting the budget.
  static bool getDstUses(Value *Root, SetVector<Value *> &DstUses) {
    unsigned Remaining = CJCallRetMaxUses;
    DstUses.insert(Root);
    for (size_t I = 0; I < DstUses.size(); ++I) {
      for (User *U : DstUses[I]->users()) {
        if (!Remaining)
          return false;
        --Remaining;
        DstUses.insert(U);
      }
    }
    return true;
  }

  // Keep the stricter slot provenance rules for forwarding. In particular,
  // value parameters with !cj.param.layouts are not caller result slots.
  static bool isRegisteredGCSRetSlot(Value *Ptr, Type *SRetTy,
                                     const DataLayout &DL) {
    auto *PtrTy = dyn_cast<PointerType>(Ptr->getType());
    if (!PtrTy || PtrTy->getAddressSpace() != 0 || !SRetTy ||
        (!isa<StructType>(SRetTy) && !isGCPointerType(SRetTy)))
      return false;
    APInt Offset(DL.getIndexSizeInBits(0), 0);
    Value *Base = Ptr->stripAndAccumulateConstantOffsets(DL, Offset, true);
    if (!Offset.isZero())
      return false;
    if (auto *AI = dyn_cast<AllocaInst>(Base))
      return AI->getParent() == &AI->getFunction()->getEntryBlock() &&
             AI->isStaticAlloca() && !AI->isArrayAllocation() &&
             AI->getAllocatedType() == SRetTy;
    auto *Arg = dyn_cast<Argument>(Base);
    if (!Arg || !Arg->hasNoAliasAttr() || Arg->hasByValAttr() ||
        !Arg->hasStructRetAttr())
      return false;
    const Function *ArgF = Arg->getParent();
    if (!ArgF || !ArgF->hasCangjieGC() || ArgF->hasFnAttribute("cfunc") ||
        ArgF->hasFnAttribute("c2cj") || ArgF->hasFnAttribute("cj2c") ||
        ArgF->hasFnAttribute("pkg_c_wrapper") ||
        ArgF->hasFnAttribute("cjstub") ||
        getCJParamLayout(ArgF, Arg->getArgNo()) != nullptr)
      return false;
    return getCJPointeeType(Arg) == SRetTy;
  }

  // Layout compatibility alone only proves root registration. For different
  // nominal types, require a fresh temporary and a direct, whole-slot copy.
  // Moving the write across another access or an unwind could expose it.
  bool canForwardToCompatibleSlot(const CallRetUnit &CRU, Type *SlotTy,
                                  const DataLayout &DL) const {
    CallBase *CB = CRU.CB;
    auto *Copy = dyn_cast<MemCpyInst>(CRU.Memcpy);
    if (!Copy || !isa<AllocaInst, Argument>(CRU.DST) ||
        !isa<CallInst>(CB) || CB->getParent() != &F->getEntryBlock() ||
        CB->getNextNode() != Copy || Copy->isVolatile() ||
        !CRU.CallRet->isStaticAlloca() || CRU.CallRet->isArrayAllocation() ||
        !CRU.CallRet->hasNUses(2) || CB->getArgOperand(0) != CRU.CallRet ||
        Copy->getRawSource() != CRU.CallRet || Copy->getRawDest() != CRU.DST ||
        !CB->doesNotCapture(0) || !CB->onlyWritesMemory(0) ||
        !isRegisteredGCSRetSlot(CRU.DST, SlotTy, DL) ||
        !hasCompatibleSRetLayout(SlotTy, CRU.CallRet->getAllocatedType(), DL))
      return false;

    // No earlier use or escape, including another operand of CB. With the
    // copy in the entry block, checking direct users is sufficient.
    unsigned Remaining = CJCallRetMaxUses;
    for (User *U : CRU.DST->users()) {
      auto *I = dyn_cast<Instruction>(U);
      if (!Remaining || !I ||
          (I->getParent() == CB->getParent() && I->comesBefore(Copy)))
        return false;
      --Remaining;
    }

    Align Required = std::max(CRU.CallRet->getAlign(),
                              DL.getABITypeAlign(CRU.CallRet->getAllocatedType()));
    Required = std::max(Required, CB->getParamAlign(0).valueOrOne());
    if (Function *Callee = CB->getCalledFunction())
      Required = std::max(Required, Callee->getParamAlign(0).valueOrOne());
    if (auto *AI = dyn_cast<AllocaInst>(CRU.DST))
      return AI->comesBefore(CB) && AI->getAlign() >= Required;
    auto *Arg = dyn_cast<Argument>(CRU.DST);
    return Arg && Arg->getParamAlign().valueOrOne() >= Required &&
           (CB->doesNotThrow() || Arg->hasAttribute(Attribute::DeadOnUnwind));
  }

  bool optCJCallRet(DominatorTree &DT) {
    if (!CJCallRetOpt) {
      return false;
    }
    bool Changed = false;
    const DataLayout &DL = F->getDataLayout();
    SetVector<Instruction *> ToErase;
    SetVector<Instruction *> FuncInsts;
    for (auto I = inst_begin(F); I != inst_end(F);) {
      FuncInsts.insert(&*I++);
    }
    for (auto *FuncInst : FuncInsts) {
      auto *CB = dyn_cast<CallBase>(FuncInst);
      if (!CB || CB->arg_empty() || !CB->getParamStructRetType(0))
        continue;
      auto *CallRet =
          dyn_cast<AllocaInst>(CB->getArgOperand(0)->stripPointerCasts());
      if (!CallRet ||
          CallRet->getAllocatedType() != CB->getParamStructRetType(0))
        continue;
      CallRetUnit CRU(CB, CallRet, nullptr, nullptr, nullptr, nullptr);
      SetVector<Instruction *> Uses;
      if (!scanCallRetUses(CRU, CallRet, Uses) || CRU.Memcpy == nullptr ||
          !isPotentiallyReachable(CRU.CB, CRU.Memcpy)) {
        continue;
      }
      if (!isa<AllocaInst>(CRU.DST) && !isa<Argument>(CRU.DST) &&
          !isa<GetElementPtrInst>(CRU.DST)) {
        continue;
      }
      // A memcpy may copy just a prefix. Forwarding sret writes the whole
      // object, and opaque pointer equality says nothing about its layout.
      Type *RetTy = CallRet->getAllocatedType();
      auto *Bytes = dyn_cast<ConstantInt>(CRU.Memcpy->getArgOperand(2));
      TypeSize RetSize = DL.getTypeAllocSize(RetTy);
      if (!Bytes || RetSize.isScalable() ||
          Bytes->getValue() != RetSize.getFixedValue() ||
          CRU.DST->getType() != CallRet->getType())
        continue;
      Type *SlotTy = getCJPointeeType(CRU.DST);
      if (SlotTy != RetTy) {
        if (canForwardToCompatibleSlot(CRU, SlotTy, DL)) {
          CB->setArgOperand(0, CRU.DST);
          ToErase.insert(CRU.Memcpy);
          ToErase.insert(CallRet);
          Changed = true;
        }
        continue;
      }
      // The forwarded pointer becomes the callee's sret argument. When the
      // result holds managed references it must be a slot that
      // CJRewriteStatepoint registers as a root, or they are left unrooted
      // across the call (sret-arg-unregistered).
      if (containsGCPtrType(RetTy) &&
          !isRegisteredGCSRetSlot(CRU.DST, RetTy, DL))
        continue;
      SetVector<Value *> DstUses;
      auto *GEP = dyn_cast<GetElementPtrInst>(CRU.DST);
      Value *Root =
          GEP ? GEP->getPointerOperand()->stripPointerCasts() : CRU.DST;
      // The callee can write its return slot before throwing. A previously
      // published destination, or a read on the unwind path, observes that write.
      if (!isa<AllocaInst>(Root) || !getDstUses(Root, DstUses) ||
          PointerMayBeCapturedBefore(Root, true, CB, &DT, true) ||
          !scanDstUses(CRU, DstUses) || !deadOnUnwind(CB, DstUses))
        continue;
      Changed |= replaceCJCallRet(CRU, GEP, ToErase);
    }
    for (auto *I : ToErase)
      I->eraseFromParent();
    return Changed;
  }

  static bool deadOnUnwind(CallBase *CB, const SetVector<Value *> &Uses) {
    if (CB->doesNotThrow())
      return true;
    auto *Invoke = dyn_cast<InvokeInst>(CB);
    if (!Invoke)
      return true; // Unwinding leaves the frame and its uncaptured alloca.
    for (Value *V : Uses)
      if (auto *I = dyn_cast<Instruction>(V);
          I && I->mayReadFromMemory() &&
          isPotentiallyReachable(Invoke->getUnwindDest(), I->getParent()))
        return false;
    return true;
  }

  // Scan all DST users and check whether any other operations
  // are performed on DST between call and memcpy.
  bool scanDstUses(CallRetUnit &CRU, SetVector<Value *> &DstUses) {
    for (auto *Use : DstUses.getArrayRef().drop_front()) {
      auto *I = dyn_cast<Instruction>(Use);
      if (I == nullptr || I == CRU.Memcpy || I == CRU.DST)
        continue;
      if (isPotentiallyReachable(CRU.CB, I) &&
          isPotentiallyReachable(I, CRU.Memcpy)) {
        if (isa<BitCastInst>(I) || isa<AddrSpaceCastInst>(I))
          continue;
        auto *CB = dyn_cast<CallBase>(I);
        if (CB == nullptr)
          return false;
        if (CB->getIntrinsicID() == Intrinsic::cj_memset &&
            CRU.DstCJMemset == nullptr) {
          CRU.DstCJMemset = CB;
          continue;
        }
        return false;
      }
    }
    return true;
  }

  bool replaceCJCallRet(CallRetUnit &CRU, GetElementPtrInst *GEP,
                        SetVector<Instruction *> &ToErase) {
    if (GEP != nullptr) {
      if (CRU.CJMemset == nullptr) {
        auto *CallRetWithoutCast =
            dyn_cast<Instruction>(CRU.CB->getArgOperand(0));
        if (CallRetWithoutCast == CRU.CallRet) {
          GEP->moveBefore(CRU.CB->getIterator());
        } else {
          GEP->moveBefore(CallRetWithoutCast->getIterator());
        }
      } else
        return false;
    }
    if (CRU.CJMemset != nullptr && !PDT.dominates(CRU.CB, CRU.CJMemset))
      return false;
    if (isa<Argument>(CRU.DST) && CRU.CJMemset != nullptr)
      ToErase.insert(CRU.CJMemset);
    if (CRU.DstCJMemset != nullptr)
      ToErase.insert(CRU.DstCJMemset);
    CRU.CallRet->replaceAllUsesWith(CRU.DST);
    return true;
  }
};

// Create CJ_MCC_MutexLock fastpath.
struct MutexLockLower {
  Function *F;
  explicit MutexLockLower(Function *F) : F(F) {}

  static constexpr char StubFuncName[] = "CJMutexLockStub";
  static constexpr char RTSlowPathName[] = "CJ_MCC_MutexLockSlowPath";
  static constexpr char GetCJThreadIDName[] = "GetCJThreadIdForMutexOpt";

  void eraseCallerTLSRefresh(CallInst *Lock) {
    auto *Load = dyn_cast<LoadInst>(Lock->getNextNode());
    if (!Load || !Load->hasOneUse() ||
        Load->getPointerOperand()->getName() != "CJ_GGetTlsFunc")
      return;
    auto *Getter = dyn_cast<CallInst>(Load->getNextNode());
    if (!Getter || Getter->getCalledOperand() != Load || !Getter->arg_empty() ||
        !Getter->hasOneUse())
      return;
    auto *Move = dyn_cast<CallInst>(Getter->getNextNode());
    if (!Move || !Move->isInlineAsm() || Move->getArgOperand(0) != Getter)
      return;
    auto *Asm = cast<InlineAsm>(Move->getCalledOperand());
    if (Asm->getConstraintString() != "r,~{memory}" ||
        (Asm->getAsmString() != "movq $0, %r15" &&
         Asm->getAsmString() != "mov x28, $0"))
      return;
    Move->eraseFromParent();
    Getter->eraseFromParent();
    Load->eraseFromParent();
  }

  Function *createMutexLockStub(FunctionType *FT, Module *M,
                                InlineAsm *NativeAddress = nullptr) {
    StringRef Name = NativeAddress ? "CJNativeMutexLockStub" : StubFuncName;
    Function *F = cast<Function>(M->getOrInsertFunction(Name, FT).getCallee());
    if (!F->empty())
      return F;
    F->setLinkage(GlobalValue::InternalLinkage);
    F->addFnAttr(Attribute::AlwaysInline);
    if (NativeAddress)
      F->setGC("cangjie");

    // Create function body.
    BasicBlock *BB0 = BasicBlock::Create(F->getContext(), "entry", F);
    BasicBlock *BB1 = BasicBlock::Create(F->getContext(), "if.then", F);
    BasicBlock *BB2 = BasicBlock::Create(F->getContext(), "if.else", F);
    IRBuilder<> IRB(BB0);
    // Prepare mutex params.
    Value *MutexPtr = F->getArg(0);
    // The runtime publishes byte offsets from the object header.
    Value *Bytes = IRB.CreateBitCast(
        MutexPtr, PointerType::get(F->getContext(), 1));
    Value *MutexCjthreadIdPtr =
        IRB.CreateBitCast(IRB.CreateGEP(IRB.getInt8Ty(), Bytes,
                                      IRB.getInt32(CangjieRuntimeLayout::MutexOwnerOffset)),
                          PointerType::get(F->getContext(), 1));
    Value *MutexOwnCountPtr =
        IRB.CreateBitCast(IRB.CreateGEP(IRB.getInt8Ty(), Bytes,
                                      IRB.getInt32(CangjieRuntimeLayout::MutexCountOffset)),
                          PointerType::get(F->getContext(), 1));
    Value *MutexStatePtr =
        IRB.CreateBitCast(IRB.CreateGEP(IRB.getInt8Ty(), Bytes,
                                      IRB.getInt32(CangjieRuntimeLayout::MutexStateOffset)),
                          PointerType::get(F->getContext(), 1));
    Value *Expected = ConstantInt::get(IRB.getInt64Ty(), 0);
    // LOCKED flag from the runtime layout contract.
    Value *Desired = ConstantInt::get(IRB.getInt64Ty(),
                                      CangjieRuntimeLayout::MutexLocked);
    // try to get cj mutex
    AtomicCmpXchgInst *CmpRes =
        IRB.CreateAtomicCmpXchg(MutexStatePtr, Expected, Desired, MaybeAlign(),
                                AtomicOrdering::SequentiallyConsistent,
                                AtomicOrdering::SequentiallyConsistent);
    Value *Success = IRB.CreateExtractValue(CmpRes, 1, "success");
    IRB.CreateCondBr(Success, BB1, BB2);

    // Build BB1
    IRB.SetInsertPoint(BB1);
    auto *MutexOwnCount = IRB.CreateLoad(IRB.getInt64Ty(), MutexOwnCountPtr);
    Value *OwnCountInc =
        IRB.CreateAdd(MutexOwnCount, ConstantInt::get(IRB.getInt64Ty(), 1));
    IRB.CreateStore(OwnCountInc, MutexOwnCountPtr);
    FunctionType *FuncType = FunctionType::get(IRB.getInt64Ty(), false);
    auto *GetCJThreadIdFunc = dyn_cast<Function>(
        F->getParent()
            ->getOrInsertFunction(GetCJThreadIDName, FuncType)
            .getCallee());
    GetCJThreadIdFunc->addFnAttr(
        Attribute::get(F->getContext(), "gc-leaf-function"));
    GetCJThreadIdFunc->addFnAttr(Attribute::get(F->getContext(), "cj-runtime"));
    GetCJThreadIdFunc->setCallingConv(CallingConv::CangjieGC);
    GetCJThreadIdFunc->setUnnamedAddr(GlobalValue::UnnamedAddr::Local);
    auto *CallInst = IRB.CreateCall(GetCJThreadIdFunc);
    CallInst->setCallingConv(CallingConv::CangjieGC);
    auto *StoreInst = IRB.CreateStore(CallInst, MutexCjthreadIdPtr);
    StoreInst->setAtomic(AtomicOrdering::Release);
    IRB.CreateRetVoid();

    // Build BB2
    IRB.SetInsertPoint(BB2);
    // Both managed and native forms use the callee-saved wrapper: it preserves
    // the frame, keeps the managed mutex as a GC root, and reloads scheduler TLS.
    FunctionType *SlowPathFuncType =
        FunctionType::get(IRB.getVoidTy(), {MutexPtr->getType()}, false);
    auto *SlowPathFunc = dyn_cast<Function>(
        F->getParent()
            ->getOrInsertFunction(RTSlowPathName, SlowPathFuncType)
            .getCallee());
    IRB.CreateCall(SlowPathFunc, {MutexPtr});
    IRB.CreateRetVoid();

    return F;
  }

  bool optCJMutexLock() {
    if (!F->hasCangjieGC() || CJTsanSupport)
      return false;

    SetVector<CallBase *> CallBases;
    SmallVector<CallInst *> NativeLocks;
    for (auto I = inst_begin(F); I != inst_end(F);) {
      CallBase *CB = dyn_cast<CallBase>(&*I++);
      if (!CB || !CB->getCalledFunction())
        continue;
      StringRef Name = CB->getCalledFunction()->getName();
      if (Name == "CJ_MCC_MutexLock")
        CallBases.insert(CB);
      // Match only the compiler's tied address operand, never arbitrary
      // UInt64 calls made by the freestanding runtime itself.
      if (Name != "_CN7rt_sync17syncLiveMutexLockHm" || !isa<CallInst>(CB) ||
          !CB->use_empty() || CB->arg_size() != 1 ||
          !CB->getArgOperand(0)->getType()->isIntegerTy(64))
        continue;
      auto *Addr = dyn_cast<CallInst>(CB->getArgOperand(0));
      if (!Addr || !Addr->isInlineAsm() || !Addr->hasOneUse() ||
          Addr->getNextNode() != CB || Addr->arg_size() != 1 ||
          Addr->getArgOperand(0)->getType() != PointerType::get(F->getContext(), 1))
        continue;
      auto *Asm = cast<InlineAsm>(Addr->getCalledOperand());
      if (Asm->hasSideEffects() && Asm->getAsmString().empty() &&
          Asm->getConstraintString() == "=r,0")
        NativeLocks.push_back(cast<CallInst>(CB));
    }
    for (auto *Lock : NativeLocks) {
      auto *Addr = cast<CallInst>(Lock->getArgOperand(0));
      auto *Mutex = Addr->getArgOperand(0);
      eraseCallerTLSRefresh(Lock);
      auto *FT = FunctionType::get(Type::getVoidTy(F->getContext()),
                                   {Mutex->getType()}, false);
      auto *Stub = createMutexLockStub(FT, F->getParent(),
                                       cast<InlineAsm>(Addr->getCalledOperand()));
      IRBuilder<>(Lock).CreateCall(Stub, {Mutex});
      Lock->eraseFromParent();
      Addr->eraseFromParent();
    }
    if (CallBases.empty())
      return !NativeLocks.empty();

    FunctionType *FT = FunctionType::get(
        Type::getVoidTy(F->getContext()),
        {CallBases.front()->getArgOperand(0)->getType()}, false);
    Function *Stub = createMutexLockStub(FT, F->getParent());
    for (auto *CB : CallBases) {
      CallInst::Create(Stub, {CB->getArgOperand(0)}, "", CB->getIterator());
      CB->eraseFromParent();
    }
    return true;
  }
};

constexpr char MutexLockLower::StubFuncName[];
constexpr char MutexLockLower::RTSlowPathName[];
constexpr char MutexLockLower::GetCJThreadIDName[];

// Eliminate an unsigned bounds check implied by a dominating check.
struct ICmpOptimization {
  Function &F;
  DominatorTree &DT;

  ICmpOptimization(Function &F, DominatorTree &DT) : F(F), DT(DT) {}

  CondBrInst *brAndICmpConditional(BasicBlock *BB) {
    CondBrInst *BI = dyn_cast<CondBrInst>(BB->getTerminator());
    if (!BI || !isa<ICmpInst>(BI->getCondition()))
      return nullptr;
    return BI;
  }

  // A range endpoint bounds every value of a load, even without !noundef.
  Value *getDefinedBound(Value *V, bool Upper, CondBrInst *BI) {
    if (auto *I = dyn_cast<Instruction>(V))
      if (auto *MD = I->getMetadata(LLVMContext::MD_range)) {
        ConstantRange R = getConstantRangeFromMetadata(*MD);
        return ConstantInt::get(V->getType(),
                                Upper ? R.getUnsignedMax() : R.getUnsignedMin());
      }
    return isGuaranteedNotToBeUndefOrPoison(V, nullptr, BI, &DT) ? V : nullptr;
  }

  bool provesBound(ICmpInst::Predicate Pred, Value *Limit, Value *Bound,
                   CondBrInst *BI, const DataLayout &DL, bool LimitNonNeg) {
    using namespace PatternMatch;
    // The check can reuse the guard's value of Limit, including when it is
    // an argument without noundef. Unsigned addition can only increase it on
    // executions where the check branches on a non-poison condition.
    if (Limit == Bound)
      return Pred == ICmpInst::ICMP_ULE;
    const APInt *Offset;
    if (match(Bound, m_NUWAdd(m_Specific(Limit), m_APInt(Offset))) ||
        match(Bound, m_NUWAdd(m_APInt(Offset), m_Specific(Limit))))
      return Pred == ICmpInst::ICMP_ULE || !Offset->isZero();
    // Bound = Limit +nsw C with Limit, C >= 0 cannot wrap past Limit.
    if (LimitNonNeg &&
        (match(Bound, m_NSWAdd(m_Specific(Limit), m_APInt(Offset))) ||
         match(Bound, m_NSWAdd(m_APInt(Offset), m_Specific(Limit)))) &&
        Offset->isNonNegative())
      return Pred == ICmpInst::ICMP_ULE || !Offset->isZero();
    // Limit = Bound - C (e.g. `0..arr.size-1`), as with Limit == Bound the
    // check reuses the SSA value of Bound, but never an undef constant.
    if (!isa<UndefValue>(Bound)) {
      if (match(Limit, m_NUWSub(m_Specific(Bound), m_APInt(Offset))))
        return Pred == ICmpInst::ICMP_ULE || !Offset->isZero();
      // Signed: Limit <=s Bound, and Limit >= 0 makes it unsigned too.
      if (LimitNonNeg &&
          ((match(Limit, m_NSWSub(m_Specific(Bound), m_APInt(Offset))) &&
            Offset->isNonNegative()) ||
           (match(Limit, m_NSWAdd(m_Specific(Bound), m_APInt(Offset))) &&
            Offset->isNonPositive())))
        return Pred == ICmpInst::ICMP_ULE || !Offset->isZero();
    }

    // simplifyICmpInst may choose a value for undef when comparing constants,
    // including in a select or phi arm. Only simplify well-defined operands.
    Limit = getDefinedBound(Limit, /*Upper=*/true, BI);
    Bound = getDefinedBound(Bound, /*Upper=*/false, BI);
    if (!Limit || !Bound)
      return false;
    auto *C = dyn_cast_or_null<ConstantInt>(simplifyICmpInst(
        Pred, Limit, Bound, SimplifyQuery(DL, BI).getWithoutUndef()));
    return C && C->isOne();
  }

  bool tryEliminateICmp(CondBrInst *BI, BasicBlock *BB, unsigned Times = 3) {
    auto *Check = cast<ICmpInst>(BI->getCondition());
    Value *Index = Check->getOperand(0);
    if (Check->getPredicate() != ICmpInst::ICMP_ULT ||
        !Index->getType()->isIntegerTy())
      return false;
    auto *Node = DT.getNode(BB);
    if (!Node)
      return false;
    const DataLayout &DL = F.getParent()->getDataLayout();
    for (Node = Node->getIDom(); Node && Times--; Node = Node->getIDom()) {
      auto *Guard = brAndICmpConditional(Node->getBlock());
      if (!Guard)
        continue;
      auto *Cmp = cast<ICmpInst>(Guard->getCondition());
      auto Pred = Cmp->getPredicate();
      Value *Limit = Cmp->getOperand(1);
      if (Cmp->getOperand(0) != Index) {
        if (Limit != Index)
          continue;
        Pred = ICmpInst::getSwappedPredicate(Pred);
        Limit = Cmp->getOperand(0);
      }
      BasicBlockEdge TrueEdge(Guard->getParent(), Guard->getSuccessor(0));
      if (!DT.dominates(TrueEdge, BB)) {
        BasicBlockEdge FalseEdge(Guard->getParent(), Guard->getSuccessor(1));
        if (!DT.dominates(FalseEdge, BB))
          continue;
        Pred = ICmpInst::getInversePredicate(Pred);
      }

      // On the guarded edge, a signed upper bound is also nonnegative
      // if the index is. Array length loads can establish this via !range.
      bool LimitNonNeg = false;
      if (ICmpInst::isSigned(Pred)) {
        // A dominating `Index >= 0` guard (or assume) also proves
        // non-negativity, but only for a well-defined Index: each use of
        // undef may pick a different value, so two guards on it do not
        // combine (`i >=s 0` and `i <s 0` can both hold).
        if (!isKnownNonNegative(Index, DL)) {
          if (!isGuaranteedNotToBeUndefOrPoison(Index, nullptr, BI, &DT))
            continue;
          if (!isKnownNonNegative(Index, SimplifyQuery(DL, &DT, nullptr, BI))) {
            std::optional<bool> Implied = isImpliedByDomCondition(
                ICmpInst::ICMP_SGE, Index,
                ConstantInt::get(Index->getType(), 0), BI, DL);
            if (!Implied || !*Implied)
              continue;
          }
        }
        Pred = ICmpInst::getUnsignedPredicate(Pred);
        // 0 <= Index <s (or <=s) Limit, so Limit is non-negative.
        LimitNonNeg = Pred == ICmpInst::ICMP_ULT || Pred == ICmpInst::ICMP_ULE;
      } else {
        LimitNonNeg = isKnownNonNegative(Limit, SimplifyQuery(DL, &DT, nullptr, BI));
      }
      if (Pred != ICmpInst::ICMP_ULT && Pred != ICmpInst::ICMP_ULE)
        continue;
      // A non-strict guard needs a strictly larger final bound.
      auto BoundPred = Pred == ICmpInst::ICMP_ULT ? ICmpInst::ICMP_ULE
                                                  : ICmpInst::ICMP_ULT;
      if (provesBound(BoundPred, Limit, Check->getOperand(1), BI, DL,
                      LimitNonNeg))
        return true;
    }
    return false;
  }

  bool eliminateICmp() {
    bool Changed = false;
    for (auto &BB : F) {
      if (auto *BI = brAndICmpConditional(&BB);
          BI && tryEliminateICmp(BI, &BB)) {
        BI->setCondition(ConstantInt::getTrue(BI->getContext()));
        Changed = true;
      }
    }
    return Changed;
  }
};

struct ArraySizeConstantFold {
  Function &F;

  explicit ArraySizeConstantFold(Function &F) : F(F) {}

  bool optArraySizeConst() {
    const DataLayout &DL = F.getParent()->getDataLayout();
    bool Changed = false;
    for (auto &I : instructions(F)) {
      auto *LI = dyn_cast<LoadInst>(&I);
      if (!LI || !LI->isSimple() || !LI->getType()->isIntegerTy(64) ||
          LI->use_empty())
        continue;

      // The runtime length is at a byte offset from the allocation. A GEP
      // into an array element can have the same final index as a header GEP.
      Value *Ptr = LI->getPointerOperand();
      APInt Offset(DL.getIndexTypeSizeInBits(Ptr->getType()), 0);
      auto *CB = dyn_cast<CallBase>(Ptr->stripAndAccumulateConstantOffsets(
          DL, Offset, /*AllowNonInbounds=*/true));
      if (!CB || Offset != CangjieRuntimeLayout::ArrayLengthOffset ||
          !CB->getCalledFunction() || CB->arg_size() < 2)
        continue;
      StringRef Name = CB->getCalledFunction()->getName();
      if (Name != "CJ_MCC_NewArray" && Name != "CJ_MCC_NewArray8" &&
          Name != "CJ_MCC_NewArray16" && Name != "CJ_MCC_NewArray32" &&
          Name != "CJ_MCC_NewArray64" && Name != "CJ_MCC_NewObjArray")
        continue;
      auto *Size = dyn_cast<ConstantInt>(CB->getArgOperand(1));
      if (Size && Size->getType() == LI->getType()) {
        LI->replaceAllUsesWith(Size);
        Changed = true;
      }
    }

    return Changed;
  }
};

struct AnalysisResults {
  DominatorTree *DT = nullptr;
  PostDominatorTree *PDT = nullptr;
};

static bool runImpl(Function &F, function_ref<AnalysisResults()> GetAnalysis) {
  bool Changed = false;

  AnalysisResults AR = GetAnalysis();
  if (AR.DT && AR.PDT)
    Changed |= CallRetState(&F, *AR.PDT).optCJCallRet(*AR.DT);
  if (AR.DT)
    Changed |= ICmpOptimization(F, *AR.DT).eliminateICmp();
  Changed |= ArraySizeConstantFold(F).optArraySizeConst();
  if (!Triple(F.getParent()->getTargetTriple()).isARM())
    Changed |= MutexLockLower(&F).optCJMutexLock();

  return Changed;
}

PreservedAnalyses CJSimpleOpt::run(Function &F,
                                   FunctionAnalysisManager &FAM) const {
  auto GetAnalysis = [&]() -> AnalysisResults {
    if (!F.isDeclaration())
      return {&FAM.getResult<DominatorTreeAnalysis>(F),
              &FAM.getResult<PostDominatorTreeAnalysis>(F)};
    return AnalysisResults();
  };
  if (runImpl(F, GetAnalysis)) {
    return PreservedAnalyses::none();
  }
  return PreservedAnalyses::all();
}

static GlobalVariable *getUnderlyingGlobalVariable(Value *V) {
  auto *GV = dyn_cast<GlobalVariable>(V->stripPointerCasts());
  return GV && GV->hasName() ? GV : nullptr;
}

//  landing_pad_bb:
//    ...
//    %x = call i1 @llvm.cj.is.subtype(...)
//    br i1 %x, label %succ0, %succ1
static bool simplifyLandingPad(Function &F) {
  bool Changed = false;
  for (auto &I : instructions(F)) {
    auto *LPI = dyn_cast<LandingPadInst>(&I);
    if (!LPI)
      continue;
    // Catch type should be unique.
    if (LPI->getNumOperands() != 1 ||
        isa<ConstantPointerNull>(LPI->getOperand(0)))
      continue;
    auto *BI = dyn_cast<CondBrInst>(LPI->getParent()->getTerminator());
    if (!BI)
      continue;
    auto *CB = dyn_cast<CallBase>(BI->getCondition());
    if (!CB || !CB->getCalledFunction() ||
        CB->getCalledFunction()->getName() != "CJ_MCC_IsSubType")
      continue;
    auto *TypeInfoGV = getUnderlyingGlobalVariable(CB->getArgOperand(1));
    if (!TypeInfoGV)
      continue;
    auto *CatchGV = getUnderlyingGlobalVariable(LPI->getOperand(0));
    if (!CatchGV || CatchGV != TypeInfoGV)
      continue;

    CB->replaceAllUsesWith(
        ConstantInt::getTrue(Type::getInt1Ty(LPI->getContext())));
    Changed = true;
  }
  return Changed;
}

PreservedAnalyses
CJAfterInlineSimpleOpt::run(Function &F, FunctionAnalysisManager &) const {
  if (simplifyLandingPad(F)) {
    return PreservedAnalyses::none();
  }
  return PreservedAnalyses::all();
}
