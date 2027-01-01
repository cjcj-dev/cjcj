//===- CJWasmRoots.cpp - Wasm shadow root frames, last Cangjie IR pass ----===//
//
// Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
// See https://llvm.org/LICENSE.txt for license information.
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
//
//===----------------------------------------------------------------------===//
//
// wasm32 managed ABI, compiler half (runtime half: CjWasmHeap.h).
//
// The collector is non-moving, single-threaded and stop-the-world. Wasm code
// cannot inspect its own value stack, so instead of ZGC's per-PC OopMaps
// (frame.cpp:995 -> oopMap.cpp:435/450) every function that needs one keeps a
// shadow frame in linear memory and publishes into it, before each call that
// may collect, the managed values it still needs afterwards. Published values
// are never reloaded: the collector does not move objects, so the original SSA
// values stay valid and no base/derived pairing is needed.
//
// I-FRAME: at any time __cj_root_top chains exactly the active Cangjie
//   activations that need a frame; during the current may-collect call of each
//   of them, nslots and slots[0..nslots) are that call's publication set.
//   Stores that would not change the frame are omitted (planSlots).
// I-LIVE: during a may-collect call every managed object the caller still uses
//   is addressed by one of its slots, lies in one of its ranges, or is
//   reachable from those objects through the heap.
// I-CARG: managed arguments are kept alive by the caller until the call
//   returns, so callees (Cangjie or runtime C) need not root parameters.
// I-RET: collection only happens inside allocation, so a returned reference
//   is safe until the caller's next slot store.
// I-INB: AS1 values point into [base, base + size] of their object. Rule 4
//   publishes the root of GEP/cast chains. A PHI/select with a non-inbounds or
//   inttoptr leaf also publishes that leaf's base when the base is an object
//   start dominating the site or a published PHI selects the corresponding
//   object start on every incoming edge. A direct merge of predecessor-local
//   derived addresses may receive a synthesized base PHI when every incoming
//   leaf identifies an object start on its edge. An edge whose leaf addresses a
//   stack-allocated object (an alloca cast to AS1) needs no heap base: the
//   object is not collected, its bytes are scanned as a range, and the runtime
//   ignores non-heap slot words; the base PHI then selects that stack object.
//   Jump threading and loop rotation leave whole webs of such PHIs, where a
//   derived PHI feeds another one, possibly around a loop. A base PHI covers
//   its derived PHI there when the two webs run in parallel: on every edge the
//   base web selects the object start of what the derived web selects.
// I-BACKEND: this is the last IR pass; only llc follows, and the calls it
//   introduces are libc/compiler-rt leaves that do not allocate managed memory.
//
// Unsupported shapes are compile errors: musttail, callbr, inline asm,
// returns_twice, operand bundles, dynamic allocas that may hold references,
// managed vectors live across a call and oversized ranges.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJWasmRoots.h"
#include "llvm/ADT/BitVector.h"
#include "llvm/ADT/DenseSet.h"
#include "llvm/ADT/PostOrderIterator.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Operator.h"
#include "llvm/Transforms/Utils/ModuleUtils.h"
#include <algorithm>
#include <vector>

using namespace llvm;

namespace {
constexpr uint64_t MaxRangeBytes = 1u << 26;
constexpr StringLiteral DoneAttr = "cj-wasm-roots";
constexpr StringLiteral FramelessAttr = "cj-wasm-frameless";
// Matches CjWasmJspi.c (STACK_BYTES = 1 MiB) with headroom for unprobed
// runtime/libc leaves and the 128-byte WebAssembly red zone.
constexpr uint32_t FiberStackBytes = 1u << 20;
constexpr uint32_t FiberStackHeadroom = 8192u;

bool managed(Type *T) {
  auto *PT = dyn_cast<PointerType>(T);
  return PT && PT->getAddressSpace() == 1;
}

bool vectorOfManaged(Type *T) {
  if (auto *VT = dyn_cast<VectorType>(T))
    return managed(VT->getElementType());
  return false;
}

// Index paths of the AS1 leaves of a first-class aggregate. False when the
// aggregate holds managed vectors, which this ABI does not publish.
bool managedLeaves(Type *T, SmallVectorImpl<unsigned> &Path,
                   SmallVectorImpl<SmallVector<unsigned, 4>> &Out) {
  if (managed(T)) {
    Out.emplace_back(Path.begin(), Path.end());
    return true;
  }
  if (vectorOfManaged(T))
    return false;
  if (auto *ST = dyn_cast<StructType>(T)) {
    for (unsigned I = 0, E = ST->getNumElements(); I != E; ++I) {
      Path.push_back(I);
      bool OK = managedLeaves(ST->getElementType(I), Path, Out);
      Path.pop_back();
      if (!OK)
        return false;
    }
  } else if (auto *AT = dyn_cast<ArrayType>(T)) {
    for (uint64_t I = 0, E = AT->getNumElements(); I != E; ++I) {
      Path.push_back(unsigned(I));
      bool OK = managedLeaves(AT->getElementType(), Path, Out);
      Path.pop_back();
      if (!OK)
        return false;
    }
  }
  return true;
}

bool holdsManaged(Type *T) {
  if (managed(T) || vectorOfManaged(T))
    return true;
  if (auto *ST = dyn_cast<StructType>(T))
    return llvm::any_of(ST->elements(), holdsManaged);
  if (auto *AT = dyn_cast<ArrayType>(T))
    return holdsManaged(AT->getElementType());
  if (auto *VT = dyn_cast<VectorType>(T))
    return holdsManaged(VT->getElementType());
  return false;
}

// Rules 2 and 4 of the publication set: a GEP, bitcast, addrspacecast or
// ptrtoint chain stands for the value it starts from. Its uses keep that value
// live (a reference crossing a call only as an integer or an AS0 pointer is
// still published), and the chain root, not the derived address, is stored.
// The walk has no length limit: stopping early would publish an address inside
// or outside the object in place of the object.
Value *chainOperand(Value *V) {
  if (auto *GEP = dyn_cast<GEPOperator>(V))
    return GEP->getPointerOperand();
  if (isa<BitCastOperator>(V) || isa<AddrSpaceCastOperator>(V) ||
      isa<PtrToIntOperator>(V))
    return cast<Operator>(V)->getOperand(0);
  return nullptr;
}

Value *rootOf(Value *V) {
  SmallPtrSet<Value *, 8> Seen; // a chain in unreachable code can be cyclic
  while (Seen.insert(V).second) {
    Value *Next = chainOperand(V);
    if (!Next)
      break;
    V = Next;
  }
  return V;
}

bool trackedRoot(const Value *V) {
  return (isa<Argument>(V) || isa<Instruction>(V)) && holdsManaged(V->getType());
}

// Rule 5: only a slot read and written as one integer/float of its own type,
// never holding a value derived from a reference, cannot hold a reference.
// Every other alloca is a range, scanned byte by byte.
bool scalarSlot(const AllocaInst &AI) {
  Type *T = AI.getAllocatedType();
  if (!(T->isIntegerTy() || T->isFloatingPointTy()) || AI.isArrayAllocation())
    return false;
  for (const User *U : AI.users()) {
    if (const auto *LI = dyn_cast<LoadInst>(U)) {
      if (LI->getType() != T)
        return false;
    } else if (const auto *SI = dyn_cast<StoreInst>(U)) {
      if (SI->getPointerOperand() != &AI ||
          SI->getValueOperand()->getType() != T ||
          trackedRoot(rootOf(const_cast<Value *>(SI->getValueOperand()))))
        return false;
    } else if (const auto *II = dyn_cast<IntrinsicInst>(U)) {
      if (!II->isLifetimeStartOrEnd() && !isa<DbgInfoIntrinsic>(II))
        return false;
    } else {
      return false;
    }
  }
  return true;
}

// May-collect sites: every non-intrinsic call or invoke (direct, indirect,
// external C, runtime entry points, calls that do not return) and every
// llvm.cj.* intrinsic still present. NoStackGrow, FastNative,
// gc-leaf-function and noreturn are not no-allocation contracts. Other LLVM
// intrinsics expand inline or become libc/compiler-rt calls, which do not
// allocate managed memory.
bool siteMayCollect(const CallBase &CB) {
  const Function *Callee = CB.getCalledFunction();
  if (!Callee || !Callee->isIntrinsic())
    return true;
  return Callee->getName().starts_with("llvm.cj.");
}

// Backward liveness over the tracked roots of one function.
class RootLiveness {
public:
  DenseMap<const Value *, unsigned> Index;
  SmallVector<Value *, 64> Values;
  DenseMap<const BasicBlock *, BitVector> LiveOut;

