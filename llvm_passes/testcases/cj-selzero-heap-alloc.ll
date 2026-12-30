; RUN: opt -passes=cj-partial-escape-analysis -S %s | FileCheck %s
; RUN: opt -passes=cj-partial-escape-analysis -cj-enable-selzero-opt=false -S %s | FileCheck %s --check-prefix=DISABLED

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ObjLayout.Rec = type { i64, double, ptr addrspace(1), i64 }

@Rec.ti = external global %TypeInfo
@Arr8.ti = external global %TypeInfo

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare noalias ptr addrspace(1) @CJ_MCC_NewArray8(ptr, i64, i64)
declare void @llvm.memset.p1.i64(ptr addrspace(1) writeonly, i8, i64, i1)
declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)
declare void @escape(ptr addrspace(1))
declare void @sink(i64)

; Positive 1: Redundant zero scalar stores, +0.0 store, null gcwrite, and zero
; memset on a freshly allocated TLAB object payload are all eliminated.
; CHECK-LABEL: define ptr addrspace(1) @fresh_obj_redundant_zeros(
; CHECK:       call noalias ptr addrspace(1) @CJ_MCC_NewObject
; CHECK-NOT:   store i64 0
; CHECK-NOT:   store double 0.0
; CHECK-NOT:   @llvm.cj.gcwrite.ref
; CHECK-NOT:   @llvm.memset
; CHECK:       store i64 7, ptr addrspace(1) %f3
; CHECK:       ret ptr addrspace(1) %obj
; DISABLED-LABEL: define ptr addrspace(1) @fresh_obj_redundant_zeros(
; DISABLED:    store i64 0
; DISABLED:    store double 0.0
; DISABLED:    @llvm.cj.gcwrite.ref
; DISABLED:    @llvm.memset
define ptr addrspace(1) @fresh_obj_redundant_zeros() gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  %f0 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  store i64 0, ptr addrspace(1) %f0, align 8
  %f1 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 16
  store double 0.000000e+00, ptr addrspace(1) %f1, align 8
  %f2 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 24
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) null, ptr addrspace(1) %obj, ptr addrspace(1) %f2)
  %f3 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 32
  call void @llvm.memset.p1.i64(ptr addrspace(1) %f3, i8 0, i64 8, i1 false)
  store i64 7, ptr addrspace(1) %f3, align 8
  ret ptr addrspace(1) %obj
}

