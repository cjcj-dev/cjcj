//===- CJAliasAnalysis.cpp --------------------------------------*- C++ -*-===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// This file declares a simple AliasAnalysis using special knowledge
// of Cangjie to enhance other optimization passes which rely on the Alias
// Analysis infrastructure.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Analysis/CJAliasAnalysis.h"
#include <optional>
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/Analysis/AliasAnalysis.h"
#include "llvm/Analysis/CFG.h"
#include "llvm/Analysis/MemoryLocation.h"
#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/IR/Argument.h"
#include "llvm/IR/CJIntrinsics.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/GlobalValue.h"
#include "llvm/IR/InstrTypes.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/PassManager.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/InitializePasses.h"
#include "llvm/Pass.h"
#include "llvm/PassRegistry.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Support/ErrorHandling.h"

using namespace llvm;
using namespace cangjie;

static const unsigned CJMaxLookupSearchDepth = 6;

bool CJAAResult::invalidate(Function &Fn, const PreservedAnalyses &PA,
                            FunctionAnalysisManager::Invalidator &Inv) {
  return DT && Inv.invalidate<DominatorTreeAnalysis>(Fn, PA);
}

// Both PEA and runtime lowering can expose a stack address as a managed
// reference. A later AS1 load may then point back into this allocation.
static bool isPEADegradedAlloca(const Value *O) {
  auto *AI = dyn_cast<AllocaInst>(O);
  if (!AI)
    return false;
  if (AI->getMetadata("ea_val") || isGCPointerType(AI->getType()))
    return true;

  // Bound work per AA query. An incomplete walk cannot prove disjointness.
  unsigned Budget = 64;
  SmallVector<const Value *, 8> Worklist{AI};
  SmallPtrSet<const Value *, 8> Seen;
  while (!Worklist.empty()) {
    const Value *V = Worklist.pop_back_val();
    if (!Seen.insert(V).second)
      continue;
    for (const User *U : V->users()) {
      if (!Budget)
        return true;
      --Budget;
      if (isa<AddrSpaceCastInst>(U) && isGCPointerType(U->getType()))
        return true;
      if (isa<GetElementPtrInst, BitCastInst, PHINode, SelectInst, FreezeInst,
              AddrSpaceCastInst>(U))
        Worklist.push_back(U);
    }
  }
  return false;
}

static bool isGCPointerOrGlobalBase(const Value *V,
                                    unsigned MaxLookup = CJMaxLookupSearchDepth) {
  if (MaxLookup == 0)
    return false;
  V = getUnderlyingObject(V, 0);
  if (isa<AllocaInst>(V))
    return false;
  if (isa<GlobalValue>(V))
    return true;
  if (isa<Argument>(V) || isa<LoadInst>(V))
    return isGCPointerType(V->getType());
  if (auto *II = dyn_cast<IntrinsicInst>(V)) {
    switch (II->getIntrinsicID()) {
    case Intrinsic::cj_gcread_ref:
      V = II->getArgOperand(1);
      break;
    case Intrinsic::cj_gcread_static_ref:
      V = II->getArgOperand(0);
      break;
    default:
      return false;
    }
    return isGCPointerOrGlobalBase(V, MaxLookup - 1);
  }
  if (auto *CB = dyn_cast<CallBase>(V)) {
    if (CB->getCalledFunction() &&
        CB->getCalledFunction()->hasFnAttribute("cj-heapmalloc"))
      return true;
    else
      return false;
  }
  // Otherwise, no handling is required.
  return false;
}

static bool isHeapObject(const Value *O) {
  const auto *CB = dyn_cast<CallBase>(O);
  return CB && CB->getCalledFunction() &&
         CB->getCalledFunction()->hasFnAttribute("cj-heapmalloc");
}

// Checking the alias relationship Between cj.malloc and V
static AliasResult checkHeapMallocAlias(const CallBase *CB, const Value *O,
                                        const DominatorTree *DT) {
  if (CB->getCalledFunction() &&
      CB->getCalledFunction()->hasFnAttribute("cj-heapmalloc")) {
    // A dominating load or phi can receive this allocation on a backedge.
    if (auto *I = dyn_cast<Instruction>(O);
        I && DT->dominates(I, CB) && !isPotentiallyReachable(CB, I, nullptr, DT))
      return AliasResult::NoAlias;
    if (isa<Argument>(O))
      return AliasResult::NoAlias;
  }
  return AliasResult::MayAlias;
}

