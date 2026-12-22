//===- CJScalarizeGCPtrVectors.cpp - Expose managed pointer lanes --------===//
//
// Vectorizers can pack adjacent reference loads and stores. The Cangjie GC
// ABI describes individual roots, so keep each managed lane in scalar SSA
// from its definition through every use, including across loop backedges.
//
//===----------------------------------------------------------------------===//

#include "cjcj/Transforms/Scalar/CJScalarizeGCPtrVectors.h"
#include "cjcj/CJSupport.h"
#include "llvm/ADT/DenseMap.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/SafepointIRVerifier.h"
#include "llvm/IR/ValueHandle.h"
#include "llvm/Support/ErrorHandling.h"

using namespace llvm;

namespace {
bool isGCVector(Type *Ty) {
  return Ty->isVectorTy() && isGCPointerType(Ty->getScalarType());
}

[[noreturn]] void unsupported(Function &F, StringRef What) {
  report_fatal_error("cj-scalarize-gc-vectors: unsupported GC pointer vector " +
                     What + " in " + F.getName());
}

// Opaque pointers let us preserve the alloca's address, alignment, lifetime
// markers and all its users. The stack map builder enumerates struct fields.
// Include tail padding for e.g. <3 x ptr> and preserve the stride of arrays.
void lowerAlloca(AllocaInst &AI, const DataLayout &DL) {
  auto *VT = dyn_cast<FixedVectorType>(AI.getAllocatedType());
  auto *Count = dyn_cast<ConstantInt>(AI.getArraySize());
  if (!VT || !AI.isStaticAlloca() || !Count || !Count->getValue().isIntN(32))
    unsupported(*AI.getFunction(), "alloca");
  Type *Ptr = VT->getElementType();
  SmallVector<Type *> Fields(VT->getNumElements(), Ptr);
  uint64_t Size = DL.getTypeAllocSize(VT);
  uint64_t Bytes = DL.getPointerSize(1) * uint64_t(VT->getNumElements());
  if (Bytes < Size)
    Fields.push_back(
        ArrayType::get(Type::getInt8Ty(AI.getContext()), Size - Bytes));
  auto *Layout = StructType::get(AI.getContext(), Fields, /*isPacked=*/true);
  if (DL.getTypeAllocSize(Layout) != Size)
    unsupported(*AI.getFunction(), "alloca layout");
  if (AI.isArrayAllocation()) {
    Layout = StructType::get(AI.getContext(),
                             {ArrayType::get(Layout, Count->getZExtValue())},
                             /*isPacked=*/true);
    AI.setOperand(0, ConstantInt::get(Count->getType(), 1));
  }
  AI.setAllocatedType(Layout);
}

// A vector TBAA tag describes the original access and may have an invalid
// offset or width for a subaccess. Only propagate lane-independent metadata.
template <typename MemInst>
void copyMemoryProperties(MemInst &To, const MemInst &From, uint64_t Offset) {
  To.setAlignment(commonAlignment(From.getAlign(), Offset));
  To.setVolatile(From.isVolatile());
  To.setAtomic(From.getOrdering(), From.getSyncScopeID());
  To.copyMetadata(From,
                  {LLVMContext::MD_alias_scope, LLVMContext::MD_noalias,
                   LLVMContext::MD_access_group, LLVMContext::MD_nontemporal,
                   LLVMContext::MD_invariant_load, LLVMContext::MD_noundef});
}

class Scalarizer {
  const DataLayout &DL;
  using Lanes = SmallVector<Value *, 4>;
  DenseMap<Value *, Lanes> Parts;
  SmallVector<PHINode *> Phis;
  // A scalar replacement may itself be another old extractelement. Defer
  // RAUW until all lanes (including PHI inputs) have become real IR uses.
  SmallVector<std::pair<Instruction *, WeakTrackingVH>> Replacements;

  Value *lane(IRBuilder<> &B, Value *V, unsigned N) {
    if (!V->getType()->isVectorTy())
      return V;
    if (auto *C = dyn_cast<Constant>(V))
      return ConstantExpr::getExtractElement(C, B.getInt32(N));
    if (!isGCVector(V->getType()))
      return B.CreateExtractElement(V, N);
    return Parts.find(V)->second[N];
  }

  // Indices are unsigned and may be narrower than the vector length.
  Value *index(IRBuilder<> &B, Value *Idx) {
    return B.CreateZExtOrBitCast(
        Idx, B.getIntNTy(std::max(32u, Idx->getType()->getIntegerBitWidth())));
  }

  Value *extract(IRBuilder<> &B, ExtractElementInst &E, unsigned Width) {
    Value *Idx = index(B, E.getIndexOperand());
    Value *Result = PoisonValue::get(E.getType());
    if (auto *C = dyn_cast<ConstantInt>(Idx)) {
      uint64_t N = C->getLimitedValue();
      return N < Width ? lane(B, E.getVectorOperand(), N) : Result;
    }
    for (unsigned N = 0; N < Width; ++N) {
      Value *Match = B.CreateICmpEQ(Idx, ConstantInt::get(Idx->getType(), N));
      Result = B.CreateSelect(Match, lane(B, E.getVectorOperand(), N), Result);
    }
    return Result;
  }