  unsigned indexOf(const Value *V) const {
    auto It = Index.find(V);
    return It == Index.end() ? ~0u : It->second;
  }
  unsigned rootIndex(Value *V) const { return indexOf(rootOf(V)); }

  void compute(Function &F, ArrayRef<BasicBlock *> RPO) {
    auto Add = [&](Value *V) {
      if (trackedRoot(V) && Index.try_emplace(V, Values.size()).second)
        Values.push_back(V);
    };
    for (Argument &A : F.args())
      Add(&A);
    for (Instruction &I : instructions(F))
      Add(&I);
    const unsigned N = Values.size();
    DenseMap<const BasicBlock *, BitVector> Gen, Kill, LiveIn;
    for (BasicBlock *BB : RPO) {
      BitVector G(N), K(N);
      for (Instruction &I : *BB) {
        if (!isa<PHINode>(I))
          for (Value *Op : I.operands()) {
            unsigned Id = rootIndex(Op);
            if (Id != ~0u && !K.test(Id))
              G.set(Id);
          }
        unsigned Def = indexOf(&I);
        if (Def != ~0u)
          K.set(Def);
      }
      Gen[BB] = std::move(G);
      Kill[BB] = std::move(K);
      LiveIn[BB] = BitVector(N);
      LiveOut[BB] = BitVector(N);
    }
    bool Changed = true;
    while (Changed) {
      Changed = false;
      for (BasicBlock *BB : llvm::reverse(RPO)) {
        BitVector Out(N);
        for (BasicBlock *S : successors(BB)) {
          auto It = LiveIn.find(S);
          if (It != LiveIn.end())
            Out |= It->second;
          for (PHINode &P : S->phis())
            for (unsigned I = 0, E = P.getNumIncomingValues(); I != E; ++I)
              if (P.getIncomingBlock(I) == BB) {
                unsigned Id = rootIndex(P.getIncomingValue(I));
                if (Id != ~0u)
                  Out.set(Id);
              }
        }
        BitVector In = Out;
        In.reset(Kill[BB]);
        In |= Gen[BB];
        if (In != LiveIn[BB] || Out != LiveOut[BB]) {
          LiveIn[BB] = std::move(In);
          LiveOut[BB] = std::move(Out);
          Changed = true;
        }
      }
    }
  }
};

// A managed leaf of a published root: root index and position among its leaves.
using SlotKey = uint64_t;
constexpr SlotKey UnknownSlot = ~SlotKey(0);
SlotKey slotKey(unsigned Root, size_t Leaf) {
  return SlotKey(Root) << 32 | uint32_t(Leaf);
}
unsigned slotRoot(SlotKey K) { return unsigned(K >> 32); }

struct Site {
  CallBase *Call;
  BitVector Pub;
  // Slots[K] is the leaf the frame holds in slot K during the call. Only the
  // leaves in Store, and the slot count when StoreCount is set, are written
  // here; the frame already holds the others.
  SmallVector<SlotKey, 4> Slots;
  BitVector Store;
  bool StoreCount = true;
};

// Contents of the root frame at one program point, as far as they are the same
// on every path to it.
struct FrameState {
  // A site overwrites a contiguous prefix. Its slot assignment is immutable
  // once visited, so even a very wide frame can flow through empty blocks
  // without copying it. Missing slots are unknown.
  ArrayRef<SlotKey> Published;
  std::vector<SlotKey> Slots;
  uint64_t Count = ~uint64_t(0);

  ArrayRef<SlotKey> known() const {
    return Slots.empty() ? Published : ArrayRef<SlotKey>(Slots);
  }

  SlotKey get(size_t I) const {
    auto K = known();
    return I < K.size() ? K[I] : UnknownSlot;
  }

  void publish(ArrayRef<SlotKey> New) {
    // Preserve inactive slots for a later wider site in the same block.
    if (New.size() < known().size()) {
      if (Slots.empty())
        Slots.assign(Published.begin(), Published.end());
      llvm::copy(New, Slots.begin());
    } else {
      Slots.clear();
    }
    Published = New;
    Count = New.size();
  }

  void meet(const FrameState &O, bool Compact) {
    if (Count != O.Count)
      Count = ~uint64_t(0);
    auto A = known(), B = O.known();
    size_t N = std::min(A.size(), B.size());
    if (A.data() == B.data() && A.size() == B.size())
      return;
    if (Compact) {
      // Keep only the common prefix, still backed by a site's slot list.
      // Losing a fact merely requires a store at the next publication.
      assert(Slots.empty() && O.Slots.empty());
      if (A.data() != B.data()) {
        size_t I = 0;
        while (I < N && A[I] == B[I])
          ++I;
        N = I;
      }
      Published = A.take_front(N);
      return;
    }
    if (Slots.empty() && N)
      Slots.assign(A.begin(), A.begin() + N);
    else
      Slots.resize(N);
    Published = {};
    for (size_t I = 0; I < N; ++I)
      if (Slots[I] != B[I])
        Slots[I] = UnknownSlot;
  }

