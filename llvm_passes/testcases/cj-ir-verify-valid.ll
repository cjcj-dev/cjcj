; RUN: opt -passes=cj-ir-verify -disable-output %s 2>&1 | count 0
; RUN: opt -passes='cj-ir-verify<pre-statepoint>' -disable-output %s 2>&1 | count 0
; RUN: opt -passes='cj-rewrite-statepoint,cj-ir-verify<post-statepoint>' -disable-output %s 2>&1 | count 0
; RUN: opt -cj-ir-verify-pipeline -passes='cangjie-o2' -disable-output %s 2>&1 | count 0
; RUN: env CJCJ_VERIFY_IR=1 opt -passes='cangjie-o0' -disable-output %s 2>&1 | count 0

; Shapes that real modules contain and that no invariant may reject.

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%Node = type { i64, ptr addrspace(1), i64 }
%ScalarFirst = type { i64, [4 x { i64, ptr addrspace(1) }] }
%RefFirst = type { i64, [4 x { ptr addrspace(1), i64 }] }

declare void @collect() gc "cangjie"
declare void @fill(ptr sret(i8) readnone) gc "cangjie"
declare void @llvm.memset.p1.i64(ptr addrspace(1), i8, i64, i1)
declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)

; A typed store of a reference is lowered to a barrier.
define ptr addrspace(1) @typed_store(ptr addrspace(1) %obj, ptr addrspace(1) %v) gc "cangjie" {
  %slot = getelementptr inbounds %Node, ptr addrspace(1) %obj, i64 0, i32 1
  store ptr addrspace(1) %v, ptr addrspace(1) %slot
  call void @collect()
  ret ptr addrspace(1) %obj
}

; The start and length fields of an array hold no reference.
define void @clear_scalars(ptr addrspace(1) %obj) gc "cangjie" {
  %fields = getelementptr i8, ptr addrspace(1) %obj, i64 16
  call void @llvm.memset.p1.i64(ptr addrspace(1) %fields, i8 0, i64 16, i1 false)
  call void @collect()
  ret void
}

; Only the i64 field of element 1 is cleared, not the reference beside it.
define void @clear_scalar_before_ref(ptr addrspace(1) %obj) gc "cangjie" {
  %elems = getelementptr inbounds %ScalarFirst, ptr addrspace(1) %obj, i64 0, i32 1
  %field = getelementptr inbounds i8, ptr addrspace(1) %elems, i64 16
  call void @llvm.memset.p1.i64(ptr addrspace(1) %field, i8 0, i64 8, i1 false)
  ret void
}

define void @clear_scalar_after_ref(ptr addrspace(1) %obj) gc "cangjie" {
  %elems = getelementptr inbounds %RefFirst, ptr addrspace(1) %obj, i64 0, i32 1
  %field = getelementptr inbounds i8, ptr addrspace(1) %elems, i64 24
  call void @llvm.memset.p1.i64(ptr addrspace(1) %field, i8 0, i64 8, i1 false)
  ret void
}

define void @clear_stack() gc "cangjie" {
  %slot = alloca %Node
  call void @llvm.memset.p0.i64(ptr %slot, i8 0, i64 24, i1 false)
  call void @collect()
  ret void
}

; Address comparisons do not outlive the block.
define i1 @same_object(ptr addrspace(1) %a, ptr addrspace(1) %b) gc "cangjie" {
  %x = ptrtoint ptr addrspace(1) %a to i64
  %y = ptrtoint ptr addrspace(1) %b to i64
  %eq = icmp eq i64 %x, %y
  call void @collect()
  ret i1 %eq
}

; Stripping the color bits yields a reference that is relocated like any other.
define ptr addrspace(1) @recovered(ptr addrspace(1) %p) gc "cangjie" {
  %bits = ptrtoint ptr addrspace(1) %p to i64
  %addr = and i64 %bits, 281474976710655
  %ref = inttoptr i64 %addr to ptr addrspace(1)
  call void @collect()
  ret ptr addrspace(1) %ref
}

; The collector does not move the stack.
define void @stack_address() gc "cangjie" {
  %slot = alloca %Node
  %field = getelementptr inbounds %Node, ptr %slot, i64 0, i32 2
  %ref = addrspacecast ptr %field to ptr addrspace(1)
  call void @collect()
  store i64 0, ptr addrspace(1) %ref
  ret void
}

; LLVM infers readnone for a Unit result, which the callee never writes.
define void @unit_result() gc "cangjie" {
  %unit = alloca i8
  call void @fill(ptr sret(i8) readnone %unit)
  ret void
}