  Value *laneAddress(IRBuilder<> &B, Value *Addr, uint64_t Offset) {
    if (!Offset)
      return Addr;
    return B.CreatePtrAdd(
        Addr, ConstantInt::get(DL.getIndexType(Addr->getType()), Offset));
  }

  Value *lowerLane(IRBuilder<> &B, Instruction &I, unsigned N) {
    auto Op = [&](unsigned K) { return lane(B, I.getOperand(K), N); };
    Type *Ty = I.getType()->getScalarType();
    if (auto *L = dyn_cast<LoadInst>(&I)) {
      uint64_t Offset = N * uint64_t(DL.getPointerSize(1));
      Value *Addr = laneAddress(B, L->getPointerOperand(), Offset);
      auto *Load = B.CreateLoad(Ty, Addr, L->getName() + ".lane");
      copyMemoryProperties(*Load, *L, Offset);
      return Load;
    }
    if (auto *S = dyn_cast<StoreInst>(&I)) {
      uint64_t Offset = N * uint64_t(DL.getPointerSize(1));
      Value *Addr = laneAddress(B, S->getPointerOperand(), Offset);
      auto *Store = B.CreateStore(Op(0), Addr);
      copyMemoryProperties(*Store, *S, Offset);
      return nullptr;
    }
    if (isa<SelectInst>(I))
      return B.CreateSelect(Op(0), Op(1), Op(2));
    if (isa<FreezeInst>(I))
      return B.CreateFreeze(Op(0));
    if (auto *Shuffle = dyn_cast<ShuffleVectorInst>(&I)) {
      int Mask = Shuffle->getMaskValue(N);
      if (Mask < 0)
        return PoisonValue::get(Ty);
      unsigned W =
          cast<FixedVectorType>(I.getOperand(0)->getType())->getNumElements();
      return lane(B, I.getOperand(Mask / W), Mask % W);
    }
    if (auto *Cast = dyn_cast<CastInst>(&I))
      return B.CreateCast(Cast->getOpcode(), Op(0), Ty);
    if (auto *GEP = dyn_cast<GetElementPtrInst>(&I)) {
      SmallVector<Value *> Indices;
      for (Value *Idx : GEP->indices())
        Indices.push_back(lane(B, Idx, N));
      return B.CreateGEP(GEP->getSourceElementType(), Op(0), Indices, "",
                         GEP->getNoWrapFlags());
    }
    if (auto *Cmp = dyn_cast<ICmpInst>(&I))
      return B.CreateICmp(Cmp->getPredicate(), Op(0), Op(1));
    unsupported(*I.getFunction(), I.getOpcodeName());
  }

  void lower(Instruction &I) {
    IRBuilder<> B(&I);
    bool Managed = isGCVector(I.getType());
    Type *VT = Managed ? I.getType() : I.getOperand(0)->getType();
    auto *Fixed = dyn_cast<FixedVectorType>(VT);
    if (!Fixed)
      unsupported(*I.getFunction(), I.getOpcodeName());
    unsigned Width = Fixed->getNumElements();
    if (auto *E = dyn_cast<ExtractElementInst>(&I)) {
      Replacements.emplace_back(E, extract(B, *E, Width));
      return;
    }
    if (isa<InsertElementInst>(I)) {
      Value *Idx = index(B, I.getOperand(2));
      Lanes &Values = Parts[&I];
      if (auto *C = dyn_cast<ConstantInt>(Idx)) {
        uint64_t K = C->getLimitedValue();
        if (K >= Width) {
          Values.assign(Width, PoisonValue::get(Fixed->getElementType()));
          return;
        }
        for (unsigned N = 0; N < Width; ++N)
          Values.push_back(N == K ? I.getOperand(1)
                                  : lane(B, I.getOperand(0), N));
        return;
      }
      // An out-of-bounds insert poisons the entire result.
      Value *Valid =
          B.CreateICmpULT(Idx, ConstantInt::get(Idx->getType(), Width));
      for (unsigned N = 0; N < Width; ++N) {
        Value *Match = B.CreateICmpEQ(Idx, ConstantInt::get(Idx->getType(), N));
        Value *Elt =
            B.CreateSelect(Match, I.getOperand(1), lane(B, I.getOperand(0), N));
        Values.push_back(
            B.CreateSelect(Valid, Elt, PoisonValue::get(Elt->getType())));
      }
      return;
    }
    Lanes Values;
    for (unsigned N = 0; N < Width; ++N)
      Values.push_back(lowerLane(B, I, N));
    if (Managed)
      Parts[&I] = std::move(Values);
    else if (!I.getType()->isVoidTy()) {
      // A bitcast from a one-lane vector can return the scalar pointer.
      if (!I.getType()->isVectorTy()) {
        if (Width != 1 || I.getType() != Values[0]->getType())
          unsupported(*I.getFunction(), I.getOpcodeName());
        Replacements.emplace_back(&I, Values[0]);
        return;
      }
      // Reassemble only non-managed results (icmp, ptrtoint, AS0 casts).
      Value *Result = PoisonValue::get(I.getType());
      for (unsigned N = 0; N < Width; ++N)
        Result = B.CreateInsertElement(Result, Values[N], N);
      Replacements.emplace_back(&I, Result);
    }
  }

public:
  explicit Scalarizer(const DataLayout &DL) : DL(DL) {}

