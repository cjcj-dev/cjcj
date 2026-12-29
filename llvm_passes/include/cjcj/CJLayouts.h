#ifndef CJCJ_LAYOUTS_H
#define CJCJ_LAYOUTS_H

#include "llvm/IR/DerivedTypes.h"

namespace llvm {
// IRMover may retain either name for isomorphic types. These predicates
// describe storage only. Allocation kind and provenance need separate proof.
inline ArrayType *getCJArrayTail(const Type *Ty) {
  auto *ST = dyn_cast_or_null<StructType>(Ty);
  if (!ST || ST->isOpaque() || ST->isPacked() || !ST->isSized() ||
      ST->getNumElements() != 2)
    return nullptr;
  auto *Header = dyn_cast<StructType>(ST->getElementType(0));
  auto *Tail = dyn_cast<ArrayType>(ST->getElementType(1));
  if (!Header || Header->isPacked() || !Tail)
    return nullptr;
  // Current length-only payload, plus legacy header + length views.
  if (Header->getNumElements() == 1 &&
      Header->getElementType(0)->isIntegerTy(64))
    return Tail;
  if (Header->getNumElements() != 2)
    return nullptr;
  Type *First = Header->getElementType(0);
  Type *Length = Header->getElementType(1);
  if ((First->isIntegerTy(64) && Length->isIntegerTy(64)) ||
      (First->isPointerTy() && First->getPointerAddressSpace() == 0 &&
       (Length->isIntegerTy(32) || Length->isIntegerTy(64))))
    return Tail;
  return nullptr;
}

inline Type *getCJArrayElementType(const Type *Ty) {
  auto *Tail = getCJArrayTail(Ty);
  return Tail && Tail->getNumElements() == 0 ? Tail->getElementType() : nullptr;
}

inline bool isCJViewLayout(const StructType *ST, unsigned IndexBits) {
  return ST && !ST->isOpaque() && !ST->isPacked() && ST->getNumElements() == 3 &&
         ST->getElementType(0) == PointerType::get(ST->getContext(), 1) &&
         ST->getElementType(1)->isIntegerTy(IndexBits) &&
         ST->getElementType(2)->isIntegerTy(IndexBits);
}
} // namespace llvm

#endif
