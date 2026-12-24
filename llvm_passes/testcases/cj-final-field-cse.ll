; RUN: opt %s -aa-pipeline=basic-aa,cj-alias-analysis -passes=cj-final-field-cse -S | FileCheck %s
; RUN: opt %s -passes=cangjie-o2 -S | FileCheck %s --check-prefix=O2

target triple = "x86_64-unknown-linux-gnu"

%ObjLayout.Box = type { ptr, i64, double, ptr addrspace(1) }

declare void @opaque_call(ptr addrspace(1)) gc "cangjie"
declare void @opaque_scalar_call(i64) gc "cangjie"
declare void @CJ_MCC_MaybeLocalWriteGeneric(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare void @CJ_MCC_WriteGeneric(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare void @CJ_MCC_ReadGeneric(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)

; 1. Positive: cross-call CSE on the same !cj.final scalar field (duplicate GEPs).
; CHECK-LABEL: define i64 @cse_across_call(
; CHECK: %v1 = load i64, ptr addrspace(1) %p1, align 8, !cj.final !0
; CHECK-NEXT: call void @opaque_call(ptr addrspace(1) %obj)
; CHECK-NOT: load i64
; CHECK: %sum = add i64 %v1, %v1
; CHECK: ret i64 %sum
;
; O2-LABEL: define i64 @cse_across_call(
; O2-NOT: !cj.final
; O2: %v1 = load i64, ptr addrspace(1)
; O2: @llvm.cj.gc.statepoint{{.*}}@opaque_call
; O2-NOT: load i64
; O2: %sum = shl i64 %v1, 1
; O2: ret i64 %sum
define i64 @cse_across_call(ptr addrspace(1) %obj) gc "cangjie" {
entry:
  %p1 = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 1
  %v1 = load i64, ptr addrspace(1) %p1, align 8, !cj.final !0
  call void @opaque_call(ptr addrspace(1) %obj)
  %p2 = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 1
  %v2 = load i64, ptr addrspace(1) %p2, align 8, !cj.final !0
  %sum = add i64 %v1, %v2
  ret i64 %sum
}

; 2. Positive: dominating cross-block CSE on double !cj.final field across calls.
; CHECK-LABEL: define double @cse_across_blocks_float(
; CHECK: %v1 = load double, ptr addrspace(1) %p1, align 8, !cj.final !0
; CHECK: call void @opaque_call(ptr addrspace(1) %obj)
; CHECK-NOT: load double
; CHECK: %sum = fadd double %v1, %v1
define double @cse_across_blocks_float(ptr addrspace(1) %obj, i1 %cond) gc "cangjie" {
entry:
  %p1 = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 2
  %v1 = load double, ptr addrspace(1) %p1, align 8, !cj.final !0
  br i1 %cond, label %then, label %else
then:
  call void @opaque_call(ptr addrspace(1) %obj)
  %p2 = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 2
  %v2 = load double, ptr addrspace(1) %p2, align 8, !cj.final !0
  %sum = fadd double %v1, %v2
  ret double %sum
else:
  ret double %v1
}

; 3. Positive: loop-invariant !cj.final scalar load in header hoisted out of loop across call.
; CHECK-LABEL: define void @hoist_loop_header_final(
; CHECK: entry:
; CHECK: %p = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 1
; CHECK: %v = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
; CHECK: br label %loop
; CHECK: loop:
; CHECK-NOT: load i64
; CHECK: call void @opaque_scalar_call(i64 %v)
define void @hoist_loop_header_final(ptr addrspace(1) %obj, i64 %n) gc "cangjie" {
entry:
  %p = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 1
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %v = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
  call void @opaque_scalar_call(i64 %v)
  %next = add i64 %i, 1
  %cmp = icmp slt i64 %next, %n
  br i1 %cmp, label %loop, label %exit
exit:
  ret void
}

; 4. Positive: dereferenceable conditional !cj.final scalar load in loop body hoisted out.
; CHECK-LABEL: define void @hoist_deref_body_final(
; CHECK: entry:
; The body can execute zero times. Speculation must not assume a defined value.
; CHECK: %v = load i64, ptr addrspace(1) %p, align 8, !cj.final !0{{$}}
; CHECK: br label %loop
; CHECK: body:
; CHECK-NOT: load i64
define void @hoist_deref_body_final(ptr addrspace(1) align 8 dereferenceable(32) %obj, i64 %n) gc "cangjie" {
entry:
  %p = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 1
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %body ]
  %cmp = icmp slt i64 %i, %n
  br i1 %cmp, label %body, label %exit
body:
  %v = load i64, ptr addrspace(1) %p, align 8, !noundef !0, !cj.final !0
  call void @opaque_scalar_call(i64 %v)
  %next = add i64 %i, 1
  br label %loop
exit:
  ret void
}

; 5. Negative: intervening direct store (e.g. inlined constructor) MUST block CSE.
; CHECK-LABEL: define i64 @no_cse_across_inlined_ctor_store(
; CHECK: %v1 = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
; CHECK: store i64 %newv, ptr addrspace(1) %p, align 8
; CHECK: %v2 = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
; CHECK: %sum = add i64 %v1, %v2
;
; O2-LABEL: define i64 @no_cse_across_inlined_ctor_store(
; O2-NOT: !cj.final
; O2-NOT: shl i64
; O2: add i64 %v1, %newv
define i64 @no_cse_across_inlined_ctor_store(ptr addrspace(1) %obj, i64 %newv) gc "cangjie" {
entry:
  %p = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 1
  %v1 = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
  store i64 %newv, ptr addrspace(1) %p, align 8
  %v2 = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
  %sum = add i64 %v1, %v2
  ret i64 %sum
}

; 6. Negative: intervening MayAlias store on one diamond branch MUST block CSE.
; CHECK-LABEL: define i64 @no_cse_across_branch_store(
; CHECK: %v1 = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
; CHECK: merge:
; CHECK: %v2 = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
define i64 @no_cse_across_branch_store(ptr addrspace(1) %obj, ptr addrspace(1) %other, i1 %cond) gc "cangjie" {
entry:
  %p = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 1
  %v1 = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
  br i1 %cond, label %write_branch, label %merge
write_branch:
  %q = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %other, i64 0, i32 1
  store i64 99, ptr addrspace(1) %q, align 8
  br label %merge
merge:
  %v2 = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
  %sum = add i64 %v1, %v2
  ret i64 %sum
}

; 7. Negative: store in loop latch MUST block both hoisting and CSE from preheader.
; CHECK-LABEL: define i64 @no_cse_or_hoist_with_loop_store(
; CHECK: loop:
; CHECK: %v2 = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
; CHECK: store i64 %i, ptr addrspace(1) %p, align 8
define i64 @no_cse_or_hoist_with_loop_store(ptr addrspace(1) %obj, i64 %n) gc "cangjie" {
entry:
  %p = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 1
  %v1 = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %acc = phi i64 [ %v1, %entry ], [ %acc2, %loop ]
  %v2 = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
  %acc2 = add i64 %acc, %v2
  store i64 %i, ptr addrspace(1) %p, align 8
  %next = add i64 %i, 1
  %cmp = icmp slt i64 %next, %n
  br i1 %cmp, label %loop, label %exit
exit:
  ret i64 %acc2
}

; 8. Negative (ZGC Iron Rule): GC ref (ptr addrspace(1)) load MUST NEVER be CSE'd across call
; even if !cj.final were attached.
; CHECK-LABEL: define i1 @no_cse_gc_ref_across_call(
; CHECK: %r1 = load ptr addrspace(1), ptr addrspace(1) %p, align 8, !cj.final !0
; CHECK: call void @opaque_call(ptr addrspace(1) %obj)
; CHECK: %r2 = load ptr addrspace(1), ptr addrspace(1) %p, align 8, !cj.final !0
;
; O2-LABEL: define i1 @no_cse_gc_ref_across_call(
; O2-NOT: !cj.final
; O2: load ptr addrspace(1), ptr addrspace(1)
; O2: @llvm.cj.gc.statepoint{{.*}}@opaque_call
; O2: load ptr addrspace(1), ptr addrspace(1)
define i1 @no_cse_gc_ref_across_call(ptr addrspace(1) %obj) gc "cangjie" {
entry:
  %p = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 3
  %r1 = load ptr addrspace(1), ptr addrspace(1) %p, align 8, !cj.final !0
  call void @opaque_call(ptr addrspace(1) %obj)
  %r2 = load ptr addrspace(1), ptr addrspace(1) %p, align 8, !cj.final !0
  %eq = icmp eq ptr addrspace(1) %r1, %r2
  ret i1 %eq
}

; 9. Negative: addrspace(0) stack/struct load MUST NEVER be CSE'd across call.
; CHECK-LABEL: define i64 @no_cse_stack_addrspace0(
; CHECK: %v1 = load i64, ptr %p, align 8, !cj.final !0
; CHECK: call void @opaque_scalar_call(i64 %v1)
; CHECK: %v2 = load i64, ptr %p, align 8, !cj.final !0
define i64 @no_cse_stack_addrspace0(ptr %p) gc "cangjie" {
entry:
  %v1 = load i64, ptr %p, align 8, !cj.final !0
  call void @opaque_scalar_call(i64 %v1)
  %v2 = load i64, ptr %p, align 8, !cj.final !0
  %sum = add i64 %v1, %v2
  ret i64 %sum
}

; 10. Negative: non-dereferenceable conditional load in loop body MUST NOT hoist.
; CHECK-LABEL: define void @no_hoist_non_deref_body(
; CHECK: entry:
; CHECK-NOT: load i64
; CHECK: body:
; CHECK: %v = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
define void @no_hoist_non_deref_body(ptr addrspace(1) %obj, i64 %n) gc "cangjie" {
entry:
  %p = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 1
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %body ]
  %cmp = icmp slt i64 %i, %n
  br i1 %cmp, label %body, label %exit
body:
  %v = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
  call void @opaque_scalar_call(i64 %v)
  %next = add i64 %i, 1
  br label %loop
exit:
  ret void
}

; 11. Negative: untagged (var) field load MUST NOT be CSE'd across call.
; CHECK-LABEL: define i64 @no_cse_untagged_var_field(
; CHECK: %v1 = load i64, ptr addrspace(1) %p, align 8
; CHECK: call void @opaque_call(ptr addrspace(1) %obj)
; CHECK: %v2 = load i64, ptr addrspace(1) %p, align 8
define i64 @no_cse_untagged_var_field(ptr addrspace(1) %obj) gc "cangjie" {
entry:
  %p = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 1
  %v1 = load i64, ptr addrspace(1) %p, align 8
  call void @opaque_call(ptr addrspace(1) %obj)
  %v2 = load i64, ptr addrspace(1) %p, align 8
  %sum = add i64 %v1, %v2
  ret i64 %sum
}

; 12. Negative: volatile load MUST NOT be CSE'd even with !cj.final.
; CHECK-LABEL: define i64 @no_cse_volatile_load(
; CHECK: %v1 = load volatile i64, ptr addrspace(1) %p, align 8, !cj.final !0
; CHECK: %v2 = load volatile i64, ptr addrspace(1) %p, align 8, !cj.final !0
define i64 @no_cse_volatile_load(ptr addrspace(1) %obj) gc "cangjie" {
entry:
  %p = getelementptr inbounds %ObjLayout.Box, ptr addrspace(1) %obj, i64 0, i32 1
  %v1 = load volatile i64, ptr addrspace(1) %p, align 8, !cj.final !0
  call void @opaque_call(ptr addrspace(1) %obj)
  %v2 = load volatile i64, ptr addrspace(1) %p, align 8, !cj.final !0
  %sum = add i64 %v1, %v2
  ret i64 %sum
}

; Either indirect target can overwrite the field.
; CHECK-LABEL: define i64 @no_cse_across_indirect_write(
; CHECK: %a = load i64, ptr addrspace(1) %p
; CHECK: call void %write(ptr addrspace(1) %obj, ptr addrspace(1) %p,
; CHECK: %b = load i64, ptr addrspace(1) %p
; CHECK: add i64 %a, %b
define i64 @no_cse_across_indirect_write(ptr addrspace(1) %obj, ptr addrspace(1) %src, i1 %c) {
  %p = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %write = select i1 %c, ptr @CJ_MCC_MaybeLocalWriteGeneric, ptr @CJ_MCC_WriteGeneric
  %a = load i64, ptr addrspace(1) %p, !cj.final !0
  call void %write(ptr addrspace(1) %obj, ptr addrspace(1) %p, ptr addrspace(1) %src, i32 8)
  %b = load i64, ptr addrspace(1) %p, !cj.final !0
  %sum = add i64 %a, %b
  ret i64 %sum
}

; ReadGeneric copies into the payload of its first argument.
; CHECK-LABEL: define i64 @no_cse_across_read_generic(
; CHECK: %a = load i64, ptr addrspace(1) %p
; CHECK: call void @CJ_MCC_ReadGeneric(ptr addrspace(1) %obj,
; CHECK: %b = load i64, ptr addrspace(1) %p
; CHECK: add i64 %a, %b
define i64 @no_cse_across_read_generic(ptr addrspace(1) %obj, ptr addrspace(1) %src) {
  %p = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %field = getelementptr i8, ptr addrspace(1) %src, i64 8
  %a = load i64, ptr addrspace(1) %p, !cj.final !0
  call void @CJ_MCC_ReadGeneric(ptr addrspace(1) %obj, ptr addrspace(1) %src, ptr addrspace(1) %field, i32 8)
  %b = load i64, ptr addrspace(1) %p, !cj.final !0
  %sum = add i64 %a, %b
  ret i64 %sum
}

; The first load's range cannot restrict uses of the second load.
; CHECK-LABEL: define i64 @combine_range(
; CHECK: %a = load i64, ptr addrspace(1) %p, align 8, !cj.final !0{{$}}
; CHECK-NOT: load i64
; CHECK: add i64 %a, %a
define i64 @combine_range(ptr addrspace(1) %p) {
  %a = load i64, ptr addrspace(1) %p, align 8, !range !1, !cj.final !0
  %b = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
  %sum = add i64 %a, %b
  ret i64 %sum
}

!0 = !{}
!1 = !{i64 0, i64 10}