AliasResult CJAAResult::alias(const MemoryLocation &LocA,
                              const MemoryLocation &LocB, AAQueryInfo &AAQI,
                              const Instruction *) {
  const Value *O1 = getUnderlyingObject(LocA.Ptr, CJMaxLookupSearchDepth);
  const Value *O2 = getUnderlyingObject(LocB.Ptr, CJMaxLookupSearchDepth);
  if (O1 == O2 || (isa<AllocaInst>(O1) && isa<AllocaInst>(O2)) ||
      isPEADegradedAlloca(O1) || isPEADegradedAlloca(O2))
    return AAResultBase::alias(LocA, LocB, AAQI, nullptr);
  // Only unexposed stack slots are disjoint from managed references.
  if ((isa<AllocaInst>(O1) && isGCPointerOrGlobalBase(O2)) ||
      (isa<AllocaInst>(O2) && isGCPointerOrGlobalBase(O1)))
    return AliasResult::NoAlias;
  // The type of a pointer that comes from the caller does not show where it
  // points: a global receiver is passed as addrspacecast (ptr @g to
  // ptr addrspace(1)), and a plain ptr argument can also be a global. Only an
  // object allocated in this function is known to differ from both.
  auto IsGlobalOrPlainArg = [](const Value *O) {
    return isa<GlobalValue>(O) ||
           (isa<Argument>(O) && !isGCPointerType(O->getType()));
  };
  if ((isHeapObject(O1) && IsGlobalOrPlainArg(O2)) ||
      (isHeapObject(O2) && IsGlobalOrPlainArg(O1)))
    return AliasResult::NoAlias;

  if (auto *Call1 = dyn_cast<CallBase>(O1);
      Call1 && checkHeapMallocAlias(Call1, O2, DT) == AliasResult::NoAlias)
    return AliasResult::NoAlias;
  if (auto *Call2 = dyn_cast<CallBase>(O2);
      Call2 && checkHeapMallocAlias(Call2, O1, DT) == AliasResult::NoAlias)
    return AliasResult::NoAlias;

  return AAResultBase::alias(LocA, LocB, AAQI, nullptr);
}

std::tuple<std::optional<MemoryLocation>, std::optional<MemoryLocation>,
           std::optional<MemoryLocation>>
getLocInfoForCJIntrinsics(const IntrinsicInst *II,
                          const TargetLibraryInfo &TLI) {
  std::optional<MemoryLocation> Src = std::nullopt;
  std::optional<MemoryLocation> Dst = std::nullopt;
  std::optional<MemoryLocation> Base = std::nullopt;
  switch (II->getIntrinsicID()) {
  default:
    break;
  case Intrinsic::cj_gcwrite_struct:
    Src = MemoryLocation::getCJMemTransferSource(II);
    Dst = MemoryLocation::getForArgument(II, GCWriteStruct::Dst, TLI);
    Base = MemoryLocation::getAfter(getBaseObj(II));
    break;
  case Intrinsic::cj_gcread_struct:
    Src = MemoryLocation::getCJMemTransferSource(II);
    Dst = MemoryLocation::getForArgument(II, GCReadStruct::Dst, TLI);
    Base = MemoryLocation::getAfter(getBaseObj(II));
    break;
  case Intrinsic::cj_gcwrite_generic:
    Src = MemoryLocation::getAfter(getSource(II));
    Dst = MemoryLocation::getAfter(getDest(II));
    Base = MemoryLocation::getAfter(getBaseObj(II));
    break;
  case Intrinsic::cj_gcread_generic:
    Src = MemoryLocation::getAfter(getSource(II));
    Dst = MemoryLocation::getAfter(getDest(II));
    Base = MemoryLocation::getAfter(getBaseObj(II));
    break;
  case Intrinsic::cj_assign_generic:
  case Intrinsic::cj_assign_local_generic:
    Src = MemoryLocation::getAfter(getSource(II));
    Dst = MemoryLocation::getAfter(getDest(II));
    break;
  }
  return {Src, Dst, Base};
}