  bool operator==(const FrameState &O) const {
    auto A = known(), B = O.known();
    return Count == O.Count && A.size() == B.size() &&
           (A.data() == B.data() || A == B);
  }
};

// Assigns every site's leaves to slots and drops the stores whose value is
// already in place. Only the stores emitted at the sites write the frame: the
// collector reads it, it never moves objects, and the frame address escapes
// through __cj_root_top alone. So a slot keeps its value across calls, on the
// unwind edge too, until another site overwrites it. In a loop an SSA
// name denotes a new value on each iteration; no fact about it survives its
// definition, because only sites the definition dominates store it, so on the
// first path that reaches the definition no slot holds it.
void planSlots(ArrayRef<BasicBlock *> RPO, MutableArrayRef<Site> Sites,
               size_t Capacity) {
  DenseMap<const Instruction *, Site *> SiteAt;
  SiteAt.reserve(Sites.size());
  for (Site &S : Sites)
    SiteAt[S.Call] = &S;
  DenseMap<const BasicBlock *, FrameState> Out;
  Out.reserve(RPO.size());
  // Bound persistent slot storage. Above the dense budget keep just a
  // borrowed prefix and the count per block, plus one working frame.
  constexpr size_t MaxFrameWords = size_t(1) << 21;
  const bool Compact = Capacity >= MaxFrameWords / RPO.size();

  auto StateAtEntry = [&](BasicBlock *BB) {
    FrameState S;
    if (BB == RPO.front()) {
      S.Count = 0; // stored when the frame is linked
      return S;
    }
    bool First = true;
    for (BasicBlock *P : predecessors(BB)) {
      auto It = Out.find(P);
      if (It == Out.end())
        continue; // unreachable, or not visited yet (optimistic)
      if (First)
        S = It->second;
      else
        S.meet(It->second, Compact);
      First = false;
    }
    return S;
  };
  auto Walk = [&](BasicBlock *BB, FrameState &S, auto &&AtSite) {
    for (Instruction &I : *BB) {
      if (auto It = SiteAt.find(&I); It != SiteAt.end()) {
        Site &At = *It->second;
        AtSite(At, S);
        S.publish(At.Slots);
      }
    }
    // Only the last publication survives in compact mode. Release the
    // scratch buffer too, so its capacity cannot accumulate in Out.
    if (Compact)
      std::vector<SlotKey>().swap(S.Slots);
  };

  // Choose slots: a leaf stays in the slot that seems to hold it already, the
  // others fill the gaps in order. This is a heuristic only, the predecessors
  // of a loop header are not all known yet.
  for (BasicBlock *BB : RPO) {
    FrameState S = StateAtEntry(BB);
    Walk(BB, S, [](Site &At, const FrameState &Now) {
      SmallDenseSet<SlotKey, 8> Todo(At.Slots.begin(), At.Slots.end());
      const SmallVector<SlotKey, 4> Wanted = At.Slots;
      for (size_t I = 0; I < At.Slots.size(); ++I) {
        SlotKey K = Now.get(I);
        At.Slots[I] = K != UnknownSlot && Todo.erase(K) ? K : UnknownSlot;
      }
      size_t Gap = 0;
      for (SlotKey K : Wanted) {
        if (!Todo.contains(K))
          continue;
        while (At.Slots[Gap] != UnknownSlot)
          ++Gap;
        At.Slots[Gap] = K;
      }
    });
    Out[BB] = std::move(S);
  }

  // With the slots fixed, solve the frame contents: a forward must-analysis
  // that starts optimistic and only loses facts.
  Out.clear();
  for (bool Changed = true; Changed;) {
    Changed = false;
    for (BasicBlock *BB : RPO) {
      FrameState S = StateAtEntry(BB);
      Walk(BB, S, [](Site &, const FrameState &) {});
      auto [It, New] = Out.try_emplace(BB);
      if (New || !(It->second == S)) {
        It->second = std::move(S);
        Changed = true;
      }
    }
  }
  for (BasicBlock *BB : RPO) {
    FrameState S = StateAtEntry(BB);
    Walk(BB, S, [](Site &At, const FrameState &Now) {
      At.Store.resize(At.Slots.size());
      for (size_t I = 0; I < At.Slots.size(); ++I)
        if (At.Slots[I] != Now.get(I))
          At.Store.set(I);
      At.StoreCount = At.Slots.size() != Now.Count;
    });
  }
}

void unsupportedRoot(Function &F, const Instruction &At, const Twine &Why) {
  F.getContext().emitError(&At, Twine("unsupported WASI root publication in ") +
                                    F.getName() + ": " + Why);
}

// A value that addresses the start of its object: a managed argument, or a
// reference returned by a call (allocation, gcread, runtime entry) or loaded
// from memory.
bool objectStart(const Value *V) {
  return isa<Argument>(V) || isa<CallBase>(V) || isa<LoadInst>(V);
}

// A PHI or select that only ever selects object starts or null.
bool mergesObjectStarts(const Value *V) {
  if (!isa<PHINode>(V) && !isa<SelectInst>(V))
    return false;
  SmallPtrSet<const Value *, 8> Seen{V};
  SmallVector<const Value *, 8> Work{V};
  auto Push = [&](const Value *In) {
    if (Seen.insert(In).second)
      Work.push_back(In);
  };
  while (!Work.empty()) {
    const Value *Cur = Work.pop_back_val();
    if (auto *P = dyn_cast<PHINode>(Cur)) {
      for (const Value *In : P->incoming_values())
        Push(In);
    } else if (auto *S = dyn_cast<SelectInst>(Cur)) {
      Push(S->getTrueValue());
      Push(S->getFalseValue());
    } else if (!objectStart(Cur) && !isa<ConstantPointerNull>(Cur)) {
      return false;
    }
  }
  return true;
}

bool dominatesSite(const DominatorTree &DT, const Value *V,
                   const Instruction *At) {
  if (isa<Argument>(V))
    return true;
  auto *I = dyn_cast<Instruction>(V);
  return I && DT.dominates(I, At);
}

bool dominatesEdge(const DominatorTree &DT, const Value *V, BasicBlock *Pred) {
  if (isa<Argument>(V))
    return true;
  auto *I = dyn_cast<Instruction>(V);
  return I && DT.dominates(I, Pred->getTerminator());
}

bool published(const BitVector &Pub, unsigned Id) {
  return Id < Pub.size() && Pub.test(Id);
}

Value *stripPointerCastsOnly(Value *V) {
  while (isa<BitCastOperator>(V) || isa<AddrSpaceCastOperator>(V))
    V = cast<Operator>(V)->getOperand(0);
  return V;
}

// Whether BaseIn, the value a base PHI selects on the edge of the derived
// incoming Leaf, names the object Leaf addresses: the object start Leaf is
// derived from, or the stack object (alloca) Leaf is derived from. Escape
// analysis leaves scalar-replaced objects as `addrspacecast (alloca)`; such an
// edge has no heap object whose liveness the base would have to carry.
bool baseNamesLeafObject(Value *BaseIn, Value *Leaf) {
  Value *Root = rootOf(Leaf);
  if (auto *ITP = dyn_cast<IntToPtrInst>(Root))
    Root = rootOf(ITP->getOperand(0));
  if (objectStart(Root))
    return BaseIn == Root;
  if (BaseIn == Root && mergesObjectStarts(Root))
    return true;
  return isa<AllocaInst>(Root) && stripPointerCastsOnly(BaseIn) == Root;
}

// SimplifyCFG can sink both an object and its field address into parallel
// PHIs. An incoming base need only dominate its edge if the base PHI selects
// that same object on every edge.
//
// An incoming address may itself be derived from a PHI, e.g. around a loop or
// through a jump-threaded join. The base must then be a PHI of the same block
// that covers it in turn. PHIs of one block are assigned together, so a pair
// that is already being checked can be assumed: if every edge of every pair
// reached holds, each step of the execution preserves "Base is the object
// start of Derived". Any failing edge rejects the whole web.
bool basePhiCovers(PHINode &Derived, PHINode &Base) {
  using PhiPair = std::pair<PHINode *, PHINode *>;
  if (&Derived == &Base)
    return false;
  SmallDenseSet<PhiPair, 8> Seen;
  SmallVector<PhiPair, 8> Work;
  auto Assume = [&](PHINode *D, PHINode *B) {
    if (D->getParent() != B->getParent() || !managed(B->getType()))
      return false;
    if (Seen.insert({D, B}).second)
      Work.push_back({D, B});
    return true;
  };
  if (!Assume(&Derived, &Base))
    return false;
  while (!Work.empty()) {
    auto [D, B] = Work.pop_back_val();
    for (unsigned I = 0, E = D->getNumIncomingValues(); I != E; ++I) {
      Value *Leaf = D->getIncomingValue(I);
      Value *BaseIn = B->getIncomingValueForBlock(D->getIncomingBlock(I));
      if (baseNamesLeafObject(BaseIn, Leaf))
        continue;
      auto *LeafPhi = dyn_cast<PHINode>(rootOf(Leaf));
      auto *BaseInPhi = dyn_cast<PHINode>(BaseIn);
      if (!LeafPhi || !BaseInPhi || !Assume(LeafPhi, BaseInPhi))
        return false;
    }
  }
  return true;
}

// The base PHI next to Derived that covers it, or null. Pub restricts the
// search to PHIs published at the site.
PHINode *findBasePhi(PHINode &Derived, const RootLiveness &L,
                     const BitVector *Pub) {
  for (PHINode &Base : Derived.getParent()->phis()) {
    unsigned Id = L.indexOf(&Base);
    if (Id == ~0u || (Pub && !published(*Pub, Id)))
      continue;
    if (basePhiCovers(Derived, Base))
      return &Base;
  }
  return nullptr;
}

// A direct merge of derived addresses may need a base defined only on its
// incoming edge. Validate every edge before adding the parallel object PHI.
PHINode *synthesizeBasePhi(PHINode &P, RootLiveness &L, const DominatorTree &DT) {
  SmallVector<Value *, 8> Bases;
  for (unsigned I = 0; I < P.getNumIncomingValues(); ++I) {
    Value *Leaf = P.getIncomingValue(I);
    Value *Base = rootOf(Leaf);
    if (auto *ITP = dyn_cast<IntToPtrInst>(Base))
      Base = rootOf(ITP->getOperand(0));
    if (Base == Leaf || !(objectStart(Base) || mergesObjectStarts(Base)) ||
        Base->getType() != P.getType() ||
        !dominatesEdge(DT, Base, P.getIncomingBlock(I)))
      return nullptr;
    Bases.push_back(Base);
  }
  auto *Base = PHINode::Create(P.getType(), Bases.size(), P.getName() + ".base",
                               P.getParent()->begin());
  for (unsigned I = 0; I < Bases.size(); ++I)
    Base->addIncoming(Bases[I], P.getIncomingBlock(I));
  L.Index[Base] = L.Values.size();
  L.Values.push_back(Base);
  return Base;
}

// A merge holds the object its incoming address had when the merge ran. In a
// loop, a base computed after that may already be the one of the next iteration.
// Both belong to the same iteration if the base dominates every merge the address
// passes on its way to the root, because each merge dominates its use.
using MergeUses = SmallDenseMap<Value *, SmallVector<Instruction *, 2>, 8>;
bool sameIteration(const DominatorTree &DT, Value *Base, Instruction *Merge,
                   const MergeUses &Uses) {
  auto *Def = dyn_cast<Instruction>(Base);
  if (!Def)
    return true;
  SmallPtrSet<Instruction *, 8> Seen{Merge};
  SmallVector<Instruction *, 8> Work{Merge};
  while (!Work.empty()) {
    Instruction *M = Work.pop_back_val();
    if (!DT.dominates(Def, M))
      return false;
    if (auto It = Uses.find(M); It != Uses.end())
      for (Instruction *Use : It->second)
        if (Seen.insert(Use).second)
          Work.push_back(Use);
  }
  return true;
}

// Stage dominating object starts without changing Pub: if a later arm needs
// a parallel base PHI, it covers the entire merge, including the earlier arms.
// Without At, only accept bases that are already published.
bool leavesCovered(Value *R, const BitVector &Pub, const RootLiveness &L,
                   const DominatorTree &DT, const Instruction *At,
                   SmallVectorImpl<unsigned> &Pending) {
  using Incoming = std::pair<Value *, Instruction *>;
  SmallPtrSet<Value *, 16> Merges;
  SmallDenseSet<Incoming, 16> Seen;
  SmallVector<Incoming, 16> Work;
  SmallVector<Incoming, 4> Bases;
  MergeUses Uses;
  auto Push = [&](Value *M) {
    if (!Merges.insert(M).second)
      return;
    if (auto *P = dyn_cast<PHINode>(M))
      for (Value *V : P->incoming_values())
        Work.push_back({V, P});
    else if (auto *S = dyn_cast<SelectInst>(M)) {
      Work.push_back({S->getTrueValue(), S});
      Work.push_back({S->getFalseValue(), S});
    }
  };
  Push(R);
  while (!Work.empty()) {
    auto [V, Merge] = Work.pop_back_val();
    if (!Seen.insert({V, Merge}).second)
      continue;
    bool Suspicious = false;
    Value *Cur = V;
    SmallPtrSet<Value *, 8> Chain;
    while (Chain.insert(Cur).second) {
      if (auto *ITP = dyn_cast<IntToPtrInst>(Cur)) {
        Suspicious = true;
        Cur = rootOf(ITP->getOperand(0));
        break;
      }
      Value *Next = chainOperand(Cur);
      if (!Next)
        break;
      if (auto *GEP = dyn_cast<GEPOperator>(Cur))
        Suspicious |= !GEP->isInBounds();
      Cur = Next;
    }
    if (Suspicious) {
      unsigned Id = L.indexOf(Cur);
      if (Id == ~0u)
        return false;
      if (!published(Pub, Id)) {
        if (!At || !objectStart(Cur) || !dominatesSite(DT, Cur, At))
          return false;
        Pending.push_back(Id);
      }
      if (objectStart(Cur) || mergesObjectStarts(Cur))
        Bases.push_back({Cur, Merge});
    }
    Uses[Cur].push_back(Merge);
    Push(Cur);
  }
  return all_of(Bases, [&](const Incoming &B) {
    return sameIteration(DT, B.first, B.second, Uses);
  });
}

// Whether the object of every address the published PHI/select R can hold is
// published at the site too: through a base PHI next to R, or leaf by leaf.
// With At, publish missing bases. Without At this is a read-only check.
bool mergedLeavesCovered(Value *R, BitVector &Pub, RootLiveness &L,
                         const DominatorTree &DT,
                         const Instruction *At = nullptr) {
  auto *P = dyn_cast<PHINode>(R);
  if (P && findBasePhi(*P, L, &Pub))
    return true;
  SmallVector<unsigned, 4> Pending;
  if (leavesCovered(R, Pub, L, DT, At, Pending)) {
    for (unsigned Id : Pending)
      Pub.set(Id);
    return true;
  }
  if (!At || !P || !managed(P->getType()))
    return false;
  // Loop rotation can leave multiple field PHIs for the same object. Reuse
  // its edge-matched PHI even if a different field needed it at another site.
  PHINode *Base = findBasePhi(*P, L, nullptr);
  if (!Base)
    Base = synthesizeBasePhi(*P, L, DT);
  if (!Base)
    return false;
  unsigned Id = L.indexOf(Base);
  Pub.resize(std::max(Pub.size(), Id + 1));
  Pub.set(Id);
  return true;
}

// Replaces the static ranges of a frame by one alloca that contains them, so the
// frame zeroes and publishes one range instead of one per alloca. The collector
// scans the same bytes plus zeroed padding. Members keep their alignment and
// start at a word, which is what the collector scans. Lifetime markers of the
// members go: they apply to whole allocas only, and a range is scanned during
// the whole activation anyway.
//
// An alloca copied by a struct barrier without AggType stays apart: its type is
// the layout of the copy, see recordCopiedLayout in CJWasmLowerAddrSpace.
void mergeRanges(Function &F, SmallVectorImpl<AllocaInst *> &Ranges) {
  SmallPtrSet<const Value *, 8> Typed;
  for (const Instruction &I : instructions(F))
    if (const auto *II = dyn_cast<IntrinsicInst>(&I);
        II && II->getCalledFunction()->getName().starts_with("llvm.cj.") &&
        !II->getMetadata(LLVMContext::MD_cj_agg))
      for (const Value *Arg : II->args())
        Typed.insert(Arg->stripPointerCasts());
  SmallVector<AllocaInst *, 16> Members, Kept;
  for (AllocaInst *AI : Ranges) {
    if (!Typed.contains(AI))
      Members.push_back(AI);
    else
      Kept.push_back(AI);
  }
  if (Members.size() < 2)
    return;
  const DataLayout &DL = F.getDataLayout();
  Align MaxAlign(DL.getPointerSize(1));
  uint64_t Bytes = 0;
  SmallVector<uint64_t, 16> Offsets;
  for (const AllocaInst *AI : Members) {
    const Align A = std::max(AI->getAlign(), Align(DL.getPointerSize(1)));
    MaxAlign = std::max(MaxAlign, A);
    Offsets.push_back(alignTo(Bytes, A));
    Bytes = Offsets.back() + AI->getAllocationSize(DL)->getFixedValue();
    if (Bytes > MaxRangeBytes)
      return;
  }
  IRBuilder<> B(&*F.getEntryBlock().getFirstInsertionPt());
  AllocaInst *Merged =
      B.CreateAlloca(ArrayType::get(B.getInt8Ty(), Bytes), nullptr, "wasm.root.range");
  Merged->setAlignment(MaxAlign);
  for (auto [AI, Offset] : zip_equal(Members, Offsets)) {
    for (User *U : make_early_inc_range(AI->users()))
      if (auto *II = dyn_cast<IntrinsicInst>(U); II && II->isLifetimeStartOrEnd())
        II->eraseFromParent();
    B.SetInsertPoint(AI);
    Value *Member = B.CreateConstInBoundsGEP1_32(B.getInt8Ty(), Merged, Offset);
    AI->replaceAllUsesWith(Member);
    Member->takeName(AI);
    AI->eraseFromParent();
  }
  Ranges.clear();
  Ranges.push_back(Merged);
  Ranges.append(Kept.begin(), Kept.end());
}

bool hasUnsupportedTransfer(const CallBase &CB) {
  return isa<CallBrInst>(CB) || CB.isInlineAsm() || CB.isMustTailCall() ||
         CB.hasFnAttr(Attribute::ReturnsTwice) ||
         (CB.hasOperandBundles() && siteMayCollect(CB));
}

bool emitFrame(Function &F, Constant *RootTop) {
  Module &M = *F.getParent();
  const DataLayout &DL = M.getDataLayout();
  BasicBlock &Entry = F.getEntryBlock();

  SmallVector<AllocaInst *, 16> Ranges, Dynamic;
  for (Instruction &I : instructions(F)) {
    auto *AI = dyn_cast<AllocaInst>(&I);
    if (!AI || scalarSlot(*AI))
      continue;
    if (AI->getParent() != &Entry || !AI->isStaticAlloca()) {
      Dynamic.push_back(AI);
      continue;
    }
    const TypeSize Size = DL.getTypeAllocSize(AI->getAllocatedType());
    const auto *N = cast<ConstantInt>(AI->getArraySize());
    if (!Size.isScalable() && N->getValue().getActiveBits() <= 32 &&
        Size.getFixedValue() * N->getZExtValue() < DL.getPointerSize(1))
      continue; // too small to hold a reference
    Ranges.push_back(AI);
  }

  SmallVector<BasicBlock *, 32> RPO;
  for (BasicBlock *BB : ReversePostOrderTraversal<Function *>(&F))
    RPO.push_back(BB);
  RootLiveness L;
  L.compute(F, RPO);

  // Publication set of site S = roots still live after S, minus S's own
  // result, plus the roots of all of S's arguments (I-CARG).
  SmallVector<Site, 16> Sites;
  bool AnyPublication = false;
  for (BasicBlock *BB : RPO) {
    BitVector Live = L.LiveOut[BB];
    for (Instruction &I : llvm::reverse(*BB)) {
      if (isa<PHINode>(I))
        break;
      auto *CB = dyn_cast<CallBase>(&I);
      if (CB && siteMayCollect(*CB)) {
        Site S;
        S.Call = CB;
        S.Pub = Live;
        unsigned Def = L.indexOf(CB);
        if (Def != ~0u)
          S.Pub.reset(Def);
        for (Value *Arg : CB->args()) {
          unsigned Id = L.rootIndex(Arg);
          if (Id != ~0u)
            S.Pub.set(Id);
        }
        AnyPublication |= S.Pub.any();
        Sites.push_back(std::move(S));
      }
      unsigned Def = L.indexOf(&I);
      if (Def != ~0u)
        Live.reset(Def);
      for (Value *Op : I.operands()) {
        unsigned Id = L.rootIndex(Op);
        if (Id != ~0u)
          Live.set(Id);
      }
    }
  }
  // A frame is needed iff a collection can happen during this activation and
  // there is something to publish: a non-empty set or a range.
  if (Sites.empty() || (!AnyPublication && Ranges.empty() && Dynamic.empty()))
    return false;

  for (Instruction &I : instructions(F))
    if (auto *CB = dyn_cast<CallBase>(&I))
      if (hasUnsupportedTransfer(*CB)) {
        unsupportedRoot(F, I, "musttail, callbr, inline asm, returns_twice or "
                              "operand bundle in a function with a root frame");
        return false;
      }
  if (!Dynamic.empty()) {
    unsupportedRoot(F, *Dynamic.front(), "dynamic alloca that may hold references");
    return false;
  }
  for (AllocaInst *AI : Ranges) {
    const TypeSize Size = DL.getTypeAllocSize(AI->getAllocatedType());
    const auto *N = cast<ConstantInt>(AI->getArraySize());
    if (Size.isScalable() || N->getValue().getActiveBits() > 32 ||
        (Size.getFixedValue() &&
         N->getZExtValue() > MaxRangeBytes / Size.getFixedValue())) {
      unsupportedRoot(F, *AI, "alloca too large to publish");
      return false;
    }
  }

  // I-INB: publish the dominating object-start base of each merged derived
  // reference that is published at a site but whose base is not.
  DominatorTree DT(F);
  for (Site &S : Sites) {
    for (unsigned Id : S.Pub.set_bits()) {
      Value *V = L.Values[Id];
      if (isa<PHINode>(V) || isa<SelectInst>(V))
        (void)mergedLeavesCovered(V, S.Pub, L, DT, S.Call);
    }
  }

  DenseMap<const Value *, SmallVector<SmallVector<unsigned, 4>, 2>> Leaves;
  size_t Capacity = 0;
  for (Site &S : Sites) {
    for (unsigned Id : S.Pub.set_bits()) {
      Value *V = L.Values[Id];
      auto It = Leaves.find(V);
      if (It == Leaves.end()) {
        SmallVector<unsigned, 4> Path;
        SmallVector<SmallVector<unsigned, 4>, 2> Out;
        if (!managedLeaves(V->getType(), Path, Out)) {
          unsupportedRoot(F, *S.Call, "managed vector live across a call");
          return false;
        }
        It = Leaves.try_emplace(V, std::move(Out)).first;
      }
      if ((isa<PHINode>(V) || isa<SelectInst>(V)) &&
          !mergedLeavesCovered(V, S.Pub, L, DT)) {
        unsupportedRoot(F, *S.Call,
                        Twine("merged derived reference ") + V->getName() +
                            " has a non-inbounds or inttoptr incoming whose "
                            "base is not live (I-INB)");
        return false;
      }
      for (size_t Leaf = 0; Leaf < It->second.size(); ++Leaf)
        S.Slots.push_back(slotKey(Id, Leaf));
    }
    Capacity = std::max(Capacity, S.Slots.size());
  }
  planSlots(RPO, Sites, Capacity);

  mergeRanges(F, Ranges);

  // Static ranges first in the entry block; the frame code follows them.
  {
    Instruction *Top = &*Entry.getFirstInsertionPt();
    for (AllocaInst *AI : Ranges) {
      if (AI != Top)
        AI->moveBefore(Top->getIterator());
      else
        Top = AI->getNextNode();
    }
  }
  Instruction *AfterAllocas = &*Entry.getFirstInsertionPt();
  while (isa<AllocaInst>(AfterAllocas))
    AfterAllocas = AfterAllocas->getNextNode();
  IRBuilder<> B(AfterAllocas);
  auto *Raw = PointerType::getUnqual(F.getContext());
  auto *Ref = PointerType::get(F.getContext(), 1);
  auto *FrameTy = StructType::get(
      Raw, Raw, B.getInt32Ty(), ArrayType::get(Ref, std::max<size_t>(Capacity, 1)));
  AllocaInst *Frame = B.CreateAlloca(FrameTy, nullptr, "wasm.root.frame");
  Value *Desc = ConstantPointerNull::get(Raw);
  if (!Ranges.empty()) {
    auto *RangeTy = StructType::get(Raw, B.getInt32Ty());
    auto *TableTy =
        StructType::get(B.getInt32Ty(), ArrayType::get(RangeTy, Ranges.size()));
    AllocaInst *Table = B.CreateAlloca(TableTy, nullptr, "wasm.root.ranges");
    B.CreateStore(B.getInt32(Ranges.size()), B.CreateStructGEP(TableTy, Table, 0));
    for (size_t I = 0; I < Ranges.size(); ++I) {
      AllocaInst *AI = Ranges[I];
      uint64_t Bytes = DL.getTypeAllocSize(AI->getAllocatedType()) *
                       cast<ConstantInt>(AI->getArraySize())->getZExtValue();
      Value *Start = B.CreateBitCast(AI, Raw);
      // Unwritten stack bytes must not look like references.
      B.CreateMemSet(Start, B.getInt8(0), Bytes, AI->getAlign());
      Value *Slot = B.CreateInBoundsGEP(
          TableTy, Table, {B.getInt32(0), B.getInt32(1), B.getInt32(I)});
      B.CreateStore(Start, B.CreateStructGEP(RangeTy, Slot, 0));
      B.CreateStore(B.getInt32(uint32_t(Bytes)), B.CreateStructGEP(RangeTy, Slot, 1));
    }
    Desc = B.CreateBitCast(Table, Raw);
  }
  // Link: prev = __cj_root_top; __cj_root_top = &frame (I-FRAME).
  Value *Prev = B.CreateLoad(Raw, RootTop, "wasm.root.prev");
  B.CreateStore(Prev, B.CreateStructGEP(FrameTy, Frame, 0));
  B.CreateStore(Desc, B.CreateStructGEP(FrameTy, Frame, 1));
  B.CreateStore(B.getInt32(0), B.CreateStructGEP(FrameTy, Frame, 2));
  B.CreateStore(B.CreateBitCast(Frame, Raw), RootTop);

  for (const Site &S : Sites) {
    B.SetInsertPoint(S.Call);
    for (unsigned Slot : S.Store.set_bits()) {
      Value *V = L.Values[slotRoot(S.Slots[Slot])];
      ArrayRef<unsigned> Path = Leaves.find(V)->second[uint32_t(S.Slots[Slot])];
      Value *Leaf = Path.empty() ? V : B.CreateExtractValue(V, Path);
      Value *Address = B.CreateInBoundsGEP(
          FrameTy, Frame, {B.getInt32(0), B.getInt32(3), B.getInt32(Slot)});
      B.CreateStore(B.CreatePointerBitCastOrAddrSpaceCast(Leaf, Ref), Address);
    }
    if (S.StoreCount)
      B.CreateStore(B.getInt32(S.Slots.size()),
                    B.CreateStructGEP(FrameTy, Frame, 2));
  }
  // The frame escapes through __cj_root_top: no call of this activation may
  // be a tail call.
  for (Instruction &I : instructions(F))
    if (auto *CI = dyn_cast<CallInst>(&I))
      CI->setTailCallKind(CallInst::TCK_None);
  // Unlink before every return. Unwind paths are handled by
  // restoreRootTopAtLandingPads: a caught exception relinks this frame.
  for (BasicBlock &BB : F)
    if (auto *Ret = dyn_cast<ReturnInst>(BB.getTerminator())) {
      B.SetInsertPoint(Ret);
      B.CreateStore(Prev, RootTop);
    }
  return true;
}
} // namespace