; Positive 2: Dynamic-length zero memset on a freshly allocated array payload.
; CHECK-LABEL: define ptr addrspace(1) @fresh_array_dynamic_zero_memset(
; CHECK:       call noalias ptr addrspace(1) @CJ_MCC_NewArray8
; CHECK-NOT:   @llvm.memset
; CHECK:       ret ptr addrspace(1) %arr
define ptr addrspace(1) @fresh_array_dynamic_zero_memset(i64 %n) gc "cangjie" {
entry:
  %arr = call noalias ptr addrspace(1) @CJ_MCC_NewArray8(ptr @Arr8.ti, i64 %n, i64 poison)
  %payload = getelementptr inbounds i8, ptr addrspace(1) %arr, i64 16
  call void @llvm.memset.p1.i64(ptr addrspace(1) %payload, i8 0, i64 %n, i1 false)
  ret ptr addrspace(1) %arr
}

; Positive 3: Fresh object zero store survives across an unrelated allocation
; call (safepoint that cannot observe or modify the unescaped object).
; CHECK-LABEL: define ptr addrspace(1) @fresh_obj_across_unrelated_alloc(
; CHECK:       call noalias ptr addrspace(1) @CJ_MCC_NewObject
; CHECK:       call noalias ptr addrspace(1) @CJ_MCC_NewArray8
; CHECK:       @llvm.cj.gcwrite.ref(ptr addrspace(1) %arr, ptr addrspace(1) %obj
; CHECK-NOT:   store i64 0
; CHECK:       ret ptr addrspace(1) %obj
define ptr addrspace(1) @fresh_obj_across_unrelated_alloc() gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  %arr = call noalias ptr addrspace(1) @CJ_MCC_NewArray8(ptr @Arr8.ti, i64 32, i64 48)
  %f2 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 24
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %arr, ptr addrspace(1) %obj, ptr addrspace(1) %f2)
  %f3 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 32
  store i64 0, ptr addrspace(1) %f3, align 8
  ret ptr addrspace(1) %obj
}

; Positive 4: Fast/slow array allocation diamond PHI followed by zero memset.
; CHECK-LABEL: define ptr addrspace(1) @fresh_array_diamond_phi(
; CHECK-NOT:   @llvm.memset
; CHECK:       ret ptr addrspace(1) %arr
define ptr addrspace(1) @fresh_array_diamond_phi(i1 %cond, i64 %n) gc "cangjie" {
entry:
  br i1 %cond, label %fast, label %slow

fast:
  %a1 = call noalias ptr addrspace(1) @CJ_MCC_NewArray8(ptr @Arr8.ti, i64 %n, i64 32)
  br label %join

slow:
  %a2 = call noalias ptr addrspace(1) @CJ_MCC_NewArray8(ptr @Arr8.ti, i64 %n, i64 poison)
  br label %join

join:
  %arr = phi ptr addrspace(1) [ %a1, %fast ], [ %a2, %slow ]
  %payload = getelementptr inbounds i8, ptr addrspace(1) %arr, i64 16
  call void @llvm.memset.p1.i64(ptr addrspace(1) %payload, i8 0, i64 %n, i1 false)
  ret ptr addrspace(1) %arr
}

; Positive 5: Loading from an untouched clean payload field of a freshly
; allocated object forwards zero/null directly so eliminating redundant zero
; stores never inhibits store-to-load forwarding.
; CHECK-LABEL: define i64 @fresh_obj_clean_load_forwards_zero(
; CHECK-NOT:   store i64 0
; CHECK-NOT:   load i64
; CHECK:       ret i64 0
define i64 @fresh_obj_clean_load_forwards_zero() gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  %f0 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  store i64 0, ptr addrspace(1) %f0, align 8
  %v = load i64, ptr addrspace(1) %f0, align 8
  ret i64 %v
}

; Negative 1: -0.0 has a non-zero sign bit and must NOT be eliminated.
; CHECK-LABEL: define ptr addrspace(1) @neg_minus_zero_preserved(
; CHECK:       store double -0.000000e+00, ptr addrspace(1) %f1
define ptr addrspace(1) @neg_minus_zero_preserved() gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  %f1 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 16
  store double -0.000000e+00, ptr addrspace(1) %f1, align 8
  ret ptr addrspace(1) %obj
}

; Negative 2: Writing zero to the object header (< 8) must NOT be eliminated.
; CHECK-LABEL: define ptr addrspace(1) @neg_header_zero_preserved(
; CHECK:       store i64 0, ptr addrspace(1) %obj
define ptr addrspace(1) @neg_header_zero_preserved() gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  store i64 0, ptr addrspace(1) %obj, align 8
  ret ptr addrspace(1) %obj
}

; Negative 3: Writing 0 after a non-zero store to the SAME field must NOT be eliminated.
; CHECK-LABEL: define ptr addrspace(1) @neg_dirty_slot_zero_preserved(
; CHECK:       store i64 42, ptr addrspace(1) %f0
; CHECK:       store i64 0, ptr addrspace(1) %f0
define ptr addrspace(1) @neg_dirty_slot_zero_preserved() gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  %f0 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  store i64 42, ptr addrspace(1) %f0, align 8
  store i64 0, ptr addrspace(1) %f0, align 8
  ret ptr addrspace(1) %obj
}

; Negative 4: Writing 0 AFTER the object escaped to a call must NOT be eliminated.
; CHECK-LABEL: define ptr addrspace(1) @neg_escaped_obj_zero_preserved(
; CHECK:       call void @escape(ptr addrspace(1) %obj)
; CHECK:       store i64 0, ptr addrspace(1) %f0
define ptr addrspace(1) @neg_escaped_obj_zero_preserved() gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  call void @escape(ptr addrspace(1) %obj)
  %f0 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  store i64 0, ptr addrspace(1) %f0, align 8
  ret ptr addrspace(1) %obj
}

; Negative 5: Non-fresh parameter object must NEVER have its zeroing eliminated.
; CHECK-LABEL: define void @neg_param_obj_zero_preserved(
; CHECK:       store i64 0, ptr addrspace(1) %f0
; CHECK:       call void @llvm.memset.p1.i64
define void @neg_param_obj_zero_preserved(ptr addrspace(1) %param) gc "cangjie" {
entry:
  %f0 = getelementptr inbounds i8, ptr addrspace(1) %param, i64 8
  store i64 0, ptr addrspace(1) %f0, align 8
  %f1 = getelementptr inbounds i8, ptr addrspace(1) %param, i64 16
  call void @llvm.memset.p1.i64(ptr addrspace(1) %f1, i8 0, i64 8, i1 false)
  ret void
}

; Negative 6 (w2_o1): Loop-header PHI of pre-loop allocations is NOT fresh on
; later iterations; loads must NOT fold to 0.
; CHECK-LABEL: define void @neg_loop_header_phi_old_alloc(
; CHECK:       %v = load i64, ptr addrspace(1) %fp, align 8
; CHECK:       call void @sink(i64 %v)
; CHECK:       store i64 5, ptr addrspace(1) %fp, align 8
define void @neg_loop_header_phi_old_alloc(i64 %n) gc "cangjie" {
entry:
  %a = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  %b = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  br label %loop

loop:
  %p = phi ptr addrspace(1) [ %a, %entry ], [ %b, %loop ]
  %i = phi i64 [ 0, %entry ], [ %i1, %loop ]
  %fp = getelementptr inbounds i8, ptr addrspace(1) %p, i64 8
  %v = load i64, ptr addrspace(1) %fp, align 8
  call void @sink(i64 %v)
  store i64 5, ptr addrspace(1) %fp, align 8
  %i1 = add i64 %i, 1
  %c = icmp ult i64 %i1, %n
  br i1 %c, label %loop, label %exit

exit:
  ret void
}

; Negative 7 (w2_o1): Loop-header PHI reset store 0 before escaping use must
; NOT be deleted.
; CHECK-LABEL: define void @neg_loop_header_phi_reset(
; CHECK:       store i64 0, ptr addrspace(1) %fp, align 8
; CHECK:       call void @escape(ptr addrspace(1) %p)
define void @neg_loop_header_phi_reset(i64 %n) gc "cangjie" {
entry:
  %a = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  %b = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  br label %loop

loop:
  %p = phi ptr addrspace(1) [ %a, %entry ], [ %b, %loop ]
  %i = phi i64 [ 0, %entry ], [ %i1, %loop ]
  %fp = getelementptr inbounds i8, ptr addrspace(1) %p, i64 8
  store i64 0, ptr addrspace(1) %fp, align 8
  call void @escape(ptr addrspace(1) %p)
  %i1 = add i64 %i, 1
  %c = icmp ult i64 %i1, %n
  br i1 %c, label %loop, label %exit

exit:
  ret void
}

; Negative 8 (w2_o1): Loop-body merge PHI of pre-loop allocations must NOT
; delete store 0.
; CHECK-LABEL: define void @neg_loop_merge_phi_reset(
; CHECK:       store i64 0, ptr addrspace(1) %fp, align 8
; CHECK:       call void @escape(ptr addrspace(1) %p)
define void @neg_loop_merge_phi_reset(i64 %n) gc "cangjie" {
entry:
  %a = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  %b = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Rec.ti, i32 40)
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %m ]
  %bit = trunc i64 %i to i1
  br i1 %bit, label %x, label %y

x:
  br label %m

y:
  br label %m

m:
  %p = phi ptr addrspace(1) [ %a, %x ], [ %b, %y ]
  %fp = getelementptr inbounds i8, ptr addrspace(1) %p, i64 8
  store i64 0, ptr addrspace(1) %fp, align 8
  call void @escape(ptr addrspace(1) %p)
  %i1 = add i64 %i, 1
  %c = icmp ult i64 %i1, %n
  br i1 %c, label %loop, label %exit

exit:
  ret void
}