  bool run(Function &F) {
    if (isGCVector(F.getReturnType()) ||
        llvm::any_of(F.args(),
                     [](Argument &A) { return isGCVector(A.getType()); }))
      unsupported(F, "function ABI");

    SmallVector<Instruction *> Work;
    bool Changed = false;
    for (Instruction &I : instructions(F)) {
      if (auto *AI = dyn_cast<AllocaInst>(&I)) {
        if (containsGCVector(AI->getAllocatedType())) {
          if (!AI->getAllocatedType()->isVectorTy())
            report_fatal_error("cj-scalarize-gc-vectors: unsupported aggregate "
                               "alloca containing GC pointer vector in " +
                               F.getName());
          lowerAlloca(*AI, DL);
          Changed = true;
        }
        continue;
      }
      if (!isGCVector(I.getType()) && !llvm::any_of(I.operands(), [](Value *V) {
            return isGCVector(V->getType());
          }))
        continue;
      if (isa<CallBase>(I))
        unsupported(F, I.getOpcodeName());
      if (auto *Phi = dyn_cast<PHINode>(&I)) {
        Phis.push_back(Phi);
        continue;
      }
      Work.push_back(&I);
    }
    if (Work.empty() && Phis.empty())
      return Changed;

    // Start before any leading debug records (LLVM RemoveDIs). Break all
    // loop cycles before visiting definitions in dependency order.
    for (PHINode *Phi : Phis) {
      auto *VT = dyn_cast<FixedVectorType>(Phi->getType());
      if (!VT)
        unsupported(F, "scalable PHI");
      IRBuilder<> B(Phi->getParent(), Phi->getParent()->begin());
      B.SetCurrentDebugLocation(Phi->getDebugLoc());
      Lanes &Values = Parts[Phi];
      for (unsigned N = 0; N < VT->getNumElements(); ++N)
        Values.push_back(B.CreatePHI(VT->getElementType(),
                                     Phi->getNumIncomingValues(),
                                     Phi->getName() + ".lane"));
    }

    // Count edges, not distinct producers: a shuffle may use its source twice.
    // This also handles unsorted blocks without recursive SSA traversal.
    DenseMap<Instruction *, unsigned> Pending;
    SmallVector<Instruction *> Ready, Dead;
    for (Instruction *I : Work) {
      unsigned Count = llvm::count_if(I->operands(), [](Value *V) {
        return isGCVector(V->getType()) && !isa<Constant, PHINode>(V);
      });
      if (Count)
        Pending[I] = Count;
      else
        Ready.push_back(I);
    }
    while (!Ready.empty()) {
      Instruction *I = Ready.pop_back_val();
      lower(*I);
      Dead.push_back(I);
      if (isGCVector(I->getType()))
        for (User *U : I->users())
          if (!isa<PHINode>(U) && --Pending[cast<Instruction>(U)] == 0)
            Ready.push_back(cast<Instruction>(U));
    }
    if (Dead.size() != Work.size())
      unsupported(F, "non-PHI cycle");

    for (PHINode *Phi : Phis) {
      IRBuilder<> B(Phi->getContext());
      for (unsigned K = 0; K < Phi->getNumIncomingValues(); ++K)
        for (auto [N, V] : llvm::enumerate(Parts[Phi]))
          cast<PHINode>(V)->addIncoming(lane(B, Phi->getIncomingValue(K), N),
                                        Phi->getIncomingBlock(K));
    }
    for (auto &[I, Replacement] : Replacements) {
      // In unreachable code, a cycle can collapse to a self-reference
      // either immediately or as WeakTrackingVH follows earlier replacements.
      Value *New = Replacement;
      if (New == I)
        New = PoisonValue::get(I->getType());
      I->replaceAllUsesWith(New);
    }
    for (PHINode *Phi : Phis)
      Phi->dropAllReferences();
    for (Instruction *I : llvm::reverse(Dead))
      I->eraseFromParent();
    for (PHINode *Phi : Phis)
      Phi->eraseFromParent();
    return true;
  }
};
} // namespace

PreservedAnalyses CJScalarizeGCPtrVectors::run(Module &M,
                                               ModuleAnalysisManager &) const {
  bool Changed = false;
  for (Function &F : M)
    if (!F.isDeclaration() && F.hasCangjieGC())
      Changed |= Scalarizer(M.getDataLayout()).run(F);
  return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
}