// Cross-package extension registry. Native links every package's
// "InnerTypeExtensions" arrays (@ExternalExtensionDefs /
// @NonExternalExtensionDefs) and "OuterTypeExtensions" arrays into CJ metadata
// sections the loader walks (TypeInfo::TraverseOuterExtensionDefs,
// RegisterOuterTypeExtensions). wasm32 has no CJMetadataInfo emitter,
// so the arrays were emitted as unreferenced private data and wasm-ld dropped
// them: an `extend Int64 <: Hashable` from another package was unreachable and
// CJ_MCC_GetMTable trapped. A private explicit-section array is still removed
// by wasm-ld's --gc-sections (llvm.used only marks the symbol NO_STRIP), so the
// module instead registers each array from a constructor; the constructor
// references the arrays, which keeps them live in every linked object.
static const char *const ExtDefsRegisterFn = "CJ_MCC_WasmRegisterExtensionDefs";
static const char *const ExtDefsCtorName = "cj.wasm.register_extension_defs";

static bool registerExtensionDefs(Module &M) {
  if (M.getFunction(ExtDefsCtorName))
    return false; // the pass may run more than once over a module
  SmallVector<GlobalVariable *, 4> Defs;
  for (GlobalVariable &GV : M.globals()) {
    // Inner: a package's own types and generic templates. Outer: extends of
    // types defined elsewhere (std.core's `extend Int64 <: Hashable`), which
    // the native loader adds to the target's MTable at load.
    if (!(GV.isCJInnerTypeExtensions() || GV.isCJOuterTypeExtensions()) ||
        !GV.hasInitializer())
      continue;
    auto *ATy = dyn_cast<ArrayType>(GV.getValueType());
    if (!ATy || !ATy->getElementType()->isPointerTy())
      report_fatal_error(Twine("cj-wasm-roots: extension defs global '") +
                         GV.getName() + "' is not an array of pointers");
    if (ATy->getNumElements() != 0)
      Defs.push_back(&GV);
  }
  if (Defs.empty())
    return false;
  LLVMContext &C = M.getContext();
  Type *I8P = PointerType::getUnqual(C);
  Type *I32 = Type::getInt32Ty(C);
  FunctionCallee Reg = M.getOrInsertFunction(
      ExtDefsRegisterFn,
      FunctionType::get(Type::getVoidTy(C), {I8P, I32}, false));
  Function *Ctor =
      Function::Create(FunctionType::get(Type::getVoidTy(C), false),
                       GlobalValue::InternalLinkage, ExtDefsCtorName, M);
  Ctor->addFnAttr(DoneAttr); // no managed values: nothing to publish
  IRBuilder<> B(BasicBlock::Create(C, "entry", Ctor));
  for (GlobalVariable *GV : Defs) {
    uint64_t N = cast<ArrayType>(GV->getValueType())->getNumElements();
    B.CreateCall(Reg, {B.CreatePointerCast(GV, I8P), ConstantInt::get(I32, N)});
  }
  B.CreateRetVoid();
  appendToGlobalCtors(M, Ctor, /*Priority=*/65535);
  return true;
}

