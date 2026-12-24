; RUN: split-file %s %t
; RUN: not opt -passes='cj-ir-verify<pre-statepoint>' -disable-output %t/post.ll 2>&1 | FileCheck %s --check-prefix=EARLY
; RUN: not opt -passes='cj-ir-verify<post-statepoint>' -disable-output %t/post.ll 2>&1 | FileCheck %s --check-prefix=POST
; RUN: not opt -passes=cj-ir-verify -disable-output %t/post.ll 2>&1 | FileCheck %s --check-prefix=POST
; RUN: not opt -passes='cj-ir-verify<pre-statepoint>' -disable-output %t/callbr.ll 2>&1 | FileCheck %s --check-prefix=CALLBR
; RUN: not opt -passes=cj-ir-verify -disable-output %t/callbr.ll 2>&1 | FileCheck %s --check-prefix=CALLBR
; RUN: not opt -passes='cj-ir-verify<pre-statepoint>' -disable-output %t/orphan.ll 2>&1 | FileCheck %s --check-prefix=ORPHAN --implicit-check-not='violated in function'
; RUN: not opt -passes=cj-ir-verify -disable-output %t/orphan.ll 2>&1 | FileCheck %s --check-prefix=ORPHAN --implicit-check-not='violated in function'
; RUN: not opt -passes='cj-ir-verify<pre-statepoint>' -disable-output %t/early.ll 2>&1 | FileCheck %s --check-prefix=MIXED --implicit-check-not='violated in function'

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

; Recovering a reference from its bits makes a new copy to relocate.
; POST: violated in function 'recovered': unrelocated reference is used after a statepoint
; POST-NEXT: %ref = inttoptr
define ptr addrspace(1) @recovered(ptr addrspace(1) %p) gc "cangjie" {
  %bits = ptrtoint ptr addrspace(1) %p to i64
  %addr = and i64 %bits, 281474976710655
  %ref = inttoptr i64 %addr to ptr addrspace(1)
  %tok = call token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(void ()) @collect, i32 0, i32 0)
  ret ptr addrspace(1) %ref
}

; Nothing shows that %raw is a stack address.
; POST: violated in function 'cast': unrelocated reference is used after a statepoint
; POST-NEXT: %ref = addrspacecast
define ptr addrspace(1) @cast(ptr %slot) gc "cangjie" {
  %raw = load ptr, ptr %slot
  %ref = addrspacecast ptr %raw to ptr addrspace(1)
  %tok = call token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(void ()) @collect, i32 0, i32 0)
  ret ptr addrspace(1) %ref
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
; POST: cj-ir-verify: 5 invariant violation(s) in module

!llvm.module.flags = !{!0}
!0 = !{i32 2, !"HasRewrittenStatepoint", i32 1}

;--- callbr.ll
; CALLBR: invariant D (statepoint-structure) violated in function 'skipped': callbr cannot be rewritten into a statepoint
define void @skipped() gc "cangjie" {
  callbr void asm "", "!i"() to label %exit [label %exit]

exit:
  ret void
}

;--- orphan.ll
; Without a statepoint in the module, its projections are still rejected.
declare ptr addrspace(1) @llvm.cj.gc.relocate.p1(token, i32 immarg, i32 immarg)
declare i64 @llvm.cj.gc.result.i64(token)

; ORPHAN: violated in function 'orphan_relocate': statepoint exists before statepoint rewriting
; ORPHAN-NEXT: %q = call ptr addrspace(1) @llvm.cj.gc.relocate.p1
define ptr addrspace(1) @orphan_relocate() gc "cangjie" {
  %q = call ptr addrspace(1) @llvm.cj.gc.relocate.p1(token undef, i32 0, i32 0)
  ret ptr addrspace(1) %q
}

; ORPHAN: violated in function 'orphan_result': statepoint exists before statepoint rewriting
; ORPHAN-NEXT: %r = call i64 @llvm.cj.gc.result.i64
define i64 @orphan_result() gc "cangjie" {
  %r = call i64 @llvm.cj.gc.result.i64(token undef)
  ret i64 %r
}
; ORPHAN: cj-ir-verify: 2 invariant violation(s) in module

;--- early.ll
; A stray statepoint does not switch the early stage to the later rules.
declare void @collect() gc "cangjie"
declare token @llvm.cj.gc.statepoint(i64 immarg, i32 immarg, ptr, i32 immarg, i32 immarg, ...)

; %p is live across the statepoint, but relocation is not checked yet.
; MIXED: violated in function 'mixed': statepoint exists before statepoint rewriting
; MIXED: violated in function 'mixed': callbr cannot be rewritten into a statepoint
define ptr addrspace(1) @mixed(ptr addrspace(1) %p) gc "cangjie" {
  %tok = call token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(void ()) @collect, i32 0, i32 0)
  callbr void asm "", "!i"() to label %exit [label %exit]

exit:
  ret ptr addrspace(1) %p
}

; Calls that are not wrapped yet are still safepoints.
; MIXED: invariant C (gc-pointer-integer-cast) violated in function 'plain_call': integer copy of a managed reference escapes
define i1 @plain_call(ptr addrspace(1) %p) gc "cangjie" {
  %int = ptrtoint ptr addrspace(1) %p to i64
  call void @collect()
  %null = icmp eq i64 %int, 0
  ret i1 %null
}
; MIXED: cj-ir-verify: 3 invariant violation(s) in module