ModRefInfo CJAAResult::getModRefInfo(const CallBase *Call,
                                     const MemoryLocation &Loc,
                                     AAQueryInfo &AAQI) {
  // A fresh return value says nothing about the allocator's memory effects.
  // In particular, a GC safepoint may inspect globals or clear weak references.
  auto ID = Call->getIntrinsicID();
  auto MRI = ModRefInfo::ModRef;
  switch (ID) {
  default:
    break;
  case Intrinsic::lifetime_end: {
    auto AR = alias(
        MemoryLocation::getBeforeOrAfter(Call->getArgOperand(0)), Loc, AAQI);
    if (AR == AliasResult::NoAlias)
      MRI = ModRefInfo::NoModRef;
  } break;
  case Intrinsic::cj_gcread_ref:
  case Intrinsic::cj_gcread_static_ref: {
    auto AR = alias(MemoryLocation::get(Call), Loc, AAQI);
    if (AR == AliasResult::NoAlias)
      MRI = ModRefInfo::NoModRef;
    else if (AR == AliasResult::MustAlias)
      MRI = ModRefInfo::Ref;
    else
      MRI = ModRefInfo::Ref;
  } break;
  case Intrinsic::cj_gcwrite_ref:
  case Intrinsic::cj_gcwrite_static_ref: {
    auto AR = alias(MemoryLocation::get(Call), Loc, AAQI);
    if (AR == AliasResult::NoAlias)
      MRI = ModRefInfo::NoModRef;
    else if (AR == AliasResult::MustAlias)
      MRI = ModRefInfo::Mod;
    else
      MRI = ModRefInfo::Mod;
  } break;
  case Intrinsic::cj_gcread_static_struct:
  case Intrinsic::cj_gcwrite_static_struct: {
    auto SrcAA = alias(
        MemoryLocation::getCJMemTransferSource(cast<IntrinsicInst>(Call))
            .value(),
        Loc, AAQI);
    auto DestAA = alias(
        MemoryLocation::getForArgument(Call, GCWriteStaticStruct::Dst, TLI),
        Loc, AAQI);
    MRI = ModRefInfo::NoModRef;
    if (SrcAA != AliasResult::NoAlias)
      MRI |= ModRefInfo::Ref;
    if (DestAA != AliasResult::NoAlias)
      MRI |= ModRefInfo::Mod;
  } break;
  case Intrinsic::cj_gcread_struct:
  case Intrinsic::cj_gcwrite_struct:
  case Intrinsic::cj_gcwrite_generic:
  case Intrinsic::cj_gcread_generic:
  case Intrinsic::cj_assign_generic:
  case Intrinsic::cj_assign_local_generic: {
    auto [LocS, LocD, LocB] =
        getLocInfoForCJIntrinsics(cast<IntrinsicInst>(Call), TLI);
    if (!LocS || !LocD)
      report_fatal_error("error");
    auto SrcAA = alias(LocS.value(), Loc, AAQI);
    auto DstAA = alias(LocD.value(), Loc, AAQI);
    auto BaseAA = AliasResult::NoAlias;
    if (LocB)
      BaseAA = alias(LocB.value(), Loc, AAQI);
    MRI = ModRefInfo::NoModRef;
    if (SrcAA != AliasResult::NoAlias || BaseAA != AliasResult::NoAlias)
      MRI |= ModRefInfo::Ref;
    if (DstAA != AliasResult::NoAlias)
      MRI |= ModRefInfo::Mod;
  } break;
  case Intrinsic::cj_memset:
    auto AR = alias(
        MemoryLocation::getAfter(Call->getArgOperand(0)), Loc, AAQI);
    if (AR == AliasResult::NoAlias)
      MRI = ModRefInfo::NoModRef;
    else
      MRI = ModRefInfo::Mod;
    break;
  }
  return MRI;
}

AnalysisKey CangjieAA::Key;

CJAAResult CangjieAA::run(Function &F, FunctionAnalysisManager &AM) {
  auto &TLI = AM.getResult<TargetLibraryAnalysis>(F);
  auto &DT = AM.getResult<DominatorTreeAnalysis>(F);
  return CJAAResult(F.getParent()->getDataLayout(), TLI, &DT);
}
