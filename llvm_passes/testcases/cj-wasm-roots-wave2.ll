; RUN: opt -passes=cj-wasm-roots,verify -S %s | FileCheck %s

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

declare void @collect()
declare void @use_ref(ptr addrspace(1))
declare void @use_ptr(ptr)
declare ptr addrspace(1) @alloc_obj()

; Case 1: leavesCovered must not abort when an unrelated managed PHI is already
; published in the same block, and must unwrap IntToPtrInst leaves when
; synthesizing the base PHI.
; CHECK-LABEL: define void @leaves_covered_unrelated_phi_and_inttoptr(
; CHECK: join:
; CHECK: %derived.base = phi ptr addrspace(1)
; CHECK: call void @collect()
define void @leaves_covered_unrelated_phi_and_inttoptr(i1 %cond, ptr addrspace(1) %u1, ptr addrspace(1) %u2) gc "cangjie" {
entry:
  br i1 %cond, label %left, label %right

left:
  %a = call ptr addrspace(1) @alloc_obj()
  %ai = ptrtoint ptr addrspace(1) %a to i32
  %ap = inttoptr i32 %ai to ptr addrspace(1)
  br label %join

right:
  %b = call ptr addrspace(1) @alloc_obj()
  %bp = getelementptr i8, ptr addrspace(1) %b, i32 8
  br label %join

join:
  %unrelated = phi ptr addrspace(1) [ %u1, %left ], [ %u2, %right ]
  %derived = phi ptr addrspace(1) [ %ap, %left ], [ %bp, %right ]
  call void @collect()
  call void @use_ref(ptr addrspace(1) %unrelated)
  call void @use_ref(ptr addrspace(1) %derived)
  ret void
}

; Case 2: emitFiberStackChecks must hoist static entry-block allocas that
; appear after a non-alloca instruction before splitting at FirstNonAlloca.
; CHECK-LABEL: define i64 @fiber_stack_check_hoists_late_static_alloca(
; CHECK: entry:
; CHECK: %a1 = alloca i64, align 8
; CHECK: %a2 = alloca i64, align 8
; CHECK: call i32 @cjw_jspi_stack_limit()
; CHECK: wasm.stack.ok:
; CHECK-NOT: alloca
; CHECK: store i64 %x, ptr %a1
; CHECK: store i64 %y, ptr %a2
define i64 @fiber_stack_check_hoists_late_static_alloca(i64 %x, i64 %y) gc "cangjie" {
entry:
  %a1 = alloca i64, align 8
  store i64 %x, ptr %a1, align 8
  %a2 = alloca i64, align 8
  store i64 %y, ptr %a2, align 8
  %v1 = load i64, ptr %a1, align 8
  %v2 = load i64, ptr %a2, align 8
  %sum = add i64 %v1, %v2
  ret i64 %sum
}

!llvm.module.flags = !{!0}
!0 = !{i32 1, !"cj.wasm.stack_switching", i32 1}