// I-FRAME under unwind (wasm EH, M1): a throw leaves the frames of every
// unwound callee linked on __cj_root_top, so at each landingpad (the
// catch_all entry after wasm lowering) __cj_root_top is reset to this
// activation's own frame, or to the value it had on entry when the function
// links no frame. The store precedes every may-collect call of the handler.
static bool restoreRootTopAtLandingPads(Function &F, Constant *RootTop) {
  SmallVector<LandingPadInst *, 8> Pads;
  for (BasicBlock &BB : F)
    if (LandingPadInst *LP = BB.getLandingPadInst())
      Pads.push_back(LP);
  if (Pads.empty())
    return false;
  BasicBlock &Entry = F.getEntryBlock();
  Value *Own = nullptr;
  for (Instruction &I : Entry)
    if (auto *AI = dyn_cast<AllocaInst>(&I))
      if (AI->getName() == "wasm.root.frame") {
        Own = AI;
        break;
      }
  Type *Raw = PointerType::getUnqual(F.getContext());
  if (Own) {
    IRBuilder<> B(cast<AllocaInst>(Own)->getNextNode());
    Own = B.CreateBitCast(Own, Raw, "wasm.root.own");
  } else {
    Instruction *AfterAllocas = &*Entry.getFirstInsertionPt();
    while (isa<AllocaInst>(AfterAllocas))
      AfterAllocas = AfterAllocas->getNextNode();
    IRBuilder<> B(AfterAllocas);
    Own = B.CreateLoad(Raw, RootTop, "wasm.root.entry");
  }
  if (auto *OI = dyn_cast<Instruction>(Own)) {
    // The own-frame value must be defined before the frame is linked and
    // dominate every pad: keep it in the entry block right after its source.
    (void)OI;
  }
  for (LandingPadInst *LP : Pads) {
    IRBuilder<> B(&*LP->getParent()->getFirstInsertionPt());
    B.CreateStore(Own, RootTop);
  }
  return true;
}

