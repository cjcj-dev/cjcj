; RUN: split-file %s %t
; RUN: not opt -passes='cj-ir-verify<pre-statepoint>' -disable-output %t/post.ll 2>&1 | FileCheck %s --check-prefix=EARLY
; RUN: not opt -passes='cj-ir-verify<post-statepoint>' -disable-output %t/post.ll 2>&1 | FileCheck %s --check-prefix=POST
; RUN: not opt -passes=cj-ir-verify -disable-output %t/post.ll 2>&1 | FileCheck %s --check-prefix=POST
; RUN: not opt -passes='cj-ir-verify<pre-statepoint>' -disable-output %t/callbr.ll 2>&1 | FileCheck %s --check-prefix=CALLBR
; RUN: not opt -passes=cj-ir-verify -disable-output %t/callbr.ll 2>&1 | FileCheck %s --check-prefix=CALLBR

; Invariant D.

;--- post.ll
declare void @collect() gc "cangjie"
declare void @CJ_MCC_ThrowException(ptr addrspace(1)) gc "cangjie"
declare token @llvm.cj.gc.statepoint(i64 immarg, i32 immarg, ptr, i32 immarg, i32 immarg, ...)
declare ptr addrspace(1) @llvm.cj.gc.relocate.p1(token, i32 immarg, i32 immarg)

; EARLY: cj-ir-verify: invariant D (statepoint-structure) violated in function 'stale': statepoint exists before statepoint rewriting
; EARLY-NEXT: %tok = call token

; POST: cj-ir-verify: invariant D (statepoint-structure) violated in function 'stale': unrelocated reference is used after a statepoint
; POST-NEXT: ptr addrspace(1) %p
; POST-NEXT: used by: ret ptr addrspace(1) %p
; POST-NEXT: across: %tok = call token
define ptr addrspace(1) @stale(ptr addrspace(1) %p) gc "cangjie" {
  %tok = call token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(void ()) @collect, i32 0, i32 0) [ "gc-live"(ptr addrspace(1) %p) ]
  ret ptr addrspace(1) %p
}

; The use precedes the statepoint, but the back edge crosses it.
; POST: violated in function 'stale_in_loop': unrelocated reference is used after a statepoint
; POST: used by: store ptr addrspace(1) %p, ptr %slot
define void @stale_in_loop(ptr addrspace(1) %p, ptr %slot, i1 %again) gc "cangjie" {
entry:
  br label %loop

loop:
  store ptr addrspace(1) %p, ptr %slot
  %tok = call token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(void ()) @collect, i32 0, i32 0)
  br i1 %again, label %loop, label %exit

exit:
  ret void
}

; POST: violated in function 'unwrapped': safepoint call is not wrapped in a statepoint
; POST-NEXT: call void @collect()
define void @unwrapped() gc "cangjie" {
  call void @collect()
  ret void
}

; POST-NOT: violated
define ptr addrspace(1) @relocated(ptr addrspace(1) %p) gc "cangjie" {
  %tok = call token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(void ()) @collect, i32 0, i32 0) [ "gc-live"(ptr addrspace(1) %p) ]
  %q = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token %tok, i32 0, i32 0)
  ret ptr addrspace(1) %q
}

; Stack checks (id 5) have no live set.
define ptr addrspace(1) @stack_check(ptr addrspace(1) %p) gc "cangjie" {
  %tok = call token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 5, i32 0, ptr elementtype(void ()) @collect, i32 0, i32 0)
  ret ptr addrspace(1) %p
}

; Neither does CJ_MCC_ThrowException.
define ptr addrspace(1) @throw(ptr addrspace(1) %p, ptr addrspace(1) %e) gc "cangjie" {
  %tok = call token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(void (ptr addrspace(1))) @CJ_MCC_ThrowException, i32 1, i32 0, ptr addrspace(1) %e)
  ret ptr addrspace(1) %p
}
; POST: cj-ir-verify: 3 invariant violation(s) in module

!llvm.module.flags = !{!0}
!0 = !{i32 2, !"HasRewrittenStatepoint", i32 1}

;--- callbr.ll
; CALLBR: invariant D (statepoint-structure) violated in function 'skipped': callbr cannot be rewritten into a statepoint
define void @skipped() gc "cangjie" {
  callbr void asm "", "!i"() to label %exit [label %exit]

exit:
  ret void
}
