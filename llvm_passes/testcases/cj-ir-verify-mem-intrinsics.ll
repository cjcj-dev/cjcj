; RUN: not opt -passes=cj-ir-verify -disable-output %s 2>&1 | FileCheck %s
; RUN: not opt -passes='cj-ir-verify<pre-statepoint>' -disable-output %s 2>&1 | FileCheck %s --check-prefixes=CHECK,PRE

; Invariant B.

%Node = type { i64, ptr addrspace(1), i64 }

declare void @llvm.memset.p1.i64(ptr addrspace(1), i8, i64, i1)
declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
declare void @llvm.memcpy.p1.p1.i64(ptr addrspace(1), ptr addrspace(1), i64, i1)

; CHECK: cj-ir-verify: invariant B (unbarriered-memory-intrinsic) violated in function 'clear_field': memset clears a managed reference without a write barrier
; CHECK-NEXT: call void @llvm.memset.p1.i64
define void @clear_field(ptr addrspace(1) %obj) gc "cangjie" {
  %slot = getelementptr inbounds %Node, ptr addrspace(1) %obj, i64 0, i32 1
  call void @llvm.memset.p1.i64(ptr addrspace(1) %slot, i8 0, i64 8, i1 false)
  ret void
}

; The slot type is gone, but the load goes through a barrier.
; CHECK: violated in function 'clear_untyped': memset clears a managed reference without a write barrier
define ptr addrspace(1) @clear_untyped(ptr addrspace(1) %obj) gc "cangjie" {
  %slot = getelementptr i8, ptr addrspace(1) %obj, i64 16
  %old = load ptr addrspace(1), ptr addrspace(1) %slot
  %range = getelementptr i8, ptr addrspace(1) %obj, i64 8
  call void @llvm.memset.p1.i64(ptr addrspace(1) %range, i8 0, i64 16, i1 false)
  ret ptr addrspace(1) %old
}

; The reference of element 1, reached through an array.
; CHECK: violated in function 'clear_element': memset clears a managed reference without a write barrier
define void @clear_element(ptr addrspace(1) %obj) gc "cangjie" {
  %elems = getelementptr inbounds { i64, [4 x { i64, ptr addrspace(1) }] }, ptr addrspace(1) %obj, i64 0, i32 1
  %slot = getelementptr inbounds i8, ptr addrspace(1) %elems, i64 24
  call void @llvm.memset.p1.i64(ptr addrspace(1) %slot, i8 0, i64 8, i1 false)
  ret void
}

; CHECK: violated in function 'forge': memset forges a managed reference
define void @forge() gc "cangjie" {
  %slot = alloca %Node
  %ref = getelementptr inbounds %Node, ptr %slot, i64 0, i32 1
  call void @llvm.memset.p0.i64(ptr %ref, i8 -1, i64 8, i1 false)
  ret void
}

; cj-barrier-opt emits plain copies, so only the earlier stage rejects them.
; PRE: violated in function 'copy_field': copy overwrites a managed reference without a write barrier
; PRE-NEXT: call void @llvm.memcpy.p1.p1.i64
define void @copy_field(ptr addrspace(1) %dst, ptr addrspace(1) %src) gc "cangjie" {
  %slot = getelementptr inbounds %Node, ptr addrspace(1) %dst, i64 0, i32 1
  call void @llvm.memcpy.p1.p1.i64(ptr addrspace(1) %slot, ptr addrspace(1) %src, i64 8, i1 false)
  ret void
}
; CHECK: cj-ir-verify: {{[45]}} invariant violation(s) in module