// JSPI fiber stack lower-bound checks (runtime/src/wasm/JSPI.md):
// Reject subtraction underflow and a proposed SP below cjw_jspi_stack_limit() +
// FiberStackHeadroom before writing any frame slot (including shadow frames,
// over-aligned frames, red-zone leaf frames, and dynamic allocas).
static bool moduleHasStackSwitching(const Module &M) {
  Metadata *Flag = M.getModuleFlag("cj.wasm.stack_switching");
  if (!Flag)
    return false;
  if (auto *CM = dyn_cast<ConstantAsMetadata>(Flag))
    if (auto *CI = dyn_cast<ConstantInt>(CM->getValue()))
      return !CI->isZero();
  return false;
}

static bool emitFiberStackChecks(Function &F) {
  Module &M = *F.getParent();
  LLVMContext &C = M.getContext();
  const DataLayout &DL = M.getDataLayout();
  Type *I32 = Type::getInt32Ty(C);
  Type *PtrTy = PointerType::getUnqual(C);

  // Collect static entry-block allocas and dynamic allocas before mutating CFG.
  uint64_t StaticBytes = 0;
  uint64_t MaxAlign = 16;
  bool HasStaticFrame = false;
  for (Argument &A : F.args())
    if (A.hasByValAttr()) {
      HasStaticFrame = true;
      Type *ByValTy = A.getParamByValType();
      if (ByValTy) {
        uint64_t Al = std::max<uint64_t>(
            16, std::max<uint64_t>(A.getParamAlign().valueOrOne().value(),
                                   DL.getABITypeAlign(ByValTy).value()));
        MaxAlign = std::max(MaxAlign, Al);
        StaticBytes = alignTo(StaticBytes, Al);
        uint64_t Sz = DL.getTypeAllocSize(ByValTy).getKnownMinValue();
        StaticBytes = (StaticBytes > UINT64_MAX - Sz) ? UINT64_MAX : StaticBytes + Sz;
      }
    }

  SmallVector<AllocaInst *, 4> DynamicAllocas;
  SmallVector<AllocaInst *, 8> StaticAllocasToHoist;
  BasicBlock &Entry = F.getEntryBlock();
  Instruction *FirstNonAlloca = nullptr;
  for (Instruction &I : Entry) {
    if (auto *AI = dyn_cast<AllocaInst>(&I)) {
      if (AI->isStaticAlloca()) {
        HasStaticFrame = true;
        if (FirstNonAlloca)
          StaticAllocasToHoist.push_back(AI);
        uint64_t Count = cast<ConstantInt>(AI->getArraySize())->getZExtValue();
        uint64_t ElemSz = DL.getTypeAllocSize(AI->getAllocatedType()).getKnownMinValue();
        uint64_t Al = std::max<uint64_t>(
            AI->getAlign().value(), DL.getABITypeAlign(AI->getAllocatedType()).value());
        MaxAlign = std::max(MaxAlign, Al);
        StaticBytes = alignTo(StaticBytes, Al);
        if (Count != 0 && ElemSz > UINT64_MAX / Count) {
          StaticBytes = UINT64_MAX;
        } else {
          uint64_t Sz = Count * ElemSz;
          StaticBytes = (StaticBytes > UINT64_MAX - Sz) ? UINT64_MAX : StaticBytes + Sz;
        }
        continue;
      }
    }
    if (!FirstNonAlloca)
      FirstNonAlloca = &I;
  }
  for (BasicBlock &BB : F)
    for (Instruction &I : BB)
      if (auto *AI = dyn_cast<AllocaInst>(&I); AI && !AI->isStaticAlloca())
        DynamicAllocas.push_back(AI);

  if (!HasStaticFrame && DynamicAllocas.empty())
    return false;

  FunctionCallee LimitFn =
      M.getOrInsertFunction("cjw_jspi_stack_limit", FunctionType::get(I32, false));
  Function *StackSaveFn = Intrinsic::getOrInsertDeclaration(&M, Intrinsic::stacksave, {PtrTy});
  Function *TrapFn = Intrinsic::getOrInsertDeclaration(&M, Intrinsic::trap);
  constexpr uint32_t UsableSpan = FiberStackBytes - FiberStackHeadroom;

  // Part A: Static frame bound check in entry block, before the first write.
  if (HasStaticFrame && FirstNonAlloca) {
    for (AllocaInst *AI : StaticAllocasToHoist)
      AI->moveBefore(FirstNonAlloca->getIterator());
    BasicBlock *OkBB = Entry.splitBasicBlock(FirstNonAlloca, "wasm.stack.ok");
    Entry.getTerminator()->eraseFromParent();
    auto *TrapBB = BasicBlock::Create(C, "wasm.stack.overflow", &F, OkBB);

    IRBuilder<> B(&Entry);
    Value *Limit = B.CreateCall(LimitFn);
    Value *Active = B.CreateICmpNE(Limit, ConstantInt::get(I32, 0));
    Value *Bad = nullptr;
    uint64_t Conservative = StaticBytes;
    if (Conservative <= UINT64_MAX - MaxAlign - 256)
      Conservative += MaxAlign + 256;
    else
      Conservative = UINT64_MAX;
    if (Conservative >= UsableSpan) {
      // Static frame alone cannot fit in the 1 MiB fiber stack.
      Bad = Active;
    } else {
      Value *SP = B.CreatePtrToInt(B.CreateCall(StackSaveFn), I32);
      Value *Low = B.CreateAdd(Limit, ConstantInt::get(I32, FiberStackHeadroom));
      Value *Diff = B.CreateSub(SP, Low);
      Value *OOB = B.CreateICmpUGT(Diff, ConstantInt::get(I32, UsableSpan));
      Bad = B.CreateAnd(Active, OOB);
    }
    B.CreateCondBr(Bad, TrapBB, OkBB);

    B.SetInsertPoint(TrapBB);
    B.CreateCall(TrapFn);
    B.CreateUnreachable();
  }

  // Part B: Dynamic alloca check before SP adjustment or any write.
  if (!DynamicAllocas.empty()) {
    Function *UMulOv =
        Intrinsic::getOrInsertDeclaration(&M, Intrinsic::umul_with_overflow, {I32});
    Function *UAddOv =
        Intrinsic::getOrInsertDeclaration(&M, Intrinsic::uadd_with_overflow, {I32});
    Function *USubOv =
        Intrinsic::getOrInsertDeclaration(&M, Intrinsic::usub_with_overflow, {I32});
    for (AllocaInst *AI : DynamicAllocas) {
      BasicBlock *OrigBB = AI->getParent();
      BasicBlock *OkBB = OrigBB->splitBasicBlock(AI, "wasm.dyn.ok");
      OrigBB->getTerminator()->eraseFromParent();
      auto *CheckBB = BasicBlock::Create(C, "wasm.dyn.check", &F, OkBB);
      auto *TrapBB = BasicBlock::Create(C, "wasm.dyn.overflow", &F, OkBB);

      IRBuilder<> B(OrigBB);
      Value *Limit = B.CreateCall(LimitFn);
      B.CreateCondBr(B.CreateICmpEQ(Limit, ConstantInt::get(I32, 0)), OkBB, CheckBB);

      B.SetInsertPoint(CheckBB);
      Value *CountVal = AI->getArraySize();
      Value *Overflow = ConstantInt::getFalse(C);
      Value *Count32 = nullptr;
      unsigned CountBits = CountVal->getType()->getIntegerBitWidth();
      if (CountBits > 32) {
        Value *High = B.CreateLShr(CountVal, ConstantInt::get(CountVal->getType(), 32));
        Overflow = B.CreateICmpNE(High, ConstantInt::get(CountVal->getType(), 0));
        Count32 = B.CreateTrunc(CountVal, I32);
      } else if (CountBits < 32) {
        Count32 = B.CreateZExt(CountVal, I32);
      } else {
        Count32 = CountVal;
      }

      uint64_t ElemSz = DL.getTypeAllocSize(AI->getAllocatedType()).getKnownMinValue();
      uint64_t AlignVal = std::max<uint64_t>(
          16, std::max<uint64_t>(AI->getAlign().value(),
                                 DL.getABITypeAlign(AI->getAllocatedType()).value()));
      Value *AlignedBytes = ConstantInt::get(I32, 0);
      if (ElemSz > UINT32_MAX || AlignVal >= FiberStackBytes) {
        Overflow = ConstantInt::getTrue(C);
      } else {
        Value *MulRes = B.CreateCall(UMulOv, {Count32, ConstantInt::get(I32, ElemSz)});
        Value *Bytes = B.CreateExtractValue(MulRes, 0);
        Overflow = B.CreateOr(Overflow, B.CreateExtractValue(MulRes, 1));
        Value *AddRes = B.CreateCall(UAddOv, {Bytes, ConstantInt::get(I32, 15)});
        Value *Padded = B.CreateExtractValue(AddRes, 0);
        Overflow = B.CreateOr(Overflow, B.CreateExtractValue(AddRes, 1));
        AlignedBytes = B.CreateAnd(Padded, ConstantInt::get(I32, ~15u));
      }

      Value *SP = B.CreatePtrToInt(B.CreateCall(StackSaveFn), I32);
      Value *SubRes = B.CreateCall(USubOv, {SP, AlignedBytes});
      Value *Proposed = B.CreateExtractValue(SubRes, 0);
      Overflow = B.CreateOr(Overflow, B.CreateExtractValue(SubRes, 1));
      if (AlignVal > 16 && AlignVal < FiberStackBytes) {
        Proposed = B.CreateAnd(Proposed, ConstantInt::get(I32, ~uint32_t(AlignVal - 1)));
      }
      Value *Low = B.CreateAdd(Limit, ConstantInt::get(I32, FiberStackHeadroom));
      Value *Diff = B.CreateSub(Proposed, Low);
      Value *OOB = B.CreateICmpUGT(Diff, ConstantInt::get(I32, UsableSpan));
      Value *Bad = B.CreateOr(Overflow, OOB);
      B.CreateCondBr(Bad, TrapBB, OkBB);

      B.SetInsertPoint(TrapBB);
      B.CreateCall(TrapFn);
      B.CreateUnreachable();
    }
  }
  return true;
}

PreservedAnalyses CJWasmRootsPass::run(Module &M, ModuleAnalysisManager &) {
  const Triple T(M.getTargetTriple());
  if (T.getArch() != Triple::wasm32 ||
      (!T.isOSWASI() && T.getOS() != Triple::UnknownOS))
    return PreservedAnalyses::all();
  const bool StackSwitching = moduleHasStackSwitching(M);
  Constant *RootTop = nullptr;
  bool Changed = registerExtensionDefs(M);
  for (Function &F : M) {
    if (F.isDeclaration() || F.hasFnAttribute(DoneAttr))
      continue;
    if (F.hasFnAttribute(FramelessAttr)) {
      F.addFnAttr(DoneAttr);
      Changed = true;
      continue;
    }
    if (!RootTop)
      RootTop = M.getOrInsertGlobal(
          "__cj_root_top", PointerType::getUnqual(M.getContext()));
    emitFrame(F, RootTop);
    restoreRootTopAtLandingPads(F, RootTop);
    if (StackSwitching)
      emitFiberStackChecks(F);
    F.addFnAttr(DoneAttr);
    Changed = true;
  }
  // A linked runtime may already define a typed root top, and its users may
  // already have frames. The backend strips TLS for single-threaded modules.
  if (auto *GV = M.getNamedGlobal("__cj_root_top")) {
    if (GV->getThreadLocalMode() != GlobalValue::LocalExecTLSModel) {
      GV->setThreadLocalMode(GlobalValue::LocalExecTLSModel);
      Changed = true;
    }
  }
  return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
}
